const std = @import("std");

/// Minimal output abstraction so tests can capture stdout/stderr.
pub const Output = struct {
    ctx: ?*anyopaque = null,
    write_out_fn: *const fn (ctx: ?*anyopaque, data: []const u8) anyerror!void = noop,
    write_err_fn: *const fn (ctx: ?*anyopaque, data: []const u8) anyerror!void = noop,

    fn noop(_: ?*anyopaque, _: []const u8) anyerror!void {}

    pub fn writeOut(self: Output, data: []const u8) !void {
        try self.write_out_fn(self.ctx, data);
    }

    pub fn writeErr(self: Output, data: []const u8) !void {
        try self.write_err_fn(self.ctx, data);
    }

    pub fn printlnOut(self: Output, data: []const u8) !void {
        try self.writeOut(data);
        try self.writeOut("\n");
    }

    pub fn printlnErr(self: Output, data: []const u8) !void {
        try self.writeErr(data);
        try self.writeErr("\n");
    }

    pub fn printOutAlloc(self: Output, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
        const text = try std.fmt.allocPrint(allocator, fmt, args);
        defer allocator.free(text);
        try self.writeOut(text);
    }

    pub fn printErrAlloc(self: Output, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
        const text = try std.fmt.allocPrint(allocator, fmt, args);
        defer allocator.free(text);
        try self.writeErr(text);
    }

    pub fn printlnOutAlloc(self: Output, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
        try self.printOutAlloc(allocator, fmt ++ "\n", args);
    }

    pub fn printlnErrAlloc(self: Output, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
        try self.printErrAlloc(allocator, fmt ++ "\n", args);
    }
};

pub const Capture = struct {
    allocator: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    err: std.ArrayList(u8) = .empty,
    is_tty: bool = false,

    pub fn init(allocator: std.mem.Allocator) Capture {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Capture) void {
        self.out.deinit(self.allocator);
        self.err.deinit(self.allocator);
    }

    pub fn reset(self: *Capture) void {
        self.out.clearRetainingCapacity();
        self.err.clearRetainingCapacity();
    }

    pub fn output(self: *Capture) Output {
        return .{
            .ctx = self,
            .write_out_fn = writeOutFn,
            .write_err_fn = writeErrFn,
        };
    }

    fn writeOutFn(ctx: ?*anyopaque, data: []const u8) anyerror!void {
        const self: *Capture = @ptrCast(@alignCast(ctx.?));
        try self.out.appendSlice(self.allocator, data);
    }

    fn writeErrFn(ctx: ?*anyopaque, data: []const u8) anyerror!void {
        const self: *Capture = @ptrCast(@alignCast(ctx.?));
        try self.err.appendSlice(self.allocator, data);
    }

    pub fn stdoutText(self: *const Capture) []const u8 {
        return self.out.items;
    }

    pub fn stderrText(self: *const Capture) []const u8 {
        return self.err.items;
    }
};

pub const ReadResult = union(enum) {
    ok: []u8,
    missing,
    unreadable,
    invalid_utf8: usize,
};

pub const EntryKind = enum { file, directory, other };

pub const DirEntry = struct {
    name: []const u8,
    kind: EntryKind,
    symlink: bool = false,
};

pub const ListResult = union(enum) {
    ok: []DirEntry,
    missing,
    unreadable,
};

pub const Fs = struct {
    ctx: ?*anyopaque = null,
    exists_fn: *const fn (ctx: ?*anyopaque, path: []const u8) bool,
    read_text_fn: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ReadResult,
    list_dir_fn: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ListResult,
    is_symlink_fn: *const fn (ctx: ?*anyopaque, path: []const u8) bool,

    pub fn exists(self: Fs, path: []const u8) bool {
        return self.exists_fn(self.ctx, path);
    }

    pub fn isSymlink(self: Fs, path: []const u8) bool {
        return self.is_symlink_fn(self.ctx, path);
    }

    pub fn readText(self: Fs, allocator: std.mem.Allocator, path: []const u8) ReadResult {
        return self.read_text_fn(self.ctx, allocator, path);
    }

    pub fn listDir(self: Fs, allocator: std.mem.Allocator, path: []const u8) ListResult {
        return self.list_dir_fn(self.ctx, allocator, path);
    }
};

