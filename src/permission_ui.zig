//! Docked permission prompt panel: layout height, drawing, and key mapping.

const std = @import("std");
const vaxis = @import("vaxis");
const tui = @import("tui.zig");
const permissions = @import("permissions.zig");

pub const PermissionPrompt = struct {
    allocator: std.mem.Allocator,
    tool: []const u8,
    scopes: []const []const u8,
    always_scopes: []const []const u8,
    /// Preformatted overflow label (`… and N more`), empty when all scopes fit.
    more: []const u8 = "",

    pub fn init(
        allocator: std.mem.Allocator,
        tool: []const u8,
        scopes: []const []const u8,
    ) !PermissionPrompt {
        const tool_copy = try allocator.dupe(u8, tool);
        errdefer allocator.free(tool_copy);
        const scope_copy = try cloneScopes(allocator, scopes);
        errdefer freeScopes(allocator, scope_copy);
        const always = try generalizedScopes(allocator, tool, scopes);
        errdefer freeScopes(allocator, always);
        const more = if (scopes.len > MAX_SCOPE_ROWS)
            try std.fmt.allocPrint(allocator, "… and {d} more", .{scopes.len - MAX_SCOPE_ROWS})
        else
            "";
        errdefer if (more.len > 0) allocator.free(more);
        return .{
            .allocator = allocator,
            .tool = tool_copy,
            .scopes = scope_copy,
            .always_scopes = always,
            .more = more,
        };
    }

    pub fn deinit(self: *PermissionPrompt) void {
        self.allocator.free(self.tool);
        freeScopes(self.allocator, self.scopes);
        freeScopes(self.allocator, self.always_scopes);
        if (self.more.len > 0) self.allocator.free(self.more);
        self.tool = "";
        self.scopes = &.{};
        self.always_scopes = &.{};
        self.more = "";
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

pub const MAX_SCOPE_ROWS: usize = 3;
const TITLE: []const u8 = " Permission ";
const HINT: []const u8 = "y allow · s session · a always · n/Esc deny";

/// Height of the permission panel in rows. Content is a header row, up to
/// `MAX_SCOPE_ROWS` scope lines, an optional `… and N more` line, and one key
/// hint row (which also names what `a` saves when scoped). The total including
/// the rounded border is capped at half the screen height and is zero when
/// there is no room for at least a border plus a header.
pub fn panelHeight(prompt: *const PermissionPrompt, cols: u16, rows: u16) u16 {
    _ = cols;
    const cap: u16 = rows / 2;
    if (cap < 3) return 0;
    const shown: usize = @min(prompt.scopes.len, MAX_SCOPE_ROWS);
    const extra: usize = if (prompt.scopes.len > MAX_SCOPE_ROWS) 1 else 0;
    const content_rows = 1 + shown + extra + 1;
    const want: u16 = @intCast(@min(content_rows + 2, @as(usize, std.math.maxInt(u16))));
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

pub fn draw(prompt: *const PermissionPrompt, win: vaxis.Window, th: tui.Theme, y_off: u16, height: u16) void {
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
    }

    const content_h: u16 = height - 2;
    var row: u16 = 0;

    // Header row: `<tool> wants permission`.
    if (row < content_h) {
        tui.printRow(box, row, &.{
            .{ .text = prompt.tool, .style = th.accent },
            .{ .text = " wants permission", .style = th.title },
        });
        row += 1;
    }

    // Visible scope rows, each prefixed with a middot bullet.
    const shown: usize = @min(prompt.scopes.len, MAX_SCOPE_ROWS);
    var scope_idx: usize = 0;
    while (scope_idx < shown and row < content_h) : (scope_idx += 1) {
        tui.printRow(box, row, &.{
            .{ .text = "· ", .style = th.quiet },
            .{ .text = prompt.scopes[scope_idx], .style = th.text },
        });
        row += 1;
    }

    // Overflow row when more scopes exist than are displayed.
    if (prompt.more.len > 0 and row < content_h) {
        tui.printRow(box, row, &.{.{ .text = prompt.more, .style = th.quiet }});
        row += 1;
    }

    // Key hint row is always present; when scoped it also shows what `a`
    // saves (the generalized allow scopes).
    if (row < content_h) {
        if (prompt.scopes.len > 0) {
            var segs: std.ArrayList(vaxis.Segment) = .empty;
            defer segs.deinit(prompt.allocator);
            segs.append(prompt.allocator, .{ .text = HINT, .style = th.quiet }) catch return;
            segs.append(prompt.allocator, .{ .text = " · a: ", .style = th.quiet }) catch return;
            for (prompt.always_scopes, 0..) |always, i| {
                if (i > 0) segs.append(prompt.allocator, .{ .text = " ; ", .style = th.quiet }) catch return;
                segs.append(prompt.allocator, .{ .text = always, .style = th.text }) catch return;
            }
            tui.printRow(box, row, segs.items);
        } else {
            tui.printRow(box, row, &.{.{ .text = HINT, .style = th.quiet }});
        }
        row += 1;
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

    var whole = try PermissionPrompt.init(a, "custom", &.{});
    defer whole.deinit();
    try std.testing.expectEqualStrings("custom", whole.tool);
    try std.testing.expectEqual(@as(usize, 0), whole.scopes.len);
    try std.testing.expectEqual(@as(usize, 0), whole.always_scopes.len);

    // Non-bash scopes are kept verbatim and deduped.
    var custom = try PermissionPrompt.init(a, "custom", &.{ "alpha", "alpha", "beta" });
    defer custom.deinit();
    try std.testing.expectEqual(@as(usize, 2), custom.always_scopes.len);
    try std.testing.expectEqualStrings("alpha", custom.always_scopes[0]);
    try std.testing.expectEqualStrings("beta", custom.always_scopes[1]);
}

test "permission panel height counts header scopes extra hint and clamps to half screen" {
    const a = std.testing.allocator;
    var whole = try PermissionPrompt.init(a, "custom", &.{});
    defer whole.deinit();
    // border 2 + header 1 + hint 1
    try std.testing.expectEqual(@as(u16, 4), panelHeight(&whole, 80, 20));
    try std.testing.expectEqual(@as(u16, 4), panelHeight(&whole, 80, 8));

    var one = try PermissionPrompt.init(a, "bash", &.{"ls -la"});
    defer one.deinit();
    // + 1 scope row
    try std.testing.expectEqual(@as(u16, 5), panelHeight(&one, 80, 20));

    var many = try PermissionPrompt.init(a, "bash", &.{ "a", "b", "c", "d", "e" });
    defer many.deinit();
    // border 2 + header 1 + 3 scopes + more 1 + hint 1 = 8
    try std.testing.expectEqual(@as(u16, 8), panelHeight(&many, 80, 40));
    // capped to half of 12 rows.
    try std.testing.expectEqual(@as(u16, 6), panelHeight(&many, 80, 12));
    // too short for a border plus header.
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&many, 80, 5));
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&many, 80, 1));
    try std.testing.expectEqual(@as(u16, 0), panelHeight(&many, 80, 0));
}

