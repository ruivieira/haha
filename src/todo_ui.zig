//! Docked todo panel component: layout height and drawing.

const std = @import("std");
const vaxis = @import("vaxis");
const textlib = @import("text.zig");
const tui = @import("tui.zig");
const todo = @import("todo.zig");

pub fn panelHeight(todos: []const todo.Item, hidden: bool, rows: u16, prompt_h: u16) u16 {
    if (hidden or todos.len == 0) return 0;
    const available = rows -| prompt_h;
    if (available <= 2) return 0;
    const max_content: usize = available - 2;
    const content_rows = @min(todos.len, max_content);
    return @intCast(content_rows + 2);
}

fn styleFor(status: todo.Status, th: tui.Theme) vaxis.Style {
    return switch (status) {
        .completed => th.todo_completed,
        .in_progress => th.todo_in_progress,
        .pending => th.todo_pending,
        .cancelled => th.todo_cancelled,
    };
}

const TITLE: []const u8 = " Todos ";
const FOOTER: []const u8 = "Ctrl+T to hide";

pub fn draw(todos: []const todo.Item, win: vaxis.Window, th: tui.Theme, y_off: u16, height: u16) void {
    if (height < 3 or win.width < 2) return;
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

    const inner_w = win.width -| 2;
    if (inner_w > 0) {
        const title_w: u16 = @min(@as(u16, @intCast(TITLE.len)), inner_w);
        const title_win = win.child(.{
            .x_off = 1,
            .y_off = @intCast(y_off),
            .width = title_w,
            .height = 1,
        });
        tui.printRow(title_win, 0, &.{.{ .text = TITLE[0..title_w], .style = th.border }});

        const footer_w: u16 = @min(@as(u16, @intCast(FOOTER.len)), inner_w);
        const footer_x: u16 = 1 + (inner_w - footer_w);
        const footer_win = win.child(.{
            .x_off = @intCast(footer_x),
            .y_off = @intCast(y_off + height - 1),
            .width = footer_w,
            .height = 1,
        });
        tui.printRow(footer_win, 0, &.{.{ .text = FOOTER[0..footer_w], .style = th.border }});
    }

    const content_h: u16 = height - 2;
    const wm = tui.widthMethodFor(win.screen.width_method);
    var row: u16 = 0;
    while (row < content_h and @as(usize, row) < todos.len) : (row += 1) {
        const item = todos[@intCast(row)];
        const style = styleFor(item.status, th);
        const marker = item.status.marker();
        tui.printRow(box, row, &.{
            .{ .text = marker, .style = style },
            .{ .text = " ", .style = style },
        });

        var col: u16 = @min(box.gwidth(marker) + 1, box.width);
        const content = item.content;
        var i: usize = 0;
        while (i < content.len) {
            const glen_u = textlib.firstGraphemeLen(content[i..]);
            const glen: usize = @intCast(@min(@max(@as(u64, 1), glen_u), @as(u64, @intCast(content.len - i))));
            const raw = content[i .. i + glen];
            i += glen;
            const hazards = std.mem.indexOfAny(u8, raw, "\n\t\r") != null;
            const glyph = if (hazards) " " else raw;
            if (hazards) {
                if (col >= box.width) break;
                box.writeCell(col, row, .{
                    .char = .{ .grapheme = glyph, .width = 1 },
                    .style = style,
                });
                col += 1;
                continue;
            }
            const gw_u = textlib.strWidthWith(glyph, wm);
            if (gw_u == 0) continue;
            const remaining: u64 = box.width -| col;
            if (gw_u > remaining) break;
            const gw: u16 = @intCast(gw_u);
            box.writeCell(col, row, .{
                .char = .{ .grapheme = glyph, .width = @intCast(gw) },
                .style = style,
            });
            col += gw;
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "todo panel clips oversized grapheme widths before narrowing" {
    const allocator = std.testing.allocator;
    const count = 32768;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.ensureTotalCapacity(allocator, count * 4 + (count - 1) * 3);
    for (0..count) |idx| {
        if (idx != 0) buf.appendSliceAssumeCapacity("\u{200D}");
        buf.appendSliceAssumeCapacity("\u{1F468}");
    }
    const items = [_]todo.Item{.{ .content = buf.items, .status = .pending }};
    const Ctx = struct {
        items: []const todo.Item,
        fn render(ctx: *const @This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            draw(ctx.items, win, th, 0, 3);
        }
    };
    const ctx = Ctx{ .items = &items };
    var app = tui.TestApp(u32).new(allocator, 20, 4);
    defer app.deinit();
    app.screen.width_method = .wcwidth;
    try app.drawWith(&ctx, Ctx.render);
    try std.testing.expect(std.mem.startsWith(u8, app.row(1), "│[ ]"));
    try std.testing.expect(std.mem.endsWith(u8, app.row(1), "│"));
}

test "todo panel height hides empties and clamps to available rows" {
    const items = [_]todo.Item{
        .{ .content = "a", .status = .pending },
        .{ .content = "b", .status = .completed },
    };
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&items, true, 20, 5));
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&.{}, false, 20, 5));
    try std.testing.expectEqual(@as(u16, 4), panelHeight(&items, false, 20, 5));
    // rows - prompt_h = 2 is not enough for any content row.
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&items, false, 7, 5));
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&items, false, 5, 5));
    // rows - prompt_h = 4 leaves two content rows plus borders.
    try std.testing.expectEqual(@as(u16, 4), panelHeight(&items, false, 9, 5));

    const many = [_]todo.Item{
        .{ .content = "a", .status = .pending },
        .{ .content = "b", .status = .pending },
        .{ .content = "c", .status = .pending },
        .{ .content = "d", .status = .pending },
    };
    try std.testing.expectEqual(@as(u16, 4), panelHeight(&many, false, 9, 5));
}

