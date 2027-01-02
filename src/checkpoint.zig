//! Sub-agent conversation checkpoints: JSON record + message history
//! serialization and atomic file saves under `<state-dir>/tasks/<chat>/`.

const std = @import("std");
const provider = @import("provider.zig");

pub const Record = struct {
    task_id: []const u8 = "",
    owner: []const u8 = "",
    description: []const u8 = "",
    prompt: []const u8 = "",
    subagent_type: []const u8 = "",
    model_spec: []const u8 = "",
    output_schema_json: ?[]const u8 = null,
    structured_value_json: ?[]const u8 = null,
    created_at: i64 = 0,
    updated_at: i64 = 0,
    turns: u64 = 0,
    tool_calls: u64 = 0,
    failed_tool_calls: u64 = 0,
    history: []provider.Message = &.{},

    pub fn deinit(self: *Record, allocator: std.mem.Allocator) void {
        // Empty defaults (including empty string literals) are not allocator
        // owned; decoded fields are always non-empty when present.
        if (self.task_id.len > 0) allocator.free(self.task_id);
        if (self.owner.len > 0) allocator.free(self.owner);
        if (self.description.len > 0) allocator.free(self.description);
        if (self.prompt.len > 0) allocator.free(self.prompt);
        if (self.subagent_type.len > 0) allocator.free(self.subagent_type);
        if (self.model_spec.len > 0) allocator.free(self.model_spec);
        if (self.output_schema_json) |v| allocator.free(v);
        if (self.structured_value_json) |v| allocator.free(v);
        for (self.history) |message| message.deinit(allocator);
        if (self.history.len > 0) allocator.free(self.history);
        self.* = .{};
    }

    pub fn clone(self: Record, allocator: std.mem.Allocator) !Record {
        const task_id = try allocator.dupe(u8, self.task_id);
        errdefer allocator.free(task_id);
        const owner = try allocator.dupe(u8, self.owner);
        errdefer allocator.free(owner);
        const description = try allocator.dupe(u8, self.description);
        errdefer allocator.free(description);
        const prompt = try allocator.dupe(u8, self.prompt);
        errdefer allocator.free(prompt);
        const subagent_type = try allocator.dupe(u8, self.subagent_type);
        errdefer allocator.free(subagent_type);
        const model_spec = try allocator.dupe(u8, self.model_spec);
        errdefer allocator.free(model_spec);
        const output_schema_json: ?[]const u8 = if (self.output_schema_json) |v| try allocator.dupe(u8, v) else null;
        errdefer if (output_schema_json) |v| allocator.free(v);
        const structured_value_json: ?[]const u8 = if (self.structured_value_json) |v| try allocator.dupe(u8, v) else null;
        errdefer if (structured_value_json) |v| allocator.free(v);
        const history = try allocator.alloc(provider.Message, self.history.len);
        var cloned: usize = 0;
        errdefer {
            for (history[0..cloned]) |m| m.deinit(allocator);
            allocator.free(history);
        }
        for (self.history, 0..) |message, i| {
            history[i] = try message.clone(allocator);
            cloned += 1;
        }
        return .{
            .task_id = task_id,
            .owner = owner,
            .description = description,
            .prompt = prompt,
            .subagent_type = subagent_type,
            .model_spec = model_spec,
            .output_schema_json = output_schema_json,
            .structured_value_json = structured_value_json,
            .created_at = self.created_at,
            .updated_at = self.updated_at,
            .turns = self.turns,
            .tool_calls = self.tool_calls,
            .failed_tool_calls = self.failed_tool_calls,
            .history = history,
        };
    }
};

fn putStr(obj: *std.json.ObjectMap, allocator: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    try obj.put(allocator, key, .{ .string = value });
}

fn putOptStr(obj: *std.json.ObjectMap, allocator: std.mem.Allocator, key: []const u8, value: ?[]const u8) !void {
    if (value) |v| {
        try obj.put(allocator, key, .{ .string = v });
    } else {
        try obj.put(allocator, key, .null);
    }
}