test "permission panel draws title header scopes more hint and always line" {
    const a = std.testing.allocator;
    var prompt = try PermissionPrompt.init(a, "bash", &.{ "ls -la", "pwd", "git status", "rm -rf /tmp/x", "cat f" });
    defer prompt.deinit();
    const Ctx = struct {
        prompt: *const PermissionPrompt,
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
    try std.testing.expect(std.mem.startsWith(u8, app.row(5), "│… and 2 more"));
    try std.testing.expect(std.mem.startsWith(u8, app.row(6), "│y allow · s session · a always · n/Esc deny"));
    try std.testing.expect(std.mem.indexOf(u8, app.row(6), "a: ls *") != null);
    try std.testing.expect(std.mem.startsWith(u8, app.row(7), "╰"));
    try std.testing.expectEqualStrings("", app.row(8));

    const th = tui.Theme.dark(.Truecolor);
    try std.testing.expect(vaxis.Color.eql(th.accent.fg, app.styleAt(1, 1).fg));
    try std.testing.expect(vaxis.Color.eql(th.border.fg, app.styleAt(0, 0).fg));
    try std.testing.expect(vaxis.Color.eql(th.quiet.fg, app.styleAt(1, 6).fg));
}

test "permission panel whole-tool call has no scope or always rows" {
    const a = std.testing.allocator;
    var prompt = try PermissionPrompt.init(a, "custom", &.{});
    defer prompt.deinit();
    const Ctx = struct {
        prompt: *const PermissionPrompt,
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

test "permission panel clips long tool scopes and hints" {
    const a = std.testing.allocator;
    var prompt = try PermissionPrompt.init(a, "verylongtoolname", &.{"abcdefghijklmnopqrstuvwxyz"});
    defer prompt.deinit();
    const Ctx = struct {
        prompt: *const PermissionPrompt,
        fn render(ctx: *const @This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            draw(ctx.prompt, win, th, 0, panelHeight(ctx.prompt, win.width, win.height));
        }
    };
    const ctx = Ctx{ .prompt = &prompt };
    var app = tui.TestApp(u32).new(std.testing.allocator, 20, 16);
    defer app.deinit();
    try app.drawWith(&ctx, Ctx.render);

    try std.testing.expectEqualStrings("│verylongtoolname w│", app.row(1));
    try std.testing.expectEqualStrings("│· abcdefghijklmnop│", app.row(2));
    try std.testing.expect(std.mem.startsWith(u8, app.row(3), "│y allow · s sessio"));
    try std.testing.expect(std.mem.endsWith(u8, app.row(3), "│"));
    try std.testing.expect(std.mem.endsWith(u8, app.row(4), "╯"));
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
