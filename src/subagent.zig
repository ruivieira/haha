//! Sub-agent session runtime: resolves the model, builds an audience-filtered
//! tool registry and system prompt, runs the agent loop with nudges for
//! structured output / summaries, and saves checkpoints after every round.

const std = @import("std");
const agent = @import("agent.zig");
const checkpoint = @import("checkpoint.zig");
const config = @import("config.zig");
const context = @import("context.zig");
const http_client = @import("http_client.zig");
const instructions = @import("instructions.zig");
const permissions = @import("permissions.zig");
const provider = @import("provider.zig");
const schema = @import("schema.zig");
const skills = @import("skills.zig");
const test_support = @import("test_support.zig");
const tool = @import("tool.zig");

pub const Context = struct {
    io: std.Io,
    parent_cfg: config.ResolvedConfig,
    subagents: config.SubagentConfig,
    providers: []const config.ProviderEntry,
    env: test_support.Env,
    fs: test_support.Fs,
    clock: test_support.Clock,
    cwd: []const u8,
    config_dir: ?[]const u8,
    state_dir: []const u8,
    skills: ?*skills.Service,
    permissions: *permissions.Manager,
};

pub const Kind = enum {
    research,
    general,

    pub fn parse(raw: []const u8) ?Kind {
        if (std.mem.eql(u8, raw, "research")) return .research;
        if (std.mem.eql(u8, raw, "general")) return .general;
        return null;
    }

    pub fn asStr(self: Kind) []const u8 {
        return switch (self) {
            .research => "research",
            .general => "general",
        };
    }

    pub fn audience(self: Kind) u8 {
        return switch (self) {
            .research => tool.Audience.research_sub,
            .general => tool.Audience.general_sub,
        };
    }

    pub fn promptKind(self: Kind) instructions.SubagentKind {
        return switch (self) {
            .research => .research,
            .general => .general,
        };
    }
};

pub const Stats = struct {
    turns: u64 = 0,
    tool_calls: u64 = 0,
    failed_tool_calls: u64 = 0,
};

pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    on_event: ?*const fn (ctx: ?*anyopaque, ev: agent.Event) bool = null,
    ask: ?*const fn (ctx: ?*anyopaque, req: permissions.Prompt) permissions.Answer = null,
};

pub const Request = struct {
    task_id: []const u8,
    owner: []const u8 = "main",
    description: []const u8,
    prompt: []const u8,
    kind: Kind = .research,
    model_cfg: config.ResolvedConfig,
    output_schema_json: ?[]const u8 = null,
    checkpoint_path: ?[]const u8 = null,
    is_resume: bool = false,
    initial_history: []const provider.Message = &.{},
    initial_stats: Stats = .{},
    initial_capture_json: ?[]const u8 = null,
    created_at: i64 = 0,
    control: *agent.TurnControl,
    hooks: Hooks = .{},
};

pub const Outcome = struct {
    text: []const u8,
    output: []const u8,
    annotation: []const u8,
    is_error: bool = false,
    cancelled: bool = false,
    checkpoint_failed: bool = false,
    stats: Stats = .{},
    history: []provider.Message = &.{},
    capture_json: ?[]const u8 = null,
    last_assistant_text: []const u8 = "",
};

pub const RESUME_HINT: []const u8 = "Resume this task with the task tool using the resume field and the same task id.";

pub fn statsLine(allocator: std.mem.Allocator, stats: Stats) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "Stats: {d} turns, {d} tool calls, {d} failed tool calls",
        .{ stats.turns, stats.tool_calls, stats.failed_tool_calls },
    );
}

pub fn annotationFor(allocator: std.mem.Allocator, stats: Stats) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{d} turns · {d} tool calls",
        .{ stats.turns, stats.tool_calls },
    );
}

fn appendStats(allocator: std.mem.Allocator, body: []const u8, stats: Stats) ![]u8 {
    const line = try statsLine(allocator, stats);
    return std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ body, line });
}

fn formatWithPartial(allocator: std.mem.Allocator, base: []const u8, partial: []const u8) ![]u8 {
    if (partial.len == 0) return allocator.dupe(u8, base);
    return std.fmt.allocPrint(allocator, "{s}\n\nPartial output:\n{s}", .{ base, partial });
}

fn lastAssistantText(messages: []const provider.Message) []const u8 {
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, messages[i].role, "assistant")) return messages[i].content;
    }
    return "";
}

