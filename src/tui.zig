//! Thin libvaxis integration: theme palette, event/loop types, drawing
//! helpers, and the screen-based test harness.

const std = @import("std");
const vaxis = @import("vaxis");
const textlib = @import("text.zig");

// ============================================================================
// Colors, styles, theme
// ============================================================================

pub const Color = vaxis.Color;
pub const Style = vaxis.Style;

pub const Tok = enum { Plain, Keyword, Type, Str, Comment, Literal };

pub const Ink = union(enum) {
    Text,
    Ok,
    Danger,
    Link,
    Code: struct { tok: Tok },
};

pub const ColorDepth = enum { None, Ansi16, Ansi256, Truecolor };

const C16 = union(enum) {
    default,
    dim,
    ansi: struct { n: u8, bold: bool },
};

pub const Theme = struct {
    text: Style = .{},
    title: Style = .{},
    accent: Style = .{},
    ok: Style = .{},
    danger: Style = .{},
    quiet: Style = .{},
    link: Style = .{},
    border: Style = .{},
    faint: Style = .{},
    todo_completed: Style = .{},
    todo_in_progress: Style = .{},
    todo_pending: Style = .{},
    todo_cancelled: Style = .{},
    tool_prefix: Style = .{},
    tool_path: Style = .{},
    tool_success: Style = .{},
    tool_error: Style = .{},
    keybind_key: Style = .{},
    keybind_desc: Style = .{},
    yolo: Style = .{},
    mode_build: Style = .{},
    mode_plan: Style = .{},
    block_bg: Color = .default,

    pub fn dark(depth: ColorDepth) Theme {
        const text_style = mkStyle(depth, .{ 0xde, 0xe2, 0xe7 }, 254, .default);
        var title_style = text_style;
        title_style.bold = true;
        const quiet_style = mkStyle(depth, .{ 0x9a, 0x9f, 0xa6 }, 247, .dim);
        const faint_style = mkStyle(depth, .{ 0x73, 0x78, 0x7f }, 244, .dim);
        const accent_style = mkStyle(depth, .{ 0xe8, 0x60, 0x5b }, 167, .{ .ansi = .{ .n = 1, .bold = false } });
        const link_style = mkStyle(depth, .{ 0x93, 0xba, 0xed }, 110, .{ .ansi = .{ .n = 4, .bold = false } });
        const ok_style = mkStyle(depth, .{ 0x7c, 0xcd, 0x8e }, 114, .{ .ansi = .{ .n = 2, .bold = true } });
        const danger_style = mkStyle(depth, .{ 0xfb, 0x98, 0x90 }, 210, .{ .ansi = .{ .n = 1, .bold = true } });
        const in_progress_style = mkStyle(depth, .{ 0xe5, 0xc0, 0x7b }, 179, .{ .ansi = .{ .n = 3, .bold = true } });
        var cancelled_style = danger_style;
        cancelled_style.strikethrough = true;
        const border_style = Style{ .fg = faint_style.fg };
        var tool_prefix_style = mkStyle(depth, .{ 0xe4, 0xe4, 0xe4 }, 254, .default);
        tool_prefix_style.bold = true;
        const tool_path_style = mkStyle(depth, .{ 0xd1, 0xbc, 0x8c }, 180, .{ .ansi = .{ .n = 3, .bold = false } });
        const tool_success_style = mkStyle(depth, .{ 0x9c, 0xcb, 0x7e }, 113, .{ .ansi = .{ .n = 2, .bold = false } });
        const tool_error_style = mkStyle(depth, .{ 0xff, 0x42, 0x58 }, 203, .{ .ansi = .{ .n = 1, .bold = true } });
        const keybind_key_style = mkStyle(depth, .{ 0xdc, 0x1f, 0x3a }, 161, .{ .ansi = .{ .n = 1, .bold = false } });
        const keybind_desc_style = mkStyle(depth, .{ 0x8a, 0x8a, 0x8a }, 245, .dim);
        const yolo_style = mkStyle(depth, .{ 0xff, 0x42, 0x58 }, 203, .{ .ansi = .{ .n = 1, .bold = true } });
        const block_bg: Color = switch (depth) {
            .Truecolor => .{ .rgb = .{ 0x1c, 0x1f, 0x26 } },
            .Ansi256 => .{ .index = 235 },
            .Ansi16, .None => .default,
        };
        return .{
            .text = text_style,
            .title = title_style,
            .accent = accent_style,
            .ok = ok_style,
            .danger = danger_style,
            .quiet = quiet_style,
            .link = link_style,
            .border = border_style,
            .faint = faint_style,
            .todo_completed = ok_style,
            .todo_in_progress = in_progress_style,
            .todo_pending = quiet_style,
            .todo_cancelled = cancelled_style,
            .tool_prefix = tool_prefix_style,
            .tool_path = tool_path_style,
            .tool_success = tool_success_style,
            .tool_error = tool_error_style,
            .keybind_key = keybind_key_style,
            .keybind_desc = keybind_desc_style,
            .yolo = yolo_style,
            .mode_build = quiet_style,
            .mode_plan = ok_style,
            .block_bg = block_bg,
        };
    }

    pub fn ink(self: Theme, ink_value: Ink) Style {
        return switch (ink_value) {
            .Text => self.text,
            .Ok => self.ok,
            .Danger => self.danger,
            .Link => self.link,
            .Code => |c| switch (c.tok) {
                .Plain => self.text,
                .Keyword => blk: {
                    var s = self.link;
                    s.bold = true;
                    break :blk s;
                },
                .Type => self.link,
                .Str => self.ok,
                .Comment => blk: {
                    var s = self.quiet;
                    s.italic = true;
                    break :blk s;
                },
                .Literal => self.accent,
            },
        };
    }
};

