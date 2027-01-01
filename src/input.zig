const std = @import("std");
const vaxis = @import("vaxis");
const textlib = @import("text.zig");

pub const InputAction = enum { None, Changed, Submit, Cancel };

pub const CursorCoords = struct { x: u64, row: u64 };

/// Cell width of a single grapheme cluster under vaxis `method`.
pub fn graphemeWidth(bytes: []const u8, method: vaxis.gwidth.Method) u64 {
    if (bytes.len == 0) return 0;
    if (bytes.len == 1 and bytes[0] == '\t') return 1;
    return vaxis.gwidth.gwidth(bytes, method);
}

/// Cell width of `text[start..end]` under vaxis `method`.
pub fn rangeWidth(text: []const u8, start: usize, end: usize, method: vaxis.gwidth.Method) u64 {
    const clamped_end = @min(end, text.len);
    if (start >= clamped_end) return 0;
    const slice = text[start..clamped_end];
    var total: u64 = 0;
    var it = vaxis.unicode.graphemeIterator(slice);
    while (it.next()) |g| {
        total += graphemeWidth(g.bytes(slice), method);
    }
    return total;
}

pub const TextInputState = struct {
    allocator: std.mem.Allocator,
    buf: []u8,
    caret_pos: u64 = 0,
    allow_multiline: bool = true,
    undo: std.ArrayList(Snapshot) = .empty,
    redo: std.ArrayList(Snapshot) = .empty,
    scroll_x: u32 = 0,
    scroll_y: u32 = 0,
    last_view_w: u16 = 0,
    last_view_h: u16 = 0,
    width_method: vaxis.gwidth.Method = .unicode,
    goal_col: ?u64 = null,

    const Snapshot = struct {
        text: []u8,
        caret: u64,
    };

    fn emptySlice() []u8 {
        return @constCast(&[_]u8{});
    }

    pub fn multiline(allocator: std.mem.Allocator) TextInputState {
        return .{ .allocator = allocator, .buf = emptySlice() };
    }

    fn freeSnapshots(self: *TextInputState, list: *std.ArrayList(Snapshot)) void {
        for (list.items) |snap| self.allocator.free(snap.text);
        list.deinit(self.allocator);
        list.* = .empty;
    }

    pub fn deinit(self: *TextInputState) void {
        self.allocator.free(self.buf);
        self.buf = emptySlice();
        self.freeSnapshots(&self.undo);
        self.freeSnapshots(&self.redo);
    }

    /// Current textlib. The slice is valid until the next mutation.
    pub fn text(self: *const TextInputState) []const u8 {
        return self.buf;
    }

    fn setBuf(self: *TextInputState, new_buf: []u8, new_caret: u64) void {
        self.allocator.free(self.buf);
        self.buf = new_buf;
        self.caret_pos = if (new_caret > new_buf.len) @intCast(new_buf.len) else new_caret;
    }

    pub fn setText(self: *TextInputState, new_text: []const u8) !void {
        const copy = try self.allocator.dupe(u8, new_text);
        self.allocator.free(self.buf);
        self.buf = copy;
        self.caret_pos = @intCast(copy.len);
        self.goal_col = null;
        self.scroll_x = 0;
        self.scroll_y = 0;
        self.freeSnapshots(&self.undo);
        self.freeSnapshots(&self.redo);
    }

    /// Clear text, caret, scroll and undo/redo history.
    pub fn clear(self: *TextInputState) void {
        self.allocator.free(self.buf);
        self.buf = emptySlice();
        self.caret_pos = 0;
        self.goal_col = null;
        self.scroll_x = 0;
        self.scroll_y = 0;
        self.freeSnapshots(&self.undo);
        self.freeSnapshots(&self.redo);
    }

    pub fn setWidthMethod(self: *TextInputState, method: vaxis.gwidth.Method) void {
        if (self.width_method != method) {
            self.width_method = method;
            self.goal_col = null;
        }
    }

    pub fn insert(self: *TextInputState, ins: []const u8) !void {
        if (ins.len == 0) return;
        _ = try self.editReplace(self.caret_pos, self.caret_pos, ins);
    }

    pub fn paste(self: *TextInputState, raw: []const u8) !bool {
        if (raw.len == 0) return false;
        const clean = try textlib.sanitize(self.allocator, raw);
        defer self.allocator.free(clean);
        if (clean.len == 0) return false;
        var owned: ?[]u8 = null;
        defer if (owned) |o| self.allocator.free(o);
        var ins: []const u8 = clean;
        if (!self.allow_multiline) {
            const flat = try flattenSingleLine(self.allocator, clean);
            owned = flat;
            ins = flat;
        }
        return try self.editReplace(self.caret_pos, self.caret_pos, ins);
    }

    pub fn caret(self: *const TextInputState) u64 {
        return @min(self.caret_pos, @as(u64, @intCast(self.buf.len)));
    }

    pub fn lineCount(self: *const TextInputState) u64 {
        return 1 + @as(u64, @intCast(std.mem.count(u8, self.buf, "\n")));
    }

    pub fn isEmpty(self: *const TextInputState) bool {
        return self.buf.len == 0;
    }

    pub fn undoLen(self: *const TextInputState) u64 {
        return @intCast(self.undo.items.len);
    }

    pub fn redoLen(self: *const TextInputState) u64 {
        return @intCast(self.redo.items.len);
    }

    pub fn cursorCoords(self: *const TextInputState) CursorCoords {
        const p: usize = @intCast(@min(self.caret_pos, self.buf.len));
        const row: u64 = @intCast(std.mem.count(u8, self.buf[0..p], "\n"));
        var line_start: usize = 0;
        if (row != 0) {
            if (std.mem.lastIndexOfScalar(u8, self.buf[0..p], '\n')) |idx| line_start = idx + 1;
        }
        const x = rangeWidth(self.buf, line_start, p, self.width_method);
        return .{ .x = x, .row = row };
    }

    fn editReplace(self: *TextInputState, start_u: u64, end_u: u64, repl: []const u8) !bool {
        const len: usize = self.buf.len;
        var start: usize = @intCast(@min(@min(start_u, end_u), @as(u64, @intCast(len))));
        var end: usize = @intCast(@min(@max(start_u, end_u), @as(u64, @intCast(len))));
        if (start > end) std.mem.swap(usize, &start, &end);
        if (start == end and repl.len == 0) return false;

        const new_len = len - (end - start) + repl.len;
        const new_buf = try self.allocator.alloc(u8, new_len);
        errdefer self.allocator.free(new_buf);
        @memcpy(new_buf[0..start], self.buf[0..start]);
        @memcpy(new_buf[start .. start + repl.len], repl);
        @memcpy(new_buf[start + repl.len ..], self.buf[end..]);

        try self.undo.ensureUnusedCapacity(self.allocator, 1);
        self.freeSnapshots(&self.redo);
        self.undo.appendAssumeCapacity(.{ .text = self.buf, .caret = self.caret_pos });
        self.buf = new_buf;
        self.caret_pos = @intCast(start + repl.len);
        self.goal_col = null;
        return true;
    }

    fn editAction(self: *TextInputState, start: u64, end: u64, repl: []const u8) InputAction {
        const changed = self.editReplace(start, end, repl) catch return .None;
        return if (changed) .Changed else .None;
    }

    fn stepHistory(self: *TextInputState, is_redo: bool) bool {
        const from = if (is_redo) &self.redo else &self.undo;
        const to = if (is_redo) &self.undo else &self.redo;
        if (from.items.len == 0) return false;
        to.ensureUnusedCapacity(self.allocator, 1) catch return false;
        const snap = from.pop().?;
        to.appendAssumeCapacity(.{ .text = self.buf, .caret = self.caret_pos });
        self.buf = snap.text;
        self.caret_pos = @min(snap.caret, @as(u64, @intCast(self.buf.len)));
        self.goal_col = null;
        return true;
    }

    // ---- line/grapheme/word helpers ---------------------------------------

    const LineBounds = struct { start: usize, content_end: usize, nl: usize };

    fn clampCaret(self: *const TextInputState, at: usize) usize {
        return @min(at, self.buf.len);
    }

    fn lineBoundsAt(self: *const TextInputState, at: usize) LineBounds {
        const s = self.buf;
        const p = @min(at, s.len);
        var start: usize = p;
        while (start > 0 and s[start - 1] != '\n') start -= 1;
        var nl: usize = p;
        while (nl < s.len and s[nl] != '\n') nl += 1;
        var content_end: usize = nl;
        if (content_end > start and s[content_end - 1] == '\r') content_end -= 1;
        return .{ .start = start, .content_end = content_end, .nl = nl };
    }

    fn lineStartOf(self: *const TextInputState, at: usize) usize {
        var start: usize = @min(at, self.buf.len);
        while (start > 0 and self.buf[start - 1] != '\n') start -= 1;
        return start;
    }

    /// Line text without its trailing newline, for rendering. Out of range -> "".
    pub fn lineSlice(self: *const TextInputState, line_index: u64) []const u8 {
        const s = self.buf;
        var cur: u64 = 0;
        var start: usize = 0;
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\n') {
                if (cur == line_index) return trimCr(s[start..i]);
                cur += 1;
                start = i + 1;
            }
        }
        if (cur == line_index) return trimCr(s[start..]);
        return "";
    }

    fn trimCr(s: []const u8) []const u8 {
        if (s.len > 0 and s[s.len - 1] == '\r') return s[0 .. s.len - 1];
        return s;
    }

    fn nextGrapheme(s: []const u8, p_raw: usize) usize {
        if (p_raw >= s.len) return s.len;
        const n = textlib.firstGraphemeLen(s[p_raw..]);
        const step: usize = @intCast(@max(@as(u64, 1), n));
        return @min(s.len, p_raw + step);
    }

    fn prevGrapheme(s: []const u8, p_raw: usize) usize {
        const p = @min(p_raw, s.len);
        if (p == 0) return 0;
        var i: usize = 0;
        while (i < p) {
            const nxt = nextGrapheme(s, i);
            if (nxt >= p) return i;
            i = nxt;
        }
        return p;
    }

    fn scalarAt(s: []const u8, at: usize) u32 {
        if (at >= s.len) return 0;
        const b0 = s[at];
        if (b0 < 0x80) return b0;
        var len: usize = 0;
        var cp: u32 = 0;
        if (b0 >= 0xC2 and b0 <= 0xDF) {
            len = 2;
            cp = b0 & 0x1F;
        } else if (b0 >= 0xE0 and b0 <= 0xEF) {
            len = 3;
            cp = b0 & 0x0F;
        } else if (b0 >= 0xF0 and b0 <= 0xF4) {
            len = 4;
            cp = b0 & 0x07;
        } else return b0;
        if (at + len > s.len) return b0;
        var i: usize = 1;
        while (i < len) : (i += 1) {
            const b = s[at + i];
            if ((b & 0xC0) != 0x80) return b0;
            cp = (cp << 6) | (b & 0x3F);
        }
        return cp;
    }

    fn isSpaceCp(c: u32) bool {
        return c == 32 or c == 9 or c == 10 or c == 13 or c == 11 or c == 12 or
            c == 0x85 or c == 0xA0 or c == 0x1680 or (c >= 0x2000 and c <= 0x200A) or
            c == 0x2028 or c == 0x2029 or c == 0x202F or c == 0x205F or c == 0x3000;
    }

    fn isWordCp(c: u32) bool {
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_') return true;
        if (c < 128) return false;
        if (isSpaceCp(c)) return false;
        if ((c >= 0x2000 and c <= 0x206F) or (c >= 0x2190 and c <= 0x2BFF) or
            (c >= 0x3000 and c <= 0x303F) or (c >= 0x1F000 and c <= 0x1FAFF)) return false;
        return true;
    }

    fn charClassAt(s: []const u8, at: usize) u8 {
        if (at >= s.len) return 0;
        const c = scalarAt(s, at);
        if (isSpaceCp(c)) return 1;
        if (isWordCp(c)) return 2;
        return 3;
    }

    fn prevWord(s: []const u8, at: usize) usize {
        var p = @min(at, s.len);
        while (p > 0) {
            const q = prevGrapheme(s, p);
            if (charClassAt(s, q) != 1) break;
            p = q;
        }
        if (p == 0) return 0;
        const q0 = prevGrapheme(s, p);
        const cls = charClassAt(s, q0);
        while (p > 0) {
            const q = prevGrapheme(s, p);
            if (charClassAt(s, q) != cls) break;
            p = q;
        }
        return p;
    }

    fn nextWord(s: []const u8, at: usize) usize {
        const n = s.len;
        var p = @min(at, n);
        while (p < n) {
            if (charClassAt(s, p) != 1) break;
            p = nextGrapheme(s, p);
        }
        if (p >= n) return n;
        const cls = charClassAt(s, p);
        while (p < n) {
            if (charClassAt(s, p) != cls) break;
            p = nextGrapheme(s, p);
        }
        return p;
    }

    fn colToOffset(s: []const u8, start: usize, end: usize, target_col: u64, wm: vaxis.gwidth.Method) usize {
        var pos = start;
        var col: u64 = 0;
        while (pos < end) {
            if (col >= target_col) break;
            const nxt = @min(nextGrapheme(s, pos), end);
            const w = rangeWidth(s, pos, nxt, wm);
            if (col + w > target_col) break;
            col += w;
            pos = nxt;
        }
        return pos;
    }

    fn moveLeft(self: *TextInputState, word: bool) void {
        const p = self.clampCaret(@intCast(self.caret_pos));
        self.caret_pos = @intCast(if (word) prevWord(self.buf, p) else if (p == 0) 0 else prevGrapheme(self.buf, p));
        self.goal_col = null;
    }

    fn moveRight(self: *TextInputState, word: bool) void {
        const p = self.clampCaret(@intCast(self.caret_pos));
        self.caret_pos = @intCast(if (word) nextWord(self.buf, p) else nextGrapheme(self.buf, p));
        self.goal_col = null;
    }

    fn moveHome(self: *TextInputState) void {
        const p = self.clampCaret(@intCast(self.caret_pos));
        self.caret_pos = @intCast(if (self.allow_multiline) self.lineStartOf(p) else 0);
        self.goal_col = null;
    }

    fn moveEnd(self: *TextInputState) void {
        const p = self.clampCaret(@intCast(self.caret_pos));
        if (self.allow_multiline) {
            const b = self.lineBoundsAt(p);
            self.caret_pos = @intCast(b.content_end);
        } else {
            self.caret_pos = @intCast(self.buf.len);
        }
        self.goal_col = null;
    }

    fn moveVertical(self: *TextInputState, up: bool) bool {
        const p = self.clampCaret(@intCast(self.caret_pos));
        const b = self.lineBoundsAt(p);
        if (up and b.start == 0) return false;
        if (!up and b.nl >= self.buf.len) return false;
        const col = self.goal_col orelse rangeWidth(self.buf, b.start, p, self.width_method);
        if (up) {
            const prev_nl = b.start - 1;
            const prev_start = self.lineStartOf(prev_nl);
            const prev_ce = if (prev_nl > prev_start and self.buf[prev_nl - 1] == '\r') prev_nl - 1 else prev_nl;
            self.caret_pos = @intCast(colToOffset(self.buf, prev_start, prev_ce, col, self.width_method));
        } else {
            const next_start = b.nl + 1;
            const nb = self.lineBoundsAt(next_start);
            self.caret_pos = @intCast(colToOffset(self.buf, next_start, nb.content_end, col, self.width_method));
        }
        self.goal_col = col;
        return true;
    }

    fn backspace(self: *TextInputState) InputAction {
        const p = self.clampCaret(@intCast(self.caret_pos));
        if (p == 0) return .None;
        const q = prevGrapheme(self.buf, p);
        return self.editAction(@intCast(q), @intCast(p), "");
    }

    fn deleteForward(self: *TextInputState) InputAction {
        const p = self.clampCaret(@intCast(self.caret_pos));
        if (p >= self.buf.len) return .None;
        const q = nextGrapheme(self.buf, p);
        return self.editAction(@intCast(p), @intCast(q), "");
    }

    fn killToEnd(self: *TextInputState) InputAction {
        const p = self.clampCaret(@intCast(self.caret_pos));
        const b = self.lineBoundsAt(p);
        const end: usize = if (p < b.content_end) b.content_end else if (b.nl < self.buf.len) b.nl + 1 else b.content_end;
        if (end <= p) return .None;
        return self.editAction(@intCast(p), @intCast(end), "");
    }

    fn killToStart(self: *TextInputState) InputAction {
        const p = self.clampCaret(@intCast(self.caret_pos));
        const start = self.lineStartOf(p);
        if (start >= p) return .None;
        return self.editAction(@intCast(start), @intCast(p), "");
    }

    fn killWord(self: *TextInputState) InputAction {
        const p = self.clampCaret(@intCast(self.caret_pos));
        const target = prevWord(self.buf, p);
        if (target >= p) return .None;
        return self.editAction(@intCast(target), @intCast(p), "");
    }

    fn isPrintableScalar(cp: u32) bool {
        if (cp < 0x20 or cp == 0x7f or cp > 0x10FFFF) return false;
        if (cp >= 0x80 and textlib.isHazardScalar(cp)) return false;
        if (cp >= 0xD800 and cp <= 0xDFFF) return false;
        if (cp >= 0xE000 and cp <= 0xF8FF) return false;
        return true;
    }

    fn insertableText(raw: []const u8) bool {
        if (raw.len == 0) return false;
        const view = std.unicode.Utf8View.init(raw) catch return false;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            if (!isPrintableScalar(cp)) return false;
        }
        return true;
    }

    fn encodeScalar(cp: u32, out: *[4]u8) []const u8 {
        if (cp <= 0x7F) {
            out[0] = @intCast(cp);
            return out[0..1];
        }
        if (cp <= 0x7FF) {
            out[0] = @intCast(0xC0 | (cp >> 6));
            out[1] = @intCast(0x80 | (cp & 0x3F));
            return out[0..2];
        }
        if (cp <= 0xFFFF) {
            out[0] = @intCast(0xE0 | (cp >> 12));
            out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
            out[2] = @intCast(0x80 | (cp & 0x3F));
            return out[0..3];
        }
        out[0] = @intCast(0xF0 | (cp >> 18));
        out[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
        out[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[3] = @intCast(0x80 | (cp & 0x3F));
        return out[0..4];
    }

    pub fn handleKey(self: *TextInputState, key: vaxis.Key) InputAction {
        // Escape: clear non-empty input, cancel when already empty.
        if (key.matches(vaxis.Key.escape, .{})) {
            if (self.buf.len == 0) return .Cancel;
            self.clear();
            return .Changed;
        }

        if (key.matches(vaxis.Key.enter, .{})) {
            return .Submit;
        }
        if (key.matches(vaxis.Key.enter, .{ .shift = true }) or
            key.matches(vaxis.Key.enter, .{ .alt = true }))
        {
            if (!self.allow_multiline) return .Submit;
            return self.editAction(self.caret_pos, self.caret_pos, "\n");
        }

        if (key.matches('j', .{ .ctrl = true })) {
            if (self.allow_multiline) return self.editAction(self.caret_pos, self.caret_pos, "\n");
            return .None;
        }

        if (key.mods.ctrl and !key.mods.alt and !key.mods.super and !key.mods.hyper and !key.mods.meta) {
            if (key.matches('z', .{ .ctrl = true, .shift = true })) {
                return if (self.stepHistory(true)) .Changed else .None;
            }
            if (key.matches('z', .{ .ctrl = true })) {
                return if (self.stepHistory(false)) .Changed else .None;
            }
            if (!key.mods.shift) {
                if (key.matches('a', .{ .ctrl = true })) {
                    self.moveHome();
                    return .None;
                }
                if (key.matches('e', .{ .ctrl = true })) {
                    self.moveEnd();
                    return .None;
                }
                if (key.matches('k', .{ .ctrl = true })) return self.killToEnd();
                if (key.matches('u', .{ .ctrl = true })) return self.killToStart();
                if (key.matches('w', .{ .ctrl = true })) return self.killWord();
                if (key.matches('y', .{ .ctrl = true })) {
                    return if (self.stepHistory(true)) .Changed else .None;
                }
            }
        }

        if (key.matches(vaxis.Key.left, .{})) {
            self.moveLeft(false);
            return .None;
        }
        if (key.matches(vaxis.Key.left, .{ .alt = true }) or
            key.matches(vaxis.Key.left, .{ .ctrl = true }) or
            key.matches(vaxis.Key.left, .{ .alt = true, .ctrl = true }))
        {
            self.moveLeft(true);
            return .None;
        }
        if (key.matches(vaxis.Key.right, .{})) {
            self.moveRight(false);
            return .None;
        }
        if (key.matches(vaxis.Key.right, .{ .alt = true }) or
            key.matches(vaxis.Key.right, .{ .ctrl = true }) or
            key.matches(vaxis.Key.right, .{ .alt = true, .ctrl = true }))
        {
            self.moveRight(true);
            return .None;
        }
        if (key.matches(vaxis.Key.up, .{})) {
            if (self.allow_multiline) _ = self.moveVertical(true);
            return .None;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            if (self.allow_multiline) _ = self.moveVertical(false);
            return .None;
        }
        if (key.matches(vaxis.Key.home, .{})) {
            self.moveHome();
            return .None;
        }
        if (key.matches(vaxis.Key.end, .{})) {
            self.moveEnd();
            return .None;
        }
        if (key.matches(vaxis.Key.backspace, .{})) return self.backspace();
        if (key.matches(vaxis.Key.delete, .{})) return self.deleteForward();

        if (!key.mods.ctrl and !key.mods.alt and !key.mods.super and !key.mods.hyper and !key.mods.meta) {
            if (key.text) |raw| {
                if (raw.len > 0) {
                    if (insertableText(raw)) return self.editAction(self.caret_pos, self.caret_pos, raw);
                    return .None;
                }
            }
            const cp: u32 = @intCast(key.codepoint);
            if (isPrintableScalar(cp)) {
                var tmp: [4]u8 = undefined;
                const s = encodeScalar(cp, &tmp);
                return self.editAction(self.caret_pos, self.caret_pos, s);
            }
        }
        return .None;
    }
    /// Adjust scroll_x / scroll_y so the caret stays inside a width × rows viewport.
    pub fn syncScroll(self: *TextInputState, width: u16, rows: u16) void {
        self.last_view_w = width;
        self.last_view_h = rows;
        const w: u64 = if (width == 0) 1 else width;
        const h: u64 = if (rows == 0) 1 else rows;
        const p = self.clampCaret(@intCast(self.caret_pos));
        const b = self.lineBoundsAt(p);
        const coords = self.cursorCoords();
        const x = coords.x;
        const y = coords.row;

        var caret_w: u64 = 1;
        if (p < b.content_end) {
            const nxt = @min(nextGrapheme(self.buf, p), b.content_end);
            const cw = rangeWidth(self.buf, p, nxt, self.width_method);
            caret_w = @max(@as(u64, 1), @min(cw, w));
        }
        const sx: u64 = self.scroll_x;
        const sy: u64 = self.scroll_y;
        const right_span: u64 = w - caret_w;
        var nx0: u64 = sx;
        if (x < sx) nx0 = x else if (x - sx > right_span) nx0 = x - right_span;
        var ny0: u64 = sy;
        if (y < sy) ny0 = y else if (y >= sy + h) ny0 = y - h + 1;

        const line_cols0: u64 = if (p >= b.content_end)
            x
        else
            rangeWidth(self.buf, b.start, b.content_end, self.width_method);
        const line_cols = @max(line_cols0, x);
        const max_sx: u64 = if (line_cols + 1 > w) line_cols + 1 - w else 0;
        const nx = @min(nx0, max_sx);

        const doc_lines = self.lineCount();
        const num_lines = @max(doc_lines, y + 1);
        const max_sy: u64 = if (num_lines > h) num_lines - h else 0;
        const ny = @min(ny0, max_sy);

        self.scroll_x = @intCast(@min(nx, @as(u64, std.math.maxInt(u32))));
        self.scroll_y = @intCast(@min(ny, @as(u64, std.math.maxInt(u32))));
    }
};

fn flattenSingleLine(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const b = s[i];
        if (b == '\r') continue;
        if (b == '\n') {
            try out.append(allocator, ' ');
        } else {
            try out.append(allocator, b);
        }
    }
    return out.toOwnedSlice(allocator);
}

