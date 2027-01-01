//! Deterministic catalog rendering policies.

const std = @import("std");
const model = @import("model.zig");

const Catalog = model.Catalog;
const RenderedCatalog = model.RenderedCatalog;
const SkillRecord = model.SkillRecord;

pub const AVAILABLE_SKILLS_OPEN: []const u8 = "\n\n<available_skills>\n";
pub const AVAILABLE_SKILLS_CLOSE: []const u8 = "\n</available_skills>";
pub const NO_SKILLS_AVAILABLE: []const u8 = "No skills available.";
pub const EMPTY_CATALOG_TEXT: []const u8 = AVAILABLE_SKILLS_OPEN ++ NO_SKILLS_AVAILABLE ++ AVAILABLE_SKILLS_CLOSE;
pub const DEFAULT_COMPACT_BUDGET_CHARS: usize = 800;
pub const COMPACT_DESCRIPTION_CLIP_CHARS: usize = 80;
pub const DESCRIPTION_CLIP_SUFFIX: []const u8 = "...";
pub const ON_DEMAND_GUIDANCE: []const u8 =
    "Use the skill tool with a query to search for a skill, then call it with a name to load it.";

pub fn scalarCount(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| {
        if ((byte & 0xC0) != 0x80) count += 1;
    }
    return count;
}

fn emptyBlock() RenderedCatalog {
    return .{
        .text = EMPTY_CATALOG_TEXT,
        .chars = scalarCount(EMPTY_CATALOG_TEXT),
        .included = &.{},
        .omitted = 0,
    };
}

fn sortedRecords(allocator: std.mem.Allocator, catalog: *const Catalog) ![]const SkillRecord {
    return catalog.records(allocator) catch return error.OutOfMemory;
}

fn assemble(
    allocator: std.mem.Allocator,
    header: []const u8,
    lines: []const []const u8,
    count: usize,
) !struct { text: []const u8, omitted: usize } {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(allocator, header) catch return error.OutOfMemory;
    for (lines[0..count], 0..) |line, index| {
        if (index > 0) out.append(allocator, '\n') catch return error.OutOfMemory;
        out.appendSlice(allocator, line) catch return error.OutOfMemory;
    }
    const omitted = lines.len - count;
    if (omitted > 0) {
        if (count > 0) out.append(allocator, '\n') catch return error.OutOfMemory;
        out.print(allocator, "- +{d} more (use the skill tool to search)", .{omitted}) catch
            return error.OutOfMemory;
    }
    out.appendSlice(allocator, AVAILABLE_SKILLS_CLOSE) catch return error.OutOfMemory;
    const text = out.toOwnedSlice(allocator) catch return error.OutOfMemory;
    return .{ .text = text, .omitted = omitted };
}

fn fitBlock(
    allocator: std.mem.Allocator,
    header: []const u8,
    lines: []const []const u8,
    names: []const []const u8,
    budget: ?usize,
) !RenderedCatalog {
    var chosen_count: usize = lines.len;
    var chosen_text: []const u8 = "";
    var chosen_omitted: usize = 0;

    if (budget) |limit| {
        var chosen = false;
        var count: usize = lines.len + 1;
        while (count > 0) {
            count -= 1;
            const assembled = try assemble(allocator, header, lines, count);
            if (scalarCount(assembled.text) <= limit) {
                chosen_count = count;
                chosen_text = assembled.text;
                chosen_omitted = assembled.omitted;
                chosen = true;
                break;
            }
        }
        if (!chosen) {
            const assembled = try assemble(allocator, header, lines, 0);
            chosen_count = 0;
            chosen_text = assembled.text;
            chosen_omitted = assembled.omitted;
        }
    } else {
        const assembled = try assemble(allocator, header, lines, lines.len);
        chosen_text = assembled.text;
        chosen_omitted = assembled.omitted;
    }

    return .{
        .text = chosen_text,
        .chars = scalarCount(chosen_text),
        .included = names[0..chosen_count],
        .omitted = chosen_omitted,
    };
}

fn clipDescription(allocator: std.mem.Allocator, description: []const u8) ![]const u8 {
    var collapsed: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, description, " \t\r\n\x0b\x0c");
    var first = true;
    while (it.next()) |part| {
        if (!first) collapsed.append(allocator, ' ') catch return error.OutOfMemory;
        first = false;
        collapsed.appendSlice(allocator, part) catch return error.OutOfMemory;
    }
    const text = collapsed.toOwnedSlice(allocator) catch return error.OutOfMemory;
    if (scalarCount(text) <= COMPACT_DESCRIPTION_CLIP_CHARS) return text;
    const clipped = takeScalars(text, COMPACT_DESCRIPTION_CLIP_CHARS);
    return std.mem.concat(allocator, u8, &.{ clipped, DESCRIPTION_CLIP_SUFFIX }) catch error.OutOfMemory;
}