const Session = struct {
    allocator: std.mem.Allocator,
    ctx: *const Context,
    req: *const Request,
    registry: *tool.Registry,
    capture: ?*tool.StructuredCapture,
    stats: Stats = .{},
    checkpoint_failed: bool = false,
    current_text: std.ArrayList(u8) = .empty,

    fn onEvent(raw: ?*anyopaque, ev: agent.Event) bool {
        const self: *Session = @ptrCast(@alignCast(raw.?));
        switch (ev) {
            .ToolCall => self.stats.tool_calls += 1,
            .ToolResult => |tr| {
                if (tr.is_error) self.stats.failed_tool_calls += 1;
            },
            .Delta => |d| {
                self.current_text.appendSlice(self.allocator, d.text) catch {};
            },
            .AssistantStart => {
                self.current_text.clearRetainingCapacity();
            },
            .TodoList => return true, // never leak a sub-agent todo list into the parent panel
            else => {},
        }
        if (self.req.hooks.on_event) |hook| return hook(self.req.hooks.ctx, ev);
        return true;
    }

    fn onRound(raw: ?*anyopaque, messages: []const provider.Message) bool {
        const self: *Session = @ptrCast(@alignCast(raw.?));
        self.stats.turns += 1;
        const path = self.req.checkpoint_path orelse return true;
        const record = checkpoint.Record{
            .task_id = self.req.task_id,
            .owner = self.req.owner,
            .description = self.req.description,
            .prompt = self.req.prompt,
            .subagent_type = self.req.kind.asStr(),
            .model_spec = self.req.model_cfg.model_spec,
            .output_schema_json = self.req.output_schema_json,
            .structured_value_json = if (self.capture) |c| c.value_json else null,
            .created_at = self.req.created_at,
            .updated_at = self.ctx.clock.nowSeconds(),
            .turns = self.stats.turns,
            .tool_calls = self.stats.tool_calls,
            .failed_tool_calls = self.stats.failed_tool_calls,
            .history = @constCast(messages),
        };
        checkpoint.saveAtomic(self.allocator, self.ctx.io, path, record) catch |err| {
            self.checkpoint_failed = true;
            if (self.req.hooks.on_event) |hook| {
                const text = std.fmt.allocPrint(
                    self.allocator,
                    "failed to save checkpoint: {s}",
                    .{@errorName(err)},
                ) catch "failed to save checkpoint";
                _ = hook(self.req.hooks.ctx, .{ .Notice = .{ .text = text } });
            }
        };
        return true;
    }

    fn callback(self: *Session) agent.EventCallback {
        var cb = agent.EventCallback{
            .ctx = self,
            .call = Session.onEvent,
            .control = self.req.control,
            .round = .{ .ctx = self, .call = Session.onRound },
            .keep_control_open = true,
        };
        if (self.req.hooks.ask) |ask| {
            cb.permission = .{ .ctx = self.req.hooks.ctx, .ask = ask };
        }
        return cb;
    }
};

fn replaceHistory(allocator: std.mem.Allocator, history: *std.ArrayList(provider.Message), messages: []provider.Message) !void {
    for (history.items) |m| m.deinit(allocator);
    history.deinit(allocator);
    history.* = .empty;
    history.* = .{ .items = messages, .capacity = messages.len, .pointer_stability = .{} };
}

fn appendHistoryUser(allocator: std.mem.Allocator, history: *std.ArrayList(provider.Message), text: []const u8) !void {
    const content = try allocator.dupe(u8, text);
    errdefer allocator.free(content);
    const role = try allocator.dupe(u8, "user");
    errdefer allocator.free(role);
    try history.append(allocator, .{ .role = role, .content = content });
}

fn appendUserMessage(
    allocator: std.mem.Allocator,
    history: *std.ArrayList(provider.Message),
    gauge: *context.Gauge,
    text: []const u8,
) !void {
    const content = try allocator.dupe(u8, text);
    errdefer allocator.free(content);
    const role = try allocator.dupe(u8, "user");
    errdefer allocator.free(role);
    try history.append(allocator, .{ .role = role, .content = content });
    const added = [_]provider.Message{.{ .role = "user", .content = text }};
    gauge.append(&added);
}

fn appendUnreadMessages(
    allocator: std.mem.Allocator,
    base: []const u8,
    unread: []const agent.InboxEntry,
) ![]u8 {
    if (unread.len == 0) return allocator.dupe(u8, base);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, base);
    try out.appendSlice(allocator, "\n\nUndelivered steering messages:");
    for (unread) |entry| {
        try out.appendSlice(allocator, "\n- ");
        try out.appendSlice(allocator, entry.text);
    }
    return out.toOwnedSlice(allocator);
}

/// Decide whether a successful turn may finish. If steering messages are
/// pending, closeOrDrain hands them back without closing the inbox so they can
/// be appended as user messages and run another turn; otherwise it closes the
/// inbox and returns false.
fn drainBeforeFinish(
    allocator: std.mem.Allocator,
    control: *agent.TurnControl,
    history: *std.ArrayList(provider.Message),
    gauge: *context.Gauge,
) !bool {
    const messages = try control.closeOrDrain();
    if (messages.len == 0) return false;
    defer {
        for (messages) |entry| control.allocator.free(entry.text);
        control.allocator.free(messages);
    }
    for (messages) |entry| {
        try appendUserMessage(allocator, history, gauge, entry.text);
    }
    return true;
}

