//! Docked permission prompt panel: layout height, drawing, scrolling, and key mapping.

const std = @import("std");
const vaxis = @import("vaxis");
const tui = @import("tui.zig");
const permissions = @import("permissions.zig");
const textlib = @import("text.zig");

pub const PermissionPrompt = struct {
    allocator: std.mem.Allocator,
    tool: []const u8,
    label: []const u8 = "",
    scopes: []const []const u8,
    always_scopes: []const []const u8,
    /// Joined generalized allow scopes shown in full in the always-allow preview.
    always_preview: []const u8,
    scroll: u16 = 0,
    max_scroll: u16 = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        tool: []const u8,
        scopes: []const []const u8,
    ) !PermissionPrompt {
        return initWithLabel(allocator, tool, scopes, "");
    }

    pub fn initWithLabel(
        allocator: std.mem.Allocator,
        tool: []const u8,
        scopes: []const []const u8,
        label: []const u8,
    ) !PermissionPrompt {
        const tool_copy = try allocator.dupe(u8, tool);
        errdefer allocator.free(tool_copy);
        const label_copy = try allocator.dupe(u8, label);
        errdefer allocator.free(label_copy);
        const scope_copy = try cloneScopes(allocator, scopes);
        errdefer freeScopes(allocator, scope_copy);
        const always = try generalizedScopes(allocator, tool, scopes);
        errdefer freeScopes(allocator, always);
        var preview: std.ArrayList(u8) = .empty;
        errdefer preview.deinit(allocator);
        for (always, 0..) |scope, i| {
            if (i > 0) try preview.appendSlice(allocator, " ; ");
            try preview.appendSlice(allocator, scope);
        }
        const always_preview = try preview.toOwnedSlice(allocator);
        return .{
            .allocator = allocator,
            .tool = tool_copy,
            .label = label_copy,
            .scopes = scope_copy,
            .always_scopes = always,
            .always_preview = always_preview,
        };
    }

    pub fn deinit(self: *PermissionPrompt) void {
        self.allocator.free(self.tool);
        self.allocator.free(self.label);
        self.label = "";
        freeScopes(self.allocator, self.scopes);
        freeScopes(self.allocator, self.always_scopes);
        self.allocator.free(self.always_preview);
        self.tool = "";
        self.scopes = &.{};
        self.always_scopes = &.{};
        self.always_preview = "";
        self.scroll = 0;
        self.max_scroll = 0;
    }
};

pub fn cloneScopes(allocator: std.mem.Allocator, scopes: []const []const u8) ![]const []const u8 {
    if (scopes.len == 0) return &.{};
    const out = try allocator.alloc([]const u8, scopes.len);
    var cloned: usize = 0;
    errdefer {
        for (out[0..cloned]) |scope| allocator.free(scope);
        allocator.free(out);
    }
    while (cloned < scopes.len) : (cloned += 1) {
        out[cloned] = try allocator.dupe(u8, scopes[cloned]);
    }
    return out;
}

pub fn freeScopes(allocator: std.mem.Allocator, scopes: []const []const u8) void {
    for (scopes) |scope| allocator.free(scope);
    allocator.free(scopes);
}

/// Generalized allow scopes shown after `a:`, deduped in order. Localize
/// `permissions.generalizeScopes` per scope and own/free duplicate results
/// here so repeated or converging generalizations never leak.
fn generalizedScopes(
    allocator: std.mem.Allocator,
    tool: []const u8,
    scopes: []const []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |scope| allocator.free(scope);
        out.deinit(allocator);
    }
    for (scopes) |scope| {
        const single = [_][]const u8{scope};
        const generalized = try permissions.generalizeScopes(allocator, tool, &single);
        defer allocator.free(generalized);
        if (generalized.len == 0) continue;
        var seen = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, generalized[0])) {
                seen = true;
                break;
            }
        }
        if (seen) {
            allocator.free(generalized[0]);
            continue;
        }
        out.append(allocator, generalized[0]) catch |err| {
            allocator.free(generalized[0]);
            return err;
        };
    }
    return out.toOwnedSlice(allocator);
}

