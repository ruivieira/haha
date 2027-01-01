//! Filesystem skill discovery: `SKILL.md` files under user and project roots.

const std = @import("std");
const frontmatter = @import("frontmatter.zig");
const model = @import("model.zig");
const test_support = @import("../test_support.zig");

pub const SKILL_FILE = "SKILL.md";
pub const MAX_SKILL_DEPTH: usize = 16;

const SkillRecord = model.SkillRecord;
const SkillScope = model.SkillScope;
const SkillTrust = model.SkillTrust;
const ContentHash = model.ContentHash;

const PROJECT_SKILL_DIRS = [_][]const []const u8{
    &.{ ".haha", "skills" },
    &.{ ".claude", "skills" },
    &.{ ".opencode", "skills" },
    &.{ ".agents", "skills" },
};

const GLOBAL_SKILL_DIRS = [_][]const []const u8{
    &.{ ".claude", "skills" },
    &.{ ".config", "opencode", "skills" },
    &.{ ".agents", "skills" },
};

pub const FsDiscovery = struct {
    fs: test_support.Fs,
    env: ?test_support.Env = null,
    cwd: []const u8,
    config_dir: ?[]const u8 = null,
    builtin_records: []const SkillRecord = &.{},

    const Root = struct {
        path: []const u8,
        scope: SkillScope,
        trust: SkillTrust,
    };

    pub fn discover(self: FsDiscovery, allocator: std.mem.Allocator) ![]const SkillRecord {
        var records: std.ArrayList(SkillRecord) = .empty;
        for (self.builtin_records) |record| {
            records.append(allocator, record) catch return error.OutOfMemory;
        }

        var roots: std.ArrayList(Root) = .empty;
        if (self.config_dir) |config| {
            const path = std.fs.path.join(allocator, &.{ config, "skills" }) catch return error.OutOfMemory;
            roots.append(allocator, .{ .path = path, .scope = .user, .trust = .trusted }) catch return error.OutOfMemory;
        }
        if (self.env) |env| {
            if (env.get("HOME")) |raw_home| {
                const home = std.mem.trim(u8, raw_home, " \t\r\n");
                if (home.len > 0) {
                    for (GLOBAL_SKILL_DIRS) |rel| {
                        var parts: [5][]const u8 = undefined;
                        parts[0] = home;
                        for (rel, 0..) |part, index| parts[index + 1] = part;
                        const path = std.fs.path.join(allocator, parts[0 .. rel.len + 1]) catch return error.OutOfMemory;
                        roots.append(allocator, .{ .path = path, .scope = .user, .trust = .trusted }) catch
                            return error.OutOfMemory;
                    }
                }
            }
        }

        const ancestors = try self.projectAncestors(allocator);
        for (ancestors) |ancestor| {
            for (PROJECT_SKILL_DIRS) |rel| {
                var parts: [4][]const u8 = undefined;
                parts[0] = ancestor;
                for (rel, 0..) |part, index| parts[index + 1] = part;
                const path = std.fs.path.join(allocator, parts[0 .. rel.len + 1]) catch return error.OutOfMemory;
                roots.append(allocator, .{ .path = path, .scope = .project, .trust = .untrusted }) catch
                    return error.OutOfMemory;
            }
        }

        var seen = std.StringHashMap(void).init(allocator);
        for (roots.items) |root| {
            const normalized = normalizePath(allocator, root.path) catch return error.OutOfMemory;
            if (root.scope == .project and self.fs.isSymlink(normalized)) continue;
            if (seen.contains(normalized)) continue;
            seen.put(normalized, {}) catch return error.OutOfMemory;
            try self.scanSkillDir(allocator, normalized, root.scope, root.trust, &records, 0, true);
        }
        return records.toOwnedSlice(allocator) catch error.OutOfMemory;
    }

    fn projectAncestors(self: FsDiscovery, allocator: std.mem.Allocator) ![]const []const u8 {
        var ancestors: std.ArrayList([]const u8) = .empty;
        var current = normalizePath(allocator, self.cwd) catch return error.OutOfMemory;
        while (true) {
            ancestors.append(allocator, current) catch return error.OutOfMemory;
            const marker = std.fs.path.join(allocator, &.{ current, ".git" }) catch return error.OutOfMemory;
            if (self.fs.exists(marker)) break;
            const parent = std.fs.path.dirname(current);
            if (parent == null or parent.?.len == 0 or std.mem.eql(u8, parent.?, current)) break;
            current = normalizePath(allocator, parent.?) catch return error.OutOfMemory;
        }
        return ancestors.toOwnedSlice(allocator) catch error.OutOfMemory;
    }

    fn scanSkillDir(
        self: FsDiscovery,
        allocator: std.mem.Allocator,
        dir: []const u8,
        scope: SkillScope,
        trust: SkillTrust,
        records: *std.ArrayList(SkillRecord),
        depth: usize,
        is_root: bool,
    ) !void {
        const entries = switch (self.fs.listDir(allocator, dir)) {
            .ok => |list| list,
            else => return,
        };
        const sorted = entries;
        std.mem.sort(test_support.DirEntry, sorted, {}, struct {
            fn lessThan(_: void, a: test_support.DirEntry, b: test_support.DirEntry) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lessThan);

        const follow_symlinks = scope == .user;
        if (!is_root) {
            for (sorted) |entry| {
                if (entry.kind == .file and (follow_symlinks or !entry.symlink) and std.mem.eql(u8, entry.name, SKILL_FILE)) {
                    const location = std.fs.path.join(allocator, &.{ dir, SKILL_FILE }) catch return error.OutOfMemory;
                    try self.readSkill(allocator, dir, location, scope, trust, records);
                }
            }
        }
        if (depth >= MAX_SKILL_DEPTH) return;
        for (sorted) |entry| {
            if (entry.kind != .directory) continue;
            if (!follow_symlinks and entry.symlink) continue;
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            const child = std.fs.path.join(allocator, &.{ dir, entry.name }) catch return error.OutOfMemory;
            try self.scanSkillDir(allocator, child, scope, trust, records, depth + 1, false);
        }
    }

    fn readSkill(
        self: FsDiscovery,
        allocator: std.mem.Allocator,
        dir: []const u8,
        location: []const u8,
        scope: SkillScope,
        trust: SkillTrust,
        records: *std.ArrayList(SkillRecord),
    ) !void {
        const source = switch (self.fs.readText(allocator, location)) {
            .ok => |bytes| bytes,
            else => return,
        };
        const parsed = try frontmatter.parse(allocator, source);
        const body = std.mem.trim(u8, parsed.body, " \t\r\n");
        if (body.len == 0) return;
        const fallback = std.fs.path.basename(dir);
        const fields = frontmatter.skillFields(parsed.fields, fallback);
        if (std.mem.trim(u8, fields.name, " \t\r\n").len == 0) return;
        records.append(allocator, .{
            .name = fields.name,
            .description = fields.description,
            .tags = parsed.fields.tags,
            .requires = parsed.fields.requires,
            .scope = scope,
            .location = location,
            .trust = trust,
            .content_hash = ContentHash.of(source),
        }) catch return error.OutOfMemory;
    }
};

fn normalizePath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0) return allocator.dupe(u8, ".");
    const absolute = path[0] == '/';
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
            } else if (!absolute) {
                try parts.append(allocator, "..");
            }
            continue;
        }
        try parts.append(allocator, part);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (absolute) try out.append(allocator, '/');
    for (parts.items, 0..) |part, i| {
        if (i > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, part);
    }
    if (out.items.len == 0) try out.append(allocator, '.');
    return out.toOwnedSlice(allocator);
}

