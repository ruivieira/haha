//! Tool definitions and bash execution. Ported from the Blood `haha.tool`
//! module.

const std = @import("std");
const provider = @import("provider.zig");
const text_mod = @import("text.zig");

pub const BASH_TOOL_NAME: []const u8 = "bash";
pub const BASH_TIMEOUT_NS: u64 = 120_000_000_000;
pub const MAX_TOOL_OUTPUT_BYTES: u64 = 16_384;

pub const ToolOutcome = struct {
    text: []const u8,
    output: []const u8,
    annotation: []const u8,
    is_error: bool,
};

pub const ToolCallInfo = struct {
    name: []const u8,
    summary: []const u8,
};

const bash_defs = [_]provider.ToolDef{.{
    .kind = "function",
    .function = .{
        .name = BASH_TOOL_NAME,
        .description = "Run a shell command with /bin/sh -c in the current working directory.",
        .parameters = .{
            .kind = "object",
            .properties = .{
                .command = .{
                    .kind = "string",
                    .description = "The shell command to execute.",
                },
            },
            .required = &.{"command"},
        },
    },
}};

pub fn definitions(_: std.mem.Allocator) []provider.ToolDef {
    return @constCast(&bash_defs);
}

/// Parse the bash tool arguments, returning a non-empty trimmed command.
fn parseCommand(allocator: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, raw, .{}) catch return null;
    const obj = switch (parsed) {
        .object => |o| o,
        else => return null,
    };
    const val = obj.get("command") orelse return null;
    const cmd = switch (val) {
        .string => |s| s,
        else => return null,
    };
    const trimmed = std.mem.trim(u8, cmd, " \t\r\n");
    if (trimmed.len == 0) return null;
    // Blood returns the original (untrimmed) command string when non-blank.
    return allocator.dupe(u8, cmd) catch null;
}

fn errorOutcome(allocator: std.mem.Allocator, message: []const u8) !ToolOutcome {
    const msg = try allocator.dupe(u8, message);
    return .{
        .text = msg,
        .output = msg,
        .annotation = "",
        .is_error = true,
    };
}

fn callSummary(allocator: std.mem.Allocator, call: provider.ToolCall) ![]const u8 {
    if (std.mem.eql(u8, call.function.name, BASH_TOOL_NAME)) {
        if (parseCommand(allocator, call.function.arguments)) |command| {
            return std.fmt.allocPrint(allocator, "$ {s}", .{command});
        }
    }
    return std.fmt.allocPrint(allocator, "{s} {s}", .{ call.function.name, call.function.arguments });
}

pub fn callInfo(allocator: std.mem.Allocator, call: provider.ToolCall) !ToolCallInfo {
    if (std.mem.eql(u8, call.function.name, BASH_TOOL_NAME)) {
        if (parseCommand(allocator, call.function.arguments)) |command| {
            return .{ .name = BASH_TOOL_NAME, .summary = command };
        }
    }
    return .{
        .name = try allocator.dupe(u8, call.function.name),
        .summary = try allocator.dupe(u8, call.function.arguments),
    };
}

pub fn execute(allocator: std.mem.Allocator, io: std.Io, call: provider.ToolCall) !ToolOutcome {
    if (!std.mem.eql(u8, call.function.name, BASH_TOOL_NAME)) {
        const msg = try std.fmt.allocPrint(allocator, "unknown tool '{s}'", .{call.function.name});
        return errorOutcome(allocator, msg);
    }
    const command: []const u8 = parseCommand(allocator, call.function.arguments) orelse {
        return errorOutcome(allocator, "invalid arguments for bash: expected a JSON object with a non-empty string field 'command'");
    };

    const argv = [_][]const u8{ "/bin/sh", "-c", command };
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromNanoseconds(@intCast(BASH_TIMEOUT_NS)),
        .clock = .awake,
    } };
    const run_result = std.process.run(allocator, io, .{
        .argv = &argv,
        .timeout = timeout,
    }) catch |err| switch (err) {
        error.Timeout => {
            return .{
                .text = try allocator.dupe(u8, "Timed out"),
                .output = try allocator.dupe(u8, ""),
                .annotation = try allocator.dupe(u8, "Timed out"),
                .is_error = true,
            };
        },
        else => {
            const msg = try std.fmt.allocPrint(allocator, "failed to run command: {s}", .{@errorName(err)});
            return errorOutcome(allocator, msg);
        },
    };

    var annotation: []const u8 = "";
    var is_error = false;
    switch (run_result.term) {
        .exited => |code| {
            annotation = try std.fmt.allocPrint(allocator, "Exit code: {d}", .{code});
            if (code != 0) is_error = true;
        },
        .signal => |sig| {
            annotation = try std.fmt.allocPrint(allocator, "Terminated by signal {d}", .{@backingInt(sig)});
            is_error = true;
        },
        .stopped => |sig| {
            annotation = try std.fmt.allocPrint(allocator, "Terminated by signal {d}", .{@backingInt(sig)});
            is_error = true;
        },
        .unknown => {
            annotation = try allocator.dupe(u8, "Unknown exit status");
            is_error = true;
        },
    }

    const output_text = try std.mem.concat(allocator, u8, &.{ run_result.stdout, run_result.stderr });
    var combined: std.ArrayList(u8) = .empty;
    try combined.appendSlice(allocator, output_text);
    if (combined.items.len > 0 and !std.mem.endsWith(u8, combined.items, "\n")) {
        try combined.append(allocator, '\n');
    }
    try combined.appendSlice(allocator, annotation);

    return .{
        .text = try truncateOutput(allocator, combined.items, MAX_TOOL_OUTPUT_BYTES),
        .output = try truncateOutput(allocator, output_text, MAX_TOOL_OUTPUT_BYTES),
        .annotation = try allocator.dupe(u8, annotation),
        .is_error = is_error,
    };
}