const TITLE: []const u8 = " Permission ";
const SCOPE_PREFIX: []const u8 = "· ";
const SCOPE_CONT: []const u8 = "  ";
const ALWAYS_PREFIX: []const u8 = "a: ";
const ALWAYS_CONT: []const u8 = "   ";

const RowKind = enum { header, scope, always };

const Row = struct {
    kind: RowKind,
    first: bool = false,
    text: []const u8 = "",
};

const Control = struct {
    key: []const u8,
    desc: []const u8,
};

const CONTROLS = [_]Control{
    .{ .key = "y", .desc = "allow" },
    .{ .key = "s", .desc = "session" },
    .{ .key = "a", .desc = "always" },
    .{ .key = "n/Esc", .desc = "deny" },
};

fn wrappedCount(text: []const u8, width: u16, method: textlib.WidthMethod) usize {
    if (width == 0 or text.len == 0) return 1;
    var at: u64 = 0;
    var count: usize = 0;
    while (at <= text.len) {
        _ = textlib.nextWrappedLineWith(text, width, &at, method);
        count += 1;
    }
    return count;
}

fn wrappedWidth(inner_w: u16, prefix_len: usize) u16 {
    return inner_w -| @as(u16, @intCast(prefix_len));
}

fn scopeRows(prompt: *const PermissionPrompt, inner_w: u16) usize {
    var count: usize = 0;
    for (prompt.scopes) |scope| {
        count += wrappedCount(scope, wrappedWidth(inner_w, SCOPE_PREFIX.len), .Unicode);
    }
    return count;
}

fn previewRows(prompt: *const PermissionPrompt, inner_w: u16) usize {
    if (prompt.always_preview.len == 0) return 0;
    return wrappedCount(prompt.always_preview, wrappedWidth(inner_w, ALWAYS_PREFIX.len), .Unicode);
}

fn bodyRows(prompt: *const PermissionPrompt, inner_w: u16) usize {
    const scope_count = scopeRows(prompt, inner_w);
    const preview_count = previewRows(prompt, inner_w);
    // A trailing newline is not expected, but never split into an empty row.
    return scope_count + preview_count;
}

/// Height of the permission panel in rows. Content reserves one fixed row for
/// the answer controls and scrolls the header, scopes, and always-allow
/// preview in the remaining rows. The total including the rounded border is
/// capped at half the screen height and is zero when there is no room for a
/// border, header, and answer controls.
pub fn panelHeight(prompt: *const PermissionPrompt, cols: u16, rows: u16) u16 {
    const cap: u16 = rows / 2;
    if (cap < 4) return 0;
    const inner_w: u16 = cols -| 2;
    const body = bodyRows(prompt, inner_w);
    const want: u16 = @intCast(@min(2 + 1 + body + 1, @as(usize, std.math.maxInt(u16))));
    return @min(want, cap);
}

pub fn answerForKey(key: vaxis.Key) ?permissions.Answer {
    if (key.matches('y', .{})) return .allow_once;
    if (key.matches('s', .{})) return .allow_session;
    if (key.matches('a', .{})) return .allow_always;
    if (key.matches('n', .{})) return .deny;
    if (key.matches(vaxis.Key.escape, .{})) return .deny;
    return null;
}

pub fn scrollBy(prompt: *PermissionPrompt, delta: i32) bool {
    const current: i32 = @intCast(prompt.scroll);
    const max: i32 = @intCast(prompt.max_scroll);
    const next = std.math.clamp(current + delta, 0, max);
    if (next == current) return false;
    prompt.scroll = @intCast(next);
    return true;
}

fn appendWrappedRows(
    allocator: std.mem.Allocator,
    rows: *std.ArrayList(Row),
    kind: RowKind,
    text: []const u8,
    width: u16,
    method: textlib.WidthMethod,
) !void {
    var at: u64 = 0;
    var first = true;
    while (at <= text.len) {
        const line = textlib.nextWrappedLineWith(text, width, &at, method);
        try rows.append(allocator, .{ .kind = kind, .first = first, .text = line });
        first = false;
    }
}