fn writeSkill(memfs: *test_support.MemFs, path: []const u8, name: []const u8, desc: []const u8) !void {
    const content = try std.fmt.allocPrint(memfs.allocator, "---\nname: {s}\ndescription: {s}\n---\nbody for {s}\n", .{ name, desc, name });
    try memfs.writeText(path, content);
}

test "discovery roots ordering compatibility precedence and git root" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var memfs = test_support.MemFs.init(a);

    try writeSkill(&memfs, "/cfg/skills/overlap/SKILL.md", "overlap", "from config");
    try writeSkill(&memfs, "/home/rui/.agents/skills/overlap/SKILL.md", "overlap", "from home");
    try writeSkill(&memfs, "/cfg/skills/shared/SKILL.md", "shared", "from config");
    try writeSkill(&memfs, "/home/rui/.claude/skills/shared/SKILL.md", "shared", "from home");
    try writeSkill(&memfs, "/home/rui/.agents/skills/agent-skill/SKILL.md", "agent-skill", "agents root");
    try writeSkill(&memfs, "/repo/.claude/skills/root-skill/SKILL.md", "root-skill", "from git root");
    try writeSkill(&memfs, "/repo/sub/.opencode/skills/nested/SKILL.md", "root-skill", "from nested cwd");
    try writeSkill(&memfs, "/repo/.haha/skills/haha-skill/SKILL.md", "haha-skill", "haha dir");
    try writeSkill(&memfs, "/repo/sub/.agents/skills/shared/SKILL.md", "shared", "from project");
    try memfs.makeDirAll("/repo/.git");

    var env_map = try test_support.EnvMap.fromPairs(a, &[_][2][]const u8{.{ "HOME", "/home/rui" }});
    const discovery = FsDiscovery{
        .fs = memfs.fs(),
        .env = env_map.env(),
        .cwd = "/repo/sub",
        .config_dir = "/cfg",
    };
    const records = try discovery.discover(a);
    const catalog = try model.Catalog.fromRecords(a, records);
    try std.testing.expectEqualStrings("from home", catalog.get("overlap").?.description);
    // Project scans after user/home, so the project skill overrides home.
    try std.testing.expectEqualStrings("from project", catalog.get("shared").?.description);
    try std.testing.expect(catalog.get("shared").?.scope == .project);
    try std.testing.expect(catalog.get("shared").?.trust == .untrusted);
    // Git root is scanned after nested cwd, so the root skill wins collisions.
    try std.testing.expectEqualStrings("from git root", catalog.get("root-skill").?.description);
    try std.testing.expectEqualStrings("agents root", catalog.get("agent-skill").?.description);
    try std.testing.expectEqualStrings("haha dir", catalog.get("haha-skill").?.description);
    try std.testing.expect(catalog.get("haha-skill").?.scope == .project);
}