const testing = std.testing;

const MOD_SHIFT: u8 = 1;
const MOD_ALT: u8 = 2;
const MOD_CTRL: u8 = 4;
const MOD_SUPER: u8 = 8;
const MOD_HYPER: u8 = 16;
const MOD_META: u8 = 32;

fn pressKey(s: *TextInputState, code: u21, mods_bits: u8) InputAction {
    return s.handleKey(.{ .codepoint = code, .mods = @bitCast(mods_bits) });
}

fn expectText(s: *const TextInputState, want: []const u8) !void {
    try testing.expectEqualStrings(want, s.text());
}

test "text input typing editing and undo redo (prompt sequence)" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();

    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'h', 0));
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'i', 0));
    try expectText(&s, "hi");
    try testing.expectEqual(InputAction.None, pressKey(&s, vaxis.Key.left, 0));
    try testing.expectEqual(@as(u64, 1), s.caret());
    try testing.expectEqual(InputAction.Changed, pressKey(&s, vaxis.Key.backspace, 0));
    try expectText(&s, "i");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'x', 0));
    try expectText(&s, "xi");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, vaxis.Key.delete, 0));
    try expectText(&s, "x");
    try testing.expectEqual(InputAction.None, pressKey(&s, vaxis.Key.right, 0));

    try s.setText("hello world");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'w', MOD_CTRL));
    try expectText(&s, "hello ");
    try testing.expectEqual(InputAction.None, pressKey(&s, 'a', MOD_CTRL));
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'k', MOD_CTRL));
    try expectText(&s, "");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'z', MOD_CTRL));
    try expectText(&s, "hello ");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'z', MOD_CTRL));
    try expectText(&s, "hello world");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'y', MOD_CTRL));
    try expectText(&s, "hello ");
}

