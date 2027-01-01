//! Full-screen chat UI runtime. Ported from the Blood `haha.chat_ui` module:
//! event handling, slash command dispatch, a background chat worker, and the
//! Zellij frame repair hook.

const std = @import("std");
const agent = @import("agent.zig");
const config = @import("config.zig");
const context = @import("context.zig");
const http_client = @import("http_client.zig");
const janet = @import("janet.zig");
const prompt = @import("prompt.zig");
const provider = @import("provider.zig");
const session = @import("session.zig");
const terminal = @import("terminal.zig");
const test_support = @import("test_support.zig");
const tool = @import("tool.zig");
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
        } },
        .ToolResult => |e| .{ .ToolResult = .{
            .id = e.id,
            .name = e.name,
            .text = e.text,
            .output = e.output,
            .annotation = e.annotation,
            .is_error = e.is_error,
        } },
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

pub fn handleEvent(s: *ui.UiState, ev: terminal.Event, rx: []const u8, ch: *ChatChannel) tui.Action {
    if (tui.matchesChord(tui.chord(terminal.KEY_PAGE_UP, 0), ev)) {
        s.scrollPage(-1);
        return .Redraw;
    }
    if (tui.matchesChord(tui.chord(terminal.KEY_PAGE_DOWN, 0), ev)) {
        s.scrollPage(1);
        return .Redraw;
    }
    if (tui.matchesChord(tui.chord(terminal.KEY_TAB, 0), ev)) {
        _ = s.cycleFocus(1);
        return .Redraw;
    }
    if (tui.matchesChord(tui.chord(terminal.KEY_TAB, terminal.MOD_SHIFT), ev)) {
        _ = s.cycleFocus(-1);
        return .Redraw;
    }
    if (tui.matchesChord(tui.chord('o', terminal.MOD_CTRL), ev)) {
        _ = s.toggleFocusedBlock();
        return .Redraw;
    }
    switch (ev) {
        .Mouse => |m| {
            if (m.kind == terminal.MOUSE_PRESS and m.button == 0) {
                if (s.hitBlock(m.row)) |idx| {
                    _ = s.toggleBlock(idx);
                    return .Redraw;
                }
                return .None;
            }
            if (m.kind == terminal.MOUSE_SCROLL_UP or m.kind == terminal.MOUSE_SCROLL_DOWN) {
                const direction: i64 = if (m.kind == terminal.MOUSE_SCROLL_UP) -1 else 1;
                s.scrollBy(direction * 3);
                return .Redraw;
            }
            return .None;
        },
        else => {},
    }
    const act = prompt.handleEvent(&s.prompt, ev, rx);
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
    switch (session.classify(text)) {
        .Exit => {
            s.quit = true;
            return .Quit;
        },
        .Clear => {
            s.clearConversation();
            return .Redraw;
        },
        .Usage => {
            s.showUsage();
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

// ============================================================================
// Production run loop
// ============================================================================

var zellij_mode: bool = false;
var active_channel: ?*ChatChannel = null;

fn requestFullRedraw() void {
    std.posix.raise(.WINCH) catch {};
}

fn repairFrame(s: *ui.UiState) void {
    if (zellij_mode and s.repaint) {
        s.repaint = false;
        requestFullRedraw();
    }
}

fn onUiMsg(s: *ui.UiState, msg: ui.UiMsg) tui.Action {
    const act = ui.onMsg(s, msg);
    repairFrame(s);
    return act;
}

fn onUiEvent(s: *ui.UiState, ev: terminal.Event, rx: []const u8) tui.Action {
    var act: tui.Action = .None;
    if (active_channel) |ch| {
        act = handleEvent(s, ev, rx, ch);
    }
    repairFrame(s);
    return act;
}

const WorkerCtx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    registry: *tool.Registry,
    cfg: config.ResolvedConfig,
    system_prompt: []const u8,
    channel: *ChatChannel,
    ui_queue: *UiQueue,
    wake: *terminal.WakeChannel,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn pushWake(self: *WorkerCtx, msg: ui.UiMsg) void {
        self.ui_queue.send(msg) catch {
            msg.deinit(self.allocator);
            return;
        };
        self.wake.waker().wake();
    }

    fn pushClonedWake(self: *WorkerCtx, msg: ui.UiMsg) void {
        const owned = msg.clone(self.allocator) catch return;
        self.pushWake(owned);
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
    if (ctx.stop.load(.acquire)) return false;
    const borrowed = eventMsg(ev);
    const msg = borrowed.clone(ctx.allocator) catch return false;
    ctx.pushWake(msg);
    return true;
}

fn workerMain(ctx: *WorkerCtx) void {
    while (true) {
        if (ctx.stop.load(.acquire)) break;
        const req = ctx.channel.recvBlocking(ctx.io) orelse break;
        defer req.deinit(ctx.allocator);
        if (ctx.stop.load(.acquire)) break;
        var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const cb = agent.EventCallback{ .ctx = ctx, .call = workerEvent };
        if (req.compact) {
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
                    if (ctx.stop.load(.acquire)) break;
                    ctx.pushClonedWake(.{ .Compacted = .{
                        .messages = outcome.messages,
                        .usage = outcome.usage,
                        .gauge = outcome.gauge,
                    } });
                },
                .err => |err| {
                    if (!ctx.stop.load(.acquire) and !isCancelled(err)) {
                        const message = agent.describe(arena, err) catch "unknown error";
                        ctx.pushClonedWake(.{ .CompactFailed = .{ .message = message } });
                    }
                },
            }
        } else {
            switch (agent.runTurn(
                arena,
                ctx.io,
                ctx.registry,
                ctx.cfg,
                ctx.system_prompt,
                req.messages,
                req.gauge,
                cb,
            )) {
                .ok => |outcome| {
                    if (ctx.stop.load(.acquire)) break;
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
                },
                .err => |err| {
                    if (!ctx.stop.load(.acquire) and !isCancelled(err)) {
                        const message = agent.describe(arena, err) catch "unknown error";
                        ctx.pushClonedWake(.{ .Failed = .{ .message = message } });
                    }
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
    env: test_support.Env,
    registry: *tool.Registry,
    cfg: config.ResolvedConfig,
    system_prompt: []const u8,
) !void {
    var state = ui.UiState.new(allocator, cfg.model_spec);
    defer state.deinit();
    const caps = terminal.capsFromEnv(env);
    zellij_mode = caps.mux == .Zellij;

    var channel = ChatChannel.init(allocator, io);
    defer channel.deinit();
    var ui_queue = UiQueue.init(allocator, io);
    defer ui_queue.deinit();
    var wake = try terminal.WakeChannel.open(allocator);
    defer wake.close();

    var ctx = WorkerCtx{
        .allocator = allocator,
        .io = io,
        .registry = registry,
        .cfg = cfg,
        .system_prompt = system_prompt,
        .channel = &channel,
        .ui_queue = &ui_queue,
        .wake = &wake,
    };
    active_channel = &channel;
    defer active_channel = null;

    const worker = try std.Thread.spawn(.{}, workerMain, .{&ctx});
    defer {
        ctx.stop.store(true, .release);
        channel.close(io);
        wake.waker().wake();
        janet.interrupt();
        worker.join();
    }

    _ = try tui.run(
        ui.UiMsg,
        allocator,
        io,
        env,
        &state,
        .{ .alt_screen = true, .mouse = true, .tick_ms = 80, .title = "haha" },
        &wake,
        ui.draw,
        onUiMsg,
        onUiEvent,
        &ui_queue,
    );
}

// ============================================================================
// Tests (ported one-for-one from Blood)
// ============================================================================

fn keyEvent(code: u32, mods: u8) terminal.Event {
    return .{ .Key = .{ .code = code, .mods = mods, .kind = terminal.KEY_PRESS } };
}

fn mouseEvent(kind: u8, button: u8, row: u32) terminal.Event {
    return .{ .Mouse = .{ .kind = kind, .button = button, .col = 2, .row = row, .mods = 0 } };
}

const empty_rx: [0]u8 = .{};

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
    const act = handleEvent(&s, keyEvent(terminal.KEY_ENTER, 0), &empty_rx, &ch);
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
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(terminal.KEY_ENTER, 0), &empty_rx, &ch));
    try expectContains(s.entries.items[s.entries.items.len - 1].text, "input: 0, output: 0");

    try s.prompt.input.setText("/clear");
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(terminal.KEY_ENTER, 0), &empty_rx, &ch));
    try std.testing.expectEqual(@as(usize, 1), s.entries.items.len);
    try expectContains(s.entries.items[0].text, "Conversation history cleared");

    try std.testing.expect(ch.tryRecv() == null);

    try s.prompt.input.setText("/exit");
    try std.testing.expectEqual(tui.Action.Quit, handleEvent(&s, keyEvent(terminal.KEY_ENTER, 0), &empty_rx, &ch));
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
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(terminal.KEY_PAGE_UP, 0), &empty_rx, &ch));
    try std.testing.expect(!s.follow_tail);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(terminal.KEY_PAGE_DOWN, 0), &empty_rx, &ch));
    try std.testing.expect(s.follow_tail);
    try std.testing.expectEqual(tui.Action.Quit, handleEvent(&s, keyEvent('c', terminal.MOD_CTRL), &empty_rx, &ch));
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
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, mouseEvent(terminal.MOUSE_PRESS, 0, 2), &empty_rx, &ch));
    try std.testing.expect(s.entries.items[1].expanded);
    try app.drawWith(&s, ui.draw);
    try std.testing.expect(app.contains("a6"));
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, mouseEvent(terminal.MOUSE_PRESS, 0, 2), &empty_rx, &ch));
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
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, mouseEvent(terminal.MOUSE_SCROLL_DOWN, 1, @intCast(over_block)), &empty_rx, &ch));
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
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, mouseEvent(terminal.MOUSE_SCROLL_DOWN, 1, 2), &empty_rx, &ch));
    try std.testing.expectEqual(@as(u64, 3), s.scroll);
    s.scrollBy(-1000);
    try std.testing.expectEqual(@as(u64, 0), s.scroll);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, mouseEvent(terminal.MOUSE_SCROLL_DOWN, 1, 0), &empty_rx, &ch));
    try std.testing.expectEqual(@as(u64, 3), s.scroll);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, mouseEvent(terminal.MOUSE_SCROLL_UP, 0, 0), &empty_rx, &ch));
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
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(terminal.KEY_TAB, 0), &empty_rx, &ch));
    try std.testing.expect(s.focused_block != null and s.focused_block.? == 1);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(terminal.KEY_TAB, 0), &empty_rx, &ch));
    try std.testing.expect(s.focused_block != null and s.focused_block.? == 2);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(terminal.KEY_TAB, terminal.MOD_SHIFT), &empty_rx, &ch));
    try std.testing.expect(s.focused_block != null and s.focused_block.? == 1);
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent('o', terminal.MOD_CTRL), &empty_rx, &ch));
    try std.testing.expect(s.entries.items[1].expanded);
    try app.drawWith(&s, ui.draw);
    try std.testing.expect(app.contains("a5"));
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent('o', terminal.MOD_CTRL), &empty_rx, &ch));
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
    const act = handleEvent(&s, keyEvent(terminal.KEY_ENTER, 0), &empty_rx, &ch);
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
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, keyEvent(terminal.KEY_ENTER, 0), &empty_rx, &ch));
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

fn testRegistry(allocator: std.mem.Allocator) !*tool.Registry {
    const registry = try allocator.create(tool.Registry);
    registry.* = try tool.Registry.init(allocator, std.testing.io, .{});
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
    var wake = try terminal.WakeChannel.open(a);
    defer wake.close();

    var state = ui.UiState.new(a, "test/test-model");
    defer state.deinit();
    const req = state.startTurn("hi");
    try channel.send(req);
    channel.close(std.testing.io);

    var ctx = WorkerCtx{
        .allocator = a,
        .io = std.testing.io,
        .registry = registry,
        .cfg = testConfig(),
        .system_prompt = "test system prompt",
        .channel = &channel,
        .ui_queue = &ui_queue,
        .wake = &wake,
    };
    const worker = try std.Thread.spawn(.{}, workerMain, .{&ctx});
    worker.join();
    wake.drain();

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
