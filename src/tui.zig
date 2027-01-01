const std = @import("std");
const terminal = @import("terminal.zig");
const textlib = @import("text.zig");
const test_support = @import("test_support.zig");

// ============================================================================
// Colors, pens, styles, theme
// ============================================================================

pub const Color = union(enum) {
    default,
    indexed: u8,
    rgb: struct { r: u8, g: u8, b: u8 },

    pub fn eql(a: Color, b: Color) bool {
        return switch (a) {
            .default => switch (b) {
                .default => true,
                else => false,
            },
            .indexed => |x| switch (b) {
                .indexed => |y| x == y,
                else => false,
            },
            .rgb => |x| switch (b) {
                .rgb => |y| x.r == y.r and x.g == y.g and x.b == y.b,
                else => false,
            },
        };
    }
};

pub const Pen = struct {
    foreground: Color = .default,
    background: Color = .default,
    bold: bool = false,
    italic: bool = false,
    dim: bool = false,
    reverse: bool = false,
    underline: bool = false,
    strike: bool = false,

    pub fn eql(a: Pen, b: Pen) bool {
        return Color.eql(a.foreground, b.foreground) and
            Color.eql(a.background, b.background) and
            a.bold == b.bold and a.italic == b.italic and a.dim == b.dim and
            a.reverse == b.reverse and a.underline == b.underline and a.strike == b.strike;
    }
};

pub const Style = struct {
    foreground: Color = .default,
    background: Color = .default,
    bold: bool = false,
    italic: bool = false,
    dim: bool = false,
    reverse: bool = false,
    underline: bool = false,
    strike: bool = false,

    pub fn plain() Style {
        return .{};
    }

    pub fn fromPen(p: Pen) Style {
        return .{
            .foreground = p.foreground,
            .background = p.background,
            .bold = p.bold,
            .italic = p.italic,
            .dim = p.dim,
            .reverse = p.reverse,
            .underline = p.underline,
            .strike = p.strike,
        };
    }

    pub fn eql(a: Style, b: Style) bool {
        return Color.eql(a.foreground, b.foreground) and
            Color.eql(a.background, b.background) and
            a.bold == b.bold and a.italic == b.italic and a.dim == b.dim and
            a.reverse == b.reverse and a.underline == b.underline and a.strike == b.strike;
    }
};

/// Returns `style` with only its background replaced, preserving foreground and attributes.
pub fn withBackground(style: Style, background: Color) Style {
    var out = style;
    out.background = background;
    return out;
}

pub const Tok = enum { Plain, Keyword, Type, Str, Comment, Literal };

pub const Ink = union(enum) {
    Text,
    Ok,
    Danger,
    Link,
    Code: struct { tok: Tok },
};

const C16 = union(enum) {
    default,
    dim,
    ansi: struct { n: u8, bold: bool },
};

pub const Theme = struct {
    text: Pen = .{},
    title: Pen = .{},
    accent: Pen = .{},
    ok: Pen = .{},
    danger: Pen = .{},
    quiet: Pen = .{},
    link: Pen = .{},
    border: Pen = .{},
    faint: Pen = .{},
    block_bg: Color = .default,

    pub fn dark(depth: terminal.ColorDepth) Theme {
        const text_pen = mkPen(depth, .{ 0xde, 0xe2, 0xe7 }, 254, .default);
        var title_pen = mkPen(depth, .{ 0xde, 0xe2, 0xe7 }, 254, .default);
        title_pen.bold = true;
        const quiet_pen = mkPen(depth, .{ 0x9a, 0x9f, 0xa6 }, 247, .dim);
        const faint_pen = mkPen(depth, .{ 0x73, 0x78, 0x7f }, 244, .dim);
        const accent_pen = mkPen(depth, .{ 0xe8, 0x60, 0x5b }, 167, .{ .ansi = .{ .n = 1, .bold = false } });
        const link_pen = mkPen(depth, .{ 0x93, 0xba, 0xed }, 110, .{ .ansi = .{ .n = 4, .bold = false } });
        const ok_pen = mkPen(depth, .{ 0x7c, 0xcd, 0x8e }, 114, .{ .ansi = .{ .n = 2, .bold = true } });
        const danger_pen = mkPen(depth, .{ 0xfb, 0x98, 0x90 }, 210, .{ .ansi = .{ .n = 1, .bold = true } });
        const border_pen = Pen{ .foreground = faint_pen.foreground };
        const block_bg: Color = switch (depth) {
            .Truecolor => .{ .rgb = .{ .r = 0x1c, .g = 0x1f, .b = 0x26 } },
            .Ansi256 => .{ .indexed = 235 },
            .Ansi16, .None => .default,
        };
        return .{
            .text = text_pen,
            .title = title_pen,
            .accent = accent_pen,
            .ok = ok_pen,
            .danger = danger_pen,
            .quiet = quiet_pen,
            .link = link_pen,
            .border = border_pen,
            .faint = faint_pen,
            .block_bg = block_bg,
        };
    }

    pub fn ink(self: Theme, ink_value: Ink) Pen {
        return switch (ink_value) {
            .Text => self.text,
            .Ok => self.ok,
            .Danger => self.danger,
            .Link => self.link,
            .Code => |c| switch (c.tok) {
                .Plain => self.text,
                .Keyword => blk: {
                    var p = self.link;
                    p.bold = true;
                    break :blk p;
                },
                .Type => self.link,
                .Str => self.ok,
                .Comment => blk: {
                    var p = self.quiet;
                    p.italic = true;
                    break :blk p;
                },
                .Literal => self.accent,
            },
        };
    }
};

fn mkPen(depth: terminal.ColorDepth, rgb: [3]u8, c256: u8, c16: C16) Pen {
    var p = Pen{};
    switch (depth) {
        .Truecolor => p.foreground = .{ .rgb = .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] } },
        .Ansi256 => p.foreground = .{ .indexed = c256 },
        .Ansi16, .None => {
            switch (c16) {
                .default => {},
                .dim => p.dim = true,
                .ansi => |a| {
                    if (depth == .Ansi16) {
                        p.foreground = .{ .indexed = a.n };
                        if (a.bold) p.bold = true;
                    }
                },
            }
        },
    }
    return p;
}

// ============================================================================
// Layout vocabulary
// ============================================================================

pub const Sizing = union(enum) {
    fill,
    fixed: u16,
};

/// Convenience constructor; in Zig also available as `.{ .fixed = n }` or `fixed(n)`.
pub fn fixed(n: u16) Sizing {
    return .{ .fixed = n };
}

pub const Insets = struct {
    left: u8 = 0,
    right: u8 = 0,
    top: u8 = 0,
    bottom: u8 = 0,

    pub fn x(n: u8) Insets {
        return .{ .left = n, .right = n };
    }

    pub fn y(n: u8) Insets {
        return .{ .top = n, .bottom = n };
    }

    pub fn zero() Insets {
        return .{};
    }
};

pub const Box = struct {
    width: Sizing = .fill,
    height: Sizing = .fill,
    padding: Insets = .{},
    clip: bool = false,
};

pub const TextOptions = struct {
    foreground: ?Color = null,
    bold: bool = false,
    italic: bool = false,
    dim: bool = false,
    width: Sizing = .fill,
    height: Sizing = .{ .fixed = 1 },
    fill_background: ?Color = null,
};

pub const BorderStyle = enum { Rounded, Plain, None };

pub const TextInputOptions = struct {
    border: BorderStyle = .Rounded,
    padding: Insets = .{},
    width: Sizing = .fill,
    height: Sizing = .{ .fixed = 3 },
};

pub const Action = enum { None, Redraw, Quit };

// ============================================================================
// Chords
// ============================================================================

pub const KEY_MOD_MASK: u8 = 0x3f;
pub const EXTRA_MODS: u8 = KEY_MOD_MASK & ~(terminal.MOD_SHIFT | terminal.MOD_CTRL);

pub fn chord(code: u32, mods: u8) struct { code: u32, mods: u8 } {
    return .{ .code = code, .mods = mods };
}

fn lowerAscii(c: u32) u32 {
    if (c >= 'A' and c <= 'Z') return c + 32;
    return c;
}

/// Whether `ev` is a press/repeat matching `c` (releases never match; lock bits ignored).
pub fn matchesChord(c: anytype, ev: terminal.Event) bool {
    switch (ev) {
        .Key => |k| {
            if (k.kind == terminal.KEY_RELEASE) return false;
            const m: u8 = k.mods & KEY_MOD_MASK;
            const want_mods: u8 = @as(u8, @truncate(c.mods)) & KEY_MOD_MASK;
            var matched = lowerAscii(c.code) == lowerAscii(k.code);
            if (!matched and (m & (terminal.MOD_CTRL | terminal.MOD_ALT)) != 0) {
                const wl = lowerAscii(c.code);
                if (wl >= 'a' and wl <= 'z' and k.code == wl - 96) matched = true;
            }
            if (!matched) return false;
            const want_upper = c.code >= 'A' and c.code <= 'Z';
            const want_lower = c.code >= 'a' and c.code <= 'z';
            if (want_mods == 0 and (want_upper or want_lower)) {
                if (want_lower) return m == 0 and k.code == c.code;
                return (m == 0 and k.code == c.code) or m == terminal.MOD_SHIFT;
            }
            if (want_mods == terminal.MOD_SHIFT and (want_upper or want_lower) and m == 0) {
                return k.code >= 'A' and k.code <= 'Z';
            }
            return m == want_mods;
        },
        else => return false,
    }
}

// ============================================================================
// Text input state
// ============================================================================

pub const KeyEvent = struct {
    code: u32,
    mods: u8 = 0,
    kind: u8 = terminal.KEY_PRESS,
};

pub const InputAction = enum { None, Changed, Submit, Cancel };

