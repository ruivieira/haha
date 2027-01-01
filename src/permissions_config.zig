//! Parsing, canonical formatting and persistence for `<config-dir>/permissions.toml`.
//!
//! Formatting/comments are not preserved when saving always-allow rules: the
//! whole file is rewritten in canonical form.

const std = @import("std");
const permissions = @import("permissions.zig");
const test_support = @import("test_support.zig");
const toml = @import("toml.zig");

const Config = permissions.Config;
const Rule = permissions.Rule;
const Effect = permissions.Effect;
const DefaultEffect = permissions.DefaultEffect;
const ToolDefault = permissions.ToolDefault;

pub const ParseResult = union(enum) {
    ok: Config,
    err: []const u8,
};

pub const SaveResult = union(enum) {
    ok,
    err: []const u8,
};

fn isValidToolName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (std.mem.eql(u8, name, "*")) return true;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

fn parseEffect(text: []const u8) ?Effect {
    if (std.mem.eql(u8, text, "allow")) return .allow;
    if (std.mem.eql(u8, text, "deny")) return .deny;
    return null;
}

fn parseDefaultEffect(text: []const u8) ?DefaultEffect {
    if (std.mem.eql(u8, text, "allow")) return .allow;
    if (std.mem.eql(u8, text, "deny")) return .deny;
    if (std.mem.eql(u8, text, "prompt")) return .prompt;
    return null;
}

fn addFault(allocator: std.mem.Allocator, faults: *std.ArrayList([]const u8), comptime fmt: []const u8, args: anytype) !void {
    const message = try std.fmt.allocPrint(allocator, fmt, args);
    try faults.append(allocator, message);
}