fn drawRow(box: vaxis.Window, row: u16, prompt: *const PermissionPrompt, item: Row, th: tui.Theme) void {
    switch (item.kind) {
        .header => {
            var segs: std.ArrayList(vaxis.Segment) = .empty;
            defer segs.deinit(prompt.allocator);
            segs.append(prompt.allocator, .{ .text = prompt.tool, .style = th.accent }) catch {};
            segs.append(prompt.allocator, .{ .text = " wants permission", .style = th.title }) catch {};
            if (prompt.label.len > 0) segs.append(prompt.allocator, .{ .text = " · ", .style = th.quiet }) catch {};
            if (prompt.label.len > 0) segs.append(prompt.allocator, .{ .text = prompt.label, .style = th.accent }) catch {};
            tui.printRow(box, row, segs.items);
        },
        .scope => tui.printRow(box, row, &.{
            .{ .text = if (item.first) SCOPE_PREFIX else SCOPE_CONT, .style = th.quiet },
            .{ .text = item.text, .style = th.text },
        }),
        .always => tui.printRow(box, row, &.{
            .{ .text = if (item.first) ALWAYS_PREFIX else ALWAYS_CONT, .style = th.quiet },
            .{ .text = item.text, .style = th.text },
        }),
    }
}

pub fn draw(prompt: *PermissionPrompt, win: vaxis.Window, th: tui.Theme, y_off: u16, height: u16) void {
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

    const content_h: u16 = height - 2;
    const inner_w: u16 = win.width -| 2;
    const method = tui.widthMethodFor(win.screen.width_method);

    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(prompt.allocator);
    rows.append(prompt.allocator, .{ .kind = .header }) catch return;
    for (prompt.scopes) |scope| {
        appendWrappedRows(
            prompt.allocator,
            &rows,
            .scope,
            scope,
            wrappedWidth(inner_w, SCOPE_PREFIX.len),
            method,
        ) catch return;
    }
    if (prompt.always_preview.len > 0) {
        appendWrappedRows(
            prompt.allocator,
            &rows,
            .always,
            prompt.always_preview,
            wrappedWidth(inner_w, ALWAYS_PREFIX.len),
            method,
        ) catch return;
    }

    const body_h: u16 = content_h -| 1;
    const max_scroll: usize = rows.items.len -| @as(usize, body_h);
    prompt.max_scroll = @intCast(@min(max_scroll, std.math.maxInt(u16)));
    if (prompt.scroll > prompt.max_scroll) prompt.scroll = prompt.max_scroll;

    var title_buf: [96]u8 = undefined;
    var title: []const u8 = TITLE;
    if (rows.items.len > body_h and body_h > 0) {
        const start = @as(usize, prompt.scroll);
        const end = @min(start + @as(usize, body_h), rows.items.len);
        if (std.fmt.bufPrint(&title_buf, " Permission {d}-{d}/{d} ", .{ start + 1, end, rows.items.len })) |t| {
            title = t;
        } else |_| {}
    }
    if (inner_w > 0) {
        const title_w: u16 = @min(@as(u16, @intCast(title.len)), inner_w);
        const title_win = win.child(.{
            .x_off = 1,
            .y_off = @intCast(y_off),
            .width = title_w,
            .height = 1,
        });
        tui.printRow(title_win, 0, &.{.{ .text = title[0..title_w], .style = th.border }});
    }

    const start = @as(usize, prompt.scroll);
    const end = @min(start + @as(usize, body_h), rows.items.len);
    var out_row: u16 = 0;
    for (rows.items[start..end]) |item| {
        drawRow(box, out_row, prompt, item, th);
        out_row += 1;
    }

    // The answer controls always occupy the last content row.
    if (content_h > 0) {
        var segments: [CONTROLS.len * 4]vaxis.Segment = undefined;
        var count: usize = 0;
        for (CONTROLS, 0..) |control, i| {
            if (i != 0) {
                segments[count] = .{ .text = " · ", .style = th.keybind_desc };
                count += 1;
            }
            segments[count] = .{ .text = control.key, .style = th.keybind_key };
            count += 1;
            segments[count] = .{ .text = " ", .style = th.keybind_desc };
            count += 1;
            segments[count] = .{ .text = control.desc, .style = th.keybind_desc };
            count += 1;
        }
        tui.printRow(box, content_h - 1, segments[0..count]);
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "permission prompt owns tool and scopes and precomputes always scopes" {
    const a = std.testing.allocator;
    var prompt = try PermissionPrompt.init(a, "bash", &.{ "git status", "ls -la" });
    defer prompt.deinit();
    try std.testing.expectEqualStrings("bash", prompt.tool);
    try std.testing.expectEqual(@as(usize, 2), prompt.scopes.len);
    try std.testing.expectEqualStrings("git status", prompt.scopes[0]);
    try std.testing.expectEqualStrings("ls -la", prompt.scopes[1]);
    try std.testing.expectEqual(@as(usize, 2), prompt.always_scopes.len);
    try std.testing.expectEqualStrings("git *", prompt.always_scopes[0]);
    try std.testing.expectEqualStrings("ls *", prompt.always_scopes[1]);
    try std.testing.expectEqualStrings("git * ; ls *", prompt.always_preview);

    var whole = try PermissionPrompt.init(a, "custom", &.{});
    defer whole.deinit();
    try std.testing.expectEqualStrings("custom", whole.tool);
    try std.testing.expectEqual(@as(usize, 0), whole.scopes.len);
    try std.testing.expectEqual(@as(usize, 0), whole.always_scopes.len);
    try std.testing.expectEqualStrings("", whole.always_preview);

    // Non-bash scopes are kept verbatim and deduped.
    var custom = try PermissionPrompt.init(a, "custom", &.{ "alpha", "alpha", "beta" });
    defer custom.deinit();
    try std.testing.expectEqual(@as(usize, 2), custom.always_scopes.len);
    try std.testing.expectEqualStrings("alpha", custom.always_scopes[0]);
    try std.testing.expectEqualStrings("beta", custom.always_scopes[1]);
}

test "permission panel height counts header scopes preview controls and clamps to half screen" {
    const a = std.testing.allocator;
    var whole = try PermissionPrompt.init(a, "custom", &.{});
    defer whole.deinit();
    // border 2 + header 1 + controls 1
    try std.testing.expectEqual(@as(u16, 4), panelHeight(&whole, 80, 20));
    try std.testing.expectEqual(@as(u16, 4), panelHeight(&whole, 80, 8));

    var one = try PermissionPrompt.init(a, "bash", &.{"ls -la"});
    defer one.deinit();
    // border 2 + header 1 + scope 1 + preview 1 + controls 1
    try std.testing.expectEqual(@as(u16, 6), panelHeight(&one, 80, 20));
    // clamped to half of 12 rows, keeping the controls row visible.
    try std.testing.expectEqual(@as(u16, 6), panelHeight(&one, 80, 12));

    var many = try PermissionPrompt.init(a, "bash", &.{ "a", "b", "c", "d", "e" });
    defer many.deinit();
    // border 2 + header 1 + 5 scopes + preview 1 + controls 1 = 10
    try std.testing.expectEqual(@as(u16, 10), panelHeight(&many, 80, 40));
    // capped to half of 12 rows.
    try std.testing.expectEqual(@as(u16, 6), panelHeight(&many, 80, 12));
    // too short for a border, header, and controls.
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&many, 80, 7));
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&many, 80, 5));
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&many, 80, 1));
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&many, 80, 0));
}

