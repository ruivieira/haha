//! Full-screen chat UI runtime. Ported from the Blood `haha.chat_ui` module:
//! event handling, slash command dispatch, a background chat worker, and the
//! libvaxis event loop.

const std = @import("std");
const vaxis = @import("vaxis");
const agent = @import("agent.zig");
const checkpoint = @import("checkpoint.zig");
const config = @import("config.zig");
const context = @import("context.zig");
const http_client = @import("http_client.zig");
const janet = @import("janet.zig");
const permission_ui = @import("permission_ui.zig");
const plan = @import("plan.zig");
const plan_ui = @import("plan_ui.zig");
const permissions = @import("permissions.zig");
const prompt = @import("prompt.zig");
const provider = @import("provider.zig");
const session = @import("session.zig");
const tasks = @import("tasks.zig");
const test_support = @import("test_support.zig");
const tool = @import("tool.zig");
const todo = @import("todo.zig");
const tui = @import("tui.zig");
const ui = @import("ui.zig");

// ============================================================================
// Channels
// ============================================================================

/// Lock-protected FIFO of chat requests from the UI thread to the worker.
pub const ChatChannel = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    queue: std.ArrayList(ui.ChatRequest) = .empty,
    closed: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) ChatChannel {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *ChatChannel) void {
        for (self.queue.items) |req| req.deinit(self.allocator);
        self.queue.deinit(self.allocator);
        self.queue = .empty;
    }

    pub fn send(self: *ChatChannel, req: ui.ChatRequest) anyerror!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return error.ChannelClosed;
        try self.queue.append(self.allocator, req);
        self.cond.signal(self.io);
    }

    pub fn tryRecv(self: *ChatChannel) ?ui.ChatRequest {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.queue.items.len == 0) return null;
        const req = self.queue.items[0];
        _ = self.queue.orderedRemove(0);
        return req;
    }

    /// Blocks until an item is available or the channel is closed and drained.
    pub fn recvBlocking(self: *ChatChannel, io: std.Io) ?ui.ChatRequest {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.queue.items.len == 0) {
            if (self.closed) return null;
            self.cond.waitUncancelable(io, &self.mutex);
        }
        const req = self.queue.items[0];
        _ = self.queue.orderedRemove(0);
        return req;
    }

    pub fn close(self: *ChatChannel, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        self.closed = true;
        self.cond.broadcast(io);
        self.mutex.unlock(io);
    }
};

/// Lock-protected FIFO of UI messages from the worker thread to the loop.
pub const UiQueue = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    queue: std.ArrayList(ui.UiMsg) = .empty,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) UiQueue {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *UiQueue) void {
        for (self.queue.items) |msg| msg.deinit(self.allocator);
        self.queue.deinit(self.allocator);
        self.queue = .empty;
    }

    pub fn send(self: *UiQueue, msg: ui.UiMsg) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.queue.append(self.allocator, msg);
    }

    pub fn tryRecv(self: *UiQueue) ?ui.UiMsg {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.queue.items.len == 0) return null;
        const msg = self.queue.items[0];
        _ = self.queue.orderedRemove(0);
        return msg;
    }
};

/// Multi-request answer broker between worker/task permission asks and the UI.
/// The legacy arm/answer/wait methods remain a single-slot view used by the
/// foreground chat worker; task asks register their own request ids.
pub const PermissionChannel = struct {
    allocator: std.mem.Allocator = std.heap.page_allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    answer_slot: ?permissions.Answer = null,
    closed: bool = false,
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    next_id: u64 = 1,
    pending: std.ArrayList(PendingRequest) = .empty,

    pub const PendingRequest = struct {
        id: u64,
        task_id: []u8,
        label: []u8,
        answer: ?permissions.Answer = null,
    };

    pub fn init(io: std.Io) PermissionChannel {
        return .{ .io = io };
    }

    pub fn deinit(self: *PermissionChannel) void {
        for (self.pending.items) |req| {
            self.allocator.free(req.task_id);
            self.allocator.free(req.label);
        }
        self.pending.deinit(self.allocator);
        self.pending = .empty;
    }

    pub fn arm(self: *PermissionChannel) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.answer_slot = null;
    }

    pub fn answer(self: *PermissionChannel, value: permissions.Answer) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;
        self.answer_slot = value;
        self.cond.broadcast(self.io);
    }

    pub fn wait(self: *PermissionChannel) ?permissions.Answer {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.answer_slot == null and !self.closed) {
            self.cond.waitUncancelable(self.io, &self.mutex);
        }
        if (self.answer_slot) |value| {
            self.answer_slot = null;
            return value;
        }
        return null;
    }

    pub fn register(self: *PermissionChannel, task_id: []const u8, label: []const u8) !u64 {
        return self.registerInternal(task_id, label, null);
    }

    /// Register a task permission request, rejecting already-cancelled tasks
    /// while holding the same mutex that cancelTask takes.
    pub fn registerChecked(
        self: *PermissionChannel,
        task_id: []const u8,
        label: []const u8,
        control: *const agent.TurnControl,
    ) !u64 {
        return self.registerInternal(task_id, label, control);
    }

    fn registerInternal(
        self: *PermissionChannel,
        task_id: []const u8,
        label: []const u8,
        control: ?*const agent.TurnControl,
    ) !u64 {
        const id_copy = try self.allocator.dupe(u8, task_id);
        errdefer self.allocator.free(id_copy);
        const label_copy = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(label_copy);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return error.ChannelClosed;
        if (control) |ctl| {
            if (ctl.isCancelled()) return error.TaskCancelled;
        }
        const id = self.next_id;
        self.next_id += 1;
        try self.pending.append(self.allocator, .{
            .id = id,
            .task_id = id_copy,
            .label = label_copy,
        });
        return id;
    }

    pub fn waitId(self: *PermissionChannel, id: u64) ?permissions.Answer {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            for (self.pending.items, 0..) |req, idx| {
                if (req.id != id) continue;
                if (req.answer) |value| {
                    const removed = self.pending.orderedRemove(idx);
                    self.allocator.free(removed.task_id);
                    self.allocator.free(removed.label);
                    return value;
                }
                if (self.closed) return null;
                self.cond.waitUncancelable(self.io, &self.mutex);
                break;
            } else {
                return null;
            }
        }
    }

    pub fn answerId(self: *PermissionChannel, id: u64, value: permissions.Answer) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;
        for (self.pending.items) |*req| {
            if (req.id == id and req.answer == null) {
                req.answer = value;
                self.cond.broadcast(self.io);
                return;
            }
        }
    }

    pub fn cancelTask(self: *PermissionChannel, task_id: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.pending.items) |*req| {
            if (std.mem.eql(u8, req.task_id, task_id) and req.answer == null) req.answer = .deny;
        }
        self.cond.broadcast(self.io);
    }

    /// Marks the run as cancelled before releasing a waiting worker, so the
    /// worker cannot continue the turn after Ctrl+C.
    pub fn cancel(self: *PermissionChannel) void {
        self.cancelled.store(true, .release);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.closed) self.answer_slot = .deny;
        for (self.pending.items) |*req| {
            if (req.answer == null) req.answer = .deny;
        }
        self.cond.broadcast(self.io);
    }

    pub fn isCancelled(self: *const PermissionChannel) bool {
        return self.cancelled.load(.acquire);
    }

    pub fn hasPending(self: *PermissionChannel) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.pending.items.len > 0;
    }

    pub fn close(self: *PermissionChannel) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        for (self.pending.items) |*req| {
            if (req.answer == null) req.answer = .deny;
        }
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }
};

/// Shared slot exposing the worker's active turn control so UI/task threads
/// can inject background results into a running turn.
pub const ActiveTurnSlot = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    control: ?*agent.TurnControl = null,

    pub fn init(io: std.Io) ActiveTurnSlot {
        return .{ .io = io };
    }

    pub fn set(self: *ActiveTurnSlot, control: ?*agent.TurnControl) void {
        self.mutex.lockUncancelable(self.io);
        self.control = control;
        self.mutex.unlock(self.io);
    }

    pub fn inject(self: *ActiveTurnSlot, text: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const control = self.control orelse return false;
        control.pushCompletion(text) catch return false;
        return true;
    }

    pub fn cancel(self: *ActiveTurnSlot) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.control) |control| control.cancel();
    }

    fn injectCb(ctx: ?*anyopaque, text: []const u8) bool {
        const self: *ActiveTurnSlot = @ptrCast(@alignCast(ctx.?));
        return self.inject(text);
    }
};

/// Bridge from the TaskManager callbacks to the TUI UI queue and permission
/// broker. Methods run on task threads.
pub const TuiSink = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    queue: *UiQueue,
    permission_channel: *PermissionChannel,
    wake: tui.Waker,

    fn push(self: *TuiSink, msg: ui.UiMsg) void {
        self.queue.send(msg) catch {
            var owned = msg;
            owned.deinit(self.allocator);
            return;
        };
        self.wake.wake();
    }

    fn dup(self: *TuiSink, s: []const u8) []const u8 {
        return self.allocator.dupe(u8, s) catch "";
    }

    fn sink(self: *TuiSink) tasks.Sink {
        return .{
            .ctx = @ptrCast(self),
            .on_event = onEvent,
            .on_status = onStatus,
            .on_result = onResult,
            .ask = ask,
            .cancel_ask = cancelAsk,
        };
    }

    fn onEvent(ctx: ?*anyopaque, id: []const u8, ev: agent.Event) void {
        const self: *TuiSink = @ptrCast(@alignCast(ctx.?));
        switch (ev) {
            .TodoList => return,
            .ThinkingDelta => |e| self.push(.{ .TaskAgentEvent = .{
                .task_id = self.dup(id),
                .description = "",
                .kind = .thinking,
                .id = "",
                .name = "",
                .text = self.dup(e.text),
                .output = "",
                .annotation = "",
                .is_error = false,
            } }),
            .Delta => |e| self.push(.{ .TaskAgentEvent = .{
                .task_id = self.dup(id),
                .description = "",
                .kind = .delta,
                .id = "",
                .name = "",
                .text = self.dup(e.text),
                .output = "",
                .annotation = "",
                .is_error = false,
            } }),
            .ToolPending => |e| self.push(.{ .TaskAgentEvent = .{
                .task_id = self.dup(id),
                .description = "",
                .kind = .tool_pending,
                .id = self.dup(e.id),
                .name = self.dup(e.name),
                .text = "",
                .output = "",
                .annotation = "",
                .is_error = false,
            } }),
            .ToolCall => |e| self.push(.{ .TaskAgentEvent = .{
                .task_id = self.dup(id),
                .description = "",
                .kind = .tool_call,
                .id = self.dup(e.id),
                .name = self.dup(e.name),
                .text = self.dup(e.summary),
                .output = "",
                .annotation = "",
                .is_error = false,
            } }),
            .ToolResult => |e| self.push(.{ .TaskAgentEvent = .{
                .task_id = self.dup(id),
                .description = "",
                .kind = .tool_result,
                .id = self.dup(e.id),
                .name = self.dup(e.name),
                .text = self.dup(e.text),
                .output = self.dup(e.output),
                .annotation = self.dup(e.annotation),
                .is_error = e.is_error,
            } }),
            .ToolSkipped => |e| self.push(.{ .TaskAgentEvent = .{
                .task_id = self.dup(id),
                .description = "",
                .kind = .tool_skipped,
                .id = self.dup(e.id),
                .name = self.dup(e.name),
                .text = self.dup(e.reason),
                .output = "",
                .annotation = self.dup(e.reason),
                .is_error = true,
            } }),
            .Notice => |e| self.push(.{ .TaskAgentEvent = .{
                .task_id = self.dup(id),
                .description = "",
                .kind = .notice,
                .id = "",
                .name = "",
                .text = self.dup(e.text),
                .output = "",
                .annotation = "",
                .is_error = false,
            } }),
            .AssistantStart => self.push(.{ .TaskAgentEvent = .{
                .task_id = self.dup(id),
                .description = "",
                .kind = .assistant_start,
                .id = "",
                .name = "",
                .text = "",
                .output = "",
                .annotation = "",
                .is_error = false,
            } }),
            else => {},
        }
    }

    fn onStatus(ctx: ?*anyopaque, update: tasks.StatusUpdate) void {
        const self: *TuiSink = @ptrCast(@alignCast(ctx.?));
        self.push(.{ .TaskStatus = .{
            .id = self.dup(update.id),
            .description = self.dup(update.description),
            .subagent_type = self.dup(update.subagent_type),
            .model_spec = self.dup(update.model_spec),
            .status = update.status,
            .background = update.background,
            .movable = false,
            .started_at = update.started_at,
            .finished_at = update.finished_at,
            .duration_ns = update.duration_ns,
            .stats = update.stats,
            .is_error = update.is_error,
            .invocation_id = self.dup(update.invocation_id),
        } });
    }

    fn onResult(ctx: ?*anyopaque, completion: tasks.Completion) void {
        const self: *TuiSink = @ptrCast(@alignCast(ctx.?));
        const message = tasks.formatCompletionMessage(self.allocator, completion) catch return;
        self.push(.{ .BackgroundTaskResult = .{
            .id = self.dup(completion.id),
            .description = self.dup(completion.description),
            .message = message,
            .is_error = completion.is_error,
            .cancelled = completion.status == .cancelled,
            .user_stopped = completion.user_stopped,
            .deliver = !completion.user_stopped,
        } });
    }

    fn ask(
        ctx: ?*anyopaque,
        id: []const u8,
        description: []const u8,
        req: permissions.Prompt,
        control: *agent.TurnControl,
    ) permissions.Answer {
        const self: *TuiSink = @ptrCast(@alignCast(ctx.?));
        const label = std.fmt.allocPrint(self.allocator, "task {s}: {s}", .{ id, description }) catch "task";
        defer self.allocator.free(label);
        const tool_copy = self.dup(req.tool);
        const scopes_copy = cloneScopesForSink(self.allocator, req.scopes) catch {
            self.allocator.free(tool_copy);
            return .deny;
        };
        const req_id = self.permission_channel.registerChecked(id, label, control) catch {
            self.allocator.free(tool_copy);
            permission_ui.freeScopes(self.allocator, scopes_copy);
            return .deny;
        };
        if (control.isCancelled()) {
            self.permission_channel.cancelTask(id);
            _ = self.permission_channel.waitId(req_id);
            self.allocator.free(tool_copy);
            permission_ui.freeScopes(self.allocator, scopes_copy);
            return .deny;
        }
        self.push(.{ .PermissionRequest = .{
            .tool = tool_copy,
            .scopes = scopes_copy,
            .id = req_id,
            .label = self.dup(label),
            .task_id = self.dup(id),
        } });
        return self.permission_channel.waitId(req_id) orelse .deny;
    }

    fn cancelAsk(ctx: ?*anyopaque, id: []const u8) void {
        const self: *TuiSink = @ptrCast(@alignCast(ctx.?));
        self.permission_channel.cancelTask(id);
    }
};