pub fn run(ctx: *const Context, allocator: std.mem.Allocator, req: Request) !Outcome {
    const kind = req.kind;
    var capture_storage: tool.StructuredCapture = undefined;
    var capture_ptr: ?*tool.StructuredCapture = null;
    if (req.output_schema_json) |schema_json| {
        capture_storage = tool.StructuredCapture.init(allocator, schema_json);
        if (req.initial_capture_json) |v| {
            // A resume with a new prompt is a fresh request: stale captured
            // output must not let the revised run finish without capturing.
            const revised_resume = req.is_resume and std.mem.trim(u8, req.prompt, " \t\r\n").len > 0;
            if (!revised_resume) capture_storage.setInitialValue(v);
        }
        capture_ptr = &capture_storage;
    }
    defer if (capture_ptr) |c| c.deinit();

    var registry = try tool.Registry.init(allocator, ctx.io, .{
        .config_dir = ctx.config_dir,
        .env = ctx.env,
        .cwd = ctx.cwd,
        .skills = ctx.skills,
        .shared_permissions = ctx.permissions,
        .audience = kind.audience(),
        .subagent_options = ctx.subagents,
    });
    defer registry.deinit();
    const CancelHookCtx = struct {
        registry: *tool.Registry,
        fn fire(raw: ?*anyopaque, interrupt_only: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (interrupt_only) {
                self.registry.interruptActive();
            } else {
                self.registry.interrupt();
            }
        }
    };
    var cancel_hook_ctx = CancelHookCtx{ .registry = &registry };
    req.control.setCancelHook(.{ .ctx = &cancel_hook_ctx, .call = CancelHookCtx.fire });
    defer req.control.setCancelHook(null);
    defer req.control.close();
    if (capture_ptr) |c| registry.setStructuredOutput(c);
    defer if (capture_ptr != null) registry.clearStructuredOutput();

    const system_prompt = try instructions.subagentSystemPrompt(
        allocator,
        kind.promptKind(),
        ctx.fs,
        ctx.clock,
        ctx.cwd,
        ctx.config_dir,
        req.model_cfg.model_spec,
        registry.promptHints(),
    );

    var history: std.ArrayList(provider.Message) = .empty;
    defer {
        for (history.items) |m| m.deinit(allocator);
        history.deinit(allocator);
    }
    if (req.is_resume) {
        for (req.initial_history) |m| try history.append(allocator, try m.clone(allocator));
        if (std.mem.trim(u8, req.prompt, " \t\r\n").len > 0) {
            try appendHistoryUser(allocator, &history, req.prompt);
        }
        if (history.items.len == 0) {
            try appendHistoryUser(allocator, &history, req.prompt);
        }
    } else {
        try appendHistoryUser(allocator, &history, req.prompt);
    }

    var gauge = context.Gauge.new();
    const tools_bytes = blk: {
        const defs = registry.definitions(allocator);
        var total: u64 = 0;
        for (defs) |def| {
            const encoded = provider.encodeToolDef(allocator, def) catch break :blk 0;
            total += encoded.len;
        }
        break :blk total;
    };
    gauge.reset(history.items, system_prompt, tools_bytes);

    var session = Session{
        .allocator = allocator,
        .ctx = ctx,
        .req = &req,
        .registry = &registry,
        .capture = capture_ptr,
        .stats = req.initial_stats,
    };
    defer session.current_text.deinit(allocator);

    var cfg = req.model_cfg;
    cfg.max_steps = ctx.parent_cfg.max_steps;
    cfg.permissions = ctx.parent_cfg.permissions;
    cfg.skills = ctx.parent_cfg.skills;
    cfg.subagents = ctx.subagents;
    cfg.providers = ctx.providers;

    var nudges: u64 = 0;
    var final_text: ?[]const u8 = null;
    var error_text: ?[]const u8 = null;
    var cancelled = false;

    while (true) {
        session.current_text.clearRetainingCapacity();
        const cb = session.callback();
        const res = agent.runTurn(allocator, ctx.io, &registry, cfg, system_prompt, history.items, gauge, cb);
        switch (res) {
            .ok => |outcome| {
                gauge = outcome.gauge;
                try replaceHistory(allocator, &history, outcome.messages);
                if (outcome.limit_reached) |limit| {
                    error_text = try std.fmt.allocPrint(
                        allocator,
                        "subagent stopped after {d} steps (max-steps limit) before finishing",
                        .{limit},
                    );
                    final_text = null;
                    break;
                }
                const last = lastAssistantText(history.items);
                if (capture_ptr) |c| {
                    if (c.value_json) |value_json| {
                        const parsed = std.json.parseFromSlice(std.json.Value, allocator, value_json, .{}) catch {
                            error_text = try allocator.dupe(u8, "subagent result does not match output_schema: captured value is not valid JSON");
                            final_text = null;
                            break;
                        };
                        const validation = schema.parseAndValidate(allocator, c.schema_json, parsed.value);
                        switch (validation) {
                            .ok => {
                                if (try drainBeforeFinish(allocator, req.control, &history, &gauge)) continue;
                                final_text = try allocator.dupe(u8, value_json);
                                error_text = null;
                                break;
                            },
                            .invalid => |reason| {
                                error_text = try std.fmt.allocPrint(
                                    allocator,
                                    "subagent result does not match output_schema: {s}",
                                    .{reason},
                                );
                                final_text = null;
                                break;
                            },
                            .schema => |reason| {
                                error_text = try std.fmt.allocPrint(
                                    allocator,
                                    "subagent result does not match output_schema: {s}",
                                    .{reason},
                                );
                                final_text = null;
                                break;
                            },
                        }
                    } else if (nudges < 2) {
                        nudges += 1;
                        try appendUserMessage(
                            allocator,
                            &history,
                            &gauge,
                            "Call the structured_output tool with an object that matches the required output_schema. Do not finish with plain text.",
                        );
                        continue;
                    } else {
                        error_text = try allocator.dupe(u8, "subagent finished without calling structured_output");
                        final_text = null;
                        break;
                    }
                } else if (std.mem.trim(u8, last, " \t\r\n").len == 0) {
                    if (nudges < 2) {
                        nudges += 1;
                        try appendUserMessage(
                            allocator,
                            &history,
                            &gauge,
                            "Provide a concise summary of what you found or did as your final answer.",
                        );
                        continue;
                    }
                    error_text = try allocator.dupe(u8, "subagent finished without providing a summary");
                    final_text = null;
                    break;
                } else {
                    if (try drainBeforeFinish(allocator, req.control, &history, &gauge)) continue;
                    final_text = try allocator.dupe(u8, last);
                    error_text = null;
                    break;
                }
            },
            .err => |err| {
                switch (err) {
                    .Cancelled => {
                        cancelled = true;
                        error_text = try allocator.dupe(u8, "subagent interrupted");
                    },
                    .Provider => |pe| {
                        const described = try provider.describe(allocator, pe);
                        error_text = try std.fmt.allocPrint(allocator, "subagent failed: {s}", .{described});
                    },
                }
                final_text = null;
                break;
            },
        }
    }

    // The session is final; reject further steering atomically.
    req.control.close();
    const partial = session.current_text.items;
    const stats = session.stats;
    const annotation = try annotationFor(allocator, stats);
    var body: []const u8 = undefined;
    var is_error = false;
    if (error_text) |err| {
        is_error = true;
        const unread = req.control.takeUnread() catch &.{};
        defer {
            for (unread) |entry| req.control.allocator.free(entry.text);
            if (unread.len > 0) req.control.allocator.free(unread);
        }
        const with_unread = try appendUnreadMessages(allocator, err, unread);
        const with_partial = try formatWithPartial(allocator, with_unread, partial);
        body = try appendStats(allocator, with_partial, stats);
    } else {
        body = try appendStats(allocator, final_text orelse "", stats);
    }
    const text = try allocator.dupe(u8, body);
    const output = try allocator.dupe(u8, body);
    const capture_result: ?[]const u8 = if (capture_ptr) |c| (if (c.value_json) |v| try allocator.dupe(u8, v) else null) else null;
    const history_out = try history.toOwnedSlice(allocator);
    history = .empty;
    return .{
        .text = text,
        .output = output,
        .annotation = annotation,
        .is_error = is_error,
        .cancelled = cancelled,
        .checkpoint_failed = session.checkpoint_failed,
        .stats = stats,
        .history = history_out,
        .capture_json = capture_result,
        .last_assistant_text = try allocator.dupe(u8, partial),
    };
}