test "permission panel draws title header scopes preview and controls" {
    const a = std.testing.allocator;
    var prompt = try PermissionPrompt.init(a, "bash", &.{ "ls -la", "pwd", "git status", "rm -rf /tmp/x", "cat f" });
    defer prompt.deinit();
    const Ctx = struct {
        prompt: *PermissionPrompt,
        fn render(ctx: *const @This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            draw(ctx.prompt, win, th, 0, panelHeight(ctx.prompt, win.width, win.height));
        }
    };
    const ctx = Ctx{ .prompt = &prompt };
    var app = tui.TestApp(u32).new(std.testing.allocator, 60, 20);
    defer app.deinit();
    try app.drawWith(&ctx, Ctx.render);

    try std.testing.expect(std.mem.startsWith(u8, app.row(0), "╭ Permission "));
    try std.testing.expect(std.mem.endsWith(u8, app.row(0), "╮"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(1), "│bash wants permission"));
    try std.testing.expect(std.mem.endsWith(u8, app.row(1), "│"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(2), "│· ls -la"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(3), "│· pwd"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(4), "│· git status"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(5), "│· rm -rf /tmp/x"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(6), "│· cat f"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(7), "│a: ls * ; pwd * ; git * ; rm * ; cat *"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(8), "│y allow · s session · a always · n/Esc deny"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(9), "╰"));
    try std.testing.expectEqualStrings("", app.row(10));

    const th = tui.Theme.dark(.Truecolor);
    try std.testing.expect(vaxis.Color.eql(th.accent.fg, app.styleAt(1, 1).fg));
    try std.testing.expect(vaxis.Color.eql(th.border.fg, app.styleAt(0, 0).fg));
    try std.testing.expect(vaxis.Color.eql(th.quiet.fg, app.styleAt(1, 6).fg));
    try std.testing.expect(vaxis.Color.eql(th.keybind_key.fg, app.styleAt(1, 8).fg));
    try std.testing.expect(vaxis.Color.eql(th.keybind_desc.fg, app.styleAt(3, 8).fg));
    try std.testing.expect(vaxis.Color.eql(th.keybind_desc.fg, app.styleAt(9, 8).fg));
    try std.testing.expect(!vaxis.Color.eql(th.keybind_key.fg, th.keybind_desc.fg));
}

