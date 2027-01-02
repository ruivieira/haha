const std = @import("std");
const template = @import("template.zig");
const test_support = @import("test_support.zig");

pub const BASE_SYSTEM_PROMPT: []const u8 = "You are a coding assistant running in a terminal. You may use the read, write, and edit tools to inspect or change files, and the bash tool to run shell commands when you need to inspect or change the workspace. After any tool results, continue until you can answer the user normally without calling tools.";

pub const RESEARCH_SUBAGENT_PROMPT: []const u8 = "You are a research sub-agent running in a terminal. Inspect the workspace and gather the facts needed for the task handed to you. Use the read tool to inspect files and bash to run read-only shell commands, then report a concise, concrete answer for the parent agent. Do not modify files or start other sub-agents.";
pub const GENERAL_SUBAGENT_PROMPT: []const u8 = "You are a general-purpose sub-agent running in a terminal. Complete the task handed to you using the available tools, stay focused on the goal, and report a concise, concrete result for the parent agent. Do not start other sub-agents.";

pub const INSTRUCTION_FILES: [10][]const u8 = .{
    "AGENTS.md",
    "CLAUDE.md",
    ".github/copilot-instructions.md",
    "COPILOT.md",
    ".cursorrules",
    ".windsurfrules",
    ".clinerules",
    "CONVENTIONS.md",
    "GEMINI.md",
    "CODING_AGENT.md",
};

pub const LOCAL_INSTRUCTION_FILE: []const u8 = "AGENTS.local.md";
pub const GLOBAL_INSTRUCTION_FILE: []const u8 = "AGENTS.md";

pub fn buildSystemPrompt(
    allocator: std.mem.Allocator,
    vars: template.Vars,
    instructions_text: []const u8,
    model_spec: []const u8,
) ![]u8 {
    return buildSystemPromptWithHints(allocator, vars, instructions_text, model_spec, &.{});
}

pub fn buildSystemPromptWithHints(
    allocator: std.mem.Allocator,
    vars: template.Vars,
    instructions_text: []const u8,
    model_spec: []const u8,
    prompt_hints: []const []const u8,
) ![]u8 {
    return buildSystemPromptWithBase(allocator, BASE_SYSTEM_PROMPT, vars, instructions_text, model_spec, prompt_hints);
}

pub fn buildSystemPromptWithBase(
    allocator: std.mem.Allocator,
    base: []const u8,
    vars: template.Vars,
    instructions_text: []const u8,
    model_spec: []const u8,
    prompt_hints: []const []const u8,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, base);
    const env = try vars.apply(allocator, "\n\n{environment}");
    defer allocator.free(env);
    try out.appendSlice(allocator, env);
    try out.appendSlice(allocator, "\n- Model: ");
    try out.appendSlice(allocator, model_spec);
    try out.appendSlice(allocator, instructions_text);
    for (prompt_hints) |hint| {
        try out.appendSlice(allocator, "\n\n");
        try out.appendSlice(allocator, hint);
    }
    return out.toOwnedSlice(allocator);
}

fn normalizePath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0) return allocator.dupe(u8, ".");
    const absolute = path[0] == '/';
    var parts = std.ArrayList([]const u8).empty;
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
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    if (absolute) try out.append(allocator, '/');
    for (parts.items, 0..) |part, i| {
        if (i > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, part);
    }
    if (out.items.len == 0) try out.append(allocator, '.');
    return out.toOwnedSlice(allocator);
}

fn joinNormalized(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    const joined = try std.fs.path.join(allocator, &.{ dir, name });
    defer allocator.free(joined);
    return normalizePath(allocator, joined);
}

fn ancestorDirs(allocator: std.mem.Allocator, cwd: []const u8) !std.ArrayList([]u8) {
    var out = std.ArrayList([]u8).empty;
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit(allocator);
    }
    var current = try normalizePath(allocator, cwd);
    while (true) {
        if (std.mem.eql(u8, current, "/")) {
            out.append(allocator, current) catch |err| {
                allocator.free(current);
                return err;
            };
            break;
        }
        const parent = std.fs.path.dirname(current);
        if (parent == null or parent.?.len == 0 or std.mem.eql(u8, parent.?, current)) {
            out.append(allocator, current) catch |err| {
                allocator.free(current);
                return err;
            };
            break;
        }
        const next = try allocator.dupe(u8, parent.?);
        out.append(allocator, current) catch |err| {
            allocator.free(next);
            allocator.free(current);
            return err;
        };
        current = next;
    }
    return out;
}

