//! File tool behavior for the embedded `read`, `write`, and `edit` tools:
//! path resolution, streaming line paging with long-line cuts, write/append
//! handling, and fuzzy edit application. Host functions in `tool.zig`
//! validate arguments and convert the returned `ToolResult` into Janet data.

const std = @import("std");
const builtin = @import("builtin");
const edit_helpers = @import("edit_helpers.zig");
const fuzzy_replace = @import("fuzzy_replace.zig");
const plan = @import("plan.zig");

const Allocator = std.mem.Allocator;

pub const MAX_OUTPUT_LINES: usize = 2000;
pub const DEFAULT_MAX_LINE_BYTES: usize = 500;
pub const MAX_SINGLE_LINE_BYTES: usize = 8192;
pub const LINE_CUT_MARKER = "...";
const CUT_NOTE_MAX_LINES: usize = 5;
const MAX_EDIT_FILE_BYTES: usize = 64 * 1024 * 1024;

pub const ToolResult = struct {
    text: []const u8,
    output: []const u8,
    annotation: []const u8 = "",
    is_error: bool = false,
};

fn okResult(allocator: Allocator, text: []const u8, annotation: []const u8) !ToolResult {
    return .{
        .text = text,
        .output = try allocator.dupe(u8, text),
        .annotation = annotation,
        .is_error = false,
    };
}

fn errorResult(text: []const u8) ToolResult {
    return .{
        .text = text,
        .output = text,
        .annotation = "",
        .is_error = true,
    };
}

fn errorFmt(allocator: Allocator, comptime fmt: []const u8, args: anytype) !ToolResult {
    const text = try std.fmt.allocPrint(allocator, fmt, args);
    return errorResult(text);
}

/// Expand a leading `~` using `home`, resolve relative paths against `cwd`,
/// follow symlinks before collapsing `..`, and normalize the rest.
pub fn resolvePath(allocator: Allocator, io: std.Io, cwd: []const u8, home: ?[]const u8, raw: []const u8) ![]u8 {
    var expanded: std.ArrayList(u8) = .empty;
    defer expanded.deinit(allocator);
    if (raw.len > 0 and raw[0] == '~' and (raw.len == 1 or raw[1] == '/')) {
        if (home) |h| {
            try expanded.appendSlice(allocator, h);
            if (raw.len > 1) {
                if (expanded.items.len > 0 and expanded.items[expanded.items.len - 1] != '/') {
                    try expanded.append(allocator, '/');
                }
                try expanded.appendSlice(allocator, raw[2..]);
            }
        } else {
            try expanded.appendSlice(allocator, raw);
        }
    } else {
        try expanded.appendSlice(allocator, raw);
    }
    return plan.resolveLandingPath(allocator, io, cwd, expanded.items);
}

const CutEntry = struct {
    line: u64,
    bytes: u64,
};

const Page = struct {
    lines: []const []const u8,
    cut: []const CutEntry,
    total: u64,
};

const ScanResult = union(enum) {
    ok: Page,
    err: []const u8,
};