fn cloneScopesForSink(allocator: std.mem.Allocator, scopes: []const []const u8) ![]const []const u8 {
    return permission_ui.cloneScopes(allocator, scopes);
}

// ============================================================================
// Event mapping
// ============================================================================

pub fn eventMsg(ev: agent.Event) ui.UiMsg {
    return switch (ev) {
        .ThinkingDelta => |e| .{ .ThinkingDelta = .{ .text = e.text } },
        .Delta => |e| .{ .Delta = .{ .text = e.text } },
        .ToolPending => |e| .{ .ToolPending = .{
            .id = e.id,
            .name = e.name,
        } },
        .ToolCall => |e| .{ .ToolCall = .{
            .id = e.id,
            .name = e.name,
            .summary = e.summary,
            .invocation_id = e.invocation_id,
        } },
        .ToolResult => |e| .{ .ToolResult = .{
            .id = e.id,
            .name = e.name,
            .text = e.text,
            .output = e.output,
            .annotation = e.annotation,
            .is_error = e.is_error,
        } },
        .ToolSkipped => |e| .{ .ToolSkipped = .{
            .id = e.id,
            .name = e.name,
            .reason = e.reason,
        } },
        .TodoList => |e| .{ .TodoList = .{ .items = e.items } },
        .Notice => |e| .{ .Notice = .{ .text = e.text } },
        .AssistantStart => .AssistantStart,
        .CompactionStarted => |e| .{ .CompactionStarted = .{
            .before_tokens = e.before_tokens,
            .context_window = e.context_window,
        } },
        .CompactionDone => |e| .{ .CompactionDone = .{
            .before_tokens = e.before_tokens,
            .after_tokens = e.after_tokens,
            .context_window = e.context_window,
            .summary = e.summary,
        } },
    };
}

// ============================================================================
// Event handling
// ============================================================================

pub fn handleEvent(s: *ui.UiState, ev: tui.Event, ch: *ChatChannel) tui.Action {
    return handleEventWithPermission(s, ev, ch, null);
}

pub fn handleEventWithPermission(
    s: *ui.UiState,
    ev: tui.Event,
    ch: *ChatChannel,
    perm: ?*PermissionChannel,
) tui.Action {
    if (s.permissionPending()) {
        switch (ev) {
            .key_press => |key| {
                if (key.matches('c', .{ .ctrl = true })) {
                    // Let gateQuit own the confirmation decision; only tear down
                    // the prompt if this press is actually going to quit.
                    if (!quitNeedsConfirm(s)) {
                        if (perm) |p| p.cancel();
                        s.clearPermission();
                        s.quit = true;
                    }
                    return .Quit;
                }
                const scroll_delta: i32 = if (key.matches(vaxis.Key.up, .{}))
                    -1
                else if (key.matches(vaxis.Key.down, .{}))
                    1
                else if (key.matches(vaxis.Key.page_up, .{}))
                    -3
                else if (key.matches(vaxis.Key.page_down, .{}))
                    3
                else
                    0;
                if (scroll_delta != 0) {
                    if (s.permission) |*p| _ = permission_ui.scrollBy(p, scroll_delta);
                    return .Redraw;
                }
                if (permission_ui.answerForKey(key)) |answer| {
                    const req_id = s.permission_id;
                    s.clearPermission();
                    if (perm) |p| {
                        if (req_id != 0) {
                            p.answerId(req_id, answer);
                        } else {
                            p.answer(answer);
                        }
                    }
                    return .Redraw;
                }
                return .None;
            },
            else => return .None,
        }
    }
    if (s.task_ui.picker_open) {
        switch (ev) {
            .key_press => |key| {
                if (key.matches(vaxis.Key.escape, .{}) or key.matches('x', .{ .ctrl = true })) {
                    s.task_ui.closePicker();
                    return .Redraw;
                }
                if (key.matches(vaxis.Key.up, .{})) {
                    s.task_ui.pickerMove(-1);
                    return .Redraw;
                }
                if (key.matches(vaxis.Key.down, .{})) {
                    s.task_ui.pickerMove(1);
                    return .Redraw;
                }
                if (key.matches('r', .{ .ctrl = true })) {
                    s.task_ui.running_only = !s.task_ui.running_only;
                    s.task_ui.clampSelection();
                    return .Redraw;
                }
                if (key.matches('s', .{ .ctrl = true })) {
                    if (s.task_ui.selectedInfo()) |info| {
                        if (s.task_manager) |manager| {
                            if (manager.cancelTask(info.id)) {
                                s.onNotice("Stop requested for task.");
                            } else {
                                s.onNotice("task is not running");
                            }
                        }
                    }
                    return .Redraw;
                }
                if (key.matches('d', .{ .ctrl = true })) {
                    if (s.task_ui.selectedInfo()) |info| {
                        if (info.status == .running or info.status == .queued) {
                            s.onNotice("stop the task before deleting it");
                        } else if (s.task_manager) |manager| {
                            _ = manager.deleteTask(info.id);
                            s.task_ui.refresh();
                            if (s.task_ui.snapshot.len == 0) s.task_ui.closePicker();
                        }
                    }
                    return .Redraw;
                }
                if (key.matches(vaxis.Key.enter, .{})) {
                    if (s.task_ui.selectedInfo()) |info| {
                        s.task_ui.openTask(info.id);
                    }
                    return .Redraw;
                }
                return .None;
            },
            else => return .None,
        }
    }
    if (s.task_ui.tab_id) |tab_id| {
        switch (ev) {
            .key_press => |key| {
                if (key.matches(vaxis.Key.enter, .{})) {
                    _ = prompt.submitUnlocked(&s.prompt);
                    if (s.prompt.takeSubmission()) |text| {
                        defer s.allocator.free(text);
                        return submitPrompt(s, text, ch);
                    }
                    return .Redraw;
                }
                if (key.matches(vaxis.Key.escape, .{})) {
                    s.task_ui.closeTab();
                    return .Redraw;
                }
                if (key.matches('s', .{ .ctrl = true })) {
                    if (s.task_manager) |manager| {
                        if (manager.cancelTask(tab_id)) {
                            s.onNotice("Stop requested for task.");
                        } else {
                            s.onNotice("task is not running");
                        }
                    }
                    return .Redraw;
                }
                if (key.matches('d', .{ .ctrl = true })) {
                    if (s.task_manager) |manager| {
                        if (manager.deleteTask(tab_id)) {
                            s.task_ui.closeTab();
                            s.task_ui.refresh();
                        } else {
                            s.onNotice("stop the task before deleting it");
                        }
                    }
                    return .Redraw;
                }
                if (key.matches(vaxis.Key.page_up, .{})) {
                    s.task_ui.scrollTab(tab_id, 10);
                    return .Redraw;
                }
                if (key.matches(vaxis.Key.page_down, .{})) {
                    s.task_ui.scrollTab(tab_id, -10);
                    return .Redraw;
                }
                if (key.matches('x', .{ .ctrl = true })) {
                    s.task_ui.closeTab();
                    s.task_ui.openPicker();
                    return .Redraw;
                }
            },
            .mouse => |m| {
                if (m.button == .wheel_up) {
                    s.task_ui.scrollTab(tab_id, 3);
                    return .Redraw;
                }
                if (m.button == .wheel_down) {
                    s.task_ui.scrollTab(tab_id, -3);
                    return .Redraw;
                }
            },
            else => {},
        }
    }
    if (s.plan_form.isVisible()) {
        switch (ev) {
            .key_press => |key| {
                if (key.matches('c', .{ .ctrl = true })) {
                    s.quit = true;
                    return .Quit;
                }
                switch (plan_ui.PlanForm.handleKey(&s.plan_form, key)) {
                    .none => return .None,
                    .consumed => return .Redraw,
                    .hide, .refine => {
                        s.dismissPlanForm();
                        return .Redraw;
                    },
                    .clear_and_implement => return startImplementPlan(s, ch, true),
                    .implement => return startImplementPlan(s, ch, false),
                }
            },
            else => return .None,
        }
    }
    switch (ev) {
        .key_press => |key| {
            if (key.matches('p', .{ .ctrl = true })) {
                s.togglePlanMode();
                return .Redraw;
            }
            if (key.matches('g', .{ .ctrl = true })) {
                if (s.togglePlanForm()) return .Redraw;
            }
            if (key.matches(vaxis.Key.page_up, .{})) {
                s.scrollPage(-1);
                return .Redraw;
            }
            if (key.matches(vaxis.Key.page_down, .{})) {
                s.scrollPage(1);
                return .Redraw;
            }
            if (key.matches(vaxis.Key.tab, .{})) {
                _ = s.cycleFocus(1);
                return .Redraw;
            }
            if (key.matches(vaxis.Key.tab, .{ .shift = true })) {
                _ = s.cycleFocus(-1);
                return .Redraw;
            }
            if (key.matches('o', .{ .ctrl = true })) {
                _ = s.toggleFocusedBlock();
                return .Redraw;
            }
            if (key.matches('t', .{ .ctrl = true })) {
                if (s.toggleTodos()) return .Redraw;
            }
            if (key.matches('x', .{ .ctrl = true })) {
                if (s.task_manager == null) {
                    s.onNotice("tasks are not available");
                } else {
                    s.task_ui.togglePicker();
                    if (s.task_ui.picker_open and s.task_ui.snapshot.len == 0) {
                        s.task_ui.closePicker();
                        s.onNotice("No tasks.");
                    }
                }
                return .Redraw;
            }
            if (key.matches('b', .{ .ctrl = true })) {
                if (s.task_manager) |manager| {
                    if (manager.detachLastMovable() != null) {
                        s.onNotice("Moved the running task to the background.");
                    } else {
                        s.onNotice("no running sub-agent to move to the background");
                    }
                }
                return .Redraw;
            }
        },
        .mouse => |m| {
            if (m.type == .press and m.button == .left) {
                if (m.row < 0) return .None;
                const row: u64 = @intCast(m.row);
                if (s.hitBlock(row)) |idx| {
                    _ = s.toggleBlock(idx);
                    return .Redraw;
                }
                return .None;
            }
            if (m.button == .wheel_up) {
                s.scrollBy(-3);
                return .Redraw;
            }
            if (m.button == .wheel_down) {
                s.scrollBy(3);
                return .Redraw;
            }
            return .None;
        },
        else => {},
    }
    const act = prompt.handleEvent(&s.prompt, ev);
    if (act == .Quit) {
        s.quit = true;
        return .Quit;
    }
    if (s.prompt.takeSubmission()) |text| {
        defer s.allocator.free(text);
        return submitPrompt(s, text, ch);
    }
    return act;
}

pub fn submitPrompt(s: *ui.UiState, text: []const u8, ch: *ChatChannel) tui.Action {
    if (s.task_ui.tab_id) |tab_id| {
        if (text.len > 0 and text[0] != '/') {
            if (s.task_manager) |manager| {
                const reply = manager.sendMessage(s.allocator, tab_id, text, false);
                switch (reply) {
                    .ok => |json| {
                        s.allocator.free(json);
                        const msg = std.fmt.allocPrint(s.allocator, "Message queued for {s}.", .{tab_id}) catch "Message queued.";
                        defer s.allocator.free(msg);
                        s.onNotice(msg);
                    },
                    .err => |msg| {
                        defer s.allocator.free(msg);
                        const line = std.fmt.allocPrint(s.allocator, "task_message: {s}", .{msg}) catch "task_message error";
                        defer s.allocator.free(line);
                        s.onNotice(line);
                    },
                }
            }
            return .Redraw;
        }
    }
    switch (session.classify(text)) {
        .Exit => {
            s.quit = true;
            return .Quit;
        },
        .Clear => {
            if (s.busy or s.prompt.locked) {
                s.onNotice("wait for the current turn to finish before clearing");
                return .Redraw;
            }
            s.clearConversation();
            return .Redraw;
        },
        .Usage => {
            s.showUsage();
            return .Redraw;
        },
        .Tasks => {
            if (s.task_manager == null) {
                s.onNotice("tasks are not available");
            } else {
                s.task_ui.openPicker();
                if (s.task_ui.snapshot.len == 0) {
                    s.task_ui.closePicker();
                    s.onNotice("No tasks.");
                }
            }
            return .Redraw;
        },
        .Compact => {
            if (s.busy) return .Redraw;
            if (s.startCompact()) |req| {
                ch.send(req) catch {
                    req.deinit(s.allocator);
                    s.onCompactFailed("chat worker is not running");
                    return .Redraw;
                };
                return .Redraw;
            }
            return .Redraw;
        },
        .Yolo => {
            if (s.permissions) |manager| {
                const on = manager.toggleYolo();
                s.onNotice(if (on)
                    "yolo mode on (prompts skipped; deny rules still apply)"
                else
                    "yolo mode off");
            } else {
                s.onNotice("permissions are not configured");
            }
            s.refreshHint();
            return .Redraw;
        },
        .Plan => {
            s.togglePlanMode();
            return .Redraw;
        },
        .Permissions => {
            if (s.permissions) |manager| {
                if (manager.describe(s.allocator)) |policy_text| {
                    defer s.allocator.free(policy_text);
                    s.onNotice(policy_text);
                } else |_| {
                    s.onNotice("out of memory");
                }
            } else {
                s.onNotice("permissions are not configured");
            }
            return .Redraw;
        },
        .None => {
            if (s.busy) return .Redraw;
            const req = s.startTurn(text);
            ch.send(req) catch {
                req.deinit(s.allocator);
                s.onFailed("chat worker is not running");
                return .Redraw;
            };
            return .Redraw;
        },
    }
}

fn startImplementPlan(s: *ui.UiState, ch: *ChatChannel, clear_context: bool) tui.Action {
    if (s.busy) {
        s.onNotice("wait for the current turn to finish");
        return .Redraw;
    }
    const path = s.plan.path() orelse {
        s.onNotice("no plan to implement");
        return .Redraw;
    };
    const io = s.plan_io orelse {
        s.onNotice("plan file is not readable");
        return .Redraw;
    };
    const path_copy = s.allocator.dupe(u8, path) catch return .Redraw;
    defer s.allocator.free(path_copy);
    const content = plan.readFile(s.allocator, io, path_copy) catch {
        s.onNotice("plan file is not readable");
        return .Redraw;
    };
    s.allocator.free(content);
    s.plan_form.reset();
    s.plan.reset();
    s.mode = .build;
    if (clear_context) s.clearConversation();
    s.refreshHint();
    const msg = std.fmt.allocPrint(s.allocator, "Implement the plan at `{s}`.", .{path_copy}) catch return .Redraw;
    defer s.allocator.free(msg);
    return submitPrompt(s, msg, ch);
}

// ============================================================================
// Production run loop
// ============================================================================