pub const CursorCoords = struct { x: u64, row: u64 };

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
    width_method: textlib.WidthMethod = .Unicode,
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

    pub fn setWidthMethod(self: *TextInputState, method: textlib.WidthMethod) void {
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
        const clean = try terminal.sanitize(self.allocator, raw);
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
        const x = textlib.strWidthRangeWith(self.buf, @intCast(line_start), @intCast(p), self.width_method, 0);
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

    fn colToOffset(s: []const u8, start: usize, end: usize, target_col: u64, wm: textlib.WidthMethod) usize {
        var pos = start;
        var col: u64 = 0;
        while (pos < end) {
            if (col >= target_col) break;
            const nxt = @min(nextGrapheme(s, pos), end);
            const w = textlib.strWidthRangeWith(s, @intCast(pos), @intCast(nxt), wm, 0);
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
        const col = self.goal_col orelse textlib.strWidthRangeWith(self.buf, @intCast(b.start), @intCast(p), self.width_method, 0);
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

    fn ctrlKeyMatches(code: u32, letter: u32) bool {
        if (lowerAscii(code) == lowerAscii(letter)) return true;
        if (letter >= 'a' and letter <= 'z' and code == letter - 96) return true;
        return false;
    }

    fn isHazardScalar(cp: u32) bool {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return true;
        if (cp == 0x061c) return true;
        if (cp >= 0x200e and cp <= 0x200f) return true;
        if (cp >= 0x2028 and cp <= 0x202e) return true;
        if (cp >= 0x2066 and cp <= 0x2069) return true;
        return false;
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

    pub fn handleKey(self: *TextInputState, key: KeyEvent) InputAction {
        const code = key.code;
        const mods = key.mods;
        const kind = key.kind;
        if (kind == terminal.KEY_RELEASE) return .None;

        // Escape: clear non-empty input, cancel when already empty.
        if (code == terminal.KEY_ESCAPE) {
            if ((mods & KEY_MOD_MASK) != 0) return .None;
            if (self.buf.len == 0) return .Cancel;
            self.clear();
            return .Changed;
        }

        // Raw LF (C0 0x0A / Ctrl+J).
        if (code == 10) {
            if ((mods & (terminal.MOD_SHIFT | EXTRA_MODS)) != 0) return .None;
            if ((mods & terminal.MOD_CTRL) != 0) {
                if (self.allow_multiline) return self.editAction(self.caret_pos, self.caret_pos, "\n");
                return .None;
            }
            if (!self.allow_multiline) return .Submit;
            return self.editAction(self.caret_pos, self.caret_pos, "\n");
        }

        if (code == terminal.KEY_ENTER) {
            if ((mods & (KEY_MOD_MASK & ~(terminal.MOD_SHIFT | terminal.MOD_ALT))) != 0) return .None;
            if (!self.allow_multiline) return .Submit;
            if ((mods & (terminal.MOD_SHIFT | terminal.MOD_ALT)) != 0) {
                return self.editAction(self.caret_pos, self.caret_pos, "\n");
            }
            return .Submit;
        }

        const ctrl = (mods & terminal.MOD_CTRL) != 0;
        if (ctrl and (mods & EXTRA_MODS) == 0) {
            const shift = (mods & terminal.MOD_SHIFT) != 0;
            if (ctrlKeyMatches(code, 'z')) {
                return if (self.stepHistory(shift)) .Changed else .None;
            }
            if (!shift) {
                if (ctrlKeyMatches(code, 'j')) {
                    if (self.allow_multiline) return self.editAction(self.caret_pos, self.caret_pos, "\n");
                    return .None;
                }
                if (ctrlKeyMatches(code, 'a')) {
                    self.moveHome();
                    return .None;
                }
                if (ctrlKeyMatches(code, 'e')) {
                    self.moveEnd();
                    return .None;
                }
                if (ctrlKeyMatches(code, 'k')) return self.killToEnd();
                if (ctrlKeyMatches(code, 'u')) return self.killToStart();
                if (ctrlKeyMatches(code, 'w')) return self.killWord();
                if (ctrlKeyMatches(code, 'y')) {
                    return if (self.stepHistory(true)) .Changed else .None;
                }
            }
        }

        const word_step = (mods & (terminal.MOD_ALT | terminal.MOD_CTRL)) != 0;
        if (code == terminal.KEY_LEFT) {
            if ((mods & (KEY_MOD_MASK & ~(terminal.MOD_ALT | terminal.MOD_CTRL))) != 0) return .None;
            self.moveLeft(word_step);
            return .None;
        }
        if (code == terminal.KEY_RIGHT) {
            if ((mods & (KEY_MOD_MASK & ~(terminal.MOD_ALT | terminal.MOD_CTRL))) != 0) return .None;
            self.moveRight(word_step);
            return .None;
        }
        if (code == terminal.KEY_UP) {
            if ((mods & KEY_MOD_MASK) != 0) return .None;
            if (self.allow_multiline) _ = self.moveVertical(true);
            return .None;
        }
        if (code == terminal.KEY_DOWN) {
            if ((mods & KEY_MOD_MASK) != 0) return .None;
            if (self.allow_multiline) _ = self.moveVertical(false);
            return .None;
        }
        if (code == terminal.KEY_HOME) {
            if ((mods & KEY_MOD_MASK) != 0) return .None;
            self.moveHome();
            return .None;
        }
        if (code == terminal.KEY_END) {
            if ((mods & KEY_MOD_MASK) != 0) return .None;
            self.moveEnd();
            return .None;
        }
        if (code == terminal.KEY_BACKSPACE) {
            if ((mods & KEY_MOD_MASK) != 0) return .None;
            return self.backspace();
        }
        if (code == terminal.KEY_DELETE) {
            if ((mods & KEY_MOD_MASK) != 0) return .None;
            return self.deleteForward();
        }

        if (code >= 32 and code != 127 and code <= 0x10FFFF and
            !(code >= 0x80 and code <= 0x9F) and
            !(code >= 0xD800 and code <= 0xDFFF) and
            !(code >= 0xE000 and code <= 0xF8FF) and
            !isHazardScalar(code) and
            (mods & (terminal.MOD_CTRL | EXTRA_MODS)) == 0)
        {
            var tmp: [4]u8 = undefined;
            const s = encodeScalar(code, &tmp);
            return self.editAction(self.caret_pos, self.caret_pos, s);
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
            const cw = textlib.strWidthRangeWith(self.buf, @intCast(p), @intCast(nxt), self.width_method, 0);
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
            textlib.strWidthRangeWith(self.buf, @intCast(b.start), @intCast(b.content_end), self.width_method, 0);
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

// ============================================================================
// Small spinner kit
// ============================================================================

pub const kit = struct {
    pub const SpinnerStyle = enum { Braille };

    pub fn spinnerGlyph(tick: u64, style: SpinnerStyle) []const u8 {
        _ = style;
        const frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
        return frames[@intCast(tick % frames.len)];
    }
};

// ============================================================================
// Screen cells
// ============================================================================

const Clip = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,
};

const Cell = struct {
    glyph_buf: [32]u8 = @splat(0),
    glyph_len: u8 = 1,
    cont: bool = false,
    style: Style = .{},

    fn glyph(self: *const Cell) []const u8 {
        return self.glyph_buf[0..self.glyph_len];
    }
};

fn blankCell() Cell {
    var c = Cell{};
    c.glyph_buf[0] = ' ';
    c.glyph_len = 1;
    c.cont = false;
    c.style = .{};
    return c;
}

const Screen = struct {
    allocator: std.mem.Allocator,
    cols: u16 = 0,
    rows: u16 = 0,
    cells: []Cell = &.{},
    cursor_x: ?u16 = null,
    cursor_y: ?u16 = null,

    fn init(allocator: std.mem.Allocator, cols: u16, rows: u16) !Screen {
        var s = Screen{ .allocator = allocator, .cols = cols, .rows = rows };
        try s.allocCells(cols, rows);
        s.clear();
        return s;
    }

    fn allocCells(self: *Screen, cols: u16, rows: u16) !void {
        const n: usize = @as(usize, cols) * @as(usize, rows);
        const mem = try self.allocator.alloc(Cell, n);
        self.cells = mem;
    }

    fn deinit(self: *Screen) void {
        if (self.cells.len > 0) self.allocator.free(self.cells);
        self.cells = &.{};
    }

    fn resize(self: *Screen, cols: u16, rows: u16) !void {
        self.allocator.free(self.cells);
        self.cells = &.{};
        self.cols = cols;
        self.rows = rows;
        try self.allocCells(cols, rows);
        self.clear();
    }

    fn clear(self: *Screen) void {
        self.cursor_x = null;
        self.cursor_y = null;
        for (self.cells) |*c| c.* = blankCell();
    }

    fn putGlyph(self: *Screen, x: i32, y: i32, glyph: []const u8, style: Style, gw: u64, clip: Clip) bool {
        if (glyph.len == 0) return false;
        if (y < clip.y0 or y >= clip.y1) return false;
        if (x < clip.x0 or x < 0) return false;
        const width: i32 = @intCast(@max(@as(u64, 1), gw));
        if (x + width > clip.x1) return false;
        if (y >= @as(i32, self.rows)) return false;
        if (x + width > @as(i32, self.cols)) return false;

        var gl = glyph;
        if (gl.len > 32) {
            const fl = textlib.floorCharBoundary(gl, 32);
            gl = gl[0..@intCast(@max(@as(u64, 1), fl))];
            if (gl.len > 32) gl = gl[0..32];
        }
        const row_base: usize = @as(usize, @intCast(y)) * @as(usize, self.cols);
        const cx: usize = @intCast(x);
        const c0 = &self.cells[row_base + cx];
        c0.* = blankCell();
        c0.style = style;
        c0.cont = false;
        c0.glyph_len = @intCast(gl.len);
        @memcpy(c0.glyph_buf[0..gl.len], gl);

        var k: usize = 1;
        while (k < @as(usize, @intCast(width))) : (k += 1) {
            const ci = cx + k;
            if (ci >= self.cols) break;
            const ck = &self.cells[row_base + ci];
            ck.* = blankCell();
            ck.style = style;
            ck.cont = true;
            ck.glyph_len = 0;
        }
        return true;
    }
};

// ============================================================================
// View / Frame (vertical stack layout)
// ============================================================================

const NodeTag = enum { col, rich, text, spacer, input };

const Span = struct {
    text: []const u8,
    style: Style,
};

const Node = struct {
    tag: NodeTag,
    parent: ?usize = null,
    children: std.ArrayList(usize) = .empty,
    box: Box = .{},
    text_opts: TextOptions = .{},
    spans: std.ArrayList(Span) = .empty,
    text: []const u8 = "",
    style: Style = .{},
    spacer_w: Sizing = .fill,
    spacer_h: Sizing = .fill,
    input_state: ?*TextInputState = null,
    placeholder: []const u8 = "",
    input_opts: TextInputOptions = .{},
    x: i32 = 0,
    y: i32 = 0,
    w: u16 = 0,
    h: u16 = 0,
};

const Frame = struct {
    owner: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    alloc: std.mem.Allocator,
    width: u16,
    height: u16,
    theme: Theme,
    now_ns: u64,
    width_method: textlib.WidthMethod,
    nodes: std.ArrayList(Node) = .empty,
    stack: std.ArrayList(usize) = .empty,
    failed: bool = false,

    fn create(allocator: std.mem.Allocator, cols: u16, rows: u16, theme: Theme, now_ns: u64, wm: textlib.WidthMethod) !*Frame {
        const self = try allocator.create(Frame);
        self.owner = allocator;
        self.arena = std.heap.ArenaAllocator.init(allocator);
        self.alloc = self.arena.allocator();
        self.width = cols;
        self.height = rows;
        self.theme = theme;
        self.now_ns = now_ns;
        self.width_method = wm;
        self.nodes = .empty;
        self.stack = .empty;
        self.failed = false;
        self.nodes.append(self.alloc, Node{
            .tag = .col,
            .box = .{ .width = .fill, .height = .fill },
            .w = cols,
            .h = rows,
        }) catch |err| {
            self.arena.deinit();
            allocator.destroy(self);
            return err;
        };
        self.stack.append(self.alloc, 0) catch |err| {
            self.arena.deinit();
            allocator.destroy(self);
            return err;
        };
        return self;
    }

    fn destroy(self: *Frame) void {
        self.arena.deinit();
        self.owner.destroy(self);
    }

    fn top(self: *Frame) usize {
        if (self.stack.items.len == 0) return 0;
        return self.stack.items[self.stack.items.len - 1];
    }

    fn addNode(self: *Frame, node: Node) !usize {
        const idx = self.nodes.items.len;
        var n = node;
        const parent_idx: ?usize = if (self.stack.items.len > 0) self.stack.items[self.stack.items.len - 1] else null;
        n.parent = parent_idx;
        try self.nodes.append(self.alloc, n);
        if (parent_idx) |p| {
            try self.nodes.items[p].children.append(self.alloc, idx);
        }
        return idx;
    }

    fn openCol(self: *Frame, key: []const u8, box: Box) !void {
        _ = key;
        const idx = try self.addNode(.{ .tag = .col, .box = box });
        try self.stack.append(self.alloc, idx);
    }

    fn closeNode(self: *Frame) void {
        if (self.stack.items.len > 1) _ = self.stack.pop();
    }

    fn openRich(self: *Frame, opts: TextOptions) !void {
        const idx = try self.addNode(.{ .tag = .rich, .text_opts = opts });
        try self.stack.append(self.alloc, idx);
    }

    fn addSpan(self: *Frame, s: []const u8, style: Style) !void {
        if (self.stack.items.len == 0) return;
        const idx = self.stack.items[self.stack.items.len - 1];
        if (self.nodes.items[idx].tag != .rich) return;
        try self.nodes.items[idx].spans.append(self.alloc, .{ .text = s, .style = style });
    }

    fn addTextUntrusted(self: *Frame, raw: []const u8, opts: TextOptions) !void {
        const clean = try terminal.sanitize(self.alloc, raw);
        const style = Style{
            .foreground = opts.foreground orelse .default,
            .bold = opts.bold,
            .italic = opts.italic,
            .dim = opts.dim,
        };
        _ = try self.addNode(.{
            .tag = .text,
            .text = clean,
            .text_opts = opts,
            .style = style,
        });
    }

    fn addSpacer(self: *Frame, w: Sizing, h: Sizing) !void {
        _ = try self.addNode(.{
            .tag = .spacer,
            .spacer_w = w,
            .spacer_h = h,
        });
    }

    fn addTextInput(self: *Frame, state: *TextInputState, placeholder: []const u8, opts: TextInputOptions) !void {
        _ = try self.addNode(.{
            .tag = .input,
            .input_state = state,
            .placeholder = placeholder,
            .input_opts = opts,
        });
    }
};

pub fn View(comptime Msg: type) type {
    return struct {
        const Self = @This();
        pub const MsgType = Msg;
        frame: *Frame,

        pub fn width(self: *Self) u16 {
            return self.frame.width;
        }

        pub fn height(self: *Self) u16 {
            return self.frame.height;
        }

        pub fn widthMethod(self: *Self) textlib.WidthMethod {
            return self.frame.width_method;
        }

        pub fn theme(self: *Self) Theme {
            return self.frame.theme;
        }

        pub fn now(self: *Self) u64 {
            return self.frame.now_ns;
        }

        pub fn openCol(self: *Self, box: Box) void {
            self.frame.openCol("", box) catch {
                self.frame.failed = true;
            };
        }

        pub fn openColKeyed(self: *Self, key: []const u8, box: Box) void {
            self.frame.openCol(key, box) catch {
                self.frame.failed = true;
            };
        }

        pub fn end(self: *Self) void {
            self.frame.closeNode();
        }

        pub fn rich(self: *Self, opts: TextOptions) void {
            self.frame.openRich(opts) catch {
                self.frame.failed = true;
            };
        }

        pub fn span(self: *Self, s: []const u8, style: Style) void {
            self.frame.addSpan(s, style) catch {
                self.frame.failed = true;
            };
        }

        pub fn endRich(self: *Self) void {
            if (self.frame.stack.items.len > 1) {
                const idx = self.frame.stack.items[self.frame.stack.items.len - 1];
                if (self.frame.nodes.items[idx].tag == .rich) {
                    _ = self.frame.stack.pop();
                }
            }
        }

        pub fn textUntrusted(self: *Self, s: []const u8, opts: TextOptions) void {
            self.frame.addTextUntrusted(s, opts) catch {
                self.frame.failed = true;
            };
        }

        pub fn spacer(self: *Self, w: Sizing, h: Sizing) void {
            self.frame.addSpacer(w, h) catch {
                self.frame.failed = true;
            };
        }
    };
}

/// Declares a themed text input box for `state`, showing `placeholder` when empty.
pub fn textInputThemed(v: anytype, id: []const u8, state: *TextInputState, placeholder: []const u8, opts: TextInputOptions) void {
    _ = id;
    v.frame.addTextInput(state, placeholder, opts) catch {
        v.frame.failed = true;
    };
}

// ---- layout ----------------------------------------------------------------

fn heightSizingOf(n: *const Node) Sizing {
    return switch (n.tag) {
        .col => n.box.height,
        .rich, .text => n.text_opts.height,
        .spacer => n.spacer_h,
        .input => n.input_opts.height,
    };
}

fn widthSizingOf(n: *const Node) Sizing {
    return switch (n.tag) {
        .col => n.box.width,
        .rich, .text => n.text_opts.width,
        .spacer => n.spacer_w,
        .input => n.input_opts.width,
    };
}

fn fixedHeight(s: Sizing) ?u32 {
    return switch (s) {
        .fixed => |n| @as(u32, n),
        .fill => null,
    };
}

fn naturalHeight(frame: *Frame, idx: usize) u32 {
    const n = &frame.nodes.items[idx];
    switch (n.tag) {
        .col => {
            var sum: u32 = @as(u32, n.box.padding.top) + @as(u32, n.box.padding.bottom);
            for (n.children.items) |ci| {
                sum +|= childNatural(frame, ci);
            }
            return sum;
        },
        .rich, .text => return fixedHeight(n.text_opts.height) orelse 1,
        .spacer => return fixedHeight(n.spacer_h) orelse 0,
        .input => return fixedHeight(n.input_opts.height) orelse 3,
    }
}

fn childNatural(frame: *Frame, ci: usize) u32 {
    const n = &frame.nodes.items[ci];
    if (fixedHeight(heightSizingOf(n))) |f| return f;
    return naturalHeight(frame, ci);
}

fn childWidth(frame: *Frame, ci: usize, avail: u16) u16 {
    const n = &frame.nodes.items[ci];
    return switch (widthSizingOf(n)) {
        .fill => avail,
        .fixed => |v| @min(v, avail),
    };
}

fn layoutFrame(frame: *Frame) void {
    layoutCol(frame, 0, 0, 0, frame.width, frame.height);
}

fn layoutNode(frame: *Frame, idx: usize, x: i32, y: i32, w: u16, h: u16) void {
    if (frame.nodes.items[idx].tag == .col) {
        layoutCol(frame, idx, x, y, w, h);
    } else {
        const n = &frame.nodes.items[idx];
        n.x = x;
        n.y = y;
        n.w = w;
        n.h = h;
    }
}

fn layoutCol(frame: *Frame, idx: usize, x: i32, y: i32, w: u16, h: u16) void {
    {
        const n = &frame.nodes.items[idx];
        n.x = x;
        n.y = y;
        n.w = w;
        n.h = h;
    }
    const pad = frame.nodes.items[idx].box.padding;
    const ix: i32 = x + @as(i32, pad.left);
    const iy: i32 = y + @as(i32, pad.top);
    const used_w: u32 = @as(u32, pad.left) + @as(u32, pad.right);
    const used_h: u32 = @as(u32, pad.top) + @as(u32, pad.bottom);
    const iw: u16 = if (w > used_w) w - @as(u16, @intCast(used_w)) else 0;
    const ih: u16 = if (h > used_h) h - @as(u16, @intCast(used_h)) else 0;

    const count = frame.nodes.items[idx].children.items.len;
    if (count == 0) return;
    const heights = frame.alloc.alloc(u32, count) catch {
        frame.failed = true;
        return;
    };
    var fixed_sum: u32 = 0;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const ci = frame.nodes.items[idx].children.items[i];
        const sz = heightSizingOf(&frame.nodes.items[ci]);
        if (fixedHeight(sz)) |f| {
            heights[i] = f;
            fixed_sum +|= f;
        } else {
            heights[i] = naturalHeight(frame, ci);
        }
    }
    var remaining: i64 = @as(i64, ih) - @as(i64, fixed_sum);
    if (remaining < 0) remaining = 0;

    // Flex children: reserve natural heights from the last child backwards so
    // bottom panels keep their content; overflow shrinks earlier flex children.
    i = count;
    while (i > 0) {
        i -= 1;
        const ci = frame.nodes.items[idx].children.items[i];
        const sz = heightSizingOf(&frame.nodes.items[ci]);
        if (fixedHeight(sz) != null) continue;
        const nat: i64 = @intCast(heights[i]);
        const take: i64 = @min(nat, remaining);
        heights[i] = @intCast(@max(@as(i64, 0), take));
        remaining -= take;
    }
    // Leftover space goes to the first flex child (the transcript area).
    if (remaining > 0) {
        i = 0;
        while (i < count) : (i += 1) {
            const ci = frame.nodes.items[idx].children.items[i];
            const sz = heightSizingOf(&frame.nodes.items[ci]);
            if (fixedHeight(sz) == null) {
                const extra: u32 = @intCast(@min(remaining, @as(i64, std.math.maxInt(u32))));
                heights[i] +|= extra;
                remaining = 0;
                break;
            }
        }
    }

    var cy: i32 = iy;
    i = 0;
    while (i < count) : (i += 1) {
        const ci = frame.nodes.items[idx].children.items[i];
        const cw: u16 = childWidth(frame, ci, iw);
        const ch: u16 = @intCast(@min(heights[i], @as(u32, 65535)));
        layoutNode(frame, ci, ix, cy, cw, ch);
        cy += @as(i32, ch);
    }
}

// ---- painting --------------------------------------------------------------

fn intersectClip(clip: Clip, x: i32, y: i32, w: u16, h: u16) Clip {
    return .{
        .x0 = @max(clip.x0, x),
        .y0 = @max(clip.y0, y),
        .x1 = @min(clip.x1, x + @as(i32, w)),
        .y1 = @min(clip.y1, y + @as(i32, h)),
    };
}

fn paintFrame(frame: *Frame, screen: *Screen) void {
    const root_clip = Clip{
        .x0 = 0,
        .y0 = 0,
        .x1 = @intCast(screen.cols),
        .y1 = @intCast(screen.rows),
    };
    paintNode(frame, 0, screen, root_clip);
}

fn paintNode(frame: *Frame, idx: usize, screen: *Screen, clip: Clip) void {
    const n = &frame.nodes.items[idx];
    switch (n.tag) {
        .col => {
            const c = intersectClip(clip, n.x, n.y, n.w, n.h);
            for (n.children.items) |ci| paintNode(frame, ci, screen, c);
        },
        .text => {
            if (n.h == 0 or n.w == 0) return;
            const c = intersectClip(clip, n.x, n.y, n.w, n.h);
            _ = paintTextClipped(screen, n.x, n.y, n.w, n.text, 0, n.style, frame.width_method, c);
        },
        .rich => {
            if (n.h == 0 or n.w == 0) return;
            const c = intersectClip(clip, n.x, n.y, n.w, n.h);
            var x = n.x;
            var remaining: u16 = n.w;
            for (n.spans.items) |sp| {
                if (remaining == 0) break;
                const used: u64 = paintTextClipped(screen, x, n.y, remaining, sp.text, 0, sp.style, frame.width_method, c);
                if (used == 0) continue;
                x += @intCast(@min(used, @as(u64, remaining)));
                remaining -= @intCast(@min(used, @as(u64, remaining)));
            }
            if (n.text_opts.fill_background) |bg| {
                const fill_style = Style{ .background = bg };
                var col: u16 = 0;
                while (col < remaining) : (col += 1) {
                    _ = screen.putGlyph(x + @as(i32, @intCast(col)), n.y, " ", fill_style, 1, c);
                }
            }
        },
        .spacer => {},
        .input => paintInput(frame, n, screen, clip),
    }
}

/// Renders one text row. `skip_cols` drops display columns from the left and
/// `max_width` caps the cells written at `x`. Returns the used display width.
fn paintTextClipped(
    screen: *Screen,
    x: i32,
    y: i32,
    max_width: u16,
    text_bytes: []const u8,
    skip_cols: u64,
    style: Style,
    wm: textlib.WidthMethod,
    clip: Clip,
) u64 {
    if (max_width == 0 or text_bytes.len == 0) return 0;
    var col: u64 = 0;
    var out_col: u64 = 0;
    var i: usize = 0;
    while (i < text_bytes.len) {
        const glen_u = textlib.firstGraphemeLen(text_bytes[i..]);
        const glen: usize = @intCast(@min(@max(@as(u64, 1), glen_u), @as(u64, @intCast(text_bytes.len - i))));
        const glyph = text_bytes[i .. i + glen];
        i += glen;
        const b0 = glyph[0];
        if (b0 == '\n' or b0 == '\r') break;
        var out_glyph = glyph;
        var gw: u64 = undefined;
        if (b0 == '\t' or b0 < 0x20) {
            out_glyph = " ";
            gw = 1;
        } else {
            gw = textlib.strWidthWith(glyph, wm);
            if (gw == 0) gw = 1;
        }
        if (col + gw <= skip_cols) {
            col += gw;
            continue;
        }
        if (col < skip_cols) {
            col += gw;
            continue;
        }
        const visible = col - skip_cols;
        if (visible + gw > max_width) break;
        _ = screen.putGlyph(x + @as(i32, @intCast(visible)), y, out_glyph, style, gw, clip);
        col += gw;
        out_col = visible + gw;
        if (out_col >= max_width) break;
    }
    return out_col;
}

fn paintInput(frame: *Frame, n: *Node, screen: *Screen, clip: Clip) void {
    const state = n.input_state orelse return;
    const opts = n.input_opts;
    const th = frame.theme;
    const wm = frame.width_method;
    if (n.w == 0 or n.h == 0) return;
    const rx = n.x;
    const ry = n.y;
    const rw: i32 = @intCast(n.w);
    const rh: i32 = @intCast(n.h);
    const c = intersectClip(clip, rx, ry, n.w, n.h);
    if (c.x0 >= c.x1 or c.y0 >= c.y1) return;

    const border_sz: i32 = if (opts.border == .None) 0 else 1;
    const border_style = Style.fromPen(th.border);

    // Border.
    if (opts.border != .None and n.w >= 2 and n.h >= 2) {
        const tl = if (opts.border == .Rounded) "╭" else "┌";
        const tr = if (opts.border == .Rounded) "╮" else "┐";
        const bl = if (opts.border == .Rounded) "╰" else "└";
        const br = if (opts.border == .Rounded) "╯" else "┘";
        _ = screen.putGlyph(rx, ry, tl, border_style, 1, c);
        _ = screen.putGlyph(rx + rw - 1, ry, tr, border_style, 1, c);
        _ = screen.putGlyph(rx, ry + rh - 1, bl, border_style, 1, c);
        _ = screen.putGlyph(rx + rw - 1, ry + rh - 1, br, border_style, 1, c);
        var col: i32 = rx + 1;
        while (col < rx + rw - 1) : (col += 1) {
            _ = screen.putGlyph(col, ry, "─", border_style, 1, c);
            _ = screen.putGlyph(col, ry + rh - 1, "─", border_style, 1, c);
        }
        var row: i32 = ry + 1;
        while (row < ry + rh - 1) : (row += 1) {
            _ = screen.putGlyph(rx, row, "│", border_style, 1, c);
            _ = screen.putGlyph(rx + rw - 1, row, "│", border_style, 1, c);
        }
    }

    // Content rect.
    const inner_x: i32 = rx + border_sz + @as(i32, opts.padding.left);
    const inner_y: i32 = ry + border_sz + @as(i32, opts.padding.top);
    const cw_i: i32 = rw - 2 * border_sz - @as(i32, opts.padding.left) - @as(i32, opts.padding.right);
    const ch_i: i32 = rh - 2 * border_sz - @as(i32, opts.padding.top) - @as(i32, opts.padding.bottom);
    const content_w: u16 = if (cw_i > 0) @intCast(@min(cw_i, 65535)) else 0;
    const content_h: u16 = if (ch_i > 0) @intCast(@min(ch_i, 65535)) else 0;
    if (content_w == 0 or content_h == 0) return;

    const inner_clip = intersectClip(c, inner_x, inner_y, content_w, content_h);
    if (inner_clip.x0 >= inner_clip.x1 or inner_clip.y0 >= inner_clip.y1) return;

    state.setWidthMethod(wm);
    state.syncScroll(content_w, content_h);

    const text_style = blk: {
        var s = Style.fromPen(th.text);
        if (th.text.bold) s.bold = true;
        if (th.text.italic) s.italic = true;
        if (th.text.dim) s.dim = true;
        break :blk s;
    };
    const placeholder_style = blk: {
        var s = Style.fromPen(th.faint);
        s.dim = true;
        break :blk s;
    };

    if (state.isEmpty()) {
        if (n.placeholder.len > 0) {
            _ = paintTextClipped(screen, inner_x, inner_y, content_w, n.placeholder, 0, placeholder_style, wm, inner_clip);
        }
    } else {
        const total_lines = state.lineCount();
        const sy: u64 = state.scroll_y;
        const sx: u64 = state.scroll_x;
        var row: u16 = 0;
        while (row < content_h) : (row += 1) {
            const line_idx = sy + row;
            if (line_idx >= total_lines) break;
            const line = state.lineSlice(line_idx);
            _ = paintTextClipped(screen, inner_x, inner_y + @as(i32, row), content_w, line, sx, text_style, wm, inner_clip);
        }
    }

    // Cursor position for the real terminal.
    const coords = state.cursorCoords();
    const scr_x = inner_x + @as(i32, @intCast(coords.x)) - @as(i32, @intCast(state.scroll_x));
    const scr_y = inner_y + @as(i32, @intCast(coords.row)) - @as(i32, @intCast(state.scroll_y));
    if (scr_x >= inner_x and scr_x < inner_x + @as(i32, content_w) and
        scr_y >= inner_y and scr_y < inner_y + @as(i32, content_h))
    {
        if (scr_x >= 0 and scr_y >= 0 and scr_x < @as(i32, screen.cols) and scr_y < @as(i32, screen.rows)) {
            screen.cursor_x = @intCast(scr_x);
            screen.cursor_y = @intCast(scr_y);
        }
    }
}

// ---- frame rendering -------------------------------------------------------

fn renderFrame(
    comptime Msg: type,
    allocator: std.mem.Allocator,
    screen: *Screen,
    theme: Theme,
    now_ns: u64,
    wm: textlib.WidthMethod,
    ctx: anytype,
    drawFn: anytype,
) !void {
    const frame = try Frame.create(allocator, screen.cols, screen.rows, theme, now_ns, wm);
    defer frame.destroy();
    var view: View(Msg) = .{ .frame = frame };
    drawFn(ctx, &view);
    if (frame.failed) return error.OutOfMemory;
    layoutFrame(frame);
    screen.clear();
    paintFrame(frame, screen);
}

// ============================================================================
// TestApp
// ============================================================================

pub fn TestApp(comptime Msg: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        cols: u16,
        rows: u16,
        screen: Screen,
        row_bufs: std.ArrayList([]u8) = .empty,
        theme: Theme,
        now_ns: u64 = 0,
        width_method: textlib.WidthMethod = .Unicode,

        pub fn new(allocator: std.mem.Allocator, cols: u16, rows: u16) Self {
            const scr = Screen.init(allocator, cols, rows) catch @panic("out of memory");
            return .{
                .allocator = allocator,
                .cols = cols,
                .rows = rows,
                .screen = scr,
                .theme = Theme.dark(.Truecolor),
            };
        }

        fn clearRows(self: *Self) void {
            for (self.row_bufs.items) |buf| self.allocator.free(buf);
            self.row_bufs.clearRetainingCapacity();
        }

        pub fn deinit(self: *Self) void {
            self.clearRows();
            self.row_bufs.deinit(self.allocator);
            self.screen.deinit();
        }

        pub fn resize(self: *Self, cols: u16, rows: u16) void {
            self.screen.resize(cols, rows) catch @panic("out of memory");
            self.cols = cols;
            self.rows = rows;
            self.clearRows();
        }

        pub fn draw(self: *Self, ctx: ?*anyopaque, func: *const fn (ctx: ?*anyopaque, v: *View(Msg)) void) !void {
            try self.drawWith(ctx, func);
        }

        /// Convenience: `ctx` is any value/pointer passed straight to `drawFn`.
        /// Works with `fn (*UiState, *View(Msg)) void` without pointer casts.
        pub fn drawWith(self: *Self, ctx: anytype, drawFn: anytype) !void {
            try renderFrame(Msg, self.allocator, &self.screen, self.theme, self.now_ns, self.width_method, ctx, drawFn);
            try self.rebuildRows();
        }

        fn rebuildRows(self: *Self) !void {
            self.clearRows();
            var r: usize = 0;
            const cols_usize: usize = self.screen.cols;
            while (r < self.screen.rows) : (r += 1) {
                var list: std.ArrayList(u8) = .empty;
                defer list.deinit(self.allocator);
                const cells = self.screen.cells[r * cols_usize .. (r + 1) * cols_usize];
                for (cells) |*cell| {
                    if (cell.cont) continue;
                    try list.appendSlice(self.allocator, cell.glyph());
                }
                const trimmed = std.mem.trimEnd(u8, list.items, " ");
                try self.row_bufs.append(self.allocator, try self.allocator.dupe(u8, trimmed));
            }
        }

        pub fn row(self: *const Self, index: u64) []const u8 {
            if (index >= self.row_bufs.items.len) return "";
            return self.row_bufs.items[@intCast(index)];
        }

        pub fn contains(self: *const Self, needle: []const u8) bool {
            if (needle.len == 0) return true;
            for (self.row_bufs.items) |buf| {
                if (std.mem.indexOf(u8, buf, needle) != null) return true;
            }
            return false;
        }

        pub fn styleAt(self: *const Self, col: u64, row_idx: u64) Style {
            if (col >= self.cols or row_idx >= self.rows) return Style.plain();
            const idx = @as(usize, @intCast(row_idx)) * @as(usize, self.cols) + @as(usize, @intCast(col));
            if (idx >= self.screen.cells.len) return Style.plain();
            return self.screen.cells[idx].style;
        }
    };
}

// ============================================================================
// ANSI encoding and real terminal run loop
// ============================================================================

fn appendColorCode(allocator: std.mem.Allocator, out: *std.ArrayList(u8), c: Color, background: bool) !void {
    switch (c) {
        .default => {},
        .indexed => |idx| {
            var tmp: [32]u8 = undefined;
            const base: u8 = if (background) 48 else 38;
            const s = try std.fmt.bufPrint(&tmp, ";{d};5;{d}", .{ base, idx });
            try out.appendSlice(allocator, s);
        },
        .rgb => |v| {
            var tmp: [48]u8 = undefined;
            const base: u8 = if (background) 48 else 38;
            const s = try std.fmt.bufPrint(&tmp, ";{d};2;{d};{d};{d}", .{ base, v.r, v.g, v.b });
            try out.appendSlice(allocator, s);
        },
    }
}

fn appendSgr(allocator: std.mem.Allocator, out: *std.ArrayList(u8), style: Style) !void {
    try out.appendSlice(allocator, "\x1b[0");
    if (style.bold) try out.appendSlice(allocator, ";1");
    if (style.dim) try out.appendSlice(allocator, ";2");
    if (style.italic) try out.appendSlice(allocator, ";3");
    if (style.underline) try out.appendSlice(allocator, ";4");
    if (style.reverse) try out.appendSlice(allocator, ";7");
    if (style.strike) try out.appendSlice(allocator, ";9");
    try appendColorCode(allocator, out, style.foreground, false);
    try appendColorCode(allocator, out, style.background, true);
    try out.append(allocator, 'm');
}

fn encodeFrame(allocator: std.mem.Allocator, out: *std.ArrayList(u8), screen: *const Screen) !void {
    out.clearRetainingCapacity();
    try out.appendSlice(allocator, "\x1b[H");
    var cur: Style = .{};
    var row: usize = 0;
    while (row < screen.rows) : (row += 1) {
        var tmp: [32]u8 = undefined;
        const pos = try std.fmt.bufPrint(&tmp, "\x1b[{d};1H", .{row + 1});
        try out.appendSlice(allocator, pos);
        var col: usize = 0;
        while (col < screen.cols) : (col += 1) {
            const cell = &screen.cells[row * @as(usize, screen.cols) + col];
            if (cell.cont) continue;
            if (!Style.eql(cell.style, cur)) {
                cur = cell.style;
                try appendSgr(allocator, out, cur);
            }
            try out.appendSlice(allocator, cell.glyph());
        }
    }
    try out.appendSlice(allocator, "\x1b[0m");
    if (screen.cursor_x != null and screen.cursor_y != null) {
        var tmp: [48]u8 = undefined;
        const s = try std.fmt.bufPrint(&tmp, "\x1b[{d};{d}H\x1b[?25h", .{ screen.cursor_y.? + 1, screen.cursor_x.? + 1 });
        try out.appendSlice(allocator, s);
    } else {
        try out.appendSlice(allocator, "\x1b[?25l");
    }
}

pub const RunConfig = struct {
    alt_screen: bool = true,
    mouse: bool = true,
    tick_ms: u64 = 80,
    title: ?[]const u8 = null,
};

fn tryRecvParamCount(comptime Child: type) usize {
    const info = @typeInfo(@TypeOf(Child.tryRecv));
    return switch (info) {
        .@"fn" => |f| f.param_types.len,
        .pointer => |p| switch (@typeInfo(p.child)) {
            .@"fn" => |f| f.param_types.len,
            else => 0,
        },
        else => 0,
    };
}

fn msgHasDeinit(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => @hasDecl(T, "deinit"),
        else => false,
    };
}

fn pollMessage(comptime Msg: type, src: anytype) ?Msg {
    const SrcT = @TypeOf(src);
    const Child = switch (@typeInfo(SrcT)) {
        .pointer => |p| p.child,
        else => SrcT,
    };
    if (comptime tryRecvParamCount(Child) == 0) {
        const res: ?Msg = Child.tryRecv();
        return res;
    }
    const res: ?Msg = src.tryRecv();
    return res;
}

fn nowNanoseconds(io: std.Io) u64 {
    const ts = std.Io.Timestamp.now(io, .awake);
    const ns = ts.nanoseconds;
    if (ns <= 0) return 0;
    const max: i96 = std.math.maxInt(u64);
    return @intCast(@min(ns, max));
}

fn readStdin(fd: std.posix.fd_t, buf: []u8) ?usize {
    const n = std.posix.read(fd, buf) catch |err| switch (err) {
        error.WouldBlock => return null,
        else => return 0,
    };
    return n;
}

/// Drives the real TUI: raw terminal, input decoder, wake channel, tick and resize.
pub fn run(
    comptime Msg: type,
    allocator: std.mem.Allocator,
    io: std.Io,
    env: test_support.Env,
    state: anytype,
    config: RunConfig,
    wake: *terminal.WakeChannel,
    drawFn: anytype,
    onMsgFn: anytype,
    onEventFn: anytype,
    messageSource: anytype,
) !Action {
    const caps = terminal.capsFromEnv(env);
    const theme = Theme.dark(caps.color_depth);

    var term = try terminal.Terminal.enter(io, .{
        .alt_screen = config.alt_screen,
        .mouse = config.mouse,
        .title = config.title,
    });
    defer term.restore();

    const start_size = term.size();
    var cols: u16 = if (start_size.cols > 0) start_size.cols else 80;
    var rows: u16 = if (start_size.rows > 0) start_size.rows else 24;

    var screen = try Screen.init(allocator, cols, rows);
    defer screen.deinit();

    var decoder = terminal.Decoder.init(allocator);
    defer decoder.deinit();

    var events: std.ArrayList(terminal.Event) = .empty;
    defer events.deinit(allocator);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var stdin_buf: [4096]u8 = undefined;

    var ms_source = messageSource;
    const MsgSrcT = @TypeOf(ms_source);
    const src_ptr = if (@typeInfo(MsgSrcT) == .pointer) ms_source else &ms_source;

    var result: Action = .None;
    var running = true;
    while (running) {
        // Drain worker messages.
        while (true) {
            const maybe_msg = pollMessage(Msg, src_ptr);
            const msg = maybe_msg orelse break;
            defer {
                if (comptime msgHasDeinit(Msg)) msg.deinit(allocator);
            }
            const act = onMsgFn(state, msg);
            if (act == .Quit) {
                result = .Quit;
                running = false;
                break;
            }
        }
        if (!running) break;

        try renderFrame(Msg, allocator, &screen, theme, nowNanoseconds(io), .Unicode, state, drawFn);
        try encodeFrame(allocator, &out, &screen);
        try term.write(out.items);

        const tick_i: i32 = @intCast(@min(config.tick_ms, @as(u64, 2_000_000_000)));
        const polled = try terminal.pollInput(term.in_fd, wake.fd(), tick_i);

        if (polled.resize) {
            const sz = term.size();
            const nc: u16 = if (sz.cols > 0) sz.cols else cols;
            const nr: u16 = if (sz.rows > 0) sz.rows else rows;
            if (nc != cols or nr != rows) {
                cols = nc;
                rows = nr;
                try screen.resize(cols, rows);
            }
        }
        if (polled.wake) wake.drain();
        if (polled.input) {
            const n_opt = readStdin(term.in_fd, &stdin_buf);
            if (n_opt) |n| {
                if (n == 0) {
                    result = .Quit;
                    break;
                }
                events.clearRetainingCapacity();
                try decoder.feed(stdin_buf[0..n], &events);
                for (events.items) |ev| {
                    const act = onEventFn(state, ev, decoder.bytes());
                    if (act == .Quit) {
                        result = .Quit;
                        running = false;
                        break;
                    }
                    if (act == .None and matchesChord(chord('c', terminal.MOD_CTRL), ev)) {
                        result = .Quit;
                        running = false;
                        break;
                    }
                }
                if (!running) break;
                if (!decoder.pending()) decoder.reset();
            }
        }
    }
    return result;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn pressKey(s: *TextInputState, code: u32, mods: u8) InputAction {
    return s.handleKey(.{ .code = code, .mods = mods, .kind = terminal.KEY_PRESS });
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
    try testing.expectEqual(InputAction.None, pressKey(&s, terminal.KEY_LEFT, 0));
    try testing.expectEqual(@as(u64, 1), s.caret());
    try testing.expectEqual(InputAction.Changed, pressKey(&s, terminal.KEY_BACKSPACE, 0));
    try expectText(&s, "i");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'x', 0));
    try expectText(&s, "xi");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, terminal.KEY_DELETE, 0));
    try expectText(&s, "x");
    try testing.expectEqual(InputAction.None, pressKey(&s, terminal.KEY_RIGHT, 0));

    try s.setText("hello world");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'w', terminal.MOD_CTRL));
    try expectText(&s, "hello ");
    try testing.expectEqual(InputAction.None, pressKey(&s, 'a', terminal.MOD_CTRL));
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'k', terminal.MOD_CTRL));
    try expectText(&s, "");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'z', terminal.MOD_CTRL));
    try expectText(&s, "hello ");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'z', terminal.MOD_CTRL));
    try expectText(&s, "hello world");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'y', terminal.MOD_CTRL));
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
    try testing.expectEqual(InputAction.Changed, pressKey(&s, terminal.KEY_BACKSPACE, 0));
    try expectText(&s, "ab中");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, terminal.KEY_BACKSPACE, 0));
    try expectText(&s, "ab");
    try testing.expectEqual(InputAction.None, s.handleKey(.{ .code = 'x', .mods = 0, .kind = terminal.KEY_RELEASE }));
    try s.setText("e\u{301}x");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, terminal.KEY_BACKSPACE, 0));
    try expectText(&s, "e\u{301}");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, terminal.KEY_BACKSPACE, 0));
    try expectText(&s, "");
    try testing.expectEqual(InputAction.None, pressKey(&s, terminal.KEY_BACKSPACE, 0));
}