fn utf8DropIncompleteTail(bytes: []const u8) usize {
    var i: usize = 0;
    while (i < bytes.len) {
        const c = bytes[i];
        if (c < 0x80) {
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch return bytes.len;
        if (i + n > bytes.len) return i;
        _ = std.unicode.utf8Decode(bytes[i .. i + n]) catch return bytes.len;
        i += n;
    }
    return bytes.len;
}

const Scanner = struct {
    allocator: Allocator,
    lines: std.ArrayList([]const u8) = .empty,
    cut: std.ArrayList(CutEntry) = .empty,
    prefix: std.ArrayList(u8) = .empty,
    start: ?u64,
    max_lines: usize,
    max_line_bytes: usize,
    line_no: u64 = 0,
    line_seen: u64 = 0,
    line_ends_cr: bool = false,

    fn shouldCollect(self: *const Scanner) bool {
        const start = self.start orelse return false;
        if (self.lines.items.len >= self.max_lines) return false;
        return self.line_no + 1 >= start;
    }

    fn processSegment(self: *Scanner, seg: []const u8) !void {
        if (seg.len == 0) return;
        if (self.shouldCollect()) {
            if (self.prefix.items.len < self.max_line_bytes) {
                const room = self.max_line_bytes - self.prefix.items.len;
                const take_len = @min(room, seg.len);
                try self.prefix.appendSlice(self.allocator, seg[0..take_len]);
            }
        }
        self.line_seen += seg.len;
        self.line_ends_cr = seg[seg.len - 1] == '\r';
    }

    fn finishLine(self: *Scanner) anyerror!void {
        const line_number = self.line_no + 1;
        if (self.shouldCollect()) {
            const full_bytes: u64 = self.line_seen -
                @as(u64, if (self.line_ends_cr and self.line_seen > 0) 1 else 0);
            if (full_bytes > self.max_line_bytes) {
                const kept = utf8DropIncompleteTail(self.prefix.items);
                self.prefix.shrinkRetainingCapacity(kept);
                try self.prefix.appendSlice(self.allocator, LINE_CUT_MARKER);
                if (!std.unicode.utf8ValidateSlice(self.prefix.items)) return error.NonUtf8;
                const text = try self.allocator.dupe(u8, self.prefix.items);
                try self.lines.append(self.allocator, text);
                try self.cut.append(self.allocator, .{ .line = line_number, .bytes = full_bytes });
            } else {
                const kept_len: usize = @intCast(full_bytes);
                if (self.prefix.items.len > kept_len) self.prefix.shrinkRetainingCapacity(kept_len);
                if (!std.unicode.utf8ValidateSlice(self.prefix.items)) return error.NonUtf8;
                const text = try self.allocator.dupe(u8, self.prefix.items);
                try self.lines.append(self.allocator, text);
            }
        }
        self.prefix.clearRetainingCapacity();
        self.line_seen = 0;
        self.line_ends_cr = false;
        self.line_no += 1;
    }
};

fn scanFile(
    allocator: Allocator,
    io: std.Io,
    path: []const u8,
    start: ?u64,
    max_lines: usize,
    max_line_bytes: usize,
) !ScanResult {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
        return .{ .err = try std.fmt.allocPrint(allocator, "{s}", .{@errorName(err)}) };
    };
    defer file.close(io);

    var scanner = Scanner{
        .allocator = allocator,
        .start = start,
        .max_lines = max_lines,
        .max_line_bytes = max_line_bytes,
    };
    defer scanner.prefix.deinit(allocator);

    var buf: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = file.readPositional(io, &.{buf[0..]}, offset) catch |err| {
            return .{ .err = try std.fmt.allocPrint(allocator, "{s}", .{@errorName(err)}) };
        };
        if (n == 0) break;
        offset += n;
        var chunk: []const u8 = buf[0..n];
        while (chunk.len > 0) {
            if (std.mem.indexOfScalar(u8, chunk, '\n')) |nl| {
                scanner.processSegment(chunk[0..nl]) catch |err| return err;
                scanner.finishLine() catch |err| switch (err) {
                    error.NonUtf8 => return .{ .err = "non-utf8 content; use bash to inspect it" },
                    else => return err,
                };
                chunk = chunk[nl + 1 ..];
            } else {
                scanner.processSegment(chunk) catch |err| return err;
                break;
            }
        }
    }
    if (scanner.line_seen > 0) {
        scanner.finishLine() catch |err| switch (err) {
            error.NonUtf8 => return .{ .err = "non-utf8 content; use bash to inspect it" },
            else => return err,
        };
    }

    return .{ .ok = .{
        .lines = try scanner.lines.toOwnedSlice(allocator),
        .cut = try scanner.cut.toOwnedSlice(allocator),
        .total = scanner.line_no,
    } };
}

fn decimalDigits(n: u64) usize {
    var v = n;
    var digits: usize = 1;
    while (v >= 10) : (v /= 10) digits += 1;
    return digits;
}

