//! Helpers for the edit tool ported from nigiri's `edit_helpers.lua`:
//! dominant line-ending preservation, line splitting, diff stats, and shift
//! notes.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Ending = enum { lf, crlf };

pub const TransformResult = union(enum) {
    ok: []const u8,
    err: []const u8,
};

pub const DiffBlock = struct {
    old: []const u8,
    new: []const u8,
    times: usize = 1,
};

pub fn dominantEnding(content: []const u8) Ending {
    var crlf: usize = 0;
    var lf: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, content, pos, '\n')) |idx| {
        lf += 1;
        if (idx > 0 and content[idx - 1] == '\r') crlf += 1;
        pos = idx + 1;
    }
    if (crlf > lf - crlf) return .crlf;
    return .lf;
}

fn replaceLiteralAll(a: Allocator, s: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    if (needle.len == 0) return a.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, s, pos, needle)) |idx| {
        try out.appendSlice(a, s[pos..idx]);
        try out.appendSlice(a, replacement);
        pos = idx + needle.len;
    }
    try out.appendSlice(a, s[pos..]);
    return out.toOwnedSlice(a);
}

/// Run `transform` on LF content, then restore CRLF endings when CRLF was the
/// file's dominant ending. Ties stay LF.
pub fn preserveLineEndings(
    allocator: Allocator,
    content: []const u8,
    ctx: anytype,
    transform: anytype,
) !TransformResult {
    const ending = dominantEnding(content);
    const normalized = try replaceLiteralAll(allocator, content, "\r\n", "\n");
    defer allocator.free(normalized);
    const transformed = try transform(ctx, allocator, normalized);
    switch (transformed) {
        .err => |message| return .{ .err = message },
        .ok => |result| {
            if (ending == .lf) return .{ .ok = result };
            const lf_result = try replaceLiteralAll(allocator, result, "\r\n", "\n");
            defer allocator.free(lf_result);
            const restored = try replaceLiteralAll(allocator, lf_result, "\n", "\r\n");
            return .{ .ok = restored };
        },
    }
}

/// Split lines like edit_helpers.lua's `split_lines`: drop one trailing
/// newline, then split on `\n` keeping empty pieces (`""` is one empty line).
pub fn splitLines(a: Allocator, s_in: []const u8) ![][]const u8 {
    var s = s_in;
    if (s.len > 0 and s[s.len - 1] == '\n') s = s[0 .. s.len - 1];
    var out: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, start, '\n')) |nl| {
        try out.append(a, s[start..nl]);
        start = nl + 1;
    }
    try out.append(a, s[start..]);
    return out.toOwnedSlice(a);
}

pub const CommonEnds = struct {
    head: usize,
    tail: usize,
};

pub fn commonEnds(old: []const []const u8, new: []const []const u8) CommonEnds {
    const shortest = @min(old.len, new.len);
    var head: usize = 0;
    while (head < shortest and std.mem.eql(u8, old[head], new[head])) : (head += 1) {}
    var tail: usize = 0;
    while (tail < shortest - head and std.mem.eql(u8, old[old.len - 1 - tail], new[new.len - 1 - tail])) : (tail += 1) {}
    return .{ .head = head, .tail = tail };
}

/// `+added -removed` over blocks, each applied `times` times. Shared leading
/// and trailing lines are context, not a change.
pub fn diffStat(allocator: Allocator, blocks: []const DiffBlock) ![]u8 {
    var added: usize = 0;
    var removed: usize = 0;
    for (blocks) |block| {
        const old_lines: []const []const u8 = if (block.old.len == 0)
            &.{}
        else
            try splitLines(allocator, block.old);
        const new_lines: []const []const u8 = if (block.new.len == 0)
            &.{}
        else
            try splitLines(allocator, block.new);
        const ends = commonEnds(old_lines, new_lines);
        added += (new_lines.len - ends.head - ends.tail) * block.times;
        removed += (old_lines.len - ends.head - ends.tail) * block.times;
    }
    return std.fmt.allocPrint(allocator, "+{d} -{d}", .{ added, removed });
}

