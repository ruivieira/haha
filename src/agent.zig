//! Agent turn loop: tool execution, compaction, overflow recovery, and step
//! limits. Ported from the Blood `haha.agent` module.

const std = @import("std");
const config = @import("config.zig");
const context = @import("context.zig");
const http_client = @import("http_client.zig");
const permissions = @import("permissions.zig");
const provider = @import("provider.zig");
const tool = @import("tool.zig");
const todo = @import("todo.zig");

pub const Event = union(enum) {
    ThinkingDelta: struct { text: []const u8 },
    Delta: struct { text: []const u8 },
    ToolPending: struct { id: []const u8, name: []const u8 },
    ToolCall: struct { id: []const u8, name: []const u8, summary: []const u8, invocation_id: []const u8 = "" },
    ToolResult: struct {
        id: []const u8,
        name: []const u8,
        text: []const u8,
        output: []const u8,
        annotation: []const u8,
        is_error: bool,
    },
    ToolSkipped: struct { id: []const u8, name: []const u8, reason: []const u8 },
    /// Borrowed todo items emitted after a successful todo_write call; valid
    /// only for the duration of the callback.
    TodoList: struct { items: []const todo.Item },
    Notice: struct { text: []const u8 },
    AssistantStart,
    CompactionStarted: struct { before_tokens: u64, context_window: u64 },
    CompactionDone: struct {
        before_tokens: u64,
        after_tokens: u64,
        context_window: u64,
        summary: []const u8,
    },
};

pub const Outcome = struct {
    messages: []provider.Message,
    usage: ?provider.Usage,
    gauge: context.Gauge,
    limit_reached: ?u64,
};

pub const Error = union(enum) {
    Provider: provider.Error,
    Cancelled,
};

pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: Error,
    };
}

pub const Asker = struct {
    ctx: ?*anyopaque = null,
    ask: ?*const fn (ctx: ?*anyopaque, req: permissions.Prompt) permissions.Answer = null,
};

pub const CancelHook = struct {
    ctx: ?*anyopaque = null,
    call: ?*const fn (ctx: ?*anyopaque, interrupt_only: bool) void = null,
};

/// Where an inbox entry came from: user steering or a background task result
/// injected into the running turn.
pub const InboxKind = enum { steering, completion };

pub const InboxEntry = struct {
    kind: InboxKind = .steering,
    text: []u8,
};

/// Thread-safe controller for one agent turn: cancellation, interruption and
/// steering messages injected into the conversation between rounds.
pub const TurnControl = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    inbox: std.ArrayList(InboxEntry) = .empty,
    closed: bool = false,
    cancel_hook: ?CancelHook = null,
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    interrupt: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn init(allocator: std.mem.Allocator, io: std.Io) TurnControl {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn setCancelHook(self: *TurnControl, hook: ?CancelHook) void {
        self.mutex.lockUncancelable(self.io);
        self.cancel_hook = hook;
        self.mutex.unlock(self.io);
    }

    fn fireCancelHook(self: *TurnControl, interrupt_only: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.cancel_hook) |h| {
            if (h.call) |f| f(h.ctx, interrupt_only);
        }
    }

    pub fn deinit(self: *TurnControl) void {
        for (self.inbox.items) |entry| self.allocator.free(entry.text);
        self.inbox.deinit(self.allocator);
        self.inbox = .empty;
    }

    pub fn cancel(self: *TurnControl) void {
        self.cancelled.store(true, .release);
        self.interrupt.store(true, .release);
        self.fireCancelHook(false);
    }

    fn tokenCancelled(ctx: ?*anyopaque) bool {
        const self: *TurnControl = @ptrCast(@alignCast(ctx.?));
        return self.isCancelled() or self.interruptRequested();
    }

    pub fn cancelToken(self: *TurnControl) tool.CancelToken {
        return .{ .ctx = @ptrCast(self), .is_cancelled = tokenCancelled };
    }

    pub fn isCancelled(self: *const TurnControl) bool {
        return self.cancelled.load(.acquire);
    }

    pub fn interruptRequested(self: *const TurnControl) bool {
        return self.interrupt.load(.acquire);
    }

    pub fn takeInterrupt(self: *TurnControl) bool {
        return self.interrupt.swap(false, .acquire);
    }

    pub fn clearInterrupt(self: *TurnControl) void {
        self.interrupt.store(false, .release);
    }

    pub fn pushMessage(self: *TurnControl, text: []const u8, interrupt: bool) !void {
        return self.pushTagged(text, .steering, interrupt);
    }

    /// Queue a background task completion for this turn. Tagged separately from
    /// steering so an aborted turn can hand it back to the unread path.
    pub fn pushCompletion(self: *TurnControl, text: []const u8) !void {
        return self.pushTagged(text, .completion, false);
    }

    fn pushTagged(self: *TurnControl, text: []const u8, kind: InboxKind, interrupt: bool) !void {
        const copy = try self.allocator.dupe(u8, text);
        self.mutex.lockUncancelable(self.io);
        if (self.closed) {
            self.mutex.unlock(self.io);
            self.allocator.free(copy);
            return error.TurnClosed;
        }
        self.inbox.append(self.allocator, .{ .kind = kind, .text = copy }) catch |err| {
            self.mutex.unlock(self.io);
            self.allocator.free(copy);
            return err;
        };
        self.mutex.unlock(self.io);
        if (interrupt) {
            self.interrupt.store(true, .release);
            self.fireCancelHook(true);
        }
    }

    /// Mark the turn as closed so later steering messages are rejected.
    pub fn close(self: *TurnControl) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.mutex.unlock(self.io);
    }

    /// If messages are pending, take them without closing so the turn can
    /// continue; otherwise close the turn and return an empty slice.
    pub fn closeOrDrain(self: *TurnControl) ![]const InboxEntry {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.inbox.items.len > 0) {
            const messages = try self.inbox.toOwnedSlice(self.allocator);
            self.inbox = .empty;
            return messages;
        }
        self.closed = true;
        return &.{};
    }

    /// Remove and return any pending messages without closing the turn.
    pub fn drainMessages(self: *TurnControl) ![]const InboxEntry {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.inbox.items.len == 0) return &.{};
        const messages = try self.inbox.toOwnedSlice(self.allocator);
        self.inbox = .empty;
        return messages;
    }

    /// Close the turn and return any unread messages still queued.
    pub fn takeUnread(self: *TurnControl) ![]const InboxEntry {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closed = true;
        if (self.inbox.items.len == 0) return &.{};
        const messages = try self.inbox.toOwnedSlice(self.allocator);
        self.inbox = .empty;
        return messages;
    }

    pub fn hasMessages(self: *TurnControl) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.inbox.items.len > 0;
    }

    /// Pop the oldest inbox entry, duplicating its text into `allocator`.
    pub fn popEntry(self: *TurnControl, allocator: std.mem.Allocator) ?InboxEntry {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.inbox.items.len == 0) return null;
        const owned = self.inbox.orderedRemove(0);
        defer self.allocator.free(owned.text);
        const text = allocator.dupe(u8, owned.text) catch return null;
        return .{ .kind = owned.kind, .text = text };
    }
};

pub const RoundCallback = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, messages: []const provider.Message) bool,
};

pub const EventCallback = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, ev: Event) bool,
    permission: Asker = .{},
    control: ?*TurnControl = null,
    round: ?RoundCallback = null,
    /// Leave `control` open when a turn completes so a caller can start
    /// another round with the same controller (e.g. sub-agent nudge rounds).
    keep_control_open: bool = false,
};

pub fn describe(allocator: std.mem.Allocator, err: Error) ![]u8 {
    return switch (err) {
        .Provider => |e| provider.describe(allocator, e),
        .Cancelled => allocator.dupe(u8, "cancelled"),
    };
}

pub fn limitNotice(allocator: std.mem.Allocator, limit: u64) ![]u8 {
    return std.fmt.allocPrint(allocator, "agent stopped after {d} steps (max-steps limit)", .{limit});
}

fn oomError() Error {
    return .{ .Provider = .{ .Request = .{ .message = "out of memory" } } };
}

const StepOutcome = enum { Done, Continue };

var invocation_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

fn newInvocationId(allocator: std.mem.Allocator) ![]const u8 {
    const n = invocation_seq.fetchAdd(1, .monotonic) + 1;
    return std.fmt.allocPrint(allocator, "inv-{d}", .{n});
}

fn wireMessages(
    allocator: std.mem.Allocator,
    history: []const provider.Message,
    system_prompt: []const u8,
) ![]provider.Message {
    var wire: std.ArrayList(provider.Message) = .empty;
    try wire.append(allocator, .{
        .role = try allocator.dupe(u8, "system"),
        .content = try allocator.dupe(u8, system_prompt),
    });
    for (history) |message| {
        try wire.append(allocator, try message.clone(allocator));
    }
    return wire.toOwnedSlice(allocator);
}

fn mergeUsage(total: ?provider.Usage, next: ?provider.Usage) ?provider.Usage {
    const u = next orelse return total;
    if (total) |acc| {
        return .{
            .input = acc.input + u.input,
            .output = acc.output + u.output,
            .cache_read = acc.cache_read + u.cache_read,
        };
    }
    return u;
}

fn isStreamStopped(err: provider.Error) bool {
    return switch (err) {
        .Request => |r| std.mem.eql(u8, r.message, provider.STREAM_STOPPED_MESSAGE),
        else => false,
    };
}

fn toolsSize(allocator: std.mem.Allocator, tools: []const provider.ToolDef) !u64 {
    var total: u64 = 0;
    for (tools) |def| {
        const encoded = try provider.encodeToolDef(allocator, def);
        total += encoded.len;
    }
    return total;
}

fn compactionCut(history_len: usize, carry_len: u64) u64 {
    const n: u64 = history_len;
    if (carry_len > n) return 0;
    return n - carry_len;
}

const Compacted = struct {
    history: []provider.Message,
    gauge: context.Gauge,
    usage: ?provider.Usage,
};

fn compactPrefix(
    allocator: std.mem.Allocator,
    cfg: config.ResolvedConfig,
    system_prompt: []const u8,
    tools_bytes: u64,
    history: []const provider.Message,
    gauge: context.Gauge,
    cut: u64,
    append_continue: bool,
    total_usage: ?provider.Usage,
    on_event: EventCallback,
) Result(Compacted) {
    const before_tokens = context.Gauge.size(gauge);
    if (!on_event.call(on_event.ctx, .{
        .CompactionStarted = .{
            .before_tokens = before_tokens,
            .context_window = cfg.context_window,
        },
    })) return .{ .err = .Cancelled };

    var prefix: std.ArrayList(provider.Message) = .empty;
    const n: u64 = history.len;
    const limit: u64 = if (cut < n) cut else n;
    var i: u64 = 0;
    while (i < limit) : (i += 1) {
        prefix.append(allocator, history[@intCast(i)].clone(allocator) catch return .{ .err = oomError() }) catch
            return .{ .err = oomError() };
    }

    const summary_res = context.summarize(allocator, cfg, prefix.items);
    const summary = switch (summary_res) {
        .ok => |s| s,
        .err => |e| return .{ .err = .{ .Provider = e } },
    };

    const rebuilt = context.rebuild(allocator, history, cut, summary.text, append_continue) catch
        return .{ .err = oomError() };
    var next_gauge = gauge;
    next_gauge.reset(rebuilt, system_prompt, tools_bytes);
    const after_tokens = context.Gauge.size(next_gauge);
    if (!on_event.call(on_event.ctx, .{
        .CompactionDone = .{
            .before_tokens = before_tokens,
            .after_tokens = after_tokens,
            .context_window = cfg.context_window,
            .summary = allocator.dupe(u8, summary.text) catch return .{ .err = oomError() },
        },
    })) return .{ .err = .Cancelled };
    return .{ .ok = .{
        .history = rebuilt,
        .gauge = next_gauge,
        .usage = mergeUsage(total_usage, summary.usage),
    } };
}

fn appendUserSteering(
    allocator: std.mem.Allocator,
    msg: []u8,
    history: *std.ArrayList(provider.Message),
    gauge: *context.Gauge,
) Result(void) {
    const user_role = allocator.dupe(u8, "user") catch {
        allocator.free(msg);
        return .{ .err = oomError() };
    };
    history.append(allocator, .{ .role = user_role, .content = msg }) catch {
        allocator.free(user_role);
        allocator.free(msg);
        return .{ .err = oomError() };
    };
    const added = [_]provider.Message{.{ .role = "user", .content = msg }};
    gauge.append(&added);
    return .{ .ok = {} };
}

fn trackConsumedCompletion(
    allocator: std.mem.Allocator,
    entry: InboxEntry,
    consumed: *std.ArrayList([]u8),
) Result(void) {
    if (entry.kind != .completion) return .{ .ok = {} };
    const copy = allocator.dupe(u8, entry.text) catch return .{ .err = oomError() };
    consumed.append(allocator, copy) catch {
        allocator.free(copy);
        return .{ .err = oomError() };
    };
    return .{ .ok = {} };
}

fn injectDrained(
    allocator: std.mem.Allocator,
    control: *TurnControl,
    entries: []const InboxEntry,
    history: *std.ArrayList(provider.Message),
    gauge: *context.Gauge,
    consumed: *std.ArrayList([]u8),
) Result(void) {
    var failed = false;
    for (entries) |entry| {
        defer control.allocator.free(entry.text);
        if (failed) continue;
        const copy = allocator.dupe(u8, entry.text) catch {
            failed = true;
            continue;
        };
        switch (appendUserSteering(allocator, copy, history, gauge)) {
            .ok => {},
            .err => {
                failed = true;
                continue;
            },
        }
        switch (trackConsumedCompletion(allocator, entry, consumed)) {
            .ok => {},
            .err => failed = true,
        }
    }
    control.allocator.free(entries);
    if (failed) return .{ .err = oomError() };
    return .{ .ok = {} };
}

fn drainControl(
    allocator: std.mem.Allocator,
    control: ?*TurnControl,
    history: *std.ArrayList(provider.Message),
    gauge: *context.Gauge,
    consumed: *std.ArrayList([]u8),
) Result(usize) {
    const ctl = control orelse return .{ .ok = 0 };
    if (ctl.isCancelled()) return .{ .err = .Cancelled };
    _ = ctl.takeInterrupt();
    var appended: usize = 0;
    while (ctl.popEntry(allocator)) |entry| {
        switch (appendUserSteering(allocator, entry.text, history, gauge)) {
            .ok => {},
            .err => |e| return .{ .err = e },
        }
        switch (trackConsumedCompletion(allocator, entry, consumed)) {
            .ok => {},
            .err => |e| return .{ .err = e },
        }
        appended += 1;
    }
    return .{ .ok = appended };
}

/// Hand background completions consumed by an aborted turn back to the inbox so
/// the unread path can deliver them again.
fn requeueConsumedCompletions(control: ?*TurnControl, consumed: []const []u8) void {
    const ctl = control orelse return;
    for (consumed) |text| {
        ctl.pushCompletion(text) catch return;
    }
}

