//! Ready-made policies and configured skill engine presets.

const std = @import("std");
const engine_mod = @import("engine.zig");
const lexical_mod = @import("lexical.zig");
const model = @import("model.zig");
const render_mod = @import("render.zig");

const MemoryIndex = engine_mod.MemoryIndex;
const SkillEngine = engine_mod.SkillEngine;
const LexicalConfig = lexical_mod.LexicalConfig;
const LexicalRetriever = lexical_mod.LexicalRetriever;
const NoRetrieval = lexical_mod.NoRetrieval;
const FullCatalogRenderer = render_mod.FullCatalogRenderer;
const OnDemandRenderer = render_mod.OnDemandRenderer;
const CompactCatalogRenderer = render_mod.CompactCatalogRenderer;

/// Preset: full `<available_skills>` render, exact bytes; no retrieval.
pub fn catalog(allocator: std.mem.Allocator, discovery: anytype) SkillEngine(@TypeOf(discovery), MemoryIndex, NoRetrieval, FullCatalogRenderer) {
    return SkillEngine(@TypeOf(discovery), MemoryIndex, NoRetrieval, FullCatalogRenderer).new(
        allocator,
        discovery,
        MemoryIndex.init(allocator),
        .{},
        .{},
    );
}

/// Preset: compact name listing plus guidance with lexical retrieval.
pub fn on_demand(allocator: std.mem.Allocator, discovery: anytype) SkillEngine(@TypeOf(discovery), MemoryIndex, LexicalRetriever, OnDemandRenderer) {
    return SkillEngine(@TypeOf(discovery), MemoryIndex, LexicalRetriever, OnDemandRenderer).new(
        allocator,
        discovery,
        MemoryIndex.init(allocator),
        LexicalRetriever.init(.{}),
        .{},
    );
}

/// Preset: compact clipped descriptions plus lexical retrieval with config.
pub fn lexical(allocator: std.mem.Allocator, discovery: anytype, config: LexicalConfig) SkillEngine(@TypeOf(discovery), MemoryIndex, LexicalRetriever, CompactCatalogRenderer) {
    return SkillEngine(@TypeOf(discovery), MemoryIndex, LexicalRetriever, CompactCatalogRenderer).new(
        allocator,
        discovery,
        MemoryIndex.init(allocator),
        LexicalRetriever.init(config),
        .{},
    );
}

test "presets wire renderers and retrievers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const records = [_]model.SkillRecord{
        .{ .name = "release", .description = "Cut a tagged release", .tags = &.{"git"}, .content_hash = .{} },
        .{ .name = "review", .description = "Review a pull request", .tags = &.{"pr"}, .content_hash = .{} },
    };
    var cat_engine = catalog(a, engine_mod.StaticDiscovery.init(&records));
    const cat_catalog = try cat_engine.refresh();
    const full = try cat_engine.render(&cat_catalog, null);
    try std.testing.expect(std.mem.indexOf(u8, full.text, "- release: Cut a tagged release") != null);
    try std.testing.expect((try cat_engine.retrieve(&cat_catalog, model.RetrieveRequest.new("release"))).len == 0);

    var on_engine = on_demand(a, engine_mod.StaticDiscovery.init(&records));
    const on_catalog = try on_engine.refresh();
    const listing = try on_engine.render(&on_catalog, null);
    try std.testing.expect(std.mem.indexOf(u8, listing.text, "- release [git]") != null);
    try std.testing.expect(std.mem.indexOf(u8, listing.text, "Cut a tagged release") == null);
    const hits = try on_engine.retrieve(&on_catalog, model.RetrieveRequest.new("tagged release"));
    try std.testing.expectEqualStrings("release", hits[0].name);

    var lex_engine = lexical(a, engine_mod.StaticDiscovery.init(&records), .{});
    const lex_catalog = try lex_engine.refresh();
    const compact = try lex_engine.render(&lex_catalog, null);
    try std.testing.expect(std.mem.indexOf(u8, compact.text, "- release: Cut a tagged release") != null);
}