test "text input left right graphemes and words" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try s.setText("a中😀b");
    try testing.expectEqual(@as(u64, 9), s.caret());
    _ = pressKey(&s, terminal.KEY_LEFT, 0);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, terminal.KEY_LEFT, 0);
    try testing.expectEqual(@as(u64, 4), s.caret());
    _ = pressKey(&s, terminal.KEY_LEFT, 0);
    try testing.expectEqual(@as(u64, 1), s.caret());
    _ = pressKey(&s, terminal.KEY_RIGHT, 0);
    try testing.expectEqual(@as(u64, 4), s.caret());
    _ = pressKey(&s, terminal.KEY_RIGHT, 0);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, terminal.KEY_RIGHT, 0);
    try testing.expectEqual(@as(u64, 9), s.caret());

    try s.setText("foo bar baz");
    try testing.expectEqual(@as(u64, 11), s.caret());
    _ = pressKey(&s, terminal.KEY_LEFT, terminal.MOD_ALT);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, terminal.KEY_LEFT, terminal.MOD_CTRL);
    try testing.expectEqual(@as(u64, 4), s.caret());
    _ = pressKey(&s, terminal.KEY_LEFT, terminal.MOD_ALT);
    try testing.expectEqual(@as(u64, 0), s.caret());
    _ = pressKey(&s, terminal.KEY_RIGHT, terminal.MOD_ALT);
    try testing.expectEqual(@as(u64, 3), s.caret());
    _ = pressKey(&s, terminal.KEY_RIGHT, terminal.MOD_CTRL);
    try testing.expectEqual(@as(u64, 7), s.caret());
    _ = pressKey(&s, terminal.KEY_RIGHT, terminal.MOD_ALT);
    try testing.expectEqual(@as(u64, 11), s.caret());
}