const WakeLoopCtx = struct {
    loop: *tui.Loop,

    fn wake(ctx: *anyopaque) void {
        const self: *WakeLoopCtx = @ptrCast(@alignCast(ctx));
        _ = self.loop.tryPostEvent(.{ .wake = {} }) catch {};
    }
};

const Ticker = struct {
    io: std.Io,
    loop: *tui.Loop,
    stop: *std.atomic.Value(bool),

    fn run(ctx: *Ticker) void {
        while (!ctx.stop.load(.acquire)) {
            std.Io.sleep(ctx.io, std.Io.Duration.fromMilliseconds(80), .awake) catch {};
            if (ctx.stop.load(.acquire)) break;
            _ = ctx.loop.tryPostEvent(.{ .tick = {} }) catch {};
        }
    }
};

fn colorDepthFor(env_map: *std.process.Environ.Map, vx: *const vaxis.Vaxis) tui.ColorDepth {
    if (vx.caps.rgb) return .Truecolor;
    if (env_map.get("TERM")) |term| {
        if (std.mem.indexOf(u8, term, "256color") != null) return .Ansi256;
    }
    return .Ansi16;
}

fn nowNanoseconds(io: std.Io) u64 {
    const ts = std.Io.Timestamp.now(io, .awake);
    const ns = ts.nanoseconds;
    if (ns <= 0) return 0;
    const max: i96 = std.math.maxInt(u64);
    return @intCast(@min(ns, max));
}

const DrainResult = struct {
    changed: bool = false,
    quit: bool = false,
};

fn sendChatRequestCb(ctx: ?*anyopaque, req: ui.ChatRequest) bool {
    const ch: *ChatChannel = @ptrCast(@alignCast(ctx.?));
    ch.send(req) catch return false;
    return true;
}

fn quitNeedsConfirm(s: *ui.UiState) bool {
    return s.hasRunningTasks() and !s.quit_armed;
}

fn applySubagentLive(state: *ui.UiState, subagents: config.SubagentConfig) void {
    state.configureLive(subagents.live, subagents.live_lines);
}

pub fn gateQuit(s: *ui.UiState, act: tui.Action) tui.Action {
    if (act != .Quit) {
        s.quit_armed = false;
        return act;
    }
    if (quitNeedsConfirm(s)) {
        s.quit = false;
        s.quit_armed = true;
        s.onNotice("tasks are running; press Esc or Ctrl+C again to quit and stop them");
        return .Redraw;
    }
    s.quit = true;
    return .Quit;
}

fn drainUiQueue(state: *ui.UiState, queue: *UiQueue, allocator: std.mem.Allocator) DrainResult {
    var result = DrainResult{};
    while (queue.tryRecv()) |msg| {
        var owned = msg;
        defer owned.deinit(allocator);
        const act = ui.onMsg(state, owned);
        result.changed = true;
        if (act == .Quit) {
            result.quit = true;
            break;
        }
    }
    return result;
}

fn renderFrame(
    state: *ui.UiState,
    vx: *vaxis.Vaxis,
    writer: *std.Io.Writer,
    theme: tui.Theme,
    io: std.Io,
) !void {
    if (state.repaint) {
        vx.queueRefresh();
        state.repaint = false;
    }
    const win = vx.window();
    win.clear();
    ui.draw(state, win, theme, nowNanoseconds(io));
    try vx.render(writer);
}

const WorkerCtx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    registry: *tool.Registry,
    cfg: config.ResolvedConfig,
    system_prompt: []const u8,
    channel: *ChatChannel,
    permissions: *PermissionChannel,
    ui_queue: *UiQueue,
    wake: tui.Waker,
    turn_slot: ?*ActiveTurnSlot = null,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn pushWake(self: *WorkerCtx, msg: ui.UiMsg) bool {
        self.ui_queue.send(msg) catch {
            msg.deinit(self.allocator);
            return false;
        };
        self.wake.wake();
        return true;
    }

    fn pushClonedWake(self: *WorkerCtx, msg: ui.UiMsg) void {
        const owned = msg.clone(self.allocator) catch return;
        _ = self.pushWake(owned);
    }

    fn cancelled(self: *const WorkerCtx) bool {
        return self.stop.load(.acquire) or self.permissions.isCancelled();
    }
};

fn isCancelled(err: agent.Error) bool {
    return switch (err) {
        .Cancelled => true,
        .Provider => false,
    };
}

fn workerEvent(raw: ?*anyopaque, ev: agent.Event) bool {
    const ctx: *WorkerCtx = @ptrCast(@alignCast(raw.?));
    if (ctx.cancelled()) return false;
    const borrowed = eventMsg(ev);
    const msg = borrowed.clone(ctx.allocator) catch return false;
    _ = ctx.pushWake(msg);
    return true;
}

fn workerAsk(raw: ?*anyopaque, req: permissions.Prompt) permissions.Answer {
    const ctx: *WorkerCtx = @ptrCast(@alignCast(raw.?));
    if (ctx.cancelled()) return .deny;
    ctx.permissions.arm();
    const borrowed = ui.UiMsg{ .PermissionRequest = .{
        .tool = req.tool,
        .scopes = req.scopes,
    } };
    const owned = borrowed.clone(ctx.allocator) catch return .deny;
    if (!ctx.pushWake(owned)) return .deny;
    const answer = ctx.permissions.wait() orelse return .deny;
    if (ctx.cancelled()) return .deny;
    return answer;
}

fn deliverUnread(ctx: *WorkerCtx, control: *agent.TurnControl) void {
    const unread = control.takeUnread() catch return;
    defer {
        for (unread) |entry| ctx.allocator.free(entry.text);
        if (unread.len > 0) ctx.allocator.free(unread);
    }
    for (unread) |entry| {
        ctx.pushClonedWake(.{ .BackgroundTaskResult = .{
            .id = "",
            .description = "",
            .message = entry.text,
            .is_error = false,
            .cancelled = false,
            .user_stopped = false,
            .deliver = true,
        } });
    }
}

fn workerMain(ctx: *WorkerCtx) void {
    while (true) {
        if (ctx.cancelled()) break;
        const req = ctx.channel.recvBlocking(ctx.io) orelse break;
        defer req.deinit(ctx.allocator);
        if (ctx.cancelled()) break;
        var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var control = agent.TurnControl.init(ctx.allocator, ctx.io);
        defer control.deinit();
        const cb = agent.EventCallback{ .ctx = ctx, .call = workerEvent, .permission = .{ .ctx = ctx, .ask = workerAsk }, .control = &control };
        if (req.compact) {
            ctx.registry.setPlanPath(null);
            switch (agent.compact(
                arena,
                ctx.registry,
                ctx.cfg,
                ctx.system_prompt,
                req.messages,
                req.gauge,
                cb,
            )) {
                .ok => |outcome| {
                    if (ctx.cancelled()) break;
                    ctx.pushClonedWake(.{ .Compacted = .{
                        .messages = outcome.messages,
                        .usage = outcome.usage,
                        .gauge = outcome.gauge,
                    } });
                },
                .err => |err| {
                    if (!ctx.cancelled() and !isCancelled(err)) {
                        const message = agent.describe(arena, err) catch "unknown error";
                        ctx.pushClonedWake(.{ .CompactFailed = .{ .message = message } });
                    }
                },
            }
        } else {
            if (ctx.turn_slot) |slot| slot.set(&control);
            defer if (ctx.turn_slot) |slot| slot.set(null);
            const active_system = if (req.plan_path) |p| blk: {
                break :blk plan.withPrompt(arena, ctx.system_prompt, p) catch {
                    ctx.pushClonedWake(.{ .Failed = .{ .message = "out of memory" } });
                    continue;
                };
            } else ctx.system_prompt;
            ctx.registry.setPlanPath(req.plan_path);
            defer ctx.registry.setPlanPath(null);
            switch (agent.runTurn(
                arena,
                ctx.io,
                ctx.registry,
                ctx.cfg,
                active_system,
                req.messages,
                req.gauge,
                cb,
            )) {
                .ok => |outcome| {
                    if (ctx.cancelled()) break;
                    if (outcome.limit_reached) |limit| {
                        if (agent.limitNotice(arena, limit)) |notice| {
                            ctx.pushClonedWake(.{ .Notice = .{ .text = notice } });
                        } else |_| {}
                    }
                    ctx.pushClonedWake(.{ .Done = .{
                        .messages = outcome.messages,
                        .usage = outcome.usage,
                        .gauge = outcome.gauge,
                    } });
                    deliverUnread(ctx, &control);
                },
                .err => |err| {
                    if (!ctx.cancelled() and !isCancelled(err)) {
                        const message = agent.describe(arena, err) catch "unknown error";
                        ctx.pushClonedWake(.{ .Failed = .{ .message = message } });
                    }
                    if (!ctx.cancelled()) deliverUnread(ctx, &control);
                },
            }
        }
    }
}

/// Run the full-screen chat UI with a background worker. `allocator` is used
/// for the UI state, queues, and worker allocations, so it must be
/// thread-safe when called from a real terminal.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    registry: *tool.Registry,
    cfg: config.ResolvedConfig,
    system_prompt: []const u8,
    state_dir: []const u8,
    initial_mode: plan.Mode,
    task_runtime: tasks.Runtime,
) !void {
    var state = ui.UiState.newWithPlan(allocator, cfg.model_spec, .{
        .io = io,
        .state_dir = state_dir,
        .initial_mode = initial_mode,
    });
    defer state.deinit();

    var channel = ChatChannel.init(allocator, io);
    defer channel.deinit();
    var ui_queue = UiQueue.init(allocator, io);
    defer ui_queue.deinit();
    var permission_channel = PermissionChannel.init(io);
    permission_channel.allocator = allocator;
    defer permission_channel.deinit();

    var turn_slot = ActiveTurnSlot.init(io);
    var tty_live = true;
    var vx_live = true;
    var loop_live = true;
    var resize_live = true;
    var ticker_live = true;
    var worker_live = true;

    var tty_buffer: [8192]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buffer);
    errdefer if (tty_live) {
        tty_live = false;
        tty.deinit();
    };

    var vx = try vaxis.init(io, allocator, env_map, .{});
    errdefer if (vx_live) {
        vx_live = false;
        vx.deinit(allocator, tty.writer());
    };

    var loop = tui.Loop.init(io, &tty, &vx);
    try loop.start();
    errdefer if (loop_live) {
        loop_live = false;
        loop.stop();
    };

    try vx.enterAltScreen(tty.writer());
    vx.setPasteAllocator(allocator);
    try vx.setBracketedPaste(tty.writer(), true);
    try vx.setMouseMode(tty.writer(), true);
    try vx.setTitle(tty.writer(), "haha");
    try loop.installResizeHandler();
    errdefer if (resize_live) {
        resize_live = false;
        loop.uninstallResizeHandler();
    };
    try vx.queryTerminal(tty.writer(), std.Io.Duration.fromSeconds(1));

    const theme = tui.Theme.dark(colorDepthFor(env_map, &vx));

    var wake_ctx = WakeLoopCtx{ .loop = &loop };
    const waker = tui.Waker{ .ctx = @ptrCast(&wake_ctx), .func = WakeLoopCtx.wake };

    state.permissions = registry.permissions;
    var tui_sink = TuiSink{
        .allocator = allocator,
        .io = io,
        .queue = &ui_queue,
        .permission_channel = &permission_channel,
        .wake = waker,
    };
    const task_chat_id = try checkpoint.workspaceChatId(allocator, task_runtime.cwd);
    defer allocator.free(task_chat_id);
    const task_manager = tasks.TaskManager.init(allocator, io, task_runtime, task_chat_id, tui_sink.sink()) catch |err| return err;
    defer task_manager.deinit();
    defer {
        registry.setSubagentBridge(null);
        state.setTaskManager(null);
    }
    registry.setSubagentBridge(task_manager.bridge());
    registry.setSubagentOptions(cfg.subagents);
    applySubagentLive(&state, cfg.subagents);
    state.setTaskManager(task_manager);
    state.refreshHint();
    state.background_inject_ctx = @ptrCast(&turn_slot);
    state.background_inject_fn = ActiveTurnSlot.injectCb;
    state.send_request_ctx = @ptrCast(&channel);
    state.send_request_fn = sendChatRequestCb;

    var ctx = WorkerCtx{
        .allocator = allocator,
        .io = io,
        .registry = registry,
        .cfg = cfg,
        .system_prompt = system_prompt,
        .channel = &channel,
        .permissions = &permission_channel,
        .ui_queue = &ui_queue,
        .wake = waker,
        .turn_slot = &turn_slot,
    };

    var tick_stop = std.atomic.Value(bool).init(false);
    var ticker_ctx = Ticker{ .io = io, .loop = &loop, .stop = &tick_stop };
    const ticker = try std.Thread.spawn(.{}, Ticker.run, .{&ticker_ctx});
    errdefer if (ticker_live) {
        ticker_live = false;
        tick_stop.store(true, .release);
        ticker.join();
    };

    const worker = try std.Thread.spawn(.{}, workerMain, .{&ctx});
    errdefer if (worker_live) {
        worker_live = false;
        ctx.stop.store(true, .release);
        permission_channel.close();
        channel.close(io);
        waker.wake();
        ctx.registry.interrupt();
        task_manager.shutdown();
        worker.join();
    };

    defer {
        if (ticker_live) {
            ticker_live = false;
            tick_stop.store(true, .release);
            ticker.join();
        }
        if (resize_live) {
            resize_live = false;
            loop.uninstallResizeHandler();
        }
        if (loop_live) {
            loop_live = false;
            loop.stop();
        }
        if (vx_live) {
            vx_live = false;
            vx.deinit(allocator, tty.writer());
        }
        if (tty_live) {
            tty_live = false;
            tty.deinit();
        }
        if (worker_live) {
            worker_live = false;
            ctx.stop.store(true, .release);
            turn_slot.cancel();
            permission_channel.close();
            channel.close(io);
            waker.wake();
            ctx.registry.interrupt();
            task_manager.shutdown();
            worker.join();
        }
    }

    var running = true;
    while (running) {
        const ev = loop.nextEvent() catch |err| switch (err) {
            error.Closed, error.EndOfStream => break,
            else => return err,
        };
        switch (ev) {
            .winsize => |ws| {
                try vx.resize(allocator, tty.writer(), ws);
                try renderFrame(&state, &vx, tty.writer(), theme, io);
            },
            .wake => {
                const d = drainUiQueue(&state, &ui_queue, allocator);
                if (d.quit) {
                    running = false;
                    break;
                }
                try renderFrame(&state, &vx, tty.writer(), theme, io);
            },
            .paste => |text| {
                defer allocator.free(text);
                const act = gateQuit(&state, handleEventWithPermission(&state, ev, &channel, &permission_channel));
                if (act == .Quit) {
                    turn_slot.cancel();
                    running = false;
                    break;
                }
                try renderFrame(&state, &vx, tty.writer(), theme, io);
            },
            .key_press, .mouse => {
                const act = gateQuit(&state, handleEventWithPermission(&state, ev, &channel, &permission_channel));
                if (act == .Quit) {
                    turn_slot.cancel();
                    running = false;
                    break;
                }
                try renderFrame(&state, &vx, tty.writer(), theme, io);
            },
            .tick => {
                const d = drainUiQueue(&state, &ui_queue, allocator);
                if (d.quit) {
                    turn_slot.cancel();
                    running = false;
                    break;
                }
                if (d.changed or state.busy or state.hasRunningTasks()) try renderFrame(&state, &vx, tty.writer(), theme, io);
            },
        }
    }
}