fn mkStyle(depth: ColorDepth, rgb: [3]u8, c256: u8, c16: C16) Style {
    var s = Style{};
    switch (depth) {
        .Truecolor => s.fg = .{ .rgb = rgb },
        .Ansi256 => s.fg = .{ .index = c256 },
        .Ansi16, .None => {
            switch (c16) {
                .default => {},
                .dim => s.dim = true,
                .ansi => |a| {
                    if (depth == .Ansi16) {
                        s.fg = .{ .index = a.n };
                        if (a.bold) s.bold = true;
                    }
                },
            }
        },
    }
    return s;
}

// ============================================================================
// Action, spinner
// ============================================================================

pub const Action = enum { None, Redraw, Quit };

pub const kit = struct {
    pub const SpinnerStyle = enum { Braille };

    pub fn spinnerGlyph(tick: u64, style: SpinnerStyle) []const u8 {
        _ = style;
        const frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
        return frames[@intCast(tick % frames.len)];
    }
};

// ============================================================================
// Events and wake-up
// ============================================================================

pub const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    paste: []const u8,
    winsize: vaxis.Winsize,
    wake: void,
    tick: void,
};

pub const Loop = vaxis.Loop(Event);

/// Callback abstraction so worker threads can post `.wake` without depending
/// on vaxis or the concrete event loop.
pub const Waker = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque) void,

    pub fn wake(self: Waker) void {
        self.func(self.ctx);
    }
};

// ============================================================================
// Drawing helpers
// ============================================================================

pub fn widthMethodFor(method: vaxis.gwidth.Method) textlib.WidthMethod {
    return switch (method) {
        .unicode => .Unicode,
        .wcwidth => .Wcwidth,
        .no_zwj => .NoZwj,
    };
}

/// Print styled segments at `row` without wrapping; the window clips overflow
/// and omits any grapheme that does not fit completely.
pub fn printRow(win: vaxis.Window, row: u16, segments: []const vaxis.Segment) void {
    if (row >= win.height) return;
    var col: u16 = 0;
    var stopped = false;
    for (segments) |segment| {
        var it = vaxis.unicode.graphemeIterator(segment.text);
        while (it.next()) |g| {
            const bytes = g.bytes(segment.text);
            if (std.mem.eql(u8, bytes, "\n")) {
                stopped = true;
                break;
            }
            const shown: []const u8 = if (bytes.len == 1 and bytes[0] == '\t') " " else bytes;
            const w = win.gwidth(shown);
            if (w == 0) continue;
            if (w > win.width - col) {
                stopped = true;
                break;
            }
            win.writeCell(col, row, .{
                .char = .{ .grapheme = shown, .width = @intCast(w) },
                .style = segment.style,
                .link = segment.link,
            });
            col += @intCast(w);
        }
        if (stopped) break;
    }
}