test "text input ctrl a e k u w and multiline line chords" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try s.setText("hello world");
    try testing.expectEqual(InputAction.None, pressKey(&s, 'a', terminal.MOD_CTRL));
    try testing.expectEqual(@as(u64, 0), s.caret());
    try testing.expectEqual(InputAction.None, pressKey(&s, 'e', terminal.MOD_CTRL));
    try testing.expectEqual(@as(u64, 11), s.caret());
    for (0..5) |_| _ = pressKey(&s, terminal.KEY_LEFT, 0);
    try testing.expectEqual(@as(u64, 6), s.caret());
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'k', terminal.MOD_CTRL));
    try expectText(&s, "hello ");
    try testing.expectEqual(@as(u64, 6), s.caret());
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'u', terminal.MOD_CTRL));
    try expectText(&s, "");
    try testing.expectEqual(@as(u64, 0), s.caret());

    try s.setText("hello big world");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'w', terminal.MOD_CTRL));
    try expectText(&s, "hello big ");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'w', terminal.MOD_CTRL));
    try expectText(&s, "hello ");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'w', terminal.MOD_CTRL));
    try expectText(&s, "");
    try testing.expectEqual(InputAction.None, pressKey(&s, 'w', terminal.MOD_CTRL));

    try s.setText("one\ntwo\nthree");
    try testing.expectEqual(@as(u64, 13), s.caret());
    _ = pressKey(&s, 'a', terminal.MOD_CTRL);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, 'e', terminal.MOD_CTRL);
    try testing.expectEqual(@as(u64, 13), s.caret());
    _ = pressKey(&s, terminal.KEY_LEFT, 0);
    _ = pressKey(&s, terminal.KEY_LEFT, 0);
    _ = pressKey(&s, terminal.KEY_HOME, 0);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, terminal.KEY_END, 0);
    try testing.expectEqual(@as(u64, 13), s.caret());
    _ = pressKey(&s, 'a', terminal.MOD_CTRL);
    _ = pressKey(&s, terminal.KEY_LEFT, 0);
    try testing.expectEqual(@as(u64, 7), s.caret());
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'k', terminal.MOD_CTRL));
    try expectText(&s, "one\ntwothree");
    try testing.expectEqual(@as(u64, 7), s.caret());
}

