//! Line-mode chat REPL. Ported from the Blood `haha.chat` module, with the
//! stdin reader injected as a line-oriented `input_text` buffer and writes
//! routed through `test_support.Output` instead of global stdio.

const std = @import("std");
const config = @import("config.zig");
const http_client = @import("http_client.zig");
const permissions = @import("permissions.zig");
const plan = @import("plan.zig");
const session = @import("session.zig");
const test_support = @import("test_support.zig");
const tool = @import("tool.zig");

pub const RunOptions = struct {
    state_dir: ?[]const u8 = null,
    initial_mode: plan.Mode = .build,
};

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    registry: *tool.Registry,
    cfg: config.ResolvedConfig,
    system_prompt: []const u8,
    input_text: []const u8,
    is_tty: bool,
    output: test_support.Output,
) !void {
    return runWithOptions(allocator, io, registry, cfg, system_prompt, input_text, is_tty, output, .{});
}

pub fn runWithOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    registry: *tool.Registry,
    cfg: config.ResolvedConfig,
    system_prompt: []const u8,
    input_text: []const u8,
    is_tty: bool,
    output: test_support.Output,
    options: RunOptions,
) !void {
    var s = session.Session.init(allocator);
    defer s.deinit();
    s.configurePlan(io, options.state_dir, options.initial_mode);
    var lines = std.mem.splitScalar(u8, input_text, '\n');
    while (true) {
        if (is_tty) {
            try output.writeOut("> ");
        }
        const line = lines.next() orelse break;
        const text = std.mem.trim(u8, line, " \t\r\n");
        if (text.len == 0) continue;
        switch (session.classify(text)) {
            .None => try s.submit(io, registry, cfg, system_prompt, text, output),
            .Compact => try s.compact(registry, cfg, system_prompt, output),
            else => |cmd| {
                if (!try s.handleSlash(cmd, output, registry)) break;
            },
        }
    }
}

// ---------------------------------------------------------------------------
// Tests (ported one-for-one from Blood)
// ---------------------------------------------------------------------------

fn testConfig() config.ResolvedConfig {
    return .{
        .slug = "test",
        .model_id = "test-model",
        .model_spec = "test/test-model",
        .protocol = "openai",
        .base_url = "https://stub.test/v1",
        .api_key = "sk-test",
        .api_key_source = "env:TEST_API_KEY",
        .headers = &.{},
        .context_window = 131_072,
        .max_steps = null,
        .max_retries = 0,
    };
}

fn requestBody(req: http_client.ClientRequest) []const u8 {
    return req.body;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}

test "chat streams replies, clears history, and exits on /exit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try testRegistry(a);
    defer registry.deinit();
    http_client.stubReset(4);
    var cap = test_support.Capture.init(a);
    defer cap.deinit();

    const body =
        \\data: {"choices":[{"delta":{"content":"Hi"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const system_prompt = "test system prompt";
    try run(a, std.testing.io, registry, testConfig(), system_prompt, "hello\n/clear\nsecond\n/exit\nignored\n", false, cap.output());
    try std.testing.expectEqualStrings("Hi\nHi\n", cap.stdoutText());
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 2), sent.len);
    const first = requestBody(sent[0]);
    const second = requestBody(sent[1]);
    try expectContains(first, "hello");
    try expectContains(first, "\"role\":\"system\"");
    try expectContains(first, system_prompt);
    try expectContains(first, "\"tools\":[");
    try expectContains(first, "\"name\":\"bash\"");
    try std.testing.expect(std.mem.indexOf(u8, second, "hello") == null);
    try expectContains(second, "second");
    try expectContains(second, "\"tools\":[");
    try std.testing.expectEqual(@as(usize, 0), http_client.stubOpenBodyCount());
}

test "chat reports provider errors and keeps the REPL alive" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try testRegistry(a);
    defer registry.deinit();
    http_client.stubReset(0);
    var cap = test_support.Capture.init(a);
    defer cap.deinit();

    http_client.stubOnPost("/v1/chat/completions", 500, "server exploded");
    const system_prompt = "test system prompt";
    try run(a, std.testing.io, registry, testConfig(), system_prompt, "bad\n/usage\n/exit\n", false, cap.output());
    try std.testing.expectEqualStrings("input: 0, output: 0, cache read: 0, total: 0\n", cap.stdoutText());
    try expectContains(cap.stderrText(), "error: provider returned HTTP 500: server exploded");
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
}

