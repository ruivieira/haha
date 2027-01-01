//! Prompt widget state and event handling. Ported from the Blood
//! `haha.prompt` module.

const std = @import("std");
const terminal = @import("terminal.zig");
const tui = @import("tui.zig");

pub const PromptMsg = enum { Noop };

const MAX_INPUT_ROWS: u16 = 6;
const KEYS_HINT: []const u8 = "Enter send · Shift+Enter newline · Tab/Ctrl+O blocks · PgUp/PgDn scroll · Ctrl-C quit";

const PLACEHOLDER: []const u8 = "Message haha...";

pub const PromptState = struct {
    allocator: std.mem.Allocator,
    input: tui.TextInputState,
    history: std.ArrayList([]const u8) = .empty,
    history_index: ?u64 = null,
    draft: []const u8 = "",
    hint: []const u8,
    submitted: ?[]const u8 = null,
    cancelled: bool = false,
    locked: bool = false,

    pub fn new(allocator: std.mem.Allocator, hint: []const u8) PromptState {
        return .{
            .allocator = allocator,
            .input = tui.TextInputState.multiline(allocator),
            .hint = allocator.dupe(u8, hint) catch "",
        };
    }

    pub fn deinit(self: *PromptState) void {
        self.allocator.free(self.hint);
        self.hint = "";
        for (self.history.items) |item| self.allocator.free(item);
        self.history.deinit(self.allocator);
        self.history = .empty;
        self.allocator.free(self.draft);
        self.draft = "";
        if (self.submitted) |submitted| self.allocator.free(submitted);
        self.submitted = null;
        self.input.deinit();
    }

    fn clearDraft(self: *PromptState) void {
        self.allocator.free(self.draft);
        self.draft = "";
    }

    pub fn setHint(self: *PromptState, hint: []const u8) !void {
        const copy = try self.allocator.dupe(u8, hint);
        self.allocator.free(self.hint);
        self.hint = copy;
    }

    pub fn setLocked(self: *PromptState, locked: bool) void {
        self.locked = locked;
    }

    /// Returns the pending submission (if any) and clears it. The slice is
    /// owned by the allocator the state was created with.
    pub fn takeSubmission(self: *PromptState) ?[]const u8 {
        const out = self.submitted;
        self.submitted = null;
        return out;
    }
};

pub fn boxHeight(s: *const PromptState, rows: u16) u16 {
    const max_content: u16 = if (rows > 5) rows - 5 else 1;
    const cap: u16 = if (max_content > MAX_INPUT_ROWS) MAX_INPUT_ROWS else max_content;
    const lines: u64 = s.input.lineCount();
    const cap64: u64 = @intCast(cap);
    const content_rows: u16 = if (lines > cap64)
        cap
    else if (lines > 0)
        @intCast(lines)
    else
        1;
    return content_rows + 2;
}

pub fn panelHeight(s: *const PromptState, rows: u16) u16 {
    return boxHeight(s, rows) + 2;
}

pub fn draw(comptime Msg: type, state: *PromptState, v: *tui.View(Msg)) void {
    const cols: u16 = v.width();
    const rows: u16 = v.height();
    const input_w: u16 = if (cols > 4) cols - 4 else 1;
    const box_h: u16 = boxHeight(state, rows);
    const content_rows: u16 = if (box_h > 2) box_h - 2 else 1;
    state.input.syncScroll(input_w, content_rows);
    v.openCol(.{ .width = .fill });
    tui.textInputThemed(v, "input", &state.input, PLACEHOLDER, .{
        .border = .Rounded,
        .padding = tui.Insets.x(1),
        .width = .fill,
        .height = tui.fixed(box_h),
    });
    v.end();
    v.textUntrusted(state.hint, .{ .dim = true, .width = .fill, .height = tui.fixed(1) });
    v.textUntrusted(KEYS_HINT, .{ .dim = true, .width = .fill, .height = tui.fixed(1) });
}