fn appendSyntheticToolResult(
    allocator: std.mem.Allocator,
    history: *std.ArrayList(provider.Message),
    call: provider.ToolCall,
    text: []const u8,
) Result(void) {
    const tool_role = allocator.dupe(u8, "tool") catch return .{ .err = oomError() };
    const tool_content = allocator.dupe(u8, text) catch {
        allocator.free(tool_role);
        return .{ .err = oomError() };
    };
    const tool_id = allocator.dupe(u8, call.id) catch {
        allocator.free(tool_role);
        allocator.free(tool_content);
        return .{ .err = oomError() };
    };
    history.append(allocator, .{
        .role = tool_role,
        .content = tool_content,
        .tool_call_id = tool_id,
    }) catch return .{ .err = oomError() };
    return .{ .ok = {} };
}

fn applyReply(
    allocator: std.mem.Allocator,
    io: std.Io,
    registry: *tool.Registry,
    history: *std.ArrayList(provider.Message),
    reply: provider.Reply,
    on_event: EventCallback,
) Result(StepOutcome) {
    if (reply.tool_calls.len == 0) {
        const content = allocator.dupe(u8, reply.text) catch return .{ .err = oomError() };
        const assistant_role = allocator.dupe(u8, "assistant") catch {
            allocator.free(content);
            return .{ .err = oomError() };
        };
        history.append(allocator, .{
            .role = assistant_role,
            .content = content,
        }) catch return .{ .err = oomError() };
        return .{ .ok = .Done };
    }

    const calls = allocator.alloc(provider.ToolCall, reply.tool_calls.len) catch return .{ .err = oomError() };
    for (reply.tool_calls, 0..) |call, idx| {
        calls[idx] = call.clone(allocator) catch return .{ .err = oomError() };
    }
    const assistant_content = allocator.dupe(u8, reply.text) catch return .{ .err = oomError() };
    const assistant_role = allocator.dupe(u8, "assistant") catch return .{ .err = oomError() };
    history.append(allocator, .{
        .role = assistant_role,
        .content = assistant_content,
        .tool_calls = calls,
    }) catch return .{ .err = oomError() };

    var interrupted_tools = false;
    for (reply.tool_calls) |call| {
        if (on_event.control) |ctl| {
            if (ctl.isCancelled()) return .{ .err = .Cancelled };
            if (interrupted_tools or ctl.interruptRequested()) {
                interrupted_tools = true;
                const synthetic = INTERRUPTED_TOOL_REASON;
                switch (appendSyntheticToolResult(allocator, history, call, synthetic)) {
                    .ok => {},
                    .err => |e| return .{ .err = e },
                }
                if (!on_event.call(on_event.ctx, .{ .ToolSkipped = .{
                    .id = call.id,
                    .name = call.function.name,
                    .reason = synthetic,
                } })) return .{ .err = .Cancelled };
                continue;
            }
        }
        const info = registry.callInfo(allocator, call) catch return .{ .err = oomError() };
        const invocation_id = newInvocationId(allocator) catch return .{ .err = oomError() };
        const call_event = Event{ .ToolCall = .{
            .id = allocator.dupe(u8, call.id) catch return .{ .err = oomError() },
            .name = allocator.dupe(u8, info.name) catch return .{ .err = oomError() },
            .summary = allocator.dupe(u8, info.summary) catch return .{ .err = oomError() },
            .invocation_id = invocation_id,
        } };
        if (!on_event.call(on_event.ctx, call_event)) return .{ .err = .Cancelled };

        var exec_call = call;
        exec_call.id = invocation_id;
        var outcome: tool.ToolOutcome = undefined;
        const call_scopes = registry.callScopes(allocator, call) catch return .{ .err = oomError() };
        if (call_scopes) |scopes| {
            var denied_reason: ?[]const u8 = null;
            var denied_scopes: []const []const u8 = scopes.scopes;
            switch (registry.permissions.checkWithPlan(call.function.name, scopes, registry.planPath(), registry.isBuiltin(call.function.name))) {
                .allowed => {},
                .denied => |reason| denied_reason = reason,
                .needs_prompt => |prompt| {
                    if (on_event.permission.ask) |ask| {
                        switch (ask(on_event.permission.ctx, prompt)) {
                            .allow_once => {},
                            .allow_session => {
                                if (prompt.scopes.len == 0) {
                                    registry.permissions.addSessionRule(.{
                                        .tool = call.function.name,
                                        .scope = null,
                                        .effect = .allow,
                                    });
                                } else {
                                    const generalized = permissions.generalizeScopes(
                                        allocator,
                                        call.function.name,
                                        prompt.scopes,
                                    ) catch return .{ .err = oomError() };
                                    for (generalized) |scope| {
                                        registry.permissions.addSessionRule(.{
                                            .tool = call.function.name,
                                            .scope = scope,
                                            .effect = .allow,
                                        });
                                    }
                                }
                            },
                            .allow_always => {
                                const saved = registry.permissions.allowAlways(
                                    allocator,
                                    call.function.name,
                                    prompt.scopes,
                                ) catch return .{ .err = oomError() };
                                switch (saved) {
                                    .saved => {},
                                    .session_only => |reason| {
                                        if (!on_event.call(on_event.ctx, .{ .Notice = .{ .text = reason } })) {
                                            return .{ .err = .Cancelled };
                                        }
                                    },
                                }
                            },
                            .deny => {
                                denied_reason = permissions.USER_REJECTED_REASON;
                                denied_scopes = prompt.scopes;
                            },
                        }
                    } else {
                        denied_reason = permissions.UNATTENDED_REASON;
                        denied_scopes = prompt.scopes;
                    }
                },
            }
            if (denied_reason) |reason| {
                const message = permissions.denialMessage(
                    allocator,
                    call.function.name,
                    denied_scopes,
                    reason,
                ) catch return .{ .err = oomError() };
                outcome = .{
                    .text = message,
                    .output = message,
                    .annotation = "Permission denied",
                    .is_error = true,
                };
            } else {
                outcome = registry.executeWithApprovedScopes(allocator, io, exec_call, scopes.scopes) catch return .{ .err = oomError() };
            }
        } else {
            outcome = registry.execute(allocator, io, exec_call) catch return .{ .err = oomError() };
        }
        if (on_event.control) |ctl| {
            if (ctl.interruptRequested()) interrupted_tools = true;
        }
        var pending_todo = registry.takeTodoUpdate();
        defer if (pending_todo) |*list| list.deinit();
        if (!outcome.is_error) {
            if (pending_todo) |*list| {
                const todo_event = Event{ .TodoList = .{ .items = list.items } };
                if (!on_event.call(on_event.ctx, todo_event)) return .{ .err = .Cancelled };
            }
        }
        const result_event = Event{ .ToolResult = .{
            .id = allocator.dupe(u8, call.id) catch return .{ .err = oomError() },
            .name = allocator.dupe(u8, info.name) catch return .{ .err = oomError() },
            .text = allocator.dupe(u8, outcome.text) catch return .{ .err = oomError() },
            .output = allocator.dupe(u8, outcome.output) catch return .{ .err = oomError() },
            .annotation = allocator.dupe(u8, outcome.annotation) catch return .{ .err = oomError() },
            .is_error = outcome.is_error,
        } };
        if (!on_event.call(on_event.ctx, result_event)) return .{ .err = .Cancelled };

        const tool_content = allocator.dupe(u8, outcome.text) catch return .{ .err = oomError() };
        const tool_id = allocator.dupe(u8, call.id) catch return .{ .err = oomError() };
        const tool_role = allocator.dupe(u8, "tool") catch return .{ .err = oomError() };
        history.append(allocator, .{
            .role = tool_role,
            .content = tool_content,
            .tool_call_id = tool_id,
        }) catch return .{ .err = oomError() };
    }
    return .{ .ok = .Continue };
}

const INTERRUPTED_TOOL_REASON: []const u8 = "Interrupted by a new message before this tool ran.";

const PendingStreamTool = struct {
    id: []u8,
    name: []u8,
};

const StreamCtx = struct {
    allocator: std.mem.Allocator,
    on_event: EventCallback,
    control: ?*TurnControl = null,
    oom: bool = false,
    streamed: bool = false,
    /// Tool calls announced by the current provider stream that have not been
    /// handled by `applyReply` yet.
    pending_tools: std.ArrayList(PendingStreamTool) = .empty,

    fn stopped(self: *const StreamCtx) bool {
        if (self.control) |ctl| return ctl.isCancelled() or ctl.interruptRequested();
        return false;
    }

    /// Drop the announced tool calls once the stream completed and handed them
    /// to `applyReply`.
    fn clearPending(self: *StreamCtx) void {
        for (self.pending_tools.items) |pending| {
            self.allocator.free(pending.id);
            self.allocator.free(pending.name);
        }
        self.pending_tools.deinit(self.allocator);
        self.pending_tools = .empty;
    }

    fn call(raw: ?*anyopaque, kind: provider.StreamDelta, text: []const u8) bool {
        const self: *StreamCtx = @ptrCast(@alignCast(raw.?));
        if (self.stopped()) return false;
        const copy = self.allocator.dupe(u8, text) catch {
            self.oom = true;
            return false;
        };
        self.streamed = true;
        const ev: Event = switch (kind) {
            .Content => .{ .Delta = .{ .text = copy } },
            .Reasoning => .{ .ThinkingDelta = .{ .text = copy } },
        };
        return self.on_event.call(self.on_event.ctx, ev);
    }

    fn onToolStart(raw: ?*anyopaque, id: []const u8, name: []const u8) bool {
        const self: *StreamCtx = @ptrCast(@alignCast(raw.?));
        const id_copy = self.allocator.dupe(u8, id) catch {
            self.oom = true;
            return false;
        };
        const name_copy = self.allocator.dupe(u8, name) catch {
            self.oom = true;
            self.allocator.free(id_copy);
            return false;
        };
        // Record the announcement before the stop check: a stream abandoned
        // mid-way still has to retire every call it announced.
        self.pending_tools.append(self.allocator, .{
            .id = id_copy,
            .name = name_copy,
        }) catch {
            self.oom = true;
            self.allocator.free(id_copy);
            self.allocator.free(name_copy);
            return false;
        };
        if (self.stopped()) return false;
        self.streamed = true;
        return self.on_event.call(self.on_event.ctx, .{ .ToolPending = .{
            .id = id_copy,
            .name = name_copy,
        } });
    }
};

/// Retire tool calls announced by a stream that is being discarded so listeners
/// do not keep them pending forever. Emits `ToolSkipped` only; no call/result
/// events are produced for calls that never ran.
fn skipPendingStreamTools(stream_ctx: *StreamCtx, on_event: EventCallback) Result(void) {
    for (stream_ctx.pending_tools.items) |pending| {
        if (!on_event.call(on_event.ctx, .{ .ToolSkipped = .{
            .id = pending.id,
            .name = pending.name,
            .reason = INTERRUPTED_TOOL_REASON,
        } })) return .{ .err = .Cancelled };
    }
    stream_ctx.clearPending();
    return .{ .ok = {} };
}

fn retryDelayMs(cfg: config.ResolvedConfig, retry_number: u32) u64 {
    if (cfg.retry_base_ms == 0 or cfg.retry_max_ms == 0) return 0;
    var delay = cfg.retry_base_ms;
    var i: u32 = 1;
    while (i < retry_number) : (i += 1) {
        if (delay >= cfg.retry_max_ms or delay > std.math.maxInt(u64) / 2) break;
        delay *= 2;
    }
    return @min(delay, cfg.retry_max_ms);
}