fn formatReadResult(
    allocator: Allocator,
    page: Page,
    start: u64,
    max_line_bytes: usize,
    alone_gets_more: bool,
    max_single_line_bytes: usize,
) !ToolResult {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const shown = page.lines.len;
    if (shown == 0) {
        if (page.total == 0) {
            try out.appendSlice(allocator, "(empty file)");
        } else {
            const msg = try std.fmt.allocPrint(
                allocator,
                "offset {d} is past the end of the file ({d} lines)",
                .{ start, page.total },
            );
            defer allocator.free(msg);
            try out.appendSlice(allocator, msg);
        }
    } else {
        const last_nr = start + shown - 1;
        const width = decimalDigits(last_nr);
        for (page.lines, 0..) |line, i| {
            if (i > 0) try out.append(allocator, '\n');
            const nr = start + i;
            var nr_buf: [32]u8 = undefined;
            const nr_text = try std.fmt.bufPrint(&nr_buf, "{d}", .{nr});
            var pad: usize = 0;
            while (pad + nr_text.len < width) : (pad += 1) try out.append(allocator, ' ');
            try out.appendSlice(allocator, nr_text);
            try out.appendSlice(allocator, ": ");
            try out.appendSlice(allocator, line);
        }
    }

    const trunc_start = start + shown;
    if (trunc_start <= page.total) {
        const note = try std.fmt.allocPrint(
            allocator,
            "\n\n...\n\nTruncated lines: {d}-{d}. Use offset={d} to read further.",
            .{ trunc_start, page.total, trunc_start },
        );
        defer allocator.free(note);
        try out.appendSlice(allocator, note);
    }

    if (page.cut.len > 0) {
        const head = try std.fmt.allocPrint(
            allocator,
            "\n\nLines cut at {d} bytes, the `...` at their end is not in the file: ",
            .{max_line_bytes},
        );
        defer allocator.free(head);
        try out.appendSlice(allocator, head);
        const shown_cut = @min(page.cut.len, CUT_NOTE_MAX_LINES);
        for (0..shown_cut) |i| {
            if (i > 0) try out.appendSlice(allocator, ", ");
            var item_buf: [64]u8 = undefined;
            const item = try std.fmt.bufPrint(&item_buf, "{d} ({d} bytes)", .{ page.cut[i].line, page.cut[i].bytes });
            try out.appendSlice(allocator, item);
        }
        if (page.cut.len > CUT_NOTE_MAX_LINES) {
            var more_buf: [64]u8 = undefined;
            const more = try std.fmt.bufPrint(&more_buf, " and {d} more", .{page.cut.len - CUT_NOTE_MAX_LINES});
            try out.appendSlice(allocator, more);
        }
        try out.append(allocator, '.');
        if (alone_gets_more) {
            const hint = try std.fmt.allocPrint(
                allocator,
                " Read one alone (limit=1) for up to {d} bytes of it.",
                .{max_single_line_bytes},
            );
            defer allocator.free(hint);
            try out.appendSlice(allocator, hint);
        }
    }

    const text = try out.toOwnedSlice(allocator);
    const annotation = if (shown < page.total)
        try std.fmt.allocPrint(allocator, "{d} of {d} lines", .{ shown, page.total })
    else
        try std.fmt.allocPrint(allocator, "{d} lines", .{shown});
    return .{
        .text = text,
        .output = try allocator.dupe(u8, text),
        .annotation = annotation,
        .is_error = false,
    };
}

pub fn readTool(
    allocator: Allocator,
    io: std.Io,
    cwd: []const u8,
    home: ?[]const u8,
    raw_path: []const u8,
    offset: i64,
    limit: i64,
) !ToolResult {
    const path = try resolvePath(allocator, io, cwd, home, raw_path);
    return readResolved(allocator, io, path, offset, limit);
}

pub fn readResolved(
    allocator: Allocator,
    io: std.Io,
    path: []const u8,
    offset: i64,
    limit: i64,
) !ToolResult {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            return errorFmt(allocator, "error: path not found: {s}", .{path});
        },
        else => return errorFmt(allocator, "read error: {s}", .{@errorName(err)}),
    };
    if (stat.kind == .directory) {
        return errorResult("error: path is a directory; use bash to list it");
    }
    if (stat.kind != .file) {
        return errorResult("error: path is not a regular file");
    }

    const max_line_bytes: usize = if (limit == 1) MAX_SINGLE_LINE_BYTES else DEFAULT_MAX_LINE_BYTES;
    const alone_gets_more = limit != 1;

    var start: u64 = 1;
    if (offset >= 0) {
        start = @intCast(@max(offset, 1));
    } else {
        const count_result = try scanFile(allocator, io, path, null, 0, 0);
        const total = switch (count_result) {
            .err => |message| return errorFmt(allocator, "read error: {s}", .{message}),
            .ok => |page| page.total,
        };
        const total_i: i128 = @intCast(total);
        var start_i: i128 = total_i + @as(i128, offset) + 1;
        if (start_i < 1) start_i = 1;
        start = @intCast(start_i);
    }

    const max_lines: usize = blk: {
        if (limit > 0) {
            const lim: u64 = @intCast(limit);
            break :blk @intCast(@min(lim, @as(u64, MAX_OUTPUT_LINES)));
        }
        break :blk MAX_OUTPUT_LINES;
    };

    const page_result = try scanFile(allocator, io, path, start, max_lines, max_line_bytes);
    const page = switch (page_result) {
        .err => |message| return errorFmt(allocator, "read error: {s}", .{message}),
        .ok => |page| page,
    };
    return formatReadResult(
        allocator,
        page,
        start,
        max_line_bytes,
        alone_gets_more,
        MAX_SINGLE_LINE_BYTES,
    );
}