test "text input unicode insert and grapheme backspace" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();

    try s.insert("ab");
    try s.insert("中");
    try s.insert("😀");
    try expectText(&s, "ab中😀");
    try testing.expectEqual(@as(u64, 9), s.caret());
    try testing.expectEqual(InputAction.Changed, pressKey(&s, vaxis.Key.backspace, 0));
    try expectText(&s, "ab中");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, vaxis.Key.backspace, 0));
    try expectText(&s, "ab");
    try testing.expectEqual(InputAction.None, s.handleKey(.{ .codepoint = vaxis.Key.f1 }));
    try s.setText("e\u{301}x");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, vaxis.Key.backspace, 0));
    try expectText(&s, "e\u{301}");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, vaxis.Key.backspace, 0));
    try expectText(&s, "");
    try testing.expectEqual(InputAction.None, pressKey(&s, vaxis.Key.backspace, 0));
}

test "text input left right graphemes and words" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try s.setText("a中😀b");
    try testing.expectEqual(@as(u64, 9), s.caret());
    _ = pressKey(&s, vaxis.Key.left, 0);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, vaxis.Key.left, 0);
    try testing.expectEqual(@as(u64, 4), s.caret());
    _ = pressKey(&s, vaxis.Key.left, 0);
    try testing.expectEqual(@as(u64, 1), s.caret());
    _ = pressKey(&s, vaxis.Key.right, 0);
    try testing.expectEqual(@as(u64, 4), s.caret());
    _ = pressKey(&s, vaxis.Key.right, 0);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, vaxis.Key.right, 0);
    try testing.expectEqual(@as(u64, 9), s.caret());

    try s.setText("foo bar baz");
    try testing.expectEqual(@as(u64, 11), s.caret());
    _ = pressKey(&s, vaxis.Key.left, MOD_ALT);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, vaxis.Key.left, MOD_CTRL);
    try testing.expectEqual(@as(u64, 4), s.caret());
    _ = pressKey(&s, vaxis.Key.left, MOD_ALT);
    try testing.expectEqual(@as(u64, 0), s.caret());
    _ = pressKey(&s, vaxis.Key.right, MOD_ALT);
    try testing.expectEqual(@as(u64, 3), s.caret());
    _ = pressKey(&s, vaxis.Key.right, MOD_CTRL);
    try testing.expectEqual(@as(u64, 7), s.caret());
    _ = pressKey(&s, vaxis.Key.right, MOD_ALT);
    try testing.expectEqual(@as(u64, 11), s.caret());
}