pub fn encode(allocator: std.mem.Allocator, record: Record) ![]u8 {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var obj: std.json.ObjectMap = .empty;
    try putStr(&obj, a, "task_id", record.task_id);
    try putStr(&obj, a, "owner", record.owner);
    try putStr(&obj, a, "description", record.description);
    try putStr(&obj, a, "prompt", record.prompt);
    try putStr(&obj, a, "subagent_type", record.subagent_type);
    try putStr(&obj, a, "model_spec", record.model_spec);
    try putOptStr(&obj, a, "output_schema_json", record.output_schema_json);
    try putOptStr(&obj, a, "structured_value_json", record.structured_value_json);
    try obj.put(a, "created_at", .{ .integer = record.created_at });
    try obj.put(a, "updated_at", .{ .integer = record.updated_at });
    try obj.put(a, "turns", .{ .integer = @intCast(record.turns) });
    try obj.put(a, "tool_calls", .{ .integer = @intCast(record.tool_calls) });
    try obj.put(a, "failed_tool_calls", .{ .integer = @intCast(record.failed_tool_calls) });

    var history = std.json.Array.init(a);
    for (record.history) |message| {
        var m: std.json.ObjectMap = .empty;
        try putStr(&m, a, "role", message.role);
        try putStr(&m, a, "content", message.content);
        if (message.tool_call_id) |id| {
            try putStr(&m, a, "tool_call_id", id);
        } else {
            try m.put(a, "tool_call_id", .null);
        }
        var calls = std.json.Array.init(a);
        for (message.tool_calls) |call| {
            var c: std.json.ObjectMap = .empty;
            try putStr(&c, a, "id", call.id);
            try putStr(&c, a, "kind", call.kind);
            var f: std.json.ObjectMap = .empty;
            try putStr(&f, a, "name", call.function.name);
            try putStr(&f, a, "arguments", call.function.arguments);
            try c.put(a, "function", .{ .object = f });
            try calls.append(.{ .object = c });
        }
        try m.put(a, "tool_calls", .{ .array = calls });
        try history.append(.{ .object = m });
    }
    try obj.put(a, "history", .{ .array = history });

    return std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = obj }, .{});
}

fn reqString(arena: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = obj.get(key) orelse return error.MissingField;
    return switch (value) {
        .string => |s| try arena.dupe(u8, s),
        else => error.InvalidField,
    };
}

fn optString(arena: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) !?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .null => null,
        .string => |s| try arena.dupe(u8, s),
        else => error.InvalidField,
    };
}

fn optInt(obj: std.json.ObjectMap, key: []const u8) !i64 {
    const value = obj.get(key) orelse return 0;
    return switch (value) {
        .integer => |i| i,
        .float => |f| blk: {
            if (!std.math.isFinite(f) or f != @trunc(f)) return error.InvalidField;
            const two_63: f64 = 9223372036854775808.0;
            if (f < -two_63 or f >= two_63) return error.InvalidField;
            break :blk @intFromFloat(f);
        },
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch return error.InvalidField,
        else => error.InvalidField,
    };
}