const PreservedPayload = struct {
    data: []const u8,
    owned: ?[]u8 = null,
};

fn preserveTrailingNewline(
    allocator: Allocator,
    io: std.Io,
    path: []const u8,
    content: []const u8,
) !PreservedPayload {
    if (content.len == 0) return .{ .data = content };
    if (content[content.len - 1] == '\n') return .{ .data = content };
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return .{ .data = content };
    if (stat.kind != .file or stat.size == 0) return .{ .data = content };
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return .{ .data = content };
    defer file.close(io);
    var last: [1]u8 = undefined;
    const n = file.readPositional(io, &.{last[0..]}, stat.size - 1) catch return .{ .data = content };
    if (n == 1 and last[0] == '\n') {
        const combined = try std.mem.concat(allocator, u8, &.{ content, "\n" });
        return .{ .data = combined, .owned = combined };
    }
    return .{ .data = content };
}

var append_mutex: std.Io.Mutex = .init;

fn writeFileAtomic(io: std.Io, path: []const u8, data: []const u8) !void {
    var permissions: ?std.Io.File.Permissions = null;
    if (std.Io.Dir.cwd().statFile(io, path, .{})) |stat| {
        if (stat.kind == .file) permissions = stat.permissions;
    } else |_| {}
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{
        .permissions = permissions orelse .default_file,
        .replace = true,
    });
    defer atomic.deinit(io);
    if (permissions) |mode| try atomic.file.setPermissions(io, mode);
    try atomic.file.writeStreamingAll(io, data);
    try atomic.replace(io);
}

pub fn writeTool(
    allocator: Allocator,
    io: std.Io,
    cwd: []const u8,
    home: ?[]const u8,
    raw_path: []const u8,
    content: []const u8,
    append: bool,
    plan_path: ?[]const u8,
) !ToolResult {
    const path = try resolvePath(allocator, io, cwd, home, raw_path);
    return writeResolved(allocator, io, cwd, path, content, append, plan_path);
}

pub fn writeResolved(
    allocator: Allocator,
    io: std.Io,
    cwd: []const u8,
    path: []const u8,
    content: []const u8,
    append: bool,
    plan_path: ?[]const u8,
) !ToolResult {
    if (plan_path) |pp| {
        if (!plan.samePlanPath(allocator, io, cwd, path, pp)) {
            return errorResult(plan.PLAN_WRITE_RESTRICTED);
        }
    }

    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) {
            std.Io.Dir.cwd().createDirPath(io, parent) catch |err| {
                return errorFmt(allocator, "write error: {s}", .{@errorName(err)});
            };
        }
    }

    var payload = PreservedPayload{ .data = content };
    if (!append) {
        payload = try preserveTrailingNewline(allocator, io, path, content);
    }
    defer if (payload.owned) |owned| allocator.free(owned);

    if (append) {
        if (std.Io.Dir.cwd().statFile(io, path, .{})) |stat| {
            if (stat.kind != .file) return errorResult("error: path is not a regular file");
        } else |_| {}
        append_mutex.lockUncancelable(io);
        defer append_mutex.unlock(io);
        var file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch |err| {
            return errorFmt(allocator, "write error: {s}", .{@errorName(err)});
        };
        defer file.close(io);
        const len = file.length(io) catch |err| {
            return errorFmt(allocator, "write error: {s}", .{@errorName(err)});
        };
        file.writePositionalAll(io, payload.data, len) catch |err| {
            return errorFmt(allocator, "write error: {s}", .{@errorName(err)});
        };
    } else {
        writeFileAtomic(io, path, payload.data) catch |err| {
            return errorFmt(allocator, "write error: {s}", .{@errorName(err)});
        };
    }

    var message: std.ArrayList(u8) = .empty;
    errdefer message.deinit(allocator);
    if (append) {
        const head = try std.fmt.allocPrint(allocator, "appended {d} bytes to {s}", .{ payload.data.len, path });
        defer allocator.free(head);
        try message.appendSlice(allocator, head);
        if (std.Io.Dir.cwd().statFile(io, path, .{})) |stat| {
            const tail = try std.fmt.allocPrint(allocator, " (file now {d} bytes)", .{stat.size});
            defer allocator.free(tail);
            try message.appendSlice(allocator, tail);
        } else |_| {}
    } else {
        const head = try std.fmt.allocPrint(allocator, "wrote {d} bytes to {s}", .{ payload.data.len, path });
        defer allocator.free(head);
        try message.appendSlice(allocator, head);
    }
    const text = try message.toOwnedSlice(allocator);
    const annotation = try std.fmt.allocPrint(allocator, "{d} bytes", .{payload.data.len});
    return .{
        .text = text,
        .output = try allocator.dupe(u8, text),
        .annotation = annotation,
        .is_error = false,
    };
}

