//! Line-mode chat REPL. Ported from the Blood `haha.chat` module, with the
//! stdin reader injected as a line-oriented `input_text` buffer and writes
//! routed through `test_support.Output` instead of global stdio.

const std = @import("std");
const checkpoint = @import("checkpoint.zig");
const config = @import("config.zig");
const http_client = @import("http_client.zig");
const permissions = @import("permissions.zig");
const plan = @import("plan.zig");
const session = @import("session.zig");
const tasks = @import("tasks.zig");
const test_support = @import("test_support.zig");
const tool = @import("tool.zig");

pub const RunOptions = struct {
    state_dir: ?[]const u8 = null,
    initial_mode: plan.Mode = .build,
    task_runtime: ?tasks.Runtime = null,
    thread_allocator: ?std.mem.Allocator = null,
    chat_id: ?[]const u8 = null,
};

const LineSink = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    queue: std.ArrayList([]u8) = .empty,

    fn onResult(raw: ?*anyopaque, completion: tasks.Completion) void {
        const self: *LineSink = @ptrCast(@alignCast(raw.?));
        const message = tasks.formatCompletionMessage(self.allocator, completion) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.queue.append(self.allocator, message) catch self.allocator.free(message);
    }

    fn hasPending(self: *LineSink) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.queue.items.len > 0;
    }

    fn take(self: *LineSink, allocator: std.mem.Allocator) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.queue.items.len == 0) return null;
        const owned = self.queue.orderedRemove(0);
        defer self.allocator.free(owned);
        return allocator.dupe(u8, owned) catch null;
    }

    fn deinit(self: *LineSink) void {
        for (self.queue.items) |msg| self.allocator.free(msg);
        self.queue.deinit(self.allocator);
        self.queue = .empty;
    }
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

    const task_allocator = options.thread_allocator orelse allocator;
    const runtime = options.task_runtime orelse tasks.fallbackRuntime(cfg, options.state_dir orelse "", registry.permissions);
    var sink = LineSink{ .allocator = task_allocator, .io = io };
    defer sink.deinit();
    const chat_id = options.chat_id orelse try checkpoint.workspaceChatId(task_allocator, runtime.cwd);
    defer if (options.chat_id == null) task_allocator.free(chat_id);
    const manager = try tasks.TaskManager.init(task_allocator, io, runtime, chat_id, .{
        .ctx = @ptrCast(&sink),
        .on_result = LineSink.onResult,
    });
    defer manager.deinit();
    registry.setSubagentBridge(manager.bridge());
    defer registry.setSubagentBridge(null);
    registry.setSubagentOptions(cfg.subagents);
    registry.setAudience(tool.Audience.main);

    var lines = std.mem.splitScalar(u8, input_text, '\n');
    while (true) {
        try drainBackground(&s, &sink, manager, allocator, io, registry, cfg, system_prompt, output);
        if (is_tty) {
            try output.writeOut("> ");
        }
        const line = lines.next() orelse break;
        const text = std.mem.trim(u8, line, " \t\r\n");
        if (text.len == 0) continue;
        switch (session.classify(text)) {
            .None => try s.submit(io, registry, cfg, system_prompt, text, output),
            .Compact => try s.compact(registry, cfg, system_prompt, output),
            .Tasks => {
                const listing = try tasks.formatList(manager, allocator);
                defer allocator.free(listing);
                try output.writeOut(listing);
            },
            else => |cmd| {
                if (!try s.handleSlash(cmd, output, registry)) break;
            },
        }
        try drainBackground(&s, &sink, manager, allocator, io, registry, cfg, system_prompt, output);
    }
    // Drain background results after input ends, waiting for active tasks.
    while (true) {
        try drainBackground(&s, &sink, manager, allocator, io, registry, cfg, system_prompt, output);
        if (!manager.hasActiveTasks() and !sink.hasPending()) break;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
}

