//! Prompt widget state and event handling. Ported from the Blood
//! `haha.prompt` module.

const std = @import("std");
const vaxis = @import("vaxis");
const input = @import("input.zig");
const tui = @import("tui.zig");

pub const PromptMsg = enum { Noop };

const MAX_INPUT_ROWS: u16 = 6;
const KEYS_HINT: []const u8 = "Enter send · Shift+Enter newline · Tab/Ctrl+O blocks · PgUp/PgDn scroll · Ctrl-C quit";

const PLACEHOLDER: []const u8 = "Message haha...";

pub const PromptState = struct {
    allocator: std.mem.Allocator,
    input: input.TextInputState,
    history: std.ArrayList([]const u8) = .empty,
    history_index: ?u64 = null,
    draft: []const u8 = "",
    hint: []const u8,
    hint_prefix_len: usize = 0,
    hint_prefix_plan: bool = false,
    submitted: ?[]const u8 = null,
    cancelled: bool = false,
    locked: bool = false,

    pub fn new(allocator: std.mem.Allocator, hint: []const u8) PromptState {
        return .{
            .allocator = allocator,
            .input = input.TextInputState.multiline(allocator),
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
        self.hint_prefix_len = 0;
        self.hint_prefix_plan = false;
    }

    pub fn setHintWithPrefix(self: *PromptState, hint: []const u8, prefix_len: usize) !void {
        const copy = try self.allocator.dupe(u8, hint);
        self.allocator.free(self.hint);
        self.hint = copy;
        self.hint_prefix_len = @min(prefix_len, copy.len);
        self.hint_prefix_plan = false;
    }

    /// Prefix styled with the plan-mode color instead of the yolo warning.
    pub fn setHintWithPlanPrefix(self: *PromptState, hint: []const u8, prefix_len: usize) !void {
        const copy = try self.allocator.dupe(u8, hint);
        self.allocator.free(self.hint);
        self.hint = copy;
        self.hint_prefix_len = @min(prefix_len, copy.len);
        self.hint_prefix_plan = true;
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

const SkipResult = struct { text: []const u8, pad: u64 };

fn skipColumns(line: []const u8, skip: u64, wm: vaxis.gwidth.Method) SkipResult {
    if (skip == 0) return .{ .text = line, .pad = 0 };
    var consumed: usize = 0;
    var col: u64 = 0;
    var it = vaxis.unicode.graphemeIterator(line);
    while (it.next()) |g| {
        if (col >= skip) break;
        const bytes = g.bytes(line);
        const raw = input.graphemeWidth(bytes, wm);
        const gw: u64 = if (raw == 0) 1 else raw;
        consumed = g.start + g.len;
        col += gw;
    }
    const pad: u64 = if (col > skip) col - skip else 0;
    return .{ .text = line[consumed..], .pad = pad };
}

pub fn draw(state: *PromptState, win: vaxis.Window, th: tui.Theme) void {
    const rows: u16 = win.height;
    const prompt_h: u16 = panelHeight(state, rows);
    const top: u16 = if (rows > prompt_h) rows - prompt_h else 0;
    drawAt(state, win, th, top);
}

pub fn drawAt(state: *PromptState, win: vaxis.Window, th: tui.Theme, top: u16) void {
    const cols: u16 = win.width;
    const rows: u16 = win.height;
    const box_h: u16 = boxHeight(state, rows);
    const input_w: u16 = if (cols > 4) cols - 4 else 1;
    const content_rows: u16 = if (box_h > 2) box_h - 2 else 1;
    const wm = win.screen.width_method;
    state.input.setWidthMethod(wm);
    state.input.syncScroll(input_w, content_rows);

    win.hideCursor();
    const box = win.child(.{
        .y_off = @intCast(top),
        .width = cols,
        .height = box_h,
        .border = .{
            .where = .all,
            .glyphs = .single_rounded,
            .style = th.border,
        },
    });
    const inner_w: u16 = if (box.width > 2) box.width - 2 else 0;
    const inner = box.child(.{
        .x_off = 1,
        .width = inner_w,
        .height = box.height,
    });

    const text_style = th.text;
    var placeholder_style = th.faint;
    placeholder_style.dim = true;

    if (state.input.isEmpty()) {
        if (PLACEHOLDER.len > 0) {
            tui.printRow(inner, 0, &.{.{ .text = PLACEHOLDER, .style = placeholder_style }});
        }
    } else {
        const total_lines = state.input.lineCount();
        const sy: u64 = state.input.scroll_y;
        const sx: u64 = state.input.scroll_x;
        var row: u16 = 0;
        while (row < inner.height) : (row += 1) {
            const line_idx = sy + @as(u64, row);
            if (line_idx >= total_lines) break;
            const line = state.input.lineSlice(line_idx);
            const vis = skipColumns(line, sx, wm);
            if (vis.text.len != 0) {
                if (vis.pad == 0) {
                    tui.printRow(inner, row, &.{.{ .text = vis.text, .style = text_style }});
                } else if (vis.pad < inner.width) {
                    const pad: u16 = @intCast(vis.pad);
                    const shifted = inner.child(.{
                        .x_off = pad,
                        .width = inner.width - pad,
                    });
                    tui.printRow(shifted, row, &.{.{ .text = vis.text, .style = text_style }});
                }
            }
        }
    }

    if (!state.locked) {
        const coords = state.input.cursorCoords();
        const sy: u64 = state.input.scroll_y;
        const sx: u64 = state.input.scroll_x;
        if (coords.row >= sy and coords.x >= sx) {
            const cx = coords.x - sx;
            const cy = coords.row - sy;
            if (cx < inner.width and cy < inner.height) {
                inner.showCursor(@intCast(cx), @intCast(cy));
            }
        }
    }

    const hint_style = vaxis.Style{ .dim = true };
    const hint_row = top + box_h;
    const prefix_len = @min(state.hint_prefix_len, state.hint.len);
    if (prefix_len == 0) {
        tui.printRow(win, hint_row, &.{.{ .text = state.hint, .style = hint_style }});
    } else {
        const prefix_style = if (state.hint_prefix_plan) th.mode_plan else th.yolo;
        tui.printRow(win, hint_row, &.{
            .{ .text = state.hint[0..prefix_len], .style = prefix_style },
            .{ .text = state.hint[prefix_len..], .style = hint_style },
        });
    }
    tui.printRow(win, hint_row + 1, &.{.{ .text = KEYS_HINT, .style = hint_style }});
}

pub fn handleEvent(state: *PromptState, ev: tui.Event) tui.Action {
    switch (ev) {
        .key_press => |key| {
            if (key.matches('c', .{ .ctrl = true })) {
                state.cancelled = true;
                return .Quit;
            }
            if (key.matches(vaxis.Key.up, .{})) {
                const pos = state.input.cursorCoords();
                if (pos.row == 0 and state.history.items.len > 0) {
                    recallPrevious(state) catch {};
                    return .Redraw;
                }
            }
            if (key.matches(vaxis.Key.down, .{})) {
                const pos = state.input.cursorCoords();
                const lines: u64 = state.input.lineCount();
                if (pos.row + 1 >= lines and state.history_index != null) {
                    recallNext(state) catch {};
                    return .Redraw;
                }
            }
            return switch (state.input.handleKey(key)) {
                .Submit => submit(state) catch .None,
                .Cancel => cancel(state),
                .Changed => .Redraw,
                .None => .Redraw,
            };
        },
        .paste => |raw| {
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

fn submitWithLock(s: *PromptState, allow_locked: bool) !tui.Action {
    if (s.locked and !allow_locked) {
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

fn submit(s: *PromptState) !tui.Action {
    return submitWithLock(s, false);
}

/// Submit the prompt even while the parent turn holds the lock (task tabs
/// steer their own sub-agent).
pub fn submitUnlocked(s: *PromptState) tui.Action {
    return submitWithLock(s, true) catch .None;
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

const MOD_SHIFT: u8 = 1;
const MOD_ALT: u8 = 2;
const MOD_CTRL: u8 = 4;

fn keyEvent(code: u21, mods_bits: u8) tui.Event {
    return .{ .key_press = .{ .codepoint = code, .mods = @bitCast(mods_bits) } };
}

fn press(s: *PromptState, code: u21, mods: u8) tui.Action {
    return handleEvent(s, keyEvent(code, mods));
}

fn typeChar(s: *PromptState, code: u21) void {
    _ = press(s, code, 0);
}

fn drawPrompt(s: *PromptState, win: vaxis.Window, th: tui.Theme, now: u64) void {
    _ = now;
    draw(s, win, th);
}

test "prompt typing editing and undo redo" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    typeChar(&s, 'h');
    typeChar(&s, 'i');
    try std.testing.expectEqualStrings("hi", s.input.text());
    _ = press(&s, vaxis.Key.left, 0);
    try std.testing.expectEqual(@as(u64, 1), s.input.caret());
    _ = press(&s, vaxis.Key.backspace, 0);
    try std.testing.expectEqualStrings("i", s.input.text());
    _ = press(&s, 'x', 0);
    try std.testing.expectEqualStrings("xi", s.input.text());
    _ = press(&s, vaxis.Key.delete, 0);
    try std.testing.expectEqualStrings("x", s.input.text());
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, vaxis.Key.right, 0));

    try s.input.setText("hello world");
    _ = press(&s, 'w', MOD_CTRL);
    try std.testing.expectEqualStrings("hello ", s.input.text());
    _ = press(&s, 'a', MOD_CTRL);
    _ = press(&s, 'k', MOD_CTRL);
    try std.testing.expectEqualStrings("", s.input.text());
    _ = press(&s, 'z', MOD_CTRL);
    try std.testing.expectEqualStrings("hello ", s.input.text());
    _ = press(&s, 'z', MOD_CTRL);
    try std.testing.expectEqualStrings("hello world", s.input.text());
    _ = press(&s, 'y', MOD_CTRL);
    try std.testing.expectEqualStrings("hello ", s.input.text());
}

test "prompt submit trims and ignores empty input" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    try std.testing.expect(press(&s, vaxis.Key.enter, 0) != tui.Action.Quit);
    try s.input.setText("   ");
    try std.testing.expect(press(&s, vaxis.Key.enter, 0) != tui.Action.Quit);
    try std.testing.expect(s.submitted == null);

    try s.input.setText("  hello  ");
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, vaxis.Key.enter, 0));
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
    try std.testing.expect(press(&s, vaxis.Key.enter, 0) != tui.Action.Quit);
    try std.testing.expect(s.submitted == null);
    try std.testing.expectEqualStrings("hello", s.input.text());
    try std.testing.expect(s.history.items.len == 0);
    s.setLocked(false);
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, vaxis.Key.enter, 0));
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
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, vaxis.Key.enter, MOD_SHIFT));
    try std.testing.expectEqualStrings("one\n", s.input.text());
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, vaxis.Key.enter, MOD_ALT));
    try std.testing.expectEqualStrings("one\n\n", s.input.text());
    typeChar(&s, 't');
    typeChar(&s, 'w');
    typeChar(&s, 'o');
    try std.testing.expectEqualStrings("one\n\ntwo", s.input.text());
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, vaxis.Key.enter, 0));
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
    _ = press(&s, vaxis.Key.enter, 0);
    _ = s.takeSubmission();
    try s.input.setText("two");
    _ = press(&s, vaxis.Key.enter, 0);
    _ = s.takeSubmission();

    try s.input.setText("draft");
    _ = press(&s, vaxis.Key.up, 0);
    try std.testing.expectEqualStrings("two", s.input.text());
    _ = press(&s, vaxis.Key.up, 0);
    try std.testing.expectEqualStrings("one", s.input.text());
    _ = press(&s, vaxis.Key.up, 0);
    try std.testing.expectEqualStrings("one", s.input.text());
    _ = press(&s, vaxis.Key.down, 0);
    try std.testing.expectEqualStrings("two", s.input.text());
    _ = press(&s, vaxis.Key.down, 0);
    try std.testing.expectEqualStrings("draft", s.input.text());
    try std.testing.expect(s.history_index == null);

    try s.input.setText("aa\nbb");
    _ = press(&s, vaxis.Key.up, 0);
    try std.testing.expectEqualStrings("aa\nbb", s.input.text());
    try std.testing.expectEqual(@as(u64, 2), s.input.caret());
    _ = press(&s, vaxis.Key.down, 0);
    try std.testing.expectEqualStrings("aa\nbb", s.input.text());
    try std.testing.expectEqual(@as(u64, 5), s.input.caret());
}