const FuzzyCtx = struct {
    old: []const u8,
    new: []const u8,
    replace_all: bool,
    approximate: bool = false,
    count: usize = 0,
    applied: []const fuzzy_replace.Applied = &.{},
};

fn fuzzyTransform(ctx: *FuzzyCtx, allocator: Allocator, content: []const u8) anyerror!edit_helpers.TransformResult {
    const res = try fuzzy_replace.replace(allocator, content, ctx.old, ctx.new, ctx.replace_all);
    switch (res) {
        .err => |message| return .{ .err = message },
        .ok => |ok| {
            ctx.approximate = ok.approximate;
            ctx.count = ok.count;
            ctx.applied = ok.applied;
            return .{ .ok = ok.content };
        },
    }
}

pub fn editTool(
    allocator: Allocator,
    io: std.Io,
    cwd: []const u8,
    home: ?[]const u8,
    raw_path: []const u8,
    old_string: []const u8,
    new_string: []const u8,
    replace_all: bool,
    plan_path: ?[]const u8,
) !ToolResult {
    const path = try resolvePath(allocator, io, cwd, home, raw_path);
    return editResolved(allocator, io, cwd, path, old_string, new_string, replace_all, plan_path);
}

pub fn editResolved(
    allocator: Allocator,
    io: std.Io,
    cwd: []const u8,
    path: []const u8,
    old_string: []const u8,
    new_string: []const u8,
    replace_all: bool,
    plan_path: ?[]const u8,
) !ToolResult {
    if (plan_path) |pp| {
        if (!plan.samePlanPath(allocator, io, cwd, path, pp)) {
            return errorResult(plan.PLAN_WRITE_RESTRICTED);
        }
    }

    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
        return errorFmt(allocator, "read error: {s}", .{@errorName(err)});
    };
    if (stat.kind != .file) {
        return errorResult("error: path is not a regular file");
    }

    const before = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(MAX_EDIT_FILE_BYTES)) catch |err| {
        return errorFmt(allocator, "read error: {s}", .{@errorName(err)});
    };
    defer allocator.free(before);
    if (!std.unicode.utf8ValidateSlice(before)) {
        return errorResult("read error: non-utf8 content; use bash to inspect it");
    }

    var ctx = FuzzyCtx{ .old = old_string, .new = new_string, .replace_all = replace_all };
    const transformed = try edit_helpers.preserveLineEndings(allocator, before, &ctx, fuzzyTransform);
    const after = switch (transformed) {
        .err => |message| return errorResult(message),
        .ok => |content| content,
    };
    defer allocator.free(after);

    writeFileAtomic(io, path, after) catch |err| {
        return errorFmt(allocator, "write error: {s}", .{@errorName(err)});
    };

    const shift = try edit_helpers.shiftNote(allocator, before, after);
    var summary: std.ArrayList(u8) = .empty;
    errdefer summary.deinit(allocator);
    try summary.appendSlice(allocator, "edited ");
    try summary.appendSlice(allocator, path);
    if (ctx.approximate) {
        try summary.appendSlice(
            allocator,
            "; old_string matched approximately. Re-read the file before editing it again",
        );
    }
    if (shift) |shift_text| {
        try summary.appendSlice(allocator, "; ");
        try summary.appendSlice(allocator, shift_text);
    }
    const text = try summary.toOwnedSlice(allocator);
    const blocks = try allocator.alloc(edit_helpers.DiffBlock, ctx.applied.len);
    for (ctx.applied, 0..) |span, i| {
        blocks[i] = .{ .old = span.old, .new = span.new };
    }
    const annotation = try edit_helpers.diffStat(allocator, blocks);
    return .{
        .text = text,
        .output = try allocator.dupe(u8, text),
        .annotation = annotation,
        .is_error = false,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn tempPath(allocator: Allocator, tmp: *testing.TmpDir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    return allocator.dupe(u8, buf[0..n]);
}

test "file tools path resolution expands tilde resolves relative and normalizes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    try testing.expectEqualStrings("/xhome/u", try resolvePath(arena, io, "/xwork", "/xhome/u", "~"));
    try testing.expectEqualStrings("/xhome/u/a/b", try resolvePath(arena, io, "/xwork", "/xhome/u", "~/a/b"));
    try testing.expectEqualStrings("/xwork/src/main.zig", try resolvePath(arena, io, "/xwork", "/xhome/u", "src/main.zig"));
    try testing.expectEqualStrings("/xwork/other/x", try resolvePath(arena, io, "/xwork", "/xhome/u", "src/../other/./x"));
    try testing.expectEqualStrings("/xabs/x", try resolvePath(arena, io, "/xwork", "/xhome/u", "/xabs/../xabs/x"));
    try testing.expectEqualStrings("/xwork/~tilde/file", try resolvePath(arena, io, "/xwork", "/xhome/u", "~tilde/file"));
}