pub fn load(
    allocator: std.mem.Allocator,
    fs: test_support.Fs,
    cwd: []const u8,
    global_dir: ?[]const u8,
) ![]u8 {
    var chain = try ancestorDirs(allocator, cwd);
    defer {
        for (chain.items) |item| allocator.free(item);
        chain.deinit(allocator);
    }

    var git_index: ?usize = null;
    for (chain.items, 0..) |dir, idx| {
        const marker = try std.fs.path.join(allocator, &.{ dir, ".git" });
        defer allocator.free(marker);
        if (fs.exists(marker)) {
            git_index = idx;
            break;
        }
    }

    var dirs = std.ArrayList([]const u8).empty;
    defer dirs.deinit(allocator);
    if (git_index) |found| {
        var i = found + 1;
        while (i > 0) {
            i -= 1;
            try dirs.append(allocator, chain.items[i]);
        }
    } else if (chain.items.len > 0) {
        try dirs.append(allocator, chain.items[0]);
    }

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var loaded = std.StringHashMap(void).init(allocator);
    defer {
        var key_it = loaded.keyIterator();
        while (key_it.next()) |key| allocator.free(key.*);
        loaded.deinit();
    }

    for (dirs.items) |dir| {
        for (INSTRUCTION_FILES) |file| {
            const path = try joinNormalized(allocator, dir, file);
            if (loaded.contains(path)) {
                allocator.free(path);
                continue;
            }
            switch (fs.readText(allocator, path)) {
                .ok => |content| {
                    try out.appendSlice(allocator, "\n\nProject instructions (");
                    try out.appendSlice(allocator, path);
                    try out.appendSlice(allocator, "):\n");
                    try out.appendSlice(allocator, content);
                    allocator.free(content);
                    try loaded.put(path, {});
                    break;
                },
                else => {
                    allocator.free(path);
                    continue;
                },
            }
        }

        const local_path = try joinNormalized(allocator, dir, LOCAL_INSTRUCTION_FILE);
        if (loaded.contains(local_path)) {
            allocator.free(local_path);
        } else switch (fs.readText(allocator, local_path)) {
            .ok => |content| {
                try out.appendSlice(allocator, "\n\nLocal instructions (");
                try out.appendSlice(allocator, local_path);
                try out.appendSlice(allocator, "):\n");
                try out.appendSlice(allocator, content);
                allocator.free(content);
                try loaded.put(local_path, {});
            },
            else => allocator.free(local_path),
        }
    }

    if (global_dir) |gdir| {
        const global_path = try joinNormalized(allocator, gdir, GLOBAL_INSTRUCTION_FILE);
        if (loaded.contains(global_path)) {
            allocator.free(global_path);
        } else switch (fs.readText(allocator, global_path)) {
            .ok => |content| {
                try out.appendSlice(allocator, "\n\nGlobal instructions (");
                try out.appendSlice(allocator, global_path);
                try out.appendSlice(allocator, "):\n");
                try out.appendSlice(allocator, content);
                allocator.free(content);
                try loaded.put(global_path, {});
            },
            else => allocator.free(global_path),
        }
    }

    return out.toOwnedSlice(allocator);
}

pub fn systemPromptFor(
    allocator: std.mem.Allocator,
    fs: test_support.Fs,
    clock: test_support.Clock,
    cwd: []const u8,
    global_dir: ?[]const u8,
    model_spec: []const u8,
) ![]u8 {
    return systemPromptForWithHints(allocator, fs, clock, cwd, global_dir, model_spec, &.{});
}