fn takeScalars(text: []const u8, n: usize) []const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if ((text[i] & 0xC0) != 0x80) {
            if (count == n) return text[0..i];
            count += 1;
        }
        i += 1;
    }
    return text;
}

/// Renderer reproducing the full `<available_skills>` block. Budgets are
/// ignored so the default catalog bytes are stable.
pub const FullCatalogRenderer = struct {
    pub fn render(_: FullCatalogRenderer, allocator: std.mem.Allocator, catalog: *const Catalog, _: ?usize) !RenderedCatalog {
        if (catalog.isEmpty()) return emptyBlock();
        const records = try sortedRecords(allocator, catalog);
        var names: std.ArrayList([]const u8) = .empty;
        var lines: std.ArrayList([]const u8) = .empty;
        for (records) |record| {
            names.append(allocator, record.name) catch return error.OutOfMemory;
            const line = std.fmt.allocPrint(allocator, "- {s}: {s}", .{ record.name, record.description }) catch
                return error.OutOfMemory;
            lines.append(allocator, line) catch return error.OutOfMemory;
        }
        return fitBlock(allocator, AVAILABLE_SKILLS_OPEN, lines.items, names.items, null);
    }
};

/// Compact on-demand listing: name lines with optional tags and guidance.
pub const OnDemandRenderer = struct {
    pub fn render(_: OnDemandRenderer, allocator: std.mem.Allocator, catalog: *const Catalog, budget_chars: ?usize) !RenderedCatalog {
        if (catalog.isEmpty()) return emptyBlock();
        const records = try sortedRecords(allocator, catalog);
        var names: std.ArrayList([]const u8) = .empty;
        var lines: std.ArrayList([]const u8) = .empty;
        for (records) |record| {
            names.append(allocator, record.name) catch return error.OutOfMemory;
            const line = if (record.tags.len == 0)
                std.fmt.allocPrint(allocator, "- {s}", .{record.name}) catch return error.OutOfMemory
            else blk: {
                var tags: std.ArrayList(u8) = .empty;
                for (record.tags, 0..) |tag, index| {
                    if (index > 0) tags.appendSlice(allocator, ", ") catch return error.OutOfMemory;
                    tags.appendSlice(allocator, tag) catch return error.OutOfMemory;
                }
                const joined = tags.toOwnedSlice(allocator) catch return error.OutOfMemory;
                break :blk std.fmt.allocPrint(allocator, "- {s} [{s}]", .{ record.name, joined }) catch
                    return error.OutOfMemory;
            };
            lines.append(allocator, line) catch return error.OutOfMemory;
        }
        const header = std.fmt.allocPrint(allocator, "{s}{s}\n", .{ AVAILABLE_SKILLS_OPEN, ON_DEMAND_GUIDANCE }) catch
            return error.OutOfMemory;
        return fitBlock(allocator, header, lines.items, names.items, budget_chars);
    }
};

/// Compact `<available_skills>` block with clipped description lines under a
/// character budget (default 800).
pub const CompactCatalogRenderer = struct {
    pub fn render(_: CompactCatalogRenderer, allocator: std.mem.Allocator, catalog: *const Catalog, budget_chars: ?usize) !RenderedCatalog {
        if (catalog.isEmpty()) return emptyBlock();
        const records = try sortedRecords(allocator, catalog);
        var names: std.ArrayList([]const u8) = .empty;
        var lines: std.ArrayList([]const u8) = .empty;
        for (records) |record| {
            names.append(allocator, record.name) catch return error.OutOfMemory;
            const clipped = try clipDescription(allocator, record.description);
            const line = std.fmt.allocPrint(allocator, "- {s}: {s}", .{ record.name, clipped }) catch
                return error.OutOfMemory;
            lines.append(allocator, line) catch return error.OutOfMemory;
        }
        return fitBlock(
            allocator,
            AVAILABLE_SKILLS_OPEN,
            lines.items,
            names.items,
            budget_chars orelse DEFAULT_COMPACT_BUDGET_CHARS,
        );
    }
};