test "todo panel draws title footer markers content and styles" {
    const items = [_]todo.Item{
        .{ .content = "done task", .status = .completed },
        .{ .content = "doing task", .status = .in_progress },
        .{ .content = "todo task", .status = .pending },
        .{ .content = "skip task", .status = .cancelled },
    };
    const Ctx = struct {
        items: []const todo.Item,
        fn render(ctx: *const @This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            draw(ctx.items, win, th, 0, 6);
        }
    };
    const ctx = Ctx{ .items = &items };
    var app = tui.TestApp(u32).new(std.testing.allocator, 40, 8);
    defer app.deinit();
    try app.drawWith(&ctx, Ctx.render);

    try std.testing.expect(std.mem.startsWith(u8, app.row(0), "╭ Todos "));
    try std.testing.expect(std.mem.endsWith(u8, app.row(0), "╮"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(1), "│[✓] done task"));
    try std.testing.expect(std.mem.endsWith(u8, app.row(1), "│"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(2), "│[•] doing task"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(3), "│[ ] todo task"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(4), "│[x] skip task"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(5), "╰"));
    try std.testing.expect(std.mem.endsWith(u8, app.row(5), "Ctrl+T to hide╯"));

    const th = tui.Theme.dark(.Truecolor);
    try std.testing.expect(vaxis.Color.eql(th.todo_completed.fg, app.styleAt(1, 1).fg));
    try std.testing.expect(vaxis.Color.eql(th.todo_in_progress.fg, app.styleAt(1, 2).fg));
    try std.testing.expect(vaxis.Color.eql(th.todo_pending.fg, app.styleAt(1, 3).fg));
    try std.testing.expect(vaxis.Color.eql(th.todo_cancelled.fg, app.styleAt(1, 4).fg));
    try std.testing.expect(app.styleAt(1, 4).strikethrough);
    try std.testing.expect(!app.styleAt(1, 1).strikethrough);
}

test "todo panel clips long lines and flattens newline tabs" {
    const long = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ-long-content";
    const items = [_]todo.Item{
        .{ .content = long, .status = .pending },
        .{ .content = "one\ntwo\tthree", .status = .completed },
    };
    const Ctx = struct {
        items: []const todo.Item,
        fn render(ctx: *const @This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            draw(ctx.items, win, th, 0, 4);
        }
    };
    const ctx = Ctx{ .items = &items };
    var app = tui.TestApp(u32).new(std.testing.allocator, 20, 6);
    defer app.deinit();
    try app.drawWith(&ctx, Ctx.render);

    // Newline and tab are flattened to single spaces and clipped to inner width.
    try std.testing.expectEqualStrings("│[ ] abcdefghijklmn│", app.row(1));
    try std.testing.expect(std.mem.startsWith(u8, app.row(2), "│[✓] one two three"));
    try std.testing.expect(std.mem.endsWith(u8, app.row(2), "│"));
    try std.testing.expectEqualStrings("╰────Ctrl+T to hide╯", app.row(3));
    try std.testing.expectEqualStrings("", app.row(4));
}

test "todo panel renders when given a small height clamps content" {
    const items = [_]todo.Item{
        .{ .content = "first", .status = .pending },
        .{ .content = "second", .status = .completed },
        .{ .content = "third", .status = .cancelled },
    };
    const Ctx = struct {
        items: []const todo.Item,
        fn render(ctx: *const @This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            const h = panelHeight(ctx.items, false, win.height, 0);
            draw(ctx.items, win, th, 0, h);
        }
    };
    const ctx = Ctx{ .items = &items };
    var app = tui.TestApp(u32).new(std.testing.allocator, 20, 5);
    defer app.deinit();
    try app.drawWith(&ctx, Ctx.render);

    // rows = 5 -> available content rows = 3 -> but panel + prompt? prompt_h = 0
    // here, so all three items fit: 3 + 2 = 5.
    try std.testing.expect(app.contains("first"));
    try std.testing.expect(app.contains("second"));
    try std.testing.expect(app.contains("third"));

    app.resize(20, 4);
    try app.drawWith(&ctx, Ctx.render);
    try std.testing.expect(app.contains("first"));
    try std.testing.expect(app.contains("second"));
    try std.testing.expect(!app.contains("third"));

    // hidden or empty renders nothing.
    const Empty = struct {
        fn render(_: *const @This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            const h = panelHeight(&.{}, false, win.height, 0);
            draw(&.{}, win, th, 0, h);
        }
    };
    var app2 = tui.TestApp(u32).new(std.testing.allocator, 20, 4);
    defer app2.deinit();
    try app2.drawWith(&Empty{}, Empty.render);
    try std.testing.expectEqualStrings("", app2.row(0));
}