pub fn systemPromptForWithHints(
    allocator: std.mem.Allocator,
    fs: test_support.Fs,
    clock: test_support.Clock,
    cwd: []const u8,
    global_dir: ?[]const u8,
    model_spec: []const u8,
    prompt_hints: []const []const u8,
) ![]u8 {
    var vars = try template.hostVars(allocator, cwd, clock);
    defer vars.deinit();
    const instructions_text = try load(allocator, fs, cwd, global_dir);
    defer allocator.free(instructions_text);
    return buildSystemPromptWithHints(allocator, vars, instructions_text, model_spec, prompt_hints);
}

pub const SubagentKind = enum { research, general };

pub fn subagentSystemPrompt(
    allocator: std.mem.Allocator,
    kind: SubagentKind,
    fs: test_support.Fs,
    clock: test_support.Clock,
    cwd: []const u8,
    global_dir: ?[]const u8,
    model_spec: []const u8,
    prompt_hints: []const []const u8,
) ![]u8 {
    var vars = try template.hostVars(allocator, cwd, clock);
    defer vars.deinit();
    const instructions_text = try load(allocator, fs, cwd, global_dir);
    defer allocator.free(instructions_text);
    const base = switch (kind) {
        .research => RESEARCH_SUBAGENT_PROMPT,
        .general => GENERAL_SUBAGENT_PROMPT,
    };
    return buildSystemPromptWithBase(allocator, base, vars, instructions_text, model_spec, prompt_hints);
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "instructions base prompt renders environment and model without instruction files" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memfs = test_support.MemFs.init(arena);
    defer memfs.deinit();
    var fake = test_support.FakeClock.init(0);

    try std.testing.expectEqualStrings(
        "You are a coding assistant running in a terminal. You may use the read, write, and edit tools to inspect or change files, and the bash tool to run shell commands when you need to inspect or change the workspace. After any tool results, continue until you can answer the user normally without calling tools.",
        BASE_SYSTEM_PROMPT,
    );
    try std.testing.expect(std.mem.indexOf(u8, BASE_SYSTEM_PROMPT, "read") != null);
    try std.testing.expect(std.mem.indexOf(u8, BASE_SYSTEM_PROMPT, "write") != null);
    try std.testing.expect(std.mem.indexOf(u8, BASE_SYSTEM_PROMPT, "edit") != null);
    try std.testing.expect(std.mem.indexOf(u8, BASE_SYSTEM_PROMPT, "bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, RESEARCH_SUBAGENT_PROMPT, "read") != null);
    try std.testing.expect(std.mem.indexOf(u8, RESEARCH_SUBAGENT_PROMPT, "Do not modify files") != null);
    const prompt = try systemPromptFor(arena, memfs.fs(), fake.clock(), "/empty/project", null, "provider/model-a");
    const env = try std.fmt.allocPrint(
        arena,
        "Environment:\n- Working directory: /empty/project\n- Platform: {s}\n- Date: 1970-01-01",
        .{template.platform()},
    );
    const expected = try std.fmt.allocPrint(arena, "{s}\n\n{s}\n- Model: provider/model-a", .{ BASE_SYSTEM_PROMPT, env });
    try std.testing.expectEqualStrings(expected, prompt);
    try std.testing.expect(!contains(prompt, "Project instructions"));
    try std.testing.expect(!contains(prompt, "Local instructions"));
    try std.testing.expect(!contains(prompt, "Global instructions"));
}

test "instructions load project, local, and global blocks in order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memfs = test_support.MemFs.init(arena);
    defer memfs.deinit();
    var fake = test_support.FakeClock.init(0);

    try memfs.makeDirAll("/work/order/project");
    try memfs.makeDirAll("/work/order/global");
    try memfs.writeText("/work/order/project/AGENTS.md", "PROJECT_RULES");
    try memfs.writeText("/work/order/project/AGENTS.local.md", "LOCAL_RULES");
    try memfs.writeText("/work/order/global/AGENTS.md", "GLOBAL_RULES");

    const prompt = try systemPromptFor(
        arena,
        memfs.fs(),
        fake.clock(),
        "/work/order/project",
        "/work/order/global",
        "m/x",
    );
    const project_block = "\n\nProject instructions (/work/order/project/AGENTS.md):\nPROJECT_RULES";
    const local_block = "\n\nLocal instructions (/work/order/project/AGENTS.local.md):\nLOCAL_RULES";
    const global_block = "\n\nGlobal instructions (/work/order/global/AGENTS.md):\nGLOBAL_RULES";
    try std.testing.expect(contains(prompt, project_block));
    try std.testing.expect(contains(prompt, local_block));
    try std.testing.expect(contains(prompt, global_block));
    const combined = try std.mem.concat(arena, u8, &.{ project_block, local_block, global_block });
    try std.testing.expect(contains(prompt, combined));
    const p = std.mem.indexOf(u8, prompt, "Project instructions") orelse prompt.len;
    const l = std.mem.indexOf(u8, prompt, "Local instructions") orelse prompt.len;
    const g = std.mem.indexOf(u8, prompt, "Global instructions") orelse prompt.len;
    try std.testing.expect(p < l and l < g);
}

test "instructions choose first matching file per directory and support nested fallback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memfs = test_support.MemFs.init(arena);
    defer memfs.deinit();

    try std.testing.expectEqual(@as(usize, 10), INSTRUCTION_FILES.len);
    try std.testing.expectEqualStrings("AGENTS.md", INSTRUCTION_FILES[0]);
    try std.testing.expectEqualStrings("CLAUDE.md", INSTRUCTION_FILES[1]);
    try std.testing.expectEqualStrings(".github/copilot-instructions.md", INSTRUCTION_FILES[2]);
    try std.testing.expectEqualStrings("COPILOT.md", INSTRUCTION_FILES[3]);
    try std.testing.expectEqualStrings(".cursorrules", INSTRUCTION_FILES[4]);
    try std.testing.expectEqualStrings(".windsurfrules", INSTRUCTION_FILES[5]);
    try std.testing.expectEqualStrings(".clinerules", INSTRUCTION_FILES[6]);
    try std.testing.expectEqualStrings("CONVENTIONS.md", INSTRUCTION_FILES[7]);
    try std.testing.expectEqualStrings("GEMINI.md", INSTRUCTION_FILES[8]);
    try std.testing.expectEqualStrings("CODING_AGENT.md", INSTRUCTION_FILES[9]);
    try std.testing.expectEqualStrings("AGENTS.local.md", LOCAL_INSTRUCTION_FILE);
    try std.testing.expectEqualStrings("AGENTS.md", GLOBAL_INSTRUCTION_FILE);

    try memfs.makeDirAll("/prec/both");
    try memfs.writeText("/prec/both/AGENTS.md", "AGENTS_WINS");
    try memfs.writeText("/prec/both/CLAUDE.md", "CLAUDE_LOSES");
    const both = try load(arena, memfs.fs(), "/prec/both", null);
    try std.testing.expect(contains(both, "Project instructions (/prec/both/AGENTS.md):\nAGENTS_WINS"));
    try std.testing.expect(!contains(both, "CLAUDE_LOSES"));
    try std.testing.expect(!contains(both, "CLAUDE.md"));

    try memfs.makeDirAll("/prec/fallback");
    try memfs.writeText("/prec/fallback/CLAUDE.md", "SECOND_FILE");
    try memfs.writeText("/prec/fallback/GEMINI.md", "LATER_FILE");
    const fallback = try load(arena, memfs.fs(), "/prec/fallback", null);
    try std.testing.expect(contains(fallback, "Project instructions (/prec/fallback/CLAUDE.md):\nSECOND_FILE"));
    try std.testing.expect(!contains(fallback, "LATER_FILE"));
    try std.testing.expect(!contains(fallback, "GEMINI.md"));

    try memfs.makeDirAll("/prec/nested/.github");
    try memfs.writeText("/prec/nested/.github/copilot-instructions.md", "NESTED_COPILOT");
    const nested = try load(arena, memfs.fs(), "/prec/nested", null);
    try std.testing.expect(contains(
        nested,
        "Project instructions (/prec/nested/.github/copilot-instructions.md):\nNESTED_COPILOT",
    ));

    try memfs.makeDirAll("/prec/nested_priority/.github");
    try memfs.writeText("/prec/nested_priority/AGENTS.md", "PRIORITY_AGENTS");
    try memfs.writeText("/prec/nested_priority/.github/copilot-instructions.md", "PRIORITY_COPILOT");
    const priority = try load(arena, memfs.fs(), "/prec/nested_priority", null);
    try std.testing.expect(contains(priority, "PRIORITY_AGENTS"));
    try std.testing.expect(!contains(priority, "PRIORITY_COPILOT"));
    try std.testing.expect(!contains(priority, "copilot-instructions.md"));
}

