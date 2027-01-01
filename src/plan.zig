//! Plan mode model: mode toggle state, plan file allocation, prompt
//! rendering, and canonical plan path comparison.

const std = @import("std");

pub const Mode = enum { build, plan };

pub const PLAN_WRITE_RESTRICTED = "write restricted to plan file in plan mode";
pub const PLAN_ENDED = "Plan mode ended. You may edit files again.";

const adjective_text = @embedFile("plan_words/adjectives.txt");
const noun_text = @embedFile("plan_words/nouns.txt");
const SLUG_RETRIES: usize = 10;

const prompt_template =
    \\# Plan Mode
    \\
    \\CRITICAL: Plan mode ACTIVE. STRICTLY FORBIDDEN: edits, modifications, or system changes to ANY file EXCEPT the plan file below. Do NOT use bash to manipulate files - commands may ONLY read/inspect. You may use the plan_write tool ONLY on the plan file. Any modification to other files is a critical violation. ZERO exceptions.
    \\
    \\---
    \\
    \\## Responsibility
    \\
    \\Your responsibility is to think, read, search, and construct a well-formed plan that accomplishes the user's goal. Your plan should be comprehensive yet concise, detailed enough to execute effectively while avoiding unnecessary verbosity.
    \\
    \\There is no Question tool in haha: ask the user directly in chat if you need clarification or want their opinion on tradeoffs. Don't make large assumptions about user intent. The goal is to present a well-researched plan and tie up loose ends before implementation begins.
    \\
    \\Write your plan to: {plan_path} using plan_write only, after all questions are resolved and the plan is finalized. Do not write any other file.
    \\When complete, tell the user.
;

pub const State = struct {
    allocator: std.mem.Allocator,
    kind: union(enum) {
        none,
        drafting: []const u8,
        ready: struct { path: []const u8, revision: ?[]const u8 },
    } = .none,

    pub fn init(allocator: std.mem.Allocator) State {
        return .{ .allocator = allocator };
    }

    pub fn path(self: *const State) ?[]const u8 {
        return switch (self.kind) {
            .none => null,
            .drafting => |p| p,
            .ready => |r| r.path,
        };
    }

    pub fn isReady(self: *const State) bool {
        return self.kind == .ready;
    }

    pub fn revision(self: *const State) ?[]const u8 {
        return switch (self.kind) {
            .ready => |r| r.revision,
            else => null,
        };
    }

    pub fn reset(self: *State) void {
        switch (self.kind) {
            .none => {},
            .drafting => |p| self.allocator.free(p),
            .ready => |r| {
                self.allocator.free(r.path);
                if (r.revision) |rev| self.allocator.free(rev);
            },
        }
        self.kind = .none;
    }

    pub fn deinit(self: *State) void {
        self.reset();
    }

    /// Allocate a unique plan path when no plan exists yet. Failures fall
    /// back to a deterministic path so plan mode stays usable.
    pub fn allocatePath(self: *State, io: ?std.Io, state_dir: ?[]const u8) void {
        if (self.kind != .none) return;
        const allocator = self.allocator;
        const generated: []const u8 = blk: {
            if (io != null and state_dir != null) {
                if (newPlanPath(allocator, io.?, state_dir.?)) |generated_path| {
                    break :blk generated_path;
                } else |_| {}
            }
            break :blk fallbackPath(allocator, state_dir);
        };
        self.kind = .{ .drafting = generated };
    }

    /// Remember `content` as the revision the user was shown. Returns false
    /// when the same content was already offered.
    pub fn offer(self: *State, content: []const u8) bool {
        switch (self.kind) {
            .none => return false,
            .ready => |r| {
                if (r.revision) |rev| {
                    if (std.mem.eql(u8, rev, content)) return false;
                }
            },
            .drafting => {},
        }
        const old_path = self.path() orelse return false;
        const new_path = self.allocator.dupe(u8, old_path) catch return false;
        const new_revision = self.allocator.dupe(u8, content) catch {
            self.allocator.free(new_path);
            return false;
        };
        self.reset();
        self.kind = .{ .ready = .{ .path = new_path, .revision = new_revision } };
        return true;
    }
};

fn fallbackPath(allocator: std.mem.Allocator, state_dir: ?[]const u8) []const u8 {
    if (state_dir) |dir| {
        if (std.fs.path.join(allocator, &.{ dir, "plans", "plan.md" })) |path| {
            return path;
        } else |_| {}
    }
    return allocator.dupe(u8, "plans/plan.md") catch @panic("out of memory");
}

fn countWords(text: []const u8) usize {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len > 0) count += 1;
    }
    return count;
}

fn wordAt(text: []const u8, index: usize) []const u8 {
    var i: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (i == index) return line;
        i += 1;
    }
    return "";
}

