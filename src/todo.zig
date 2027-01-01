//! Structured todo list model for the `todo_write` tool and TUI panel.
//! Pure Zig with no vaxis dependency.

const std = @import("std");
const text = @import("text.zig");

pub const Status = enum {
    pending,
    in_progress,
    completed,
    cancelled,

    pub fn parse(raw: []const u8) ?Status {
        if (std.mem.eql(u8, raw, "pending")) return .pending;
        if (std.mem.eql(u8, raw, "in_progress")) return .in_progress;
        if (std.mem.eql(u8, raw, "completed") or std.mem.eql(u8, raw, "done")) return .completed;
        if (std.mem.eql(u8, raw, "cancelled")) return .cancelled;
        return null;
    }

    pub fn marker(self: Status) []const u8 {
        return switch (self) {
            .completed => "[✓]",
            .in_progress => "[•]",
            .pending => "[ ]",
            .cancelled => "[x]",
        };
    }

    pub fn label(self: Status) []const u8 {
        return switch (self) {
            .completed => "completed",
            .in_progress => "in progress",
            .pending => "pending",
            .cancelled => "cancelled",
        };
    }
};

pub const Priority = enum {
    high,
    medium,
    low,

    pub fn parse(raw: []const u8) ?Priority {
        if (std.mem.eql(u8, raw, "high")) return .high;
        if (std.mem.eql(u8, raw, "medium")) return .medium;
        if (std.mem.eql(u8, raw, "low")) return .low;
        return null;
    }
};

pub const Item = struct {
    content: []const u8,
    status: Status,
    priority: Priority = .medium,

    pub fn clone(self: Item, allocator: std.mem.Allocator) !Item {
        return .{
            .content = try allocator.dupe(u8, self.content),
            .status = self.status,
            .priority = self.priority,
        };
    }

    pub fn deinit(self: Item, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
    }
};

pub fn cloneItems(allocator: std.mem.Allocator, items: []const Item) ![]Item {
    const out = try allocator.alloc(Item, items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |item| item.deinit(allocator);
        allocator.free(out);
    }
    while (filled < items.len) : (filled += 1) {
        out[filled] = try items[filled].clone(allocator);
    }
    return out;
}

pub fn freeItems(allocator: std.mem.Allocator, items: []const Item) void {
    for (items) |item| item.deinit(allocator);
    if (items.len != 0) allocator.free(items);
}

pub const List = struct {
    allocator: std.mem.Allocator,
    items: []Item = &.{},

    pub fn init(allocator: std.mem.Allocator) List {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *List) void {
        freeItems(self.allocator, self.items);
        self.items = &.{};
    }

    pub fn clear(self: *List) void {
        freeItems(self.allocator, self.items);
        self.items = &.{};
    }

    pub fn clone(self: *const List, allocator: std.mem.Allocator) !List {
        return .{ .allocator = allocator, .items = try cloneItems(allocator, self.items) };
    }

    /// Deep-copy `items` into this list, replacing any existing items.
    pub fn replace(self: *List, items: []const Item) !void {
        const cloned = try cloneItems(self.allocator, items);
        freeItems(self.allocator, self.items);
        self.items = cloned;
    }

    pub fn countDone(self: *const List) usize {
        var n: usize = 0;
        for (self.items) |item| {
            if (item.status == .completed) n += 1;
        }
        return n;
    }

    pub fn total(self: *const List) usize {
        return self.items.len;
    }

    /// A list is finished when it is non-empty and nothing is left to do.
    pub fn isFinished(self: *const List) bool {
        if (self.items.len == 0) return false;
        for (self.items) |item| {
            if (item.status == .pending or item.status == .in_progress) return false;
        }
        return true;
    }

    pub fn retireIfFinished(self: *List) bool {
        if (!self.isFinished()) return false;
        self.clear();
        return true;
    }
};

pub const ParseResult = union(enum) {
    ok: List,
    err: []u8,
};