/// Fill an entire row with `style` (background and glyph defaults).
pub fn fillRow(win: vaxis.Window, row: u16, style: vaxis.Style) void {
    if (row >= win.height) return;
    const row_win = win.child(.{ .y_off = @intCast(row), .height = 1 });
    row_win.fill(.{ .style = style });
}

// ============================================================================
// TestApp
// ============================================================================

pub fn TestApp(comptime Msg: type) type {
    return struct {
        const Self = @This();
        pub const MsgType = Msg;

        allocator: std.mem.Allocator,
        cols: u16,
        rows: u16,
        screen: vaxis.Screen,
        row_bufs: std.ArrayList([]u8) = .empty,
        theme: Theme,
        now_ns: u64 = 0,

        pub fn new(allocator: std.mem.Allocator, cols: u16, rows: u16) Self {
            const winsize: vaxis.Winsize = .{
                .rows = rows,
                .cols = cols,
                .x_pixel = 0,
                .y_pixel = 0,
            };
            var screen = vaxis.Screen.init(allocator, winsize) catch @panic("out of memory");
            screen.width_method = .unicode;
            return .{
                .allocator = allocator,
                .cols = cols,
                .rows = rows,
                .screen = screen,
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
            self.screen.deinit(self.allocator);
        }

        pub fn resize(self: *Self, cols: u16, rows: u16) void {
            self.screen.deinit(self.allocator);
            const winsize: vaxis.Winsize = .{
                .rows = rows,
                .cols = cols,
                .x_pixel = 0,
                .y_pixel = 0,
            };
            self.screen = vaxis.Screen.init(self.allocator, winsize) catch @panic("out of memory");
            self.screen.width_method = .unicode;
            self.cols = cols;
            self.rows = rows;
            self.clearRows();
        }

        /// Clears the screen, builds a root window, invokes
        /// `drawFn(ctx, win, theme, now_ns)`, then rebuilds row strings.
        pub fn drawWith(self: *Self, ctx: anytype, drawFn: anytype) !void {
            self.screen.clear();
            self.screen.cursor_vis = false;
            self.screen.cursor = .{};
            const root: vaxis.Window = .{
                .x_off = 0,
                .y_off = 0,
                .parent_x_off = 0,
                .parent_y_off = 0,
                .width = self.cols,
                .height = self.rows,
                .screen = &self.screen,
            };
            drawFn(ctx, root, self.theme, self.now_ns);
            try self.rebuildRows();
        }

        fn rebuildRows(self: *Self) !void {
            self.clearRows();
            const cols_usize: usize = self.screen.width;
            const rows_usize: usize = @intCast(self.rows);
            var r: usize = 0;
            while (r < rows_usize) : (r += 1) {
                var list: std.ArrayList(u8) = .empty;
                defer list.deinit(self.allocator);
                var c: usize = 0;
                while (c < cols_usize) : (c += 1) {
                    const cell = self.screen.buf[r * cols_usize + c];
                    const glyph = cell.char.grapheme;
                    if (glyph.len == 0) {
                        c += @max(cell.char.width, 1) - 1;
                        continue;
                    }
                    try list.appendSlice(self.allocator, glyph);
                    const w: usize = @max(@as(usize, cell.char.width), 1);
                    if (w > 1) c += w - 1;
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
            if (col >= self.cols or row_idx >= self.rows) return Style{};
            const idx = @as(usize, @intCast(row_idx)) * @as(usize, self.cols) + @as(usize, @intCast(col));
            if (self.screen.buf.len == 0 or idx >= self.screen.buf.len) return Style{};
            return self.screen.buf[idx].style;
        }
    };
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn expectIndexed(c: Color, want: u8) !void {
    switch (c) {
        .index => |got| try testing.expectEqual(want, got),
        else => return error.TestUnexpectedResult,
    }
}

fn isDefaultColor(c: Color) bool {
    return switch (c) {
        .default => true,
        else => false,
    };
}

test "theme and ink mapping across depths" {
    const tc = Theme.dark(.Truecolor);
    try testing.expect(Color.eql(.{ .rgb = .{ 0xde, 0xe2, 0xe7 } }, tc.text.fg));
    try testing.expect(Color.eql(.{ .rgb = .{ 0xe8, 0x60, 0x5b } }, tc.accent.fg));
    try testing.expect(tc.title.bold);
    try testing.expect(!tc.quiet.dim);

    const kw = tc.ink(.{ .Code = .{ .tok = .Keyword } });
    try testing.expect(kw.bold);
    try testing.expect(Color.eql(tc.link.fg, kw.fg));
    const cm = tc.ink(.{ .Code = .{ .tok = .Comment } });
    try testing.expect(cm.italic);
    try testing.expect(Color.eql(tc.quiet.fg, cm.fg));
    const st = tc.ink(.{ .Code = .{ .tok = .Str } });
    try testing.expect(Color.eql(tc.ok.fg, st.fg));
    const lit = tc.ink(.{ .Code = .{ .tok = .Literal } });
    try testing.expect(Color.eql(tc.accent.fg, lit.fg));
    try testing.expect(Color.eql(tc.text.fg, tc.ink(.Text).fg));
    try testing.expect(Color.eql(tc.danger.fg, tc.ink(.Danger).fg));

    try testing.expect(Color.eql(tc.ok.fg, tc.todo_completed.fg));
    try testing.expect(Color.eql(.{ .rgb = .{ 0xe5, 0xc0, 0x7b } }, tc.todo_in_progress.fg));
    try testing.expect(Color.eql(tc.quiet.fg, tc.todo_pending.fg));
    try testing.expect(Color.eql(tc.danger.fg, tc.todo_cancelled.fg));
    try testing.expect(tc.todo_cancelled.strikethrough);
    try testing.expect(!tc.todo_in_progress.bold);

    try testing.expect(Color.eql(.{ .rgb = .{ 0xe4, 0xe4, 0xe4 } }, tc.tool_prefix.fg));
    try testing.expect(tc.tool_prefix.bold);
    try testing.expect(Color.eql(.{ .rgb = .{ 0xd1, 0xbc, 0x8c } }, tc.tool_path.fg));
    try testing.expect(Color.eql(.{ .rgb = .{ 0x9c, 0xcb, 0x7e } }, tc.tool_success.fg));
    try testing.expect(Color.eql(.{ .rgb = .{ 0xff, 0x42, 0x58 } }, tc.tool_error.fg));
    try testing.expect(Color.eql(.{ .rgb = .{ 0xdc, 0x1f, 0x3a } }, tc.keybind_key.fg));
    try testing.expect(Color.eql(.{ .rgb = .{ 0x8a, 0x8a, 0x8a } }, tc.keybind_desc.fg));
    try testing.expect(!tc.keybind_desc.dim);
    try testing.expect(Color.eql(.{ .rgb = .{ 0xff, 0x42, 0x58 } }, tc.yolo.fg));

    const a256 = Theme.dark(.Ansi256);
    try expectIndexed(a256.text.fg, 254);
    try expectIndexed(a256.accent.fg, 167);
    try expectIndexed(a256.border.fg, 244);
    try expectIndexed(a256.todo_in_progress.fg, 179);
    try expectIndexed(a256.todo_pending.fg, 247);
    try testing.expect(a256.todo_cancelled.strikethrough);
    try expectIndexed(a256.tool_prefix.fg, 254);
    try testing.expect(a256.tool_prefix.bold);
    try expectIndexed(a256.tool_path.fg, 180);
    try expectIndexed(a256.tool_success.fg, 113);
    try expectIndexed(a256.tool_error.fg, 203);
    try expectIndexed(a256.keybind_key.fg, 161);
    try expectIndexed(a256.keybind_desc.fg, 245);
    try testing.expect(!a256.keybind_desc.dim);
    try expectIndexed(a256.yolo.fg, 203);

    const a16 = Theme.dark(.Ansi16);
    try testing.expect(isDefaultColor(a16.text.fg));
    try testing.expect(a16.quiet.dim);
    try testing.expect(a16.faint.dim);
    try expectIndexed(a16.accent.fg, 1);
    try expectIndexed(a16.link.fg, 4);
    try expectIndexed(a16.ok.fg, 2);
    try testing.expect(a16.ok.bold);
    try expectIndexed(a16.danger.fg, 1);
    try testing.expect(a16.danger.bold);
    try expectIndexed(a16.todo_in_progress.fg, 3);
    try testing.expect(a16.todo_in_progress.bold);
    try testing.expect(a16.todo_pending.dim);
    try expectIndexed(a16.todo_cancelled.fg, 1);
    try testing.expect(a16.todo_cancelled.strikethrough);
    try testing.expect(isDefaultColor(a16.tool_prefix.fg));
    try testing.expect(a16.tool_prefix.bold);
    try expectIndexed(a16.tool_path.fg, 3);
    try expectIndexed(a16.tool_success.fg, 2);
    try expectIndexed(a16.tool_error.fg, 1);
    try testing.expect(a16.tool_error.bold);
    try expectIndexed(a16.keybind_key.fg, 1);
    try testing.expect(!a16.keybind_key.bold);
    try testing.expect(a16.keybind_desc.dim);
    try expectIndexed(a16.yolo.fg, 1);
    try testing.expect(a16.yolo.bold);

    const none = Theme.dark(.None);
    try testing.expect(isDefaultColor(none.text.fg));
    try testing.expect(isDefaultColor(none.accent.fg));
    try testing.expect(none.title.bold);
    try testing.expect(isDefaultColor(none.tool_prefix.fg));
    try testing.expect(none.tool_prefix.bold);
    try testing.expect(isDefaultColor(none.tool_path.fg));
    try testing.expect(isDefaultColor(none.tool_success.fg));
    try testing.expect(isDefaultColor(none.tool_error.fg));
    try testing.expect(isDefaultColor(none.keybind_key.fg));
    try testing.expect(isDefaultColor(none.keybind_desc.fg));
    try testing.expect(none.keybind_desc.dim);
    try testing.expect(isDefaultColor(none.yolo.fg));

    const s = tc.ink(.{ .Code = .{ .tok = .Keyword } });
    try testing.expect(s.bold);
    try testing.expect(Color.eql(tc.link.fg, s.fg));
    try testing.expect(isDefaultColor((Style{}).fg));
    try testing.expect(!(Style{}).bold);
    try testing.expect(Color.eql(.{ .index = 1 }, .{ .index = 1 }));
    try testing.expect(Color.eql(.{ .index = 7 }, .{ .index = 7 }));
    try testing.expect(!Color.eql(.{ .index = 7 }, .{ .index = 8 }));
    try testing.expect(!Color.eql(.default, .{ .index = 0 }));
}

test "spinner glyph cycles braille frames" {
    const frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
    for (frames, 0..) |f, i| {
        try testing.expectEqualStrings(f, kit.spinnerGlyph(@intCast(i), .Braille));
    }
    try testing.expectEqualStrings("⠋", kit.spinnerGlyph(10, .Braille));
    try testing.expectEqualStrings("⠙", kit.spinnerGlyph(11, .Braille));
}

test "waker invokes callback" {
    const C = struct {
        var called: usize = 0;
        fn wake(_: *anyopaque) void {
            called += 1;
        }
    };
    var dummy: u8 = 0;
    const w = Waker{ .ctx = @ptrCast(&dummy), .func = C.wake };
    w.wake();
    try testing.expectEqual(@as(usize, 1), C.called);
}

test "TestApp rows styles fill and clipping" {
    const Ctx = struct {
        fn draw(_: ?*anyopaque, win: vaxis.Window, th: Theme, now: u64) void {
            _ = th;
            _ = now;
            printRow(win, 0, &.{
                .{ .text = "ab", .style = .{ .fg = .{ .index = 1 }, .bold = true } },
                .{ .text = "cd", .style = .{ .fg = .{ .index = 2 } } },
            });
            fillRow(win, 1, .{ .bg = .{ .index = 3 } });
            printRow(win, 2, &.{.{ .text = "0123456789", .style = .{ .fg = .{ .index = 4 } } }});
        }
    };
    const App = TestApp(u32);
    var app = App.new(testing.allocator, 6, 4);
    defer app.deinit();
    try app.drawWith(null, Ctx.draw);
    try testing.expectEqualStrings("abcd", app.row(0));
    try testing.expectEqualStrings("", app.row(1));
    try testing.expectEqualStrings("012345", app.row(2));
    try testing.expectEqualStrings("", app.row(3));
    try testing.expect(Color.eql(.{ .index = 1 }, app.styleAt(0, 0).fg));
    try testing.expect(app.styleAt(0, 0).bold);
    try testing.expect(Color.eql(.{ .index = 2 }, app.styleAt(3, 0).fg));
    try testing.expect(Color.eql(.{ .index = 3 }, app.styleAt(4, 1).bg));
    try testing.expect(Color.eql(.{ .index = 4 }, app.styleAt(0, 2).fg));

    app.resize(3, 2);
    try testing.expectEqualStrings("", app.row(0));
    try app.drawWith(null, Ctx.draw);
    try testing.expectEqualStrings("abc", app.row(0));
    try testing.expectEqualStrings("", app.row(1));
}

test "TestApp skips wide glyph continuation cells and trims trailing spaces" {
    const Ctx = struct {
        fn draw(_: ?*anyopaque, win: vaxis.Window, th: Theme, now: u64) void {
            _ = th;
            _ = now;
            printRow(win, 0, &.{.{ .text = "a中b" }});
        }
    };
    const App = TestApp(u32);
    var app = App.new(testing.allocator, 8, 2);
    defer app.deinit();
    try app.drawWith(null, Ctx.draw);
    try testing.expectEqualStrings("a中b", app.row(0));
    try testing.expectEqualStrings("", app.row(1));
}

test "printRow omits graphemes that do not fit completely" {
    const Narrow = struct {
        fn draw(_: ?*anyopaque, win: vaxis.Window, th: Theme, now: u64) void {
            _ = th;
            _ = now;
            win.writeCell(2, 0, .{ .char = .{ .grapheme = "z", .width = 1 } });
            const child = win.child(.{ .x_off = 1, .width = 1, .height = 1 });
            printRow(child, 0, &.{.{ .text = "中a" }});
        }
    };
    const App = TestApp(u32);
    var app = App.new(testing.allocator, 4, 2);
    defer app.deinit();
    try app.drawWith(null, Narrow.draw);
    try testing.expectEqualStrings("  z", app.row(0));

    const WideSegments = struct {
        fn draw(_: ?*anyopaque, win: vaxis.Window, th: Theme, now: u64) void {
            _ = th;
            _ = now;
            const child = win.child(.{ .width = 3, .height = 1 });
            printRow(child, 0, &.{
                .{ .text = "ab" },
                .{ .text = "中c" },
            });
        }
    };
    var seg_app = App.new(testing.allocator, 6, 2);
    defer seg_app.deinit();
    try seg_app.drawWith(null, WideSegments.draw);
    try testing.expectEqualStrings("ab", seg_app.row(0));

    const Wide = struct {
        fn draw(_: ?*anyopaque, win: vaxis.Window, th: Theme, now: u64) void {
            _ = th;
            _ = now;
            const child = win.child(.{ .width = 2, .height = 1 });
            printRow(child, 0, &.{.{ .text = "中" }});
        }
    };
    var wide_app = App.new(testing.allocator, 4, 2);
    defer wide_app.deinit();
    try wide_app.drawWith(null, Wide.draw);
    try testing.expectEqualStrings("中", wide_app.row(0));
}

test "printRow renders tabs as one column space" {
    const Ctx = struct {
        fn draw(_: ?*anyopaque, win: vaxis.Window, th: Theme, now: u64) void {
            _ = th;
            _ = now;
            printRow(win, 0, &.{.{ .text = "a\tb" }});
        }
    };
    const App = TestApp(u32);
    var app = App.new(testing.allocator, 5, 2);
    defer app.deinit();
    try app.drawWith(null, Ctx.draw);
    try testing.expectEqualStrings("a b", app.row(0));
}

test "width method mapping" {
    try testing.expectEqual(textlib.WidthMethod.Unicode, widthMethodFor(.unicode));
    try testing.expectEqual(textlib.WidthMethod.Wcwidth, widthMethodFor(.wcwidth));
    try testing.expectEqual(textlib.WidthMethod.NoZwj, widthMethodFor(.no_zwj));
}