test "file tools path resolution follows symlinks before collapsing dotdot" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(arena, &tmp);
    try tmp.dir.createDirPath(io, "real/sub");
    try tmp.dir.symLink(io, "real/sub", "link", .{ .is_directory = true });

    const resolved = try resolvePath(arena, io, root, null, "link/../file.txt");
    const expected = try std.fs.path.join(arena, &.{ root, "real", "file.txt" });
    try testing.expectEqualStrings(expected, resolved);
}

test "file tools read aligns line numbers and handles offsets" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "line 1\nline 2\nline 3\nline 4\nline 5\n" });
    const root = try tempPath(arena, &tmp);
    const path = try std.fs.path.join(arena, &.{ root, "log.txt" });

    const page = try readTool(arena, io, "/work", "/home/u", path, 1, 2);
    try testing.expect(!page.is_error);
    try testing.expectEqualStrings("1: line 1\n2: line 2\n\n...\n\nTruncated lines: 3-5. Use offset=3 to read further.", page.text);
    try testing.expectEqualStrings("2 of 5 lines", page.annotation);

    const neg = try readTool(arena, io, "/work", "/home/u", path, -3, 2);
    try testing.expectEqualStrings("3: line 3\n4: line 4\n\n...\n\nTruncated lines: 5-5. Use offset=5 to read further.", neg.text);

    const neg_all = try readTool(arena, io, "/work", "/home/u", path, -3, 0);
    try testing.expectEqualStrings("3: line 3\n4: line 4\n5: line 5", neg_all.text);
    try testing.expectEqualStrings("3 of 5 lines", neg_all.annotation);

    const past = try readTool(arena, io, "/work", "/home/u", path, 100, 10);
    try testing.expect(!past.is_error);
    try testing.expectEqualStrings("offset 100 is past the end of the file (5 lines)", past.text);
}