fn testProviders(a: std.mem.Allocator) ![]const config.ProviderEntry {
    return switch (config.parse_providers(a,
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
}

fn testParentConfig(a: std.mem.Allocator, providers: []const config.ProviderEntry) config.ResolvedConfig {
    _ = a;
    return .{
        .slug = "p",
        .model_id = "m",
        .model_spec = "p/m",
        .protocol = "openai",
        .base_url = "https://stub.test/v1",
        .api_key = "sk-test",
        .api_key_source = "providers.toml",
        .headers = &.{},
        .context_window = 131_072,
        .max_steps = null,
        .max_retries = 0,
        .providers = providers,
    };
}

const TestEnv = struct {
    a: std.mem.Allocator,
    providers: []const config.ProviderEntry,
    memfs: *test_support.MemFs,
    env_map: *test_support.EnvMap,
    clock: *test_support.FakeClock,
    manager: *permissions.Manager,
    state_dir: []const u8,
    ctx: Context,

    fn init(a: std.mem.Allocator, state_dir: []const u8) !TestEnv {
        const providers = try testProviders(a);
        const memfs = try a.create(test_support.MemFs);
        memfs.* = test_support.MemFs.init(a);
        const env_map = try a.create(test_support.EnvMap);
        env_map.* = test_support.EnvMap.init(a);
        const clock = try a.create(test_support.FakeClock);
        clock.* = test_support.FakeClock.init(1000);
        const manager = try a.create(permissions.Manager);
        manager.* = try permissions.Manager.init(a, std.testing.io, .{ .default = .allow }, "/", null, false);
        const parent_cfg = testParentConfig(a, providers);
        return .{
            .a = a,
            .providers = providers,
            .memfs = memfs,
            .env_map = env_map,
            .clock = clock,
            .manager = manager,
            .state_dir = state_dir,
            .ctx = .{
                .io = std.testing.io,
                .parent_cfg = parent_cfg,
                .subagents = .{},
                .providers = providers,
                .env = env_map.env(),
                .fs = memfs.fs(),
                .clock = clock.clock(),
                .cwd = "/",
                .config_dir = null,
                .state_dir = state_dir,
                .skills = null,
                .permissions = manager,
            },
        };
    }

    fn modelCfg(self: *TestEnv) !config.ResolvedConfig {
        return switch (config.resolveModel(self.a, self.providers, self.ctx.env, self.ctx.fs, self.state_dir, "p/m")) {
            .ok => |v| v,
            .err => return error.TestUnexpectedResult,
        };
    }
};

test "subagent research runs with filtered tools and appends stats" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    var te = try TestEnv.init(a, base);
    const model_cfg = try te.modelCfg();
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"found it"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const outcome = try run(&te.ctx, a, .{
        .task_id = "t-1",
        .description = "look around",
        .prompt = "inspect the workspace",
        .kind = .research,
        .model_cfg = model_cfg,
        .control = &control,
    });
    try std.testing.expect(!outcome.is_error);
    try expectContains(outcome.text, "found it");
    try expectContains(outcome.text, "Stats: 1 turns, 0 tool calls, 0 failed tool calls");
    try std.testing.expectEqual(@as(u64, 1), outcome.stats.turns);
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 1), sent.len);
    try expectContains(sent[0].body, "research sub-agent");
    try expectContains(sent[0].body, "\"name\":\"bash\"");
    try expectContains(sent[0].body, "\"name\":\"todo_write\"");
    try std.testing.expect(std.mem.indexOf(u8, sent[0].body, "\"name\":\"task\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, sent[0].body, "\"name\":\"plan_write\"") == null);
}

test "subagent general prompt differs from research" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var te = try TestEnv.init(a, base);
    const model_cfg = try te.modelCfg();
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const outcome = try run(&te.ctx, a, .{
        .task_id = "t-2",
        .description = "fix it",
        .prompt = "do work",
        .kind = .general,
        .model_cfg = model_cfg,
        .control = &control,
    });
    try std.testing.expect(!outcome.is_error);
    const sent = http_client.stubRequests();
    try expectContains(sent[0].body, "general-purpose sub-agent");
}