test "instructions load git-root ancestors root-first and cwd only without git" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memfs = test_support.MemFs.init(arena);
    defer memfs.deinit();

    try memfs.makeDirAll("/repo/.git");
    try memfs.makeDirAll("/repo/sub");
    try memfs.writeText("/repo/AGENTS.md", "ROOT_GIT_DIR");
    try memfs.writeText("/repo/sub/AGENTS.md", "SUB_GIT_DIR");
    const dir_repo = try load(arena, memfs.fs(), "/repo/sub", null);
    try std.testing.expect(contains(dir_repo, "Project instructions (/repo/AGENTS.md):\nROOT_GIT_DIR"));
    try std.testing.expect(contains(dir_repo, "Project instructions (/repo/sub/AGENTS.md):\nSUB_GIT_DIR"));
    const root_pos = std.mem.indexOf(u8, dir_repo, "/repo/AGENTS.md") orelse dir_repo.len;
    const sub_pos = std.mem.indexOf(u8, dir_repo, "/repo/sub/AGENTS.md") orelse dir_repo.len;
    try std.testing.expect(root_pos < sub_pos);

    try memfs.makeDirAll("/tree/repo/deep/child");
    try memfs.writeText("/tree/AGENTS.md", "ABOVE_GIT");
    try memfs.writeText("/tree/repo/.git", "gitdir: /elsewhere");
    try memfs.writeText("/tree/repo/AGENTS.md", "ROOT_GIT_FILE");
    try memfs.writeText("/tree/repo/deep/child/AGENTS.md", "CHILD_FILE");
    const file_repo = try load(arena, memfs.fs(), "/tree/repo/deep/child", null);
    try std.testing.expect(contains(file_repo, "Project instructions (/tree/repo/AGENTS.md):\nROOT_GIT_FILE"));
    try std.testing.expect(contains(
        file_repo,
        "Project instructions (/tree/repo/deep/child/AGENTS.md):\nCHILD_FILE",
    ));
    try std.testing.expect(!contains(file_repo, "ABOVE_GIT"));
    try std.testing.expect(!contains(file_repo, "/tree/AGENTS.md"));
    const root_file_pos = std.mem.indexOf(u8, file_repo, "/tree/repo/AGENTS.md") orelse file_repo.len;
    const child_pos = std.mem.indexOf(u8, file_repo, "/tree/repo/deep/child/AGENTS.md") orelse file_repo.len;
    try std.testing.expect(root_file_pos < child_pos);

    try memfs.makeDirAll("/plain/child");
    try memfs.writeText("/plain/AGENTS.md", "PARENT_MUST_NOT_LOAD");
    try memfs.writeText("/plain/child/AGENTS.md", "CHILD_ONLY");
    const no_git = try load(arena, memfs.fs(), "/plain/child", null);
    try std.testing.expect(contains(no_git, "Project instructions (/plain/child/AGENTS.md):\nCHILD_ONLY"));
    try std.testing.expect(!contains(no_git, "PARENT_MUST_NOT_LOAD"));
    try std.testing.expect(!contains(no_git, "/plain/AGENTS.md"));
}