pub fn runTurn(
    allocator: std.mem.Allocator,
    io: std.Io,
    registry: *tool.Registry,
    cfg: config.ResolvedConfig,
    system_prompt: []const u8,
    messages: []const provider.Message,
    gauge: context.Gauge,
    on_event: EventCallback,
) Result(Outcome) {
    var history: std.ArrayList(provider.Message) = .empty;
    for (messages) |message| {
        history.append(allocator, message.clone(allocator) catch return .{ .err = oomError() }) catch
            return .{ .err = oomError() };
    }
    var local_gauge = gauge;
    var total_usage: ?provider.Usage = null;
    const tools = registry.definitions(allocator);
    const tools_bytes = toolsSize(allocator, tools) catch return .{ .err = oomError() };
    if (context.Gauge.empty(local_gauge)) {
        local_gauge.reset(history.items, system_prompt, tools_bytes);
    }
    var carry_len: u64 = if (history.items.len > 0 and
        std.mem.eql(u8, history.items[history.items.len - 1].role, "user")) 1 else 0;
    var overflow_recoveries: u64 = 0;
    var step: u64 = 0;
    var restart = false;
    const max_steps = cfg.max_steps;
    const previous_token = registry.cancel_token;
    if (on_event.control) |ctl| registry.setCancelToken(ctl.cancelToken());
    defer registry.setCancelToken(previous_token);
    defer if (!on_event.keep_control_open) {
        if (on_event.control) |ctl| ctl.close();
    };
    // Background completions folded into this turn's history. They are only
    // dropped once the turn commits; an aborted turn requeues them so the
    // unread path can deliver them again.
    var consumed_completions: std.ArrayList([]u8) = .empty;
    defer {
        for (consumed_completions.items) |text| allocator.free(text);
        consumed_completions.deinit(allocator);
    }
    var committed = false;
    defer if (!committed) requeueConsumedCompletions(on_event.control, consumed_completions.items);

    outer: while (true) {
        switch (drainControl(allocator, on_event.control, &history, &local_gauge, &consumed_completions)) {
            .ok => |drained| {
                // Newly drained messages must survive the compaction below
                // verbatim instead of being rolled into the summary.
                if (drained > 0) carry_len += @intCast(drained);
            },
            .err => |e| return .{ .err = e },
        }
        if (max_steps) |limit| {
            if (step >= limit) {
                const msgs = history.toOwnedSlice(allocator) catch return .{ .err = oomError() };
                committed = true;
                return .{ .ok = .{
                    .messages = msgs,
                    .usage = total_usage,
                    .gauge = local_gauge,
                    .limit_reached = limit,
                } };
            }
        }
        if (step > 0 or restart) {
            if (!on_event.call(on_event.ctx, .AssistantStart)) return .{ .err = .Cancelled };
        }
        restart = false;
        if (context.shouldCompact(local_gauge, cfg.context_window)) {
            const cut = compactionCut(history.items.len, carry_len);
            if (cut > 0 and context.hasProgress(cut)) {
                const compacted_res = compactPrefix(
                    allocator,
                    cfg,
                    system_prompt,
                    tools_bytes,
                    history.items,
                    local_gauge,
                    cut,
                    cut == history.items.len,
                    total_usage,
                    on_event,
                );
                switch (compacted_res) {
                    .err => |e| return .{ .err = e },
                    .ok => |compacted| {
                        history.clearRetainingCapacity();
                        history.appendSlice(allocator, compacted.history) catch return .{ .err = oomError() };
                        local_gauge = compacted.gauge;
                        total_usage = compacted.usage;
                    },
                }
            }
        }

        var reply_slot: ?provider.Reply = null;
        var retries_used: u32 = 0;
        while (reply_slot == null) {
            const wire = wireMessages(allocator, history.items, system_prompt) catch return .{ .err = oomError() };
            var stream_ctx = StreamCtx{ .allocator = allocator, .on_event = on_event, .control = on_event.control };
            defer stream_ctx.clearPending();
            const attempt = provider.streamChatWithToolsPartsHooks(
                allocator,
                cfg,
                wire,
                tools,
                .{ .ctx = &stream_ctx, .call = StreamCtx.call },
                .{ .ctx = &stream_ctx, .call = StreamCtx.onToolStart },
            );
            switch (attempt) {
                .ok => |reply| {
                    stream_ctx.clearPending();
                    reply_slot = reply;
                },
                .err => |err| {
                    if (stream_ctx.oom) return .{ .err = oomError() };
                    if (isStreamStopped(err)) {
                        if (on_event.control) |ctl| {
                            if (ctl.isCancelled()) return .{ .err = .Cancelled };
                            if (ctl.interruptRequested() or ctl.hasMessages()) {
                                switch (skipPendingStreamTools(&stream_ctx, on_event)) {
                                    .ok => {},
                                    .err => |e| return .{ .err = e },
                                }
                                restart = true;
                                continue :outer;
                            }
                        }
                        return .{ .err = .Cancelled };
                    }
                    if (provider.isContextOverflow(err) and overflow_recoveries < 1) {
                        const cut = compactionCut(history.items.len, carry_len);
                        if (cut > 0 and context.hasProgress(cut)) {
                            overflow_recoveries += 1;
                            const compacted_res = compactPrefix(
                                allocator,
                                cfg,
                                system_prompt,
                                tools_bytes,
                                history.items,
                                local_gauge,
                                cut,
                                cut == history.items.len,
                                total_usage,
                                on_event,
                            );
                            switch (compacted_res) {
                                .err => |e| return .{ .err = e },
                                .ok => |compacted| {
                                    history.clearRetainingCapacity();
                                    history.appendSlice(allocator, compacted.history) catch
                                        return .{ .err = oomError() };
                                    local_gauge = compacted.gauge;
                                    total_usage = compacted.usage;
                                    retries_used = 0;
                                    if (!on_event.call(on_event.ctx, .AssistantStart)) return .{ .err = .Cancelled };
                                    continue;
                                },
                            }
                        }
                    }
                    if (!stream_ctx.streamed and retries_used < cfg.max_retries and provider.isRetryable(err)) {
                        retries_used += 1;
                        const delay = retryDelayMs(cfg, retries_used);
                        if (delay > 0) {
                            const ms: i64 = @intCast(@min(delay, std.math.maxInt(i64)));
                            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
                        }
                        continue;
                    }
                    return .{ .err = .{ .Provider = err } };
                },
            }
        }
        const reply = reply_slot.?;
        overflow_recoveries = 0;
        total_usage = mergeUsage(total_usage, reply.usage);
        if (reply.usage) |u| {
            local_gauge.record(u.input + u.cache_read);
        }
        const before_len = history.items.len;
        const outcome_res = applyReply(allocator, io, registry, &history, reply, on_event);
        const outcome = switch (outcome_res) {
            .ok => |o| o,
            .err => |e| return .{ .err = e },
        };
        local_gauge.append(history.items[before_len..]);
        if (on_event.round) |round| {
            if (!round.call(round.ctx, history.items)) return .{ .err = .Cancelled };
        }
        switch (outcome) {
            .Done => {
                if (on_event.control) |ctl| {
                    const drained = if (on_event.keep_control_open)
                        ctl.drainMessages() catch return .{ .err = oomError() }
                    else
                        ctl.closeOrDrain() catch return .{ .err = oomError() };
                    if (drained.len > 0) {
                        switch (injectDrained(allocator, ctl, drained, &history, &local_gauge, &consumed_completions)) {
                            .ok => {},
                            .err => |e| return .{ .err = e },
                        }
                        carry_len = @intCast(drained.len);
                        restart = true;
                        continue :outer;
                    }
                }
                const msgs = history.toOwnedSlice(allocator) catch return .{ .err = oomError() };
                committed = true;
                return .{ .ok = .{
                    .messages = msgs,
                    .usage = total_usage,
                    .gauge = local_gauge,
                    .limit_reached = null,
                } };
            },
            .Continue => {
                carry_len = 0;
            },
        }
        step += 1;
    }
}

pub fn compact(
    allocator: std.mem.Allocator,
    registry: *tool.Registry,
    cfg: config.ResolvedConfig,
    system_prompt: []const u8,
    messages: []const provider.Message,
    gauge: context.Gauge,
    on_event: EventCallback,
) Result(Outcome) {
    if (messages.len == 0) {
        const empty = allocator.alloc(provider.Message, 0) catch return .{ .err = oomError() };
        return .{ .ok = .{
            .messages = empty,
            .usage = null,
            .gauge = gauge,
            .limit_reached = null,
        } };
    }
    const tools = registry.definitions(allocator);
    const tools_bytes = toolsSize(allocator, tools) catch return .{ .err = oomError() };
    const cut: u64 = messages.len;
    const compacted_res = compactPrefix(
        allocator,
        cfg,
        system_prompt,
        tools_bytes,
        messages,
        gauge,
        cut,
        false,
        null,
        on_event,
    );
    switch (compacted_res) {
        .err => |e| return .{ .err = e },
        .ok => |compacted| return .{ .ok = .{
            .messages = compacted.history,
            .usage = compacted.usage,
            .gauge = compacted.gauge,
            .limit_reached = null,
        } },
    }
}

// ---------------------------------------------------------------------------
// Tests (ported one-for-one from Blood)
// ---------------------------------------------------------------------------

const test_permissions_rules = [_]permissions.Rule{
    .{ .tool = "bash", .scope = "*", .effect = .allow },
};
const test_permissions = permissions.Config{ .rules = &test_permissions_rules };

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

fn testCall(id: []const u8, name: []const u8, arguments: []const u8) provider.ToolCall {
    return .{
        .id = id,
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

fn expectNotContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) == null);
}

fn expectOk(comptime T: type, res: Result(T)) !T {
    return switch (res) {
        .ok => |v| v,
        .err => error.TestUnexpectedResult,
    };
}

fn callbackFor(comptime Ctx: type, ctx: *Ctx) EventCallback {
    const Impl = struct {
        fn call(raw: ?*anyopaque, ev: Event) bool {
            const self: *Ctx = @ptrCast(@alignCast(raw.?));
            return self.onEvent(ev);
        }
    };
    return .{ .ctx = ctx, .call = Impl.call };
}

const Recorder = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList([]const u8) = .empty,

    fn push(self: *Recorder, comptime fmt: []const u8, args: anytype) bool {
        const s = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, s) catch return false;
        return true;
    }

    fn onEvent(self: *Recorder, ev: Event) bool {
        switch (ev) {
            .ThinkingDelta => |e| return self.push("thinking:{s}", .{e.text}),
            .Delta => |e| return self.push("delta:{s}", .{e.text}),
            .ToolCall => |e| {
                if (std.mem.eql(u8, e.name, tool.BASH_TOOL_NAME) and
                    !std.mem.startsWith(u8, e.summary, "{"))
                {
                    return self.push("call:$ {s}", .{e.summary});
                }
                return self.push("call:{s} {s}", .{ e.name, e.summary });
            },
            .ToolResult => |e| {
                if (e.is_error) return self.push("error:{s}", .{e.text});
                return self.push("result:{s}", .{e.text});
            },
            .AssistantStart => return self.push("start", .{}),
            .TodoList => |e| return self.push("todos:{d}", .{e.items.len}),
            .Notice => |e| return self.push("notice:{s}", .{e.text}),
            .ToolSkipped => |e| return self.push("skipped:{s}:{s}", .{ e.id, e.reason }),
            .ToolPending, .CompactionStarted, .CompactionDone => return true,
        }
    }

    fn callback(self: *Recorder) EventCallback {
        return callbackFor(Recorder, self);
    }
};

const IgnoreCtx = struct {
    fn onEvent(_: *IgnoreCtx, _: Event) bool {
        return true;
    }
    fn callback(self: *IgnoreCtx) EventCallback {
        return callbackFor(IgnoreCtx, self);
    }
};

const RejectCtx = struct {
    fn onEvent(_: *RejectCtx, _: Event) bool {
        return false;
    }
    fn callback(self: *RejectCtx) EventCallback {
        return callbackFor(RejectCtx, self);
    }
};

const CompactionOnlyCtx = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList([]const u8) = .empty,

    fn push(self: *CompactionOnlyCtx, comptime fmt: []const u8, args: anytype) bool {
        const s = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, s) catch return false;
        return true;
    }

    fn onEvent(self: *CompactionOnlyCtx, ev: Event) bool {
        switch (ev) {
            .CompactionStarted => return self.push("started", .{}),
            .CompactionDone => return self.push("done", .{}),
            else => return true,
        }
    }

    fn callback(self: *CompactionOnlyCtx) EventCallback {
        return callbackFor(CompactionOnlyCtx, self);
    }
};

const StructuredCtx = struct {
    allocator: std.mem.Allocator,
    call_id: []const u8 = "",
    call_name: []const u8 = "",
    call_summary: []const u8 = "",
    result_id: []const u8 = "",
    result_name: []const u8 = "",
    result_text: []const u8 = "",
    result_output: []const u8 = "",
    result_annotation: []const u8 = "",
    result_error: bool = true,

    fn onEvent(self: *StructuredCtx, ev: Event) bool {
        switch (ev) {
            .ToolCall => |e| {
                self.call_id = self.allocator.dupe(u8, e.id) catch return false;
                self.call_name = self.allocator.dupe(u8, e.name) catch return false;
                self.call_summary = self.allocator.dupe(u8, e.summary) catch return false;
            },
            .ToolResult => |e| {
                self.result_id = self.allocator.dupe(u8, e.id) catch return false;
                self.result_name = self.allocator.dupe(u8, e.name) catch return false;
                self.result_text = self.allocator.dupe(u8, e.text) catch return false;
                self.result_output = self.allocator.dupe(u8, e.output) catch return false;
                self.result_annotation = self.allocator.dupe(u8, e.annotation) catch return false;
                self.result_error = e.is_error;
            },
            else => {},
        }
        return true;
    }

    fn callback(self: *StructuredCtx) EventCallback {
        return callbackFor(StructuredCtx, self);
    }
};

const DetailedCtx = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList([]const u8) = .empty,

    fn push(self: *DetailedCtx, comptime fmt: []const u8, args: anytype) bool {
        const s = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, s) catch return false;
        return true;
    }

    fn onEvent(self: *DetailedCtx, ev: Event) bool {
        switch (ev) {
            .ThinkingDelta => |e| return self.push("thinking:{s}", .{e.text}),
            .Delta => |e| return self.push("delta:{s}", .{e.text}),
            .ToolCall => |e| return self.push("call:{s}:{s}:{s}", .{ e.id, e.name, e.summary }),
            .ToolResult => |e| return self.push("result:{s}:{s}:{s}:{s}:{s}:{}", .{
                e.id, e.name, e.text, e.output, e.annotation, e.is_error,
            }),
            .AssistantStart => return self.push("start", .{}),
            .TodoList => |e| return self.push("todos:{d}", .{e.items.len}),
            .Notice => |e| return self.push("notice:{s}", .{e.text}),
            .ToolSkipped => |e| return self.push("skipped:{s}:{s}", .{ e.id, e.reason }),
            .ToolPending, .CompactionStarted, .CompactionDone => return true,
        }
    }

    fn callback(self: *DetailedCtx) EventCallback {
        return callbackFor(DetailedCtx, self);
    }
};

const RoundsCtx = struct {
    rounds: u64 = 0,

    fn onEvent(self: *RoundsCtx, ev: Event) bool {
        switch (ev) {
            .ToolResult => {
                self.rounds += 1;
                if (self.rounds == 9) {
                    http_client.stubClearRoutes();
                    http_client.stubOnPost(
                        "/v1/chat/completions",
                        200,
                        "data: {\"choices\":[{\"delta\":{\"content\":\"Done\"}}]}\n\ndata: [DONE]\n\n",
                    );
                }
            },
            else => {},
        }
        return true;
    }

    fn callback(self: *RoundsCtx) EventCallback {
        return callbackFor(RoundsCtx, self);
    }
};

const SwitchCtx = struct {
    switched: bool = false,

    fn onEvent(self: *SwitchCtx, ev: Event) bool {
        switch (ev) {
            .ToolResult => {
                if (!self.switched) {
                    http_client.stubClearRoutes();
                    http_client.stubOnPost(
                        "/v1/chat/completions",
                        200,
                        "data: {\"choices\":[{\"delta\":{\"content\":\"Done\"}}]}\n\ndata: [DONE]\n\n",
                    );
                    self.switched = true;
                }
            },
            else => {},
        }
        return true;
    }

    fn callback(self: *SwitchCtx) EventCallback {
        return callbackFor(SwitchCtx, self);
    }
};

const AutoCompactLongCtx = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList([]const u8) = .empty,

    fn push(self: *AutoCompactLongCtx, comptime fmt: []const u8, args: anytype) bool {
        const s = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, s) catch return false;
        return true;
    }

    fn onEvent(self: *AutoCompactLongCtx, ev: Event) bool {
        switch (ev) {
            .CompactionStarted => |e| return self.push("started:{d}:{d}", .{
                e.before_tokens, e.context_window,
            }),
            .CompactionDone => |e| {
                if (!self.push("done:{d}:{d}:{d}:{s}", .{
                    e.before_tokens, e.after_tokens, e.context_window, e.summary,
                })) return false;
                http_client.stubClearRoutes();
                http_client.stubOnPost(
                    "/v1/chat/completions",
                    200,
                    "data: {\"choices\":[{\"delta\":{\"content\":\"Final\"}}]}\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":50,\"completion_tokens\":5,\"prompt_tokens_details\":{\"cached_tokens\":5}}}\n\ndata: [DONE]\n\n",
                );
                return true;
            },
            else => return true,
        }
    }

    fn callback(self: *AutoCompactLongCtx) EventCallback {
        return callbackFor(AutoCompactLongCtx, self);
    }
};