test "subagent structured output captures validated JSON" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var te = try TestEnv.init(a, base);
    const model_cfg = try te.modelCfg();
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"structured_output","arguments":"{\"value\":42}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ tool_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    const schema_json = "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"integer\"}},\"required\":[\"value\"],\"additionalProperties\":false}";
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const outcome = try run(&te.ctx, a, .{
        .task_id = "t-3",
        .description = "structured",
        .prompt = "produce output",
        .kind = .research,
        .model_cfg = model_cfg,
        .output_schema_json = schema_json,
        .control = &control,
    });
    try std.testing.expect(!outcome.is_error);
    try expectContains(outcome.text, "{\"value\":42}");
    try expectContains(outcome.text, "Stats: 2 turns, 1 tool calls, 0 failed tool calls");
    try std.testing.expectEqualStrings("{\"value\":42}", outcome.capture_json.?);
    try std.testing.expectEqual(@as(usize, 2), http_client.stubRequestCount());
    try expectContains(http_client.stubRequests()[0].body, "\"name\":\"structured_output\"");
}

test "subagent structured output nudges twice then errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var te = try TestEnv.init(a, base);
    const model_cfg = try te.modelCfg();
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"plain answer"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    const schema_json = "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"integer\"}},\"required\":[\"value\"]}";
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const outcome = try run(&te.ctx, a, .{
        .task_id = "t-4",
        .description = "structured",
        .prompt = "produce output",
        .kind = .research,
        .model_cfg = model_cfg,
        .output_schema_json = schema_json,
        .control = &control,
    });
    try std.testing.expect(outcome.is_error);
    try expectContains(outcome.text, "subagent finished without calling structured_output");
    try std.testing.expectEqual(@as(usize, 3), http_client.stubRequestCount());
    try std.testing.expectEqual(@as(u64, 3), outcome.stats.turns);
}

test "subagent checkpoints after rounds and resumes from saved history" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var te = try TestEnv.init(a, base);
    const model_cfg = try te.modelCfg();
    const ckpt_path = try checkpoint.recordPath(a, base, "chat", "t-6");
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"first answer"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const first = try run(&te.ctx, a, .{
        .task_id = "t-6",
        .owner = "main",
        .description = "checkpointed",
        .prompt = "first prompt",
        .kind = .research,
        .model_cfg = model_cfg,
        .checkpoint_path = ckpt_path,
        .created_at = 900,
        .control = &control,
    });
    try std.testing.expect(!first.is_error);
    var saved = (try checkpoint.load(a, std.testing.io, ckpt_path)).?;
    defer saved.deinit(a);
    try std.testing.expectEqualStrings("t-6", saved.task_id);
    try std.testing.expectEqual(@as(u64, 1), saved.turns);
    try std.testing.expectEqual(@as(usize, 2), saved.history.len);
    try std.testing.expectEqualStrings("first answer", saved.history[1].content);

    // Resume with the saved history and a new continuation prompt.
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"second answer"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var control2 = agent.TurnControl.init(a, std.testing.io);
    defer control2.deinit();
    const resumed = try run(&te.ctx, a, .{
        .task_id = "t-6",
        .owner = "main",
        .description = "checkpointed",
        .prompt = "continue please",
        .kind = .research,
        .model_cfg = model_cfg,
        .checkpoint_path = ckpt_path,
        .is_resume = true,
        .initial_history = saved.history,
        .initial_stats = .{ .turns = saved.turns, .tool_calls = saved.tool_calls, .failed_tool_calls = saved.failed_tool_calls },
        .created_at = 900,
        .control = &control2,
    });
    try std.testing.expect(!resumed.is_error);
    try std.testing.expectEqual(@as(u64, 2), resumed.stats.turns);
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 1), sent.len);
    try expectContains(sent[0].body, "first prompt");
    try expectContains(sent[0].body, "first answer");
    try expectContains(sent[0].body, "continue please");
    try expectContains(resumed.text, "second answer");
}