test "file tools read empty files invalid utf8 long lines and errors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tempPath(arena, &tmp);

    try tmp.dir.writeFile(io, .{ .sub_path = "empty.txt", .data = "" });
    const empty_path = try std.fs.path.join(arena, &.{ root, "empty.txt" });
    const empty = try readTool(arena, io, "/work", "/home/u", empty_path, 1, 0);
    try testing.expectEqualStrings("(empty file)", empty.text);
    try testing.expectEqualStrings("0 lines", empty.annotation);

    try tmp.dir.writeFile(io, .{ .sub_path = "bad.txt", .data = "ok\n\xff\xfe\n" });
    const bad_path = try std.fs.path.join(arena, &.{ root, "bad.txt" });
    const bad = try readTool(arena, io, "/work", "/home/u", bad_path, 1, 0);
    try testing.expect(bad.is_error);
    try testing.expectEqualStrings("read error: non-utf8 content; use bash to inspect it", bad.text);

    const long_line = try arena.alloc(u8, 9000);
    for (long_line, 0..) |*c, i| c.* = if (i < 8999) 'x' else 'y';
    const long_content = try std.mem.concat(arena, u8, &.{ "short\n", long_line, "\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "long.txt", .data = long_content });
    const long_path = try std.fs.path.join(arena, &.{ root, "long.txt" });

    const cut = try readTool(arena, io, "/work", "/home/u", long_path, 2, 1);
    const expected_cut = try std.mem.concat(arena, u8, &.{
        "2: ",
        long_line[0..MAX_SINGLE_LINE_BYTES],
        "...\n\nLines cut at 8192 bytes, the `...` at their end is not in the file: 2 (9000 bytes).",
    });
    try testing.expectEqualStrings(expected_cut, cut.text);

    const page_cut = try readTool(arena, io, "/work", "/home/u", long_path, 1, 2);
    try testing.expect(std.mem.indexOf(u8, page_cut.text, "Lines cut at 500 bytes") != null);
    try testing.expect(std.mem.indexOf(u8, page_cut.text, "Read one alone (limit=1) for up to 8192 bytes of it.") != null);

    const missing = try readTool(arena, io, "/work", "/home/u", try std.fs.path.join(arena, &.{ root, "nope.txt" }), 1, 0);
    try testing.expect(missing.is_error);
    try testing.expect(std.mem.startsWith(u8, missing.text, "error: path not found: "));

    const dir_res = try readTool(arena, io, "/work", "/home/u", root, 1, 0);
    try testing.expect(dir_res.is_error);
    try testing.expectEqualStrings("error: path is a directory; use bash to list it", dir_res.text);

    const dev_null = try readTool(arena, io, "/work", "/home/u", "/dev/null", 1, 0);
    try testing.expect(dev_null.is_error);
    try testing.expectEqualStrings("error: path is not a regular file", dev_null.text);
}

test "file tools write creates parents appends preserves newline and guard" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tempPath(arena, &tmp);
    const nested = try std.fs.path.join(arena, &.{ root, "a", "b", "c.txt" });

    const created = try writeTool(arena, io, root, "/home/u", nested, "hello", false, null);
    try testing.expect(!created.is_error);
    try testing.expect(std.mem.startsWith(u8, created.text, "wrote 5 bytes to "));
    try testing.expectEqualStrings("5 bytes", created.annotation);
    var buf: [64]u8 = undefined;
    const data = try tmp.dir.readFile(io, "a/b/c.txt", &buf);
    try testing.expectEqualStrings("hello", data);

    const appended = try writeTool(arena, io, root, "/home/u", nested, " world", true, null);
    try testing.expect(!appended.is_error);
    try testing.expect(std.mem.startsWith(u8, appended.text, "appended 6 bytes to "));
    try testing.expect(std.mem.endsWith(u8, appended.text, "(file now 11 bytes)"));
    const after_append = try tmp.dir.readFile(io, "a/b/c.txt", &buf);
    try testing.expectEqualStrings("hello world", after_append);

    try tmp.dir.writeFile(io, .{ .sub_path = "nl.txt", .data = "alpha\n" });
    const nl_path = try std.fs.path.join(arena, &.{ root, "nl.txt" });
    _ = try writeTool(arena, io, root, "/home/u", nl_path, "beta", false, null);
    const preserved = try tmp.dir.readFile(io, "nl.txt", &buf);
    try testing.expectEqualStrings("beta\n", preserved);

    const rel = try writeTool(arena, io, root, "/home/u", "rel.txt", "", false, null);
    try testing.expect(!rel.is_error);
    try testing.expectEqualStrings("0 bytes", rel.annotation);
    const rel_data = try tmp.dir.readFile(io, "rel.txt", &buf);
    try testing.expectEqualStrings("", rel_data);

    const append_dir = try writeTool(arena, io, root, "/home/u", root, "x", true, null);
    try testing.expect(append_dir.is_error);
    try testing.expectEqualStrings("error: path is not a regular file", append_dir.text);
    const append_dev = try writeTool(arena, io, root, "/home/u", "/dev/null", "x", true, null);
    try testing.expect(append_dev.is_error);
    try testing.expectEqualStrings("error: path is not a regular file", append_dev.text);
}

test "file tools overwrite and edit preserve existing file permissions" {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tempPath(arena, &tmp);
    const path = try std.fs.path.join(arena, &.{ root, "mode.txt" });
    try tmp.dir.writeFile(io, .{ .sub_path = "mode.txt", .data = "data\n" });
    const mode = std.Io.File.Permissions.fromMode(0o640);
    try std.Io.Dir.cwd().setFilePermissions(io, path, mode, .{});
    const expected_mode = mode.toMode() & 0o777;

    const overwritten = try writeTool(arena, io, root, "/home/u", path, "updated", false, null);
    try testing.expect(!overwritten.is_error);
    const after_write = try std.Io.Dir.cwd().statFile(io, path, .{});
    try testing.expectEqual(expected_mode, after_write.permissions.toMode() & 0o777);

    const edited = try editTool(arena, io, root, "/home/u", path, "updated", "edited", false, null);
    try testing.expect(!edited.is_error);
    const after_edit = try std.Io.Dir.cwd().statFile(io, path, .{});
    try testing.expectEqual(expected_mode, after_edit.permissions.toMode() & 0o777);
}

test "file tools write and edit respect the active plan guard" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tempPath(arena, &tmp);
    const plan_file = try std.fs.path.join(arena, &.{ root, "plan.md" });
    const other = try std.fs.path.join(arena, &.{ root, "other.txt" });

    const blocked_w = try writeTool(arena, io, root, "/home/u", other, "x", false, plan_file);
    try testing.expect(blocked_w.is_error);
    try testing.expectEqualStrings("write restricted to plan file in plan mode", blocked_w.text);

    const allowed_w = try writeTool(arena, io, root, "/home/u", plan_file, "old\n", false, plan_file);
    try testing.expect(!allowed_w.is_error);
    const blocked_e = try editTool(arena, io, root, "/home/u", other, "a", "b", false, plan_file);
    try testing.expect(blocked_e.is_error);
    try testing.expectEqualStrings("write restricted to plan file in plan mode", blocked_e.text);
    const allowed_e = try editTool(arena, io, root, "/home/u", plan_file, "old", "new", false, plan_file);
    try testing.expect(!allowed_e.is_error);
}