const ToolRoundCompactCtx = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList([]const u8) = .empty,

    fn push(self: *ToolRoundCompactCtx, comptime fmt: []const u8, args: anytype) bool {
        const s = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, s) catch return false;
        return true;
    }

    fn onEvent(self: *ToolRoundCompactCtx, ev: Event) bool {
        switch (ev) {
            .AssistantStart => return self.push("assistant_start", .{}),
            .CompactionStarted => {
                if (!self.push("started", .{})) return false;
                http_client.stubClearRoutes();
                http_client.stubOnPost(
                    "/v1/chat/completions",
                    200,
                    "data: {\"choices\":[{\"delta\":{\"content\":\"Summary\"}}]}\n\ndata: [DONE]\n\n",
                );
                return true;
            },
            .CompactionDone => |e| {
                if (!self.push("done:{s}", .{e.summary})) return false;
                http_client.stubClearRoutes();
                http_client.stubOnPost(
                    "/v1/chat/completions",
                    200,
                    "data: {\"choices\":[{\"delta\":{\"content\":\"Done\"}}]}\n\ndata: [DONE]\n\n",
                );
                return true;
            },
            else => return true,
        }
    }

    fn callback(self: *ToolRoundCompactCtx) EventCallback {
        return callbackFor(ToolRoundCompactCtx, self);
    }
};

const OverflowCtx = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList([]const u8) = .empty,
    summary_body: []const u8,
    final_status: u16,
    final_body: []const u8,

    fn push(self: *OverflowCtx, comptime fmt: []const u8, args: anytype) bool {
        const s = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, s) catch return false;
        return true;
    }

    fn onEvent(self: *OverflowCtx, ev: Event) bool {
        switch (ev) {
            .CompactionStarted => {
                if (!self.push("started", .{})) return false;
                http_client.stubClearRoutes();
                http_client.stubOnPost("/v1/chat/completions", 200, self.summary_body);
                return true;
            },
            .CompactionDone => |e| {
                if (!self.push("done:{s}", .{e.summary})) return false;
                http_client.stubClearRoutes();
                http_client.stubOnPost("/v1/chat/completions", self.final_status, self.final_body);
                return true;
            },
            else => return true,
        }
    }

    fn callback(self: *OverflowCtx) EventCallback {
        return callbackFor(OverflowCtx, self);
    }
};

const RejectCompactionCtx = struct {
    fn onEvent(_: *RejectCompactionCtx, ev: Event) bool {
        return switch (ev) {
            .CompactionStarted => false,
            else => true,
        };
    }
    fn callback(self: *RejectCompactionCtx) EventCallback {
        return callbackFor(RejectCompactionCtx, self);
    }
};

const CompactCtx = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList([]const u8) = .empty,

    fn push(self: *CompactCtx, comptime fmt: []const u8, args: anytype) bool {
        const s = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, s) catch return false;
        return true;
    }

    fn onEvent(self: *CompactCtx, ev: Event) bool {
        switch (ev) {
            .CompactionStarted => |e| return self.push("started:{d}:{d}", .{
                e.before_tokens, e.context_window,
            }),
            .CompactionDone => |e| return self.push("done:{d}:{d}:{d}:{s}", .{
                e.before_tokens, e.after_tokens, e.context_window, e.summary,
            }),
            else => return true,
        }
    }

    fn callback(self: *CompactCtx) EventCallback {
        return callbackFor(CompactCtx, self);
    }
};

const CompactEmptyCtx = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList([]const u8) = .empty,

    fn onEvent(self: *CompactEmptyCtx, _: Event) bool {
        const s = self.allocator.dupe(u8, "event") catch return false;
        self.events.append(self.allocator, s) catch return false;
        return true;
    }

    fn callback(self: *CompactEmptyCtx) EventCallback {
        return callbackFor(CompactEmptyCtx, self);
    }
};

test "agent apply_reply final answer appends assistant message" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();

    var history: std.ArrayList(provider.Message) = .empty;
    try history.append(arena, .{ .role = "user", .content = "hi" });
    var rec = Recorder{ .allocator = arena };
    const reply = provider.Reply{ .text = "Hello", .usage = null, .tool_calls = &.{} };
    const outcome = try expectOk(StepOutcome, applyReply(arena, std.testing.io, registry, &history, reply, rec.callback()));
    try std.testing.expectEqual(StepOutcome.Done, outcome);
    try std.testing.expectEqual(@as(usize, 0), rec.events.items.len);
    try std.testing.expectEqual(@as(usize, 2), history.items.len);
    try std.testing.expectEqualStrings("assistant", history.items[1].role);
    try std.testing.expectEqualStrings("Hello", history.items[1].content);
    try std.testing.expectEqual(@as(usize, 0), history.items[1].tool_calls.len);
    try std.testing.expect(history.items[1].tool_call_id == null);
}

test "agent apply_reply executes tool calls and feeds results back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();

    var history: std.ArrayList(provider.Message) = .empty;
    try history.append(arena, .{ .role = "user", .content = "hi" });
    var rec = Recorder{ .allocator = arena };
    const calls = [_]provider.ToolCall{testCall("call_1", "bash", "{\"command\":\"printf out\"}")};
    const reply = provider.Reply{ .text = "checking", .usage = null, .tool_calls = &calls };
    const outcome = try expectOk(StepOutcome, applyReply(arena, std.testing.io, registry, &history, reply, rec.callback()));
    try std.testing.expectEqual(StepOutcome.Continue, outcome);
    try std.testing.expectEqual(@as(usize, 2), rec.events.items.len);
    try std.testing.expectEqualStrings("call:$ printf out", rec.events.items[0]);
    try std.testing.expectEqualStrings("result:out\nExit code: 0", rec.events.items[1]);
    try std.testing.expectEqual(@as(usize, 3), history.items.len);
    try std.testing.expectEqualStrings("assistant", history.items[1].role);
    try std.testing.expectEqualStrings("checking", history.items[1].content);
    try std.testing.expectEqual(@as(usize, 1), history.items[1].tool_calls.len);
    try std.testing.expectEqualStrings("call_1", history.items[1].tool_calls[0].id);
    try std.testing.expectEqualStrings("tool", history.items[2].role);
    try std.testing.expectEqualStrings("out\nExit code: 0", history.items[2].content);
    const id = history.items[2].tool_call_id orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("call_1", id);
}

test "agent apply_reply turns malformed and unknown calls into error tool results" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();

    var history: std.ArrayList(provider.Message) = .empty;
    try history.append(arena, .{ .role = "user", .content = "hi" });
    var rec = Recorder{ .allocator = arena };
    const calls = [_]provider.ToolCall{
        testCall("call_1", "bash", "{broken"),
        testCall("call_2", "grep", "{}"),
    };
    const reply = provider.Reply{ .text = "", .usage = null, .tool_calls = &calls };
    const outcome = try expectOk(StepOutcome, applyReply(arena, std.testing.io, registry, &history, reply, rec.callback()));
    try std.testing.expectEqual(StepOutcome.Continue, outcome);
    try std.testing.expectEqual(@as(usize, 4), rec.events.items.len);
    try std.testing.expectEqualStrings("call:bash {broken", rec.events.items[0]);
    try std.testing.expect(std.mem.startsWith(u8, rec.events.items[1], "error:invalid arguments for bash"));
    try std.testing.expectEqualStrings("call:grep {}", rec.events.items[2]);
    try std.testing.expect(std.mem.startsWith(u8, rec.events.items[3], "error:unknown tool 'grep'"));
    try std.testing.expectEqual(@as(usize, 4), history.items.len);
    try std.testing.expectEqualStrings("tool", history.items[2].role);
    try expectContains(history.items[2].content, "invalid arguments for bash");
    try std.testing.expectEqualStrings("call_1", history.items[2].tool_call_id.?);
    try std.testing.expectEqualStrings("tool", history.items[3].role);
    try expectContains(history.items[3].content, "unknown tool 'grep'");
    try std.testing.expectEqualStrings("call_2", history.items[3].tool_call_id.?);
}

test "agent run_turn completes after more than eight tool rounds without a default limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);

    const tool_body =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"printf out\\\"}\"}}]}}]}\n\ndata: [DONE]\n\n";
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "run" }};
    var ctx = RoundsCtx{};
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        ctx.callback(),
    ));
    try std.testing.expectEqual(@as(u64, 9), ctx.rounds);
    try std.testing.expectEqual(@as(usize, 10), http_client.stubRequestCount());
    try std.testing.expect(outcome.limit_reached == null);
    try std.testing.expectEqual(@as(usize, 20), outcome.messages.len);
    try std.testing.expectEqualStrings("assistant", outcome.messages[19].role);
    try std.testing.expectEqualStrings("Done", outcome.messages[19].content);
}

test "agent run_turn stops cleanly at an explicit step limit and keeps history" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);

    const tool_body =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"printf out\\\"}\"}}]}}]}\n\ndata: [DONE]\n\n";
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var cfg = testConfig();
    cfg.max_steps = 2;
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "run" }};
    var ctx = IgnoreCtx{};
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        ctx.callback(),
    ));
    try std.testing.expectEqual(@as(usize, 2), http_client.stubRequestCount());
    const limit = outcome.limit_reached orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 2), limit);
    try std.testing.expectEqual(@as(usize, 5), outcome.messages.len);
    try std.testing.expectEqualStrings("tool", outcome.messages[4].role);
    try expectContains(outcome.messages[4].content, "out");
}

test "agent merge_usage aggregates optional usage" {
    const usage_one = provider.Usage{ .input = 1, .output = 2, .cache_read = 3 };
    const usage_two = provider.Usage{ .input = 10, .output = 20, .cache_read = 30 };
    const first = mergeUsage(null, usage_one).?;
    try std.testing.expect(first.input == 1 and first.output == 2 and first.cache_read == 3);
    const second = mergeUsage(first, usage_two).?;
    try std.testing.expect(second.input == 11 and second.output == 22 and second.cache_read == 33);
    const unchanged = mergeUsage(second, null).?;
    try std.testing.expect(unchanged.input == 11 and unchanged.output == 22 and unchanged.cache_read == 33);
}

test "agent run_turn sends system prompt and tools and returns final usage" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);

    const body =
        \\data: {"choices":[{"delta":{"content":"Hi"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":40}}}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "hello" }};
    var rec = Recorder{ .allocator = arena };
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        rec.callback(),
    ));
    try std.testing.expectEqual(@as(usize, 2), outcome.messages.len);
    try std.testing.expectEqualStrings("Hi", outcome.messages[1].content);
    const usage = outcome.usage orelse return error.TestUnexpectedResult;
    try std.testing.expect(usage.input == 60 and usage.output == 10 and usage.cache_read == 40);
    try std.testing.expectEqual(@as(usize, 1), rec.events.items.len);
    try std.testing.expectEqualStrings("delta:Hi", rec.events.items[0]);
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 1), sent.len);
    const sent_body = requestBody(sent[0]);
    try expectContains(sent_body, "\"tools\":[");
    try expectContains(sent_body, "\"name\":\"bash\"");
    try expectContains(sent_body, "\"role\":\"system\"");
    try expectContains(sent_body, system_prompt);
}

test "agent run_turn maps cancelled callback to Error.Cancelled" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);

    const body =
        \\data: {"choices":[{"delta":{"content":"Hi"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "hello" }};
    var ctx = RejectCtx{};
    const res = runTurn(arena, std.testing.io, registry, cfg, system_prompt, &messages, context.Gauge.new(), ctx.callback());
    const caught = switch (res) {
        .ok => false,
        .err => |err| err == .Cancelled,
    };
    try std.testing.expect(caught);
}

test "agent apply_reply emits structured tool call and result fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();

    var history: std.ArrayList(provider.Message) = .empty;
    try history.append(arena, .{ .role = "user", .content = "hi" });
    var ctx = StructuredCtx{ .allocator = arena };
    const calls = [_]provider.ToolCall{testCall("call_1", "bash", "{\"command\":\"printf out\"}")};
    const reply = provider.Reply{ .text = "checking", .usage = null, .tool_calls = &calls };
    const outcome = try expectOk(StepOutcome, applyReply(arena, std.testing.io, registry, &history, reply, ctx.callback()));
    try std.testing.expectEqual(StepOutcome.Continue, outcome);
    try std.testing.expectEqualStrings("call_1", ctx.call_id);
    try std.testing.expectEqualStrings("bash", ctx.call_name);
    try std.testing.expectEqualStrings("printf out", ctx.call_summary);
    try std.testing.expectEqualStrings("call_1", ctx.result_id);
    try std.testing.expectEqualStrings("bash", ctx.result_name);
    try std.testing.expectEqualStrings("out\nExit code: 0", ctx.result_text);
    try std.testing.expectEqualStrings("out", ctx.result_output);
    try std.testing.expectEqualStrings("Exit code: 0", ctx.result_annotation);
    try std.testing.expect(!ctx.result_error);
}

test "agent run_turn emits ThinkingDelta before Delta and keeps reasoning out of history" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);

    const body =
        \\data: {"choices":[{"delta":{"reasoning_content":"let me think"}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"Hi"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "hello" }};
    var ctx = DetailedCtx{ .allocator = arena };
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        ctx.callback(),
    ));
    try std.testing.expectEqual(@as(usize, 2), ctx.events.items.len);
    try std.testing.expectEqualStrings("thinking:let me think", ctx.events.items[0]);
    try std.testing.expectEqualStrings("delta:Hi", ctx.events.items[1]);
    try std.testing.expectEqual(@as(usize, 2), outcome.messages.len);
    try std.testing.expectEqualStrings("assistant", outcome.messages[1].role);
    try std.testing.expectEqualStrings("Hi", outcome.messages[1].content);
    try expectNotContains(outcome.messages[1].content, "let me think");
}

test "agent wire_messages prepends supplied system prompt before history" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const history = [_]provider.Message{
        .{ .role = "user", .content = "first" },
        .{ .role = "assistant", .content = "second" },
    };
    const wire = try wireMessages(arena, &history, "fixture system prompt");
    try std.testing.expectEqual(@as(usize, 3), wire.len);
    try std.testing.expectEqualStrings("system", wire[0].role);
    try std.testing.expectEqualStrings("fixture system prompt", wire[0].content);
    try std.testing.expectEqualStrings("user", wire[1].role);
    try std.testing.expectEqualStrings("first", wire[1].content);
    try std.testing.expectEqualStrings("assistant", wire[2].role);
    try std.testing.expectEqualStrings("second", wire[2].content);
}

test "agent run_turn sends the same supplied system prompt across tool loop requests" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);

    const tool_body =
        \\data: {"choices":[{"delta":{"content":"checking"}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    const cfg = testConfig();
    const system_prompt = "fixture system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "run" }};
    var ctx = SwitchCtx{};
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        ctx.callback(),
    ));
    try std.testing.expect(ctx.switched);
    try std.testing.expectEqual(@as(usize, 4), outcome.messages.len);
    try std.testing.expectEqualStrings("Done", outcome.messages[3].content);
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 2), sent.len);
    const first_body = requestBody(sent[0]);
    const second_body = requestBody(sent[1]);
    try expectContains(first_body, "\"role\":\"system\"");
    try expectContains(first_body, system_prompt);
    try expectContains(second_body, "\"role\":\"system\"");
    try expectContains(second_body, system_prompt);
}