/// Decode a checkpoint. Returned record owns all memory from `allocator`.
pub fn decode(allocator: std.mem.Allocator, text: []const u8) !Record {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidCheckpoint,
    };
    var record = Record{};
    errdefer record.deinit(allocator);
    record.task_id = try reqString(allocator, root, "task_id");
    record.owner = try reqString(allocator, root, "owner");
    record.description = try reqString(allocator, root, "description");
    record.prompt = try reqString(allocator, root, "prompt");
    record.subagent_type = try reqString(allocator, root, "subagent_type");
    record.model_spec = try reqString(allocator, root, "model_spec");
    record.output_schema_json = try optString(allocator, root, "output_schema_json");
    record.structured_value_json = try optString(allocator, root, "structured_value_json");
    record.created_at = try optInt(root, "created_at");
    record.updated_at = try optInt(root, "updated_at");
    record.turns = @intCast(@max(try optInt(root, "turns"), 0));
    record.tool_calls = @intCast(@max(try optInt(root, "tool_calls"), 0));
    record.failed_tool_calls = @intCast(@max(try optInt(root, "failed_tool_calls"), 0));

    var history: std.ArrayList(provider.Message) = .empty;
    errdefer {
        for (history.items) |m| m.deinit(allocator);
        history.deinit(allocator);
    }
    if (root.get("history")) |hv| {
        switch (hv) {
            .array => |arr| {
                try history.ensureTotalCapacity(allocator, arr.items.len);
                for (arr.items) |item| {
                    const m = switch (item) {
                        .object => |o| o,
                        else => return error.InvalidCheckpoint,
                    };
                    // Register cleanup for every decoded field before allocating
                    // the next one so a later MissingField/InvalidCheckpoint does
                    // not leak the fields already decoded. Ownership is handled
                    // by the errdefers for this loop-body scope and transferred
                    // to the history list once the message is complete.
                    const role = try reqString(allocator, m, "role");
                    errdefer allocator.free(role);
                    const content = try reqString(allocator, m, "content");
                    errdefer allocator.free(content);
                    const tool_call_id = try optString(allocator, m, "tool_call_id");
                    errdefer if (tool_call_id) |id| allocator.free(id);
                    var calls: std.ArrayList(provider.ToolCall) = .empty;
                    errdefer {
                        for (calls.items) |c| {
                            allocator.free(c.id);
                            allocator.free(c.kind);
                            allocator.free(c.function.name);
                            allocator.free(c.function.arguments);
                        }
                        calls.deinit(allocator);
                    }
                    if (m.get("tool_calls")) |cv| {
                        switch (cv) {
                            .array => |calls_arr| {
                                try calls.ensureTotalCapacity(allocator, calls_arr.items.len);
                                for (calls_arr.items) |ci| {
                                    const co = switch (ci) {
                                        .object => |o| o,
                                        else => return error.InvalidCheckpoint,
                                    };
                                    const fv = co.get("function") orelse return error.MissingField;
                                    const fo = switch (fv) {
                                        .object => |o| o,
                                        else => return error.InvalidCheckpoint,
                                    };
                                    const call_id = try reqString(allocator, co, "id");
                                    errdefer allocator.free(call_id);
                                    const call_kind = try reqString(allocator, co, "kind");
                                    errdefer allocator.free(call_kind);
                                    const fn_name = try reqString(allocator, fo, "name");
                                    errdefer allocator.free(fn_name);
                                    const fn_arguments = try reqString(allocator, fo, "arguments");
                                    errdefer allocator.free(fn_arguments);
                                    try calls.append(allocator, .{
                                        .id = call_id,
                                        .kind = call_kind,
                                        .function = .{
                                            .name = fn_name,
                                            .arguments = fn_arguments,
                                        },
                                    });
                                }
                            },
                            else => return error.InvalidCheckpoint,
                        }
                    }
                    const message = provider.Message{
                        .role = role,
                        .content = content,
                        .tool_calls = try calls.toOwnedSlice(allocator),
                        .tool_call_id = tool_call_id,
                    };
                    history.appendAssumeCapacity(message);
                }
            },
            else => return error.InvalidCheckpoint,
        }
    }
    record.history = try history.toOwnedSlice(allocator);
    return record;
}

/// Escape an arbitrary identifier into a filename-safe component.
pub fn safeFileName(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const hex = "0123456789abcdef";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (raw) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.';
        if (ok and !(c == '.' and out.items.len == 0)) {
            try out.append(allocator, c);
        } else {
            try out.appendSlice(allocator, "%");
            try out.append(allocator, hex[c >> 4]);
            try out.append(allocator, hex[c & 0xf]);
        }
    }
    if (out.items.len == 0) try out.append(allocator, '_');
    return out.toOwnedSlice(allocator);
}

/// Deterministic, filename-safe chat id for a workspace directory so
/// checkpoints survive restarts in the same workspace.
pub fn workspaceChatId(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, cwd, "/");
    // Keep only characters that safeFileName leaves untouched and cap the
    // basename so escaping it again in taskDir cannot exceed a filename
    // component's byte limit.
    var base_buf: [64]u8 = undefined;
    var base_len: usize = 0;
    if (trimmed.len > 0) {
        const candidate = std.fs.path.basename(trimmed);
        if (candidate.len > 0 and !std.mem.eql(u8, candidate, ".") and !std.mem.eql(u8, candidate, "..")) {
            for (candidate) |c| {
                const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
                    (c >= '0' and c <= '9') or c == '-' or c == '_' or (c == '.' and base_len > 0);
                if (!ok) continue;
                if (base_len == base_buf.len) break;
                base_buf[base_len] = c;
                base_len += 1;
            }
        }
    }
    const base: []const u8 = if (base_len > 0) base_buf[0..base_len] else "workspace";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cwd, &digest, .{});
    const alphabet = "0123456789abcdef";
    var hexbuf: [16]u8 = undefined;
    for (digest[0..8], 0..) |byte, i| {
        hexbuf[i * 2] = alphabet[byte >> 4];
        hexbuf[i * 2 + 1] = alphabet[byte & 0xf];
    }
    return std.fmt.allocPrint(allocator, "{s}-{s}", .{ base, hexbuf });
}