pub const HostFs = struct {
    io: std.Io,

    pub fn init(io: std.Io) HostFs {
        return .{ .io = io };
    }

    pub fn fs(self: *HostFs) Fs {
        return .{
            .ctx = self,
            .exists_fn = existsFn,
            .read_text_fn = readTextFn,
            .list_dir_fn = listDirFn,
            .is_symlink_fn = isSymlinkFn,
        };
    }

    fn existsFn(ctx: ?*anyopaque, path: []const u8) bool {
        const self: *HostFs = @ptrCast(@alignCast(ctx.?));
        std.Io.Dir.cwd().access(self.io, path, .{}) catch return false;
        return true;
    }

    fn readTextFn(ctx: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ReadResult {
        const self: *HostFs = @ptrCast(@alignCast(ctx.?));
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return .missing,
            else => return .unreadable,
        };
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            const at = utf8ErrorOffset(bytes);
            allocator.free(bytes);
            return .{ .invalid_utf8 = at };
        }
        return .{ .ok = bytes };
    }

    fn isSymlinkFn(ctx: ?*anyopaque, path: []const u8) bool {
        const self: *HostFs = @ptrCast(@alignCast(ctx.?));
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch return false;
        return stat.kind == .sym_link;
    }

    fn listDirFn(ctx: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ListResult {
        const self: *HostFs = @ptrCast(@alignCast(ctx.?));
        var dir = std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return .missing,
            error.NotDir => return .unreadable,
            else => return .unreadable,
        };
        defer dir.close(self.io);
        var entries: std.ArrayList(DirEntry) = .empty;
        var iterator = dir.iterate();
        while (iterator.next(self.io) catch return .unreadable) |entry| {
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            var kind: EntryKind = switch (entry.kind) {
                .file => .file,
                .directory => .directory,
                else => .other,
            };
            var is_symlink = false;
            if (entry.kind == .sym_link) {
                is_symlink = true;
                if (std.fs.path.join(allocator, &.{ path, entry.name })) |child| {
                    defer allocator.free(child);
                    if (std.Io.Dir.cwd().statFile(self.io, child, .{ .follow_symlinks = true })) |stat| {
                        kind = switch (stat.kind) {
                            .file => .file,
                            .directory => .directory,
                            else => .other,
                        };
                    } else |_| {}
                } else |_| {}
            }
            const name = allocator.dupe(u8, entry.name) catch return .unreadable;
            entries.append(allocator, .{ .name = name, .kind = kind, .symlink = is_symlink }) catch return .unreadable;
        }
        sortDirEntries(allocator, entries.items);
        const slice = entries.toOwnedSlice(allocator) catch return .unreadable;
        return .{ .ok = slice };
    }
};

