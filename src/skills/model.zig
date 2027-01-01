//! Core data model for skills: content hashes, records, catalogs, requests,
//! hits and presets.

const std = @import("std");

/// Default number of hits returned when a request gives no limit.
pub const DEFAULT_RETRIEVE_LIMIT: usize = 5;

/// Names of all built-in presets, in stable order.
pub const PRESET_NAMES = [_][]const u8{ "catalog", "on_demand", "lexical" };

/// SHA-256 content hash of exact skill source bytes.
pub const ContentHash = struct {
    bytes: [32]u8 = @splat(0),

    pub fn of(source: []const u8) ContentHash {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(source, &hash, .{});
        return .{ .bytes = hash };
    }

    pub fn eql(a: ContentHash, b: ContentHash) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }

    pub fn hex(self: ContentHash) [64]u8 {
        return std.fmt.bytesToHex(self.bytes, .lower);
    }
};

pub const SkillScope = enum {
    builtin,
    user,
    project,

    pub fn asStr(self: SkillScope) []const u8 {
        return switch (self) {
            .builtin => "builtin",
            .user => "user",
            .project => "project",
        };
    }

    pub fn parse(text: []const u8) ?SkillScope {
        if (std.mem.eql(u8, text, "builtin")) return .builtin;
        if (std.mem.eql(u8, text, "user")) return .user;
        if (std.mem.eql(u8, text, "project")) return .project;
        return null;
    }
};

pub const SkillTrust = enum {
    trusted,
    untrusted,

    pub fn asStr(self: SkillTrust) []const u8 {
        return switch (self) {
            .trusted => "trusted",
            .untrusted => "untrusted",
        };
    }

    pub fn parse(text: []const u8) ?SkillTrust {
        if (std.mem.eql(u8, text, "trusted")) return .trusted;
        if (std.mem.eql(u8, text, "untrusted")) return .untrusted;
        return null;
    }
};

/// A skill as handed to the engine by a discovery adapter.
pub const SkillRecord = struct {
    name: []const u8,
    description: []const u8 = "",
    body: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
    requires: []const []const u8 = &.{},
    scope: SkillScope = .user,
    location: []const u8 = "",
    trust: SkillTrust = .trusted,
    content_hash: ContentHash = .{},
};

/// A loaded skill: the record plus the loaded body.
pub const LoadedSkill = struct {
    record: SkillRecord,
    body: []const u8,
};