fn makeRecord(allocator: std.mem.Allocator, records: []const SkillRecord) !Catalog {
    return Catalog.fromRecords(allocator, records) catch return error.OutOfMemory;
}

test "renderers match golden bytes and sorted order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const empty = try makeRecord(a, &.{});
    const full = FullCatalogRenderer{};
    const rendered_empty = try full.render(a, &empty, null);
    try std.testing.expectEqualStrings(
        "\n\n<available_skills>\nNo skills available.\n</available_skills>",
        rendered_empty.text,
    );
    try std.testing.expectEqual(@as(usize, 0), rendered_empty.included.len);
    try std.testing.expectEqual(@as(usize, 0), rendered_empty.omitted);
    try std.testing.expectEqualStrings(EMPTY_CATALOG_TEXT, (try (OnDemandRenderer{}).render(a, &empty, null)).text);
    try std.testing.expectEqualStrings(EMPTY_CATALOG_TEXT, (try (CompactCatalogRenderer{}).render(a, &empty, null)).text);

    const records = [_]SkillRecord{
        .{ .name = "zeta", .description = "Z skill", .content_hash = .{} },
        .{ .name = "alpha", .description = "A skill", .content_hash = .{} },
    };
    const catalog = try makeRecord(a, &records);
    const rendered = try full.render(a, &catalog, null);
    try std.testing.expectEqualStrings(
        "\n\n<available_skills>\n- alpha: A skill\n- zeta: Z skill\n</available_skills>",
        rendered.text,
    );
    try std.testing.expectEqual(@as(usize, 2), rendered.included.len);
    try std.testing.expectEqualStrings("alpha", rendered.included[0]);
    try std.testing.expectEqual(scalarCount(rendered.text), rendered.chars);

    const with_tags = [_]SkillRecord{
        .{ .name = "alpha", .description = "long hidden description", .tags = &.{"git"}, .content_hash = .{} },
        .{ .name = "beta", .description = "hidden", .tags = &.{ "sql", "db" }, .content_hash = .{} },
    };
    const tag_catalog = try makeRecord(a, &with_tags);
    const on_demand = try (OnDemandRenderer{}).render(a, &tag_catalog, null);
    try std.testing.expectEqualStrings(
        "\n\n<available_skills>\nUse the skill tool with a query to search for a skill, then call it with a name to load it.\n- alpha [git]\n- beta [sql, db]\n</available_skills>",
        on_demand.text,
    );

    const compact = try (CompactCatalogRenderer{}).render(a, &tag_catalog, null);
    try std.testing.expect(std.mem.indexOf(u8, compact.text, "- alpha: long hidden description") != null);
}

test "compact renderer clips unicode descriptions and fits budget" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const long = "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen";
    const records = [_]SkillRecord{.{ .name = "alpha", .description = long, .content_hash = .{} }};
    const catalog = try makeRecord(a, &records);
    const compact = try (CompactCatalogRenderer{}).render(a, &catalog, null);
    const expected_clipped = try std.fmt.allocPrint(a, "- alpha: {s}...", .{takeScalars(long, COMPACT_DESCRIPTION_CLIP_CHARS)});
    try std.testing.expect(std.mem.indexOf(u8, compact.text, expected_clipped) != null);

    const unicode_records = [_]SkillRecord{.{ .name = "é", .description = "éé", .content_hash = .{} }};
    const unicode_catalog = try makeRecord(a, &unicode_records);
    const unicode = try (FullCatalogRenderer{}).render(a, &unicode_catalog, null);
    try std.testing.expectEqual(scalarCount(unicode.text), unicode.chars);

    var many: std.ArrayList(SkillRecord) = .empty;
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        const name = try std.fmt.allocPrint(a, "skill-{d}", .{i});
        try many.append(a, .{
            .name = name,
            .description = "description that takes up a fair amount of space in the compact block",
            .content_hash = .{},
        });
    }
    const many_catalog = try makeRecord(a, many.items);
    const budgeted = try (CompactCatalogRenderer{}).render(a, &many_catalog, null);
    try std.testing.expect(budgeted.chars <= DEFAULT_COMPACT_BUDGET_CHARS);
    try std.testing.expect(budgeted.omitted > 0);
    try std.testing.expect(std.mem.endsWith(u8, budgeted.text, "\n</available_skills>"));
    try std.testing.expect(std.mem.indexOf(u8, budgeted.text, "more (use the skill tool to search)") != null);
    try std.testing.expectEqual(budgeted.included.len + budgeted.omitted, 40);
}