test "subagent ignores restored structured capture when the resume prompt is revised" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var te = try TestEnv.init(a, base);
    const model_cfg = try te.modelCfg();
    const ckpt_path = try checkpoint.recordPath(a, base, "chat", "t-resume-revised");
    const schema_json = "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"integer\"}},\"required\":[\"value\"]}";
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"structured_output","arguments":"{\"value\":42}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const first_body =
        \\data: {"choices":[{"delta":{"content":"done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const first_bodies = [_][]const u8{ tool_body, first_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &first_bodies);
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const first = try run(&te.ctx, a, .{
        .task_id = "t-resume-revised",
        .description = "schema checkpoint",
        .prompt = "produce output",
        .kind = .research,
        .model_cfg = model_cfg,
        .output_schema_json = schema_json,
        .checkpoint_path = ckpt_path,
        .created_at = 950,
        .control = &control,
    });
    try std.testing.expect(!first.is_error);
    try std.testing.expectEqualStrings("{\"value\":42}", first.capture_json.?);
    var saved = (try checkpoint.load(a, std.testing.io, ckpt_path)).?;
    defer saved.deinit(a);
    try std.testing.expectEqualStrings("{\"value\":42}", saved.structured_value_json.?);

    // Resume with a revised prompt: the old capture must be discarded and a
    // fresh structured_output capture required.
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"plain answer"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var control2 = agent.TurnControl.init(a, std.testing.io);
    defer control2.deinit();
    const resumed = try run(&te.ctx, a, .{
        .task_id = "t-resume-revised",
        .description = "schema checkpoint",
        .prompt = "revise the output",
        .kind = .research,
        .model_cfg = model_cfg,
        .output_schema_json = schema_json,
        .checkpoint_path = ckpt_path,
        .is_resume = true,
        .initial_history = saved.history,
        .initial_stats = .{ .turns = saved.turns, .tool_calls = saved.tool_calls, .failed_tool_calls = saved.failed_tool_calls },
        .initial_capture_json = saved.structured_value_json,
        .created_at = 950,
        .control = &control2,
    });
    try std.testing.expect(resumed.is_error);
    try expectContains(resumed.text, "subagent finished without calling structured_output");
    try std.testing.expect(std.mem.indexOf(u8, resumed.text, "42") == null);
    try std.testing.expect(resumed.capture_json == null);
    const requests = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 3), requests.len);
    try expectContains(requests[0].body, "revise the output");
}

test "subagent keeps restored structured capture for an unchanged resume prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var te = try TestEnv.init(a, base);
    const model_cfg = try te.modelCfg();
    const schema_json = "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"integer\"}},\"required\":[\"value\"]}";
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"continued"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const preserved = try run(&te.ctx, a, .{
        .task_id = "t-resume-unchanged",
        .description = "schema checkpoint",
        .prompt = "   ",
        .kind = .research,
        .model_cfg = model_cfg,
        .output_schema_json = schema_json,
        .is_resume = true,
        .initial_history = &.{.{ .role = "user", .content = "produce output" }},
        .initial_capture_json = "{\"value\":42}",
        .control = &control,
    });
    try std.testing.expect(!preserved.is_error);
    try expectContains(preserved.text, "{\"value\":42}");
    try std.testing.expectEqualStrings("{\"value\":42}", preserved.capture_json.?);
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
}

test "subagent permission denials are inherited from shared manager" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var te = try TestEnv.init(a, base);
    // Replace the manager with deny-all default and a bash allow removed.
    te.manager.* = try permissions.Manager.init(a, std.testing.io, .{ .default = .deny }, "/", null, false);
    te.ctx.permissions = te.manager;
    const model_cfg = try te.modelCfg();
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf hi\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"finished"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ tool_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const outcome = try run(&te.ctx, a, .{
        .task_id = "t-7",
        .description = "denied",
        .prompt = "run a command",
        .kind = .research,
        .model_cfg = model_cfg,
        .control = &control,
    });
    try std.testing.expect(!outcome.is_error);
    try expectContains(http_client.stubRequests()[1].body, "Permission denied for `bash`");
    try std.testing.expectEqual(@as(u64, 1), outcome.stats.tool_calls);
    try std.testing.expectEqual(@as(u64, 1), outcome.stats.failed_tool_calls);
}

test "subagent steering message is injected after tool round" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var te = try TestEnv.init(a, base);
    const model_cfg = try te.modelCfg();
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"steered"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ tool_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const Hook = struct {
        control: *agent.TurnControl,
        fn onEvent(ctx: ?*anyopaque, ev: agent.Event) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (ev) {
                .ToolResult => {
                    self.control.pushMessage("please also check tests", false) catch {};
                },
                else => {},
            }
            return true;
        }
    };
    var hook = Hook{ .control = &control };
    const outcome = try run(&te.ctx, a, .{
        .task_id = "t-8",
        .description = "steer",
        .prompt = "run",
        .kind = .research,
        .model_cfg = model_cfg,
        .control = &control,
        .hooks = .{ .ctx = &hook, .on_event = Hook.onEvent },
    });
    try std.testing.expect(!outcome.is_error);
    try expectContains(outcome.text, "steered");
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 2), sent.len);
    try expectContains(sent[1].body, "please also check tests");
}

test "subagent reports checkpoint write failures without failing the run" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blocker", .data = "not a directory" });
    const ckpt_path = try checkpoint.recordPath(a, base, "chat", "..");
    // Use a checkpoint path whose parent is the regular file.
    const bad_ckpt = try std.fs.path.join(a, &.{ base, "blocker", "t.json" });
    _ = ckpt_path;

    var te = try TestEnv.init(a, base);
    const model_cfg = try te.modelCfg();
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"ok"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    const Hook = struct {
        allocator: std.mem.Allocator,
        notices: std.ArrayList([]const u8) = .empty,
        fn onEvent(ctx: ?*anyopaque, ev: agent.Event) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (ev) {
                .Notice => |n| {
                    const copy = self.allocator.dupe(u8, n.text) catch return false;
                    self.notices.append(self.allocator, copy) catch return false;
                },
                else => {},
            }
            return true;
        }
    };
    var hook = Hook{ .allocator = a };
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const outcome = try run(&te.ctx, a, .{
        .task_id = "t-9",
        .description = "ckpt fail",
        .prompt = "work",
        .kind = .research,
        .model_cfg = model_cfg,
        .checkpoint_path = bad_ckpt,
        .control = &control,
        .hooks = .{ .ctx = &hook, .on_event = Hook.onEvent },
    });
    try std.testing.expect(!outcome.is_error);
    try std.testing.expect(outcome.checkpoint_failed);
    try expectContains(outcome.text, "ok");
    try std.testing.expect(hook.notices.items.len > 0);
    try expectContains(hook.notices.items[0], "failed to save checkpoint");
}