test "prompt paste sanitizes terminal hazards" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    const raw = "x\x1b[31my\nz";
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, .{ .paste = raw }));
    try std.testing.expectEqualStrings("xy\nz", s.input.text());
    const plain = "TAIL";
    try std.testing.expectEqual(tui.Action.Redraw, handleEvent(&s, .{ .paste = plain }));
    try std.testing.expectEqualStrings("xy\nzTAIL", s.input.text());
}

test "prompt escape clears then cancels and ctrl-c quits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    try s.input.setText("abc");
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, vaxis.Key.escape, 0));
    try std.testing.expect(s.input.isEmpty() and !s.cancelled);
    try std.testing.expectEqual(tui.Action.Quit, press(&s, vaxis.Key.escape, 0));
    try std.testing.expect(s.cancelled);

    var t = PromptState.new(a, "hint");
    try t.input.setText("abc");
    try std.testing.expectEqual(tui.Action.Quit, press(&t, 'c', MOD_CTRL));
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
    try std.testing.expect(std.mem.indexOf(u8, app.row(7), "╭") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.row(8), "Message haha...") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.row(9), "╰") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.row(10), "model/hint text") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.row(11), "Enter send") != null);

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

test "prompt draw keeps a blank column when scrolling into a wide grapheme" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    try s.input.setText("中abc");
    var app = tui.TestApp(PromptMsg).new(a, 9, 12);
    defer app.deinit();
    try app.drawWith(&s, drawPrompt);
    const input_row = app.row(8);
    try std.testing.expect(std.mem.indexOf(u8, input_row, " abc") != null);
    try std.testing.expect(std.mem.indexOf(u8, input_row, "中") == null);
    const abc_idx = std.mem.indexOf(u8, input_row, "abc").?;
    try std.testing.expectEqual(@as(u8, ' '), input_row[abc_idx - 1]);
    try std.testing.expect(app.screen.cursor_vis);
    try std.testing.expectEqual(@as(u16, 6), app.screen.cursor.col);
    try std.testing.expectEqual(@as(u16, 8), app.screen.cursor.row);
}