test "agent run_turn below threshold records measured tokens and appends reply" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);

    const body =
        \\data: {"choices":[{"delta":{"content":"Hi"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":40}}}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "hello" }};
    var ctx = CompactionOnlyCtx{ .allocator = arena };
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        ctx.callback(),
    ));
    try std.testing.expectEqual(@as(usize, 0), ctx.events.items.len);
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
    try std.testing.expectEqual(@as(u64, 100), outcome.gauge.measured);
    const reply_message = [_]provider.Message{.{ .role = "assistant", .content = "Hi" }};
    try std.testing.expectEqual(context.estimateMessageTokens(&reply_message), outcome.gauge.appended);
    try std.testing.expectEqual(@as(u64, 100) + outcome.gauge.appended, context.Gauge.size(outcome.gauge));
}

test "agent run_turn auto-compacts long prior history before the first request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);

    const summary_body =
        \\data: {"choices":[{"delta":{"content":"Summary"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":20}}}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, summary_body);
    var cfg = testConfig();
    cfg.context_window = 4096;
    const system_prompt = "test system prompt";
    const long_reply = try repeated(arena, "a", 9000);
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "old question" },
        .{ .role = "assistant", .content = long_reply },
        .{ .role = "user", .content = "current question" },
    };
    var ctx = AutoCompactLongCtx{ .allocator = arena };
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        ctx.callback(),
    ));
    try std.testing.expectEqual(@as(usize, 2), ctx.events.items.len);
    try std.testing.expect(std.mem.startsWith(u8, ctx.events.items[0], "started:"));
    try std.testing.expect(std.mem.endsWith(u8, ctx.events.items[0], ":4096"));
    try std.testing.expect(std.mem.startsWith(u8, ctx.events.items[1], "done:"));
    try std.testing.expect(std.mem.endsWith(u8, ctx.events.items[1], ":4096:Summary"));
    try std.testing.expectEqual(@as(usize, 4), outcome.messages.len);
    try std.testing.expectEqualStrings("user", outcome.messages[0].role);
    try std.testing.expectEqualStrings(context.SUMMARY_QUESTION, outcome.messages[0].content);
    try std.testing.expectEqualStrings("assistant", outcome.messages[1].role);
    try std.testing.expectEqualStrings("Summary", outcome.messages[1].content);
    try std.testing.expectEqualStrings("user", outcome.messages[2].role);
    try std.testing.expectEqualStrings("current question", outcome.messages[2].content);
    try std.testing.expectEqualStrings("assistant", outcome.messages[3].role);
    try std.testing.expectEqualStrings("Final", outcome.messages[3].content);
    const usage = outcome.usage orelse return error.TestUnexpectedResult;
    try std.testing.expect(usage.input == 125 and usage.output == 15 and usage.cache_read == 25);
    try std.testing.expectEqual(@as(u64, 50), outcome.gauge.measured);
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 2), sent.len);
    const summary_sent = requestBody(sent[0]);
    try expectContains(summary_sent, context.SUMMARY_SYSTEM);
    try expectContains(summary_sent, context.SUMMARY_PROMPT);
    try expectContains(summary_sent, "old question");
    try expectContains(summary_sent, long_reply);
    try expectNotContains(summary_sent, "\"tools\"");
    const final_sent = requestBody(sent[1]);
    try expectContains(final_sent, "\"tools\":[");
    try expectContains(final_sent, "Summary");
    try expectContains(final_sent, "current question");
    try expectNotContains(final_sent, "old question");
}

test "agent run_turn auto-compacts after a tool round and appends a continue prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);

    const tool_body =
        \\data: {"choices":[{"delta":{"content":"checking"}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":5000,"completion_tokens":5}}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var cfg = testConfig();
    cfg.context_window = 4096;
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "run" }};
    var ctx = ToolRoundCompactCtx{ .allocator = arena };
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        ctx.callback(),
    ));
    try std.testing.expectEqual(@as(usize, 3), ctx.events.items.len);
    try std.testing.expectEqualStrings("assistant_start", ctx.events.items[0]);
    try std.testing.expectEqualStrings("started", ctx.events.items[1]);
    try std.testing.expectEqualStrings("done:Summary", ctx.events.items[2]);
    try std.testing.expectEqual(@as(usize, 4), outcome.messages.len);
    try std.testing.expectEqualStrings("user", outcome.messages[0].role);
    try std.testing.expectEqualStrings(context.SUMMARY_QUESTION, outcome.messages[0].content);
    try std.testing.expectEqualStrings("assistant", outcome.messages[1].role);
    try std.testing.expectEqualStrings("Summary", outcome.messages[1].content);
    try std.testing.expectEqualStrings("user", outcome.messages[2].role);
    try std.testing.expectEqualStrings(context.CONTINUE_PROMPT, outcome.messages[2].content);
    try std.testing.expectEqualStrings("assistant", outcome.messages[3].role);
    try std.testing.expectEqualStrings("Done", outcome.messages[3].content);
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 3), sent.len);
    const summary_sent = requestBody(sent[1]);
    try expectContains(summary_sent, context.SUMMARY_SYSTEM);
    try expectContains(summary_sent, context.SUMMARY_PROMPT);
    try expectContains(summary_sent, "run");
    try expectContains(summary_sent, "printf out");
    try expectNotContains(summary_sent, "\"tools\"");
    const final_sent = requestBody(sent[2]);
    try expectContains(final_sent, "\"tools\":[");
    try expectContains(final_sent, context.SUMMARY_QUESTION);
    try expectContains(final_sent, "Summary");
    try expectContains(final_sent, context.CONTINUE_PROMPT);
}

const ToolSteerCompactCtx = struct {
    allocator: std.mem.Allocator,
    control: *TurnControl,
    final_body: []const u8,
    events: std.ArrayList([]const u8) = .empty,

    fn push(self: *ToolSteerCompactCtx, comptime fmt: []const u8, args: anytype) bool {
        const s = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, s) catch return false;
        return true;
    }

    fn onEvent(self: *ToolSteerCompactCtx, ev: Event) bool {
        switch (ev) {
            .ToolPending => |e| return self.push("pending:{s}:{s}", .{ e.id, e.name }),
            .ToolResult => |e| {
                if (!self.push("result:{s}", .{e.text})) return false;
                self.control.pushMessage("steer one", false) catch return false;
                self.control.pushMessage("steer two", false) catch return false;
                return true;
            },
            .CompactionStarted => {
                if (!self.push("started", .{})) return false;
                http_client.stubClearRoutes();
                http_client.stubOnPost(
                    "/v1/chat/completions",
                    200,
                    "data: {\"choices\":[{\"delta\":{\"content\":\"Summary\"}}]}\n\ndata: [DONE]\n\n",
                );
                return true;
            },
            .CompactionDone => |e| {
                if (!self.push("done:{s}", .{e.summary})) return false;
                http_client.stubClearRoutes();
                http_client.stubOnPost("/v1/chat/completions", 200, self.final_body);
                return true;
            },
            else => return true,
        }
    }
};

test "agent run_turn keeps drained steering messages out of the compaction summary" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);

    const tool_body =
        \\data: {"choices":[{"delta":{"content":"checking"}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":5000,"completion_tokens":5}}
        \\
        \\data: [DONE]
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"Done"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var cfg = testConfig();
    cfg.context_window = 4096;
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "run" }};
    var control = TurnControl.init(arena, std.testing.io);
    var ctx = ToolSteerCompactCtx{ .allocator = arena, .control = &control, .final_body = final_body };
    var cb = callbackFor(ToolSteerCompactCtx, &ctx);
    cb.control = &control;
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        cb,
    ));
    try std.testing.expectEqual(@as(usize, 5), outcome.messages.len);
    try std.testing.expectEqualStrings(context.SUMMARY_QUESTION, outcome.messages[0].content);
    try std.testing.expectEqualStrings("Summary", outcome.messages[1].content);
    try std.testing.expectEqualStrings("steer one", outcome.messages[2].content);
    try std.testing.expectEqualStrings("steer two", outcome.messages[3].content);
    try std.testing.expectEqualStrings("Done", outcome.messages[4].content);
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 3), sent.len);
    const summary_sent = requestBody(sent[1]);
    try expectContains(summary_sent, "printf out");
    try expectNotContains(summary_sent, "steer one");
    try expectNotContains(summary_sent, "steer two");
    const final_sent = requestBody(sent[2]);
    try expectContains(final_sent, context.SUMMARY_QUESTION);
    try expectContains(final_sent, "steer one");
    try expectContains(final_sent, "steer two");
}

const MultiFollowUpCtx = struct {
    control: *TurnControl,

    fn onEvent(self: *MultiFollowUpCtx, ev: Event) bool {
        if (ev == .Delta and std.mem.eql(u8, ev.Delta.text, "first")) {
            self.control.pushMessage("follow one", false) catch return false;
            self.control.pushMessage("follow two", false) catch return false;
        }
        return true;
    }
};

test "agent run_turn keeps multiple messages drained after a reply out of the summary" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);

    const first_body =
        \\data: {"choices":[{"delta":{"content":"first"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":5000,"completion_tokens":5}}
        \\
        \\data: [DONE]
        \\
    ;
    const summary_body =
        \\data: {"choices":[{"delta":{"content":"Summary"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    const second_body =
        \\data: {"choices":[{"delta":{"content":"second"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    const bodies = [_][]const u8{ first_body, summary_body, second_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    var cfg = testConfig();
    cfg.context_window = 4096;
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "hello" }};
    var control = TurnControl.init(arena, std.testing.io);
    var ctx = MultiFollowUpCtx{ .control = &control };
    var cb = callbackFor(MultiFollowUpCtx, &ctx);
    cb.control = &control;
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        cb,
    ));
    try std.testing.expectEqual(@as(usize, 5), outcome.messages.len);
    try std.testing.expectEqualStrings(context.SUMMARY_QUESTION, outcome.messages[0].content);
    try std.testing.expectEqualStrings("Summary", outcome.messages[1].content);
    try std.testing.expectEqualStrings("follow one", outcome.messages[2].content);
    try std.testing.expectEqualStrings("follow two", outcome.messages[3].content);
    try std.testing.expectEqualStrings("second", outcome.messages[4].content);
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 3), sent.len);
    const summary_sent = requestBody(sent[1]);
    try expectContains(summary_sent, "hello");
    try expectNotContains(summary_sent, "follow one");
    try expectNotContains(summary_sent, "follow two");
    const final_sent = requestBody(sent[2]);
    try expectContains(final_sent, context.SUMMARY_QUESTION);
    try expectContains(final_sent, "follow one");
    try expectContains(final_sent, "follow two");
}

test "agent run_turn recovers once from a context overflow" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);

    const overflow_body = "{\"error\":{\"message\":\"maximum context length exceeded\"}}";
    const summary_body =
        \\data: {"choices":[{"delta":{"content":"Summary"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":20}}}
        \\
        \\data: [DONE]
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"Done"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 400, overflow_body);
    var cfg = testConfig();
    cfg.context_window = 4096;
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "old" },
        .{ .role = "assistant", .content = "answer" },
        .{ .role = "user", .content = "current" },
    };
    var ctx = OverflowCtx{
        .allocator = arena,
        .summary_body = summary_body,
        .final_status = 200,
        .final_body = final_body,
    };
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        ctx.callback(),
    ));
    try std.testing.expectEqual(@as(usize, 2), ctx.events.items.len);
    try std.testing.expectEqualStrings("started", ctx.events.items[0]);
    try std.testing.expectEqualStrings("done:Summary", ctx.events.items[1]);
    try std.testing.expectEqual(@as(usize, 4), outcome.messages.len);
    try std.testing.expectEqualStrings(context.SUMMARY_QUESTION, outcome.messages[0].content);
    try std.testing.expectEqualStrings("Summary", outcome.messages[1].content);
    try std.testing.expectEqualStrings("current", outcome.messages[2].content);
    try std.testing.expectEqualStrings("Done", outcome.messages[3].content);
    const usage = outcome.usage orelse return error.TestUnexpectedResult;
    try std.testing.expect(usage.input == 80 and usage.output == 10 and usage.cache_read == 20);
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 3), sent.len);
    try expectContains(requestBody(sent[0]), "old");
    const summary_sent = requestBody(sent[1]);
    try expectContains(summary_sent, context.SUMMARY_SYSTEM);
    try expectContains(summary_sent, context.SUMMARY_PROMPT);
    try expectNotContains(summary_sent, "\"tools\"");
    const retried_sent = requestBody(sent[2]);
    try expectContains(retried_sent, "\"tools\":[");
    try expectContains(retried_sent, "Summary");
    try expectContains(retried_sent, "current");
}

test "agent run_turn surfaces a second context overflow as Error.Provider" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);

    const overflow_body = "{\"error\":{\"message\":\"maximum context length exceeded\"}}";
    const summary_body =
        \\data: {"choices":[{"delta":{"content":"Summary"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 400, overflow_body);
    var cfg = testConfig();
    cfg.context_window = 4096;
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "old" },
        .{ .role = "assistant", .content = "answer" },
        .{ .role = "user", .content = "current" },
    };
    var ctx = OverflowCtx{
        .allocator = arena,
        .summary_body = summary_body,
        .final_status = 400,
        .final_body = overflow_body,
    };
    const res = runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        ctx.callback(),
    );
    const caught = switch (res) {
        .ok => false,
        .err => |err| switch (err) {
            .Provider => |pe| switch (pe) {
                .Status => |s| s.status == 400,
                else => false,
            },
            .Cancelled => false,
        },
    };
    try std.testing.expect(caught);
    try std.testing.expectEqual(@as(usize, 2), ctx.events.items.len);
    try std.testing.expectEqualStrings("started", ctx.events.items[0]);
    try std.testing.expectEqualStrings("done:Summary", ctx.events.items[1]);
    try std.testing.expectEqual(@as(usize, 3), http_client.stubRequestCount());
}

test "agent run_turn skips compaction when cut is zero at threshold" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);

    const body =
        \\data: {"choices":[{"delta":{"content":"Done"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var cfg = testConfig();
    cfg.context_window = 4096;
    const system_prompt = "test system prompt";
    const long_prompt = try repeated(arena, "x", 9000);
    const messages = [_]provider.Message{.{ .role = "user", .content = long_prompt }};
    var ctx = CompactionOnlyCtx{ .allocator = arena };
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        ctx.callback(),
    ));
    try std.testing.expectEqual(@as(usize, 0), ctx.events.items.len);
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
    try std.testing.expectEqual(@as(usize, 2), outcome.messages.len);
    try std.testing.expectEqualStrings(long_prompt, outcome.messages[0].content);
    try std.testing.expectEqualStrings("Done", outcome.messages[1].content);
}

test "agent run_turn fails overflow without recovery when cut is zero" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);

    const overflow_body = "{\"error\":{\"message\":\"maximum context length exceeded\"}}";
    http_client.stubOnPost("/v1/chat/completions", 400, overflow_body);
    var cfg = testConfig();
    cfg.context_window = 4096;
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "hello" }};
    var ctx = CompactionOnlyCtx{ .allocator = arena };
    const res = runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        ctx.callback(),
    );
    const caught = switch (res) {
        .ok => false,
        .err => |err| switch (err) {
            .Provider => |pe| switch (pe) {
                .Status => |s| s.status == 400,
                else => false,
            },
            .Cancelled => false,
        },
    };
    try std.testing.expect(caught);
    try std.testing.expectEqual(@as(usize, 0), ctx.events.items.len);
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
}