test "subagent cancels a busy Janet tool handler promptly" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    try tmp.dir.createDirPath(std.testing.io, "tools");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tools/loop.janet",
        .data =
        \\(haha/register-tool
        \\  {:name "loop"
        \\   :description "Busy handler"
        \\   :schema {:type "object"}
        \\   :handler (fn [input] (while true nil) "never")})
        \\
        ,
    });

    var te = try TestEnv.init(a, base);
    te.ctx.config_dir = base;
    const model_cfg = try te.modelCfg();
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"loop","arguments":"{}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const Worker = struct {
        ctx: *const Context,
        allocator: std.mem.Allocator,
        model_cfg: config.ResolvedConfig,
        control: *agent.TurnControl,
        out: *?Outcome,
        fn work(self: *@This()) void {
            self.out.* = run(self.ctx, self.allocator, .{
                .task_id = "t-busy",
                .description = "busy",
                .prompt = "run loop",
                .kind = .research,
                .model_cfg = self.model_cfg,
                .control = self.control,
            }) catch null;
        }
    };
    var result: ?Outcome = null;
    var worker = Worker{
        .ctx = &te.ctx,
        .allocator = a,
        .model_cfg = model_cfg,
        .control = &control,
        .out = &result,
    };
    const start = std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds;
    const thread = try std.Thread.spawn(.{}, Worker.work, .{&worker});
    std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(80), .awake) catch {};
    control.cancel();
    thread.join();
    const elapsed = std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds - start;
    try std.testing.expect(elapsed < 2_000_000_000);
    const out = result orelse return error.TestUnexpectedResult;
    try std.testing.expect(out.is_error);
    try std.testing.expect(out.cancelled);
}

test "subagent max-steps limit returns an error before accepting output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var te = try TestEnv.init(a, base);
    te.ctx.parent_cfg.max_steps = 1;
    const model_cfg = try te.modelCfg();
    const ckpt_path = try checkpoint.recordPath(a, base, "chat", "t-limit");
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const outcome = try run(&te.ctx, a, .{
        .task_id = "t-limit",
        .description = "limited",
        .prompt = "work",
        .kind = .research,
        .model_cfg = model_cfg,
        .checkpoint_path = ckpt_path,
        .control = &control,
    });
    try std.testing.expect(outcome.is_error);
    try expectContains(outcome.text, "max-steps limit");
    try std.testing.expect((try checkpoint.load(a, std.testing.io, ckpt_path)) != null);
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());

    // Same with an output_schema: captured structured output is not accepted.
    var te2 = try TestEnv.init(a, base);
    te2.ctx.parent_cfg.max_steps = 1;
    const ckpt2 = try checkpoint.recordPath(a, base, "chat", "t-limit-schema");
    http_client.stubReset(0);
    const structured_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"structured_output","arguments":"{\"value\":7}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, structured_body);
    const schema_json = "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"integer\"}},\"required\":[\"value\"]}";
    var control2 = agent.TurnControl.init(a, std.testing.io);
    defer control2.deinit();
    const outcome2 = try run(&te2.ctx, a, .{
        .task_id = "t-limit-schema",
        .description = "limited schema",
        .prompt = "work",
        .kind = .research,
        .model_cfg = try te2.modelCfg(),
        .output_schema_json = schema_json,
        .checkpoint_path = ckpt2,
        .control = &control2,
    });
    try std.testing.expect(outcome2.is_error);
    try expectContains(outcome2.text, "max-steps limit");
    try std.testing.expect((try checkpoint.load(a, std.testing.io, ckpt2)) != null);
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
}