test "prompt draw renders tabs as one column space" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    try s.input.setText("a\tb");
    var app = tui.TestApp(PromptMsg).new(a, 20, 12);
    defer app.deinit();
    try app.drawWith(&s, drawPrompt);
    try std.testing.expect(std.mem.indexOf(u8, app.row(8), "a b") != null);
    try std.testing.expect(app.screen.cursor_vis);
    try std.testing.expectEqual(@as(u16, 5), app.screen.cursor.col);
    try std.testing.expectEqual(@as(u16, 8), app.screen.cursor.row);
}

test "prompt hint styles prefix and resets with plain hint" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = PromptState.new(a, "hint");
    try s.setHintWithPrefix("yolo · model/hint text", "yolo".len);
    try std.testing.expectEqual(@as(usize, 4), s.hint_prefix_len);
    var app = tui.TestApp(PromptMsg).new(a, 60, 12);
    defer app.deinit();
    try app.drawWith(&s, drawPrompt);
    try std.testing.expect(app.contains("yolo · model/hint text"));
    const th = app.theme;
    try std.testing.expect(vaxis.Color.eql(th.yolo.fg, app.styleAt(0, 10).fg));
    try std.testing.expect(!app.styleAt(0, 10).dim);
    try std.testing.expect(app.styleAt(5, 10).dim);
    try std.testing.expect(!vaxis.Color.eql(th.yolo.fg, app.styleAt(5, 10).fg));

    try s.setHint("plain model/hint text");
    try std.testing.expectEqual(@as(usize, 0), s.hint_prefix_len);
    try app.drawWith(&s, drawPrompt);
    try std.testing.expect(app.contains("plain model/hint text"));
    try std.testing.expect(app.styleAt(0, 10).dim);
    try std.testing.expect(!vaxis.Color.eql(th.yolo.fg, app.styleAt(0, 10).fg));
}

test "prompt owns hint history draft and submission" {
    const a = std.testing.allocator;
    var s = PromptState.new(a, "hint");
    defer s.deinit();

    try s.setHint("hint two");
    try s.setHint("hint three");
    try std.testing.expectEqualStrings("hint three", s.hint);

    try s.input.setText("first");
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, vaxis.Key.enter, 0));
    const taken_first = s.takeSubmission().?;
    a.free(taken_first);

    try s.input.setText("draft text");
    _ = press(&s, vaxis.Key.up, 0);
    try std.testing.expectEqualStrings("first", s.input.text());
    _ = press(&s, vaxis.Key.down, 0);
    try std.testing.expectEqualStrings("draft text", s.input.text());

    try s.input.setText("second");
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, vaxis.Key.enter, 0));
    const taken_second = s.takeSubmission().?;
    a.free(taken_second);

    try s.input.setText("abc");
    try std.testing.expectEqual(tui.Action.Redraw, press(&s, vaxis.Key.escape, 0));
    try s.input.insert("tail");
}