/// How far lines below the change moved, or null when nothing moved.
pub fn shiftNote(allocator: Allocator, before: []const u8, after: []const u8) !?[]u8 {
    const old_lines = try splitLines(allocator, before);
    const new_lines = try splitLines(allocator, after);
    const delta: isize = @as(isize, @intCast(new_lines.len)) - @as(isize, @intCast(old_lines.len));
    if (delta == 0) return null;
    const ends = commonEnds(old_lines, new_lines);
    if (ends.tail == 0) return null;
    const lines_after = old_lines.len - ends.tail;
    if (delta > 0) {
        return try std.fmt.allocPrint(allocator, "lines after {d} shifted by +{d}", .{ lines_after, @as(usize, @intCast(delta)) });
    }
    return try std.fmt.allocPrint(allocator, "lines after {d} shifted by -{d}", .{ lines_after, @as(usize, @intCast(-delta)) });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const TestFuzzyCtx = struct {
    old: []const u8,
    new: []const u8,
    replace_all: bool,
    approximate: bool = false,
    count: usize = 0,
};

fn testFuzzyTransform(ctx: *TestFuzzyCtx, allocator: Allocator, content: []const u8) anyerror!TransformResult {
    const fr = @import("fuzzy_replace.zig");
    const res = try fr.replace(allocator, content, ctx.old, ctx.new, ctx.replace_all);
    switch (res) {
        .err => |message| return .{ .err = message },
        .ok => |ok| {
            ctx.approximate = ok.approximate;
            ctx.count = ok.count;
            return .{ .ok = ok.content };
        },
    }
}

fn fuzzyEdit(arena: Allocator, content: []const u8, old: []const u8, new: []const u8) !TransformResult {
    var ctx = TestFuzzyCtx{ .old = old, .new = new, .replace_all = false };
    return preserveLineEndings(arena, content, &ctx, testFuzzyTransform);
}

test "edit helpers line endings follow the majority" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r1 = try fuzzyEdit(arena, "a\r\nb\r\nc\r\nd\n", "a", "X");
    try testing.expectEqualStrings("X\r\nb\r\nc\r\nd\r\n", r1.ok);
    const r2 = try fuzzyEdit(arena, "a\r\nb\nc\nd\n", "a", "X");
    try testing.expectEqualStrings("X\nb\nc\nd\n", r2.ok);
    const r3 = try fuzzyEdit(arena, "a\r\nb\n", "a", "X");
    try testing.expectEqualStrings("X\nb\n", r3.ok);
}

test "edit helpers keep CRLF for fuzzy edits" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try fuzzyEdit(arena, "fn f() {\r\n    a();\r\n}\r\n", "    a();", "    b();\n    c();");
    try testing.expectEqualStrings("fn f() {\r\n    b();\r\n    c();\r\n}\r\n", r.ok);
}

test "edit helpers shift_note says how far lines moved" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const content = "aaa\nbbb\nccc\nddd\n";
    try testing.expectEqualStrings("lines after 2 shifted by +2", (try shiftNote(arena, content, "aaa\nXXX\nYYY\nZZZ\nccc\nddd\n")).?);
    try testing.expectEqualStrings("lines after 3 shifted by -2", (try shiftNote(arena, content, "aaa\nddd\n")).?);
    try testing.expectEqualStrings("lines after 0 shifted by +1", (try shiftNote(arena, content, "TOP\naaa\nbbb\nccc\nddd\n")).?);
    try testing.expectEqualStrings("lines after 2 shifted by -1", (try shiftNote(arena, "a\r\nb\r\nc\r\n", "a\r\nc\r\n")).?);

    try testing.expect((try shiftNote(arena, "aaa\nbbb\nccc\n", "aaa\nXXX\nccc\n")) == null);
    try testing.expect((try shiftNote(arena, "aaa\nbbb\nccc\n", "aaa\nbbb\nccc\nddd\n")) == null);
    try testing.expect((try shiftNote(arena, "aaa\n", "aaa\n")) == null);
}

test "edit helpers diff_stat counts changed lines and occurrences" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("+1 -1", try diffStat(arena, &.{.{ .old = "a", .new = "b" }}));
    try testing.expectEqualStrings("+0 -0", try diffStat(arena, &.{.{ .old = "a\nb\n", .new = "a\nb\n" }}));
    try testing.expectEqualStrings("+2 -0", try diffStat(arena, &.{.{ .old = "a", .new = "a\nb\nc" }}));
    try testing.expectEqualStrings("+0 -2", try diffStat(arena, &.{.{ .old = "a\nb\nc", .new = "a" }}));
    try testing.expectEqualStrings("+2 -2", try diffStat(arena, &.{.{ .old = "x", .new = "y", .times = 2 }}));
    try testing.expectEqualStrings("+1 -0", try diffStat(arena, &.{.{ .old = "", .new = "new" }}));
    try testing.expectEqualStrings("+0 -1", try diffStat(arena, &.{.{ .old = "gone", .new = "" }}));
}

test "edit helpers split lines mirrors nigiri split semantics" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const empty = try splitLines(arena, "");
    try testing.expectEqual(@as(usize, 1), empty.len);
    try testing.expectEqualStrings("", empty[0]);
    const trailing = try splitLines(arena, "a\nb\n");
    try testing.expectEqual(@as(usize, 2), trailing.len);
    try testing.expectEqualStrings("b", trailing[1]);
    const blank = try splitLines(arena, "a\n\n");
    try testing.expectEqual(@as(usize, 2), blank.len);
    try testing.expectEqualStrings("", blank[1]);
}
