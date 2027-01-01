//! Line-mode session state and slash-command handling. Ported from the Blood
//! `haha.session` module.

const std = @import("std");
const agent = @import("agent.zig");
const config = @import("config.zig");
const context = @import("context.zig");
const http_client = @import("http_client.zig");
const permissions = @import("permissions.zig");
const plan = @import("plan.zig");
const provider = @import("provider.zig");
const test_support = @import("test_support.zig");
const tool = @import("tool.zig");

pub const SlashCommand = enum {
    Clear,
    Usage,
    Compact,
    Yolo,
    Permissions,
    Plan,
    Tasks,
    Exit,
    None,
};

pub fn classify(text: []const u8) SlashCommand {
    if (std.mem.eql(u8, text, "/exit") or std.mem.eql(u8, text, "/quit")) return .Exit;
    if (std.mem.eql(u8, text, "/clear")) return .Clear;
    if (std.mem.eql(u8, text, "/usage")) return .Usage;
    if (std.mem.eql(u8, text, "/compact")) return .Compact;
    if (std.mem.eql(u8, text, "/yolo")) return .Yolo;
    if (std.mem.eql(u8, text, "/permissions")) return .Permissions;
    if (std.mem.eql(u8, text, "/plan")) return .Plan;
    if (std.mem.eql(u8, text, "/tasks")) return .Tasks;
    return .None;
}

