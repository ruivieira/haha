//! Docked plan review form: visibility, selection, key handling, layout height
//! and drawing. Modeled after the permission and todo panels.

const std = @import("std");
const vaxis = @import("vaxis");
const textlib = @import("text.zig");
const tui = @import("tui.zig");

pub const Row = struct {
    label: []const u8,
    desc: []const u8,
};

pub const rows = [_]Row{
    .{ .label = "Refine plan", .desc = "Dismiss and keep editing the plan" },
    .{ .label = "Clear context and implement", .desc = "Start fresh session, then implement the plan" },
    .{ .label = "Implement plan", .desc = "Keep current context, implement the plan" },
};

pub const Action = enum {
    none,
    consumed,
    hide,
    refine,
    clear_and_implement,
    implement,
};

const Visibility = enum { hidden, shown, user_dismissed };

pub const PlanForm = struct {
    visibility: Visibility = .hidden,
    selected: usize = 0,

    pub fn isVisible(self: *const PlanForm) bool {
        return self.visibility == .shown;
    }

    pub fn isDismissed(self: *const PlanForm) bool {
        return self.visibility == .user_dismissed;
    }

    pub fn onPlanReady(self: *PlanForm) void {
        self.visibility = .shown;
        self.selected = 0;
    }

    /// Hide a visible form as a user dismissal. Returns true when a visible
    /// form was hidden so callers can show the reopen hint once.
    pub fn hide(self: *PlanForm) bool {
        if (self.visibility != .shown) return false;
        self.visibility = .user_dismissed;
        return true;
    }

    pub fn toggle(self: *PlanForm) bool {
        if (self.isVisible()) {
            _ = self.hide();
        } else {
            self.selected = 0;
            self.visibility = .shown;
        }
        return true;
    }

    pub fn reset(self: *PlanForm) void {
        self.visibility = .hidden;
        self.selected = 0;
    }

    pub fn moveUp(self: *PlanForm) bool {
        if (self.selected == 0) return false;
        self.selected -= 1;
        return true;
    }

    pub fn moveDown(self: *PlanForm) bool {
        if (self.selected + 1 >= rows.len) return false;
        self.selected += 1;
        return true;
    }

    fn actionForSelected(self: *const PlanForm) Action {
        return switch (self.selected) {
            0 => .refine,
            1 => .clear_and_implement,
            2 => .implement,
            else => .hide,
        };
    }

    /// Keys while the form is shown: Up/Down move, Enter activates, Esc and
    /// Ctrl+G dismiss. Every other key is captured and ignored so typing
    /// cannot leak into the prompt behind the form.
    pub fn handleKey(self: *PlanForm, key: vaxis.Key) Action {
        if (!self.isVisible()) return .none;
        if (key.matches(vaxis.Key.up, .{})) {
            _ = self.moveUp();
            return .consumed;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            _ = self.moveDown();
            return .consumed;
        }
        if (key.matches(vaxis.Key.enter, .{})) return self.actionForSelected();
        if (key.matches(vaxis.Key.escape, .{})) return .hide;
        if (key.matches('g', .{ .ctrl = true })) return .hide;
        return .consumed;
    }

    fn visibleRows(self: *const PlanForm, available: u16) usize {
        _ = self;
        if (available < 4) return 0;
        const content_max: usize = available - 2;
        const rows_budget = content_max - 1;
        return @min(rows.len, rows_budget);
    }

    fn firstVisible(self: *const PlanForm, visible: usize) usize {
        if (visible == 0) return 0;
        const max_first = rows.len - visible;
        const want = self.selected -| (visible - 1);
        return @min(want, max_first);
    }
};

/// Height of the review panel including rounded borders and hint row.
/// `reserved` rows are already claimed by lower panels (prompt, todos,
/// permission).
pub fn panelHeight(form: *const PlanForm, rows_available: u16, reserved: u16) u16 {
    if (!form.isVisible()) return 0;
    const available = rows_available -| reserved;
    const visible = form.visibleRows(available);
    if (visible == 0) return 0;
    return @intCast(visible + 3);
}

const TITLE: []const u8 = " Plan complete ";
const HINT: []const u8 = "↑↓ select · Enter confirm · Esc dismiss";
const ELLIPSIS: []const u8 = "…";