pub fn handleEvent(state: *PromptState, ev: terminal.Event, rx: []const u8) tui.Action {
    switch (ev) {
        .Key => |k| {
            if (tui.matchesChord(tui.chord('c', terminal.MOD_CTRL), ev)) {
                state.cancelled = true;
                return .Quit;
            }
            if (tui.matchesChord(tui.chord(terminal.KEY_UP, 0), ev)) {
                const pos = state.input.cursorCoords();
                if (pos.row == 0 and state.history.items.len > 0) {
                    recallPrevious(state) catch {};
                    return .Redraw;
                }
            }
            if (tui.matchesChord(tui.chord(terminal.KEY_DOWN, 0), ev)) {
                const pos = state.input.cursorCoords();
                const lines: u64 = state.input.lineCount();
                if (pos.row + 1 >= lines and state.history_index != null) {
                    recallNext(state) catch {};
                    return .Redraw;
                }
            }
            const key = tui.KeyEvent{ .code = k.code, .mods = k.mods, .kind = k.kind };
            return switch (state.input.handleKey(key)) {
                .Submit => submit(state) catch .None,
                .Cancel => cancel(state),
                .Changed => .Redraw,
                .None => .Redraw,
            };
        },
        .Paste => |p| {
            const raw = terminal.decodePaste(state.allocator, rx, p.span) catch return .Redraw;
            defer state.allocator.free(raw);
            _ = state.input.paste(raw) catch false;
            return .Redraw;
        },
        else => return .None,
    }
}

fn recallPrevious(s: *PromptState) !void {
    const count = s.history.items.len;
    if (count == 0) return;
    const last: usize = count - 1;
    if (s.history_index) |index| {
        if (index > 0) {
            const next = index - 1;
            s.history_index = next;
            try s.input.setText(s.history.items[@intCast(next)]);
        }
    } else {
        const draft_copy = try s.allocator.dupe(u8, s.input.text());
        s.allocator.free(s.draft);
        s.draft = draft_copy;
        s.history_index = @intCast(last);
        try s.input.setText(s.history.items[last]);
    }
}

fn recallNext(s: *PromptState) !void {
    const index = s.history_index orelse return;
    const count: u64 = @intCast(s.history.items.len);
    if (index + 1 < count) {
        const next = index + 1;
        s.history_index = next;
        try s.input.setText(s.history.items[@intCast(next)]);
    } else {
        const restored = s.draft;
        s.draft = "";
        s.history_index = null;
        defer s.allocator.free(restored);
        try s.input.setText(restored);
    }
}

fn submit(s: *PromptState) !tui.Action {
    if (s.locked) {
        return .None;
    }
    const trimmed = std.mem.trim(u8, s.input.text(), " \t\r\n");
    if (trimmed.len == 0) {
        return .None;
    }
    const history_copy = try s.allocator.dupe(u8, trimmed);
    errdefer s.allocator.free(history_copy);
    const submitted_copy = try s.allocator.dupe(u8, trimmed);
    errdefer s.allocator.free(submitted_copy);
    try s.history.append(s.allocator, history_copy);
    if (s.submitted) |old| s.allocator.free(old);
    s.submitted = submitted_copy;
    s.input.clear();
    s.history_index = null;
    s.clearDraft();
    return .Redraw;
}

fn cancel(s: *PromptState) tui.Action {
    if (s.input.isEmpty()) {
        s.cancelled = true;
        s.history_index = null;
        s.clearDraft();
        return .Quit;
    }
    s.input.clear();
    s.history_index = null;
    s.clearDraft();
    return .Redraw;
}

// ---------------------------------------------------------------------------
// Tests (ported one-for-one from Blood)
// ---------------------------------------------------------------------------

fn keyEvent(code: u32, mods: u8) terminal.Event {
    return .{ .Key = .{ .code = code, .mods = mods, .kind = terminal.KEY_PRESS } };
}

fn press(s: *PromptState, code: u32, mods: u8) tui.Action {
    const empty: [0]u8 = .{};
    return handleEvent(s, keyEvent(code, mods), &empty);
}

fn typeChar(s: *PromptState, code: u32) void {
    _ = press(s, code, 0);
}

fn drawPrompt(s: *PromptState, v: *tui.View(PromptMsg)) void {
    draw(PromptMsg, s, v);
}