test "text input ctrl a e k u w and multiline line chords" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try s.setText("hello world");
    try testing.expectEqual(InputAction.None, pressKey(&s, 'a', MOD_CTRL));
    try testing.expectEqual(@as(u64, 0), s.caret());
    try testing.expectEqual(InputAction.None, pressKey(&s, 'e', MOD_CTRL));
    try testing.expectEqual(@as(u64, 11), s.caret());
    for (0..5) |_| _ = pressKey(&s, vaxis.Key.left, 0);
    try testing.expectEqual(@as(u64, 6), s.caret());
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'k', MOD_CTRL));
    try expectText(&s, "hello ");
    try testing.expectEqual(@as(u64, 6), s.caret());
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'u', MOD_CTRL));
    try expectText(&s, "");
    try testing.expectEqual(@as(u64, 0), s.caret());

    try s.setText("hello big world");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'w', MOD_CTRL));
    try expectText(&s, "hello big ");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'w', MOD_CTRL));
    try expectText(&s, "hello ");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'w', MOD_CTRL));
    try expectText(&s, "");
    try testing.expectEqual(InputAction.None, pressKey(&s, 'w', MOD_CTRL));

    try s.setText("one\ntwo\nthree");
    try testing.expectEqual(@as(u64, 13), s.caret());
    _ = pressKey(&s, 'a', MOD_CTRL);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, 'e', MOD_CTRL);
    try testing.expectEqual(@as(u64, 13), s.caret());
    _ = pressKey(&s, vaxis.Key.left, 0);
    _ = pressKey(&s, vaxis.Key.left, 0);
    _ = pressKey(&s, vaxis.Key.home, 0);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, vaxis.Key.end, 0);
    try testing.expectEqual(@as(u64, 13), s.caret());
    _ = pressKey(&s, 'a', MOD_CTRL);
    _ = pressKey(&s, vaxis.Key.left, 0);
    try testing.expectEqual(@as(u64, 7), s.caret());
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'k', MOD_CTRL));
    try expectText(&s, "one\ntwothree");
    try testing.expectEqual(@as(u64, 7), s.caret());
}