// ============================================================================
// Tests (ported one-for-one from Blood)
// ============================================================================

fn keyEvent(code: u21, mods: vaxis.Key.Modifiers) tui.Event {
    return .{ .key_press = .{ .codepoint = code, .mods = mods } };
}

fn mouseEvent(ty: vaxis.Mouse.Type, button: vaxis.Mouse.Button, row: i16) tui.Event {
    return .{ .mouse = .{ .col = 2, .row = row, .button = button, .mods = .{}, .type = ty } };
}

fn appendHistory(s: *ui.UiState, message: provider.Message) !void {
    try s.session.history.append(s.session.allocator, try message.clone(s.session.allocator));
}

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

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}

test "chat ui submit queues a provider request and locks prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = ui.UiState.new(a, "test/test-model");
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    try s.prompt.input.setText("hello");
    const act = handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch);
    try std.testing.expectEqual(tui.Action.Redraw, act);
    try std.testing.expect(s.busy and s.prompt.locked);
    try std.testing.expect(s.entries.items[0].kind == .User);
    try std.testing.expect(s.entries.items[1].kind == .Thinking);
    const req = ch.tryRecv() orelse return error.TestUnexpectedResult;
    try std.testing.expect(!req.compact);
    try std.testing.expectEqual(@as(usize, 1), req.messages.len);
    try std.testing.expectEqualStrings("hello", req.messages[0].content);
    try std.testing.expectEqual(s.session.gauge.appended, req.gauge.appended);
    try std.testing.expect(!context.Gauge.empty(req.gauge));
}

test "chat ui slash commands handle usage clear and quit without a request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = ui.UiState.new(a, "test/test-model");
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();

    try s.prompt.input.setText("/usage");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try expectContains(s.entries.items[s.entries.items.len - 1].text, "input: 0, output: 0");

    try s.prompt.input.setText("/clear");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try std.testing.expectEqual(@as(usize, 1), s.entries.items.len);
    try expectContains(s.entries.items[0].text, "Conversation history cleared");

    try std.testing.expect(ch.tryRecv() == null);

    try s.prompt.input.setText("/exit");
    try std.testing.expectEqual(tui.Action.Quit, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try std.testing.expect(s.quit);
}

test "chat ui page keys scroll the transcript and ctrl-c quits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = ui.UiState.new(a, "test/test-model");
    for (0..20) |i| {
        const row = try std.fmt.allocPrint(a, "row {d}", .{i});
        _ = s.pushEntry(.System, row);
    }
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    var app = tui.TestApp(ui.UiMsg).new(a, 40, 12);
    defer app.deinit();
    try app.drawWith(&s, ui.draw);
    try std.testing.expect(s.follow_tail);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.page_up, .{}), &ch));
    try std.testing.expect(!s.follow_tail);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.page_down, .{}), &ch));
    try std.testing.expect(s.follow_tail);
    try std.testing.expectEqual(tui.Action.Quit, handleEvent(&s, keyEvent('c', .{ .ctrl = true }), &ch));
    try std.testing.expect(s.quit);
}

test "chat ui mouse click toggles blocks and wheel over blocks scrolls transcript" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = ui.UiState.new(a, "test/test-model");
    _ = s.startTurn("run");
    _ = ui.onMsg(&s, .{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "cat" } });
    _ = ui.onMsg(&s, .{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "a1\na2\na3\na4\na5\na6\nExit code: 0",
        .output = "a1\na2\na3\na4\na5\na6",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    var app = tui.TestApp(ui.UiMsg).new(a, 60, 20);
    defer app.deinit();
    try app.drawWith(&s, ui.draw);
    try std.testing.expect(app.contains("bash> cat"));
    try std.testing.expect(!app.contains("a4"));
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, mouseEvent(.press, .left, 2), &ch));
    try std.testing.expect(s.entries.items[1].expanded);
    try app.drawWith(&s, ui.draw);
    try std.testing.expect(app.contains("a6"));
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, mouseEvent(.press, .left, 2), &ch));
    try std.testing.expect(!s.entries.items[1].expanded);
    try app.drawWith(&s, ui.draw);
    try std.testing.expect(!app.contains("a4"));
    for (0..20) |i| {
        const row = try std.fmt.allocPrint(a, "row {d}", .{i});
        _ = s.pushEntry(.System, row);
    }
    try app.drawWith(&s, ui.draw);
    s.scrollBy(-1000);
    try app.drawWith(&s, ui.draw);
    var block_row: ?u64 = null;
    for (s.lines.items, 0..) |line, li| {
        if (line.kind == .ToolHeader) {
            block_row = @as(u64, @intCast(li)) - s.scroll;
            break;
        }
    }
    const over_block = block_row orelse return error.TestUnexpectedResult;
    try std.testing.expect(over_block < @as(u64, s.view_h));
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, mouseEvent(.press, .wheel_down, @intCast(over_block)), &ch));
    try std.testing.expectEqual(@as(u64, 3), s.scroll);
    try std.testing.expect(!s.entries.items[1].expanded);
    try app.drawWith(&s, ui.draw);
    try std.testing.expect(app.contains("1-3 of 6 · click expands"));
    try std.testing.expect(app.contains("a1") and app.contains("a3"));
    try std.testing.expect(!app.contains("a4"));
}

test "chat ui wheel scrolls transcript by three rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = ui.UiState.new(a, "test/test-model");
    _ = s.startTurn("run");
    _ = ui.onMsg(&s, .{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "pwd" } });
    _ = ui.onMsg(&s, .{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "/tmp\nExit code: 0",
        .output = "/tmp",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    for (0..20) |i| {
        const row = try std.fmt.allocPrint(a, "row {d}", .{i});
        _ = s.pushEntry(.System, row);
    }
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    var app = tui.TestApp(ui.UiMsg).new(a, 60, 12);
    defer app.deinit();
    try app.drawWith(&s, ui.draw);
    s.scrollBy(-1000);
    try app.drawWith(&s, ui.draw);
    try std.testing.expectEqual(@as(u64, 0), s.scroll);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, mouseEvent(.press, .wheel_down, 2), &ch));
    try std.testing.expectEqual(@as(u64, 3), s.scroll);
    s.scrollBy(-1000);
    try std.testing.expectEqual(@as(u64, 0), s.scroll);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, mouseEvent(.press, .wheel_down, 0), &ch));
    try std.testing.expectEqual(@as(u64, 3), s.scroll);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, mouseEvent(.press, .wheel_up, 0), &ch));
    try std.testing.expectEqual(@as(u64, 0), s.scroll);
}

test "chat ui Tab and Ctrl+O drive focused blocks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = ui.UiState.new(a, "test/test-model");
    _ = s.startTurn("run");
    _ = ui.onMsg(&s, .{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "one" } });
    _ = ui.onMsg(&s, .{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "a1\na2\na3\na4\na5\nExit code: 0",
        .output = "a1\na2\na3\na4\na5",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    _ = ui.onMsg(&s, .{ .ToolCall = .{ .id = "c2", .name = "bash", .summary = "two" } });
    _ = ui.onMsg(&s, .{ .ToolResult = .{
        .id = "c2",
        .name = "bash",
        .text = "b1\nb2\nb3\nb4\nb5\nExit code: 0",
        .output = "b1\nb2\nb3\nb4\nb5",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    try s.prompt.input.setText("draft");
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    var app = tui.TestApp(ui.UiMsg).new(a, 60, 20);
    defer app.deinit();
    try app.drawWith(&s, ui.draw);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.tab, .{}), &ch));
    try std.testing.expect(s.focused_block != null and s.focused_block.? == 1);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.tab, .{}), &ch));
    try std.testing.expect(s.focused_block != null and s.focused_block.? == 2);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.tab, .{ .shift = true }), &ch));
    try std.testing.expect(s.focused_block != null and s.focused_block.? == 1);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent('o', .{ .ctrl = true }), &ch));
    try std.testing.expect(s.entries.items[1].expanded);
    try app.drawWith(&s, ui.draw);
    try std.testing.expect(app.contains("a5"));
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent('o', .{ .ctrl = true }), &ch));
    try std.testing.expect(!s.entries.items[1].expanded);
    try std.testing.expectEqualStrings("draft", s.prompt.input.text());
}

const StreamCtx = struct {
    s: *ui.UiState,
    switched: bool = false,
    final_body: []const u8,

    fn call(raw: ?*anyopaque, ev: agent.Event) bool {
        const self: *StreamCtx = @ptrCast(@alignCast(raw.?));
        switch (ev) {
            .ToolResult => {
                if (!self.switched) {
                    http_client.stubClearRoutes();
                    http_client.stubOnPost("/v1/chat/completions", 200, self.final_body);
                    self.switched = true;
                }
            },
            else => {},
        }
        const msg = eventMsg(ev);
        _ = ui.onMsg(self.s, msg);
        return true;
    }
};

fn expectOk(comptime T: type, res: agent.Result(T)) !T {
    return switch (res) {
        .ok => |v| v,
        .err => error.TestUnexpectedResult,
    };
}

test "chat ui end to end streams reasoning and tool events into blocks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try testRegistry(a);
    defer registry.deinit();
    http_client.stubReset(4);

    const tool_body =
        \\data: {"choices":[{"delta":{"reasoning_content":"considering files"}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"checking"}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"reasoning_content":"finishing"}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"Done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var s = ui.UiState.new(a, "test/test-model");
    _ = s.startTurn("run");
    const messages = [_]provider.Message{.{ .role = "user", .content = "run" }};
    const system_prompt = "test system prompt";
    var ctx = StreamCtx{ .s = &s, .final_body = final_body };
    const outcome = try expectOk(agent.Outcome, agent.runTurn(
        a,
        std.testing.io,
        registry,
        testConfig(),
        system_prompt,
        &messages,
        context.Gauge.new(),
        .{ .ctx = &ctx, .call = StreamCtx.call },
    ));
    try std.testing.expectEqual(@as(usize, 4), outcome.messages.len);
    try std.testing.expectEqualStrings("Done", outcome.messages[3].content);
    const sent = http_client.stubRequests();
    try std.testing.expect(sent.len >= 1);
    const first_body = requestBody(sent[0]);
    try expectContains(first_body, "\"role\":\"system\"");
    try expectContains(first_body, system_prompt);
    var app = tui.TestApp(ui.UiMsg).new(a, 60, 30);
    defer app.deinit();
    try app.drawWith(&s, ui.draw);
    try std.testing.expect(app.contains("thinking>"));
    try std.testing.expect(app.contains("considering files"));
    try std.testing.expect(app.contains("checking"));
    try std.testing.expect(app.contains("bash> printf out"));
    try std.testing.expect(app.contains("out"));
    try std.testing.expect(app.contains("(Exit code: 0)"));
    try std.testing.expect(app.contains("finishing"));
    try std.testing.expect(app.contains("Done"));
}

test "chat ui slash compact sends a compact request without a user turn" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = ui.UiState.new(a, "test/test-model");
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    try appendHistory(&s, .{ .role = "user", .content = "hi" });
    try appendHistory(&s, .{ .role = "assistant", .content = "ok" });
    s.session.gauge = .{ .measured = 100, .appended = 0 };
    const entries_before = s.entries.items.len;
    try s.prompt.input.setText("/compact");
    const act = handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch);
    try std.testing.expectEqual(tui.Action.Redraw, act);
    try std.testing.expect(s.busy and s.prompt.locked);
    try std.testing.expectEqual(entries_before, s.entries.items.len);
    const req = ch.tryRecv() orelse return error.TestUnexpectedResult;
    try std.testing.expect(req.compact);
    try std.testing.expectEqual(@as(usize, 2), req.messages.len);
    try std.testing.expectEqualStrings("hi", req.messages[0].content);
    try std.testing.expectEqualStrings("ok", req.messages[1].content);
    try std.testing.expect(req.gauge.measured == 100 and req.gauge.appended == 0);
    const compacted = [_]provider.Message{
        .{ .role = "user", .content = context.SUMMARY_QUESTION },
        .{ .role = "assistant", .content = "summary" },
    };
    try std.testing.expectEqual(tui.Action.Redraw, ui.onMsg(&s, .{ .Compacted = .{
        .messages = &compacted,
        .usage = .{ .input = 9, .output = 4, .cache_read = 1 },
        .gauge = .{ .measured = 40, .appended = 0 },
    } }));
    try std.testing.expect(!s.busy and !s.prompt.locked);
    try std.testing.expectEqual(@as(usize, 2), s.session.history.items.len);
    try std.testing.expectEqualStrings(context.SUMMARY_QUESTION, s.session.history.items[0].content);
    try std.testing.expectEqualStrings("summary", s.session.history.items[1].content);
    try std.testing.expectEqual(@as(u64, 9), s.session.usage.input);
    try std.testing.expectEqual(@as(u64, 4), s.session.usage.output);
    try std.testing.expectEqual(@as(u64, 1), s.session.usage.cache_read);
    try std.testing.expect(s.session.gauge.measured == 40 and s.session.gauge.appended == 0);
    try std.testing.expectEqual(entries_before, s.entries.items.len);
}

test "chat ui slash compact with empty history reports and sends nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = ui.UiState.new(a, "test/test-model");
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    try s.prompt.input.setText("/compact");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try std.testing.expect(!s.busy and !s.prompt.locked);
    try std.testing.expectEqual(@as(usize, 1), s.entries.items.len);
    try std.testing.expect(s.entries.items[0].kind == .System);
    try expectContains(s.entries.items[0].text, "nothing to compact");
    try std.testing.expect(ch.tryRecv() == null);
}