pub const Session = struct {
    allocator: std.mem.Allocator,
    history: std.ArrayList(provider.Message) = .empty,
    usage: provider.Usage = .{ .input = 0, .output = 0, .cache_read = 0 },
    gauge: context.Gauge = .{},
    mode: plan.Mode = .build,
    plan_state: plan.State,
    plan_io: ?std.Io = null,
    state_dir: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator) Session {
        return .{
            .allocator = allocator,
            .plan_state = plan.State.init(allocator),
        };
    }

    pub fn configurePlan(
        self: *Session,
        io: std.Io,
        state_dir: ?[]const u8,
        initial_mode: plan.Mode,
    ) void {
        self.plan_io = io;
        self.state_dir = state_dir;
        self.mode = initial_mode;
        if (initial_mode == .plan) self.plan_state.allocatePath(self.plan_io, self.state_dir);
    }

    /// Plan file path for the active turn, only while plan mode is on.
    pub fn planPath(self: *const Session) ?[]const u8 {
        if (self.mode != .plan) return null;
        return self.plan_state.path();
    }

    pub fn togglePlanMode(self: *Session) bool {
        if (self.mode == .plan) {
            self.mode = .build;
            return false;
        }
        self.mode = .plan;
        self.plan_state.allocatePath(self.plan_io, self.state_dir);
        return true;
    }

    fn freeHistory(self: *Session) void {
        for (self.history.items) |message| message.deinit(self.allocator);
        self.history.clearRetainingCapacity();
    }

    pub fn deinit(self: *Session) void {
        self.freeHistory();
        self.history.deinit(self.allocator);
        self.history = .empty;
        self.plan_state.deinit();
    }

    pub fn clear(self: *Session) void {
        self.freeHistory();
        self.gauge = context.Gauge.new();
        self.plan_state.reset();
        if (self.mode == .plan) self.plan_state.allocatePath(self.plan_io, self.state_dir);
    }

    pub fn usageLine(self: *Session) ![]u8 {
        return provider.describeUsage(self.allocator, self.usage);
    }

    pub fn beginUser(self: *Session, text: []const u8) !void {
        const message = provider.Message{
            .role = "user",
            .content = text,
        };
        const cloned = try message.clone(self.allocator);
        errdefer cloned.deinit(self.allocator);
        try self.history.append(self.allocator, cloned);
        const added = [_]provider.Message{message};
        self.gauge.append(&added);
    }

    pub fn rollbackUser(self: *Session) void {
        const n = self.history.items.len;
        if (n > 0 and std.mem.eql(u8, self.history.items[n - 1].role, "user")) {
            const removed = self.history.items[n - 1];
            const slice = [_]provider.Message{removed};
            const estimate = context.estimateMessageTokens(&slice);
            if (estimate >= self.gauge.appended) {
                self.gauge.appended = 0;
            } else {
                self.gauge.appended = self.gauge.appended - estimate;
            }
            _ = self.history.pop();
            removed.deinit(self.allocator);
        }
    }

    pub fn addUsage(self: *Session, u: provider.Usage) void {
        self.usage = .{
            .input = self.usage.input + u.input,
            .output = self.usage.output + u.output,
            .cache_read = self.usage.cache_read + u.cache_read,
        };
    }

    pub fn finishTurn(
        self: *Session,
        messages: []const provider.Message,
        usage: ?provider.Usage,
        gauge: context.Gauge,
    ) !void {
        var next: std.ArrayList(provider.Message) = .empty;
        errdefer {
            for (next.items) |message| message.deinit(self.allocator);
            next.deinit(self.allocator);
        }
        try next.ensureTotalCapacity(self.allocator, messages.len);
        for (messages) |message| {
            const cloned = try message.clone(self.allocator);
            next.appendAssumeCapacity(cloned);
        }
        self.freeHistory();
        self.history.deinit(self.allocator);
        self.history = next;
        if (usage) |u| {
            self.addUsage(u);
        }
        self.gauge = gauge;
    }

    pub fn handleSlash(self: *Session, cmd: SlashCommand, output: test_support.Output, registry: *tool.Registry) anyerror!bool {
        switch (cmd) {
            .Clear => {
                self.clear();
                return true;
            },
            .Usage => {
                const line = try self.usageLine();
                try output.writeOut(line);
                try output.writeOut("\n");
                return true;
            },
            .Compact => return true,
            .Plan => {
                const on = self.togglePlanMode();
                if (on) {
                    try output.writeOut("plan mode on (");
                    try output.writeOut(self.plan_state.path() orelse "");
                    try output.writeOut(")\n");
                } else {
                    try output.writeOut("plan mode off\n");
                }
                return true;
            },
            .Yolo => {
                const on = registry.permissions.toggleYolo();
                if (on) {
                    try output.writeOut("yolo mode on (prompts skipped; deny rules still apply)\n");
                } else {
                    try output.writeOut("yolo mode off\n");
                }
                return true;
            },
            .Permissions => {
                const text = try registry.permissions.describe(self.allocator);
                try output.writeOut(text);
                return true;
            },
            .Tasks => return true,
            .Exit => return false,
            .None => return true,
        }
    }

    pub fn submit(
        self: *Session,
        io: std.Io,
        registry: *tool.Registry,
        cfg: config.ResolvedConfig,
        system_prompt: []const u8,
        text: []const u8,
        output: test_support.Output,
    ) anyerror!void {
        try self.beginUser(text);
        const active_plan = self.planPath();
        const effective_system = if (active_plan) |p|
            try plan.withPrompt(self.allocator, system_prompt, p)
        else
            null;
        defer if (effective_system) |prompt| self.allocator.free(prompt);
        registry.setPlanPath(active_plan);
        defer registry.setPlanPath(null);
        var ctx = SubmitCtx{ .allocator = self.allocator, .output = output };
        const result = agent.runTurn(
            self.allocator,
            io,
            registry,
            cfg,
            effective_system orelse system_prompt,
            self.history.items,
            self.gauge,
            ctx.callback(),
        );
        switch (result) {
            .ok => |outcome| {
                var newline_ok = true;
                output.writeOut("\n") catch |err| {
                    const message = try std.fmt.allocPrint(
                        self.allocator,
                        "failed to write response to stdout: {s}",
                        .{@errorName(err)},
                    );
                    try output.writeErr("error: ");
                    try output.writeErr(message);
                    try output.writeErr("\n");
                    newline_ok = false;
                };
                if (newline_ok) {
                    try self.finishTurn(outcome.messages, outcome.usage, outcome.gauge);
                    if (outcome.limit_reached) |limit| {
                        const notice = try agent.limitNotice(self.allocator, limit);
                        try output.writeErr(notice);
                        try output.writeErr("\n");
                    }
                } else {
                    self.rollbackUser();
                }
            },
            .err => |err| {
                const message = if (ctx.write_failed)
                    ctx.write_err
                else
                    try agent.describe(self.allocator, err);
                try output.writeErr("error: ");
                try output.writeErr(message);
                try output.writeErr("\n");
                self.rollbackUser();
            },
        }
    }

    pub fn compact(
        self: *Session,
        registry: *tool.Registry,
        cfg: config.ResolvedConfig,
        system_prompt: []const u8,
        output: test_support.Output,
    ) anyerror!void {
        if (self.history.items.len == 0) {
            try output.writeErr("nothing to compact\n");
            return;
        }
        registry.setPlanPath(null);
        var ctx = CompactCtx{ .allocator = self.allocator, .output = output };
        const result = agent.compact(
            self.allocator,
            registry,
            cfg,
            system_prompt,
            self.history.items,
            self.gauge,
            ctx.callback(),
        );
        switch (result) {
            .ok => |outcome| {
                defer provider.freeMessages(self.allocator, outcome.messages);
                var next: std.ArrayList(provider.Message) = .empty;
                errdefer {
                    for (next.items) |message| message.deinit(self.allocator);
                    next.deinit(self.allocator);
                }
                try next.ensureTotalCapacity(self.allocator, outcome.messages.len);
                for (outcome.messages) |message| {
                    next.appendAssumeCapacity(try message.clone(self.allocator));
                }
                self.freeHistory();
                self.history.deinit(self.allocator);
                self.history = next;
                if (outcome.usage) |u| {
                    self.addUsage(u);
                }
                self.gauge = outcome.gauge;
            },
            .err => |err| {
                const message = try agent.describe(self.allocator, err);
                try output.writeErr("error: ");
                try output.writeErr(message);
                try output.writeErr("\n");
            },
        }
    }
};

