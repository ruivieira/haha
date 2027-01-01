//! Skill service used by the tool host layer. Each operation re-discovers the
//! configured roots and dispatches to the engine for the active preset.

const std = @import("std");
const discovery_mod = @import("discovery.zig");
const loader_mod = @import("loader.zig");
const model = @import("model.zig");
const presets = @import("presets.zig");
const test_support = @import("../test_support.zig");

const Catalog = model.Catalog;
const LoadedSkill = model.LoadedSkill;
const Preset = model.Preset;
const RenderedCatalog = model.RenderedCatalog;
const RetrieveRequest = model.RetrieveRequest;
const SkillHit = model.SkillHit;
const SkillRecord = model.SkillRecord;

pub const Service = struct {
    fs: test_support.Fs,
    env: ?test_support.Env = null,
    cwd: []const u8,
    config_dir: ?[]const u8 = null,
    preset: Preset = .catalog,

    pub const Info = struct {
        preset: Preset,
        supports_query: bool,
        catalog: []const u8,
    };

    fn discovery(self: *const Service) discovery_mod.FsDiscovery {
        return .{
            .fs = self.fs,
            .env = self.env,
            .cwd = self.cwd,
            .config_dir = self.config_dir,
        };
    }

    pub fn discover(self: *const Service, allocator: std.mem.Allocator) ![]const SkillRecord {
        return self.discovery().discover(allocator);
    }

    pub fn renderCatalog(self: *const Service, allocator: std.mem.Allocator) ![]const u8 {
        switch (self.preset) {
            .catalog => {
                var engine = presets.catalog(allocator, self.discovery());
                const catalog = try engine.refresh();
                const rendered: RenderedCatalog = try engine.render(&catalog, null);
                return rendered.text;
            },
            .on_demand => {
                var engine = presets.on_demand(allocator, self.discovery());
                const catalog = try engine.refresh();
                const rendered = try engine.render(&catalog, null);
                return rendered.text;
            },
            .lexical => {
                var engine = presets.lexical(allocator, self.discovery(), .{});
                const catalog = try engine.refresh();
                const rendered = try engine.render(&catalog, null);
                return rendered.text;
            },
        }
    }

    pub fn info(self: *const Service, allocator: std.mem.Allocator) !Info {
        return .{
            .preset = self.preset,
            .supports_query = self.preset.supportsQuery(),
            .catalog = try self.renderCatalog(allocator),
        };
    }

    pub fn search(self: *const Service, allocator: std.mem.Allocator, query: []const u8) ![]const SkillHit {
        switch (self.preset) {
            .catalog => return &.{},
            .on_demand => {
                var engine = presets.on_demand(allocator, self.discovery());
                const catalog = try engine.refresh();
                return engine.retrieve(&catalog, RetrieveRequest.new(query));
            },
            .lexical => {
                var engine = presets.lexical(allocator, self.discovery(), .{});
                const catalog = try engine.refresh();
                return engine.retrieve(&catalog, RetrieveRequest.new(query));
            },
        }
    }

    pub fn load(self: *const Service, allocator: std.mem.Allocator, name: []const u8) !?LoadedSkill {
        const records = try self.discover(allocator);
        const catalog = Catalog.fromRecords(allocator, records) catch return error.InvalidCatalog;
        const record = catalog.get(name) orelse return null;
        const loader = loader_mod.FileLoader{ .fs = self.fs };
        return try loader.load(allocator, record);
    }
};

fn writeSkill(memfs: *test_support.MemFs, path: []const u8, name: []const u8, desc: []const u8) !void {
    const content = try std.fmt.allocPrint(
        memfs.allocator,
        "---\nname: {s}\ndescription: {s}\ntags: [rel]\n---\nbody for {s}\n",
        .{ name, desc, name },
    );
    try memfs.writeText(path, content);
}

test "service render search and load per preset with rediscovery" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var memfs = test_support.MemFs.init(a);
    try writeSkill(&memfs, "/cfg/skills/release/SKILL.md", "release", "Cut a tagged release");

    var env_map = try test_support.EnvMap.fromPairs(a, &[_][2][]const u8{.{ "HOME", "/home/u" }});
    const env = env_map.env();
    const fs = memfs.fs();

    const catalog_service = Service{ .fs = fs, .env = env, .cwd = "/work", .config_dir = "/cfg", .preset = .catalog };
    const cat_info = try catalog_service.info(a);
    try std.testing.expectEqual(Preset.catalog, cat_info.preset);
    try std.testing.expect(!cat_info.supports_query);
    try std.testing.expect(std.mem.indexOf(u8, cat_info.catalog, "- release: Cut a tagged release") != null);
    try std.testing.expectEqual(@as(usize, 0), (try catalog_service.search(a, "release")).len);
    const cat_loaded = (try catalog_service.load(a, "release")).?;
    try std.testing.expect(std.mem.indexOf(u8, cat_loaded.body, "body for release") != null);
    try std.testing.expect((try catalog_service.load(a, "missing")) == null);

    // New files are visible on subsequent calls.
    try writeSkill(&memfs, "/cfg/skills/review/SKILL.md", "review", "Review a pull request");
    for ([_]Preset{ .on_demand, .lexical }) |preset| {
        const service = Service{ .fs = fs, .env = env, .cwd = "/work", .config_dir = "/cfg", .preset = preset };
        const info = try service.info(a);
        try std.testing.expect(info.supports_query);
        try std.testing.expect(std.mem.indexOf(u8, info.catalog, "review") != null);
        const hits = try service.search(a, "pull request");
        try std.testing.expect(hits.len > 0);
        try std.testing.expectEqualStrings("review", hits[0].name);
        const loaded = (try service.load(a, "review")).?;
        try std.testing.expect(std.mem.indexOf(u8, loaded.body, "body for review") != null);
    }
}