test "chat ui event_msg maps compaction events" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    switch (eventMsg(.{ .CompactionStarted = .{ .before_tokens = 100, .context_window = 8192 } })) {
        .CompactionStarted => |m| {
            try std.testing.expect(m.before_tokens == 100 and m.context_window == 8192);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (eventMsg(.{ .CompactionDone = .{
        .before_tokens = 100,
        .after_tokens = 25,
        .context_window = 8192,
        .summary = "short summary",
    } })) {
        .CompactionDone => |m| {
            try std.testing.expect(m.before_tokens == 100 and m.after_tokens == 25 and m.context_window == 8192);
            try std.testing.expectEqualStrings("short summary", m.summary);
        },
        else => return error.TestUnexpectedResult,
    }
    var s = ui.UiState.new(a, "test/test-model");
    _ = ui.onMsg(&s, eventMsg(.{ .CompactionStarted = .{ .before_tokens = 100, .context_window = 8192 } }));
    _ = ui.onMsg(&s, eventMsg(.{ .CompactionDone = .{
        .before_tokens = 100,
        .after_tokens = 25,
        .context_window = 8192,
        .summary = "short summary",
    } }));
    try std.testing.expectEqual(@as(usize, 2), s.entries.items.len);
    try std.testing.expectEqualStrings("compacting context: 100 / 8192 tokens", s.entries.items[0].text);
    try std.testing.expectEqualStrings("compacted context: 100 -> 25 tokens", s.entries.items[1].text);
}

const CompactCtx = struct {
    s: *ui.UiState,

    fn call(raw: ?*anyopaque, ev: agent.Event) bool {
        const self: *CompactCtx = @ptrCast(@alignCast(raw.?));
        const msg = eventMsg(ev);
        _ = ui.onMsg(self.s, msg);
        return true;
    }
};

test "chat ui end to end compact streams notices and rebuilds session" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const registry = try testRegistry(a);
    defer registry.deinit();
    http_client.stubReset(4);

    const summary_body =
        \\data: {"choices":[{"delta":{"content":"Summary"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":20}}}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, summary_body);
    var s = ui.UiState.new(a, "test/test-model");
    try appendHistory(&s, .{ .role = "user", .content = "first topic" });
    try appendHistory(&s, .{ .role = "assistant", .content = "did work" });
    s.session.gauge = .{ .measured = 123, .appended = 45 };
    _ = s.startCompact();
    const system_prompt = "test system prompt";
    const compact_messages = try a.dupe(provider.Message, s.session.history.items);
    const compact_gauge = s.session.gauge;
    var ctx = CompactCtx{ .s = &s };
    const outcome = try expectOk(agent.Outcome, agent.compact(
        a,
        registry,
        testConfig(),
        system_prompt,
        compact_messages,
        compact_gauge,
        .{ .ctx = &ctx, .call = CompactCtx.call },
    ));
    try std.testing.expectEqual(@as(usize, 2), outcome.messages.len);
    try std.testing.expectEqualStrings(context.SUMMARY_QUESTION, outcome.messages[0].content);
    try std.testing.expectEqualStrings("Summary", outcome.messages[1].content);
    try std.testing.expectEqual(tui.Action.Redraw, ui.onMsg(&s, .{ .Compacted = .{
        .messages = outcome.messages,
        .usage = outcome.usage,
        .gauge = outcome.gauge,
    } }));
    try std.testing.expect(!s.busy and !s.prompt.locked);
    try std.testing.expectEqual(@as(usize, 2), s.session.history.items.len);
    try std.testing.expectEqualStrings(context.SUMMARY_QUESTION, s.session.history.items[0].content);
    try std.testing.expectEqualStrings("Summary", s.session.history.items[1].content);
    var has_started = false;
    var has_done = false;
    for (s.entries.items) |entry| {
        if (std.mem.indexOf(u8, entry.text, "compacting context: 168 / 131072 tokens") != null) {
            has_started = true;
        }
        if (std.mem.indexOf(u8, entry.text, "compacted context: 168 -> ") != null) {
            has_done = true;
        }
    }
    try std.testing.expect(has_started and has_done);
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

test "chat ui msg clone and deinit own every variant allocation" {
    const a = std.testing.allocator;
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "hi" },
        .{
            .role = "assistant",
            .content = "ok",
            .tool_calls = &.{.{ .id = "c1", .kind = "function", .function = .{ .name = "bash", .arguments = "{}" } }},
            .tool_call_id = "call-1",
        },
    };
    const samples = [_]ui.UiMsg{
        .{ .ThinkingDelta = .{ .text = "think" } },
        .{ .Delta = .{ .text = "delta" } },
        .{ .ToolPending = .{ .id = "c1", .name = "bash" } },
        .{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "ls" } },
        .{ .ToolResult = .{
            .id = "c1",
            .name = "bash",
            .text = "out",
            .output = "out",
            .annotation = "Exit code: 0",
            .is_error = false,
        } },
        .AssistantStart,
        .{ .Notice = .{ .text = "notice" } },
        .{ .Done = .{
            .messages = messages[0..],
            .usage = .{ .input = 1, .output = 2, .cache_read = 3 },
            .gauge = .{ .measured = 4, .appended = 5 },
        } },
        .{ .Failed = .{ .message = "failed" } },
        .{ .Compacted = .{
            .messages = messages[0..],
            .usage = null,
            .gauge = .{},
        } },
        .{ .CompactFailed = .{ .message = "compact failed" } },
        .{ .CompactionStarted = .{ .before_tokens = 10, .context_window = 100 } },
        .{ .CompactionDone = .{
            .before_tokens = 10,
            .after_tokens = 5,
            .context_window = 100,
            .summary = "short",
        } },
    };
    for (samples) |sample| {
        const cloned = try sample.clone(a);
        cloned.deinit(a);
    }
}

test "chat ui channels free queued requests and messages on deinit" {
    const a = std.testing.allocator;
    var state = ui.UiState.new(a, "test/test-model");
    defer state.deinit();
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();

    const req = state.startTurn("queued");
    try ch.send(req);
    try std.testing.expectEqual(@as(usize, 1), ch.queue.items.len);

    var q = UiQueue.init(a, std.testing.io);
    defer q.deinit();
    const borrowed_notice = ui.UiMsg{ .Notice = .{ .text = "queued notice" } };
    try q.send(try borrowed_notice.clone(a));
    const messages = [_]provider.Message{.{ .role = "user", .content = "queued message" }};
    const borrowed_done = ui.UiMsg{ .Done = .{
        .messages = messages[0..],
        .usage = null,
        .gauge = .{},
    } };
    try q.send(try borrowed_done.clone(a));
    try std.testing.expectEqual(@as(usize, 2), q.queue.items.len);
}

test "chat ui worker handles a request and releases all allocations" {
    const a = std.testing.allocator;
    var registry_arena = std.heap.ArenaAllocator.init(a);
    defer registry_arena.deinit();
    const registry = try testRegistry(registry_arena.allocator());
    defer registry.deinit();
    http_client.stubReset(4);
    const body =
        \\data: {"choices":[{"delta":{"content":"Hello"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);

    var channel = ChatChannel.init(a, std.testing.io);
    defer channel.deinit();
    var ui_queue = UiQueue.init(a, std.testing.io);
    defer ui_queue.deinit();
    const CountingWaker = struct {
        calls: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        fn wake(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.calls.fetchAdd(1, .monotonic);
        }
    };
    var wake_ctx = CountingWaker{};
    const waker = tui.Waker{ .ctx = @ptrCast(&wake_ctx), .func = CountingWaker.wake };

    var state = ui.UiState.new(a, "test/test-model");
    defer state.deinit();
    const req = state.startTurn("hi");
    try channel.send(req);
    channel.close(std.testing.io);

    var permission_channel = PermissionChannel.init(std.testing.io);
    defer permission_channel.deinit();
    var ctx = WorkerCtx{
        .allocator = a,
        .io = std.testing.io,
        .registry = registry,
        .cfg = testConfig(),
        .system_prompt = "test system prompt",
        .channel = &channel,
        .permissions = &permission_channel,
        .ui_queue = &ui_queue,
        .wake = waker,
    };
    const worker = try std.Thread.spawn(.{}, workerMain, .{&ctx});
    worker.join();
    try std.testing.expect(wake_ctx.calls.load(.acquire) > 0);

    var saw_done = false;
    while (ui_queue.tryRecv()) |msg| {
        var owned = msg;
        if (owned == .Done) saw_done = true;
        _ = ui.onMsg(&state, owned);
        owned.deinit(a);
    }
    try std.testing.expect(saw_done);
    try std.testing.expect(!state.busy);
    try std.testing.expectEqual(@as(usize, 2), state.session.history.items.len);
    try std.testing.expectEqualStrings("Hello", state.session.history.items[1].content);
}

test "chat ui failed parent turn still delivers an injected background completion" {
    const a = std.testing.allocator;
    var registry_arena = std.heap.ArenaAllocator.init(a);
    defer registry_arena.deinit();
    const registry = try testRegistry(registry_arena.allocator());
    defer registry.deinit();
    http_client.stubReset(4);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"sleep 1\"}"}}]}}]}
        \\
        \\data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const failure_body =
        \\data: {"error":{"code":503,"message":"boom"}}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const reply_body =
        \\data: {"choices":[{"delta":{"content":"Acknowledged background result"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ tool_body, failure_body, reply_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);

    var channel = ChatChannel.init(a, std.testing.io);
    defer channel.deinit();
    var ui_queue = UiQueue.init(a, std.testing.io);
    defer ui_queue.deinit();
    const NoopWaker = struct {
        fn wake(_: *anyopaque) void {}
    };
    var wake_ctx: u8 = 0;
    const waker = tui.Waker{ .ctx = @ptrCast(&wake_ctx), .func = NoopWaker.wake };

    var state = ui.UiState.new(a, "test/test-model");
    defer state.deinit();
    var turn_slot = ActiveTurnSlot.init(std.testing.io);
    state.background_inject_ctx = @ptrCast(&turn_slot);
    state.background_inject_fn = ActiveTurnSlot.injectCb;
    state.send_request_ctx = @ptrCast(&channel);
    state.send_request_fn = sendChatRequestCb;

    var permission_channel = PermissionChannel.init(std.testing.io);
    defer permission_channel.deinit();
    var ctx = WorkerCtx{
        .allocator = a,
        .io = std.testing.io,
        .registry = registry,
        .cfg = testConfig(),
        .system_prompt = "test system prompt",
        .channel = &channel,
        .permissions = &permission_channel,
        .ui_queue = &ui_queue,
        .wake = waker,
        .turn_slot = &turn_slot,
    };
    const parent = state.startTurn("parent question");
    try channel.send(parent);
    const worker = try std.Thread.spawn(.{}, workerMain, .{&ctx});
    defer {
        channel.close(std.testing.io);
        worker.join();
    }

    // Wait for the parent turn to reach the provider, then inject the
    // background completion through the UI path production uses.
    var attempts: usize = 0;
    while (http_client.stubRequestCount() < 1 and attempts < 500) : (attempts += 1) {
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(http_client.stubRequestCount() >= 1);
    const completion = "Background task t-1 (bg) finished:\nanswer";
    _ = ui.onMsg(&state, .{ .BackgroundTaskResult = .{
        .id = "t-1",
        .description = "bg",
        .message = completion,
        .is_error = false,
        .cancelled = false,
        .user_stopped = false,
        .deliver = true,
    } });
    try std.testing.expect(state.busy);
    try expectContains(state.entries.items[state.entries.items.len - 1].text, "Background task t-1 (bg) finished");

    // The parent turn fails; onFailed drops that notice, and the requeued
    // completion arrives right after as a fresh background turn.
    var saw_failed = false;
    var saw_requeued = false;
    attempts = 0;
    while (attempts < 1000) : (attempts += 1) {
        while (ui_queue.tryRecv()) |msg| {
            var owned = msg;
            switch (owned) {
                .Failed => saw_failed = true,
                .BackgroundTaskResult => |m| {
                    if (std.mem.indexOf(u8, m.message, "Background task t-1 (bg) finished") != null) {
                        saw_requeued = true;
                    }
                },
                else => {},
            }
            _ = ui.onMsg(&state, owned);
            owned.deinit(a);
        }
        if (saw_failed and saw_requeued) break;
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(saw_failed);
    try std.testing.expect(saw_requeued);
    try std.testing.expect(state.busy);
    var completion_entries: usize = 0;
    var notices: usize = 0;
    for (state.entries.items) |entry| {
        if (entry.kind == .User and std.mem.eql(u8, entry.text, completion)) completion_entries += 1;
        if (entry.kind == .System and std.mem.indexOf(u8, entry.text, "Background task t-1 (bg) finished") != null) {
            notices += 1;
        }
    }
    // The dropped notice is harmless: the completion starts its own turn.
    try std.testing.expectEqual(@as(usize, 0), notices);
    try std.testing.expectEqual(@as(usize, 1), completion_entries);

    var saw_done = false;
    attempts = 0;
    while (attempts < 1000 and !saw_done) : (attempts += 1) {
        while (ui_queue.tryRecv()) |msg| {
            var owned = msg;
            if (owned == .Done) saw_done = true;
            _ = ui.onMsg(&state, owned);
            owned.deinit(a);
        }
        if (!saw_done) std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(saw_done);
    try std.testing.expect(!state.busy);
    const history = state.session.history.items;
    try std.testing.expect(history.len >= 2);
    try std.testing.expectEqualStrings("user", history[history.len - 2].role);
    try std.testing.expectEqualStrings(completion, history[history.len - 2].content);
    try std.testing.expectEqualStrings("assistant", history[history.len - 1].role);
    try std.testing.expectEqualStrings("Acknowledged background result", history[history.len - 1].content);
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 3), sent.len);
    try expectContains(requestBody(sent[1]), "Background task t-1 (bg) finished");
    try expectContains(requestBody(sent[2]), "Background task t-1 (bg) finished");
    try std.testing.expect(std.mem.indexOf(u8, requestBody(sent[2]), "parent question") == null);
}

test "chat ui drain processes queued done without a wake" {
    const a = std.testing.allocator;
    var state = ui.UiState.new(a, "test/test-model");
    defer state.deinit();
    const req = state.startTurn("hi");
    req.deinit(a);
    try std.testing.expect(state.busy);
    try std.testing.expect(state.prompt.locked);

    var q = UiQueue.init(a, std.testing.io);
    defer q.deinit();
    const messages = [_]provider.Message{.{ .role = "user", .content = "hi" }};
    const borrowed = ui.UiMsg{ .Done = .{
        .messages = messages[0..],
        .usage = null,
        .gauge = .{},
    } };
    try q.send(try borrowed.clone(a));

    const d = drainUiQueue(&state, &q, a);
    try std.testing.expect(d.changed);
    try std.testing.expect(!d.quit);
    try std.testing.expect(!state.busy);
    try std.testing.expect(!state.prompt.locked);

    const d2 = drainUiQueue(&state, &q, a);
    try std.testing.expect(!d2.changed);
    try std.testing.expect(!d2.quit);
}

test "chat ui ctrl-t toggles todos only when the list is non-empty" {
    const a = std.testing.allocator;
    var s = ui.UiState.new(a, "test/test-model");
    defer s.deinit();
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();

    // Empty list: the key passes through without toggling.
    const empty_act = handleEvent(&s, keyEvent('t', .{ .ctrl = true }), &ch);
    try std.testing.expect(empty_act != .Quit);
    try std.testing.expect(!s.todos_hidden);

    const items = [_]todo.Item{
        .{ .content = "a", .status = .pending },
        .{ .content = "b", .status = .completed },
    };
    _ = ui.onMsg(&s, .{ .TodoList = .{ .items = &items } });
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent('t', .{ .ctrl = true }), &ch));
    try std.testing.expect(s.todos_hidden);
    try std.testing.expect(std.mem.startsWith(u8, s.prompt.hint, "todos 1/2 · Ctrl+T · "));
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent('t', .{ .ctrl = true }), &ch));
    try std.testing.expect(!s.todos_hidden);
    try std.testing.expect(std.mem.indexOf(u8, s.prompt.hint, "todos ") == null);
}