pub fn parse(allocator: std.mem.Allocator, text: []const u8) ParseResult {
    const doc = switch (toml.parse(allocator, text)) {
        .ok => |v| v,
        .err => |e| {
            const msg = std.fmt.allocPrint(allocator, "invalid permissions.toml: {s}", .{e}) catch
                return .{ .err = "out of memory" };
            return .{ .err = msg };
        },
    };
    const entries = switch (doc) {
        .table => |entries| entries,
        else => return .{ .err = "invalid permissions.toml: root is not a table" },
    };

    var default_effect: DefaultEffect = .prompt;
    var always_yolo = false;
    var tool_defaults: std.ArrayList(ToolDefault) = .empty;
    var rules: std.ArrayList(Rule) = .empty;
    var faults: std.ArrayList([]const u8) = .empty;

    for (entries) |entry| {
        if (std.mem.eql(u8, entry.key, "default")) {
            switch (entry.value) {
                .string => |s| {
                    if (parseDefaultEffect(s)) |effect| {
                        default_effect = effect;
                    } else {
                        addFault(allocator, &faults, "default must be one of allow, deny, prompt", .{}) catch
                            return .{ .err = "out of memory" };
                    }
                },
                else => addFault(allocator, &faults, "default must be one of allow, deny, prompt", .{}) catch
                    return .{ .err = "out of memory" },
            }
            continue;
        }
        if (std.mem.eql(u8, entry.key, "always_yolo")) {
            switch (entry.value) {
                .boolean => |b| always_yolo = b,
                else => addFault(allocator, &faults, "always_yolo must be a boolean", .{}) catch
                    return .{ .err = "out of memory" },
            }
            continue;
        }

        const section = switch (entry.value) {
            .table => |section_entries| section_entries,
            else => {
                addFault(allocator, &faults, "unknown key '{s}': expected a tool table", .{entry.key}) catch
                    return .{ .err = "out of memory" };
                continue;
            },
        };
        if (!isValidToolName(entry.key)) {
            addFault(allocator, &faults, "invalid tool name '{s}'", .{entry.key}) catch
                return .{ .err = "out of memory" };
            continue;
        }

        var allows: std.ArrayList(Rule) = .empty;
        var denies: std.ArrayList(Rule) = .empty;
        var section_default: ?DefaultEffect = null;
        var doubtful = false;

        for (section) |sec_entry| {
            if (std.mem.eql(u8, sec_entry.key, "default")) {
                switch (sec_entry.value) {
                    .string => |s| {
                        if (parseDefaultEffect(s)) |effect| {
                            section_default = effect;
                        } else {
                            doubtful = true;
                            addFault(allocator, &faults, "[{s}] default must be one of allow, deny, prompt", .{entry.key}) catch
                                return .{ .err = "out of memory" };
                        }
                    },
                    else => {
                        doubtful = true;
                        addFault(allocator, &faults, "[{s}] default must be one of allow, deny, prompt", .{entry.key}) catch
                            return .{ .err = "out of memory" };
                    },
                }
                continue;
            }
            if (std.mem.eql(u8, sec_entry.key, "allow") or std.mem.eql(u8, sec_entry.key, "deny")) {
                const effect: Effect = if (std.mem.eql(u8, sec_entry.key, "allow")) .allow else .deny;
                const dest = if (effect == .allow) &allows else &denies;
                switch (sec_entry.value) {
                    .boolean => |b| {
                        if (b) {
                            dest.append(allocator, .{ .tool = entry.key, .scope = null, .effect = effect }) catch
                                return .{ .err = "out of memory" };
                        }
                    },
                    .string => |s| {
                        dest.append(allocator, .{ .tool = entry.key, .scope = s, .effect = effect }) catch
                            return .{ .err = "out of memory" };
                    },
                    .array => |items| {
                        for (items) |item| {
                            switch (item) {
                                .string => |s| {
                                    dest.append(allocator, .{ .tool = entry.key, .scope = s, .effect = effect }) catch
                                        return .{ .err = "out of memory" };
                                },
                                else => {
                                    doubtful = true;
                                    addFault(allocator, &faults, "[{s}] {s} array must contain strings only", .{ entry.key, sec_entry.key }) catch
                                        return .{ .err = "out of memory" };
                                },
                            }
                        }
                    },
                    else => {
                        doubtful = true;
                        addFault(allocator, &faults, "[{s}] {s} must be a boolean, string or array of strings", .{ entry.key, sec_entry.key }) catch
                            return .{ .err = "out of memory" };
                    },
                }
                continue;
            }
            doubtful = true;
            addFault(allocator, &faults, "unknown key '{s}' in [{s}]", .{ sec_entry.key, entry.key }) catch
                return .{ .err = "out of memory" };
        }

        if (doubtful) {
            // A section with a bad value is in doubt: drop its allows and an
            // allow default, keep its denies (fail closed).
            if (section_default) |effect| {
                if (effect == .allow) section_default = null;
            }
        } else {
            rules.appendSlice(allocator, allows.items) catch return .{ .err = "out of memory" };
        }
        rules.appendSlice(allocator, denies.items) catch return .{ .err = "out of memory" };
        if (section_default) |effect| {
            tool_defaults.append(allocator, .{ .tool = entry.key, .effect = effect }) catch
                return .{ .err = "out of memory" };
        }
    }

    const rules_slice = rules.toOwnedSlice(allocator) catch return .{ .err = "out of memory" };
    const defaults_slice = tool_defaults.toOwnedSlice(allocator) catch return .{ .err = "out of memory" };
    const faults_slice = faults.toOwnedSlice(allocator) catch return .{ .err = "out of memory" };
    return .{ .ok = .{
        .default = default_effect,
        .always_yolo = always_yolo,
        .tool_defaults = defaults_slice,
        .rules = rules_slice,
        .faults = faults_slice,
    } };
}

pub fn load(allocator: std.mem.Allocator, fs: test_support.Fs, config_dir: []const u8) ParseResult {
    const path = std.fs.path.join(allocator, &.{ config_dir, "permissions.toml" }) catch
        return .{ .err = "out of memory" };
    if (!fs.exists(path)) return .{ .ok = .{} };
    switch (fs.readText(allocator, path)) {
        .ok => |bytes| return parse(allocator, bytes),
        .missing => {
            const msg = std.fmt.allocPrint(allocator, "cannot read '{s}': file not found", .{path}) catch
                return .{ .err = "out of memory" };
            return .{ .err = msg };
        },
        .unreadable => {
            const msg = std.fmt.allocPrint(allocator, "cannot read '{s}': unreadable", .{path}) catch
                return .{ .err = "out of memory" };
            return .{ .err = msg };
        },
        .invalid_utf8 => |at| {
            const msg = std.fmt.allocPrint(
                allocator,
                "cannot read '{s}': invalid UTF-8 at byte {d}",
                .{ path, at },
            ) catch return .{ .err = "out of memory" };
            return .{ .err = msg };
        },
    }
}