pub fn truncateOutput(allocator: std.mem.Allocator, text: []const u8, limit: u64) ![]u8 {
    const n: u64 = text.len;
    if (n <= limit) return allocator.dupe(u8, text);
    const half = limit / 2;
    const head_end = text_mod.floorCharBoundary(text, half);
    const tail_start = text_mod.floorCharBoundary(text, n - half);
    const omitted = tail_start - head_end;
    const marker = try std.fmt.allocPrint(allocator, "\n... [{d} bytes omitted] ...\n", .{omitted});
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, text[0..@intCast(head_end)]);
    try out.appendSlice(allocator, marker);
    try out.appendSlice(allocator, text[@intCast(tail_start)..]);
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests (ported one-for-one from Blood)
// ---------------------------------------------------------------------------

fn testCall(name: []const u8, arguments: []const u8) provider.ToolCall {
    return .{
        .id = "call_1",
        .kind = "function",
        .function = .{ .name = name, .arguments = arguments },
    };
}

fn repeated(allocator: std.mem.Allocator, ch: []const u8, count: u64) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        try out.appendSlice(allocator, ch);
    }
    return out.toOwnedSlice(allocator);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}

test "tool definitions describe the bash function schema" {
    const arena = std.testing.allocator;
    const defs = definitions(arena);
    try std.testing.expectEqual(@as(usize, 1), defs.len);
    const def = defs[0];
    try std.testing.expectEqualStrings("function", def.kind);
    try std.testing.expectEqualStrings(BASH_TOOL_NAME, def.function.name);
    try std.testing.expect(def.function.description.len > 0);
    const params = def.function.parameters;
    try std.testing.expectEqualStrings("object", params.kind);
    try std.testing.expectEqual(@as(usize, 1), params.required.len);
    try std.testing.expectEqualStrings("command", params.required[0]);
    try std.testing.expectEqualStrings("string", params.properties.command.kind);
    try std.testing.expect(params.properties.command.description.len > 0);
    const encoded = try provider.encodeToolDef(arena, def);
    defer arena.free(encoded);
    try expectContains(encoded, "\"type\":\"function\"");
    try expectContains(encoded, "\"name\":\"bash\"");
    try expectContains(encoded, "\"parameters\":{\"type\":\"object\"");
    try expectContains(encoded, "\"required\":[\"command\"]");
}

test "tool call summary renders parsed commands and fallbacks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("$ ls -la", try callSummary(arena, testCall("bash", "{\"command\":\"ls -la\"}")));
    try std.testing.expectEqualStrings("bash {broken", try callSummary(arena, testCall("bash", "{broken")));
    try std.testing.expectEqualStrings("read {\"path\":\"x\"}", try callSummary(arena, testCall("read", "{\"path\":\"x\"}")));
}

test "tool execute rejects malformed missing empty and unknown calls" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    const malformed = try execute(arena, io, testCall("bash", "{broken"));
    try std.testing.expect(malformed.is_error and std.mem.indexOf(u8, malformed.text, "invalid arguments") != null);

    const missing = try execute(arena, io, testCall("bash", "{}"));
    try std.testing.expect(missing.is_error and std.mem.indexOf(u8, missing.text, "invalid arguments") != null);

    const empty = try execute(arena, io, testCall("bash", "{\"command\":\"\"}"));
    try std.testing.expect(empty.is_error and std.mem.indexOf(u8, empty.text, "invalid arguments") != null);

    const blank = try execute(arena, io, testCall("bash", "{\"command\":\"   \"}"));
    try std.testing.expect(blank.is_error and std.mem.indexOf(u8, blank.text, "invalid arguments") != null);

    const unknown = try execute(arena, io, testCall("read", "{\"path\":\"x\"}"));
    try std.testing.expect(unknown.is_error and std.mem.indexOf(u8, unknown.text, "unknown tool 'read'") != null);
}