test "chat ui event_msg maps TodoList and clones items" {
    const a = std.testing.allocator;
    const items = [_]todo.Item{
        .{ .content = "a", .status = .pending },
        .{ .content = "b", .status = .completed },
    };
    const msg = eventMsg(.{ .TodoList = .{ .items = &items } });
    switch (msg) {
        .TodoList => |m| {
            try std.testing.expectEqual(@as(usize, 2), m.items.len);
            try std.testing.expectEqualStrings("a", m.items[0].content);
            const cloned = try msg.clone(a);
            var owned = cloned;
            owned.deinit(a);
        },
        else => return error.TestUnexpectedResult,
    }
}

fn testPromptRegistry(allocator: std.mem.Allocator) !*tool.Registry {
    const registry = try allocator.create(tool.Registry);
    registry.* = try tool.Registry.init(allocator, std.testing.io, .{});
    return registry;
}

fn pumpUntilPermission(
    s: *ui.UiState,
    queue: *UiQueue,
    allocator: std.mem.Allocator,
) !bool {
    var guard: usize = 0;
    while (guard < 5000) : (guard += 1) {
        while (queue.tryRecv()) |msg| {
            var owned = msg;
            const is_perm = owned == .PermissionRequest;
            _ = ui.onMsg(s, owned);
            owned.deinit(allocator);
            if (is_perm) return true;
        }
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    return false;
}

fn drainAll(
    s: *ui.UiState,
    queue: *UiQueue,
    allocator: std.mem.Allocator,
) bool {
    var saw_done = false;
    while (queue.tryRecv()) |msg| {
        var owned = msg;
        if (owned == .Done) saw_done = true;
        _ = ui.onMsg(s, owned);
        owned.deinit(allocator);
    }
    return saw_done;
}

const PermissionWorkerFixture = struct {
    arena: std.heap.ArenaAllocator,
    registry: *tool.Registry,
    channel: ChatChannel,
    queue: UiQueue,
    perm: PermissionChannel,
    state: ui.UiState,
    ctx: WorkerCtx,
    worker: std.Thread,
    waker_ctx: FixtureWaker = .{},

    fn start(allocator: std.mem.Allocator, cfg: config.ResolvedConfig) !*PermissionWorkerFixture {
        const fixture = try allocator.create(PermissionWorkerFixture);
        errdefer allocator.destroy(fixture);
        fixture.arena = std.heap.ArenaAllocator.init(allocator);
        errdefer fixture.arena.deinit();
        const arena = fixture.arena.allocator();
        fixture.registry = try testPromptRegistry(arena);
        fixture.channel = ChatChannel.init(allocator, std.testing.io);
        fixture.queue = UiQueue.init(allocator, std.testing.io);
        fixture.perm = PermissionChannel.init(std.testing.io);
        fixture.state = ui.UiState.new(allocator, "test/test-model");
        fixture.state.permissions = fixture.registry.permissions;
        fixture.state.refreshHint();
        const waker = tui.Waker{ .ctx = @ptrCast(&fixture.waker_ctx), .func = FixtureWaker.wake };
        fixture.ctx = .{
            .allocator = allocator,
            .io = std.testing.io,
            .registry = fixture.registry,
            .cfg = cfg,
            .system_prompt = "test system prompt",
            .channel = &fixture.channel,
            .permissions = &fixture.perm,
            .ui_queue = &fixture.queue,
            .wake = waker,
        };
        const req = fixture.state.startTurn("run");
        try fixture.channel.send(req);
        fixture.channel.close(std.testing.io);
        fixture.worker = try std.Thread.spawn(.{}, workerMain, .{&fixture.ctx});
        return fixture;
    }

    fn joinAndDrain(self: *PermissionWorkerFixture, allocator: std.mem.Allocator) void {
        self.worker.join();
        _ = drainAll(&self.state, &self.queue, allocator);
    }

    fn deinit(self: *PermissionWorkerFixture, allocator: std.mem.Allocator) void {
        self.perm.deinit();
        self.queue.deinit();
        self.channel.deinit();
        self.state.deinit();
        self.registry.deinit();
        self.arena.deinit();
        allocator.destroy(self);
    }
};

const FixtureWaker = struct {
    calls: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    fn wake(ctx: *anyopaque) void {
        const self: *FixtureWaker = @ptrCast(@alignCast(ctx));
        _ = self.calls.fetchAdd(1, .monotonic);
    }
};

const toolCallBody =
    \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
    \\
    \\data: [DONE]
    \\
;

test "chat ui permission channel arm answer wait close" {
    var channel = PermissionChannel.init(std.testing.io);
    defer channel.deinit();
    channel.arm();
    channel.answer(.deny);
    // arm clears a stale answer.
    channel.arm();

    const Waiter = struct {
        channel: *PermissionChannel,
        result: ?permissions.Answer = null,
        fn run(self: *@This()) void {
            self.result = self.channel.wait();
        }
    };
    var waiter = Waiter{ .channel = &channel };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    channel.answer(.allow_session);
    thread.join();
    try std.testing.expectEqual(permissions.Answer.allow_session, waiter.result.?);

    var closed_waiter = Waiter{ .channel = &channel };
    const thread2 = try std.Thread.spawn(.{}, Waiter.run, .{&closed_waiter});
    channel.close();
    thread2.join();
    try std.testing.expect(closed_waiter.result == null);
    channel.answer(.allow_once);
    try std.testing.expect(channel.wait() == null);
}

test "chat ui permission key routing blocks prompt input" {
    const a = std.testing.allocator;
    var s = ui.UiState.new(a, "test/test-model");
    defer s.deinit();
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    var perm = PermissionChannel.init(std.testing.io);
    defer perm.deinit();
    try s.prompt.input.setText("draft");

    const cases = [_]struct { code: u21, expected: permissions.Answer }{
        .{ .code = 'y', .expected = .allow_once },
        .{ .code = 's', .expected = .allow_session },
        .{ .code = 'a', .expected = .allow_always },
        .{ .code = 'n', .expected = .deny },
        .{ .code = vaxis.Key.escape, .expected = .deny },
    };
    for (cases) |case| {
        _ = ui.onMsg(&s, .{ .PermissionRequest = .{ .tool = "bash", .scopes = &.{ "ls", "pwd" } } });
        try std.testing.expect(s.permissionPending());
        perm.arm();
        // Unknown keys, mouse and paste are swallowed while asking.
        try std.testing.expectEqual(tui.Action.None, handleEventWithPermission(&s, keyEvent('x', .{}), &ch, &perm));
        try std.testing.expectEqual(tui.Action.None, handleEventWithPermission(&s, mouseEvent(.press, .left, 1), &ch, &perm));
        try std.testing.expectEqual(tui.Action.None, handleEventWithPermission(&s, .{ .paste = "pasted" }, &ch, &perm));
        try std.testing.expect(s.permissionPending());
        try std.testing.expectEqualStrings("draft", s.prompt.input.text());

        try std.testing.expectEqual(tui.Action.Redraw, handleEventWithPermission(&s, keyEvent(case.code, .{}), &ch, &perm));
        try std.testing.expect(!s.permissionPending());
        try std.testing.expectEqual(case.expected, perm.wait().?);
        try std.testing.expectEqualStrings("draft", s.prompt.input.text());
    }
    try std.testing.expect(ch.tryRecv() == null);
}

test "chat ui permission ctrl-c denies and quits" {
    const a = std.testing.allocator;
    var s = ui.UiState.new(a, "test/test-model");
    defer s.deinit();
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    var perm = PermissionChannel.init(std.testing.io);
    defer perm.deinit();
    _ = ui.onMsg(&s, .{ .PermissionRequest = .{ .tool = "bash", .scopes = &.{"ls"} } });
    perm.arm();
    try std.testing.expectEqual(tui.Action.Quit, handleEventWithPermission(&s, keyEvent('c', .{ .ctrl = true }), &ch, &perm));
    try std.testing.expect(s.quit);
    try std.testing.expect(!s.permissionPending());
    try std.testing.expectEqual(permissions.Answer.deny, perm.wait().?);
}

test "chat ui permission ctrl-c gates quit while tasks are running" {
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

    const providers = switch (config.parse_providers(a,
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
    var cfg = testConfig();
    cfg.slug = "p";
    cfg.model_id = "m";
    cfg.model_spec = "p/m";
    cfg.providers = providers;
    cfg.subagents = .{};
    const runtime = tasks.fallbackRuntime(cfg, base, registry.permissions);
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"sleep 5\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    const manager = try tasks.TaskManager.init(a, std.testing.io, runtime, "chat-quit-gate", .{});
    defer manager.deinit();
    switch (manager.handleRun(a, "{\"description\":\"running\",\"prompt\":\"work\",\"background\":true}")) {
        .ok => |json| a.free(json),
        .err => return error.TestUnexpectedResult,
    }
    var waited: u64 = 0;
    while (waited < 2000 and manager.activeCount() == 0) : (waited += 5) {
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(manager.activeCount() > 0);

    var s = ui.UiState.new(a, "test/test-model");
    defer s.deinit();
    s.setTaskManager(manager);
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    var perm = PermissionChannel.init(std.testing.io);
    defer perm.deinit();
    perm.arm();
    const scopes = [_][]const u8{"ls"};
    _ = ui.onMsg(&s, .{ .PermissionRequest = .{ .tool = "bash", .scopes = &scopes } });
    try std.testing.expect(s.permissionPending());

    const ctrl_c = keyEvent('c', .{ .ctrl = true });
    try std.testing.expectEqual(tui.Action.Redraw, gateQuit(&s, handleEventWithPermission(&s, ctrl_c, &ch, &perm)));
    try std.testing.expect(s.permissionPending());
    try std.testing.expect(!perm.isCancelled());
    try std.testing.expect(s.quit_armed);
    try std.testing.expect(!s.quit);

    // Answering the permission prompt keeps the task running and clears the
    // armed confirmation; another Ctrl+C asks again before quitting.
    try std.testing.expectEqual(tui.Action.Redraw, gateQuit(&s, handleEventWithPermission(&s, keyEvent('y', .{}), &ch, &perm)));
    try std.testing.expect(!s.permissionPending());
    try std.testing.expectEqual(permissions.Answer.allow_once, perm.wait().?);
    try std.testing.expect(!s.quit_armed);
    try std.testing.expectEqual(tui.Action.Redraw, gateQuit(&s, handleEventWithPermission(&s, ctrl_c, &ch, &perm)));
    try std.testing.expect(s.quit_armed);
    try std.testing.expect(!s.quit);

    try std.testing.expectEqual(tui.Action.Quit, gateQuit(&s, handleEventWithPermission(&s, ctrl_c, &ch, &perm)));
    try std.testing.expect(s.quit);
}

test "chat ui slash yolo and permissions use the manager" {
    const a = std.testing.allocator;
    var manager = try permissions.Manager.init(a, std.testing.io, .{}, "/tmp", null, false);
    defer manager.deinit();
    var s = ui.UiState.new(a, "test/test-model");
    defer s.deinit();
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    s.permissions = &manager;
    s.refreshHint();

    try s.prompt.input.setText("/yolo");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try std.testing.expect(manager.isYolo());
    try std.testing.expect(std.mem.startsWith(u8, s.prompt.hint, "yolo · "));
    try std.testing.expectEqualStrings(
        "yolo mode on (prompts skipped; deny rules still apply)",
        s.entries.items[s.entries.items.len - 1].text,
    );
    try std.testing.expect(ch.tryRecv() == null);

    try s.prompt.input.setText("/yolo");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try std.testing.expect(!manager.isYolo());
    try std.testing.expect(std.mem.indexOf(u8, s.prompt.hint, "yolo") == null);
    try std.testing.expectEqualStrings("yolo mode off", s.entries.items[s.entries.items.len - 1].text);

    try s.prompt.input.setText("/permissions");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    const text = s.entries.items[s.entries.items.len - 1].text;
    try expectContains(text, "permissions: default=prompt yolo=off");
    try expectContains(text, "built-in rules:");
    try std.testing.expect(ch.tryRecv() == null);
}

test "chat ui permission worker parks until y allows and runs the tool" {
    const a = std.testing.allocator;
    http_client.stubReset(4);
    http_client.stubOnPost("/v1/chat/completions", 200, toolCallBody);
    var cfg = testConfig();
    cfg.max_steps = 1;
    const fixture = try PermissionWorkerFixture.start(a, cfg);
    var ch_for_events = ChatChannel.init(a, std.testing.io);
    defer ch_for_events.deinit();

    try std.testing.expect(try pumpUntilPermission(&fixture.state, &fixture.queue, a));
    try std.testing.expect(fixture.state.permissionPending());
    try std.testing.expectEqualStrings("bash", fixture.state.permission.?.tool);
    try std.testing.expectEqual(@as(usize, 1), fixture.state.permission.?.scopes.len);
    try std.testing.expectEqualStrings("printf out", fixture.state.permission.?.scopes[0]);
    try std.testing.expect(fixture.queue.tryRecv() == null);

    try std.testing.expectEqual(
        tui.Action.Redraw,
        handleEventWithPermission(&fixture.state, keyEvent('y', .{}), &ch_for_events, &fixture.perm),
    );
    try std.testing.expect(!fixture.state.permissionPending());
    fixture.joinAndDrain(a);
    try std.testing.expect(!fixture.state.busy);
    try std.testing.expectEqual(@as(usize, 3), fixture.state.session.history.items.len);
    try expectContains(fixture.state.session.history.items[2].content, "out");
    try expectContains(fixture.state.session.history.items[2].content, "Exit code: 0");
    fixture.deinit(a);
}

test "chat ui permission worker unblocks on esc and produces a denied tool result" {
    const a = std.testing.allocator;
    http_client.stubReset(4);
    http_client.stubOnPost("/v1/chat/completions", 200, toolCallBody);
    var cfg = testConfig();
    cfg.max_steps = 1;
    const fixture = try PermissionWorkerFixture.start(a, cfg);
    var ch_for_events = ChatChannel.init(a, std.testing.io);
    defer ch_for_events.deinit();

    try std.testing.expect(try pumpUntilPermission(&fixture.state, &fixture.queue, a));
    try std.testing.expectEqual(
        tui.Action.Redraw,
        handleEventWithPermission(&fixture.state, keyEvent(vaxis.Key.escape, .{}), &ch_for_events, &fixture.perm),
    );
    fixture.joinAndDrain(a);

    var denied = false;
    for (fixture.state.session.history.items) |message| {
        if (std.mem.eql(u8, message.role, "tool") and
            std.mem.indexOf(u8, message.content, "Permission denied for `bash`") != null)
        {
            denied = true;
        }
    }
    try std.testing.expect(denied);
    try std.testing.expect(!fixture.state.busy);
    fixture.deinit(a);
}

test "chat ui permission worker joins cleanly when ctrl-c cancels a pending ask" {
    const a = std.testing.allocator;
    http_client.stubReset(4);
    http_client.stubOnPost("/v1/chat/completions", 200, toolCallBody);
    var cfg = testConfig();
    cfg.max_steps = 1;
    const fixture = try PermissionWorkerFixture.start(a, cfg);
    var ch_for_events = ChatChannel.init(a, std.testing.io);
    defer ch_for_events.deinit();

    try std.testing.expect(try pumpUntilPermission(&fixture.state, &fixture.queue, a));
    try std.testing.expectEqual(
        tui.Action.Quit,
        handleEventWithPermission(&fixture.state, keyEvent('c', .{ .ctrl = true }), &ch_for_events, &fixture.perm),
    );
    try std.testing.expect(fixture.state.quit);
    fixture.joinAndDrain(a);
    try std.testing.expectEqual(@as(usize, 1), fixture.state.session.history.items.len);
    try std.testing.expect(fixture.state.busy);
    fixture.deinit(a);
}

test "chat ui event_msg maps Notice" {
    switch (eventMsg(.{ .Notice = .{ .text = "save failed" } })) {
        .Notice => |m| try std.testing.expectEqualStrings("save failed", m.text),
        else => return error.TestUnexpectedResult,
    }
}

test "chat ui ctrl-p and /plan toggle plan mode and hint" {
    const a = std.testing.allocator;
    var s = ui.UiState.new(a, "test/test-model");
    defer s.deinit();
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();

    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent('p', .{ .ctrl = true }), &ch));
    try std.testing.expectEqual(plan.Mode.plan, s.mode);
    try std.testing.expect(s.plan.path() != null);
    try std.testing.expect(std.mem.startsWith(u8, s.prompt.hint, "plan · test/test-model"));
    try std.testing.expect(std.mem.startsWith(u8, s.entries.items[s.entries.items.len - 1].text, "plan mode on ("));

    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent('p', .{ .ctrl = true }), &ch));
    try std.testing.expectEqual(plan.Mode.build, s.mode);
    try std.testing.expect(std.mem.indexOf(u8, s.prompt.hint, "plan") == null);
    try std.testing.expectEqualStrings(plan.PLAN_ENDED, s.entries.items[s.entries.items.len - 1].text);

    try s.prompt.input.setText("/plan");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try std.testing.expectEqual(plan.Mode.plan, s.mode);
    try std.testing.expect(std.mem.startsWith(u8, s.entries.items[s.entries.items.len - 1].text, "plan mode on ("));
    try s.prompt.input.setText("/plan");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try std.testing.expectEqual(plan.Mode.build, s.mode);
    try std.testing.expect(ch.tryRecv() == null);
}