test "text input multiline enter newline and vertical movement" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try s.setText("ab");
    try testing.expectEqual(InputAction.Submit, pressKey(&s, vaxis.Key.enter, 0));
    try expectText(&s, "ab");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, vaxis.Key.enter, MOD_SHIFT));
    try expectText(&s, "ab\n");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, vaxis.Key.enter, MOD_ALT));
    try expectText(&s, "ab\n\n");

    try s.setText("aa\nbb");
    try testing.expectEqual(@as(u64, 5), s.caret());
    _ = pressKey(&s, vaxis.Key.up, 0);
    try testing.expectEqual(@as(u64, 2), s.caret());
    try expectText(&s, "aa\nbb");
    _ = pressKey(&s, vaxis.Key.down, 0);
    try testing.expectEqual(@as(u64, 5), s.caret());

    try s.setText("hello\nab\nworld");
    const c0 = s.cursorCoords();
    try testing.expectEqual(@as(u64, 5), c0.x);
    try testing.expectEqual(@as(u64, 2), c0.row);
    _ = pressKey(&s, vaxis.Key.up, 0);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, vaxis.Key.up, 0);
    try testing.expectEqual(@as(u64, 5), s.caret());
    _ = pressKey(&s, vaxis.Key.down, 0);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, vaxis.Key.down, 0);
    try testing.expectEqual(@as(u64, 14), s.caret());

    var w = TextInputState.multiline(testing.allocator);
    defer w.deinit();
    try w.setText("中x\nab");
    const wc = w.cursorCoords();
    try testing.expectEqual(@as(u64, 2), wc.x);
    try testing.expectEqual(@as(u64, 1), wc.row);
    _ = pressKey(&w, vaxis.Key.up, 0);
    try testing.expectEqual(@as(u64, 3), w.caret());
    _ = pressKey(&w, vaxis.Key.down, 0);
    try testing.expectEqual(@as(u64, 7), w.caret());
}