test "agent run_turn summary failure leaves supplied history and gauge unchanged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);

    const body =
        \\data: {"choices":[{"delta":{"content":"   "}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var cfg = testConfig();
    cfg.context_window = 4096;
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "old" },
        .{ .role = "assistant", .content = "answer" },
        .{ .role = "user", .content = "current" },
    };
    const gauge = context.Gauge{ .measured = 3000, .appended = 5 };
    var ctx = CompactionOnlyCtx{ .allocator = arena };
    const res = runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        gauge,
        ctx.callback(),
    );
    const caught = switch (res) {
        .ok => false,
        .err => |err| switch (err) {
            .Provider => |pe| pe == .NoContent,
            .Cancelled => false,
        },
    };
    try std.testing.expect(caught);
    try std.testing.expectEqual(@as(usize, 1), ctx.events.items.len);
    try std.testing.expectEqualStrings("started", ctx.events.items[0]);
    try std.testing.expectEqual(@as(usize, 3), messages.len);
    try std.testing.expectEqualStrings("old", messages[0].content);
    try std.testing.expectEqualStrings("answer", messages[1].content);
    try std.testing.expectEqualStrings("current", messages[2].content);
    try std.testing.expect(gauge.measured == 3000 and gauge.appended == 5);
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
}

test "agent run_turn cancels when compaction callback rejects started" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);

    var cfg = testConfig();
    cfg.context_window = 4096;
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "old" },
        .{ .role = "assistant", .content = "answer" },
        .{ .role = "user", .content = "current" },
    };
    const gauge = context.Gauge{ .measured = 3000, .appended = 5 };
    var ctx = RejectCompactionCtx{};
    const res = runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        gauge,
        ctx.callback(),
    );
    const caught = switch (res) {
        .ok => false,
        .err => |err| err == .Cancelled,
    };
    try std.testing.expect(caught);
    try std.testing.expectEqual(@as(usize, 0), http_client.stubRequestCount());
}

test "agent compact summarizes whole history and resets gauge without continue prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(5);

    const body =
        \\data: {"choices":[{"delta":{"content":"Sum"}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"mary"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":20}}}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "first topic" },
        .{ .role = "assistant", .content = "did work" },
    };
    const gauge = context.Gauge{ .measured = 123, .appended = 45 };
    var ctx = CompactCtx{ .allocator = arena };
    const outcome = try expectOk(Outcome, compact(arena, registry, cfg, system_prompt, &messages, gauge, ctx.callback()));
    try std.testing.expectEqual(@as(usize, 2), outcome.messages.len);
    try std.testing.expectEqualStrings("user", outcome.messages[0].role);
    try std.testing.expectEqualStrings(context.SUMMARY_QUESTION, outcome.messages[0].content);
    try std.testing.expectEqualStrings("assistant", outcome.messages[1].role);
    try std.testing.expectEqualStrings("Summary", outcome.messages[1].content);
    try expectNotContains(outcome.messages[1].content, context.CONTINUE_PROMPT);
    const usage = outcome.usage orelse return error.TestUnexpectedResult;
    try std.testing.expect(usage.input == 80 and usage.output == 10 and usage.cache_read == 20);
    const tools = registry.definitions(arena);
    const tools_bytes = try toolsSize(arena, tools);
    const expected_appended = context.estimatePromptTokens(outcome.messages, system_prompt, tools_bytes);
    try std.testing.expectEqual(@as(u64, 0), outcome.gauge.measured);
    try std.testing.expectEqual(expected_appended, outcome.gauge.appended);
    try std.testing.expectEqual(expected_appended, context.Gauge.size(outcome.gauge));
    try std.testing.expectEqual(@as(usize, 2), ctx.events.items.len);
    try std.testing.expectEqualStrings("started:168:131072", ctx.events.items[0]);
    const expected_done = try std.fmt.allocPrint(
        arena,
        "done:168:{d}:131072:Summary",
        .{expected_appended},
    );
    try std.testing.expectEqualStrings(expected_done, ctx.events.items[1]);
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
    const sent_body = requestBody(http_client.stubRequests()[0]);
    try expectContains(sent_body, context.SUMMARY_SYSTEM);
    try expectContains(sent_body, context.SUMMARY_PROMPT);
    try expectContains(sent_body, "first topic");
    try expectContains(sent_body, "did work");
    try expectNotContains(sent_body, "\"tools\"");
}

test "agent compact empty messages returns unchanged with no request or events" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(0);

    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{};
    const gauge = context.Gauge{ .measured = 7, .appended = 3 };
    var ctx = CompactEmptyCtx{ .allocator = arena };
    const outcome = try expectOk(Outcome, compact(arena, registry, cfg, system_prompt, &messages, gauge, ctx.callback()));
    try std.testing.expectEqual(@as(usize, 0), outcome.messages.len);
    try std.testing.expect(outcome.usage == null);
    try std.testing.expect(outcome.gauge.measured == 7 and outcome.gauge.appended == 3);
    try std.testing.expectEqual(@as(usize, 0), ctx.events.items.len);
    try std.testing.expectEqual(@as(usize, 0), http_client.stubRequestCount());
}

const PendingCtx = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList([]const u8) = .empty,
    switched: bool = false,
    final_body: []const u8,

    fn push(self: *PendingCtx, comptime fmt: []const u8, args: anytype) bool {
        const s = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, s) catch return false;
        return true;
    }

    fn onEvent(self: *PendingCtx, ev: Event) bool {
        switch (ev) {
            .ToolPending => |e| return self.push("pending:{s}:{s}", .{ e.id, e.name }),
            .ToolCall => |e| return self.push("call:{s}:{s}:{s}", .{ e.id, e.name, e.summary }),
            .ToolResult => |e| {
                if (!self.switched) {
                    http_client.stubClearRoutes();
                    http_client.stubOnPost("/v1/chat/completions", 200, self.final_body);
                    self.switched = true;
                }
                return self.push("result:{s}", .{e.text});
            },
            .Delta => |e| return self.push("delta:{s}", .{e.text}),
            .AssistantStart => return self.push("start", .{}),
            .TodoList => |e| return self.push("todos:{d}", .{e.items.len}),
            .ToolSkipped => |e| return self.push("skipped:{s}", .{e.id}),
            .ThinkingDelta, .CompactionStarted, .CompactionDone, .Notice => return true,
        }
    }

    fn callback(self: *PendingCtx) EventCallback {
        return callbackFor(PendingCtx, self);
    }
};

test "agent run_turn drains messages queued during the final stream and closes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);

    const first_body =
        \\data: {"choices":[{"delta":{"content":"first"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    const second_body =
        \\data: {"choices":[{"delta":{"content":"second"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    const bodies = [_][]const u8{ first_body, second_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "hello" }};
    var control = TurnControl.init(arena, std.testing.io);
    const Ctx = struct {
        control: *TurnControl,
        fn onEvent(self: *@This(), ev: Event) bool {
            if (ev == .Delta and std.mem.eql(u8, ev.Delta.text, "first")) {
                self.control.pushMessage("follow up", false) catch return false;
            }
            return true;
        }
    };
    var ctx = Ctx{ .control = &control };
    const cb = EventCallback{
        .ctx = &ctx,
        .call = struct {
            fn call(raw: ?*anyopaque, ev: Event) bool {
                const self: *Ctx = @ptrCast(@alignCast(raw.?));
                return self.onEvent(ev);
            }
        }.call,
        .control = &control,
    };
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        cb,
    ));
    try std.testing.expectEqual(@as(usize, 2), http_client.stubRequestCount());
    try std.testing.expectEqual(@as(usize, 4), outcome.messages.len);
    try std.testing.expectEqualStrings("first", outcome.messages[1].content);
    try std.testing.expectEqualStrings("follow up", outcome.messages[2].content);
    try std.testing.expectEqualStrings("second", outcome.messages[3].content);
    try std.testing.expectError(error.TurnClosed, control.pushMessage("late", false));
}

test "agent run_turn emits ToolPending before ToolCall" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);

    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}
        \\
        \\data: [DONE]
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"Done"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "run" }};
    var ctx = PendingCtx{ .allocator = arena, .final_body = final_body };
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        ctx.callback(),
    ));
    try std.testing.expectEqual(@as(usize, 5), ctx.events.items.len);
    try std.testing.expectEqualStrings("pending:c1:bash", ctx.events.items[0]);
    try std.testing.expectEqualStrings("call:c1:bash:printf out", ctx.events.items[1]);
    try std.testing.expectEqualStrings("result:out\nExit code: 0", ctx.events.items[2]);
    try std.testing.expectEqualStrings("start", ctx.events.items[3]);
    try std.testing.expectEqualStrings("delta:Done", ctx.events.items[4]);
    try std.testing.expectEqual(@as(usize, 4), outcome.messages.len);
}

const SteerFirstCtx = struct {
    allocator: std.mem.Allocator,
    control: *TurnControl,
    events: std.ArrayList([]const u8) = .empty,

    fn push(self: *SteerFirstCtx, comptime fmt: []const u8, args: anytype) bool {
        const text = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, text) catch return false;
        return true;
    }

    fn onEvent(self: *SteerFirstCtx, ev: Event) bool {
        switch (ev) {
            .Delta => |e| {
                if (!self.push("delta:{s}", .{e.text})) return false;
                if (std.mem.eql(u8, e.text, "ab")) self.control.pushMessage("steer", true) catch {};
                return true;
            },
            .AssistantStart => return self.push("start", .{}),
            else => return true,
        }
    }
};

const SteeredParallelCtx = struct {
    allocator: std.mem.Allocator,
    control: *TurnControl,
    events: std.ArrayList([]const u8) = .empty,
    fn push(self: *SteeredParallelCtx, comptime fmt: []const u8, args: anytype) bool {
        const text = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, text) catch return false;
        return true;
    }
    fn onEvent(self: *SteeredParallelCtx, ev: Event) bool {
        switch (ev) {
            .ToolPending => |e| return self.push("pending:{s}:{s}", .{ e.id, e.name }),
            .ToolCall => |e| {
                if (std.mem.eql(u8, e.id, "c1")) self.control.pushMessage("steer", true) catch {};
                return self.push("call:{s}:{s}:{s}", .{ e.id, e.name, e.summary });
            },
            .ToolResult => |e| return self.push("result:{s}:{s}", .{ e.id, e.text }),
            .ToolSkipped => |e| return self.push("skipped:{s}:{s}:{s}", .{ e.id, e.name, e.reason }),
            else => return true,
        }
    }
};
test "agent run_turn emits ToolSkipped for an interrupted sibling tool call" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);

    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"c2","function":{"name":"bash","arguments":"{\"command\":\"printf two\"}"}}]}}]}
        \\
        \\data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}
        \\
        \\data: [DONE]
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"Done"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    const bodies = [_][]const u8{ tool_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "run" }};
    var control = TurnControl.init(arena, std.testing.io);
    var ctx = SteeredParallelCtx{ .allocator = arena, .control = &control };
    var cb = callbackFor(SteeredParallelCtx, &ctx);
    cb.control = &control;
    _ = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        cb,
    ));
    try std.testing.expectEqualStrings("pending:c1:bash", ctx.events.items[0]);
    try std.testing.expectEqualStrings("pending:c2:bash", ctx.events.items[1]);
    try std.testing.expectEqualStrings("call:c1:bash:printf out", ctx.events.items[2]);
    try std.testing.expect(std.mem.startsWith(u8, ctx.events.items[3], "result:c1:"));
    try std.testing.expect(std.mem.startsWith(u8, ctx.events.items[4], "skipped:c2:bash:"));
    var c2_results: usize = 0;
    for (ctx.events.items) |ev| {
        if (std.mem.startsWith(u8, ev, "result:c2:")) c2_results += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), c2_results);
}

const SteerPendingCtx = struct {
    allocator: std.mem.Allocator,
    control: *TurnControl,
    events: std.ArrayList([]const u8) = .empty,

    fn push(self: *SteerPendingCtx, comptime fmt: []const u8, args: anytype) bool {
        const text = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, text) catch return false;
        return true;
    }

    fn onEvent(self: *SteerPendingCtx, ev: Event) bool {
        switch (ev) {
            .ToolPending => |e| {
                if (!self.push("pending:{s}:{s}", .{ e.id, e.name })) return false;
                if (std.mem.eql(u8, e.id, "c1")) self.control.pushMessage("steer", true) catch {};
                return true;
            },
            .ToolCall => |e| return self.push("call:{s}:{s}", .{ e.id, e.name }),
            .ToolResult => |e| return self.push("result:{s}", .{e.id}),
            .ToolSkipped => |e| return self.push("skipped:{s}:{s}", .{ e.id, e.reason }),
            .AssistantStart => return self.push("start", .{}),
            .Delta => |e| return self.push("delta:{s}", .{e.text}),
            else => return true,
        }
    }
};

test "agent run_turn emits ToolSkipped for tools of an interrupted stream" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);

    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"c2","function":{"name":"bash","arguments":"{\"command\":\"printf two\"}"}}]}}]}
        \\
        \\data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}
        \\
        \\data: [DONE]
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"Done"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    const bodies = [_][]const u8{ tool_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "run" }};
    var control = TurnControl.init(arena, std.testing.io);
    var ctx = SteerPendingCtx{ .allocator = arena, .control = &control };
    var cb = callbackFor(SteerPendingCtx, &ctx);
    cb.control = &control;
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        cb,
    ));
    // Both announced calls are retired with ToolSkipped, never executed, and
    // the replacement stream still runs.
    try std.testing.expectEqual(@as(usize, 5), ctx.events.items.len);
    try std.testing.expectEqualStrings("pending:c1:bash", ctx.events.items[0]);
    try std.testing.expectEqualStrings("skipped:c1:Interrupted by a new message before this tool ran.", ctx.events.items[1]);
    try std.testing.expectEqualStrings("skipped:c2:Interrupted by a new message before this tool ran.", ctx.events.items[2]);
    try std.testing.expectEqualStrings("start", ctx.events.items[3]);
    try std.testing.expectEqualStrings("delta:Done", ctx.events.items[4]);
    for (ctx.events.items) |ev| {
        try std.testing.expect(!std.mem.startsWith(u8, ev, "call:"));
        try std.testing.expect(!std.mem.startsWith(u8, ev, "result:"));
        try std.testing.expect(!std.mem.startsWith(u8, ev, "pending:c2:"));
    }
    try std.testing.expectEqual(@as(usize, 3), outcome.messages.len);
    try std.testing.expectEqualStrings("run", outcome.messages[0].content);
    try std.testing.expectEqualStrings("steer", outcome.messages[1].content);
    try std.testing.expectEqualStrings("Done", outcome.messages[2].content);
}