test "prompt typing editing and undo redo" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    typeChar(&s, 'h');
    typeChar(&s, 'i');
    try std.testing.expectEqualStrings("hi", s.input.text());
    _ = press(&s, terminal.KEY_LEFT, 0);
    try std.testing.expectEqual(@as(u64, 1), s.input.caret());
    _ = press(&s, terminal.KEY_BACKSPACE, 0);
    try std.testing.expectEqualStrings("i", s.input.text());
    _ = press(&s, 'x', 0);
    try std.testing.expectEqualStrings("xi", s.input.text());
    _ = press(&s, terminal.KEY_DELETE, 0);
    try std.testing.expectEqualStrings("x", s.input.text());
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, terminal.KEY_RIGHT, 0));

    try s.input.setText("hello world");
    _ = press(&s, 'w', terminal.MOD_CTRL);
    try std.testing.expectEqualStrings("hello ", s.input.text());
    _ = press(&s, 'a', terminal.MOD_CTRL);
    _ = press(&s, 'k', terminal.MOD_CTRL);
    try std.testing.expectEqualStrings("", s.input.text());
    _ = press(&s, 'z', terminal.MOD_CTRL);
    try std.testing.expectEqualStrings("hello ", s.input.text());
    _ = press(&s, 'z', terminal.MOD_CTRL);
    try std.testing.expectEqualStrings("hello world", s.input.text());
    _ = press(&s, 'y', terminal.MOD_CTRL);
    try std.testing.expectEqualStrings("hello ", s.input.text());
}

test "prompt submit trims and ignores empty input" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    try std.testing.expect(press(&s, terminal.KEY_ENTER, 0) != tui.Action.Quit);
    try s.input.setText("   ");
    try std.testing.expect(press(&s, terminal.KEY_ENTER, 0) != tui.Action.Quit);
    try std.testing.expect(s.submitted == null);

    try s.input.setText("  hello  ");
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, terminal.KEY_ENTER, 0));
    try std.testing.expect(s.input.isEmpty());
    try std.testing.expectEqual(@as(usize, 1), s.history.items.len);
    try std.testing.expectEqualStrings("hello", s.history.items[0]);
    try std.testing.expect(s.history_index == null);
    const taken = s.takeSubmission();
    try std.testing.expect(taken != null);
    try std.testing.expectEqualStrings("hello", taken.?);
    try std.testing.expect(s.submitted == null);
}

test "prompt submit is ignored while locked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    try s.input.setText("hello");
    s.setLocked(true);
    try std.testing.expect(press(&s, terminal.KEY_ENTER, 0) != tui.Action.Quit);
    try std.testing.expect(s.submitted == null);
    try std.testing.expectEqualStrings("hello", s.input.text());
    try std.testing.expect(s.history.items.len == 0);
    s.setLocked(false);
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, terminal.KEY_ENTER, 0));
    const taken = s.takeSubmission();
    try std.testing.expect(taken != null);
    try std.testing.expectEqualStrings("hello", taken.?);
}

test "prompt multiline newline chords and enter submit full text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    try s.input.setText("one");
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, terminal.KEY_ENTER, terminal.MOD_SHIFT));
    try std.testing.expectEqualStrings("one\n", s.input.text());
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, terminal.KEY_ENTER, terminal.MOD_ALT));
    try std.testing.expectEqualStrings("one\n\n", s.input.text());
    typeChar(&s, 't');
    typeChar(&s, 'w');
    typeChar(&s, 'o');
    try std.testing.expectEqualStrings("one\n\ntwo", s.input.text());
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, terminal.KEY_ENTER, 0));
    const taken = s.takeSubmission();
    try std.testing.expect(taken != null);
    try std.testing.expectEqualStrings("one\n\ntwo", taken.?);
}