test "text input escape clears then cancels and modifier guards" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try s.setText("abc");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, vaxis.Key.escape, 0));
    try testing.expect(s.isEmpty());
    try testing.expectEqual(InputAction.Cancel, pressKey(&s, vaxis.Key.escape, 0));
    try testing.expectEqual(InputAction.None, pressKey(&s, vaxis.Key.escape, MOD_SHIFT));
    try testing.expectEqual(InputAction.Cancel, pressKey(&s, vaxis.Key.escape, 64 | 128));

    try s.setText("abc def");
    const p0 = s.caret();
    _ = pressKey(&s, vaxis.Key.left, 0);
    _ = pressKey(&s, vaxis.Key.left, 0);
    const p1 = s.caret();
    try testing.expect(p1 != p0);
    const bad = [_]u8{
        MOD_CTRL | 32,
        MOD_CTRL | 16,
        MOD_CTRL | MOD_SUPER,
        MOD_CTRL | MOD_ALT,
        MOD_CTRL | MOD_SHIFT,
    };
    for (bad) |m| {
        try testing.expectEqual(InputAction.None, pressKey(&s, 'u', m));
        try testing.expectEqual(InputAction.None, pressKey(&s, 'k', m));
        try testing.expectEqual(InputAction.None, pressKey(&s, 'w', m));
        try testing.expectEqual(InputAction.None, pressKey(&s, 'a', m));
        try testing.expectEqual(InputAction.None, pressKey(&s, 'e', m));
        try testing.expectEqual(InputAction.None, pressKey(&s, 'y', m));
    }
    try expectText(&s, "abc def");
    try testing.expectEqual(p1, s.caret());
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'u', MOD_CTRL));
    try expectText(&s, "ef");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'z', MOD_CTRL));
    try expectText(&s, "abc def");
    try testing.expectEqual(InputAction.None, pressKey(&s, 'z', MOD_CTRL | MOD_SHIFT | 32));
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'z', MOD_CTRL | MOD_SHIFT));
    try expectText(&s, "ef");

    // Deleting at boundaries does nothing.
    var e = TextInputState.multiline(testing.allocator);
    defer e.deinit();
    try testing.expectEqual(InputAction.None, pressKey(&e, vaxis.Key.backspace, 0));
    try testing.expectEqual(InputAction.None, pressKey(&e, vaxis.Key.delete, 0));
    try e.insert("x");
    _ = pressKey(&e, vaxis.Key.home, 0);
    try testing.expectEqual(InputAction.None, pressKey(&e, vaxis.Key.backspace, 0));
    _ = pressKey(&e, vaxis.Key.end, 0);
    try testing.expectEqual(InputAction.None, pressKey(&e, vaxis.Key.delete, 0));
}