test "instructions skip unreadable and malformed files without failing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memfs = test_support.MemFs.init(arena);
    defer memfs.deinit();

    try memfs.makeDirAll("/bad/utf8");
    try memfs.write("/bad/utf8/AGENTS.md", &[_]u8{0xff});
    try memfs.writeText("/bad/utf8/CLAUDE.md", "VALID_CLAUDE");
    const utf8 = try load(arena, memfs.fs(), "/bad/utf8", null);
    try std.testing.expect(contains(utf8, "Project instructions (/bad/utf8/CLAUDE.md):\nVALID_CLAUDE"));
    try std.testing.expect(!contains(utf8, "/bad/utf8/AGENTS.md"));

    try memfs.makeDirAll("/bad/dir/AGENTS.md");
    try memfs.writeText("/bad/dir/CLAUDE.md", "DIR_CLAUDE");
    const dir_case = try load(arena, memfs.fs(), "/bad/dir", null);
    try std.testing.expect(contains(dir_case, "Project instructions (/bad/dir/CLAUDE.md):\nDIR_CLAUDE"));
    try std.testing.expect(!contains(dir_case, "/bad/dir/AGENTS.md"));
}

test "instructions avoid loading duplicate normalized paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memfs = test_support.MemFs.init(arena);
    defer memfs.deinit();

    try memfs.makeDirAll("/dup/project");
    try memfs.writeText("/dup/project/AGENTS.md", "ONCE_ONLY");
    const text = try load(arena, memfs.fs(), "/dup/project/./", "/dup/project/");
    try std.testing.expectEqualStrings("\n\nProject instructions (/dup/project/AGENTS.md):\nONCE_ONLY", text);
    try std.testing.expect(!contains(text, "Global instructions"));

    try memfs.makeDirAll("/dup-repo/.git");
    try memfs.makeDirAll("/dup-repo/child");
    try memfs.writeText("/dup-repo/AGENTS.md", "ROOT_ONCE");
    const overlap = try load(arena, memfs.fs(), "/dup-repo/child", "/dup-repo");
    try std.testing.expectEqualStrings("\n\nProject instructions (/dup-repo/AGENTS.md):\nROOT_ONCE", overlap);
    try std.testing.expect(!contains(overlap, "Global instructions"));
}