fn appendQuotedString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '"' => try out.appendSlice(allocator, "\\\""),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0c => try out.appendSlice(allocator, "\\f"),
            else => {
                if (c < 0x20 or c == 0x7f) {
                    var buf: [8]u8 = undefined;
                    const text = try std.fmt.bufPrint(&buf, "\\u{X:0>4}", .{c});
                    try out.appendSlice(allocator, text);
                } else {
                    try out.append(allocator, c);
                }
            },
        }
    }
    try out.append(allocator, '"');
}

fn appendKey(out: *std.ArrayList(u8), allocator: std.mem.Allocator, key: []const u8) !void {
    var bare = key.len > 0;
    for (key) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) {
            bare = false;
            break;
        }
    }
    if (bare) {
        try out.appendSlice(allocator, key);
    } else {
        try appendQuotedString(out, allocator, key);
    }
}

fn appendValueList(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    key: []const u8,
    scopes: []const []const u8,
    blanket: bool,
) !void {
    if (scopes.len == 0 and !blanket) return;
    try out.appendSlice(allocator, key);
    try out.appendSlice(allocator, " = ");
    if (blanket) {
        try out.appendSlice(allocator, "true");
    } else if (scopes.len == 1) {
        try appendQuotedString(out, allocator, scopes[0]);
    } else {
        try out.append(allocator, '[');
        for (scopes, 0..) |scope, i| {
            if (i > 0) try out.appendSlice(allocator, ", ");
            try appendQuotedString(out, allocator, scope);
        }
        try out.append(allocator, ']');
    }
    try out.append(allocator, '\n');
}

pub fn format(allocator: std.mem.Allocator, config: Config) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (config.default != .prompt) {
        try out.appendSlice(allocator, "default = ");
        try appendQuotedString(&out, allocator, @tagName(config.default));
        try out.append(allocator, '\n');
    }
    if (config.always_yolo) {
        try out.appendSlice(allocator, "always_yolo = true\n");
    }

    // Collect distinct tool names.
    var tools: std.ArrayList([]const u8) = .empty;
    defer tools.deinit(allocator);
    for (config.tool_defaults) |td| {
        var exists = false;
        for (tools.items) |tool| {
            if (std.mem.eql(u8, tool, td.tool)) {
                exists = true;
                break;
            }
        }
        if (!exists) try tools.append(allocator, td.tool);
    }
    for (config.rules) |rule| {
        var exists = false;
        for (tools.items) |tool| {
            if (std.mem.eql(u8, tool, rule.tool)) {
                exists = true;
                break;
            }
        }
        if (!exists) try tools.append(allocator, rule.tool);
    }
    std.mem.sort([]const u8, tools.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    for (tools.items) |tool| {
        var section_default: ?DefaultEffect = null;
        for (config.tool_defaults) |td| {
            if (std.mem.eql(u8, td.tool, tool)) section_default = td.effect;
        }
        var allow_scopes: std.ArrayList([]const u8) = .empty;
        defer allow_scopes.deinit(allocator);
        var deny_scopes: std.ArrayList([]const u8) = .empty;
        defer deny_scopes.deinit(allocator);
        var allow_blanket = false;
        var deny_blanket = false;
        for (config.rules) |rule| {
            if (!std.mem.eql(u8, rule.tool, tool)) continue;
            const dest = if (rule.effect == .allow) &allow_scopes else &deny_scopes;
            if (rule.scope) |scope| {
                var seen = false;
                for (dest.items) |existing| {
                    if (std.mem.eql(u8, existing, scope)) {
                        seen = true;
                        break;
                    }
                }
                if (!seen) try dest.append(allocator, scope);
            } else if (rule.effect == .allow) {
                allow_blanket = true;
            } else {
                deny_blanket = true;
            }
        }

        const emit_default = section_default != null and section_default.? != config.default;
        if (!emit_default and allow_scopes.items.len == 0 and deny_scopes.items.len == 0 and !allow_blanket and !deny_blanket) continue;

        if (out.items.len > 0) try out.append(allocator, '\n');
        try out.append(allocator, '[');
        try appendKey(&out, allocator, tool);
        try out.appendSlice(allocator, "]\n");
        if (emit_default) {
            try out.appendSlice(allocator, "default = ");
            try appendQuotedString(&out, allocator, @tagName(section_default.?));
            try out.append(allocator, '\n');
        }
        try appendValueList(&out, allocator, "allow", allow_scopes.items, allow_blanket);
        try appendValueList(&out, allocator, "deny", deny_scopes.items, deny_blanket);
    }

    return out.toOwnedSlice(allocator);
}