test "subagent keeps the turn controller open across nudge rounds and closes on finish" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var te = try TestEnv.init(a, base);
    const model_cfg = try te.modelCfg();
    http_client.stubReset(0);
    const first_body =
        \\data: {"choices":[{"delta":{"content":"draft"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const second_body =
        \\data: {"choices":[{"delta":{"content":"second draft"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"structured_output","arguments":"{\"value\":42}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ first_body, second_body, tool_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    const schema_json = "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"integer\"}},\"required\":[\"value\"]}";
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const Hook = struct {
        control: *agent.TurnControl,
        failed: bool = false,
        pushed: bool = false,
        fn onEvent(ctx: ?*anyopaque, ev: agent.Event) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (ev) {
                .Delta => |d| {
                    if (std.mem.eql(u8, d.text, "second draft")) {
                        self.control.pushMessage("steer during nudge", false) catch {
                            self.failed = true;
                            return true;
                        };
                        self.pushed = true;
                    }
                },
                else => {},
            }
            return true;
        }
    };
    var hook = Hook{ .control = &control };
    const outcome = try run(&te.ctx, a, .{
        .task_id = "t-nudge-steer",
        .description = "nudge steer",
        .prompt = "produce output",
        .kind = .research,
        .model_cfg = model_cfg,
        .output_schema_json = schema_json,
        .control = &control,
        .hooks = .{ .ctx = &hook, .on_event = Hook.onEvent },
    });
    try std.testing.expect(!hook.failed);
    try std.testing.expect(hook.pushed);
    try std.testing.expect(!outcome.is_error);
    try expectContains(outcome.text, "{\"value\":42}");
    const reqs = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 4), reqs.len);
    try expectContains(reqs[2].body, "steer during nudge");
    try std.testing.expectError(error.TurnClosed, control.pushMessage("late", false));
}

test "subagent drainBeforeFinish turns pending steering into another turn and closes once empty" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    var history: std.ArrayList(provider.Message) = .empty;
    defer {
        for (history.items) |m| m.deinit(a);
        history.deinit(a);
    }
    try appendHistoryUser(a, &history, "start");
    var gauge = context.Gauge.new();
    gauge.reset(history.items, "", 0);
    const before = gauge.size();
    try control.pushMessage("steer one", false);
    try control.pushMessage("steer two", false);
    try std.testing.expect(try drainBeforeFinish(a, &control, &history, &gauge));
    try std.testing.expectEqual(@as(usize, 3), history.items.len);
    try std.testing.expectEqualStrings("user", history.items[1].role);
    try std.testing.expectEqualStrings("steer one", history.items[1].content);
    try std.testing.expectEqualStrings("user", history.items[2].role);
    try std.testing.expectEqualStrings("steer two", history.items[2].content);
    try std.testing.expect(gauge.size() > before);

    // The inbox stays open for the next turn while messages are drained.
    try control.pushMessage("steer three", false);
    try std.testing.expect(try drainBeforeFinish(a, &control, &history, &gauge));
    try std.testing.expectEqual(@as(usize, 4), history.items.len);
    try std.testing.expectEqualStrings("steer three", history.items[3].content);

    // With no pending steering, finish and close the inbox.
    try std.testing.expect(!(try drainBeforeFinish(a, &control, &history, &gauge)));
    try std.testing.expectError(error.TurnClosed, control.pushMessage("late", false));
}

test "subagent steering during final answer triggers another turn and closes inbox on success" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var te = try TestEnv.init(a, base);
    const model_cfg = try te.modelCfg();
    http_client.stubReset(0);
    const first_body =
        \\data: {"choices":[{"delta":{"content":"draft final"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const second_body =
        \\data: {"choices":[{"delta":{"content":"steered final"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ first_body, second_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const Hook = struct {
        control: *agent.TurnControl,
        pushed: bool = false,
        fn onEvent(ctx: ?*anyopaque, ev: agent.Event) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (ev) {
                .Delta => |d| {
                    if (!self.pushed and std.mem.eql(u8, d.text, "draft final")) {
                        self.control.pushMessage("steer before finish", false) catch return true;
                        self.pushed = true;
                    }
                },
                else => {},
            }
            return true;
        }
    };
    var hook = Hook{ .control = &control };
    const outcome = try run(&te.ctx, a, .{
        .task_id = "t-final-steer",
        .description = "final steer",
        .prompt = "answer",
        .kind = .research,
        .model_cfg = model_cfg,
        .control = &control,
        .hooks = .{ .ctx = &hook, .on_event = Hook.onEvent },
    });
    try std.testing.expect(hook.pushed);
    try std.testing.expect(!outcome.is_error);
    try expectContains(outcome.text, "steered final");
    const requests = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 2), requests.len);
    try expectContains(requests[1].body, "steer before finish");
    var found_user = false;
    for (outcome.history) |m| {
        if (std.mem.eql(u8, m.role, "user") and std.mem.eql(u8, m.content, "steer before finish")) found_user = true;
    }
    try std.testing.expect(found_user);
    try std.testing.expectError(error.TurnClosed, control.pushMessage("late", false));
}

test "subagent provider error reports unread steering and makes no extra request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var te = try TestEnv.init(a, base);
    const model_cfg = try te.modelCfg();
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const error_body =
        \\data: {"error":{"message":"boom"}}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ tool_body, error_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const Hook = struct {
        control: *agent.TurnControl,
        pushed: bool = false,
        fn onEvent(ctx: ?*anyopaque, ev: agent.Event) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (ev) {
                .AssistantStart => {
                    if (!self.pushed) {
                        self.control.pushMessage("delayed steering", false) catch return true;
                        self.pushed = true;
                    }
                },
                else => {},
            }
            return true;
        }
    };
    var hook = Hook{ .control = &control };
    const outcome = try run(&te.ctx, a, .{
        .task_id = "t-error-unread",
        .description = "provider error unread",
        .prompt = "work",
        .kind = .research,
        .model_cfg = model_cfg,
        .control = &control,
        .hooks = .{ .ctx = &hook, .on_event = Hook.onEvent },
    });
    try std.testing.expect(hook.pushed);
    try std.testing.expect(outcome.is_error);
    try expectContains(outcome.text, "subagent failed");
    try expectContains(outcome.text, "delayed steering");
    const requests = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 2), requests.len);
    try std.testing.expect(std.mem.indexOf(u8, requests[1].body, "delayed steering") == null);
    try std.testing.expectError(error.TurnClosed, control.pushMessage("late", false));
}

test "subagent cancellation reports unread steering and makes no extra request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var te = try TestEnv.init(a, base);
    const model_cfg = try te.modelCfg();
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    const Hook = struct {
        control: *agent.TurnControl,
        cancelled: bool = false,
        fn onEvent(ctx: ?*anyopaque, ev: agent.Event) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (ev) {
                .ToolResult => {
                    if (!self.cancelled) {
                        self.control.pushMessage("unread steering", false) catch {};
                        self.control.cancel();
                        self.cancelled = true;
                    }
                },
                else => {},
            }
            return true;
        }
    };
    var hook = Hook{ .control = &control };
    const outcome = try run(&te.ctx, a, .{
        .task_id = "t-cancel-unread",
        .description = "cancel unread",
        .prompt = "work",
        .kind = .research,
        .model_cfg = model_cfg,
        .control = &control,
        .hooks = .{ .ctx = &hook, .on_event = Hook.onEvent },
    });
    try std.testing.expect(hook.cancelled);
    try std.testing.expect(outcome.is_error);
    try std.testing.expect(outcome.cancelled);
    try expectContains(outcome.text, "subagent interrupted");
    try expectContains(outcome.text, "unread steering");
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
    try std.testing.expectError(error.TurnClosed, control.pushMessage("late", false));
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}