test "permission panel whole-tool call has no scope or always rows" {
    const a = std.testing.allocator;
    var prompt = try PermissionPrompt.init(a, "custom", &.{});
    defer prompt.deinit();
    const Ctx = struct {
        prompt: *PermissionPrompt,
        fn render(ctx: *const @This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            draw(ctx.prompt, win, th, 0, panelHeight(ctx.prompt, win.width, win.height));
        }
    };
    const ctx = Ctx{ .prompt = &prompt };
    var app = tui.TestApp(u32).new(std.testing.allocator, 50, 10);
    defer app.deinit();
    try app.drawWith(&ctx, Ctx.render);

    try std.testing.expect(std.mem.startsWith(u8, app.row(1), "│custom wants permission"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(2), "│y allow · s session · a always · n/Esc deny"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(3), "╰"));
    try std.testing.expect(!app.contains("│· "));
    try std.testing.expect(!app.contains("a: "));
}

test "permission panel reserves controls row on short screens" {
    const a = std.testing.allocator;
    var prompt = try PermissionPrompt.init(a, "bash", &.{ "ls", "pwd", "git status" });
    defer prompt.deinit();
    const Ctx = struct {
        prompt: *PermissionPrompt,
        fn render(ctx: *const @This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            draw(ctx.prompt, win, th, 0, panelHeight(ctx.prompt, win.width, win.height));
        }
    };
    const ctx = Ctx{ .prompt = &prompt };
    var app = tui.TestApp(u32).new(std.testing.allocator, 50, 12);
    defer app.deinit();
    try app.drawWith(&ctx, Ctx.render);
    // Border rows 0 and 5; controls must remain on content row 4.
    try std.testing.expect(std.mem.startsWith(u8, app.row(4), "│y allow · s session · a always · n/Esc deny"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(5), "╰"));
}