fn ruleExists(rules: []const Rule, rule: Rule) bool {
    for (rules) |existing| {
        if (!std.mem.eql(u8, existing.tool, rule.tool)) continue;
        if (existing.effect != rule.effect) continue;
        const same_scope = blk: {
            if (existing.scope == null and rule.scope == null) break :blk true;
            if (existing.scope == null or rule.scope == null) break :blk false;
            break :blk std.mem.eql(u8, existing.scope.?, rule.scope.?);
        };
        if (same_scope) return true;
    }
    return false;
}

pub fn saveAllowRules(
    allocator: std.mem.Allocator,
    io: std.Io,
    config_dir: []const u8,
    base: Config,
    new_rules: []const Rule,
) SaveResult {
    if (base.faults.len > 0) {
        return .{ .err = "permissions.toml has configuration errors; fix the faults before saving allow rules" };
    }
    var merged: std.ArrayList(Rule) = .empty;
    defer merged.deinit(allocator);
    merged.appendSlice(allocator, base.rules) catch return .{ .err = "out of memory" };
    for (new_rules) |rule| {
        if (ruleExists(merged.items, rule)) continue;
        merged.append(allocator, rule) catch return .{ .err = "out of memory" };
    }
    const updated = Config{
        .default = base.default,
        .always_yolo = base.always_yolo,
        .tool_defaults = base.tool_defaults,
        .rules = merged.items,
        .faults = &.{},
    };
    const text = format(allocator, updated) catch return .{ .err = "failed to format permissions.toml: out of memory" };
    defer allocator.free(text);

    std.Io.Dir.cwd().createDirPath(io, config_dir) catch |err| {
        const msg = std.fmt.allocPrint(allocator, "cannot create config directory '{s}': {s}", .{ config_dir, @errorName(err) }) catch
            return .{ .err = "failed to save permissions.toml" };
        return .{ .err = msg };
    };
    const path = std.fs.path.join(allocator, &.{ config_dir, "permissions.toml" }) catch
        return .{ .err = "out of memory" };
    defer allocator.free(path);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text }) catch |err| {
        const msg = std.fmt.allocPrint(allocator, "cannot write '{s}': {s}", .{ path, @errorName(err) }) catch
            return .{ .err = "failed to save permissions.toml" };
        return .{ .err = msg };
    };
    return .ok;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "permissions config parses defaults, tools, bools, arrays and wildcard" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const text =
        \\default = "deny"
        \\always_yolo = true
        \\
        \\[bash]
        \\default = "prompt"
        \\allow = ["git *", "ls"]
        \\deny = "rm -rf *"
        \\
        \\[skill]
        \\allow = true
        \\
        \\["*"]
        \\deny = ["curl *"]
    ;
    const cfg = switch (parse(a, text)) {
        .ok => |c| c,
        .err => |e| {
            std.debug.print("unexpected parse error: {s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(DefaultEffect.deny, cfg.default);
    try std.testing.expect(cfg.always_yolo);
    try std.testing.expectEqual(@as(usize, 0), cfg.faults.len);
    try std.testing.expectEqual(@as(usize, 1), cfg.tool_defaults.len);
    try std.testing.expectEqualStrings("bash", cfg.tool_defaults[0].tool);
    try std.testing.expectEqual(DefaultEffect.prompt, cfg.tool_defaults[0].effect);
    try std.testing.expectEqual(@as(usize, 5), cfg.rules.len);
    try std.testing.expectEqualStrings("bash", cfg.rules[0].tool);
    try std.testing.expectEqualStrings("git *", cfg.rules[0].scope.?);
    try std.testing.expectEqual(Effect.allow, cfg.rules[0].effect);
    try std.testing.expectEqualStrings("rm -rf *", cfg.rules[2].scope.?);
    try std.testing.expectEqual(Effect.deny, cfg.rules[2].effect);
    try std.testing.expect(cfg.rules[3].scope == null);
    try std.testing.expectEqualStrings("*", cfg.rules[4].tool);
}

test "permissions config faults drop allows but keep denies" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const text =
        \\default = "bogus"
        \\unknown = 1
        \\[bash]
        \\default = "allow"
        \\allow = ["git *"]
        \\deny = ["rm *"]
        \\bogus_key = true
        \\["bad name!"]
        \\allow = true
    ;
    const cfg = switch (parse(a, text)) {
        .ok => |c| c,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(DefaultEffect.prompt, cfg.default);
    try std.testing.expect(cfg.faults.len >= 4);
    // bash section in doubt: allow dropped, deny kept, allow default dropped.
    try std.testing.expectEqual(@as(usize, 1), cfg.rules.len);
    try std.testing.expectEqual(Effect.deny, cfg.rules[0].effect);
    try std.testing.expectEqualStrings("rm *", cfg.rules[0].scope.?);
    try std.testing.expectEqual(@as(usize, 0), cfg.tool_defaults.len);
}

test "permissions config syntax error is fatal" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    switch (parse(a, "default = [\n")) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expect(std.mem.indexOf(u8, e, "invalid permissions.toml") != null),
    }
}

