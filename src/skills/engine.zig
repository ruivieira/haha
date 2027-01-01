//! Policy contracts and the generic skill engine.
//!
//! Policies are duck-typed structs with these method contracts:
//!
//! - Discovery: `discover(self, allocator) ![]SkillRecord`
//! - Index: `rebuild(self, allocator, records) !void`,
//!   `records(self, allocator) ![]SkillRecord`,
//!   `get(self, name) ?SkillRecord`,
//!   `names(self, allocator) ![]const []const u8`
//! - Retriever: `retrieve(self, allocator, records, request) ![]const SkillHit`
//! - Renderer: `render(self, allocator, catalog: *const Catalog, budget_chars: ?usize) !RenderedCatalog`
//! - Loader: `load(self, allocator, record: SkillRecord) !LoadedSkill`
//!
//! `SkillEngine(D, I, R, C)` composes discovery, index, retriever and renderer;
//! loaders are supplied to `load` so tests and hosts can keep loading
//! independent from the routing preset.

const std = @import("std");
const model = @import("model.zig");

const Catalog = model.Catalog;
const LoadedSkill = model.LoadedSkill;
const RenderedCatalog = model.RenderedCatalog;
const RetrieveRequest = model.RetrieveRequest;
const SkillHit = model.SkillHit;
const SkillRecord = model.SkillRecord;

/// Deterministic in-memory index keyed by name.
pub const MemoryIndex = struct {
    records_map: std.StringHashMap(SkillRecord),

    pub fn init(allocator: std.mem.Allocator) MemoryIndex {
        return .{ .records_map = std.StringHashMap(SkillRecord).init(allocator) };
    }

    pub fn rebuild(self: *MemoryIndex, allocator: std.mem.Allocator, input_records: []const SkillRecord) !void {
        var next = std.StringHashMap(SkillRecord).init(allocator);
        for (input_records) |record| {
            var chosen = record;
            if (self.records_map.get(record.name)) |old| {
                if (old.content_hash.eql(record.content_hash)) chosen = old;
            }
            next.put(record.name, chosen) catch return error.OutOfMemory;
        }
        self.records_map = next;
    }

    pub fn records(self: *const MemoryIndex, allocator: std.mem.Allocator) ![]SkillRecord {
        var out: std.ArrayList(SkillRecord) = .empty;
        var it = self.records_map.valueIterator();
        while (it.next()) |record| {
            out.append(allocator, record.*) catch return error.OutOfMemory;
        }
        std.mem.sort(SkillRecord, out.items, {}, struct {
            fn lessThan(_: void, a: SkillRecord, b: SkillRecord) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lessThan);
        return out.toOwnedSlice(allocator) catch error.OutOfMemory;
    }

    pub fn get(self: *const MemoryIndex, name: []const u8) ?SkillRecord {
        return self.records_map.get(name);
    }

    pub fn names(self: *const MemoryIndex, allocator: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var it = self.records_map.keyIterator();
        while (it.next()) |key| {
            out.append(allocator, key.*) catch return error.OutOfMemory;
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        return out.toOwnedSlice(allocator) catch error.OutOfMemory;
    }
};

/// Discovery adapter returning a fixed list of records.
pub const StaticDiscovery = struct {
    records: []const SkillRecord = &.{},

    pub fn init(records: []const SkillRecord) StaticDiscovery {
        return .{ .records = records };
    }

    pub fn discover(self: StaticDiscovery, _: std.mem.Allocator) ![]SkillRecord {
        return @constCast(self.records);
    }
};

pub fn SkillEngine(comptime D: type, comptime I: type, comptime R: type, comptime C: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        discovery_policy: D,
        index_policy: I,
        retriever_policy: R,
        renderer_policy: C,

        pub fn new(allocator: std.mem.Allocator, discovery_in: D, index_in: I, retriever_in: R, renderer_in: C) Self {
            return .{
                .allocator = allocator,
                .discovery_policy = discovery_in,
                .index_policy = index_in,
                .retriever_policy = retriever_in,
                .renderer_policy = renderer_in,
            };
        }

        pub fn discovery(self: *const Self) *const D {
            return &self.discovery_policy;
        }

        pub fn index(self: *const Self) *const I {
            return &self.index_policy;
        }

        pub fn retriever(self: *const Self) *const R {
            return &self.retriever_policy;
        }

        pub fn renderer(self: *const Self) *const C {
            return &self.renderer_policy;
        }

        pub fn withDiscovery(self: Self, discovery_in: anytype) SkillEngine(@TypeOf(discovery_in), I, R, C) {
            return .{
                .allocator = self.allocator,
                .discovery_policy = discovery_in,
                .index_policy = self.index_policy,
                .retriever_policy = self.retriever_policy,
                .renderer_policy = self.renderer_policy,
            };
        }

        pub fn withIndex(self: Self, index_in: anytype) SkillEngine(D, @TypeOf(index_in), R, C) {
            return .{
                .allocator = self.allocator,
                .discovery_policy = self.discovery_policy,
                .index_policy = index_in,
                .retriever_policy = self.retriever_policy,
                .renderer_policy = self.renderer_policy,
            };
        }

        pub fn withRetriever(self: Self, retriever_in: anytype) SkillEngine(D, I, @TypeOf(retriever_in), C) {
            return .{
                .allocator = self.allocator,
                .discovery_policy = self.discovery_policy,
                .index_policy = self.index_policy,
                .retriever_policy = retriever_in,
                .renderer_policy = self.renderer_policy,
            };
        }

        pub fn withRenderer(self: Self, renderer_in: anytype) SkillEngine(D, I, R, @TypeOf(renderer_in)) {
            return .{
                .allocator = self.allocator,
                .discovery_policy = self.discovery_policy,
                .index_policy = self.index_policy,
                .retriever_policy = self.retriever_policy,
                .renderer_policy = renderer_in,
            };
        }

        /// Discover records, build the catalog (last record wins) and rebuild
        /// the index.
        pub fn refresh(self: *Self) !Catalog {
            const discovered = try self.discovery_policy.discover(self.allocator);
            const cat = Catalog.fromRecords(self.allocator, discovered) catch return error.InvalidCatalog;
            const all = cat.records(self.allocator) catch return error.OutOfMemory;
            try self.index_policy.rebuild(self.allocator, all);
            return cat;
        }

        pub fn catalog(self: *Self) !Catalog {
            const indexed = self.index_policy.records(self.allocator) catch return error.OutOfMemory;
            return Catalog.fromRecords(self.allocator, indexed) catch error.InvalidCatalog;
        }

        pub fn render(self: *Self, input_catalog: *const Catalog, budget_chars: ?usize) !RenderedCatalog {
            return self.renderer_policy.render(self.allocator, input_catalog, budget_chars);
        }

        pub fn retrieve(self: *Self, input_catalog: *const Catalog, request: RetrieveRequest) ![]const SkillHit {
            const records = input_catalog.records(self.allocator) catch return error.OutOfMemory;
            return self.retriever_policy.retrieve(self.allocator, records, request);
        }

        /// Refresh, look up `name` and load its body through `loader`. Returns
        /// null when the skill is not in the catalog.
        pub fn load(self: *Self, loader: anytype, name: []const u8) !?LoadedSkill {
            const cat = try self.refresh();
            const record = cat.get(name) orelse return null;
            return try loader.load(self.allocator, record);
        }
    };
}

test "engine refresh catalog render retrieve load and index" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const lexical_mod = @import("lexical.zig");
    const render_mod = @import("render.zig");
    const loader_mod = @import("loader.zig");

    const records = [_]SkillRecord{
        .{ .name = "release", .description = "Cut a tagged release", .body = "Run git tag", .tags = &.{"git"}, .content_hash = model.ContentHash.of("release source") },
        .{ .name = "review", .description = "Review a pull request", .body = "Read diff", .tags = &.{"pr"}, .content_hash = model.ContentHash.of("review source") },
    };
    const Engine = SkillEngine(StaticDiscovery, MemoryIndex, lexical_mod.LexicalRetriever, render_mod.FullCatalogRenderer);
    var engine = Engine.new(
        a,
        StaticDiscovery.init(&records),
        MemoryIndex.init(a),
        lexical_mod.LexicalRetriever.init(.{}),
        .{},
    );
    const catalog = try engine.refresh();
    try std.testing.expectEqual(@as(usize, 2), catalog.len());
    const rendered = try engine.render(&catalog, null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.text, "- release: Cut a tagged release") != null);
    const hits = try engine.retrieve(&catalog, RetrieveRequest.new("release"));
    try std.testing.expectEqualStrings("release", hits[0].name);

    const reindexed = try engine.catalog();
    try std.testing.expectEqual(@as(usize, 2), reindexed.len());
    const names = try engine.index().names(a);
    try std.testing.expectEqualStrings("release", names[0]);
    try std.testing.expectEqualStrings("review", names[1]);

    const loaded = (try engine.load(loader_mod.RecordLoader{}, "release")).?;
    try std.testing.expectEqualStrings("Run git tag", loaded.body);
    try std.testing.expect((try engine.load(loader_mod.RecordLoader{}, "missing")) == null);
}