/// Ordered skill catalog. Later records win on a name collision and iteration
/// is deterministic and sorted by name.
pub const Catalog = struct {
    records_map: std.StringHashMap(SkillRecord),

    pub fn fromRecords(allocator: std.mem.Allocator, input_records: []const SkillRecord) !Catalog {
        var map = std.StringHashMap(SkillRecord).init(allocator);
        for (input_records) |record| {
            if (std.mem.trim(u8, record.name, " \t\r\n").len == 0) return error.EmptySkillName;
        }
        for (input_records) |record| {
            map.put(record.name, record) catch return error.OutOfMemory;
        }
        return .{ .records_map = map };
    }

    pub fn deinit(self: *Catalog) void {
        self.records_map.deinit();
    }

    pub fn get(self: *const Catalog, name: []const u8) ?SkillRecord {
        return self.records_map.get(name);
    }

    pub fn len(self: *const Catalog) usize {
        return self.records_map.count();
    }

    pub fn isEmpty(self: *const Catalog) bool {
        return self.records_map.count() == 0;
    }

    fn lessThanName(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.order(u8, a, b) == .lt;
    }

    /// Record names sorted in byte/Unicode scalar order.
    pub fn names(self: *const Catalog, allocator: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var it = self.records_map.keyIterator();
        while (it.next()) |key| {
            out.append(allocator, key.*) catch return error.OutOfMemory;
        }
        std.mem.sort([]const u8, out.items, {}, lessThanName);
        return out.toOwnedSlice(allocator) catch error.OutOfMemory;
    }

    /// Records sorted by name.
    pub fn records(self: *const Catalog, allocator: std.mem.Allocator) ![]const SkillRecord {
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
};

/// Trust filter for retrieval requests.
pub const TrustFilter = enum {
    all,
    trusted_only,
};

/// Retrieval request.
pub const RetrieveRequest = struct {
    query: []const u8,
    limit: ?usize = null,
    trust: TrustFilter = .all,

    pub fn new(query: []const u8) RetrieveRequest {
        return .{ .query = query };
    }

    pub fn withLimit(self: RetrieveRequest, limit: usize) RetrieveRequest {
        return .{ .query = self.query, .limit = limit, .trust = self.trust };
    }

    pub fn withTrust(self: RetrieveRequest, trust: TrustFilter) RetrieveRequest {
        return .{ .query = self.query, .limit = self.limit, .trust = trust };
    }
};

/// Deterministic render of a skill catalog.
pub const RenderedCatalog = struct {
    text: []const u8,
    chars: usize,
    included: []const []const u8,
    omitted: usize,
};

/// Field a retrieval match touched.
pub const MatchField = enum {
    name,
    description,
    tags,
    body,
    trigram,

    pub fn asStr(self: MatchField) []const u8 {
        return switch (self) {
            .name => "name",
            .description => "description",
            .tags => "tags",
            .body => "body",
            .trigram => "trigram",
        };
    }
};

/// One retrieval hit, best first in the response vector.
pub const SkillHit = struct {
    name: []const u8,
    score: f64,
    matched_fields: []const MatchField,
};

/// Named routing preset.
pub const Preset = enum {
    catalog,
    on_demand,
    lexical,

    pub fn default() Preset {
        return .catalog;
    }

    pub fn asStr(self: Preset) []const u8 {
        return switch (self) {
            .catalog => "catalog",
            .on_demand => "on_demand",
            .lexical => "lexical",
        };
    }

    pub fn parse(value: []const u8) ?Preset {
        if (std.mem.eql(u8, value, "catalog")) return .catalog;
        if (std.mem.eql(u8, value, "on_demand")) return .on_demand;
        if (std.mem.eql(u8, value, "lexical")) return .lexical;
        return null;
    }

    pub fn supportsQuery(self: Preset) bool {
        return self != .catalog;
    }
};

test "content hash matches sha256 and catalog last record wins sorted" {
    const allocator = std.testing.allocator;
    const hash = ContentHash.of("hello");
    try std.testing.expectEqualStrings(
        "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
        &hash.hex(),
    );

    const records = [_]SkillRecord{
        .{ .name = "zeta", .description = "first", .content_hash = ContentHash.of("1") },
        .{ .name = "alpha", .description = "a", .content_hash = ContentHash.of("2") },
        .{ .name = "zeta", .description = "last", .content_hash = ContentHash.of("3") },
    };
    var catalog = try Catalog.fromRecords(allocator, &records);
    defer catalog.deinit();
    try std.testing.expectEqual(@as(usize, 2), catalog.len());
    try std.testing.expectEqualStrings("last", catalog.get("zeta").?.description);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const names = try catalog.names(arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("alpha", names[0]);
    try std.testing.expectEqualStrings("zeta", names[1]);

    const empty = [_]SkillRecord{.{ .name = "   ", .content_hash = hash }};
    try std.testing.expectError(error.EmptySkillName, Catalog.fromRecords(allocator, &empty));
}

test "preset parse and default" {
    try std.testing.expectEqual(Preset.catalog, Preset.default());
    try std.testing.expectEqual(Preset.on_demand, Preset.parse("on_demand").?);
    try std.testing.expectEqual(Preset.lexical, Preset.parse("lexical").?);
    try std.testing.expect(Preset.parse("graph") == null);
    try std.testing.expect(!Preset.catalog.supportsQuery());
    try std.testing.expect(Preset.on_demand.supportsQuery());
    try std.testing.expectEqualStrings("lexical", Preset.lexical.asStr());
}