test "permissions config format round-trips" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = Config{
        .default = .allow,
        .always_yolo = true,
        .tool_defaults = &.{.{ .tool = "bash", .effect = .prompt }},
        .rules = &.{
            .{ .tool = "bash", .scope = "git *", .effect = .allow },
            .{ .tool = "bash", .scope = "ls", .effect = .allow },
            .{ .tool = "bash", .scope = "rm *", .effect = .deny },
            .{ .tool = "*", .scope = null, .effect = .allow },
        },
    };
    const text = try format(a, cfg);
    try std.testing.expect(std.mem.indexOf(u8, text, "default = \"allow\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[\"*\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "allow = true") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[bash]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "default = \"prompt\"") != null);

    const parsed = switch (parse(a, text)) {
        .ok => |c| c,
        .err => |e| {
            std.debug.print("round-trip parse failed: {s}\n{s}\n", .{ e, text });
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(cfg.default, parsed.default);
    try std.testing.expectEqual(cfg.always_yolo, parsed.always_yolo);
    try std.testing.expectEqual(@as(usize, 1), parsed.tool_defaults.len);
    try std.testing.expectEqual(DefaultEffect.prompt, parsed.tool_defaults[0].effect);
    try std.testing.expectEqual(@as(usize, 4), parsed.rules.len);
}

test "permissions config load returns defaults when missing" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var memfs = test_support.MemFs.init(allocator);
    defer memfs.deinit();
    const cfg = switch (load(a, memfs.fs(), "/home/rui/.config/haha")) {
        .ok => |c| c,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(DefaultEffect.prompt, cfg.default);
    try std.testing.expectEqual(@as(usize, 0), cfg.rules.len);

    try memfs.writeText("/home/rui/.config/haha/permissions.toml", "default = \"deny\"\n");
    const loaded = switch (load(a, memfs.fs(), "/home/rui/.config/haha")) {
        .ok => |c| c,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(DefaultEffect.deny, loaded.default);
}

test "permissions config saveAllowRules writes, merges and refuses faults" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);

    const base = Config{
        .default = .prompt,
        .rules = &.{.{ .tool = "bash", .scope = "ls", .effect = .allow }},
    };
    const new_rules = [_]Rule{
        .{ .tool = "bash", .scope = "git *", .effect = .allow },
        .{ .tool = "bash", .scope = "ls", .effect = .allow },
    };
    switch (saveAllowRules(a, std.testing.io, dir_path, base, &new_rules)) {
        .ok => {},
        .err => |e| {
            std.debug.print("save failed: {s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    }
    const text = try tmp.dir.readFileAlloc(std.testing.io, "permissions.toml", a, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, text, "\"git *\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"ls\"") != null);
    // Duplicate not written twice.
    const first = std.mem.indexOf(u8, text, "\"ls\"").?;
    try std.testing.expect(std.mem.indexOfPos(u8, text, first + 1, "\"ls\"") == null);

    const faulted = Config{ .faults = &.{"bad"} };
    switch (saveAllowRules(a, std.testing.io, dir_path, faulted, &new_rules)) {
        .err => |e| try std.testing.expect(std.mem.indexOf(u8, e, "fix") != null),
        .ok => return error.TestUnexpectedResult,
    }
}