fn failure(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!ParseResult {
    return .{ .err = try std.fmt.allocPrint(allocator, fmt, args) };
}

pub fn parseArgs(allocator: std.mem.Allocator, value: std.json.Value) std.mem.Allocator.Error!ParseResult {
    if (value != .object) return failure(allocator, "expected a JSON object with a 'todos' array", .{});
    const todos_value = value.object.get("todos") orelse
        return failure(allocator, "expected a JSON object with a 'todos' array", .{});
    if (todos_value != .array) return failure(allocator, "expected a JSON object with a 'todos' array", .{});

    const entries = todos_value.array.items;
    const items = try allocator.alloc(Item, entries.len);
    var filled: usize = 0;
    errdefer {
        for (items[0..filled]) |item| item.deinit(allocator);
        allocator.free(items);
    }
    var failure_message: ?[]u8 = null;

    for (entries, 0..) |entry, idx| {
        const number = idx + 1;
        if (entry != .object) {
            failure_message = try std.fmt.allocPrint(allocator, "todo item {d} must be an object", .{number});
            break;
        }
        const object = entry.object;

        const content_value = object.get("content") orelse {
            failure_message = try std.fmt.allocPrint(
                allocator,
                "todo item {d} requires a non-empty string 'content'",
                .{number},
            );
            break;
        };
        if (content_value != .string or std.mem.trim(u8, content_value.string, " \t\r\n").len == 0) {
            failure_message = try std.fmt.allocPrint(
                allocator,
                "todo item {d} requires a non-empty string 'content'",
                .{number},
            );
            break;
        }

        const status_value = object.get("status") orelse {
            failure_message = try std.fmt.allocPrint(allocator, "todo item {d} requires a string 'status'", .{number});
            break;
        };
        if (status_value != .string) {
            failure_message = try std.fmt.allocPrint(allocator, "todo item {d} requires a string 'status'", .{number});
            break;
        }
        const status = Status.parse(status_value.string) orelse {
            failure_message = try std.fmt.allocPrint(
                allocator,
                "todo item {d} has invalid status '{s}'",
                .{ number, status_value.string },
            );
            break;
        };

        var priority: Priority = .medium;
        if (object.get("priority")) |priority_value| {
            if (priority_value != .string) {
                failure_message = try std.fmt.allocPrint(allocator, "todo item {d} has invalid priority", .{number});
                break;
            }
            priority = Priority.parse(priority_value.string) orelse {
                failure_message = try std.fmt.allocPrint(
                    allocator,
                    "todo item {d} has invalid priority '{s}'",
                    .{ number, priority_value.string },
                );
                break;
            };
        }

        const content = try text.sanitize(allocator, content_value.string);
        if (std.mem.trim(u8, content, " \t\r\n").len == 0) {
            allocator.free(content);
            failure_message = try std.fmt.allocPrint(
                allocator,
                "todo item {d} requires a non-empty string 'content'",
                .{number},
            );
            break;
        }
        items[filled] = .{
            .content = content,
            .status = status,
            .priority = priority,
        };
        filled += 1;
    }

    if (failure_message) |message| {
        for (items[0..filled]) |item| item.deinit(allocator);
        allocator.free(items);
        return .{ .err = message };
    }
    return .{ .ok = .{ .allocator = allocator, .items = items } };
}

fn appendCount(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    first: *bool,
    n: usize,
    label: []const u8,
) !void {
    if (n == 0) return;
    if (!first.*) try out.appendSlice(allocator, ", ");
    first.* = false;
    const part = try std.fmt.allocPrint(allocator, "{d} {s}", .{ n, label });
    defer allocator.free(part);
    try out.appendSlice(allocator, part);
}

pub fn summary(allocator: std.mem.Allocator, items: []const Item) ![]u8 {
    if (items.len == 0) return allocator.dupe(u8, "Todos cleared");
    var completed: usize = 0;
    var in_progress: usize = 0;
    var pending: usize = 0;
    var cancelled: usize = 0;
    for (items) |item| {
        switch (item.status) {
            .completed => completed += 1,
            .in_progress => in_progress += 1,
            .pending => pending += 1,
            .cancelled => cancelled += 1,
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "Todos updated: ");
    var first = true;
    try appendCount(&out, allocator, &first, completed, "completed");
    try appendCount(&out, allocator, &first, in_progress, "in progress");
    try appendCount(&out, allocator, &first, pending, "pending");
    try appendCount(&out, allocator, &first, cancelled, "cancelled");
    return out.toOwnedSlice(allocator);
}

pub fn bodyText(allocator: std.mem.Allocator, items: []const Item) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (items, 0..) |item, i| {
        if (i != 0) try out.append(allocator, '\n');
        try out.appendSlice(allocator, item.status.marker());
        try out.append(allocator, ' ');
        try out.appendSlice(allocator, item.content);
    }
    return out.toOwnedSlice(allocator);
}

pub fn header(allocator: std.mem.Allocator, count: usize) ![]u8 {
    return std.fmt.allocPrint(allocator, "{d} todos", .{count});
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn jsonValue(arena: std.mem.Allocator, source: []const u8) !std.json.Value {
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, source, .{});
    return parsed.value;
}

fn expectParseError(value: std.json.Value, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    const result = try parseArgs(allocator, value);
    switch (result) {
        .err => |message| {
            defer allocator.free(message);
            try std.testing.expectEqualStrings(expected, message);
        },
        .ok => |list| {
            var owned = list;
            owned.deinit();
            return error.TestUnexpectedResult;
        },
    }
}

test "todo parse valid empty done alias and priority" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const allocator = std.testing.allocator;

    const empty = switch (try parseArgs(allocator, try jsonValue(arena, "{\"todos\":[]}"))) {
        .ok => |list| list,
        .err => |message| {
            allocator.free(message);
            return error.TestUnexpectedResult;
        },
    };
    var empty_list = empty;
    defer empty_list.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty_list.items.len);

    const source =
        \\{"todos":[{"content":"one","status":"done"},
        \\{"content":"two","status":"in_progress","priority":"high"},
        \\{"content":"three","status":"pending","priority":"low"},
        \\{"content":"four","status":"cancelled","priority":"medium"}]}
    ;
    const result = try parseArgs(allocator, try jsonValue(arena, source));
    var list = switch (result) {
        .ok => |l| l,
        .err => |message| {
            allocator.free(message);
            return error.TestUnexpectedResult;
        },
    };
    defer list.deinit();

    try std.testing.expectEqual(@as(usize, 4), list.items.len);
    try std.testing.expectEqualStrings("one", list.items[0].content);
    try std.testing.expectEqual(Status.completed, list.items[0].status);
    try std.testing.expectEqual(Priority.medium, list.items[0].priority);
    try std.testing.expectEqualStrings("two", list.items[1].content);
    try std.testing.expectEqual(Status.in_progress, list.items[1].status);
    try std.testing.expectEqual(Priority.high, list.items[1].priority);
    try std.testing.expectEqual(Status.pending, list.items[2].status);
    try std.testing.expectEqual(Priority.low, list.items[2].priority);
    try std.testing.expectEqual(Status.cancelled, list.items[3].status);
    try std.testing.expectEqual(Priority.medium, list.items[3].priority);
}