test "chat tracks usage, /usage prints totals without a request, and /clear keeps them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try testRegistry(a);
    defer registry.deinit();
    http_client.stubReset(5);
    var cap = test_support.Capture.init(a);
    defer cap.deinit();

    const body =
        \\data: {"choices":[{"delta":{"content":"Hi"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":40}}}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const system_prompt = "test system prompt";
    try run(a, std.testing.io, registry, testConfig(), system_prompt, "hello\n/usage\n/clear\n/usage\nsecond\n/usage\n/exit\n", false, cap.output());
    const expected = "Hi\ninput: 60, output: 10, cache read: 40, total: 110\ninput: 60, output: 10, cache read: 40, total: 110\nHi\ninput: 120, output: 20, cache read: 80, total: 220\n";
    try std.testing.expectEqualStrings(expected, cap.stdoutText());
    try std.testing.expectEqual(@as(usize, 2), http_client.stubRequestCount());
    try std.testing.expectEqual(@as(usize, 0), http_client.stubOpenBodyCount());
}

test "chat /compact with empty history reports and keeps the REPL alive" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try testRegistry(a);
    defer registry.deinit();
    http_client.stubReset(0);
    var cap = test_support.Capture.init(a);
    defer cap.deinit();

    const system_prompt = "test system prompt";
    try run(a, std.testing.io, registry, testConfig(), system_prompt, "/compact\n/exit\n", false, cap.output());
    const err = cap.stderrText();
    try expectContains(err, "nothing to compact");
    try std.testing.expect(std.mem.indexOf(u8, err, "error:") == null);
    try std.testing.expectEqualStrings("", cap.stdoutText());
    try std.testing.expectEqual(@as(usize, 0), http_client.stubRequestCount());
}

test "chat line-mode /compact summarizes history and updates /usage" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try testRegistry(a);
    defer registry.deinit();
    http_client.stubReset(4);
    var cap = test_support.Capture.init(a);
    defer cap.deinit();

    const body =
        \\data: {"choices":[{"delta":{"content":"Hi"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":40}}}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const system_prompt = "test system prompt";
    try run(a, std.testing.io, registry, testConfig(), system_prompt, "hello\n/compact\n/usage\n/exit\n", false, cap.output());
    try std.testing.expectEqualStrings("Hi\ninput: 120, output: 20, cache read: 80, total: 220\n", cap.stdoutText());
    const err = cap.stderrText();
    try expectContains(err, "compacting context:");
    try expectContains(err, "compacted context:");
    try std.testing.expect(std.mem.indexOf(u8, err, "error:") == null);
    try std.testing.expectEqual(@as(usize, 2), http_client.stubRequestCount());
    const sent = http_client.stubRequests();
    try std.testing.expect(std.mem.endsWith(u8, sent[0].url, "/v1/chat/completions"));
    try std.testing.expect(std.mem.endsWith(u8, sent[1].url, "/v1/chat/completions"));
    const first = requestBody(sent[0]);
    const second = requestBody(sent[1]);
    try expectContains(first, "\"tools\":[");
    try expectContains(first, "hello");
    try expectContains(second, "You summarize a conversation");
    try expectContains(second, "Summarize the conversation so far");
    try expectContains(second, "hello");
    try std.testing.expect(std.mem.indexOf(u8, second, "\"tools\"") == null);
    try std.testing.expectEqual(@as(usize, 0), http_client.stubOpenBodyCount());
}

const test_permissions_rules = [_]permissions.Rule{
    .{ .tool = "bash", .scope = "*", .effect = .allow },
};
const test_permissions = permissions.Config{ .rules = &test_permissions_rules };

fn testRegistry(allocator: std.mem.Allocator) !*tool.Registry {
    const registry = try allocator.create(tool.Registry);
    registry.* = try tool.Registry.init(allocator, std.testing.io, .{ .permissions = test_permissions });
    return registry;
}

test "chat line mode slash yolo, permissions and unattended denial" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try a.create(tool.Registry);
    registry.* = try tool.Registry.init(a, std.testing.io, .{});
    defer registry.deinit();
    http_client.stubReset(4);
    var cap = test_support.Capture.init(a);
    defer cap.deinit();

    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var cfg = testConfig();
    cfg.max_steps = 1;
    try run(a, std.testing.io, registry, cfg, "test system prompt", "run\n/permissions\n/exit\n", false, cap.output());
    try expectContains(cap.stderrText(), "Permission denied for `bash` `printf out`");
    try expectContains(cap.stderrText(), permissions.UNATTENDED_REASON);
    try expectContains(cap.stdoutText(), "permissions: default=prompt yolo=off");
    try expectContains(cap.stdoutText(), "built-in rules:");

    http_client.stubReset(4);
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    cap.reset();
    try run(a, std.testing.io, registry, cfg, "test system prompt", "/yolo\nrun\n/exit\n", false, cap.output());
    try expectContains(cap.stdoutText(), "yolo mode on (prompts skipped; deny rules still apply)");
    try expectContains(cap.stderrText(), "out\nExit code: 0");
}

test "chat line mode yolo seed runs bash without prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try a.create(tool.Registry);
    registry.* = try tool.Registry.init(a, std.testing.io, .{ .yolo = true });
    defer registry.deinit();
    http_client.stubReset(4);
    var cap = test_support.Capture.init(a);
    defer cap.deinit();

    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var cfg = testConfig();
    cfg.max_steps = 1;
    try run(a, std.testing.io, registry, cfg, "test system prompt", "run\n/exit\n", false, cap.output());
    try expectContains(cap.stderrText(), "out\nExit code: 0");
}

test "chat line mode /plan injects prompt and compaction uses base prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try testRegistry(a);
    defer registry.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    http_client.stubReset(8);
    var cap = test_support.Capture.init(a);
    defer cap.deinit();
    const body =
        \\data: {"choices":[{"delta":{"content":"Hi"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":40}}}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const system_prompt = "test system prompt";
    try runWithOptions(
        a,
        std.testing.io,
        registry,
        testConfig(),
        system_prompt,
        "/plan\nhello\n/compact\nagain\n/exit\n",
        false,
        cap.output(),
        .{ .state_dir = base },
    );
    const out = cap.stdoutText();
    try expectContains(out, "plan mode on (");
    try expectContains(out, base);
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 3), sent.len);
    const first = requestBody(sent[0]);
    const second = requestBody(sent[1]);
    const third = requestBody(sent[2]);
    try expectContains(first, "test system prompt");
    try expectContains(first, "# Plan Mode");
    try expectContains(first, base);
    try expectContains(first, "plan_write");
    try expectContains(second, "You summarize a conversation");
    try std.testing.expect(std.mem.indexOf(u8, second, "# Plan Mode") == null);
    try expectContains(third, "# Plan Mode");
    try std.testing.expect(registry.planPath() == null);
}

test "chat line mode plan_write tool writes the active plan file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try testRegistry(a);
    defer registry.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    http_client.stubReset(8);
    var cap = test_support.Capture.init(a);
    defer cap.deinit();
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"plan_write","arguments":"{\"content\":\"# Ship it\\n\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var cfg = testConfig();
    cfg.max_steps = 1;
    try runWithOptions(
        a,
        std.testing.io,
        registry,
        cfg,
        "test system prompt",
        "/plan\ndraft\n/exit\n",
        false,
        cap.output(),
        .{ .state_dir = base },
    );
    const out = cap.stdoutText();
    const marker = "plan mode on (";
    const start = std.mem.indexOf(u8, out, marker) orelse return error.TestUnexpectedResult;
    const rest = out[start + marker.len ..];
    const end = std.mem.indexOfScalar(u8, rest, ')') orelse return error.TestUnexpectedResult;
    const plan_path = rest[0..end];
    const written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, plan_path, a, .limited(1024 * 1024));
    try std.testing.expectEqualStrings("# Ship it\n", written);
}