fn drainBackground(
    s: *session.Session,
    sink: *LineSink,
    manager: *tasks.TaskManager,
    allocator: std.mem.Allocator,
    io: std.Io,
    registry: *tool.Registry,
    cfg: config.ResolvedConfig,
    system_prompt: []const u8,
    output: test_support.Output,
) !void {
    _ = manager;
    while (sink.take(allocator)) |msg| {
        defer allocator.free(msg);
        try s.submit(io, registry, cfg, system_prompt, msg, output);
        // Drain tasks that completed while that turn ran.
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

fn taskTestConfig(a: std.mem.Allocator) !config.ResolvedConfig {
    var cfg = testConfig();
    cfg.slug = "p";
    cfg.model_id = "m";
    cfg.model_spec = "p/m";
    cfg.providers = switch (config.parse_providers(a,
        \\[p]
        \\protocol = "openai"
        \\base_url = "https://stub.test/v1"
        \\api_key = "sk-test"
        \\default_model = "p/m"
        \\
        \\[[p.models]]
        \\id = "m"
        \\tier = "medium"
        \\
    )) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    cfg.subagents = .{};
    return cfg;
}

test "chat line mode runs foreground task tool through host bridge" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try a.create(tool.Registry);
    registry.* = try tool.Registry.init(a, std.testing.io, .{ .yolo = true });
    defer registry.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var cfg = try taskTestConfig(a);
    cfg.subagents = .{};
    const runtime = tasks.fallbackRuntime(cfg, base, registry.permissions);
    http_client.stubReset(0);
    const parent_task_call =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"task","arguments":"{\"description\":\"sub\",\"prompt\":\"do sub\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const sub_answer =
        \\data: {"choices":[{"delta":{"content":"sub answer"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const parent_final =
        \\data: {"choices":[{"delta":{"content":"parent done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ parent_task_call, sub_answer, parent_final };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    var cap = test_support.Capture.init(a);
    defer cap.deinit();
    try runWithOptions(a, std.testing.io, registry, cfg, "test system prompt", "delegate now\n/exit\n", false, cap.output(), .{
        .state_dir = base,
        .task_runtime = runtime,
        .thread_allocator = std.heap.smp_allocator,
    });
    try std.testing.expectEqual(@as(usize, 3), http_client.stubRequestCount());
    try expectContains(cap.stdoutText(), "parent done");
    try expectContains(cap.stderrText(), "sub answer");
    try expectContains(cap.stderrText(), "Stats: 1 turns, 0 tool calls");
    const sent = http_client.stubRequests();
    try expectContains(sent[0].body, "\"name\":\"task\"");
    try expectContains(sent[1].body, "research sub-agent");
    try expectContains(sent[2].body, "sub answer");
}

test "chat line mode /tasks reports empty and background results drain after input" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try a.create(tool.Registry);
    registry.* = try tool.Registry.init(a, std.testing.io, .{ .yolo = true });
    defer registry.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var cfg = try taskTestConfig(a);
    cfg.subagents = .{};
    const runtime = tasks.fallbackRuntime(cfg, base, registry.permissions);
    http_client.stubReset(0);
    const parent_task_call =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"task","arguments":"{\"description\":\"bg job\",\"prompt\":\"work\",\"background\":true}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const done_body =
        \\data: {"choices":[{"delta":{"content":"ok"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ parent_task_call, done_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    var cap = test_support.Capture.init(a);
    defer cap.deinit();
    try runWithOptions(a, std.testing.io, registry, cfg, "test system prompt", "/tasks\nstart bg\n/exit\n", false, cap.output(), .{
        .state_dir = base,
        .task_runtime = runtime,
        .thread_allocator = std.heap.smp_allocator,
    });
    try expectContains(cap.stdoutText(), "No tasks.");
    try expectContains(cap.stderrText(), "Started background task");
    const sent = http_client.stubRequests();
    var found_result_turn = false;
    for (sent) |req| {
        if (std.mem.indexOf(u8, req.body, "Background task t-") != null and
            std.mem.indexOf(u8, req.body, "bg job") != null and
            std.mem.indexOf(u8, req.body, "finished") != null)
        {
            found_result_turn = true;
        }
    }
    try std.testing.expect(found_result_turn);
}

test "chat line mode /tasks lists background tasks while running" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try a.create(tool.Registry);
    registry.* = try tool.Registry.init(a, std.testing.io, .{ .yolo = true });
    defer registry.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var cfg = try taskTestConfig(a);
    cfg.subagents = .{};
    const runtime = tasks.fallbackRuntime(cfg, base, registry.permissions);
    http_client.stubReset(0);
    const parent_task_call =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"task","arguments":"{\"description\":\"slow bg\",\"prompt\":\"sleep\",\"background\":true}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const done_body =
        \\data: {"choices":[{"delta":{"content":"ok"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ parent_task_call, done_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    var cap = test_support.Capture.init(a);
    defer cap.deinit();
    try runWithOptions(a, std.testing.io, registry, cfg, "test system prompt", "start\n/tasks\n/exit\n", false, cap.output(), .{
        .state_dir = base,
        .task_runtime = runtime,
        .thread_allocator = std.heap.smp_allocator,
    });
    try expectContains(cap.stdoutText(), "slow bg");
    try expectContains(cap.stdoutText(), "Tasks:");
}
