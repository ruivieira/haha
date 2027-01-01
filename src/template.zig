const std = @import("std");
const builtin = @import("builtin");
const test_support = @import("test_support.zig");

pub const ENVIRONMENT: []const u8 = "Environment:\n- Working directory: {cwd}\n- Platform: {platform}\n- Date: {date}";

pub const Entry = struct {
    key: []u8,
    value: []u8,
};

pub const Vars = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(allocator: std.mem.Allocator) Vars {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Vars) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.key);
            self.allocator.free(entry.value);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn set(self: *Vars, key: []const u8, value: []const u8) !void {
        const k = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(k);
        const v = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(v);
        try self.entries.append(self.allocator, .{ .key = k, .value = v });
    }

    pub fn apply(self: Vars, allocator: std.mem.Allocator, template: []const u8) ![]u8 {
        var current = try allocator.dupe(u8, template);
        errdefer allocator.free(current);
        for (self.entries.items) |entry| {
            if (entry.key.len == 0) continue;
            var next = std.ArrayList(u8).empty;
            errdefer next.deinit(allocator);
            var i: usize = 0;
            while (i < current.len) {
                if (std.mem.startsWith(u8, current[i..], entry.key)) {
                    try next.appendSlice(allocator, entry.value);
                    i += entry.key.len;
                } else {
                    try next.append(allocator, current[i]);
                    i += 1;
                }
            }
            const owned = try next.toOwnedSlice(allocator);
            allocator.free(current);
            current = owned;
        }
        return current;
    }
};

pub fn platform() []const u8 {
    return switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "macos",
        .windows => "windows",
        .wasi, .emscripten => "wasm",
        else => switch (builtin.cpu.arch) {
            .wasm32, .wasm64 => "wasm",
            else => "unknown",
        },
    };
}

pub fn vars(allocator: std.mem.Allocator, cwd: []const u8, date: []const u8, platform_name: []const u8) !Vars {
    var v = Vars.init(allocator);
    errdefer v.deinit();
    try v.set("{environment}", ENVIRONMENT);
    try v.set("{cwd}", cwd);
    try v.set("{platform}", platform_name);
    try v.set("{date}", date);
    return v;
}

pub fn hostVars(allocator: std.mem.Allocator, cwd: []const u8, clock: test_support.Clock) !Vars {
    var buf: [16]u8 = undefined;
    const date = formatDate(&buf, clock.nowSeconds());
    return vars(allocator, cwd, date, platform());
}

fn formatDate(buf: *[16]u8, seconds: i64) []const u8 {
    const secs: u64 = if (seconds < 0) 0 else @intCast(seconds);
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = secs };
    const epoch_day = epoch_seconds.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
    }) catch "1970-01-01";
}

test "Vars.apply replaces multiple and repeated placeholders" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var v = Vars.init(arena);
    defer v.deinit();
    try v.set("{a}", "A");
    try v.set("{b}", "B");
    const rendered = try v.apply(arena, "{a} {b} {a} {missing}");
    try std.testing.expectEqualStrings("A B A {missing}", rendered);
}

test "vars renders the environment block" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var v = try vars(arena, "/work/project", "2025-02-28", "linux");
    defer v.deinit();
    const rendered = try v.apply(arena, "{environment}");
    try std.testing.expectEqualStrings(
        "Environment:\n- Working directory: /work/project\n- Platform: linux\n- Date: 2025-02-28",
        rendered,
    );
}

test "platform matches std.os.target" {
    const mapped = platform();
    const valid = std.mem.eql(u8, mapped, "linux") or
        std.mem.eql(u8, mapped, "macos") or
        std.mem.eql(u8, mapped, "windows") or
        std.mem.eql(u8, mapped, "wasm");
    try std.testing.expect(valid);
}

test "host_vars fills the date from Clock.Test" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fake = test_support.FakeClock.init(0);
    const clock = fake.clock();
    const plat = platform();

    var at_epoch = try hostVars(arena, "/tmp/project", clock);
    defer at_epoch.deinit();
    const rendered_epoch = try at_epoch.apply(arena, "{environment}");
    const expected_epoch = try std.fmt.allocPrint(
        arena,
        "Environment:\n- Working directory: /tmp/project\n- Platform: {s}\n- Date: 1970-01-01",
        .{plat},
    );
    try std.testing.expectEqualStrings(expected_epoch, rendered_epoch);
    try std.testing.expect(std.mem.startsWith(u8, rendered_epoch, "Environment:"));
    try std.testing.expect(std.mem.indexOfScalar(u8, rendered_epoch, '{') == null);

    fake.advance(1_740_700_800_000_000_000);
    var at_date = try hostVars(arena, "/work", clock);
    defer at_date.deinit();
    const rendered_date = try at_date.apply(arena, "{environment}");
    const expected_date = try std.fmt.allocPrint(
        arena,
        "Environment:\n- Working directory: /work\n- Platform: {s}\n- Date: 2025-02-28",
        .{plat},
    );
    try std.testing.expectEqualStrings(expected_date, rendered_date);
    try std.testing.expect(std.mem.startsWith(u8, rendered_date, "Environment:"));
    try std.testing.expect(std.mem.indexOfScalar(u8, rendered_date, '{') == null);
}