const SubmitCtx = struct {
    allocator: std.mem.Allocator,
    output: test_support.Output,
    at_line_start: bool = true,
    write_failed: bool = false,
    write_err: []const u8 = "",

    fn emitErr(self: *SubmitCtx, data: []const u8) void {
        self.output.writeErr(data) catch {};
    }

    fn notifyLine(self: *SubmitCtx, data: []const u8) void {
        if (!self.at_line_start) {
            self.emitErr("\n");
            self.at_line_start = true;
        }
        self.emitErr(data);
        self.emitErr("\n");
    }

    fn call(raw: ?*anyopaque, ev: agent.Event) bool {
        const self: *SubmitCtx = @ptrCast(@alignCast(raw.?));
        switch (ev) {
            .Delta => |d| {
                if (self.write_failed) return false;
                self.output.writeOut(d.text) catch |err| {
                    const message = std.fmt.allocPrint(
                        self.allocator,
                        "failed to write response to stdout: {s}",
                        .{@errorName(err)},
                    ) catch "failed to write response to stdout: error";
                    self.write_err = message;
                    self.write_failed = true;
                    return false;
                };
                self.at_line_start = std.mem.endsWith(u8, d.text, "\n");
                return true;
            },
            .ThinkingDelta, .ToolPending, .ToolSkipped, .TodoList => return true,
            .ToolCall => |tc| {
                const header = if (std.mem.eql(u8, tc.name, tool.BASH_TOOL_NAME))
                    std.fmt.allocPrint(self.allocator, "$ {s}", .{tc.summary}) catch return false
                else
                    std.fmt.allocPrint(self.allocator, "{s} {s}", .{ tc.name, tc.summary }) catch return false;
                self.notifyLine(header);
                return true;
            },
            .ToolResult => |tr| {
                self.emitErr(tr.text);
                self.emitErr("\n");
                self.at_line_start = true;
                return true;
            },
            .Notice => |n| {
                self.notifyLine(n.text);
                return true;
            },
            .AssistantStart => return true,
            .CompactionStarted => |c| {
                const line = std.fmt.allocPrint(
                    self.allocator,
                    "compacting context: {d} / {d} tokens",
                    .{ c.before_tokens, c.context_window },
                ) catch return false;
                self.notifyLine(line);
                return true;
            },
            .CompactionDone => |c| {
                const line = std.fmt.allocPrint(
                    self.allocator,
                    "compacted context: {d} -> {d} tokens",
                    .{ c.before_tokens, c.after_tokens },
                ) catch return false;
                self.notifyLine(line);
                return true;
            },
        }
    }

    fn callback(self: *SubmitCtx) agent.EventCallback {
        return .{ .ctx = self, .call = call };
    }
};