test "discovery skips invalid files duplicates depth limits and falls back to directory name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var memfs = test_support.MemFs.init(a);

    // Duplicate normalized directory: home/.claude/skills is both a user root
    // and a project root when cwd is HOME with a .git marker.
    try memfs.makeDirAll("/home/u/.git");
    try writeSkill(&memfs, "/home/u/.claude/skills/once/SKILL.md", "once", "one copy");

    // Fallback to directory basename and skip empty body.
    try memfs.writeText("/cfg/skills/fallback/SKILL.md", "---\nname: \"\"\ndescription: fallback\n---\nbody\n");
    try memfs.writeText("/cfg/skills/empty/SKILL.md", "---\nname: empty\n---\n   \n");
    try memfs.writeText("/cfg/skills/bad/SKILL.md", "---\nname: bad\n---\nbody");

    // Invalid UTF-8 content is skipped.
    try memfs.write("/cfg/skills/invalid/SKILL.md", "---\nname: invalid\n---\n\xff\xfe");

    // Depth limit: a skill at directory depth 16 is found, depth 17 is ignored.
    var deep_found: std.ArrayList(u8) = .empty;
    try deep_found.appendSlice(a, "/cfg/skills");
    var i: usize = 1;
    while (i <= 16) : (i += 1) try deep_found.print(a, "/d{d}", .{i});
    try deep_found.appendSlice(a, "/SKILL.md");
    try writeSkill(&memfs, deep_found.items, "deep16", "depth 16");

    var deep_ignored: std.ArrayList(u8) = .empty;
    try deep_ignored.appendSlice(a, "/cfg/skills");
    i = 1;
    while (i <= 17) : (i += 1) try deep_ignored.print(a, "/x{d}", .{i});
    try deep_ignored.appendSlice(a, "/SKILL.md");
    try writeSkill(&memfs, deep_ignored.items, "too-deep", "depth 17");

    var env_map = try test_support.EnvMap.fromPairs(a, &[_][2][]const u8{.{ "HOME", "/home/u" }});
    const discovery = FsDiscovery{
        .fs = memfs.fs(),
        .env = env_map.env(),
        .cwd = "/home/u",
        .config_dir = "/cfg",
    };
    const records = try discovery.discover(a);
    const catalog = try model.Catalog.fromRecords(a, records);
    try std.testing.expectEqual(@as(usize, 1), countName(records, "once"));
    try std.testing.expect(catalog.get("once").?.scope == .user);
    try std.testing.expect(catalog.get("once").?.trust == .trusted);
    try std.testing.expectEqualStrings("fallback", catalog.get("fallback").?.name);
    try std.testing.expect(catalog.get("empty") == null);
    try std.testing.expect(catalog.get("invalid") == null);
    // The fallback content "body" has no frontmatter and falls back to dir name.
    try std.testing.expectEqualStrings("fallback", catalog.get("fallback").?.description);
    try std.testing.expect(catalog.get("deep16") != null);
    try std.testing.expect(catalog.get("too-deep") == null);
}