test "todo parse rejects invalid shapes and field values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectParseError(try jsonValue(arena, "[]"), "expected a JSON object with a 'todos' array");
    try expectParseError(try jsonValue(arena, "{}"), "expected a JSON object with a 'todos' array");
    try expectParseError(try jsonValue(arena, "{\"todos\":{}}"), "expected a JSON object with a 'todos' array");
    try expectParseError(try jsonValue(arena, "{\"todos\":[1]}"), "todo item 1 must be an object");
    try expectParseError(try jsonValue(arena, "{\"todos\":[{\"status\":\"pending\"}]}"), "todo item 1 requires a non-empty string 'content'");
    try expectParseError(try jsonValue(arena, "{\"todos\":[{\"content\":\"  \",\"status\":\"pending\"}]}"), "todo item 1 requires a non-empty string 'content'");
    try expectParseError(
        try jsonValue(arena, "{\"todos\":[{\"content\":\"ok\",\"status\":\"pending\"},{\"content\":\"\\u001b[31m\",\"status\":\"pending\"}]}"),
        "todo item 2 requires a non-empty string 'content'",
    );
    try expectParseError(try jsonValue(arena, "{\"todos\":[{\"content\":1,\"status\":\"pending\"}]}"), "todo item 1 requires a non-empty string 'content'");
    try expectParseError(try jsonValue(arena, "{\"todos\":[{\"content\":\"x\"}]}"), "todo item 1 requires a string 'status'");
    try expectParseError(try jsonValue(arena, "{\"todos\":[{\"content\":\"x\",\"status\":5}]}"), "todo item 1 requires a string 'status'");
    try expectParseError(try jsonValue(arena, "{\"todos\":[{\"content\":\"x\",\"status\":\"foo\"}]}"), "todo item 1 has invalid status 'foo'");
    try expectParseError(try jsonValue(arena, "{\"todos\":[{\"content\":\"x\",\"status\":\"pending\",\"priority\":\"urgent\"}]}"), "todo item 1 has invalid priority 'urgent'");
    try expectParseError(try jsonValue(arena, "{\"todos\":[{\"content\":\"x\",\"status\":\"pending\",\"priority\":1}]}"), "todo item 1 has invalid priority");
    try expectParseError(
        try jsonValue(arena, "{\"todos\":[{\"content\":\"x\",\"status\":\"pending\"},{\"content\":\"y\",\"status\":\"nope\"}]}"),
        "todo item 2 has invalid status 'nope'",
    );
}