const CompactCtx = struct {
    allocator: std.mem.Allocator,
    output: test_support.Output,
    at_line_start: bool = true,

    fn emitErr(self: *CompactCtx, data: []const u8) void {
        self.output.writeErr(data) catch {};
    }

    fn notifyLine(self: *CompactCtx, data: []const u8) void {
        if (!self.at_line_start) {
            self.emitErr("\n");
            self.at_line_start = true;
        }
        self.emitErr(data);
        self.emitErr("\n");
    }

    fn call(raw: ?*anyopaque, ev: agent.Event) bool {
        const self: *CompactCtx = @ptrCast(@alignCast(raw.?));
        switch (ev) {
            .CompactionStarted => |c| {
                const line = std.fmt.allocPrint(
                    self.allocator,
                    "compacting context: {d} / {d} tokens",
                    .{ c.before_tokens, c.context_window },
                ) catch return false;
                self.notifyLine(line);
                return true;
            },
            .CompactionDone => |c| {
                const line = std.fmt.allocPrint(
                    self.allocator,
                    "compacted context: {d} -> {d} tokens",
                    .{ c.before_tokens, c.after_tokens },
                ) catch return false;
                self.notifyLine(line);
                return true;
            },
            .Notice => |n| {
                self.notifyLine(n.text);
                return true;
            },
            else => return true,
        }
    }

    fn callback(self: *CompactCtx) agent.EventCallback {
        return .{ .ctx = self, .call = call };
    }
};

// ---------------------------------------------------------------------------
// Tests (ported one-for-one from Blood)
// ---------------------------------------------------------------------------

fn requestBody(req: http_client.ClientRequest) []const u8 {
    return req.body;
}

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

fn testToolsBytes(allocator: std.mem.Allocator, registry: *tool.Registry) !u64 {
    const tools = registry.definitions(allocator);
    var total: u64 = 0;
    for (tools) |def| {
        const encoded = try provider.encodeToolDef(allocator, def);
        total += encoded.len;
    }
    return total;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}

fn expectNotContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) == null);
}

test "slash command classification and shared session state" {
    try std.testing.expectEqual(SlashCommand.Clear, classify("/clear"));
    try std.testing.expectEqual(SlashCommand.Usage, classify("/usage"));
    try std.testing.expectEqual(SlashCommand.Compact, classify("/compact"));
    try std.testing.expectEqual(SlashCommand.Yolo, classify("/yolo"));
    try std.testing.expectEqual(SlashCommand.Permissions, classify("/permissions"));
    try std.testing.expectEqual(SlashCommand.Plan, classify("/plan"));
    try std.testing.expectEqual(SlashCommand.Exit, classify("/exit"));
    try std.testing.expectEqual(SlashCommand.Exit, classify("/quit"));
    try std.testing.expectEqual(SlashCommand.None, classify("hello"));
    try std.testing.expectEqual(SlashCommand.None, classify("/clear "));
    try std.testing.expectEqual(SlashCommand.None, classify("/compact "));
}

fn appendOwned(s: *Session, message: provider.Message) !void {
    try s.history.append(s.allocator, try message.clone(s.allocator));
}

test "session slash handlers update history and report usage" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();

    var s = Session.init(arena);
    try appendOwned(&s, .{ .role = "user", .content = "hi" });
    s.usage = .{ .input = 10, .output = 5, .cache_read = 2 };
    s.gauge = .{ .measured = 42, .appended = 7 };
    const registry = try testRegistry(arena);
    defer registry.deinit();
    try std.testing.expect(try s.handleSlash(.Usage, out, registry));
    try std.testing.expect(try s.handleSlash(.Compact, out, registry));
    try std.testing.expect(try s.handleSlash(.Yolo, out, registry));
    try std.testing.expect(try s.handleSlash(.Permissions, out, registry));
    try std.testing.expectEqual(@as(usize, 1), s.history.items.len);
    try std.testing.expect(!context.Gauge.empty(s.gauge));
    try std.testing.expect(try s.handleSlash(.Clear, out, registry));
    try std.testing.expect(s.history.items.len == 0);
    try std.testing.expect(context.Gauge.empty(s.gauge));
    try std.testing.expect(s.usage.input == 10 and s.usage.output == 5 and s.usage.cache_read == 2);
    try std.testing.expect(!try s.handleSlash(.Exit, out, registry));
    try std.testing.expect(try s.handleSlash(.None, out, registry));
    const expected_out = "input: 10, output: 5, cache read: 2, total: 17\nyolo mode on (prompts skipped; deny rules still apply)\npermissions: default=prompt yolo=on\n";
    try std.testing.expect(std.mem.startsWith(u8, capture.stdoutText(), expected_out));
    try std.testing.expect(std.mem.indexOf(u8, capture.stdoutText(), "built-in rules:") != null);
}