/// Write a persistent text slice up to `max_col`; returns false when the
/// text did not fit. Cell graphemes borrow from static strings, never from a
/// temporary stack buffer.
fn writeTextClipped(
    box: vaxis.Window,
    row: u16,
    col: *u16,
    max_col: u16,
    text: []const u8,
    style: vaxis.Style,
    method: textlib.WidthMethod,
) bool {
    var it = vaxis.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        const bytes = g.bytes(text);
        const w_u = textlib.strWidthWith(bytes, method);
        if (w_u == 0) continue;
        if (@as(u64, col.*) + w_u > max_col) return false;
        const w: u16 = @intCast(w_u);
        box.writeCell(col.*, row, .{
            .char = .{ .grapheme = bytes, .width = @intCast(w) },
            .style = style,
        });
        col.* += w;
    }
    return true;
}

fn writeRow(
    box: vaxis.Window,
    row: u16,
    marker: []const u8,
    label: []const u8,
    desc: []const u8,
    label_style: vaxis.Style,
    desc_style: vaxis.Style,
    method: textlib.WidthMethod,
) void {
    const inner_w = box.width;
    if (inner_w == 0) return;
    const pieces = [_]struct { text: []const u8, style: vaxis.Style }{
        .{ .text = marker, .style = label_style },
        .{ .text = label, .style = label_style },
        .{ .text = "  ", .style = desc_style },
        .{ .text = desc, .style = desc_style },
    };
    var full_width: u64 = 0;
    for (pieces) |piece| full_width += textlib.strWidthWith(piece.text, method);
    if (full_width <= inner_w) {
        var col: u16 = 0;
        for (pieces) |piece| {
            _ = writeTextClipped(box, row, &col, inner_w, piece.text, piece.style, method);
        }
        return;
    }
    const budget: u16 = inner_w -| 1;
    var col: u16 = 0;
    var truncated = false;
    for (pieces) |piece| {
        if (!writeTextClipped(box, row, &col, budget, piece.text, piece.style, method)) {
            truncated = true;
            break;
        }
    }
    if (truncated and col < inner_w) {
        var ell_col = col;
        _ = writeTextClipped(box, row, &ell_col, inner_w, ELLIPSIS, desc_style, method);
    }
}

pub fn draw(form: *const PlanForm, win: vaxis.Window, th: tui.Theme, y_off: u16, height: u16) void {
    if (!form.isVisible() or height < 4 or win.width < 2) return;
    const box = win.child(.{
        .y_off = @intCast(y_off),
        .width = win.width,
        .height = height,
        .border = .{
            .where = .all,
            .glyphs = .single_rounded,
            .style = th.border,
        },
    });

    const inner_w: u16 = box.width;
    if (inner_w > 0) {
        const title_w: u16 = @min(@as(u16, @intCast(TITLE.len)), inner_w);
        const title_win = win.child(.{
            .x_off = 1,
            .y_off = @intCast(y_off),
            .width = title_w,
            .height = 1,
        });
        tui.printRow(title_win, 0, &.{.{ .text = TITLE[0..title_w], .style = th.mode_plan }});
    }

    const content_h: u16 = height - 2;
    const visible: usize = @min(rows.len, @as(usize, content_h - 1));
    const first = form.firstVisible(visible);
    const method = tui.widthMethodFor(win.screen.width_method);
    var selected_style = th.mode_plan;
    selected_style.bold = true;

    var i: usize = 0;
    while (i < visible) : (i += 1) {
        const row = rows[first + i];
        const selected = first + i == form.selected;
        const marker: []const u8 = if (selected) "› " else "  ";
        const label_style = if (selected) selected_style else th.text;
        const desc_style = if (selected) selected_style else th.quiet;
        writeRow(box, @intCast(i), marker, row.label, row.desc, label_style, desc_style, method);
    }

    if (content_h >= 1) {
        const hint_row: u16 = content_h - 1;
        var col: u16 = 0;
        _ = writeTextClipped(box, hint_row, &col, inner_w, HINT, th.quiet, method);
    }
}

fn keyEvent(code: u21, mods: vaxis.Key.Modifiers) vaxis.Key {
    return .{ .codepoint = code, .mods = mods };
}