test "todo parse sanitizes terminal hazards in content" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const allocator = std.testing.allocator;

    const source = "{\"todos\":[{\"content\":\"a\\u001b[31mb\",\"status\":\"pending\"}]}";
    const result = try parseArgs(allocator, try jsonValue(arena, source));
    var list = switch (result) {
        .ok => |l| l,
        .err => |message| {
            allocator.free(message);
            return error.TestUnexpectedResult;
        },
    };
    defer list.deinit();
    try std.testing.expectEqualStrings("ab", list.items[0].content);
}

test "todo summary formats counts and cleared" {
    const allocator = std.testing.allocator;
    const all = [_]Item{
        .{ .content = "a", .status = .completed },
        .{ .content = "b", .status = .completed },
        .{ .content = "c", .status = .in_progress },
        .{ .content = "d", .status = .pending },
        .{ .content = "e", .status = .cancelled },
    };
    const s1 = try summary(allocator, &all);
    defer allocator.free(s1);
    try std.testing.expectEqualStrings("Todos updated: 2 completed, 1 in progress, 1 pending, 1 cancelled", s1);

    const single = [_]Item{.{ .content = "a", .status = .in_progress }};
    const s2 = try summary(allocator, &single);
    defer allocator.free(s2);
    try std.testing.expectEqualStrings("Todos updated: 1 in progress", s2);

    const s3 = try summary(allocator, &.{});
    defer allocator.free(s3);
    try std.testing.expectEqualStrings("Todos cleared", s3);
}

test "todo body markers header and counts" {
    const allocator = std.testing.allocator;
    const items = [_]Item{
        .{ .content = "done", .status = .completed },
        .{ .content = "doing", .status = .in_progress },
        .{ .content = "todo", .status = .pending },
        .{ .content = "skip", .status = .cancelled },
    };
    const body = try bodyText(allocator, &items);
    defer allocator.free(body);
    try std.testing.expectEqualStrings("[✓] done\n[•] doing\n[ ] todo\n[x] skip", body);

    const empty_body = try bodyText(allocator, &.{});
    defer allocator.free(empty_body);
    try std.testing.expectEqualStrings("", empty_body);

    const h = try header(allocator, 3);
    defer allocator.free(h);
    try std.testing.expectEqualStrings("3 todos", h);
}

test "todo list finished count done retire and clone ownership" {
    const allocator = std.testing.allocator;

    var empty = List.init(allocator);
    defer empty.deinit();
    try std.testing.expect(!empty.isFinished());
    try std.testing.expect(!empty.retireIfFinished());

    const open = [_]Item{
        .{ .content = "a", .status = .completed },
        .{ .content = "b", .status = .pending },
    };
    var open_list = List.init(allocator);
    defer open_list.deinit();
    try open_list.replace(&open);
    try std.testing.expect(!open_list.isFinished());
    try std.testing.expectEqual(@as(usize, 1), open_list.countDone());
    try std.testing.expectEqual(@as(usize, 2), open_list.total());
    try std.testing.expect(!open_list.retireIfFinished());

    const in_progress = [_]Item{.{ .content = "a", .status = .in_progress }};
    var progress_list = List.init(allocator);
    defer progress_list.deinit();
    try progress_list.replace(&in_progress);
    try std.testing.expect(!progress_list.isFinished());

    const finished = [_]Item{
        .{ .content = "a", .status = .completed },
        .{ .content = "b", .status = .cancelled },
    };
    var finished_list = List.init(allocator);
    defer finished_list.deinit();
    try finished_list.replace(&finished);
    try std.testing.expect(finished_list.isFinished());
    try std.testing.expectEqual(@as(usize, 1), finished_list.countDone());

    var cloned = try finished_list.clone(allocator);
    defer cloned.deinit();
    try std.testing.expectEqual(@as(usize, 2), cloned.items.len);
    try std.testing.expectEqualStrings("a", cloned.items[0].content);

    // Replacing with itself keeps the data independent and leak-free.
    try cloned.replace(cloned.items);
    try std.testing.expectEqual(@as(usize, 2), cloned.items.len);
    try std.testing.expectEqualStrings("b", cloned.items[1].content);

    try std.testing.expect(finished_list.retireIfFinished());
    try std.testing.expectEqual(@as(usize, 0), finished_list.items.len);
    try std.testing.expect(!finished_list.retireIfFinished());
}
