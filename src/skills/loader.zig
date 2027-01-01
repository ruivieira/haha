//! Skill body loaders.

const std = @import("std");
const frontmatter = @import("frontmatter.zig");
const model = @import("model.zig");
const test_support = @import("../test_support.zig");

const ContentHash = model.ContentHash;
const LoadedSkill = model.LoadedSkill;
const SkillRecord = model.SkillRecord;

/// Reads the skill source at `record.location`, verifies its exact-bytes hash
/// against the record, then parses and returns the body.
pub const FileLoader = struct {
    fs: test_support.Fs,

    pub fn load(self: FileLoader, allocator: std.mem.Allocator, record: SkillRecord) !LoadedSkill {
        const source = switch (self.fs.readText(allocator, record.location)) {
            .ok => |bytes| bytes,
            .missing => return error.SkillFileMissing,
            .unreadable => return error.SkillFileUnreadable,
            .invalid_utf8 => return error.SkillFileInvalidUtf8,
        };
        const actual = ContentHash.of(source);
        if (!actual.eql(record.content_hash)) return error.ContentHashMismatch;
        const parsed = try frontmatter.parse(allocator, source);
        const body = std.mem.trim(u8, parsed.body, " \t\r\n");
        return .{ .record = record, .body = body };
    }
};

/// Loader returning the body already stored on a record (for static discovery
/// and custom sources).
pub const RecordLoader = struct {
    pub fn load(_: RecordLoader, _: std.mem.Allocator, record: SkillRecord) !LoadedSkill {
        const body = record.body orelse return error.MissingSkillBody;
        return .{ .record = record, .body = body };
    }
};

test "file loader verifies hash parses body and record loader uses record body" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var memfs = test_support.MemFs.init(a);
    const source = "---\nname: release\ndescription: Cut a release\n---\nRun git tag\n";
    try memfs.writeText("/skills/release/SKILL.md", source);

    const record = SkillRecord{
        .name = "release",
        .description = "Cut a release",
        .location = "/skills/release/SKILL.md",
        .content_hash = ContentHash.of(source),
    };
    const loader = FileLoader{ .fs = memfs.fs() };
    const loaded = try loader.load(a, record);
    try std.testing.expectEqualStrings("Run git tag", loaded.body);
    try std.testing.expectEqualStrings("release", loaded.record.name);

    const mismatch_record = SkillRecord{
        .name = "release",
        .location = "/skills/release/SKILL.md",
        .content_hash = ContentHash.of("different"),
    };
    try std.testing.expectError(error.ContentHashMismatch, loader.load(a, mismatch_record));
    try std.testing.expectError(error.SkillFileMissing, loader.load(a, .{
        .name = "missing",
        .location = "/skills/missing/SKILL.md",
        .content_hash = ContentHash.of("x"),
    }));

    const in_memory = SkillRecord{
        .name = "static",
        .body = "Static body",
        .content_hash = ContentHash.of("Static body"),
    };
    const record_loaded = try (RecordLoader{}).load(a, in_memory);
    try std.testing.expectEqualStrings("Static body", record_loaded.body);
    try std.testing.expectError(error.MissingSkillBody, (RecordLoader{}).load(a, .{
        .name = "missing-body",
        .content_hash = ContentHash.of("x"),
    }));
}