test "agent run_turn emits AssistantStart when steering restarts the first stream" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);

    const aborted_body =
        \\data: {"choices":[{"delta":{"content":"ab"}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"cd"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"new"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    const bodies = [_][]const u8{ aborted_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "hello" }};
    var control = TurnControl.init(arena, std.testing.io);
    var ctx = SteerFirstCtx{ .allocator = arena, .control = &control };
    var cb = callbackFor(SteerFirstCtx, &ctx);
    cb.control = &control;
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        cb,
    ));
    try std.testing.expectEqual(@as(usize, 3), ctx.events.items.len);
    try std.testing.expectEqualStrings("delta:ab", ctx.events.items[0]);
    try std.testing.expectEqualStrings("start", ctx.events.items[1]);
    try std.testing.expectEqualStrings("delta:new", ctx.events.items[2]);
    try std.testing.expectEqual(@as(usize, 3), outcome.messages.len);
    try std.testing.expectEqualStrings("steer", outcome.messages[1].content);
    try std.testing.expectEqualStrings("new", outcome.messages[2].content);
}

test "agent run_turn retries 5xx only when nothing streamed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(3);

    http_client.stubOnPost("/v1/chat/completions", 503, "down");
    var cfg = testConfig();
    cfg.max_retries = 2;
    cfg.retry_base_ms = 0;
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "hello" }};
    var ctx = DetailedCtx{ .allocator = arena };
    const res = runTurn(arena, std.testing.io, registry, cfg, system_prompt, &messages, context.Gauge.new(), ctx.callback());
    const caught = switch (res) {
        .ok => false,
        .err => |err| switch (err) {
            .Provider => |pe| switch (pe) {
                .Status => |s| s.status == 503,
                else => false,
            },
            .Cancelled => false,
        },
    };
    try std.testing.expect(caught);
    try std.testing.expectEqual(@as(usize, 3), http_client.stubRequestCount());
    try std.testing.expectEqual(@as(usize, 0), ctx.events.items.len);
}

test "agent run_turn does not retry after a delta was streamed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(3);

    const body =
        \\data: {"choices":[{"delta":{"content":"Hi"}}]}
        \\
        \\data: {"error":{"code":503,"message":"boom"}}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var cfg = testConfig();
    cfg.max_retries = 2;
    cfg.retry_base_ms = 0;
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "hello" }};
    var ctx = DetailedCtx{ .allocator = arena };
    const res = runTurn(arena, std.testing.io, registry, cfg, system_prompt, &messages, context.Gauge.new(), ctx.callback());
    const caught = switch (res) {
        .ok => false,
        .err => |err| switch (err) {
            .Provider => |pe| switch (pe) {
                .Status => |s| s.status == 503,
                else => false,
            },
            .Cancelled => false,
        },
    };
    try std.testing.expect(caught);
    try std.testing.expectEqual(@as(usize, 1), http_client.stubRequestCount());
    try std.testing.expectEqual(@as(usize, 1), ctx.events.items.len);
    try std.testing.expectEqualStrings("delta:Hi", ctx.events.items[0]);
}

test "agent retry delay grows with a cap" {
    var cfg = testConfig();
    cfg.retry_base_ms = 100;
    cfg.retry_max_ms = 350;
    try std.testing.expectEqual(@as(u64, 100), retryDelayMs(cfg, 1));
    try std.testing.expectEqual(@as(u64, 200), retryDelayMs(cfg, 2));
    try std.testing.expectEqual(@as(u64, 350), retryDelayMs(cfg, 3));
    try std.testing.expectEqual(@as(u64, 350), retryDelayMs(cfg, 10));
    cfg.retry_base_ms = 0;
    try std.testing.expectEqual(@as(u64, 0), retryDelayMs(cfg, 1));
}

const TodoEventCtx = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList([]const u8) = .empty,
    switched: bool = false,
    final_body: []const u8,

    fn push(self: *TodoEventCtx, comptime fmt: []const u8, args: anytype) bool {
        const text = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, text) catch return false;
        return true;
    }

    fn onEvent(self: *TodoEventCtx, ev: Event) bool {
        switch (ev) {
            .ToolCall => |e| return self.push("call:{s}:{s}", .{ e.name, e.summary }),
            .TodoList => |e| return self.push("todos:{d}", .{e.items.len}),
            .ToolResult => |e| {
                if (!self.switched) {
                    http_client.stubClearRoutes();
                    http_client.stubOnPost("/v1/chat/completions", 200, self.final_body);
                    self.switched = true;
                }
                return self.push("result:{s}", .{e.text});
            },
            .Delta => |e| return self.push("delta:{s}", .{e.text}),
            .AssistantStart => return self.push("start", .{}),
            else => return true,
        }
    }

    fn callback(self: *TodoEventCtx) EventCallback {
        return callbackFor(TodoEventCtx, self);
    }
};

fn todoToolBody(comptime arguments: []const u8) []const u8 {
    return "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"todo_write\",\"arguments\":\"" ++
        arguments ++
        "\"}}]}}]}\n\ndata: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n";
}

test "agent emits borrowed TodoList before ToolResult and skips it on errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);

    const final_body =
        \\data: {"choices":[{"delta":{"content":"Done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "plan" }};

    const tool_body = todoToolBody(
        "{\\\"todos\\\":[{\\\"content\\\":\\\"a\\\",\\\"status\\\":\\\"done\\\"},{\\\"content\\\":\\\"b\\\",\\\"status\\\":\\\"pending\\\"}]}",
    );
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var ctx = TodoEventCtx{ .allocator = arena, .final_body = final_body };
    _ = try expectOk(Outcome, runTurn(arena, std.testing.io, registry, cfg, system_prompt, &messages, context.Gauge.new(), ctx.callback()));
    try std.testing.expectEqual(@as(usize, 5), ctx.events.items.len);
    try std.testing.expectEqualStrings("call:todo_write:2 todos", ctx.events.items[0]);
    try std.testing.expectEqualStrings("todos:2", ctx.events.items[1]);
    try std.testing.expectEqualStrings("result:Todos updated: 1 completed, 1 pending", ctx.events.items[2]);
    try std.testing.expectEqualStrings("start", ctx.events.items[3]);
    try std.testing.expectEqualStrings("delta:Done", ctx.events.items[4]);

    // Empty list emits an empty TodoList event.
    http_client.stubReset(4);
    const empty_body = todoToolBody("{\\\"todos\\\":[]}");
    http_client.stubOnPost("/v1/chat/completions", 200, empty_body);
    var empty_ctx = TodoEventCtx{ .allocator = arena, .final_body = final_body };
    _ = try expectOk(Outcome, runTurn(arena, std.testing.io, registry, cfg, system_prompt, &messages, context.Gauge.new(), empty_ctx.callback()));
    try std.testing.expectEqualStrings("call:todo_write:0 todos", empty_ctx.events.items[0]);
    try std.testing.expectEqualStrings("todos:0", empty_ctx.events.items[1]);

    // Error outcome emits no TodoList event.
    http_client.stubReset(4);
    const bad_body = todoToolBody("{\\\"todos\\\":[{\\\"content\\\":\\\"a\\\",\\\"status\\\":\\\"bogus\\\"}]}");
    http_client.stubOnPost("/v1/chat/completions", 200, bad_body);
    var bad_ctx = TodoEventCtx{ .allocator = arena, .final_body = final_body };
    _ = try expectOk(Outcome, runTurn(arena, std.testing.io, registry, cfg, system_prompt, &messages, context.Gauge.new(), bad_ctx.callback()));
    try std.testing.expectEqualStrings("call:todo_write:1 todos", bad_ctx.events.items[0]);
    for (bad_ctx.events.items) |event| {
        try std.testing.expect(!std.mem.startsWith(u8, event, "todos:"));
    }
    try std.testing.expect(std.mem.startsWith(u8, bad_ctx.events.items[1], "result:invalid arguments for todo_write:"));
}

fn testRegistry(allocator: std.mem.Allocator) !*tool.Registry {
    const registry = try allocator.create(tool.Registry);
    registry.* = try tool.Registry.init(allocator, std.testing.io, .{ .permissions = test_permissions });
    return registry;
}

fn testPromptRegistry(allocator: std.mem.Allocator, permissions_config: permissions.Config) !*tool.Registry {
    const registry = try allocator.create(tool.Registry);
    registry.* = try tool.Registry.init(allocator, std.testing.io, .{ .permissions = permissions_config });
    return registry;
}

const GateCtx = struct {
    allocator: std.mem.Allocator,
    answers: []const permissions.Answer = &.{},
    asked: usize = 0,
    events: std.ArrayList([]const u8) = .empty,
    seen_tool: []const u8 = "",
    seen_scopes: []const u8 = "",

    fn push(self: *GateCtx, comptime fmt: []const u8, args: anytype) bool {
        const text = std.fmt.allocPrint(self.allocator, fmt, args) catch return false;
        self.events.append(self.allocator, text) catch return false;
        return true;
    }

    fn call(raw: ?*anyopaque, ev: Event) bool {
        const self: *GateCtx = @ptrCast(@alignCast(raw.?));
        switch (ev) {
            .Notice => |n| return self.push("notice:{s}", .{n.text}),
            else => return true,
        }
    }

    fn ask(raw: ?*anyopaque, req: permissions.Prompt) permissions.Answer {
        const self: *GateCtx = @ptrCast(@alignCast(raw.?));
        self.asked += 1;
        self.seen_tool = self.allocator.dupe(u8, req.tool) catch self.seen_tool;
        var joined: std.ArrayList(u8) = .empty;
        for (req.scopes, 0..) |scope, i| {
            if (i > 0) joined.appendSlice(self.allocator, " ; ") catch {};
            joined.appendSlice(self.allocator, scope) catch {};
        }
        self.seen_scopes = joined.items;
        if (self.answers.len == 0) return .deny;
        const idx = @min(self.asked - 1, self.answers.len - 1);
        return self.answers[idx];
    }

    fn callback(self: *GateCtx) EventCallback {
        return .{ .ctx = self, .call = call, .permission = .{ .ctx = self, .ask = ask } };
    }
};

fn replyWithCalls(allocator: std.mem.Allocator, calls: []const provider.ToolCall) provider.Reply {
    const cloned = allocator.alloc(provider.ToolCall, calls.len) catch unreachable;
    for (calls, 0..) |call, i| cloned[i] = call;
    return .{ .text = "", .usage = null, .tool_calls = cloned };
}

test "agent permission asker allow_once executes the tool" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testPromptRegistry(arena, .{});
    defer registry.deinit();

    var history: std.ArrayList(provider.Message) = .empty;
    try history.append(arena, .{ .role = "user", .content = "hi" });
    var ctx = GateCtx{ .allocator = arena, .answers = &.{.allow_once} };
    const replies = [_]provider.ToolCall{testCall("c1", "bash", "{\"command\":\"printf out\"}")};
    const reply = provider.Reply{ .text = "", .usage = null, .tool_calls = &replies };
    const outcome = try expectOk(StepOutcome, applyReply(arena, std.testing.io, registry, &history, reply, ctx.callback()));
    try std.testing.expectEqual(StepOutcome.Continue, outcome);
    try std.testing.expectEqual(@as(usize, 1), ctx.asked);
    try std.testing.expectEqualStrings("bash", ctx.seen_tool);
    try std.testing.expectEqualStrings("printf out", ctx.seen_scopes);
    try std.testing.expectEqualStrings("tool", history.items[2].role);
    try std.testing.expect(std.mem.indexOf(u8, history.items[2].content, "out") != null);
    // Session rule was not saved for allow_once.
    try std.testing.expectEqual(@as(usize, 0), (try registry.permissions.sessionRulesSnapshot(arena)).len);
}

test "agent permission asker allow_session stores generalized rule and executes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testPromptRegistry(arena, .{});
    defer registry.deinit();

    var history: std.ArrayList(provider.Message) = .empty;
    try history.append(arena, .{ .role = "user", .content = "hi" });
    var ctx = GateCtx{ .allocator = arena, .answers = &.{.allow_session} };
    const calls = [_]provider.ToolCall{testCall("c1", "bash", "{\"command\":\"git status\"}")};
    const reply = provider.Reply{ .text = "", .usage = null, .tool_calls = &calls };
    const outcome = try expectOk(StepOutcome, applyReply(arena, std.testing.io, registry, &history, reply, ctx.callback()));
    try std.testing.expectEqual(StepOutcome.Continue, outcome);
    try std.testing.expectEqual(@as(usize, 1), ctx.asked);
    const snap = try registry.permissions.sessionRulesSnapshot(arena);
    try std.testing.expectEqual(@as(usize, 1), snap.len);
    try std.testing.expectEqualStrings("git *", snap[0].scope.?);

    // A different command matching the generalized rule runs without asking.
    var ctx2 = GateCtx{ .allocator = arena, .answers = &.{.deny} };
    const calls2 = [_]provider.ToolCall{testCall("c2", "bash", "{\"command\":\"git log\"}")};
    const reply2 = provider.Reply{ .text = "", .usage = null, .tool_calls = &calls2 };
    _ = try expectOk(StepOutcome, applyReply(arena, std.testing.io, registry, &history, reply2, ctx2.callback()));
    try std.testing.expectEqual(@as(usize, 0), ctx2.asked);
}

test "agent permission asker allow_always emits notice when persistence is unavailable" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testPromptRegistry(arena, .{});
    defer registry.deinit();

    var history: std.ArrayList(provider.Message) = .empty;
    try history.append(arena, .{ .role = "user", .content = "hi" });
    var ctx = GateCtx{ .allocator = arena, .answers = &.{.allow_always} };
    const calls = [_]provider.ToolCall{testCall("c1", "bash", "{\"command\":\"printf out\"}")};
    const reply = provider.Reply{ .text = "", .usage = null, .tool_calls = &calls };
    _ = try expectOk(StepOutcome, applyReply(arena, std.testing.io, registry, &history, reply, ctx.callback()));
    try std.testing.expectEqual(@as(usize, 1), ctx.asked);
    var saw_notice = false;
    for (ctx.events.items) |event| {
        if (std.mem.startsWith(u8, event, "notice:")) saw_notice = true;
    }
    try std.testing.expect(saw_notice);
    const snap = try registry.permissions.sessionRulesSnapshot(arena);
    try std.testing.expectEqual(@as(usize, 1), snap.len);
    try std.testing.expectEqualStrings("printf *", snap[0].scope.?);
}