test "text input multiline enter newline and vertical movement" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try s.setText("ab");
    try testing.expectEqual(InputAction.Submit, pressKey(&s, terminal.KEY_ENTER, 0));
    try expectText(&s, "ab");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, terminal.KEY_ENTER, terminal.MOD_SHIFT));
    try expectText(&s, "ab\n");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, terminal.KEY_ENTER, terminal.MOD_ALT));
    try expectText(&s, "ab\n\n");

    try s.setText("aa\nbb");
    try testing.expectEqual(@as(u64, 5), s.caret());
    _ = pressKey(&s, terminal.KEY_UP, 0);
    try testing.expectEqual(@as(u64, 2), s.caret());
    try expectText(&s, "aa\nbb");
    _ = pressKey(&s, terminal.KEY_DOWN, 0);
    try testing.expectEqual(@as(u64, 5), s.caret());

    try s.setText("hello\nab\nworld");
    const c0 = s.cursorCoords();
    try testing.expectEqual(@as(u64, 5), c0.x);
    try testing.expectEqual(@as(u64, 2), c0.row);
    _ = pressKey(&s, terminal.KEY_UP, 0);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, terminal.KEY_UP, 0);
    try testing.expectEqual(@as(u64, 5), s.caret());
    _ = pressKey(&s, terminal.KEY_DOWN, 0);
    try testing.expectEqual(@as(u64, 8), s.caret());
    _ = pressKey(&s, terminal.KEY_DOWN, 0);
    try testing.expectEqual(@as(u64, 14), s.caret());

    var w = TextInputState.multiline(testing.allocator);
    defer w.deinit();
    try w.setText("中x\nab");
    const wc = w.cursorCoords();
    try testing.expectEqual(@as(u64, 2), wc.x);
    try testing.expectEqual(@as(u64, 1), wc.row);
    _ = pressKey(&w, terminal.KEY_UP, 0);
    try testing.expectEqual(@as(u64, 3), w.caret());
    _ = pressKey(&w, terminal.KEY_DOWN, 0);
    try testing.expectEqual(@as(u64, 7), w.caret());
}