test "text input paste sanitizes hazards and flattens" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    const raw = "x\x1b[31my\nz";
    try testing.expect(try s.paste(raw));
    try expectText(&s, "xy\nz");
    try testing.expect(try s.paste("TAIL"));
    try expectText(&s, "xy\nzTAIL");
    try testing.expect(!try s.paste(""));
    try testing.expect(!try s.paste("\x1b[2J\x07"));
}

test "text input undo redo stack semantics" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'a', 0));
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'b', 0));
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'c', 0));
    try expectText(&s, "abc");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'z', MOD_CTRL));
    try expectText(&s, "ab");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'z', MOD_CTRL));
    try expectText(&s, "a");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'y', MOD_CTRL));
    try expectText(&s, "ab");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'x', 0));
    try expectText(&s, "abx");
    try testing.expectEqual(InputAction.None, pressKey(&s, 'y', MOD_CTRL));
    try expectText(&s, "abx");
    // setText resets undo/redo.
    try s.setText("fresh");
    try testing.expectEqual(@as(u64, 0), s.undoLen());
    try testing.expectEqual(@as(u64, 0), s.redoLen());
    try testing.expectEqual(InputAction.None, pressKey(&s, 'z', MOD_CTRL));
    try expectText(&s, "fresh");
}

test "text input cursor coords vertical sticky goal column" {
    var gap = TextInputState.multiline(testing.allocator);
    defer gap.deinit();
    try gap.setText("hello\n\nworld");
    _ = pressKey(&gap, vaxis.Key.up, 0);
    try testing.expectEqual(@as(u64, 6), gap.caret());
    _ = pressKey(&gap, vaxis.Key.up, 0);
    try testing.expectEqual(@as(u64, 5), gap.caret());
    _ = pressKey(&gap, vaxis.Key.down, 0);
    try testing.expectEqual(@as(u64, 6), gap.caret());
    _ = pressKey(&gap, vaxis.Key.down, 0);
    try testing.expectEqual(@as(u64, 12), gap.caret());

    var top = TextInputState.multiline(testing.allocator);
    defer top.deinit();
    try top.setText("ab\nhello");
    _ = pressKey(&top, vaxis.Key.up, 0);
    try testing.expectEqual(@as(u64, 2), top.caret());
    _ = pressKey(&top, vaxis.Key.up, 0);
    try testing.expectEqual(@as(u64, 2), top.caret());
    _ = pressKey(&top, vaxis.Key.down, 0);
    try testing.expectEqual(@as(u64, 8), top.caret());

    var hl = TextInputState.multiline(testing.allocator);
    defer hl.deinit();
    try hl.setText("hello\nab\nworld");
    _ = pressKey(&hl, vaxis.Key.up, 0);
    _ = pressKey(&hl, vaxis.Key.left, 0);
    _ = pressKey(&hl, vaxis.Key.down, 0);
    try testing.expectEqual(@as(u64, 10), hl.caret());

    var hl0 = TextInputState.multiline(testing.allocator);
    defer hl0.deinit();
    try hl0.setText("\nhello");
    _ = pressKey(&hl0, vaxis.Key.up, 0);
    _ = pressKey(&hl0, vaxis.Key.left, 0);
    _ = pressKey(&hl0, vaxis.Key.down, 0);
    try testing.expectEqual(@as(u64, 1), hl0.caret());

    // setText clears the goal column.
    var st = TextInputState.multiline(testing.allocator);
    defer st.deinit();
    try st.setText("hello\nab\nworld");
    _ = pressKey(&st, vaxis.Key.up, 0);
    try st.setText("hello\nab");
    _ = pressKey(&st, vaxis.Key.up, 0);
    try testing.expectEqual(@as(u64, 2), st.caret());

    var wide = TextInputState.multiline(testing.allocator);
    defer wide.deinit();
    try wide.setText("abcde\n中中\n12345");
    _ = pressKey(&wide, vaxis.Key.left, 0);
    _ = pressKey(&wide, vaxis.Key.left, 0);
    try testing.expectEqual(@as(u64, 16), wide.caret());
    _ = pressKey(&wide, vaxis.Key.up, 0);
    try testing.expectEqual(@as(u64, 9), wide.caret());
    _ = pressKey(&wide, vaxis.Key.up, 0);
    try testing.expectEqual(@as(u64, 3), wide.caret());
    _ = pressKey(&wide, vaxis.Key.down, 0);
    try testing.expectEqual(@as(u64, 9), wide.caret());
    _ = pressKey(&wide, vaxis.Key.down, 0);
    try testing.expectEqual(@as(u64, 16), wide.caret());
}