test "agent permission deny produces tool error and next calls continue" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testPromptRegistry(arena, .{});
    defer registry.deinit();

    var history: std.ArrayList(provider.Message) = .empty;
    try history.append(arena, .{ .role = "user", .content = "hi" });
    var ctx = GateCtx{ .allocator = arena, .answers = &.{ .deny, .allow_once } };
    const calls = [_]provider.ToolCall{
        testCall("c1", "bash", "{\"command\":\"printf first\"}"),
        testCall("c2", "bash", "{\"command\":\"printf second\"}"),
    };
    const reply = provider.Reply{ .text = "", .usage = null, .tool_calls = &calls };
    const outcome = try expectOk(StepOutcome, applyReply(arena, std.testing.io, registry, &history, reply, ctx.callback()));
    try std.testing.expectEqual(StepOutcome.Continue, outcome);
    try std.testing.expectEqual(@as(usize, 2), ctx.asked);
    try std.testing.expectEqual(@as(usize, 4), history.items.len);
    try std.testing.expect(std.mem.indexOf(u8, history.items[2].content, "Permission denied") != null);
    try std.testing.expect(std.mem.indexOf(u8, history.items[2].content, permissions.USER_REJECTED_REASON) != null);
    try std.testing.expect(std.mem.indexOf(u8, history.items[2].content, "Exit code: 0") == null);
    try std.testing.expect(std.mem.indexOf(u8, history.items[3].content, "second") != null);
}

test "agent permission unattended prompts are denied" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testPromptRegistry(arena, .{});
    defer registry.deinit();

    var history: std.ArrayList(provider.Message) = .empty;
    try history.append(arena, .{ .role = "user", .content = "hi" });
    var rec = Recorder{ .allocator = arena };
    const calls = [_]provider.ToolCall{testCall("c1", "bash", "{\"command\":\"printf out\"}")};
    const reply = provider.Reply{ .text = "", .usage = null, .tool_calls = &calls };
    _ = try expectOk(StepOutcome, applyReply(arena, std.testing.io, registry, &history, reply, rec.callback()));
    try std.testing.expect(std.mem.indexOf(u8, history.items[2].content, permissions.UNATTENDED_REASON) != null);
    try std.testing.expectEqualStrings("error:Permission denied for `bash` `printf out`: no one can answer a permission prompt in this session, so this call needs an allow rule. Do not retry. Try a different approach or ask the user for guidance.", rec.events.items[1]);
}

test "agent permission deny rule and yolo override the prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deny_rules = [_]permissions.Rule{.{ .tool = "bash", .scope = "rm *", .effect = .deny }};
    const registry = try testPromptRegistry(arena, .{ .rules = &deny_rules });
    defer registry.deinit();

    var history: std.ArrayList(provider.Message) = .empty;
    try history.append(arena, .{ .role = "user", .content = "hi" });
    var ctx = GateCtx{ .allocator = arena, .answers = &.{.allow_once} };
    const calls = [_]provider.ToolCall{testCall("c1", "bash", "{\"command\":\"rm -rf /tmp/x\"}")};
    const reply = provider.Reply{ .text = "", .usage = null, .tool_calls = &calls };
    _ = try expectOk(StepOutcome, applyReply(arena, std.testing.io, registry, &history, reply, ctx.callback()));
    try std.testing.expectEqual(@as(usize, 0), ctx.asked);
    try std.testing.expect(std.mem.indexOf(u8, history.items[2].content, "deny rule `rm *`") != null);

    // Yolo runs the command without asking (denies still win).
    registry.permissions.setYolo(true);
    var history2: std.ArrayList(provider.Message) = .empty;
    try history2.append(arena, .{ .role = "user", .content = "hi" });
    var ctx2 = GateCtx{ .allocator = arena, .answers = &.{.deny} };
    const calls2 = [_]provider.ToolCall{testCall("c2", "bash", "{\"command\":\"printf yolo\"}")};
    const reply2 = provider.Reply{ .text = "", .usage = null, .tool_calls = &calls2 };
    _ = try expectOk(StepOutcome, applyReply(arena, std.testing.io, registry, &history2, reply2, ctx2.callback()));
    try std.testing.expectEqual(@as(usize, 0), ctx2.asked);
    try std.testing.expect(std.mem.indexOf(u8, history2.items[2].content, "yolo") != null);
}

test "agent plan mode runs plan_write and treats user tools as opaque" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];
    try tmp.dir.createDirPath(io, "tools");
    try tmp.dir.writeFile(io, .{
        .sub_path = "tools/mytool.janet",
        .data =
        \\(haha/register-tool
        \\  {:name "mytool"
        \\   :description "Opaque user tool"
        \\   :schema {:type "object"}
        \\   :handler (fn [input] {:text "user tool ran" :output "user tool ran" :annotation "" :is-error false})})
        \\
        ,
    });
    const plan_path = try std.fs.path.join(arena, &.{ base, "plans", "plan.md" });

    var registry = try tool.Registry.init(arena, io, .{
        .config_dir = base,
        .permissions = .{ .default = .allow },
        .yolo = true,
    });
    defer registry.deinit();
    registry.setPlanPath(plan_path);
    var ignore = IgnoreCtx{};

    // Built-in plan_write runs without prompting and writes the plan file.
    var history: std.ArrayList(provider.Message) = .empty;
    try history.append(arena, .{ .role = "user", .content = "draft" });
    const write_args = "{\"content\":\"# Plan\\n\"}";
    const write_calls = [_]provider.ToolCall{testCall("c1", "plan_write", write_args)};
    const write_reply = provider.Reply{ .text = "", .usage = null, .tool_calls = &write_calls };
    _ = try expectOk(StepOutcome, applyReply(arena, io, &registry, &history, write_reply, ignore.callback()));
    try std.testing.expect(std.mem.indexOf(u8, history.items[2].content, "Plan written to") != null);
    const written = try std.Io.Dir.cwd().readFileAlloc(io, plan_path, arena, .limited(1024 * 1024));
    try std.testing.expectEqualStrings("# Plan\n", written);

    // A user tool stays opaque in plan mode even under default=allow and yolo.
    var history2: std.ArrayList(provider.Message) = .empty;
    try history2.append(arena, .{ .role = "user", .content = "use tool" });
    const user_calls = [_]provider.ToolCall{testCall("c2", "mytool", "{}")};
    const user_reply = provider.Reply{ .text = "", .usage = null, .tool_calls = &user_calls };
    _ = try expectOk(StepOutcome, applyReply(arena, io, &registry, &history2, user_reply, ignore.callback()));
    try std.testing.expect(std.mem.indexOf(u8, history2.items[2].content, permissions.UNATTENDED_REASON) != null);
    try std.testing.expect(std.mem.indexOf(u8, history2.items[2].content, "user tool ran") == null);

    // An exact tool-name allow rule covers it.
    registry.permissions.addSessionRule(.{ .tool = "mytool", .scope = null, .effect = .allow });
    var history3: std.ArrayList(provider.Message) = .empty;
    try history3.append(arena, .{ .role = "user", .content = "use tool" });
    _ = try expectOk(StepOutcome, applyReply(arena, io, &registry, &history3, user_reply, ignore.callback()));
    try std.testing.expectEqualStrings("user tool ran", history3.items[2].content);
}

test "agent TurnControl cancel hook fires for cancel and interrupt until cleared" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Hook = struct {
        count: usize = 0,
        interrupt_only: bool = false,
        fn fire(ctx: ?*anyopaque, interrupt_only: bool) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
            self.interrupt_only = interrupt_only;
        }
    };
    var hook = Hook{};
    var control = TurnControl.init(arena, std.testing.io);
    defer control.deinit();
    control.setCancelHook(.{ .ctx = &hook, .call = Hook.fire });
    control.cancel();
    try std.testing.expectEqual(@as(usize, 1), hook.count);
    try std.testing.expect(!hook.interrupt_only);
    control.pushMessage("interrupt now", true) catch return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), hook.count);
    try std.testing.expect(hook.interrupt_only);
    control.setCancelHook(null);
    control.cancel();
    try std.testing.expectEqual(@as(usize, 2), hook.count);
    control.pushMessage("after clear", true) catch return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), hook.count);
}

const CompletionCtx = struct {
    allocator: std.mem.Allocator,
    control: *TurnControl,
    completion: []const u8,
    next_status: u16,
    next_body: []const u8,
    switched: bool = false,

    fn onEvent(self: *CompletionCtx, ev: Event) bool {
        switch (ev) {
            .ToolResult => {
                self.control.pushCompletion(self.completion) catch return false;
                if (!self.switched) {
                    http_client.stubClearRoutes();
                    http_client.stubOnPost("/v1/chat/completions", self.next_status, self.next_body);
                    self.switched = true;
                }
                return true;
            },
            else => return true,
        }
    }
};

const tool_round_body =
    \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
    \\
    \\data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}
    \\
    \\data: [DONE]
    \\
;

test "agent run_turn requeues a consumed background completion when the turn fails" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);
    http_client.stubOnPost("/v1/chat/completions", 200, tool_round_body);

    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "run" }};
    var control = TurnControl.init(arena, std.testing.io);
    defer control.deinit();
    var ctx = CompletionCtx{
        .allocator = arena,
        .control = &control,
        .completion = "Background task t-1 (bg) finished:\nanswer",
        .next_status = 503,
        .next_body = "down",
    };
    var cb = callbackFor(CompletionCtx, &ctx);
    cb.control = &control;
    const res = runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        cb,
    );
    const failed = switch (res) {
        .ok => false,
        .err => |err| switch (err) {
            .Provider => true,
            .Cancelled => false,
        },
    };
    try std.testing.expect(failed);
    // The completion was folded into the follow-up request before it failed.
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 2), sent.len);
    try expectContains(requestBody(sent[1]), "Background task t-1 (bg) finished");
    // The aborted turn hands it back for delivery instead of losing it.
    const unread = try control.takeUnread();
    try std.testing.expectEqual(@as(usize, 1), unread.len);
    try std.testing.expectEqual(InboxKind.completion, unread[0].kind);
    try std.testing.expectEqualStrings("Background task t-1 (bg) finished:\nanswer", unread[0].text);
}

test "agent run_turn commits a consumed background completion without requeueing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = try testRegistry(arena);
    defer registry.deinit();
    http_client.stubReset(4);
    http_client.stubOnPost("/v1/chat/completions", 200, tool_round_body);

    const cfg = testConfig();
    const system_prompt = "test system prompt";
    const messages = [_]provider.Message{.{ .role = "user", .content = "run" }};
    var control = TurnControl.init(arena, std.testing.io);
    defer control.deinit();
    var ctx = CompletionCtx{
        .allocator = arena,
        .control = &control,
        .completion = "Background task t-2 (bg) finished:\ncommitted",
        .next_status = 200,
        .next_body = "data: {\"choices\":[{\"delta\":{\"content\":\"Done\"}}]}\n\ndata: [DONE]\n\n",
    };
    var cb = callbackFor(CompletionCtx, &ctx);
    cb.control = &control;
    const outcome = try expectOk(Outcome, runTurn(
        arena,
        std.testing.io,
        registry,
        cfg,
        system_prompt,
        &messages,
        context.Gauge.new(),
        cb,
    ));
    try std.testing.expectEqual(@as(usize, 5), outcome.messages.len);
    try std.testing.expectEqualStrings("Background task t-2 (bg) finished:\ncommitted", outcome.messages[3].content);
    try std.testing.expectEqualStrings("Done", outcome.messages[4].content);
    const unread = try control.takeUnread();
    try std.testing.expectEqual(@as(usize, 0), unread.len);
    try std.testing.expectError(error.TurnClosed, control.pushCompletion("late"));
}

test "agent apply_reply uses a unique invocation id for repeated provider call ids" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var registry = try tool.Registry.init(arena, io, .{
        .permissions = .{ .default = .allow },
        .yolo = true,
    });
    defer registry.deinit();

    const Capture = struct {
        allocator: std.mem.Allocator,
        executed: std.ArrayList([]const u8) = .empty,
        fn run(ctx: ?*anyopaque, allocator: std.mem.Allocator, request_json: []const u8, invocation_id: []const u8) tool.SubagentReply {
            _ = request_json;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const copy = self.allocator.dupe(u8, invocation_id) catch return .{ .err = "out of memory" };
            self.executed.append(self.allocator, copy) catch return .{ .err = "out of memory" };
            const reply = allocator.dupe(u8, "{\"text\":\"ok\",\"is-error\":false,\"task-id\":\"t-1\"}") catch
                return .{ .err = "out of memory" };
            return .{ .ok = reply };
        }
    };
    var capture = Capture{ .allocator = arena };
    registry.setSubagentBridge(.{ .ctx = &capture, .run_fn = Capture.run });

    const Ctx = struct {
        allocator: std.mem.Allocator,
        event_ids: std.ArrayList([]const u8) = .empty,
        invocation_ids: std.ArrayList([]const u8) = .empty,
        fn onEvent(self: *@This(), ev: Event) bool {
            const event = switch (ev) {
                .ToolCall => |e| e,
                else => return true,
            };
            const id_copy = self.allocator.dupe(u8, event.id) catch return false;
            self.event_ids.append(self.allocator, id_copy) catch return false;
            const invocation_copy = self.allocator.dupe(u8, event.invocation_id) catch return false;
            self.invocation_ids.append(self.allocator, invocation_copy) catch return false;
            return true;
        }
        fn callback(self: *@This()) EventCallback {
            return .{ .ctx = @ptrCast(self), .call = callbackFn };
        }
        fn callbackFn(ctx: ?*anyopaque, ev: Event) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return self.onEvent(ev);
        }
    };
    var ctx = Ctx{ .allocator = arena };
    var history: std.ArrayList(provider.Message) = .empty;
    try history.append(arena, .{ .role = "user", .content = "one" });
    const calls = [_]provider.ToolCall{testCall("call_1", "task", "{\"description\":\"d\",\"prompt\":\"p\"}")};
    const reply = provider.Reply{ .text = "", .usage = null, .tool_calls = &calls };
    _ = try expectOk(StepOutcome, applyReply(arena, io, &registry, &history, reply, ctx.callback()));
    _ = try expectOk(StepOutcome, applyReply(arena, io, &registry, &history, reply, ctx.callback()));

    try std.testing.expectEqual(@as(usize, 2), ctx.event_ids.items.len);
    try std.testing.expectEqualStrings("call_1", ctx.event_ids.items[0]);
    try std.testing.expectEqualStrings("call_1", ctx.event_ids.items[1]);
    try std.testing.expect(ctx.invocation_ids.items[0].len > 0);
    try std.testing.expect(ctx.invocation_ids.items[1].len > 0);
    try std.testing.expect(!std.mem.eql(u8, ctx.invocation_ids.items[0], ctx.invocation_ids.items[1]));
    try std.testing.expectEqual(@as(usize, 2), capture.executed.items.len);
    try std.testing.expectEqualStrings(ctx.invocation_ids.items[0], capture.executed.items[0]);
    try std.testing.expectEqualStrings(ctx.invocation_ids.items[1], capture.executed.items[1]);
    try std.testing.expectEqualStrings("call_1", history.items[2].tool_call_id.?);
    try std.testing.expectEqualStrings("call_1", history.items[4].tool_call_id.?);
}