test "engine with builders swap policies" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const lexical_mod = @import("lexical.zig");
    const render_mod = @import("render.zig");
    const records = [_]SkillRecord{
        .{ .name = "release", .description = "Cut a tagged release", .content_hash = .{} },
    };
    const Engine = SkillEngine(StaticDiscovery, MemoryIndex, lexical_mod.NoRetrieval, render_mod.FullCatalogRenderer);
    var engine = Engine.new(
        a,
        StaticDiscovery.init(&records),
        MemoryIndex.init(a),
        .{},
        .{},
    );
    var swapped = engine.withRetriever(lexical_mod.LexicalRetriever.init(.{})).withRenderer(render_mod.CompactCatalogRenderer{});
    const catalog = try swapped.refresh();
    const rendered = try swapped.render(&catalog, null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.text, "- release:") != null);
    const hits = try swapped.retrieve(&catalog, RetrieveRequest.new("release"));
    try std.testing.expectEqualStrings("release", hits[0].name);

    const CustomRenderer = struct {
        pub fn render(_: @This(), allocator: std.mem.Allocator, _: *const Catalog, _: ?usize) !RenderedCatalog {
            const text = allocator.dupe(u8, "custom-render") catch return error.OutOfMemory;
            return .{ .text = text, .chars = 13, .included = &.{}, .omitted = 0 };
        }
    };
    var custom = engine.withRenderer(CustomRenderer{});
    const custom_catalog = try custom.refresh();
    const custom_rendered = try custom.render(&custom_catalog, null);
    try std.testing.expectEqualStrings("custom-render", custom_rendered.text);
    _ = &engine;
}