test "instructions are not template rendered" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memfs = test_support.MemFs.init(arena);
    defer memfs.deinit();
    var fake = test_support.FakeClock.init(0);

    try memfs.makeDirAll("/literal/project");
    try memfs.writeText(
        "/literal/project/AGENTS.md",
        "Keep {cwd} and {model} and {environment} literal.",
    );
    const prompt = try systemPromptFor(
        arena,
        memfs.fs(),
        fake.clock(),
        "/literal/project",
        null,
        "provider/real-model",
    );
    try std.testing.expect(contains(
        prompt,
        "Project instructions (/literal/project/AGENTS.md):\nKeep {cwd} and {model} and {environment} literal.",
    ));
    try std.testing.expect(contains(prompt, "- Working directory: /literal/project"));
    try std.testing.expect(contains(prompt, "- Model: provider/real-model"));
    try std.testing.expect(!contains(prompt, "Working directory: {cwd}"));
    try std.testing.expect(!contains(prompt, "Model: {model}"));
}

test "instructions append prompt hints in order after instructions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memfs = test_support.MemFs.init(arena);
    defer memfs.deinit();
    var fake = test_support.FakeClock.init(0);

    try memfs.makeDirAll("/hints/project");
    try memfs.writeText("/hints/project/AGENTS.md", "PROJECT_RULES");
    const hints = [_][]const u8{ "HINT_ONE", "HINT_TWO" };
    const prompt = try systemPromptForWithHints(
        arena,
        memfs.fs(),
        fake.clock(),
        "/hints/project",
        null,
        "provider/model",
        &hints,
    );
    const rules_pos = std.mem.indexOf(u8, prompt, "PROJECT_RULES") orelse return error.TestUnexpectedResult;
    const hint_one_pos = std.mem.indexOf(u8, prompt, "HINT_ONE") orelse return error.TestUnexpectedResult;
    const hint_two_pos = std.mem.indexOf(u8, prompt, "HINT_TWO") orelse return error.TestUnexpectedResult;
    try std.testing.expect(rules_pos < hint_one_pos and hint_one_pos < hint_two_pos);
    try std.testing.expect(std.mem.endsWith(u8, prompt, "\n\nHINT_ONE\n\nHINT_TWO"));
}