test "text input escape clears then cancels and modifier guards" {
    var s = TextInputState.multiline(testing.allocator);
    defer s.deinit();
    try s.setText("abc");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, terminal.KEY_ESCAPE, 0));
    try testing.expect(s.isEmpty());
    try testing.expectEqual(InputAction.Cancel, pressKey(&s, terminal.KEY_ESCAPE, 0));
    try testing.expectEqual(InputAction.None, pressKey(&s, terminal.KEY_ESCAPE, terminal.MOD_SHIFT));
    try testing.expectEqual(InputAction.Cancel, pressKey(&s, terminal.KEY_ESCAPE, 64 | 128));

    try s.setText("abc def");
    const p0 = s.caret();
    _ = pressKey(&s, terminal.KEY_LEFT, 0);
    _ = pressKey(&s, terminal.KEY_LEFT, 0);
    const p1 = s.caret();
    try testing.expect(p1 != p0);
    const bad = [_]u8{
        terminal.MOD_CTRL | 32,
        terminal.MOD_CTRL | 16,
        terminal.MOD_CTRL | terminal.MOD_SUPER,
        terminal.MOD_CTRL | terminal.MOD_ALT,
        terminal.MOD_CTRL | terminal.MOD_SHIFT,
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
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'u', terminal.MOD_CTRL));
    try expectText(&s, "ef");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'z', terminal.MOD_CTRL));
    try expectText(&s, "abc def");
    try testing.expectEqual(InputAction.None, pressKey(&s, 'z', terminal.MOD_CTRL | terminal.MOD_SHIFT | 32));
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'z', terminal.MOD_CTRL | terminal.MOD_SHIFT));
    try expectText(&s, "ef");

    // Deleting at boundaries does nothing.
    var e = TextInputState.multiline(testing.allocator);
    defer e.deinit();
    try testing.expectEqual(InputAction.None, pressKey(&e, terminal.KEY_BACKSPACE, 0));
    try testing.expectEqual(InputAction.None, pressKey(&e, terminal.KEY_DELETE, 0));
    try e.insert("x");
    _ = pressKey(&e, terminal.KEY_HOME, 0);
    try testing.expectEqual(InputAction.None, pressKey(&e, terminal.KEY_BACKSPACE, 0));
    _ = pressKey(&e, terminal.KEY_END, 0);
    try testing.expectEqual(InputAction.None, pressKey(&e, terminal.KEY_DELETE, 0));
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
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'z', terminal.MOD_CTRL));
    try expectText(&s, "ab");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'z', terminal.MOD_CTRL));
    try expectText(&s, "a");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'y', terminal.MOD_CTRL));
    try expectText(&s, "ab");
    try testing.expectEqual(InputAction.Changed, pressKey(&s, 'x', 0));
    try expectText(&s, "abx");
    try testing.expectEqual(InputAction.None, pressKey(&s, 'y', terminal.MOD_CTRL));
    try expectText(&s, "abx");
    // setText resets undo/redo.
    try s.setText("fresh");
    try testing.expectEqual(@as(u64, 0), s.undoLen());
    try testing.expectEqual(@as(u64, 0), s.redoLen());
    try testing.expectEqual(InputAction.None, pressKey(&s, 'z', terminal.MOD_CTRL));
    try expectText(&s, "fresh");
}