fn u32From(bytes: []const u8) usize {
    const b0: u32 = bytes[0];
    const b1: u32 = bytes[1];
    const b2: u32 = bytes[2];
    const b3: u32 = bytes[3];
    return @intCast(b0 | (b1 << 8) | (b2 << 16) | (b3 << 24));
}

fn generateSlug(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var buf: [12]u8 = undefined;
    io.random(&buf);
    const adj_count = countWords(adjective_text);
    const noun_count = countWords(noun_text);
    if (adj_count == 0 or noun_count == 0) return error.EmptyWordList;
    const adj1 = u32From(buf[0..4]) % adj_count;
    var adj2 = u32From(buf[4..8]) % adj_count;
    if (adj1 == adj2) adj2 = (adj2 + 1) % adj_count;
    const noun = u32From(buf[8..12]) % noun_count;
    const w1 = wordAt(adjective_text, adj1);
    const w2 = wordAt(adjective_text, adj2);
    const w3 = wordAt(noun_text, noun);
    return std.fmt.allocPrint(allocator, "{s}-{s}-{s}", .{ w1, w2, w3 });
}

/// Create `<state_dir>/plans/` and return a fresh unique plan path there.
pub fn newPlanPath(allocator: std.mem.Allocator, io: std.Io, state_dir: []const u8) ![]u8 {
    const plans_dir = try std.fs.path.join(allocator, &.{ state_dir, "plans" });
    defer allocator.free(plans_dir);
    try std.Io.Dir.cwd().createDirPath(io, plans_dir);

    var attempt: usize = 0;
    while (attempt < SLUG_RETRIES) : (attempt += 1) {
        const slug = try generateSlug(allocator, io);
        defer allocator.free(slug);
        const filename = try std.fmt.allocPrint(allocator, "{s}.md", .{slug});
        defer allocator.free(filename);
        const candidate = try std.fs.path.join(allocator, &.{ plans_dir, filename });
        const exists = blk: {
            if (std.Io.Dir.cwd().statFile(io, candidate, .{})) |_| {
                break :blk true;
            } else |_| {
                break :blk false;
            }
        };
        if (!exists) return candidate;
        allocator.free(candidate);
    }
    return error.PlanSlugCollision;
}

pub fn renderPrompt(allocator: std.mem.Allocator, plan_path: []const u8) ![]u8 {
    const placeholder = "{plan_path}";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, prompt_template, at, placeholder)) |pos| {
        try out.appendSlice(allocator, prompt_template[at..pos]);
        try out.appendSlice(allocator, plan_path);
        at = pos + placeholder.len;
    }
    try out.appendSlice(allocator, prompt_template[at..]);
    return out.toOwnedSlice(allocator);
}

/// Append the plan-mode prompt to a base system prompt.
pub fn withPrompt(allocator: std.mem.Allocator, base: []const u8, plan_path: []const u8) ![]u8 {
    const rendered = try renderPrompt(allocator, plan_path);
    defer allocator.free(rendered);
    return std.mem.concat(allocator, u8, &.{ base, "\n\n", rendered });
}

pub fn readFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024));
}

fn realPathOpt(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?[]u8 {
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch return null;
    const out = allocator.dupe(u8, real[0..real.len]) catch {
        allocator.free(real);
        return null;
    };
    allocator.free(real);
    return out;
}

fn popComponent(allocator: std.mem.Allocator, current: *std.ArrayList(u8)) void {
    if (current.items.len <= 1) {
        current.clearRetainingCapacity();
        current.append(allocator, '/') catch {};
        return;
    }
    var i = current.items.len;
    while (i > 0 and current.items[i - 1] != '/') i -= 1;
    if (i <= 1) {
        current.shrinkRetainingCapacity(1);
    } else {
        current.shrinkRetainingCapacity(i - 1);
    }
}

/// Resolve a path the way a write to it lands, following symlinks in the
/// existing prefix and handling `..` after symlink resolution.
pub fn resolveLandingPath(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8, target: []const u8) ![]u8 {
    const absolute = target.len > 0 and target[0] == '/';
    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(allocator);

    if (absolute) {
        try current.append(allocator, '/');
    } else {
        var cwd_slice: []const u8 = cwd;
        var cwd_owned: ?[]u8 = null;
        defer if (cwd_owned) |o| allocator.free(o);
        if (cwd.len == 0 or cwd[0] != '/') {
            if (realPathOpt(allocator, io, if (cwd.len == 0) "." else cwd)) |real| {
                cwd_owned = real;
                cwd_slice = real;
            }
        } else if (realPathOpt(allocator, io, cwd)) |real| {
            cwd_owned = real;
            cwd_slice = real;
        }
        try current.appendSlice(allocator, cwd_slice);
        while (current.items.len > 1 and current.items[current.items.len - 1] == '/') {
            _ = current.pop();
        }
    }

    var it = std.mem.tokenizeScalar(u8, target, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            popComponent(allocator, &current);
            continue;
        }
        const separator = current.items.len > 0 and current.items[current.items.len - 1] != '/';
        if (separator) try current.append(allocator, '/');
        try current.appendSlice(allocator, seg);
        if (realPathOpt(allocator, io, current.items)) |real| {
            current.clearRetainingCapacity();
            try current.appendSlice(allocator, real);
            allocator.free(real);
        }
    }
    if (current.items.len == 0) try current.append(allocator, if (absolute) '/' else '.');
    return current.toOwnedSlice(allocator);
}