test "session submit writes line output and finishes turn with usage" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();

    const body =
        \\data: {"choices":[{"delta":{"content":"Hi"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":40}}}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const system_prompt = "test system prompt";
    var s = Session.init(arena);
    try s.submit(std.testing.io, registry, testConfig(), system_prompt, "hello", out);
    const sent = http_client.stubRequests();
    const body_request = requestBody(sent[0]);
    try expectContains(body_request, system_prompt);
    try expectContains(body_request, "\"role\":\"system\"");
    try std.testing.expectEqualStrings("Hi\n", capture.stdoutText());
    try std.testing.expectEqualStrings("", capture.stderrText());
    try std.testing.expectEqual(@as(usize, 2), s.history.items.len);
    try std.testing.expectEqualStrings("user", s.history.items[0].role);
    try std.testing.expectEqualStrings("hello", s.history.items[0].content);
    try std.testing.expectEqualStrings("assistant", s.history.items[1].role);
    try std.testing.expectEqualStrings("Hi", s.history.items[1].content);
    try std.testing.expect(s.usage.input == 60 and s.usage.output == 10 and s.usage.cache_read == 40);
    const assistant_message = [_]provider.Message{.{ .role = "assistant", .content = "Hi" }};
    try std.testing.expectEqual(@as(u64, 100), s.gauge.measured);
    try std.testing.expect(s.gauge.appended > 0);
    try std.testing.expectEqual(context.estimateMessageTokens(&assistant_message), s.gauge.appended);
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
}

test "session submit reports provider errors and rolls back the user message" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(0);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();

    http_client.stubOnPost("/v1/chat/completions", 500, "boom");
    const system_prompt = "test system prompt";
    var s = Session.init(arena);
    try s.submit(std.testing.io, registry, testConfig(), system_prompt, "bad", out);
    try std.testing.expectEqual(@as(usize, 0), s.history.items.len);
    try std.testing.expect(context.Gauge.empty(s.gauge));
    try std.testing.expectEqualStrings("", capture.stdoutText());
    try expectContains(capture.stderrText(), "error: provider returned HTTP 500: boom");
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
}

test "session submit failure preserves existing history and gauge" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(0);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();

    http_client.stubOnPost("/v1/chat/completions", 500, "boom");
    const system_prompt = "test system prompt";
    var s = Session.init(arena);
    try appendOwned(&s, .{ .role = "user", .content = "prior question" });
    try appendOwned(&s, .{ .role = "assistant", .content = "prior answer" });
    s.gauge = .{ .measured = 123, .appended = 45 };
    try s.submit(std.testing.io, registry, testConfig(), system_prompt, "bad", out);
    try std.testing.expectEqual(@as(usize, 2), s.history.items.len);
    try std.testing.expectEqualStrings("prior question", s.history.items[0].content);
    try std.testing.expectEqualStrings("prior answer", s.history.items[1].content);
    try std.testing.expect(s.gauge.measured == 123 and s.gauge.appended == 45);
    try expectContains(capture.stderrText(), "error: provider returned HTTP 500: boom");
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
}

test "session submit auto-compacts, reports notices, and persists gauge" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();

    const body =
        \\data: {"choices":[{"delta":{"content":"Summary"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":20}}}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var cfg = testConfig();
    cfg.context_window = 8192;
    const system_prompt = "test system prompt";
    var s = Session.init(arena);
    try appendOwned(&s, .{ .role = "user", .content = "old question" });
    try appendOwned(&s, .{ .role = "assistant", .content = "old answer" });
    s.gauge = .{ .measured = 5000, .appended = 0 };
    try s.submit(std.testing.io, registry, cfg, system_prompt, "current question", out);
    const current_user = [_]provider.Message{.{ .role = "user", .content = "current question" }};
    const before_tokens = 5000 + context.estimateMessageTokens(&current_user);
    const rebuilt = [_]provider.Message{
        .{ .role = "user", .content = context.SUMMARY_QUESTION },
        .{ .role = "assistant", .content = "Summary" },
        .{ .role = "user", .content = "current question" },
    };
    const after_tokens = context.estimatePromptTokens(&rebuilt, system_prompt, try testToolsBytes(arena, registry));
    const err = capture.stderrText();
    var expected_notice_before: [128]u8 = undefined;
    const notice_before = try std.fmt.bufPrint(&expected_notice_before, "compacting context: {d} / 8192 tokens", .{before_tokens});
    try expectContains(err, notice_before);
    var expected_notice_after: [128]u8 = undefined;
    const notice_after = try std.fmt.bufPrint(&expected_notice_after, "compacted context: {d} -> {d} tokens", .{ before_tokens, after_tokens });
    try expectContains(err, notice_after);
    try std.testing.expectEqual(@as(usize, 4), s.history.items.len);
    try std.testing.expectEqualStrings("user", s.history.items[0].role);
    try std.testing.expectEqualStrings(context.SUMMARY_QUESTION, s.history.items[0].content);
    try std.testing.expectEqualStrings("assistant", s.history.items[1].role);
    try std.testing.expectEqualStrings("Summary", s.history.items[1].content);
    try std.testing.expectEqualStrings("user", s.history.items[2].role);
    try std.testing.expectEqualStrings("current question", s.history.items[2].content);
    try std.testing.expectEqualStrings("assistant", s.history.items[3].role);
    try std.testing.expectEqualStrings("Summary", s.history.items[3].content);
    try std.testing.expect(s.usage.input == 160 and s.usage.output == 20 and s.usage.cache_read == 40);
    try std.testing.expectEqual(@as(u64, 100), s.gauge.measured);
    const final_assistant = [_]provider.Message{.{ .role = "assistant", .content = "Summary" }};
    try std.testing.expectEqual(context.estimateMessageTokens(&final_assistant), s.gauge.appended);
    try std.testing.expectEqual(@as(usize, 2), http_client.stubRequestCount());
    const sent = http_client.stubRequests();
    const summary_request = requestBody(sent[0]);
    try expectContains(summary_request, context.SUMMARY_SYSTEM);
    try expectContains(summary_request, "old question");
    try expectContains(summary_request, "old answer");
    try expectNotContains(summary_request, "\"tools\"");
    const final_request = requestBody(sent[1]);
    try expectContains(final_request, "\"tools\":[");
    try expectContains(final_request, "Summary");
    try expectContains(final_request, "current question");
    try expectNotContains(final_request, "old question");
}

test "session submit prints tool progress and stops cleanly at the step limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();

    const body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var cfg = testConfig();
    cfg.max_steps = 2;
    const system_prompt = "test system prompt";
    var s = Session.init(arena);
    try s.submit(std.testing.io, registry, cfg, system_prompt, "run it", out);
    try std.testing.expectEqualStrings("\n", capture.stdoutText());
    const err = capture.stderrText();
    try expectContains(err, "$ printf out");
    try expectContains(err, "out\nExit code: 0");
    try expectContains(err, "agent stopped after 2 steps (max-steps limit)");
    try expectNotContains(err, "error:");
    try std.testing.expectEqual(@as(usize, 5), s.history.items.len);
    try std.testing.expectEqualStrings("tool", s.history.items[4].role);
    try std.testing.expectEqual(@as(usize, 2), http_client.stubRequestCount());
}

test "session submit ignores reasoning in line mode" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();

    const body =
        \\data: {"choices":[{"delta":{"reasoning_content":"secret reasoning"}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"Hi"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const system_prompt = "test system prompt";
    var s = Session.init(arena);
    try s.submit(std.testing.io, registry, testConfig(), system_prompt, "hello", out);
    try std.testing.expectEqualStrings("Hi\n", capture.stdoutText());
    try std.testing.expectEqualStrings("", capture.stderrText());
    try expectNotContains(capture.stdoutText(), "secret");
}

test "session manual compact summarizes history and replaces state" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();

    const body =
        \\data: {"choices":[{"delta":{"content":"Summary"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":20}}}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const system_prompt = "test system prompt";
    var s = Session.init(arena);
    try appendOwned(&s, .{ .role = "user", .content = "first topic" });
    try appendOwned(&s, .{ .role = "assistant", .content = "did work" });
    s.usage = .{ .input = 5, .output = 3, .cache_read = 1 };
    s.gauge = .{ .measured = 900, .appended = 10 };
    try s.compact(registry, testConfig(), system_prompt, out);
    const rebuilt = [_]provider.Message{
        .{ .role = "user", .content = context.SUMMARY_QUESTION },
        .{ .role = "assistant", .content = "Summary" },
    };
    const after_tokens = context.estimatePromptTokens(&rebuilt, system_prompt, try testToolsBytes(arena, registry));
    const err = capture.stderrText();
    try expectContains(err, "compacting context: 910 / 131072 tokens");
    var buf: [128]u8 = undefined;
    const expected_done = try std.fmt.bufPrint(&buf, "compacted context: 910 -> {d} tokens", .{after_tokens});
    try expectContains(err, expected_done);
    try std.testing.expectEqual(@as(usize, 2), s.history.items.len);
    try std.testing.expectEqualStrings("user", s.history.items[0].role);
    try std.testing.expectEqualStrings(context.SUMMARY_QUESTION, s.history.items[0].content);
    try std.testing.expectEqualStrings("assistant", s.history.items[1].role);
    try std.testing.expectEqualStrings("Summary", s.history.items[1].content);
    try std.testing.expect(s.usage.input == 85 and s.usage.output == 13 and s.usage.cache_read == 21);
    try std.testing.expectEqual(@as(u64, 0), s.gauge.measured);
    try std.testing.expectEqual(after_tokens, s.gauge.appended);
    try std.testing.expect(after_tokens > 0);
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
    const sent = requestBody(http_client.stubRequests()[0]);
    try expectContains(sent, context.SUMMARY_SYSTEM);
    try expectContains(sent, context.SUMMARY_PROMPT);
    try expectContains(sent, "first topic");
    try expectContains(sent, "did work");
    try expectNotContains(sent, "\"tools\"");
}

test "session manual compact failure preserves state" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(0);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();

    http_client.stubOnPost("/v1/chat/completions", 500, "boom");
    const system_prompt = "test system prompt";
    var s = Session.init(arena);
    try appendOwned(&s, .{ .role = "user", .content = "first topic" });
    try appendOwned(&s, .{ .role = "assistant", .content = "did work" });
    s.usage = .{ .input = 5, .output = 3, .cache_read = 1 };
    s.gauge = .{ .measured = 900, .appended = 10 };
    try s.compact(registry, testConfig(), system_prompt, out);
    const err = capture.stderrText();
    try expectContains(err, "compacting context: 910 / 131072 tokens");
    try expectContains(err, "error: provider returned HTTP 500: boom");
    try std.testing.expectEqual(@as(usize, 2), s.history.items.len);
    try std.testing.expectEqualStrings("first topic", s.history.items[0].content);
    try std.testing.expectEqualStrings("did work", s.history.items[1].content);
    try std.testing.expect(s.usage.input == 5 and s.usage.output == 3 and s.usage.cache_read == 1);
    try std.testing.expect(s.gauge.measured == 900 and s.gauge.appended == 10);
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
}

test "session manual compact with empty history does nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(0);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();

    const system_prompt = "test system prompt";
    var s = Session.init(arena);
    s.usage = .{ .input = 5, .output = 3, .cache_read = 1 };
    s.gauge = .{ .measured = 7, .appended = 3 };
    try s.compact(registry, testConfig(), system_prompt, out);
    try std.testing.expectEqualStrings("nothing to compact\n", capture.stderrText());
    try std.testing.expect(s.history.items.len == 0);
    try std.testing.expect(s.usage.input == 5 and s.usage.output == 3 and s.usage.cache_read == 1);
    try std.testing.expect(s.gauge.measured == 7 and s.gauge.appended == 3);
    try std.testing.expectEqual(@as(usize, 0), http_client.stubRequestCount());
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

test "session owns history messages through begin finish clear and deinit" {
    const a = std.testing.allocator;
    var s = Session.init(a);
    defer s.deinit();

    try s.beginUser("hello");
    try std.testing.expectEqual(@as(usize, 1), s.history.items.len);
    try std.testing.expectEqualStrings("hello", s.history.items[0].content);
    s.rollbackUser();
    try std.testing.expectEqual(@as(usize, 0), s.history.items.len);

    try s.beginUser("again");
    const tool_calls = [_]provider.ToolCall{.{
        .id = "c1",
        .kind = "function",
        .function = .{ .name = "bash", .arguments = "{\"command\":\"ls\"}" },
    }};
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "hi" },
        .{
            .role = "assistant",
            .content = "done",
            .tool_calls = tool_calls[0..],
            .tool_call_id = "call-1",
        },
    };
    try s.finishTurn(messages[0..], .{ .input = 3, .output = 2, .cache_read = 1 }, .{ .measured = 10, .appended = 4 });
    try std.testing.expectEqual(@as(usize, 2), s.history.items.len);
    try std.testing.expectEqualStrings("call-1", s.history.items[1].tool_call_id.?);
    try std.testing.expectEqual(@as(usize, 1), s.history.items[1].tool_calls.len);
    try std.testing.expectEqualStrings("bash", s.history.items[1].tool_calls[0].function.name);

    try s.finishTurn(messages[0..1], null, .{});
    try std.testing.expectEqual(@as(usize, 1), s.history.items.len);

    s.clear();
    try std.testing.expectEqual(@as(usize, 0), s.history.items.len);
    try s.beginUser("tail");
}

fn testPromptRegistry(allocator: std.mem.Allocator) !*tool.Registry {
    const registry = try allocator.create(tool.Registry);
    registry.* = try tool.Registry.init(allocator, std.testing.io, .{});
    return registry;
}

test "session line mode denies unattended prompt and yolo allows it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testPromptRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();

    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var cfg = testConfig();
    cfg.max_steps = 1;
    const system_prompt = "test system prompt";
    var s = Session.init(arena);
    try s.submit(std.testing.io, registry, cfg, system_prompt, "run it", out);
    const err = capture.stderrText();
    try expectContains(err, "Permission denied for `bash` `printf out`");
    try expectContains(err, permissions.UNATTENDED_REASON);
    try expectNotContains(err, "out\nExit code: 0");
    try std.testing.expectEqual(@as(usize, 3), s.history.items.len);
    try std.testing.expectEqualStrings("tool", s.history.items[2].role);
    try expectContains(s.history.items[2].content, permissions.UNATTENDED_REASON);

    // /yolo toggles yolo on and the same command now executes without a prompt.
    http_client.stubReset(4);
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    capture.reset();
    try std.testing.expect(try s.handleSlash(.Yolo, out, registry));
    try s.submit(std.testing.io, registry, cfg, system_prompt, "run it", out);
    try expectContains(capture.stderrText(), "out\nExit code: 0");
    try expectNotContains(capture.stderrText(), "Permission denied");
}

fn testAllowRegistry(allocator: std.mem.Allocator) !*tool.Registry {
    const registry = try allocator.create(tool.Registry);
    registry.* = try tool.Registry.init(allocator, std.testing.io, .{ .permissions = test_permissions });
    return registry;
}

test "session line mode allows bash with an explicit config rule" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testAllowRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();

    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf allowed\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var cfg = testConfig();
    cfg.max_steps = 1;
    var s = Session.init(arena);
    try s.submit(std.testing.io, registry, cfg, "test system prompt", "run it", out);
    try expectContains(capture.stderrText(), "allowed\nExit code: 0");
    try expectNotContains(capture.stderrText(), "Permission denied");
}

test "session /plan toggles plan mode allocates paths and clears state" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();
    var s = Session.init(arena);
    defer s.deinit();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    s.configurePlan(std.testing.io, path_buf[0..base_len], .build);

    try std.testing.expectEqual(plan.Mode.build, s.mode);
    try std.testing.expect(s.planPath() == null);
    try std.testing.expect(try s.handleSlash(.Plan, out, registry));
    try std.testing.expectEqual(plan.Mode.plan, s.mode);
    const first_path = try arena.dupe(u8, s.planPath().?);
    try expectContains(capture.stdoutText(), "plan mode on (");
    try expectContains(capture.stdoutText(), first_path);
    try std.testing.expect(std.mem.startsWith(u8, first_path, path_buf[0..base_len]));

    // /clear keeps plan mode and allocates a fresh draft path.
    try std.testing.expect(try s.handleSlash(.Clear, out, registry));
    try std.testing.expectEqual(plan.Mode.plan, s.mode);
    try std.testing.expect(s.planPath() != null);
    try std.testing.expect(!s.plan_state.isReady());

    try std.testing.expect(try s.handleSlash(.Plan, out, registry));
    try std.testing.expectEqual(plan.Mode.build, s.mode);
    try std.testing.expect(s.planPath() == null);
    try std.testing.expect(std.mem.indexOf(u8, capture.stdoutText(), "plan mode off\n") != null);
}