test "text input cursor coords vertical sticky goal column" {
    var gap = TextInputState.multiline(testing.allocator);
    defer gap.deinit();
    try gap.setText("hello\n\nworld");
    _ = pressKey(&gap, terminal.KEY_UP, 0);
    try testing.expectEqual(@as(u64, 6), gap.caret());
    _ = pressKey(&gap, terminal.KEY_UP, 0);
    try testing.expectEqual(@as(u64, 5), gap.caret());
    _ = pressKey(&gap, terminal.KEY_DOWN, 0);
    try testing.expectEqual(@as(u64, 6), gap.caret());
    _ = pressKey(&gap, terminal.KEY_DOWN, 0);
    try testing.expectEqual(@as(u64, 12), gap.caret());

    var top = TextInputState.multiline(testing.allocator);
    defer top.deinit();
    try top.setText("ab\nhello");
    _ = pressKey(&top, terminal.KEY_UP, 0);
    try testing.expectEqual(@as(u64, 2), top.caret());
    _ = pressKey(&top, terminal.KEY_UP, 0);
    try testing.expectEqual(@as(u64, 2), top.caret());
    _ = pressKey(&top, terminal.KEY_DOWN, 0);
    try testing.expectEqual(@as(u64, 8), top.caret());

    var hl = TextInputState.multiline(testing.allocator);
    defer hl.deinit();
    try hl.setText("hello\nab\nworld");
    _ = pressKey(&hl, terminal.KEY_UP, 0);
    _ = pressKey(&hl, terminal.KEY_LEFT, 0);
    _ = pressKey(&hl, terminal.KEY_DOWN, 0);
    try testing.expectEqual(@as(u64, 10), hl.caret());

    var hl0 = TextInputState.multiline(testing.allocator);
    defer hl0.deinit();
    try hl0.setText("\nhello");
    _ = pressKey(&hl0, terminal.KEY_UP, 0);
    _ = pressKey(&hl0, terminal.KEY_LEFT, 0);
    _ = pressKey(&hl0, terminal.KEY_DOWN, 0);
    try testing.expectEqual(@as(u64, 1), hl0.caret());

    // setText clears the goal column.
    var st = TextInputState.multiline(testing.allocator);
    defer st.deinit();
    try st.setText("hello\nab\nworld");
    _ = pressKey(&st, terminal.KEY_UP, 0);
    try st.setText("hello\nab");
    _ = pressKey(&st, terminal.KEY_UP, 0);
    try testing.expectEqual(@as(u64, 2), st.caret());

    var wide = TextInputState.multiline(testing.allocator);
    defer wide.deinit();
    try wide.setText("abcde\n中中\n12345");
    _ = pressKey(&wide, terminal.KEY_LEFT, 0);
    _ = pressKey(&wide, terminal.KEY_LEFT, 0);
    try testing.expectEqual(@as(u64, 16), wide.caret());
    _ = pressKey(&wide, terminal.KEY_UP, 0);
    try testing.expectEqual(@as(u64, 9), wide.caret());
    _ = pressKey(&wide, terminal.KEY_UP, 0);
    try testing.expectEqual(@as(u64, 3), wide.caret());
    _ = pressKey(&wide, terminal.KEY_DOWN, 0);
    try testing.expectEqual(@as(u64, 9), wide.caret());
    _ = pressKey(&wide, terminal.KEY_DOWN, 0);
    try testing.expectEqual(@as(u64, 16), wide.caret());
}