pub fn taskDir(allocator: std.mem.Allocator, state_dir: []const u8, chat_id: []const u8) ![]u8 {
    const safe = try safeFileName(allocator, chat_id);
    defer allocator.free(safe);
    return std.fs.path.join(allocator, &.{ state_dir, "tasks", safe });
}

pub fn recordPath(allocator: std.mem.Allocator, state_dir: []const u8, chat_id: []const u8, task_id: []const u8) ![]u8 {
    const dir = try taskDir(allocator, state_dir, chat_id);
    defer allocator.free(dir);
    const safe = try safeFileName(allocator, task_id);
    defer allocator.free(safe);
    const name = try std.fmt.allocPrint(allocator, "{s}.json", .{safe});
    defer allocator.free(name);
    return std.fs.path.join(allocator, &.{ dir, name });
}

pub const max_record_bytes: usize = 16 * 1024 * 1024;

pub fn saveAtomic(allocator: std.mem.Allocator, io: std.Io, path: []const u8, record: Record) !void {
    const text = try encode(allocator, record);
    defer allocator.free(text);
    if (text.len >= max_record_bytes) return error.CheckpointTooLarge;
    if (std.fs.path.dirname(path)) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp);
    const cwd = std.Io.Dir.cwd();
    cwd.writeFile(io, .{ .sub_path = tmp, .data = text }) catch |err| {
        cwd.deleteFile(io, tmp) catch {};
        return err;
    };
    cwd.rename(tmp, cwd, path, io) catch |err| {
        cwd.deleteFile(io, tmp) catch {};
        return err;
    };
}

pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?Record {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_record_bytes)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer allocator.free(bytes);
    return try decode(allocator, bytes);
}

pub fn delete(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

pub fn fileMtimeSeconds(io: std.Io, path: []const u8) ?i64 {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return stat.mtime.toSeconds();
}

test "checkpoint record round-trips messages and tool calls" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const calls = [_]provider.ToolCall{.{
        .id = "call_1",
        .kind = "function",
        .function = .{ .name = "bash", .arguments = "{\"command\":\"ls\"}" },
    }};
    const history = [_]provider.Message{
        .{ .role = "user", .content = "hello" },
        .{ .role = "assistant", .content = "", .tool_calls = @constCast(&calls) },
        .{ .role = "tool", .content = "out", .tool_call_id = "call_1" },
        .{ .role = "assistant", .content = "done" },
    };
    const record = Record{
        .task_id = "t-abc",
        .owner = "main",
        .description = "look around",
        .prompt = "inspect repo",
        .subagent_type = "research",
        .model_spec = "test/model",
        .output_schema_json = "{\"type\":\"object\"}",
        .structured_value_json = "{\"ok\":true}",
        .created_at = 10,
        .updated_at = 20,
        .turns = 2,
        .tool_calls = 1,
        .failed_tool_calls = 0,
        .history = @constCast(&history),
    };
    const text = try encode(a, record);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"task_id\":\"t-abc\"") != null);
    const decoded = try decode(a, text);
    // arena frees everything; avoid deinit double/free complications in arena tests by
    // just checking decoded values.
    try std.testing.expectEqualStrings("t-abc", decoded.task_id);
    try std.testing.expectEqualStrings("inspect repo", decoded.prompt);
    try std.testing.expectEqualStrings("{\"type\":\"object\"}", decoded.output_schema_json.?);
    try std.testing.expectEqual(@as(u64, 2), decoded.turns);
    try std.testing.expectEqual(@as(usize, 4), decoded.history.len);
    try std.testing.expectEqualStrings("assistant", decoded.history[1].role);
    try std.testing.expectEqualStrings("bash", decoded.history[1].tool_calls[0].function.name);
    try std.testing.expectEqualStrings("call_1", decoded.history[2].tool_call_id.?);
}