test "prompt history recall preserves draft and multiline movement stays inside" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    try s.input.setText("one");
    _ = press(&s, terminal.KEY_ENTER, 0);
    _ = s.takeSubmission();
    try s.input.setText("two");
    _ = press(&s, terminal.KEY_ENTER, 0);
    _ = s.takeSubmission();

    try s.input.setText("draft");
    _ = press(&s, terminal.KEY_UP, 0);
    try std.testing.expectEqualStrings("two", s.input.text());
    _ = press(&s, terminal.KEY_UP, 0);
    try std.testing.expectEqualStrings("one", s.input.text());
    _ = press(&s, terminal.KEY_UP, 0);
    try std.testing.expectEqualStrings("one", s.input.text());
    _ = press(&s, terminal.KEY_DOWN, 0);
    try std.testing.expectEqualStrings("two", s.input.text());
    _ = press(&s, terminal.KEY_DOWN, 0);
    try std.testing.expectEqualStrings("draft", s.input.text());
    try std.testing.expect(s.history_index == null);

    try s.input.setText("aa\nbb");
    _ = press(&s, terminal.KEY_UP, 0);
    try std.testing.expectEqualStrings("aa\nbb", s.input.text());
    try std.testing.expectEqual(@as(u64, 2), s.input.caret());
    _ = press(&s, terminal.KEY_DOWN, 0);
    try std.testing.expectEqualStrings("aa\nbb", s.input.text());
    try std.testing.expectEqual(@as(u64, 5), s.input.caret());
}

test "prompt paste sanitizes terminal hazards" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    const raw = "x\x1b[31my\nz";
    const span = terminal.Span{ .off = 0, .len = @intCast(raw.len) };
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, .{ .Paste = .{ .span = span } }, raw));
    try std.testing.expectEqualStrings("xy\nz", s.input.text());
    const plain = "TAIL";
    const plain_span = terminal.Span{ .off = 0, .len = @intCast(plain.len) };
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, .{ .Paste = .{ .span = plain_span } }, plain));
    try std.testing.expectEqualStrings("xy\nzTAIL", s.input.text());
}

test "prompt escape clears then cancels and ctrl-c quits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    try s.input.setText("abc");
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, terminal.KEY_ESCAPE, 0));
    try std.testing.expect(s.input.isEmpty() and !s.cancelled);
    try std.testing.expectEqual(tui.Action.Quit, press(&s, terminal.KEY_ESCAPE, 0));
    try std.testing.expect(s.cancelled);

    var t = PromptState.new(a, "hint");
    try t.input.setText("abc");
    try std.testing.expectEqual(tui.Action.Quit, press(&t, 'c', terminal.MOD_CTRL));
    try std.testing.expect(t.cancelled);
}

test "prompt draw shows placeholder border text hint and scrolls long input" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "model/hint text");
    var app = tui.TestApp(PromptMsg).new(a, 60, 12);
    defer app.deinit();
    try app.drawWith(&s, drawPrompt);
    try std.testing.expect(app.contains("Message haha..."));
    try std.testing.expect(app.contains("model/hint text"));
    try std.testing.expect(std.mem.indexOf(u8, app.row(0), "╭") != null);

    try s.input.insert("hello");
    try app.drawWith(&s, drawPrompt);
    try std.testing.expect(app.contains("hello"));
    try std.testing.expect(!app.contains("Message haha..."));

    try s.input.setText("line0\nline1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9");
    try app.drawWith(&s, drawPrompt);
    try std.testing.expect(app.contains("line9"));
    try std.testing.expect(!app.contains("line0"));
    try std.testing.expect(app.contains("model/hint text"));
}

test "prompt owns hint history draft and submission" {
    const a = std.testing.allocator;
    var s = PromptState.new(a, "hint");
    defer s.deinit();

    try s.setHint("hint two");
    try s.setHint("hint three");
    try std.testing.expectEqualStrings("hint three", s.hint);

    try s.input.setText("first");
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, terminal.KEY_ENTER, 0));
    const taken_first = s.takeSubmission().?;
    a.free(taken_first);

    try s.input.setText("draft text");
    _ = press(&s, terminal.KEY_UP, 0);
    try std.testing.expectEqualStrings("first", s.input.text());
    _ = press(&s, terminal.KEY_DOWN, 0);
    try std.testing.expectEqualStrings("draft text", s.input.text());

    try s.input.setText("second");
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, terminal.KEY_ENTER, 0));
    const taken_second = s.takeSubmission().?;
    a.free(taken_second);

    try s.input.setText("abc");
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, terminal.KEY_ESCAPE, 0));
    try s.input.insert("tail");
}