fn sortDirEntries(allocator: std.mem.Allocator, entries: []DirEntry) void {
    _ = allocator;
    std.mem.sort(DirEntry, entries, {}, struct {
        fn lessThan(_: void, a: DirEntry, b: DirEntry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);
}

pub fn utf8ErrorOffset(bytes: []const u8) usize {
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return i;
        if (i + n > bytes.len) return i;
        _ = std.unicode.utf8Decode(bytes[i .. i + n]) catch return i;
        i += n;
    }
    return bytes.len;
}

pub const MemFs = struct {
    allocator: std.mem.Allocator,
    files: std.StringHashMap([]u8),
    dirs: std.StringHashMap(void),

    pub fn init(allocator: std.mem.Allocator) MemFs {
        return .{
            .allocator = allocator,
            .files = std.StringHashMap([]u8).init(allocator),
            .dirs = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *MemFs) void {
        var it = self.files.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.files.deinit();
        var dit = self.dirs.iterator();
        while (dit.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.dirs.deinit();
    }

    pub fn fs(self: *MemFs) Fs {
        return .{
            .ctx = self,
            .exists_fn = existsFn,
            .read_text_fn = readTextFn,
            .list_dir_fn = listDirFn,
            .is_symlink_fn = memIsSymlinkFn,
        };
    }

    fn memIsSymlinkFn(_: ?*anyopaque, _: []const u8) bool {
        return false;
    }

    fn normPath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{path});
    }

    pub fn makeDirAll(self: *MemFs, path: []const u8) !void {
        var current: []const u8 = if (path.len == 0) "/" else path;
        while (current.len > 1 and current[current.len - 1] == '/') current = current[0 .. current.len - 1];
        if (current.len == 0) current = "/";
        // Add all ancestors too.
        var buf: [4096]u8 = undefined;
        var acc_len: usize = 0;
        var i: usize = 0;
        if (current.len > 0 and current[0] == '/') {
            buf[acc_len] = '/';
            acc_len += 1;
            i = 1;
        }
        while (i <= current.len) : (i += 1) {
            if (i == current.len or current[i] == '/') {
                if (acc_len > 0 and !(acc_len == 1 and buf[0] == '/')) {
                    const p = try self.allocator.dupe(u8, buf[0..acc_len]);
                    const gop = try self.dirs.getOrPut(p);
                    if (gop.found_existing) self.allocator.free(p);
                }
                if (i < current.len and acc_len < buf.len) {
                    buf[acc_len] = '/';
                    acc_len += 1;
                }
            } else if (acc_len < buf.len) {
                buf[acc_len] = current[i];
                acc_len += 1;
            }
        }
    }

    pub fn writeText(self: *MemFs, path: []const u8, text: []const u8) !void {
        try self.write(path, text);
    }

    pub fn write(self: *MemFs, path: []const u8, bytes: []const u8) !void {
        const p = try normPath(self.allocator, path);
        const gop = try self.files.getOrPut(p);
        if (gop.found_existing) {
            self.allocator.free(gop.value_ptr.*);
            self.allocator.free(p);
        }
        gop.value_ptr.* = try self.allocator.dupe(u8, bytes);
    }

    fn existsFn(ctx: ?*anyopaque, path: []const u8) bool {
        const self: *MemFs = @ptrCast(@alignCast(ctx.?));
        if (self.files.contains(path)) return true;
        if (self.dirs.contains(path)) return true;
        return false;
    }

    fn readTextFn(ctx: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ReadResult {
        const self: *MemFs = @ptrCast(@alignCast(ctx.?));
        if (self.dirs.contains(path)) return .unreadable;
        if (self.files.get(path)) |bytes| {
            if (!std.unicode.utf8ValidateSlice(bytes)) {
                return .{ .invalid_utf8 = utf8ErrorOffset(bytes) };
            }
            return .{ .ok = allocator.dupe(u8, bytes) catch return .unreadable };
        }
        return .missing;
    }

    fn listDirFn(ctx: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ListResult {
        const self: *MemFs = @ptrCast(@alignCast(ctx.?));
        var dir = path;
        if (dir.len == 0) dir = "/";
        while (dir.len > 1 and dir[dir.len - 1] == '/') dir = dir[0 .. dir.len - 1];
        if (self.files.contains(dir) and !self.dirs.contains(dir)) return .unreadable;

        var prefix_buf: [4096]u8 = undefined;
        const prefix: []const u8 = if (dir.len == 1 and dir[0] == '/')
            "/"
        else blk: {
            if (dir.len + 1 > prefix_buf.len) return .unreadable;
            @memcpy(prefix_buf[0..dir.len], dir);
            prefix_buf[dir.len] = '/';
            break :blk prefix_buf[0 .. dir.len + 1];
        };

        var names: std.StringHashMap(EntryKind) = std.StringHashMap(EntryKind).init(allocator);
        var found_dir = self.dirs.contains(dir);
        var fit = self.files.iterator();
        while (fit.next()) |entry| {
            const child = directChild(prefix, entry.key_ptr.*) orelse continue;
            found_dir = true;
            if (child.kind == .file) {
                names.put(child.name, .file) catch return .unreadable;
            } else {
                names.put(child.name, .directory) catch return .unreadable;
            }
        }
        var dit = self.dirs.iterator();
        while (dit.next()) |entry| {
            if (std.mem.eql(u8, entry.key_ptr.*, dir)) continue;
            const child = directChild(prefix, entry.key_ptr.*) orelse continue;
            found_dir = true;
            const gop = names.getOrPut(child.name) catch return .unreadable;
            if (!gop.found_existing) gop.value_ptr.* = .directory;
        }
        if (!found_dir) return .missing;
        var entries: std.ArrayList(DirEntry) = .empty;
        var nit = names.iterator();
        while (nit.next()) |entry| {
            const name = allocator.dupe(u8, entry.key_ptr.*) catch return .unreadable;
            entries.append(allocator, .{ .name = name, .kind = entry.value_ptr.* }) catch return .unreadable;
        }
        sortDirEntries(allocator, entries.items);
        const slice = entries.toOwnedSlice(allocator) catch return .unreadable;
        return .{ .ok = slice };
    }
};

fn directChild(prefix: []const u8, path: []const u8) ?struct { name: []const u8, kind: EntryKind } {
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const rest = path[prefix.len..];
    if (rest.len == 0) return null;
    const slash = std.mem.findScalar(u8, rest, '/') orelse return .{ .name = rest, .kind = .file };
    if (slash == 0) return null;
    return .{ .name = rest[0..slash], .kind = .directory };
}

pub const Env = struct {
    ctx: ?*anyopaque = null,
    get_fn: *const fn (ctx: ?*anyopaque, key: []const u8) ?[]const u8,

    pub fn get(self: Env, key: []const u8) ?[]const u8 {
        return self.get_fn(self.ctx, key);
    }
};

pub const EnvMap = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMap([]const u8),

    pub fn init(allocator: std.mem.Allocator) EnvMap {
        return .{ .allocator = allocator, .map = std.StringHashMap([]const u8).init(allocator) };
    }

    pub fn deinit(self: *EnvMap) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.map.deinit();
    }

    pub fn put(self: *EnvMap, key: []const u8, value: []const u8) !void {
        const k = try self.allocator.dupe(u8, key);
        const v = try self.allocator.dupe(u8, value);
        const gop = try self.map.getOrPut(k);
        if (gop.found_existing) {
            self.allocator.free(k);
            self.allocator.free(gop.value_ptr.*);
        }
        gop.value_ptr.* = v;
    }

    pub fn env(self: *const EnvMap) Env {
        return .{ .ctx = @ptrCast(@constCast(self)), .get_fn = getFn };
    }

    fn getFn(ctx: ?*anyopaque, key: []const u8) ?[]const u8 {
        const self: *EnvMap = @ptrCast(@alignCast(ctx.?));
        return self.map.get(key);
    }

    pub fn fromPairs(allocator: std.mem.Allocator, pairs: []const [2][]const u8) !EnvMap {
        var map = EnvMap.init(allocator);
        errdefer map.deinit();
        for (pairs) |p| try map.put(p[0], p[1]);
        return map;
    }
};

pub const HostEnv = struct {
    environ_map: *std.process.Environ.Map,

    pub fn env(self: *const HostEnv) Env {
        return .{ .ctx = @ptrCast(@constCast(self)), .get_fn = getFn };
    }

    fn getFn(ctx: ?*anyopaque, key: []const u8) ?[]const u8 {
        const self: *HostEnv = @ptrCast(@alignCast(ctx.?));
        return self.environ_map.get(key);
    }
};

pub const Clock = struct {
    ctx: ?*anyopaque = null,
    now_seconds_fn: *const fn (ctx: ?*anyopaque) i64,

    pub fn nowSeconds(self: Clock) i64 {
        return self.now_seconds_fn(self.ctx);
    }
};

pub const FakeClock = struct {
    seconds: i64 = 0,

    pub fn init(seconds: i64) FakeClock {
        return .{ .seconds = seconds };
    }

    pub fn clock(self: *FakeClock) Clock {
        return .{ .ctx = self, .now_seconds_fn = nowFn };
    }

    pub fn advance(self: *FakeClock, ns: u64) void {
        self.seconds += @intCast(ns / 1_000_000_000);
    }

    fn nowFn(ctx: ?*anyopaque) i64 {
        const self: *FakeClock = @ptrCast(@alignCast(ctx.?));
        return self.seconds;
    }
};

pub const HostClock = struct {
    io: std.Io,

    pub fn init(io: std.Io) HostClock {
        return .{ .io = io };
    }

    pub fn clock(self: *HostClock) Clock {
        return .{ .ctx = self, .now_seconds_fn = nowFn };
    }

    fn nowFn(ctx: ?*anyopaque) i64 {
        const self: *HostClock = @ptrCast(@alignCast(ctx.?));
        const ts = std.Io.Clock.real.now(self.io);
        return ts.toSeconds();
    }
};

pub fn freeOptional(allocator: std.mem.Allocator, slice: ?[]const u8) void {
    if (slice) |s| allocator.free(s);
}

test "host fs resolves symlink entries and detects symlink paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", tmp.sub_path[0..] });
    const real_dir = try std.fs.path.join(a, &.{ root, "real-dir" });
    const real_file = try std.fs.path.join(a, &.{ root, "real-file" });
    const dir_link = try std.fs.path.join(a, &.{ root, "dir-link" });
    const file_link = try std.fs.path.join(a, &.{ root, "file-link" });
    const dangling_link = try std.fs.path.join(a, &.{ root, "dangling" });

    const cwd_dir = std.Io.Dir.cwd();
    try cwd_dir.createDirPath(io, real_dir);
    try cwd_dir.writeFile(io, .{ .sub_path = real_file, .data = "hello" });
    try cwd_dir.symLink(io, real_dir, dir_link, .{ .is_directory = true });
    try cwd_dir.symLink(io, real_file, file_link, .{});
    try cwd_dir.symLink(io, try std.fs.path.join(a, &.{ root, "missing-target" }), dangling_link, .{});

    var host = HostFs.init(io);
    const fs = host.fs();
    try std.testing.expect(fs.isSymlink(dir_link));
    try std.testing.expect(fs.isSymlink(file_link));
    try std.testing.expect(fs.isSymlink(dangling_link));
    try std.testing.expect(!fs.isSymlink(real_dir));
    try std.testing.expect(!fs.isSymlink(real_file));

    const list = switch (fs.listDir(a, root)) {
        .ok => |entries| entries,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 5), list.len);
    try std.testing.expectEqualStrings("dangling", list[0].name);
    try std.testing.expect(list[0].kind == .other);
    try std.testing.expect(list[0].symlink);
    try std.testing.expectEqualStrings("dir-link", list[1].name);
    try std.testing.expect(list[1].kind == .directory);
    try std.testing.expect(list[1].symlink);
    try std.testing.expectEqualStrings("file-link", list[2].name);
    try std.testing.expect(list[2].kind == .file);
    try std.testing.expect(list[2].symlink);
    try std.testing.expectEqualStrings("real-dir", list[3].name);
    try std.testing.expect(list[3].kind == .directory);
    try std.testing.expect(!list[3].symlink);
    try std.testing.expectEqualStrings("real-file", list[4].name);
    try std.testing.expect(list[4].kind == .file);
    try std.testing.expect(!list[4].symlink);
}