test "checkpoint decode rejects malformed records" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectError(error.InvalidCheckpoint, decode(a, "[]"));
    try std.testing.expectError(error.MissingField, decode(a, "{}"));
    try std.testing.expectError(error.SyntaxError, decode(a, "{bad"));
}

fn checkpointJsonWithHistory(allocator: std.mem.Allocator, history_json: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"task_id\":\"t-1\",\"owner\":\"main\",\"description\":\"d\",\"prompt\":\"p\",\"subagent_type\":\"research\",\"model_spec\":\"test/model\",\"history\":[{s}]}}",
        .{history_json},
    );
}

test "checkpoint decode frees partial message and tool-call allocations on failure" {
    const a = std.testing.allocator;
    const cases = [_]struct { history: []const u8, expected: anyerror }{
        // Message decoding stops after "role" is already allocated.
        .{ .history = "{\"role\":\"user\"}", .expected = error.MissingField },
        // Second message fails after the first one was built completely.
        .{
            .history = "{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\"}",
            .expected = error.MissingField,
        },
        // tool_call_id allocated, then a malformed tool_calls value.
        .{
            .history = "{\"role\":\"tool\",\"content\":\"out\",\"tool_call_id\":\"c1\",\"tool_calls\":{}}",
            .expected = error.InvalidCheckpoint,
        },
        // Non-object history entry after a complete message.
        .{
            .history = "{\"role\":\"user\",\"content\":\"hi\"},7",
            .expected = error.InvalidCheckpoint,
        },
        // Tool call missing the function object after id/kind exist.
        .{
            .history = "{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"kind\":\"function\"}]}",
            .expected = error.MissingField,
        },
        // Tool call missing id.
        .{
            .history = "{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"kind\":\"function\",\"function\":{\"name\":\"n\",\"arguments\":\"a\"}}]}",
            .expected = error.MissingField,
        },
        // Tool call missing kind.
        .{
            .history = "{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"function\":{\"name\":\"n\",\"arguments\":\"a\"}}]}",
            .expected = error.MissingField,
        },
        // Tool call missing function name.
        .{
            .history = "{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"kind\":\"function\",\"function\":{\"arguments\":\"a\"}}]}",
            .expected = error.MissingField,
        },
        // Tool call missing function arguments.
        .{
            .history = "{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"kind\":\"function\",\"function\":{\"name\":\"n\"}}]}",
            .expected = error.MissingField,
        },
        // Second tool call fails after the first one was appended.
        .{
            .history = "{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"kind\":\"function\",\"function\":{\"name\":\"n\",\"arguments\":\"a\"}},{\"id\":\"c2\",\"kind\":\"function\",\"function\":{\"name\":\"n\"}}]}",
            .expected = error.MissingField,
        },
        // Non-object tool-call entry after a valid tool call was appended.
        .{
            .history = "{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"kind\":\"function\",\"function\":{\"name\":\"n\",\"arguments\":\"a\"}},7]}",
            .expected = error.InvalidCheckpoint,
        },
    };
    for (cases) |case| {
        const text = try checkpointJsonWithHistory(a, case.history);
        defer a.free(text);
        try std.testing.expectError(case.expected, decode(a, text));
    }
}

test "checkpoint decode transfers message ownership to the record under leak detection" {
    const a = std.testing.allocator;
    const text = try checkpointJsonWithHistory(a,
        \\{"role":"user","content":"hi"},{"role":"assistant","content":"","tool_call_id":"c1","tool_calls":[{"id":"c1","kind":"function","function":{"name":"bash","arguments":"{}"}}]}
    );
    defer a.free(text);
    var record = try decode(a, text);
    defer record.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), record.history.len);
    try std.testing.expectEqualStrings("hi", record.history[0].content);
    try std.testing.expectEqualStrings("c1", record.history[1].tool_call_id.?);
    try std.testing.expectEqualStrings("bash", record.history[1].tool_calls[0].function.name);
}