test "chat ui plan form keys refine dismiss reopen capture and quit" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    var s = ui.UiState.newWithPlan(a, "test/test-model", .{
        .io = std.testing.io,
        .state_dir = base,
        .initial_mode = .plan,
    });
    defer s.deinit();
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = s.plan.path().?,
        .data = "# Plan\n\nbody\n",
    });
    const no_messages = [_]provider.Message{};
    var req = s.startTurn("draft");
    req.deinit(a);
    s.onDone(&no_messages, null, .{});
    try std.testing.expect(s.plan_form.isVisible());

    try s.prompt.input.setText("draft");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.down, .{}), &ch));
    try std.testing.expectEqual(@as(usize, 1), s.plan_form.selected);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.up, .{}), &ch));
    try std.testing.expectEqual(@as(usize, 0), s.plan_form.selected);

    // Other keys are captured and never reach the prompt behind the form.
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent('x', .{}), &ch));
    try std.testing.expectEqualStrings("draft", s.prompt.input.text());

    // Enter on Refine dismisses, keeps plan mode, and shows the reopen hint.
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try std.testing.expect(!s.plan_form.isVisible());
    try std.testing.expect(s.plan_form.isDismissed());
    try std.testing.expectEqual(plan.Mode.plan, s.mode);
    try std.testing.expectEqualStrings("Plan · Ctrl+G", s.entries.items[s.entries.items.len - 1].text);

    // Ctrl+G reopens, Esc dismisses again, Ctrl+G reopens, Ctrl+C quits.
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent('g', .{ .ctrl = true }), &ch));
    try std.testing.expect(s.plan_form.isVisible());
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.escape, .{}), &ch));
    try std.testing.expect(!s.plan_form.isVisible());
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent('g', .{ .ctrl = true }), &ch));
    try std.testing.expectEqual(tui.Action.Quit, handleEvent(&s, keyEvent('c', .{ .ctrl = true }), &ch));
    try std.testing.expect(s.quit);
    try std.testing.expect(ch.tryRecv() == null);
}

test "chat ui implement plan sends prompt keeps context and resets mode" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    var s = ui.UiState.newWithPlan(a, "test/test-model", .{
        .io = std.testing.io,
        .state_dir = base,
        .initial_mode = .plan,
    });
    defer s.deinit();
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();

    const plan_path = try a.dupe(u8, s.plan.path().?);
    defer a.free(plan_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = plan_path, .data = "# Plan\n" });
    const no_messages = [_]provider.Message{};
    var req = s.startTurn("draft");
    req.deinit(a);
    s.onDone(&no_messages, null, .{});
    try std.testing.expect(s.plan_form.isVisible());
    try appendHistory(&s, .{ .role = "user", .content = "prior" });
    try appendHistory(&s, .{ .role = "assistant", .content = "kept" });

    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.down, .{}), &ch));
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.down, .{}), &ch));
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));

    try std.testing.expectEqual(plan.Mode.build, s.mode);
    try std.testing.expect(!s.plan_form.isVisible());
    try std.testing.expect(s.plan.path() == null);
    try std.testing.expect(s.busy);
    const sent = ch.tryRecv() orelse return error.TestUnexpectedResult;
    defer sent.deinit(a);
    try std.testing.expect(sent.plan_path == null);
    try std.testing.expectEqual(@as(usize, 3), sent.messages.len);
    const expected = try std.fmt.allocPrint(a, "Implement the plan at `{s}`.", .{plan_path});
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, sent.messages[2].content);
}

test "chat ui implement plan while busy keeps plan state and context" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    var s = ui.UiState.newWithPlan(a, "test/test-model", .{
        .io = std.testing.io,
        .state_dir = base,
        .initial_mode = .plan,
    });
    defer s.deinit();
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();

    const plan_path = try a.dupe(u8, s.plan.path().?);
    defer a.free(plan_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = plan_path, .data = "# Plan\n" });
    const no_messages = [_]provider.Message{};
    var draft = s.startTurn("draft");
    draft.deinit(a);
    s.onDone(&no_messages, null, .{});
    try std.testing.expect(s.plan_form.isVisible());

    var busy = s.startTurn("refine");
    defer busy.deinit(a);
    try std.testing.expect(s.busy);

    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.down, .{}), &ch));
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));

    try std.testing.expectEqual(plan.Mode.plan, s.mode);
    try std.testing.expect(s.plan_form.isVisible());
    try std.testing.expectEqualStrings(plan_path, s.plan.path().?);
    try std.testing.expect(s.session.history.items.len > 0);
    try std.testing.expect(ch.tryRecv() == null);
    try std.testing.expectEqualStrings("wait for the current turn to finish", s.entries.items[s.entries.items.len - 1].text);
}

test "chat ui clear context and implement resets history and sends prompt" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    var s = ui.UiState.newWithPlan(a, "test/test-model", .{
        .io = std.testing.io,
        .state_dir = base,
        .initial_mode = .plan,
    });
    defer s.deinit();
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();

    const plan_path = try a.dupe(u8, s.plan.path().?);
    defer a.free(plan_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = plan_path, .data = "# Plan\n" });
    const no_messages = [_]provider.Message{};
    var req = s.startTurn("draft");
    req.deinit(a);
    s.onDone(&no_messages, null, .{});
    try appendHistory(&s, .{ .role = "user", .content = "old question" });
    try appendHistory(&s, .{ .role = "assistant", .content = "old answer" });
    _ = s.pushEntry(.User, "old question");

    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.down, .{}), &ch));
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));

    try std.testing.expectEqual(plan.Mode.build, s.mode);
    try std.testing.expect(!s.plan_form.isVisible());
    try std.testing.expect(s.plan.path() == null);
    try std.testing.expect(s.busy);
    const sent = ch.tryRecv() orelse return error.TestUnexpectedResult;
    defer sent.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), sent.messages.len);
    const expected = try std.fmt.allocPrint(a, "Implement the plan at `{s}`.", .{plan_path});
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, sent.messages[0].content);
    try std.testing.expectEqual(@as(usize, 1), s.session.history.items.len);
    var saw_cleared = false;
    for (s.entries.items) |entry| {
        if (std.mem.indexOf(u8, entry.text, "Conversation history cleared.") != null) saw_cleared = true;
    }
    try std.testing.expect(saw_cleared);
}

test "chat ui implementing unreadable plan notices and keeps plan mode" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    var s = ui.UiState.newWithPlan(a, "test/test-model", .{
        .io = std.testing.io,
        .state_dir = base,
        .initial_mode = .plan,
    });
    defer s.deinit();
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    const plan_path = try a.dupe(u8, s.plan.path().?);
    defer a.free(plan_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = plan_path, .data = "# Plan\n" });
    const no_messages = [_]provider.Message{};
    var req = s.startTurn("draft");
    req.deinit(a);
    s.onDone(&no_messages, null, .{});
    try std.Io.Dir.cwd().deleteFile(std.testing.io, plan_path);

    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.down, .{}), &ch));
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.down, .{}), &ch));
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try std.testing.expectEqual(plan.Mode.plan, s.mode);
    try std.testing.expect(s.plan.isReady());
    try std.testing.expectEqualStrings("plan file is not readable", s.entries.items[s.entries.items.len - 1].text);
    try std.testing.expect(ch.tryRecv() == null);
}