fn countName(records: []const SkillRecord, name: []const u8) usize {
    var count: usize = 0;
    for (records) |record| {
        if (std.mem.eql(u8, record.name, name)) count += 1;
    }
    return count;
}

test "discovery skips unreadable and missing roots" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var memfs = test_support.MemFs.init(a);
    try memfs.writeText("/unreadable/skills", "not a directory");

    const unreadable = FsDiscovery{
        .fs = memfs.fs(),
        .cwd = "/nonexistent",
        .config_dir = "/unreadable",
    };
    try std.testing.expectEqual(@as(usize, 0), (try unreadable.discover(a)).len);

    const missing = FsDiscovery{
        .fs = memfs.fs(),
        .cwd = "/nonexistent",
        .config_dir = "/missing",
    };
    try std.testing.expectEqual(@as(usize, 0), (try missing.discover(a)).len);
}

test "discovery follows symlinks in user roots and ignores them in project roots" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", tmp.sub_path[0..] });
    const dir = std.Io.Dir.cwd();

    const home = try std.fs.path.join(a, &.{ root, "home" });
    const agents_skills = try std.fs.path.join(a, &.{ home, ".agents", "skills" });
    const library = try std.fs.path.join(a, &.{ root, "library" });

    const pr_review_dir = try std.fs.path.join(a, &.{ library, "pr-review" });
    try dir.createDirPath(io, pr_review_dir);
    const pr_content = "---\nname: pr-review\ndescription: Review pull requests\n---\nreview body\n";
    const pr_location = try std.fs.path.join(a, &.{ pr_review_dir, "SKILL.md" });
    try dir.writeFile(io, .{ .sub_path = pr_location, .data = pr_content });
    try dir.createDirPath(io, agents_skills);
    try dir.symLink(io, pr_review_dir, try std.fs.path.join(a, &.{ agents_skills, "pr-review" }), .{ .is_directory = true });
    try dir.symLink(io, try std.fs.path.join(a, &.{ library, "missing" }), try std.fs.path.join(a, &.{ agents_skills, "broken" }), .{ .is_directory = true });

    // Symlinked SKILL.md inside a real user skill directory.
    const linked_md_dir = try std.fs.path.join(a, &.{ home, ".claude", "skills", "linked-md" });
    try dir.createDirPath(io, linked_md_dir);
    const shared_md = try std.fs.path.join(a, &.{ library, "shared.md" });
    try dir.writeFile(io, .{ .sub_path = shared_md, .data = "---\nname: linked-md\ndescription: Shared file\n---\nshared body\n" });
    try dir.symLink(io, shared_md, try std.fs.path.join(a, &.{ linked_md_dir, "SKILL.md" }), .{});

    // Project roots: symlinked skill directories and symlinked SKILL.md files are ignored.
    const repo = try std.fs.path.join(a, &.{ root, "repo" });
    try dir.createDirPath(io, try std.fs.path.join(a, &.{ repo, ".git" }));
    const proj_agents = try std.fs.path.join(a, &.{ repo, ".agents", "skills" });
    try dir.createDirPath(io, proj_agents);
    const project_skill = try std.fs.path.join(a, &.{ library, "project-skill" });
    try dir.createDirPath(io, project_skill);
    try dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ project_skill, "SKILL.md" }), .data = "---\nname: project-linked-dir\ndescription: Project link\n---\nbody\n" });
    try dir.symLink(io, project_skill, try std.fs.path.join(a, &.{ proj_agents, "linked-dir" }), .{ .is_directory = true });

    const proj_real = try std.fs.path.join(a, &.{ repo, ".claude", "skills", "real-dir" });
    try dir.createDirPath(io, proj_real);
    const outside_md = try std.fs.path.join(a, &.{ library, "outside.md" });
    try dir.writeFile(io, .{ .sub_path = outside_md, .data = "---\nname: project-linked-file\ndescription: Outside file\n---\nouter\n" });
    try dir.symLink(io, outside_md, try std.fs.path.join(a, &.{ proj_real, "SKILL.md" }), .{});

    var env_map = try test_support.EnvMap.fromPairs(a, &[_][2][]const u8{.{ "HOME", home }});
    const discovery = FsDiscovery{
        .fs = (try test_host_fs(a, io)),
        .env = env_map.env(),
        .cwd = repo,
        .config_dir = try std.fs.path.join(a, &.{ root, "cfg" }),
    };
    const records = try discovery.discover(a);
    const catalog = try model.Catalog.fromRecords(a, records);

    const pr = catalog.get("pr-review") orelse return error.TestUnexpectedResult;
    try std.testing.expect(pr.scope == .user);
    try std.testing.expect(pr.trust == .trusted);
    const expected_location = try std.fs.path.join(a, &.{ agents_skills, "pr-review", "SKILL.md" });
    try std.testing.expectEqualStrings(expected_location, pr.location);
    try std.testing.expectEqual(ContentHash.of(pr_content), pr.content_hash);
    try std.testing.expect(catalog.get("linked-md") != null);
    try std.testing.expect(catalog.get("broken") == null);
    try std.testing.expect(catalog.get("project-linked-dir") == null);
    try std.testing.expect(catalog.get("project-linked-file") == null);

    // A project root path that is itself a symlink is skipped.
    const repo2 = try std.fs.path.join(a, &.{ root, "repo2" });
    try dir.createDirPath(io, try std.fs.path.join(a, &.{ repo2, ".git" }));
    try dir.createDirPath(io, try std.fs.path.join(a, &.{ repo2, ".agents" }));
    const root_skills = try std.fs.path.join(a, &.{ library, "project-root-skills" });
    try dir.createDirPath(io, try std.fs.path.join(a, &.{ root_skills, "inner" }));
    try dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ root_skills, "inner", "SKILL.md" }), .data = "---\nname: project-root-link\ndescription: Project root link\n---\nbody\n" });
    try dir.symLink(io, root_skills, try std.fs.path.join(a, &.{ repo2, ".agents", "skills" }), .{ .is_directory = true });

    const discovery2 = FsDiscovery{
        .fs = (try test_host_fs(a, io)),
        .env = env_map.env(),
        .cwd = repo2,
        .config_dir = try std.fs.path.join(a, &.{ root, "cfg" }),
    };
    const records2 = try discovery2.discover(a);
    const catalog2 = try model.Catalog.fromRecords(a, records2);
    try std.testing.expect(catalog2.get("project-root-link") == null);
}

fn test_host_fs(allocator: std.mem.Allocator, io: std.Io) !test_support.Fs {
    const host = try allocator.create(test_support.HostFs);
    host.* = test_support.HostFs.init(io);
    return host.fs();
}