test "plan form visibility toggle dismiss and reset" {
    var form = PlanForm{};
    try std.testing.expect(!form.isVisible());
    try std.testing.expect(!form.isDismissed());
    form.onPlanReady();
    try std.testing.expect(form.isVisible());
    try std.testing.expect(form.hide());
    try std.testing.expect(!form.isVisible());
    try std.testing.expect(form.isDismissed());
    try std.testing.expect(!form.hide());
    form.onPlanReady();
    try std.testing.expect(form.isVisible());
    form.reset();
    try std.testing.expect(!form.isVisible());
    try std.testing.expect(!form.isDismissed());
    try std.testing.expectEqual(@as(usize, 0), form.selected);
}

test "plan form selection clamps and keys capture unknown input" {
    var form = PlanForm{};
    try std.testing.expectEqual(Action.none, form.handleKey(keyEvent('x', .{})));
    form.onPlanReady();
    try std.testing.expectEqual(Action.consumed, form.handleKey(keyEvent(vaxis.Key.down, .{})));
    try std.testing.expectEqual(@as(usize, 1), form.selected);
    try std.testing.expectEqual(Action.consumed, form.handleKey(keyEvent(vaxis.Key.down, .{})));
    try std.testing.expectEqual(Action.consumed, form.handleKey(keyEvent(vaxis.Key.down, .{})));
    try std.testing.expectEqual(@as(usize, 2), form.selected);
    try std.testing.expectEqual(Action.consumed, form.handleKey(keyEvent(vaxis.Key.up, .{})));
    try std.testing.expectEqual(@as(usize, 1), form.selected);
    try std.testing.expectEqual(Action.consumed, form.handleKey(keyEvent('x', .{})));
    try std.testing.expectEqual(@as(usize, 1), form.selected);
    try std.testing.expectEqual(Action.hide, form.handleKey(keyEvent(vaxis.Key.escape, .{})));
    try std.testing.expectEqual(Action.hide, form.handleKey(keyEvent('g', .{ .ctrl = true })));
}

test "plan form enter dispatches rows" {
    var form = PlanForm{};
    form.onPlanReady();
    form.selected = 0;
    try std.testing.expectEqual(Action.refine, form.handleKey(keyEvent(vaxis.Key.enter, .{})));
    form.selected = 1;
    try std.testing.expectEqual(Action.clear_and_implement, form.handleKey(keyEvent(vaxis.Key.enter, .{})));
    form.selected = 2;
    try std.testing.expectEqual(Action.implement, form.handleKey(keyEvent(vaxis.Key.enter, .{})));
}

test "plan form panel height clamps on tiny screens" {
    var form = PlanForm{};
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&form, 20, 5));
    form.onPlanReady();
    try std.testing.expectEqual(@as(u16, 6), panelHeight(&form, 20, 5));
    try std.testing.expectEqual(@as(u16, 6), panelHeight(&form, 20, 14));
    try std.testing.expectEqual(@as(u16, 4), panelHeight(&form, 9, 5));
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&form, 8, 5));
    form.reset();
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&form, 20, 5));
}

test "plan form draws title selection ellipsis and hint" {
    var form = PlanForm{};
    form.onPlanReady();
    const Ctx = struct {
        form: *const PlanForm,
        fn render(ctx: *const @This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            draw(ctx.form, win, th, 0, panelHeight(ctx.form, win.height, 0));
        }
    };
    const ctx = Ctx{ .form = &form };
    var app = tui.TestApp(u32).new(std.testing.allocator, 48, 8);
    defer app.deinit();
    try app.drawWith(&ctx, Ctx.render);

    try std.testing.expect(std.mem.startsWith(u8, app.row(0), "╭ Plan complete "));
    try std.testing.expect(std.mem.indexOf(u8, app.row(1), "› Refine plan") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.row(2), "Clear context and implement") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.row(3), "Implement plan") != null);
    try std.testing.expect(app.contains("↑↓ select · Enter confirm · Esc dismiss"));

    form.selected = 2;
    try app.drawWith(&ctx, Ctx.render);
    try std.testing.expect(std.mem.indexOf(u8, app.row(1), "› Refine plan") == null);
    try std.testing.expect(std.mem.indexOf(u8, app.row(3), "› Implement plan") != null);

    // Narrow terminal clips descriptions with an ellipsis.
    app.resize(24, 8);
    try app.drawWith(&ctx, Ctx.render);
    try std.testing.expect(app.contains("…"));
}