test "chat ui worker injects plan prompt and clears plan path for compaction" {
    const a = std.testing.allocator;
    var registry_arena = std.heap.ArenaAllocator.init(a);
    defer registry_arena.deinit();
    const registry = try testRegistry(registry_arena.allocator());
    defer registry.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    const body =
        \\data: {"choices":[{"delta":{"content":"Hello"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubReset(4);
    http_client.stubOnPost("/v1/chat/completions", 200, body);

    var channel = ChatChannel.init(a, std.testing.io);
    defer channel.deinit();
    var ui_queue = UiQueue.init(a, std.testing.io);
    defer ui_queue.deinit();
    const CountingWaker = struct {
        fn wake(_: *anyopaque) void {}
    };
    var wake_ctx: u8 = 0;
    const waker = tui.Waker{ .ctx = @ptrCast(&wake_ctx), .func = CountingWaker.wake };

    var state = ui.UiState.newWithPlan(a, "test/test-model", .{
        .io = std.testing.io,
        .state_dir = base,
        .initial_mode = .plan,
    });
    defer state.deinit();
    const plan_path = try a.dupe(u8, state.plan.path().?);
    defer a.free(plan_path);
    const req = state.startTurn("hi");
    try channel.send(req);
    channel.close(std.testing.io);

    var permission_channel = PermissionChannel.init(std.testing.io);
    defer permission_channel.deinit();
    var ctx = WorkerCtx{
        .allocator = a,
        .io = std.testing.io,
        .registry = registry,
        .cfg = testConfig(),
        .system_prompt = "test system prompt",
        .channel = &channel,
        .permissions = &permission_channel,
        .ui_queue = &ui_queue,
        .wake = waker,
    };
    const worker = try std.Thread.spawn(.{}, workerMain, .{&ctx});
    worker.join();

    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 1), sent.len);
    try expectContains(sent[0].body, "test system prompt");
    try expectContains(sent[0].body, "# Plan Mode");
    try expectContains(sent[0].body, plan_path);
    try expectContains(sent[0].body, "plan_write");
    try std.testing.expect(registry.planPath() == null);
    while (ui_queue.tryRecv()) |msg| {
        var owned = msg;
        owned.deinit(a);
    }

    // Compaction in plan mode uses the base prompt without plan instructions.
    http_client.stubReset(4);
    const summary_body =
        \\data: {"choices":[{"delta":{"content":"Summary"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, summary_body);
    var state2 = ui.UiState.newWithPlan(a, "test/test-model", .{
        .io = std.testing.io,
        .state_dir = base,
        .initial_mode = .plan,
    });
    defer state2.deinit();
    try appendHistory(&state2, .{ .role = "user", .content = "first" });
    try appendHistory(&state2, .{ .role = "assistant", .content = "answer" });
    var channel2 = ChatChannel.init(a, std.testing.io);
    defer channel2.deinit();
    const compact_req = state2.startCompact().?;
    try channel2.send(compact_req);
    channel2.close(std.testing.io);
    var permission_channel2 = PermissionChannel.init(std.testing.io);
    defer permission_channel2.deinit();
    var ctx2 = WorkerCtx{
        .allocator = a,
        .io = std.testing.io,
        .registry = registry,
        .cfg = testConfig(),
        .system_prompt = "test system prompt",
        .channel = &channel2,
        .permissions = &permission_channel2,
        .ui_queue = &ui_queue,
        .wake = waker,
    };
    const worker2 = try std.Thread.spawn(.{}, workerMain, .{&ctx2});
    worker2.join();
    const compact_sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 1), compact_sent.len);
    try expectContains(compact_sent[0].body, "You summarize a conversation");
    try std.testing.expect(std.mem.indexOf(u8, compact_sent[0].body, "# Plan Mode") == null);
    try std.testing.expect(registry.planPath() == null);
    while (ui_queue.tryRecv()) |msg| {
        var owned = msg;
        owned.deinit(a);
    }
}

test "chat ui compact request does not publish the turn slot" {
    const a = std.testing.allocator;
    var registry_arena = std.heap.ArenaAllocator.init(a);
    defer registry_arena.deinit();
    const registry = try testRegistry(registry_arena.allocator());
    defer registry.deinit();

    var channel = ChatChannel.init(a, std.testing.io);
    defer channel.deinit();
    var ui_queue = UiQueue.init(a, std.testing.io);
    defer ui_queue.deinit();
    const CountingWaker = struct {
        fn wake(_: *anyopaque) void {}
    };
    var wake_ctx: u8 = 0;
    const waker = tui.Waker{ .ctx = @ptrCast(&wake_ctx), .func = CountingWaker.wake };
    var slot = ActiveTurnSlot.init(std.testing.io);
    var sentinel = agent.TurnControl.init(a, std.testing.io);
    defer sentinel.deinit();
    slot.set(&sentinel);

    var permission_channel = PermissionChannel.init(std.testing.io);
    defer permission_channel.deinit();
    var ctx = WorkerCtx{
        .allocator = a,
        .io = std.testing.io,
        .registry = registry,
        .cfg = testConfig(),
        .system_prompt = "test system prompt",
        .channel = &channel,
        .permissions = &permission_channel,
        .ui_queue = &ui_queue,
        .wake = waker,
        .turn_slot = &slot,
    };
    try channel.send(.{
        .messages = &.{},
        .gauge = @import("context.zig").Gauge.new(),
        .compact = true,
    });
    channel.close(std.testing.io);
    const worker = try std.Thread.spawn(.{}, workerMain, .{&ctx});
    worker.join();
    try std.testing.expect(slot.control == &sentinel);
    while (ui_queue.tryRecv()) |msg| {
        var owned = msg;
        owned.deinit(a);
    }
}

test "permission answer broadcasts to wake a foreground waiter" {
    var channel = PermissionChannel.init(std.testing.io);
    channel.allocator = std.testing.allocator;
    defer channel.deinit();
    const id = try channel.register("t-1", "task t-1: probe");

    const Waiters = struct {
        fn waitId(ch: *PermissionChannel, req_id: u64, out: *?permissions.Answer) void {
            out.* = ch.waitId(req_id);
        }
        fn waitFg(ch: *PermissionChannel, out: *?permissions.Answer) void {
            out.* = ch.wait();
        }
        fn watchdog(ch: *PermissionChannel, done: *std.atomic.Value(bool)) void {
            var waited: u64 = 0;
            while (waited < 1000) : (waited += 10) {
                if (done.load(.acquire)) return;
                std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
            }
            ch.close();
        }
    };
    var task_answer: ?permissions.Answer = null;
    var fg_answer: ?permissions.Answer = null;
    var done = std.atomic.Value(bool).init(false);
    const task_thread = try std.Thread.spawn(.{}, Waiters.waitId, .{ &channel, id, &task_answer });
    const fg_thread = try std.Thread.spawn(.{}, Waiters.waitFg, .{ &channel, &fg_answer });
    const watchdog = try std.Thread.spawn(.{}, Waiters.watchdog, .{ &channel, &done });
    std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(30), .awake) catch {};
    channel.answer(.allow_once);
    fg_thread.join();
    try std.testing.expectEqual(permissions.Answer.allow_once, fg_answer.?);
    channel.answerId(id, .deny);
    task_thread.join();
    done.store(true, .release);
    watchdog.join();
    try std.testing.expectEqual(permissions.Answer.deny, task_answer.?);
}

test "chat ui permission key answers task prompts by request id" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = ui.UiState.new(a, "test/test-model");
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    var channel = PermissionChannel.init(std.testing.io);
    channel.allocator = a;
    defer channel.deinit();

    const req_id = try channel.register("t-1", "task t-1: probe");
    _ = s.onMsg(.{ .PermissionRequest = .{
        .tool = "bash",
        .scopes = &.{},
        .id = req_id,
        .label = "task t-1: probe",
    } });
    try std.testing.expect(s.permissionPending());
    try std.testing.expectEqual(req_id, s.permission_id);
    try std.testing.expectEqual(tui.Action.Redraw, handleEventWithPermission(&s, keyEvent('y', .{}), &ch, &channel));
    try std.testing.expectEqual(permissions.Answer.allow_once, channel.waitId(req_id).?);

    // Legacy id 0 path still answers the foreground slot.
    _ = s.onMsg(.{ .PermissionRequest = .{
        .tool = "bash",
        .scopes = &.{},
        .id = 0,
        .label = "",
    } });
    try std.testing.expectEqual(tui.Action.Redraw, handleEventWithPermission(&s, keyEvent('y', .{}), &ch, &channel));
    try std.testing.expectEqual(permissions.Answer.allow_once, channel.wait().?);

    // answerId does not overwrite an existing answer.
    const req2 = try channel.register("t-2", "task t-2: probe");
    channel.answerId(req2, .allow_once);
    channel.answerId(req2, .deny);
    try std.testing.expectEqual(permissions.Answer.allow_once, channel.waitId(req2).?);
}

test "permission broker rejects registration for cancelled tasks" {
    const a = std.testing.allocator;
    var channel = PermissionChannel.init(std.testing.io);
    channel.allocator = a;
    defer channel.deinit();
    var control = agent.TurnControl.init(a, std.testing.io);
    defer control.deinit();
    control.cancel();
    try std.testing.expectError(error.TaskCancelled, channel.registerChecked("t-cancelled", "task t-cancelled: probe", &control));
    try std.testing.expect(!channel.hasPending());

    var queue = UiQueue.init(a, std.testing.io);
    defer queue.deinit();
    var waker_ctx = FixtureWaker{};
    var sink = TuiSink{
        .allocator = a,
        .io = std.testing.io,
        .queue = &queue,
        .permission_channel = &channel,
        .wake = .{ .ctx = @ptrCast(&waker_ctx), .func = FixtureWaker.wake },
    };
    try std.testing.expectEqual(.deny, TuiSink.ask(&sink, "t-cancelled", "probe", .{ .tool = "bash", .scopes = &.{} }, &control));
    try std.testing.expect(queue.tryRecv() == null);
    try std.testing.expect(!channel.hasPending());

    var live = agent.TurnControl.init(a, std.testing.io);
    defer live.deinit();
    const req_id = try channel.registerChecked("t-live", "task t-live: probe", &live);
    channel.cancelTask("t-live");
    try std.testing.expectEqual(permissions.Answer.deny, channel.waitId(req_id).?);
}

test "permission broker routes concurrent task requests by id and cancels per task" {
    var channel = PermissionChannel.init(std.testing.io);
    channel.allocator = std.testing.allocator;
    defer channel.deinit();
    const id_a = try channel.register("t-a", "task t-a: alpha");
    const id_b = try channel.register("t-b", "task t-b: beta");
    try std.testing.expect(id_a != id_b);
    channel.answerId(id_b, .allow_once);
    try std.testing.expectEqual(permissions.Answer.allow_once, channel.waitId(id_b).?);
    channel.cancelTask("t-a");
    try std.testing.expectEqual(permissions.Answer.deny, channel.waitId(id_a).?);
    // Legacy single-slot API still works for the foreground worker.
    channel.arm();
    channel.answer(.allow_session);
    try std.testing.expectEqual(permissions.Answer.allow_session, channel.wait().?);
}

test "quit gate asks twice while tasks are running" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = ui.UiState.new(a, "test/test-model");
    defer s.deinit();
    s.quit_armed = false;
    // Without a manager there are no running tasks.
    try std.testing.expectEqual(tui.Action.Quit, gateQuit(&s, .Quit));
}

test "chat ui PageUp scrolls the active task tab without moving the transcript" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = ui.UiState.new(a, "test/test-model");
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    for (0..12) |i| {
        const text = try std.fmt.allocPrint(a, "row-{d}", .{i});
        s.task_ui.onAgentEvent("t-tab", "d", .notice, "", "", text, "", "", false);
    }
    s.task_ui.openTask("t-tab");
    s.scroll = 5;
    s.follow_tail = false;
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.page_up, .{}), &ch));
    try std.testing.expect(s.task_ui.viewFor("t-tab").?.scroll_back > 0);
    try std.testing.expectEqual(@as(u64, 5), s.scroll);
    try std.testing.expect(!s.follow_tail);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.page_down, .{}), &ch));
    try std.testing.expectEqual(@as(usize, 0), s.task_ui.viewFor("t-tab").?.scroll_back);
    try std.testing.expectEqual(@as(u64, 5), s.scroll);
    try std.testing.expect(!s.follow_tail);
}

test "chat ui task tab submits while the parent prompt is locked" {
    const a = std.testing.allocator;
    var s = ui.UiState.new(a, "test/test-model");
    defer s.deinit();
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    s.task_ui.openTask("t-steer");
    s.busy = true;
    s.prompt.locked = true;
    try s.prompt.input.setText("steer this task");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try std.testing.expect(s.prompt.input.isEmpty());
    try std.testing.expect(s.busy);
    try std.testing.expect(s.prompt.locked);
}

test "chat ui blocks /clear while the parent turn is running" {
    const a = std.testing.allocator;
    var s = ui.UiState.new(a, "test/test-model");
    defer s.deinit();
    var ch = ChatChannel.init(a, std.testing.io);
    defer ch.deinit();
    try appendHistory(&s, .{ .role = "user", .content = "earlier question" });
    try appendHistory(&s, .{ .role = "assistant", .content = "earlier answer" });
    s.task_ui.openTask("t-steer");
    s.busy = true;
    s.prompt.locked = true;

    // With a task tab open and the parent turn running, /clear is refused and
    // the keyboard event still reaches the task tab path.
    try s.prompt.input.setText("/clear");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try std.testing.expect(s.prompt.input.isEmpty());
    try std.testing.expect(s.busy);
    try std.testing.expect(s.prompt.locked);
    try std.testing.expectEqual(@as(usize, 2), s.session.history.items.len);
    try expectContains(s.entries.items[s.entries.items.len - 1].text, "wait for the current turn to finish");

    // The same guard holds on the plain transcript path while busy.
    s.task_ui.closeTab();
    s.prompt.locked = false;
    try s.prompt.input.setText("/clear");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try std.testing.expect(s.prompt.input.isEmpty());
    try std.testing.expect(s.busy);
    try std.testing.expectEqual(@as(usize, 2), s.session.history.items.len);
    try expectContains(s.entries.items[s.entries.items.len - 1].text, "wait for the current turn to finish");

    // Once the turn finishes, /clear clears the conversation again.
    s.busy = false;
    s.prompt.locked = false;
    try s.prompt.input.setText("/clear");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(vaxis.Key.enter, .{}), &ch));
    try std.testing.expectEqual(@as(usize, 0), s.session.history.items.len);
    try expectContains(s.entries.items[s.entries.items.len - 1].text, "Conversation history cleared");
}

test "chat ui task picker elapsed time uses the task manager wall clock" {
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

    const providers = switch (config.parse_providers(a,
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
    var cfg = testConfig();
    cfg.slug = "p";
    cfg.model_id = "m";
    cfg.model_spec = "p/m";
    cfg.providers = providers;
    cfg.subagents = .{};
    var clock = test_support.FakeClock.init(1000);
    var runtime = tasks.fallbackRuntime(cfg, base, registry.permissions);
    runtime.clock = clock.clock();
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"sleep 5\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    const manager = try tasks.TaskManager.init(a, std.testing.io, runtime, "chat-picker-clock", .{});
    defer manager.deinit();
    switch (manager.handleRun(a, "{\"description\":\"running\",\"prompt\":\"work\",\"background\":true}")) {
        .ok => |json| a.free(json),
        .err => return error.TestUnexpectedResult,
    }
    var waited: u64 = 0;
    var running = false;
    while (waited < 2000 and !running) : (waited += 5) {
        const infos = manager.listInfos(a) catch &.{};
        defer tasks.freeInfos(a, infos);
        for (infos) |info| {
            if (info.status == .running and info.started_at != null) running = true;
        }
        if (!running) std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(running);
    clock.seconds = 1005;

    var s = ui.UiState.new(a, "test/test-model");
    defer s.deinit();
    s.setTaskManager(manager);
    s.task_ui.openPicker();
    try std.testing.expect(s.task_ui.picker_open);
    var app = tui.TestApp(ui.UiMsg).new(a, 80, 24);
    defer app.deinit();
    try app.drawWith(&s, ui.draw);
    try std.testing.expect(app.contains("5.0s"));
}

test "chat ui task snapshot keeps completed status over a delayed running event" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];

    const providers = switch (config.parse_providers(a,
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
    var cfg = testConfig();
    cfg.slug = "p";
    cfg.model_id = "m";
    cfg.model_spec = "p/m";
    cfg.providers = providers;
    cfg.subagents = .{};
    var perm = try permissions.Manager.init(a, io, .{}, base, null, false);
    defer perm.deinit();
    const runtime = tasks.fallbackRuntime(cfg, base, &perm);
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"finished"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    const manager = try tasks.TaskManager.init(a, io, runtime, "chat-delayed-status", .{});
    defer manager.deinit();
    const json = switch (manager.handleRun(a, "{\"description\":\"quick\",\"prompt\":\"go\",\"background\":true}")) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    defer a.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    const id = try a.dupe(u8, parsed.value.object.get("task-id").?.string);

    var waited: u64 = 0;
    var done = false;
    while (waited < 2000 and !done) : (waited += 5) {
        const infos = manager.listInfos(a) catch &.{};
        defer tasks.freeInfos(a, infos);
        for (infos) |info| {
            if (std.mem.eql(u8, info.id, id) and info.status == .done) done = true;
        }
        if (!done) std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(done);

    var s = ui.UiState.new(a, "test/test-model");
    defer s.deinit();
    s.setTaskManager(manager);
    s.configureLive(true, 2);
    _ = ui.onMsg(&s, .{ .ToolCall = .{ .id = "call-quick", .name = "task", .summary = "quick", .invocation_id = "inv-quick" } });
    _ = ui.onMsg(&s, .{ .TaskAgentEvent = .{
        .task_id = id,
        .description = "quick",
        .kind = .notice,
        .id = "",
        .name = "",
        .text = "stale-step",
        .output = "",
        .annotation = "",
        .is_error = false,
    } });
    _ = ui.onMsg(&s, .{ .TaskStatus = .{
        .id = id,
        .description = "quick",
        .subagent_type = "research",
        .model_spec = "p/m",
        .status = .running,
        .background = true,
        .movable = false,
        .started_at = 1,
        .finished_at = null,
        .duration_ns = 0,
        .stats = .{},
        .is_error = false,
        .invocation_id = "inv-quick",
    } });
    const view = s.task_ui.viewFor(id) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(tasks.TaskStatus.done, view.status);
    var app = tui.TestApp(ui.UiMsg).new(a, 80, 24);
    defer app.deinit();
    try app.drawWith(&s, ui.draw);
    try std.testing.expect(app.contains("task> quick"));
    try std.testing.expect(!app.contains("stale-step"));
    try std.testing.expect(!app.contains("more steps"));
}

test "chat ui applies [subagents] live options to the UI state" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const parsed = switch (config.parse_subagents(a, "[subagents]\nlive = false\nlive_lines = 5\n")) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    var s = ui.UiState.new(a, "test/test-model");
    defer s.deinit();
    applySubagentLive(&s, parsed);
    try std.testing.expect(!s.live_tasks);
    try std.testing.expectEqual(@as(u32, 5), s.live_lines);
}