test "checkpoint safe filenames and atomic save/load/delete" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    const safe = try safeFileName(a, "../evil/id");
    try std.testing.expect(std.mem.indexOf(u8, safe, "/") == null);
    try std.testing.expect(std.mem.indexOf(u8, safe, "..") == null);
    try std.testing.expect(!std.mem.eql(u8, safe, "../evil/id"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];
    const path = try recordPath(a, base, "chat/1", "t-1");
    const record = Record{
        .task_id = "t-1",
        .owner = "main",
        .description = "desc",
        .prompt = "p",
        .subagent_type = "research",
        .model_spec = "test/model",
    };
    try saveAtomic(a, io, path, record);
    const loaded = (try load(a, io, path)).?;
    try std.testing.expectEqualStrings("desc", loaded.description);
    delete(io, path);
    try std.testing.expect((try load(a, io, path)) == null);
    var ignored = loaded;
    _ = &ignored;
}

test "checkpoint encode frees scratch json containers under leak detection" {
    const a = std.testing.allocator;
    const record = Record{
        .task_id = "t-mem",
        .owner = "main",
        .description = "d",
        .prompt = "p",
        .subagent_type = "research",
        .model_spec = "test/model",
        .history = &.{},
    };
    const text = try encode(a, record);
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"t-mem\"") != null);
}

test "checkpoint decode rejects out-of-range numeric metadata" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const prefix = "{\"task_id\":\"t-1\",\"owner\":\"main\",\"description\":\"d\",\"prompt\":\"p\",\"subagent_type\":\"research\",\"model_spec\":\"test/model\",\"turns\":";
    const suffix = "}";
    for ([_][]const u8{ "1e100", "9223372036854775808", "1.5" }) |bad| {
        const text = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ prefix, bad, suffix });
        try std.testing.expectError(error.InvalidField, decode(a, text));
    }
    const ok = try std.fmt.allocPrint(a, "{s}2{s}", .{ prefix, suffix });
    const decoded = try decode(a, ok);
    try std.testing.expectEqual(@as(u64, 2), decoded.turns);
}

test "checkpoint saved records over the shared size limit keep the previous file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];
    const path = try recordPath(a, base, "chat", "t-big");
    var record = Record{
        .task_id = "t-big",
        .owner = "main",
        .description = "desc",
        .prompt = "small",
        .subagent_type = "research",
        .model_spec = "test/model",
    };
    try saveAtomic(a, io, path, record);
    const huge = try a.alloc(u8, max_record_bytes);
    @memset(huge, 'x');
    record.prompt = huge;
    try std.testing.expectError(error.CheckpointTooLarge, saveAtomic(a, io, path, record));
    const loaded = (try load(a, io, path)).?;
    try std.testing.expectEqualStrings("small", loaded.prompt);
}

test "checkpoint workspaceChatId bounds long basenames after double escaping" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var name: [16 * 3]u8 = undefined;
    for (0..16) |i| {
        name[i * 3] = 0xe7;
        name[i * 3 + 1] = 0x95;
        name[i * 3 + 2] = 0x8c;
    }
    const cwd = try std.fmt.allocPrint(a, "/workspace/{s}", .{name});
    const chat = try workspaceChatId(a, cwd);
    const dir = try taskDir(a, "/tmp/state", chat);
    const component = std.fs.path.basename(dir);
    try std.testing.expect(component.len <= 255);
    try std.testing.expect(std.mem.startsWith(u8, component, "workspace-"));
    try std.testing.expect(std.mem.indexOf(u8, component, "%") == null);
}

test "checkpoint workspaceChatId is deterministic distinct and filesystem safe" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const one = try workspaceChatId(a, "/home/user/project");
    const two = try workspaceChatId(a, "/home/user/project");
    const other = try workspaceChatId(a, "/home/user/other");
    try std.testing.expectEqualStrings(one, two);
    try std.testing.expect(!std.mem.eql(u8, one, other));
    try std.testing.expect(std.mem.startsWith(u8, one, "project-"));
    try std.testing.expect(std.mem.indexOf(u8, one, "/") == null);
    try std.testing.expect(std.mem.indexOf(u8, one, "..") == null);
    const root = try workspaceChatId(a, "/");
    const dot = try workspaceChatId(a, ".");
    try std.testing.expect(std.mem.startsWith(u8, root, "workspace-"));
    try std.testing.expect(std.mem.startsWith(u8, dot, "workspace-"));
    try std.testing.expect(std.mem.indexOf(u8, root, "/") == null);
}