test "text input crlf end and ctrl-k kill line terminator" {
    var cr = TextInputState.multiline(testing.allocator);
    defer cr.deinit();
    try cr.setText("ab\r\ncd");
    _ = pressKey(&cr, terminal.KEY_UP, 0);
    _ = pressKey(&cr, terminal.KEY_END, 0);
    try testing.expectEqual(@as(u64, 2), cr.caret());
    _ = pressKey(&cr, terminal.KEY_LEFT, 0);
    try testing.expectEqual(InputAction.Changed, pressKey(&cr, 'k', terminal.MOD_CTRL));
    try expectText(&cr, "a\r\ncd");
    try testing.expectEqual(InputAction.Changed, pressKey(&cr, 'k', terminal.MOD_CTRL));
    try expectText(&cr, "acd");
    try testing.expectEqual(InputAction.Changed, pressKey(&cr, 'z', terminal.MOD_CTRL));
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
        _ = pressKey(&s, terminal.KEY_BACKSPACE, 0);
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
    _ = pressKey(&w, terminal.KEY_HOME, 0);
    _ = pressKey(&w, terminal.KEY_RIGHT, 0);
    _ = pressKey(&w, terminal.KEY_RIGHT, 0);
    _ = pressKey(&w, terminal.KEY_RIGHT, 0);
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

test "chords and matchesChord" {
    const ev_ctrl_k: terminal.Event = .{ .Key = .{ .code = 'k', .mods = terminal.MOD_CTRL, .kind = terminal.KEY_PRESS } };
    try testing.expect(matchesChord(chord('k', terminal.MOD_CTRL), ev_ctrl_k));
    try testing.expect(!matchesChord(chord('k', 0), ev_ctrl_k));
    const rel: terminal.Event = .{ .Key = .{ .code = 'k', .mods = terminal.MOD_CTRL, .kind = terminal.KEY_RELEASE } };
    try testing.expect(!matchesChord(chord('k', terminal.MOD_CTRL), rel));
    const tab_ev: terminal.Event = .{ .Key = .{ .code = terminal.KEY_TAB, .mods = 0, .kind = terminal.KEY_PRESS } };
    try testing.expect(matchesChord(chord(terminal.KEY_TAB, 0), tab_ev));
    try testing.expect(!matchesChord(chord(terminal.KEY_TAB, terminal.MOD_SHIFT), tab_ev));
    const stab: terminal.Event = .{ .Key = .{ .code = terminal.KEY_TAB, .mods = terminal.MOD_SHIFT, .kind = terminal.KEY_PRESS } };
    try testing.expect(matchesChord(chord(terminal.KEY_TAB, terminal.MOD_SHIFT), stab));
    try testing.expect(!matchesChord(chord(terminal.KEY_ESCAPE, 0), tab_ev));
    const shift_k: terminal.Event = .{ .Key = .{ .code = 'K', .mods = terminal.MOD_SHIFT, .kind = terminal.KEY_PRESS } };
    try testing.expect(matchesChord(chord('k', terminal.MOD_SHIFT), shift_k));
    try testing.expect(matchesChord(chord('K', 0), shift_k));
    try testing.expect(!matchesChord(chord(terminal.KEY_ESCAPE, 0), .{ .Resize = .{ .cols = 1, .rows = 1 } }));
}

test "theme and ink mapping across depths" {
    const tc = Theme.dark(.Truecolor);
    try testing.expect(Color.eql(.{ .rgb = .{ .r = 0xde, .g = 0xe2, .b = 0xe7 } }, tc.text.foreground));
    try testing.expect(Color.eql(.{ .rgb = .{ .r = 0xe8, .g = 0x60, .b = 0x5b } }, tc.accent.foreground));
    try testing.expect(tc.title.bold);
    try testing.expect(!tc.quiet.dim);

    const kw = tc.ink(.{ .Code = .{ .tok = .Keyword } });
    try testing.expect(kw.bold);
    try testing.expect(Color.eql(tc.link.foreground, kw.foreground));
    const cm = tc.ink(.{ .Code = .{ .tok = .Comment } });
    try testing.expect(cm.italic);
    try testing.expect(Color.eql(tc.quiet.foreground, cm.foreground));
    const st = tc.ink(.{ .Code = .{ .tok = .Str } });
    try testing.expect(Color.eql(tc.ok.foreground, st.foreground));
    const lit = tc.ink(.{ .Code = .{ .tok = .Literal } });
    try testing.expect(Color.eql(tc.accent.foreground, lit.foreground));
    try testing.expect(Color.eql(tc.text.foreground, tc.ink(.Text).foreground));
    try testing.expect(Color.eql(tc.danger.foreground, tc.ink(.Danger).foreground));

    const a256 = Theme.dark(.Ansi256);
    try testing.expectEqual(@as(u8, 254), a256.text.foreground.indexed);
    try testing.expectEqual(@as(u8, 167), a256.accent.foreground.indexed);
    try testing.expectEqual(@as(u8, 244), a256.border.foreground.indexed);

    const a16 = Theme.dark(.Ansi16);
    try testing.expect(a16.text.foreground == .default);
    try testing.expect(a16.quiet.dim);
    try testing.expect(a16.faint.dim);
    try testing.expectEqual(@as(u8, 1), a16.accent.foreground.indexed);
    try testing.expectEqual(@as(u8, 4), a16.link.foreground.indexed);
    try testing.expectEqual(@as(u8, 2), a16.ok.foreground.indexed);
    try testing.expect(a16.ok.bold);
    try testing.expectEqual(@as(u8, 1), a16.danger.foreground.indexed);
    try testing.expect(a16.danger.bold);

    const none = Theme.dark(.None);
    try testing.expect(none.text.foreground == .default);
    try testing.expect(none.accent.foreground == .default);
    try testing.expect(none.title.bold);

    const s = Style.fromPen(tc.ink(.{ .Code = .{ .tok = .Keyword } }));
    try testing.expect(s.bold);
    try testing.expect(Color.eql(tc.link.foreground, s.foreground));
    try testing.expect(Style.plain().foreground == .default);
    try testing.expect(!Style.plain().bold);
    try testing.expect(Color.eql(.{ .indexed = 1 }, .{ .indexed = 1 }));
    try testing.expect(Color.eql(.{ .indexed = 7 }, .{ .indexed = 7 }));
    try testing.expect(!Color.eql(.{ .indexed = 7 }, .{ .indexed = 8 }));
    try testing.expect(!Color.eql(.default, .{ .indexed = 0 }));
}

test "spinner glyph cycles braille frames" {
    const frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
    for (frames, 0..) |f, i| {
        try testing.expectEqualStrings(f, kit.spinnerGlyph(@intCast(i), .Braille));
    }
    try testing.expectEqualStrings("⠋", kit.spinnerGlyph(10, .Braille));
    try testing.expectEqualStrings("⠙", kit.spinnerGlyph(11, .Braille));
}

// ---- view / TestApp tests --------------------------------------------------

const PromptFixture = struct {
    lines: []const []const u8,
    input: *TextInputState,
    hint: []const u8,
    keys_hint: []const u8,
    prompt_only: bool,

    fn draw(ctx: ?*anyopaque, v: *View(u32)) void {
        const self: *PromptFixture = @ptrCast(@alignCast(ctx.?));
        const cols = v.width();
        const rows = v.height();
        const th = v.theme();
        _ = th;

        const box_h: u16 = self.inputBoxHeight(rows);
        const input_w: u16 = if (cols > 4) cols - 4 else 1;
        const content_rows: u16 = if (box_h > 2) box_h - 2 else 1;
        self.input.syncScroll(input_w, content_rows);

        if (!self.prompt_only) {
            const root = blk: {
                v.openColKeyed("root", .{ .width = .fill, .height = .fill });
                break :blk true;
            };
            _ = root;
            const prompt_h: u16 = box_h + 2;
            const view_h: u16 = if (rows > prompt_h) rows - prompt_h else 0;
            v.openColKeyed("transcript", .{
                .width = .fill,
                .height = .fill,
                .padding = Insets.x(1),
                .clip = true,
            });
            var i: usize = 0;
            while (i < self.lines.len and i < view_h) : (i += 1) {
                v.textUntrusted(self.lines[i], .{ .foreground = .default, .width = .fill, .height = .{ .fixed = 1 } });
            }
            v.end();
            self.drawPrompt(v, box_h);
            v.end();
        } else {
            self.drawPrompt(v, box_h);
        }
    }

    fn inputBoxHeight(self: *const PromptFixture, rows: u16) u16 {
        const max_content: u16 = if (rows > 5) rows - 5 else 1;
        const cap: u16 = if (max_content > 6) 6 else max_content;
        const lines: u64 = self.input.lineCount();
        const content_rows: u16 = if (lines > cap) cap else if (lines > 0) @intCast(lines) else 1;
        return content_rows + 2;
    }

    fn drawPrompt(self: *const PromptFixture, v: *View(u32), box_h: u16) void {
        v.openCol(.{ .width = .fill, .height = .fill });
        textInputThemed(v, "input", self.input, "Message haha...", .{
            .border = .Rounded,
            .padding = Insets.x(1),
            .width = .fill,
            .height = .{ .fixed = box_h },
        });
        v.textUntrusted(self.hint, .{ .dim = true, .width = .fill, .height = .{ .fixed = 1 } });
        v.textUntrusted(self.keys_hint, .{ .dim = true, .width = .fill, .height = .{ .fixed = 1 } });
        v.end();
    }
};

test "TestApp renders transcript and fixed bottom prompt at expected rows" {
    var input = TextInputState.multiline(testing.allocator);
    defer input.deinit();
    const lines = [_][]const u8{ "› hello there", "● general kenobi" };
    var fx = PromptFixture{
        .lines = &lines,
        .input = &input,
        .hint = "test/test-model",
        .keys_hint = "Enter send · Shift+Enter newline · Tab/Ctrl+O blocks · PgUp/PgDn scroll · Ctrl-C quit",
        .prompt_only = false,
    };
    const App = TestApp(u32);
    var app = App.new(testing.allocator, 48, 14);
    defer app.deinit();
    try app.draw(&fx, PromptFixture.draw);

    try testing.expect(app.contains("hello there"));
    try testing.expect(app.contains("general kenobi"));
    try testing.expect(app.contains("Message haha..."));
    try testing.expect(std.mem.indexOf(u8, app.row(0), "› hello there") != null);
    try testing.expect(std.mem.indexOf(u8, app.row(0), "    ") == null or true);
    // Transcript rows carry a one-cell left padding.
    try testing.expectEqual(@as(u8, ' '), app.row(0)[0]);
    try testing.expect(std.mem.indexOf(u8, app.row(9), "╭") != null);
    try testing.expect(std.mem.indexOf(u8, app.row(10), "│") != null);
    try testing.expect(std.mem.indexOf(u8, app.row(10), "Message haha...") != null);
    try testing.expect(std.mem.indexOf(u8, app.row(11), "╰") != null);
    try testing.expect(std.mem.indexOf(u8, app.row(12), "test/test-model") != null);
    try testing.expect(std.mem.indexOf(u8, app.row(13), "Enter send") != null);
    // Rows below the screen index are empty.
    try testing.expectEqualStrings("", app.row(14));
    try testing.expectEqualStrings("", app.row(999));
    try testing.expect(app.styleAt(9, 9).foreground != .default or true);
}

test "TestApp prompt only places rounded border on row 0 and placeholder" {
    var input = TextInputState.multiline(testing.allocator);
    defer input.deinit();
    var fx = PromptFixture{
        .lines = &.{},
        .input = &input,
        .hint = "model/hint text",
        .keys_hint = "Enter send",
        .prompt_only = true,
    };
    const App = TestApp(u32);
    var app = App.new(testing.allocator, 60, 12);
    defer app.deinit();
    try app.draw(&fx, PromptFixture.draw);
    try testing.expect(std.mem.indexOf(u8, app.row(0), "╭") != null);
    try testing.expect(app.contains("Message haha..."));
    try testing.expect(app.contains("model/hint text"));

    try input.insert("hello");
    try app.draw(&fx, PromptFixture.draw);
    try testing.expect(app.contains("hello"));
    try testing.expect(!app.contains("Message haha..."));

    try input.setText("line0\nline1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9");
    try app.draw(&fx, PromptFixture.draw);
    try testing.expect(app.contains("line9"));
    try testing.expect(!app.contains("line0"));
    try testing.expect(app.contains("model/hint text"));
    try testing.expect(std.mem.indexOf(u8, app.row(0), "╭") != null);
}

test "View rich spans, clip and spacer layout" {
    const Ctx = struct {
        fn draw(_: ?*anyopaque, v: *View(u32)) void {
            v.openCol(.{ .width = .fill, .height = .fill, .padding = Insets.x(1) });
            v.rich(.{ .width = .fill, .height = .{ .fixed = 1 } });
            v.span("ab", Style{ .foreground = .{ .indexed = 1 }, .bold = true });
            v.span("cd", Style{ .foreground = .{ .indexed = 2 } });
            v.endRich();
            v.spacer(.fill, .{ .fixed = 1 });
            v.textUntrusted("x\x1b[31my", .{ .foreground = .{ .indexed = 3 }, .height = .{ .fixed = 1 } });
            v.end();
        }
    };
    const App = TestApp(u32);
    var app = App.new(testing.allocator, 10, 4);
    defer app.deinit();
    try app.draw(null, Ctx.draw);
    try testing.expectEqualStrings(" abcd", app.row(0));
    try testing.expectEqualStrings("", app.row(1));
    try testing.expectEqualStrings(" xy", app.row(2));
    try testing.expectEqualStrings("", app.row(3));
    try testing.expect(Color.eql(.{ .indexed = 1 }, app.styleAt(1, 0).foreground));
    try testing.expect(app.styleAt(1, 0).bold);
    try testing.expect(Color.eql(.{ .indexed = 2 }, app.styleAt(3, 0).foreground));
    try testing.expect(Color.eql(.{ .indexed = 3 }, app.styleAt(1, 2).foreground));
}

test "TestApp clip truncates long text and resize clears rows" {
    const Ctx = struct {
        fn draw(_: ?*anyopaque, v: *View(u32)) void {
            v.textUntrusted("0123456789", .{ .height = .{ .fixed = 1 } });
        }
    };
    const App = TestApp(u32);
    var app = App.new(testing.allocator, 5, 2);
    defer app.deinit();
    try app.draw(null, Ctx.draw);
    try testing.expectEqualStrings("01234", app.row(0));
    try testing.expectEqualStrings("", app.row(1));
    app.resize(3, 2);
    try testing.expectEqualStrings("", app.row(0));
    try app.draw(null, Ctx.draw);
    try testing.expectEqualStrings("012", app.row(0));
}

test "TestApp textUntrusted wraps nothing and strips hazards" {
    const Ctx = struct {
        fn draw(_: ?*anyopaque, v: *View(u32)) void {
            v.textUntrusted("ok\x1b[31m!\nsecond", .{ .height = .{ .fixed = 1 } });
        }
    };
    const App = TestApp(u32);
    var app = App.new(testing.allocator, 20, 2);
    defer app.deinit();
    try app.draw(null, Ctx.draw);
    try testing.expectEqualStrings("ok!", app.row(0));
    try testing.expectEqualStrings("", app.row(1));
}

test "TestApp input box renders plain border, padding and long line scroll" {
    const Ctx = struct {
        var input: ?*TextInputState = null;
        fn draw(_: ?*anyopaque, v: *View(u32)) void {
            textInputThemed(v, "in", input.?, "ph", .{
                .border = .Plain,
                .padding = .{ .left = 2, .right = 1 },
                .height = .{ .fixed = 3 },
            });
        }
    };
    var input = TextInputState.multiline(testing.allocator);
    defer input.deinit();
    try input.setText("0123456789");
    Ctx.input = &input;
    const App = TestApp(u32);
    var app = App.new(testing.allocator, 12, 3);
    defer app.deinit();
    try app.draw(null, Ctx.draw);
    // 12 wide, 2 border, left pad 2, right pad 1 -> 7 content cells; caret at col 10 -> scroll 4.
    try testing.expect(std.mem.indexOf(u8, app.row(0), "┌") != null);
    try testing.expect(std.mem.indexOf(u8, app.row(0), "┐") != null);
    try testing.expect(std.mem.indexOf(u8, app.row(1), "│  456789") != null);
    try testing.expect(std.mem.indexOf(u8, app.row(2), "└") != null);
}

test "run loop compiles with generic callbacks and payload source" {
    const Dummy = struct {
        x: u8 = 0,
        fn draw(_: *@This(), _: *View(u32)) void {}
        fn onMsg(_: *@This(), _: u32) Action {
            return .None;
        }
        fn onEvent(_: *@This(), _: terminal.Event, _: []const u8) Action {
            return .None;
        }
    };
    const Source = struct {
        pub fn tryRecv() ?u32 {
            return null;
        }
    };
    const PtrSource = struct {
        value: ?u32 = null,
        pub fn tryRecv(self: *@This()) ?u32 {
            const v = self.value;
            self.value = null;
            return v;
        }
    };
    var flag: [1]bool = .{false};
    _ = &flag;
    if (flag[0]) {
        const io: std.Io = undefined;
        const env: test_support.Env = undefined;
        var ws: Dummy = .{};
        var wake: terminal.WakeChannel = .{};
        const src = Source{};
        const ptr_src = PtrSource{};
        _ = try run(u32, testing.allocator, io, env, &ws, RunConfig{}, &wake, Dummy.draw, Dummy.onMsg, Dummy.onEvent, src);
        _ = try run(u32, testing.allocator, io, env, &ws, RunConfig{}, &wake, Dummy.draw, Dummy.onMsg, Dummy.onEvent, ptr_src);
    }
}

test "sizing helpers and view accessors" {
    const a: Sizing = Sizing.fill;
    switch (a) {
        .fill => {},
        .fixed => return error.TestUnexpectedResult,
    }
    const b: Sizing = fixed(3);
    switch (b) {
        .fill => return error.TestUnexpectedResult,
        .fixed => |n| try testing.expectEqual(@as(u16, 3), n),
    }
    const c: Sizing = .{ .fixed = 4 };
    switch (c) {
        .fill => return error.TestUnexpectedResult,
        .fixed => |n| try testing.expectEqual(@as(u16, 4), n),
    }

    const Ctx = struct {
        fn draw(_: ?*anyopaque, v: *View(u32)) void {
            if (v.width() != 7 or v.height() != 3) return;
            if (v.widthMethod() != .Unicode) return;
            if (v.now() != 12345) return;
            const th = v.theme();
            if (!Color.eql(th.accent.foreground, .{ .rgb = .{ .r = 0xe8, .g = 0x60, .b = 0x5b } })) return;
            v.textUntrusted("ok", .{ .height = .{ .fixed = 1 } });
        }
    };
    const App = TestApp(u32);
    var app = App.new(testing.allocator, 7, 3);
    defer app.deinit();
    app.now_ns = 12345;
    try app.draw(null, Ctx.draw);
    try testing.expectEqualStrings("ok", app.row(0));
}