test "permission panel wraps long scopes and scrolls every scope and the preview into view" {
    const a = std.testing.allocator;
    var prompt = try PermissionPrompt.init(a, "bash", &.{ "alpha beta gamma delta epsilon zeta", "pwd", "ls -la" });
    defer prompt.deinit();
    const Ctx = struct {
        prompt: *PermissionPrompt,
        fn render(ctx: *const @This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            draw(ctx.prompt, win, th, 0, panelHeight(ctx.prompt, win.width, win.height));
        }
    };
    const ctx = Ctx{ .prompt = &prompt };
    var app = tui.TestApp(u32).new(std.testing.allocator, 24, 12);
    defer app.deinit();
    try app.drawWith(&ctx, Ctx.render);

    // Wrapped continuation rows keep the bullet alignment and full text.
    try std.testing.expect(std.mem.startsWith(u8, app.row(1), "│bash wants permission"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(2), "│· alpha beta"));
    try std.testing.expect(std.mem.indexOf(u8, app.row(3), "gamma") != null or
        std.mem.indexOf(u8, app.row(3), "delta") != null);
    // Controls stay pinned while the body scrolls.
    try std.testing.expect(std.mem.startsWith(u8, app.row(4), "│y allow"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(5), "╰"));
    try std.testing.expect(prompt.max_scroll > 0);

    const max_scroll = prompt.max_scroll;
    try std.testing.expect(max_scroll > 0);
    var steps: u16 = 0;
    while (steps < max_scroll) : (steps += 1) {
        try std.testing.expect(scrollBy(&prompt, 1));
        try app.drawWith(&ctx, Ctx.render);
        try std.testing.expect(std.mem.startsWith(u8, app.row(4), "│y allow"));
        try std.testing.expect(std.mem.startsWith(u8, app.row(5), "╰"));
    }
    try std.testing.expectEqual(max_scroll, prompt.scroll);
    // The preview tail is reachable at the bottom of the scroll range.
    try std.testing.expect(app.contains("ls *"));
    while (prompt.scroll > 0) {
        try std.testing.expect(scrollBy(&prompt, -1));
    }
    try std.testing.expectEqual(@as(u16, 0), prompt.scroll);
}

test "permission panel shows the complete always preview wrapped and not clipped" {
    const a = std.testing.allocator;
    var prompt = try PermissionPrompt.init(
        a,
        "bash",
        &.{ "first-long-command --flag", "second-long-command --flag" },
    );
    defer prompt.deinit();
    const Ctx = struct {
        prompt: *PermissionPrompt,
        fn render(ctx: *const @This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            draw(ctx.prompt, win, th, 0, panelHeight(ctx.prompt, win.width, win.height));
        }
    };
    const ctx = Ctx{ .prompt = &prompt };
    const cols: u16 = 28;
    const rows: u16 = 24;
    var app = tui.TestApp(u32).new(std.testing.allocator, cols, rows);
    defer app.deinit();
    try app.drawWith(&ctx, Ctx.render);
    const height = panelHeight(&prompt, cols, rows);
    const inner_w: u16 = cols - 2;
    // The preview wraps, and the final wrapped line is present in the panel.
    const preview_rows = wrappedCount(prompt.always_preview, wrappedWidth(inner_w, ALWAYS_PREFIX.len), .Unicode);
    try std.testing.expect(preview_rows > 1);
    const controls_row = height - 2;
    try std.testing.expect(std.mem.startsWith(u8, app.row(controls_row), "│y allow"));
    var found_tail = false;
    var row: usize = 1;
    while (row < controls_row) : (row += 1) {
        if (std.mem.indexOf(u8, app.row(row), "second-long-command") != null) found_tail = true;
    }
    try std.testing.expect(found_tail);
}

test "permission answer keys map to answers and ignore others" {
    try std.testing.expectEqual(permissions.Answer.allow_once, answerForKey(.{ .codepoint = 'y' }).?);
    try std.testing.expectEqual(permissions.Answer.allow_session, answerForKey(.{ .codepoint = 's' }).?);
    try std.testing.expectEqual(permissions.Answer.allow_always, answerForKey(.{ .codepoint = 'a' }).?);
    try std.testing.expectEqual(permissions.Answer.deny, answerForKey(.{ .codepoint = 'n' }).?);
    try std.testing.expectEqual(permissions.Answer.deny, answerForKey(.{ .codepoint = vaxis.Key.escape }).?);
    try std.testing.expect(answerForKey(.{ .codepoint = 'x' }) == null);
    try std.testing.expect(answerForKey(.{ .codepoint = 'Y' }) == null);
    try std.testing.expect(answerForKey(.{ .codepoint = vaxis.Key.enter }) == null);
}