test "tool execute runs commands through /bin/sh and annotates output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    const ok = try execute(arena, io, testCall("bash", "{\"command\":\"printf 'out'; printf 'err' >&2\"}"));
    try std.testing.expect(!ok.is_error);
    try std.testing.expectEqualStrings("outerr\nExit code: 0", ok.text);

    const silent = try execute(arena, io, testCall("bash", "{\"command\":\"true\"}"));
    try std.testing.expect(!silent.is_error);
    try std.testing.expectEqualStrings("Exit code: 0", silent.text);

    const failed = try execute(arena, io, testCall("bash", "{\"command\":\"printf 'x'; exit 3\"}"));
    try std.testing.expect(failed.is_error);
    try std.testing.expectEqualStrings("x\nExit code: 3", failed.text);

    const stderr_only = try execute(arena, io, testCall("bash", "{\"command\":\"printf 'oops' >&2\"}"));
    try std.testing.expect(!stderr_only.is_error);
    try std.testing.expectEqualStrings("oops\nExit code: 0", stderr_only.text);
}

test "truncate_output keeps short text and splits long output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("short", try truncateOutput(arena, "short", 10));

    const long = try repeated(arena, "x", 100);
    const cut = try truncateOutput(arena, long, 20);
    try std.testing.expect(std.mem.startsWith(u8, cut, "xxxxxxxxxx"));
    try std.testing.expect(std.mem.endsWith(u8, cut, "xxxxxxxxxx"));
    try expectContains(cut, "... [80 bytes omitted] ...");
    try std.testing.expectEqual(@as(usize, 20) + "\n... [80 bytes omitted] ...\n".len, cut.len);

    const utf8 = try repeated(arena, "é", 10);
    const cut_utf8 = try truncateOutput(arena, utf8, 11);
    try std.testing.expect(std.mem.startsWith(u8, cut_utf8, "éé"));
    try std.testing.expect(std.mem.endsWith(u8, cut_utf8, "ééé"));
    try expectContains(cut_utf8, "... [10 bytes omitted] ...");
}

test "tool call_info exposes structured name and summary" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = try callInfo(arena, testCall("bash", "{\"command\":\"ls -la\"}"));
    try std.testing.expectEqualStrings("bash", parsed.name);
    try std.testing.expectEqualStrings("ls -la", parsed.summary);
    const malformed = try callInfo(arena, testCall("bash", "{broken"));
    try std.testing.expectEqualStrings("bash", malformed.name);
    try std.testing.expectEqualStrings("{broken", malformed.summary);
    const unknown = try callInfo(arena, testCall("read", "{\"path\":\"x\"}"));
    try std.testing.expectEqualStrings("read", unknown.name);
    try std.testing.expectEqualStrings("{\"path\":\"x\"}", unknown.summary);
}

test "tool outcome carries output and annotation matching text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    const ok = try execute(arena, io, testCall("bash", "{\"command\":\"printf 'out'; printf 'err' >&2\"}"));
    try std.testing.expectEqualStrings("outerr", ok.output);
    try std.testing.expectEqualStrings("Exit code: 0", ok.annotation);
    try std.testing.expectEqualStrings("outerr\nExit code: 0", ok.text);

    const silent = try execute(arena, io, testCall("bash", "{\"command\":\"true\"}"));
    try std.testing.expectEqualStrings("", silent.output);
    try std.testing.expectEqualStrings("Exit code: 0", silent.annotation);
    try std.testing.expectEqualStrings(silent.annotation, silent.text);

    const failed = try execute(arena, io, testCall("bash", "{\"command\":\"printf 'x'; exit 3\"}"));
    try std.testing.expect(failed.is_error);
    try std.testing.expectEqualStrings("x", failed.output);
    try std.testing.expectEqualStrings("Exit code: 3", failed.annotation);
    try std.testing.expectEqualStrings("x\nExit code: 3", failed.text);

    const malformed = try execute(arena, io, testCall("bash", "{broken"));
    try std.testing.expect(malformed.is_error);
    try std.testing.expectEqualStrings("", malformed.annotation);
    try std.testing.expectEqualStrings(malformed.text, malformed.output);
    try expectContains(malformed.text, "invalid arguments");

    const unknown = try execute(arena, io, testCall("read", "{\"path\":\"x\"}"));
    try std.testing.expect(unknown.is_error);
    try std.testing.expectEqualStrings("", unknown.annotation);
    try std.testing.expectEqualStrings(unknown.text, unknown.output);
    try expectContains(unknown.text, "unknown tool 'read'");
}