/// Whether `target` and `plan_path` resolve to the same path a write would
/// land on.
pub fn samePlanPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    target: []const u8,
    plan_path: []const u8,
) bool {
    const a = resolveLandingPath(allocator, io, cwd, target) catch return false;
    defer allocator.free(a);
    const b = resolveLandingPath(allocator, io, cwd, plan_path) catch return false;
    defer allocator.free(b);
    return std.mem.eql(u8, a, b);
}

test "state allocates a plan path once and offers revisions" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const dir_path = path_buf[0..dir_path_len];

    var state = State.init(allocator);
    defer state.deinit();
    try std.testing.expect(!state.isReady());
    try std.testing.expect(state.path() == null);
    try std.testing.expect(!state.offer("ignored"));

    state.allocatePath(std.testing.io, dir_path);
    defer state.reset();
    const first = state.path() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, first, ".md"));
    try std.testing.expect(std.mem.indexOf(u8, first, "plans") != null);
    const saved = try allocator.dupe(u8, first);
    defer allocator.free(saved);
    state.allocatePath(std.testing.io, dir_path);
    try std.testing.expectEqualStrings(saved, state.path().?);

    try std.testing.expect(state.offer("plan one"));
    try std.testing.expect(state.isReady());
    try std.testing.expectEqualStrings("plan one", state.revision().?);
    try std.testing.expect(!state.offer("plan one"));
    try std.testing.expect(state.offer("plan two"));
    try std.testing.expectEqualStrings("plan two", state.revision().?);
    state.reset();
    try std.testing.expect(state.path() == null);
    try std.testing.expect(!state.isReady());
}

test "new plan path creates plans directory and unique slugs" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const dir_path = path_buf[0..dir_path_len];

    const first = try newPlanPath(allocator, std.testing.io, dir_path);
    defer allocator.free(first);
    const second = try newPlanPath(allocator, std.testing.io, dir_path);
    defer allocator.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expect(std.mem.startsWith(u8, first, dir_path));
    try std.testing.expect(std.mem.endsWith(u8, first, ".md"));

    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, dir_path, .{});
    defer dir.close(std.testing.io);
    _ = &dir;
}

test "render prompt substitutes plan path and adapts haha tools" {
    const allocator = std.testing.allocator;
    const prompt = try renderPrompt(allocator, "/state/plans/blue-soft-otter.md");
    defer allocator.free(prompt);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "/state/plans/blue-soft-otter.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "{plan_path}") == null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "plan_write") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "no Question tool") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "bash") != null);

    const combined = try withPrompt(allocator, "base", "/p/plan.md");
    defer allocator.free(combined);
    try std.testing.expect(std.mem.startsWith(u8, combined, "base\n\n# Plan Mode"));
}

test "samePlanPath resolves relative paths, dotdot, and symlinks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "plans/sub");
    try tmp.dir.createDirPath(io, "other");
    try tmp.dir.writeFile(io, .{ .sub_path = "plans/plan.md", .data = "plan" });
    try tmp.dir.symLink(io, "plans/sub", "link", .{});

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];
    const plan = try std.fs.path.join(allocator, &.{ base, "plans", "plan.md" });
    defer allocator.free(plan);

    try std.testing.expect(samePlanPath(allocator, io, base, "plans/plan.md", plan));
    try std.testing.expect(samePlanPath(allocator, io, base, "./plans/../plans/plan.md", plan));
    try std.testing.expect(samePlanPath(allocator, io, base, "plans/sub/../../plans/plan.md", plan));
    // `link` points at `plans/sub`, so `link/../plan.md` lands on the plan
    // file even though lexical resolution would look in the base dir.
    try std.testing.expect(samePlanPath(allocator, io, base, "link/../plan.md", plan));
    try std.testing.expect(!samePlanPath(allocator, io, base, "link/../../other/plan.md", plan));
    try std.testing.expect(!samePlanPath(allocator, io, base, "other/plan.md", plan));
    const elsewhere = try std.fs.path.join(allocator, &.{ base, "other", "plan.md" });
    defer allocator.free(elsewhere);
    try std.testing.expect(!samePlanPath(allocator, io, base, elsewhere, plan));
}