test "file tools edit fuzzy crlf shift stats and errors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tempPath(arena, &tmp);

    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "a\nb\nc\nd\n" });
    const path = try std.fs.path.join(arena, &.{ root, "f.txt" });
    const edited = try editTool(arena, io, root, "/home/u", path, "b", "X\nY", false, null);
    try testing.expect(!edited.is_error);
    try testing.expect(std.mem.startsWith(u8, edited.text, "edited "));
    try testing.expect(std.mem.indexOf(u8, edited.text, "lines after 2 shifted by +1") != null);
    try testing.expectEqualStrings("+2 -1", edited.annotation);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("a\nX\nY\nc\nd\n", try tmp.dir.readFile(io, "f.txt", &buf));

    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = "fn f() {\r\n    a();\r\n}\r\n" });
    const crlf_path = try std.fs.path.join(arena, &.{ root, "crlf.txt" });
    const crlf = try editTool(arena, io, root, "/home/u", crlf_path, "    a();", "    b();\n    c();", false, null);
    try testing.expect(!crlf.is_error);
    try testing.expectEqualStrings("fn f() {\r\n    b();\r\n    c();\r\n}\r\n", try tmp.dir.readFile(io, "crlf.txt", &buf));

    const no_match_before = try arena.dupe(u8, try tmp.dir.readFile(io, "f.txt", &buf));
    const no_match = try editTool(arena, io, root, "/home/u", path, "Z", "Q", false, null);
    try testing.expect(no_match.is_error);
    try testing.expectEqualStrings(fuzzy_replace.NO_MATCH, no_match.text);
    try testing.expectEqualStrings(no_match_before, try tmp.dir.readFile(io, "f.txt", &buf));

    try tmp.dir.writeFile(io, .{ .sub_path = "dup.txt", .data = "dup\ndup\n" });
    const dup_path = try std.fs.path.join(arena, &.{ root, "dup.txt" });
    const multiple = try editTool(arena, io, root, "/home/u", dup_path, "dup", "z", false, null);
    try testing.expect(multiple.is_error);
    try testing.expectEqualStrings(fuzzy_replace.MULTIPLE_MATCHES, multiple.text);

    const empty_old = try editTool(arena, io, root, "/home/u", path, "", "z", false, null);
    try testing.expect(empty_old.is_error);
    try testing.expectEqualStrings(fuzzy_replace.EMPTY_OLD_STRING, empty_old.text);

    const non_regular = try editTool(arena, io, root, "/home/u", "/dev/null", "a", "b", false, null);
    try testing.expect(non_regular.is_error);
    try testing.expectEqualStrings("error: path is not a regular file", non_regular.text);

    try tmp.dir.writeFile(io, .{ .sub_path = "approx.txt", .data = "fn h() {\n    validate();\n    process();\n    save();\n    log();\n    respond();\n}" });
    const approx_path = try std.fs.path.join(arena, &.{ root, "approx.txt" });
    const approx = try editTool(
        arena,
        io,
        root,
        "/home/u",
        approx_path,
        "fn h() {\n    validate();\n    WRONG();\n    save();\n    log();\n    respond();\n}",
        "fn h() {\n    validate();\n    fixed();\n    save();\n    log();\n    respond();\n}",
        false,
        null,
    );
    try testing.expect(!approx.is_error);
    try testing.expect(std.mem.indexOf(u8, approx.text, "matched approximately. Re-read the file before editing it again") != null);

    try tmp.dir.writeFile(io, .{ .sub_path = "escaping.txt", .data = "say(\"a\")\n" });
    const escaping_path = try std.fs.path.join(arena, &.{ root, "escaping.txt" });
    const escaping = try editTool(
        arena,
        io,
        root,
        "/home/u",
        escaping_path,
        "say(\\\"a\\\")",
        "say(\\\"x\\ny\\\")",
        false,
        null,
    );
    try testing.expect(!escaping.is_error);
    try testing.expectEqualStrings("+2 -1", escaping.annotation);
    try testing.expectEqualStrings("say(\"x\ny\")\n", try tmp.dir.readFile(io, "escaping.txt", &buf));
}