test "text input crlf end and ctrl-k kill line terminator" {
    var cr = TextInputState.multiline(testing.allocator);
    defer cr.deinit();
    try cr.setText("ab\r\ncd");
    _ = pressKey(&cr, vaxis.Key.up, 0);
    _ = pressKey(&cr, vaxis.Key.end, 0);
    try testing.expectEqual(@as(u64, 2), cr.caret());
    _ = pressKey(&cr, vaxis.Key.left, 0);
    try testing.expectEqual(InputAction.Changed, pressKey(&cr, 'k', MOD_CTRL));
    try expectText(&cr, "a\r\ncd");
    try testing.expectEqual(InputAction.Changed, pressKey(&cr, 'k', MOD_CTRL));
    try expectText(&cr, "acd");
    try testing.expectEqual(InputAction.Changed, pressKey(&cr, 'z', MOD_CTRL));
    try expectText(&cr, "a\r\ncd");
}

test "text input sync scroll rows and columns" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try s.setText("line0\nline1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9");
    s.syncScroll(56, 6);
    try testing.expectEqual(@as(u32, 4), s.scroll_y);
    try testing.expectEqual(@as(u32, 0), s.scroll_x);

    try s.setText("0123456789");
    s.syncScroll(5, 1);
    try testing.expectEqual(@as(u32, 6), s.scroll_x);
    s.syncScroll(20, 1);
    try testing.expectEqual(@as(u32, 0), s.scroll_x);

    // Deleting shortens the line and clamps scroll back.
    try s.setText("0123456789");
    s.syncScroll(5, 1);
    for (0..4) |_| {
        _ = pressKey(&s, vaxis.Key.backspace, 0);
        s.syncScroll(5, 1);
    }
    try expectText(&s, "012345");
    try testing.expectEqual(@as(u32, 2), s.scroll_x);

    // Vertical scroll clamps on viewport growth.
    try s.setText("a\nb\nc\nd");
    s.syncScroll(10, 2);
    try testing.expectEqual(@as(u32, 2), s.scroll_y);
    s.syncScroll(10, 10);
    try testing.expectEqual(@as(u32, 0), s.scroll_y);

    // A wide grapheme at the right edge scrolls one column left.
    var w = TextInputState.multiline(testing.allocator);
    defer w.deinit();
    try w.setText("abc中");
    _ = pressKey(&w, vaxis.Key.home, 0);
    _ = pressKey(&w, vaxis.Key.right, 0);
    _ = pressKey(&w, vaxis.Key.right, 0);
    _ = pressKey(&w, vaxis.Key.right, 0);
    try testing.expectEqual(@as(u64, 3), w.caret());
    w.syncScroll(4, 1);
    try testing.expectEqual(@as(u32, 1), w.scroll_x);
}

test "text input line count and clear" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try testing.expectEqual(@as(u64, 1), s.lineCount());
    try s.setText("one");
    try testing.expectEqual(@as(u64, 1), s.lineCount());
    try s.setText("a\nb");
    try testing.expectEqual(@as(u64, 2), s.lineCount());
    s.clear();
    try testing.expect(s.isEmpty());
    try testing.expectEqual(@as(u64, 0), s.caret());
    try testing.expectEqual(@as(u64, 1), s.lineCount());
}

test "text input cursor coords use vaxis grapheme widths" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try s.setText("\u{0915}\u{094D}\u{0924}abc");
    try testing.expectEqual(@as(u64, 4), s.cursorCoords().x);
    s.setWidthMethod(.wcwidth);
    try testing.expectEqual(@as(u64, 5), s.cursorCoords().x);
}

test "text input tabs count as one column" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try s.setText("a\tb");
    try testing.expectEqual(@as(u64, 3), s.cursorCoords().x);
    s.syncScroll(3, 1);
    try testing.expectEqual(@as(u32, 1), s.scroll_x);
    _ = pressKey(&s, vaxis.Key.left, 0);
    try testing.expectEqual(@as(u64, 2), s.cursorCoords().x);
    _ = pressKey(&s, vaxis.Key.left, 0);
    try testing.expectEqual(@as(u64, 1), s.cursorCoords().x);
}

test "text input inserts key text and ctrl-j newline" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try testing.expectEqual(InputAction.Changed, s.handleKey(.{
        .codepoint = 'a',
        .mods = .{ .shift = true },
        .text = "A",
    }));
    try expectText(&s, "A");
    try testing.expectEqual(InputAction.None, s.handleKey(.{ .codepoint = 'x', .text = "x\x1b" }));
    try expectText(&s, "A");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'j', MOD_CTRL));
    try expectText(&s, "A\n");
}
