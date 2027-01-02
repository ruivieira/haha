//! Permission model and policy engine. Rules live in the global
//! `permissions.toml`; calls are matched by tool name and, for scoped tools
//! such as bash, by shell-aware command segments.

const std = @import("std");
const permissions_config = @import("permissions_config.zig");
const plan = @import("plan.zig");

pub const Effect = enum { allow, deny };
pub const DefaultEffect = enum { allow, deny, prompt };

pub const Rule = struct {
    tool: []const u8,
    scope: ?[]const u8 = null,
    effect: Effect,
};

pub const ToolDefault = struct {
    tool: []const u8,
    effect: DefaultEffect,
};

pub const Config = struct {
    default: DefaultEffect = .prompt,
    always_yolo: bool = false,
    tool_defaults: []const ToolDefault = &.{},
    rules: []const Rule = &.{},
    faults: []const []const u8 = &.{},
};

pub const CallScopes = struct {
    scopes: []const []const u8 = &.{},
    deny_scopes: []const []const u8 = &.{},
    force_prompt: bool = false,
};

pub const Prompt = struct {
    tool: []const u8,
    scopes: []const []const u8,
};

pub const Check = union(enum) {
    allowed,
    denied: []const u8,
    needs_prompt: Prompt,
};

pub const Answer = enum { allow_once, allow_session, allow_always, deny };

pub const SaveOutcome = union(enum) {
    saved,
    session_only: []const u8,
};

pub const DENIAL_GUIDANCE = "Do not retry. Try a different approach or ask the user for guidance.";
pub const USER_REJECTED_REASON = "rejected by the user";
pub const UNATTENDED_REASON = "no one can answer a permission prompt in this session, so this call needs an allow rule";

pub const ORIGIN_SESSION = "session rules";
pub const ORIGIN_CONFIG = "the permissions config";
pub const ORIGIN_BUILTIN = "the built-in defaults";

const builtin_rules = [_]Rule{
    .{ .tool = "skill", .scope = null, .effect = .allow },
    .{ .tool = "todo_write", .scope = null, .effect = .allow },
    .{ .tool = "plan_write", .scope = null, .effect = .allow },
    .{ .tool = "task_message", .scope = null, .effect = .allow },
    .{ .tool = "task_stop", .scope = null, .effect = .allow },
};

const shell_keywords = [_][]const u8{
    "if", "then", "elif", "else", "fi",     "for",      "while", "until",
    "do", "done", "case", "esac", "select", "function", "time",
};

pub fn isShellKeyword(word: []const u8) bool {
    for (shell_keywords) |keyword| {
        if (std.mem.eql(u8, word, keyword)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Scope matching
// ---------------------------------------------------------------------------

pub fn isUniversalScope(pattern: []const u8) bool {
    if (std.mem.endsWith(u8, pattern, "/**")) {
        const prefix = pattern[0 .. pattern.len - 3];
        return prefix.len == 0 or std.mem.eql(u8, prefix, "/");
    }
    var stem_len = pattern.len;
    while (stem_len > 0 and pattern[stem_len - 1] == '*') : (stem_len -= 1) {}
    if (stem_len == pattern.len) return false;
    return stem_len == 0 or (stem_len == 1 and pattern[0] == '/');
}

pub fn scopeMatches(pattern: []const u8, value: []const u8) bool {
    if (isUniversalScope(pattern)) return true;
    if (std.mem.endsWith(u8, pattern, "/**")) {
        const prefix = pattern[0 .. pattern.len - 3];
        return std.mem.startsWith(u8, value, prefix);
    }
    if (std.mem.endsWith(u8, pattern, " *")) {
        const prefix = pattern[0 .. pattern.len - 2];
        if (std.mem.eql(u8, value, prefix)) return true;
        if (value.len > prefix.len and std.mem.startsWith(u8, value, prefix) and value[prefix.len] == ' ') return true;
        return false;
    }
    if (std.mem.endsWith(u8, pattern, "*")) {
        const prefix = pattern[0 .. pattern.len - 1];
        return std.mem.startsWith(u8, value, prefix);
    }
    return std.mem.eql(u8, pattern, value);
}

// ---------------------------------------------------------------------------
// Bash command splitting
// ---------------------------------------------------------------------------

fn appendSegment(allocator: std.mem.Allocator, segments: *std.ArrayList([]const u8), raw: []const u8) !void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return;
    // Check if an identical segment is already present.
    for (segments.items) |existing| {
        if (std.mem.eql(u8, existing, trimmed)) return;
    }
    try segments.append(allocator, try allocator.dupe(u8, trimmed));
}

fn firstToken(segment: []const u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, segment, " \t\r\n");
    return it.next() orelse segment;
}

fn isComplexShell(command: []const u8, segments: []const []const u8) bool {
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < command.len) {
        const c = command[i];
        if (in_single) {
            if (c == '\'') in_single = false;
            i += 1;
            continue;
        }
        if (in_double) {
            if (c == '\\' and i + 1 < command.len) {
                i += 2;
                continue;
            }
            if (c == '"') {
                in_double = false;
                i += 1;
                continue;
            }
            if (c == '$' and i + 1 < command.len and command[i + 1] == '(') return true;
            if (c == '`') return true;
            i += 1;
            continue;
        }
        switch (c) {
            '\'' => in_single = true,
            '"' => in_double = true,
            '\\' => {
                if (i + 1 < command.len) i += 1;
            },
            '`' => return true,
            '$' => {
                if (i + 1 < command.len and command[i + 1] == '(') return true;
            },
            '<' => {
                if (i + 1 < command.len and (command[i + 1] == '(' or command[i + 1] == '<')) return true;
            },
            '>' => {
                if (i + 1 < command.len and command[i + 1] == '(') return true;
            },
            '(' => return true,
            else => {},
        }
        i += 1;
    }
    if (in_single or in_double) return true;
    for (segments) |segment| {
        if (isShellKeyword(firstToken(segment))) return true;
    }
    return false;
}

fn splitSegments(allocator: std.mem.Allocator, text: []const u8, segments: *std.ArrayList([]const u8)) !void {
    var in_single = false;
    var in_double = false;
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (in_single) {
            if (c == '\'') in_single = false;
            i += 1;
            continue;
        }
        if (in_double) {
            if (c == '\\' and i + 1 < text.len) {
                i += 2;
                continue;
            }
            if (c == '"') in_double = false;
            i += 1;
            continue;
        }
        switch (c) {
            '\'' => {
                in_single = true;
                i += 1;
            },
            '"' => {
                in_double = true;
                i += 1;
            },
            '\\' => {
                i += @min(@as(usize, 2), text.len - i);
            },
            ';', '\n', '|', '&' => {
                try appendSegment(allocator, segments, text[start..i]);
                if ((c == '|' or c == '&') and i + 1 < text.len and text[i + 1] == c) i += 1;
                i += 1;
                start = i;
            },
            else => i += 1,
        }
    }
    try appendSegment(allocator, segments, text[start..]);
}

fn matchingParen(text: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var in_single = false;
    var in_double = false;
    var i = open;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_single) {
            if (c == '\'') in_single = false;
            continue;
        }
        if (in_double) {
            if (c == '\\' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (c == '"') in_double = false;
            continue;
        }
        switch (c) {
            '\'' => in_single = true,
            '"' => in_double = true,
            '\\' => {
                if (i + 1 < text.len) i += 1;
            },
            '(' => depth += 1,
            ')' => {
                if (depth == 0) return null;
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

fn collectNestedSegments(allocator: std.mem.Allocator, text: []const u8, segments: *std.ArrayList([]const u8)) !void {
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (in_single) {
            if (c == '\'') in_single = false;
            i += 1;
            continue;
        }
        if (in_double) {
            if (c == '\\' and i + 1 < text.len) {
                i += 2;
                continue;
            }
            if (c == '"') {
                in_double = false;
                i += 1;
                continue;
            }
            if (c == '`') {
                if (std.mem.indexOfScalarPos(u8, text, i + 1, '`')) |close| {
                    const inner = text[i + 1 .. close];
                    try splitSegments(allocator, inner, segments);
                    try collectNestedSegments(allocator, inner, segments);
                    i = close + 1;
                } else {
                    i += 1;
                }
                continue;
            }
            if (c == '$' and i + 1 < text.len and text[i + 1] == '(') {
                if (matchingParen(text, i + 1)) |close| {
                    const inner = text[i + 2 .. close];
                    try splitSegments(allocator, inner, segments);
                    try collectNestedSegments(allocator, inner, segments);
                    i = close + 1;
                } else {
                    i += 1;
                }
                continue;
            }
            i += 1;
            continue;
        }
        switch (c) {
            '\'' => {
                in_single = true;
                i += 1;
            },
            '"' => {
                in_double = true;
                i += 1;
            },
            '\\' => {
                i += @min(@as(usize, 2), text.len - i);
            },
            '`' => {
                if (std.mem.indexOfScalarPos(u8, text, i + 1, '`')) |close| {
                    const inner = text[i + 1 .. close];
                    try splitSegments(allocator, inner, segments);
                    try collectNestedSegments(allocator, inner, segments);
                    i = close + 1;
                } else {
                    i += 1;
                }
            },
            '$', '<', '>' => {
                if (i + 1 < text.len and text[i + 1] == '(') {
                    if (matchingParen(text, i + 1)) |close| {
                        const inner = text[i + 2 .. close];
                        try splitSegments(allocator, inner, segments);
                        try collectNestedSegments(allocator, inner, segments);
                        i = close + 1;
                    } else {
                        i += 1;
                    }
                } else {
                    i += 1;
                }
            },
            '(' => {
                if (matchingParen(text, i)) |close| {
                    const inner = text[i + 1 .. close];
                    try splitSegments(allocator, inner, segments);
                    try collectNestedSegments(allocator, inner, segments);
                    i = close + 1;
                } else {
                    i += 1;
                }
            },
            else => i += 1,
        }
    }
}

pub fn bashScopes(allocator: std.mem.Allocator, command: []const u8) !CallScopes {
    var segments: std.ArrayList([]const u8) = .empty;
    errdefer segments.deinit(allocator);

    try splitSegments(allocator, command, &segments);

    if (isComplexShell(command, segments.items)) {
        // Deny rules still need to see commands nested inside loops, command
        // substitutions and subshells, and after leading `do`/`then`/`else`.
        const top_level_count = segments.items.len;
        var idx: usize = 0;
        while (idx < top_level_count) : (idx += 1) {
            const segment = segments.items[idx];
            const token = firstToken(segment);
            const strip = std.mem.eql(u8, token, "do") or std.mem.eql(u8, token, "then") or
                std.mem.eql(u8, token, "else") or std.mem.eql(u8, token, "elif");
            if (strip and segment.len > token.len) {
                try appendSegment(allocator, &segments, segment[token.len..]);
            }
        }
        try collectNestedSegments(allocator, command, &segments);
        const whole = try allocator.alloc([]const u8, 1);
        whole[0] = try allocator.dupe(u8, std.mem.trim(u8, command, " \t\r\n"));
        return .{
            .scopes = whole,
            .force_prompt = true,
            .deny_scopes = try segments.toOwnedSlice(allocator),
        };
    }
    return .{
        .scopes = try segments.toOwnedSlice(allocator),
        .force_prompt = false,
        .deny_scopes = &.{},
    };
}

pub fn generalizeBashSegment(allocator: std.mem.Allocator, segment: []const u8) ![]const u8 {
    const token = firstToken(segment);
    var command_word = token.len > 0;
    if (command_word) {
        for (token) |c| {
            const ok = std.ascii.isAlphanumeric(c) or switch (c) {
                '_', '.', ':', '/', '@', '+', '-' => true,
                else => false,
            };
            if (!ok) {
                command_word = false;
                break;
            }
        }
        if (isShellKeyword(token)) command_word = false;
    }
    if (command_word) return std.fmt.allocPrint(allocator, "{s} *", .{token});
    return allocator.dupe(u8, segment);
}

pub fn generalizeScopes(
    allocator: std.mem.Allocator,
    tool: []const u8,
    scopes: []const []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    const is_bash = std.mem.eql(u8, tool, "bash");
    for (scopes) |scope| {
        const generalized = if (is_bash)
            try generalizeBashSegment(allocator, scope)
        else
            try allocator.dupe(u8, scope);
        var seen = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, generalized)) {
                seen = true;
                break;
            }
        }
        if (seen) {
            allocator.free(generalized);
        } else {
            try out.append(allocator, generalized);
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn normalizeCallScopes(
    allocator: std.mem.Allocator,
    tool: []const u8,
    raw_scopes: []const []const u8,
) !CallScopes {
    if (std.mem.eql(u8, tool, "bash") and raw_scopes.len == 1) {
        return bashScopes(allocator, raw_scopes[0]);
    }
    if (raw_scopes.len == 0) return .{};
    return .{ .scopes = try allocator.dupe([]const u8, raw_scopes) };
}

// ---------------------------------------------------------------------------
// Policy manager
// ---------------------------------------------------------------------------

const Origin = enum { session, config, builtin };

fn originName(origin: Origin) []const u8 {
    return switch (origin) {
        .session => ORIGIN_SESSION,
        .config => ORIGIN_CONFIG,
        .builtin => ORIGIN_BUILTIN,
    };
}

fn toolMatches(pattern: []const u8, tool: []const u8) bool {
    return std.mem.eql(u8, pattern, "*") or std.mem.eql(u8, pattern, tool);
}

fn ruleMatchesScope(rule: Rule, scope: ?[]const u8, deny_scan: bool) bool {
    const pattern = rule.scope orelse return true;
    if (scope) |value| return scopeMatches(pattern, value);
    return deny_scan and isUniversalScope(pattern);
}

pub const Manager = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    default: DefaultEffect = .prompt,
    always_yolo: bool = false,
    tool_defaults: []const ToolDefault = &.{},
    config_rules: std.ArrayList(Rule) = .empty,
    config_faults: []const []const u8 = &.{},
    session_mutex: std.Io.Mutex = .init,
    session_rules: std.ArrayList(Rule) = .empty,
    cwd: []const u8 = ".",
    config_dir: ?[]const u8 = null,
    yolo: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        config: Config,
        cwd: []const u8,
        config_dir: ?[]const u8,
        seed_yolo: bool,
    ) !Manager {
        var manager = Manager{
            .allocator = allocator,
            .io = io,
            .default = config.default,
            .always_yolo = config.always_yolo,
            .tool_defaults = config.tool_defaults,
            .config_faults = config.faults,
            .cwd = cwd,
            .config_dir = config_dir,
        };
        manager.yolo = std.atomic.Value(bool).init(seed_yolo or config.always_yolo);
        try manager.config_rules.appendSlice(allocator, config.rules);
        return manager;
    }

    pub fn deinit(self: *Manager) void {
        self.config_rules.deinit(self.allocator);
        self.config_rules = .empty;
        self.session_rules.deinit(self.allocator);
        self.session_rules = .empty;
    }

    pub fn faults(self: *const Manager) []const []const u8 {
        return self.config_faults;
    }

    fn toolDefaultFor(self: *const Manager, tool: []const u8) ?DefaultEffect {
        for (self.tool_defaults) |entry| {
            if (std.mem.eql(u8, entry.tool, tool)) return entry.effect;
        }
        return null;
    }

    fn denyReason(self: *const Manager, rule: Rule, origin: Origin) ![]const u8 {
        if (rule.scope) |scope| {
            return std.fmt.allocPrint(
                self.allocator,
                "deny rule `{s}` for `{s}` in {s}",
                .{ scope, rule.tool, originName(origin) },
            );
        }
        return std.fmt.allocPrint(
            self.allocator,
            "blanket deny rule for `{s}` in {s}",
            .{ rule.tool, originName(origin) },
        );
    }

    pub fn check(self: *Manager, tool: []const u8, call_scopes: CallScopes) Check {
        return self.checkWithPlan(tool, call_scopes, null, true);
    }

    /// Plan-aware permission check. User tools (builtin == false) are opaque
    /// in plan mode: only an exact tool-name allow rule covers them, while
    /// wildcard allows, default allow and yolo still prompt.
    pub fn checkWithPlan(
        self: *Manager,
        tool: []const u8,
        call_scopes: CallScopes,
        plan_path: ?[]const u8,
        builtin: bool,
    ) Check {
        return self.checkInner(tool, call_scopes, plan_path, builtin) catch |err| switch (err) {
            error.OutOfMemory => .{ .denied = "out of memory while checking permissions" },
        };
    }

    fn checkInner(
        self: *Manager,
        tool: []const u8,
        call_scopes: CallScopes,
        plan_path: ?[]const u8,
        builtin: bool,
    ) !Check {
        self.session_mutex.lockUncancelable(self.io);
        defer self.session_mutex.unlock(self.io);

        const session = self.session_rules.items;
        const whole_tool = call_scopes.scopes.len == 0;
        const plan_mode = plan_path != null;
        const opaque_in_plan = plan_mode and !builtin;

        var pending: std.ArrayList([]const u8) = .empty;
        defer pending.deinit(self.allocator);
        var pending_whole = false;

        const total_iterations = call_scopes.deny_scopes.len +
            if (call_scopes.scopes.len == 0) @as(usize, 1) else call_scopes.scopes.len;
        var iteration: usize = 0;
        while (iteration < total_iterations) : (iteration += 1) {
            const deny_only = iteration < call_scopes.deny_scopes.len;
            var scope: ?[]const u8 = null;
            if (deny_only) {
                scope = call_scopes.deny_scopes[iteration];
            } else if (!whole_tool) {
                scope = call_scopes.scopes[iteration - call_scopes.deny_scopes.len];
            }

            var has_allow = false;
            // Scan session, config, then builtin in origin order.
            const origins = [_]Origin{ .session, .config, .builtin };
            for (origins) |origin| {
                const rules: []const Rule = switch (origin) {
                    .session => session,
                    .config => self.config_rules.items,
                    .builtin => &builtin_rules,
                };
                for (rules) |rule| {
                    if (!toolMatches(rule.tool, tool)) continue;
                    if (!ruleMatchesScope(rule, scope, deny_only or rule.effect == .deny)) continue;
                    switch (rule.effect) {
                        .deny => return .{ .denied = try self.denyReason(rule, origin) },
                        .allow => {
                            const exact_tool_rule = std.mem.eql(u8, rule.tool, tool);
                            if (!deny_only and !call_scopes.force_prompt and (!opaque_in_plan or exact_tool_rule)) {
                                has_allow = true;
                            }
                        },
                    }
                }
            }

            if (!deny_only and !has_allow and !call_scopes.force_prompt) {
                if (scope) |value| {
                    try pending.append(self.allocator, try self.allocator.dupe(u8, value));
                } else {
                    pending_whole = true;
                }
            }
        }

        if (!opaque_in_plan and self.isYolo()) return .allowed;

        var needs_prompt = pending_whole;
        if (call_scopes.force_prompt) {
            pending.clearRetainingCapacity();
            if (call_scopes.scopes.len == 0) {
                needs_prompt = true;
            } else {
                for (call_scopes.scopes) |scope| {
                    try pending.append(self.allocator, try self.allocator.dupe(u8, scope));
                }
                needs_prompt = true;
            }
        } else if (pending.items.len > 0) {
            needs_prompt = true;
        }
        if (!needs_prompt) return .allowed;

        if (plan_mode and builtin and !call_scopes.force_prompt) {
            if (std.mem.eql(u8, tool, "plan_write")) return .allowed;
            if (!std.mem.eql(u8, tool, "bash") and call_scopes.scopes.len > 0) {
                var all_match = true;
                for (call_scopes.scopes) |scope| {
                    if (!plan.samePlanPath(self.allocator, self.io, self.cwd, scope, plan_path.?)) {
                        all_match = false;
                        break;
                    }
                }
                if (all_match) return .allowed;
            }
        }

        if (opaque_in_plan) {
            return .{ .needs_prompt = .{
                .tool = try self.allocator.dupe(u8, tool),
                .scopes = try pending.toOwnedSlice(self.allocator),
            } };
        }

        const tool_default = self.toolDefaultFor(tool);
        const effect = tool_default orelse self.default;
        switch (effect) {
            .deny => {
                if (tool_default != null) {
                    return .{ .denied = try std.fmt.allocPrint(
                        self.allocator,
                        "deny default for `{s}`",
                        .{tool},
                    ) };
                }
                return .{ .denied = try self.allocator.dupe(u8, "deny default from permissions config") };
            },
            .allow => {
                if (!call_scopes.force_prompt) return .allowed;
                return .{ .needs_prompt = .{
                    .tool = try self.allocator.dupe(u8, tool),
                    .scopes = try pending.toOwnedSlice(self.allocator),
                } };
            },
            .prompt => return .{ .needs_prompt = .{
                .tool = try self.allocator.dupe(u8, tool),
                .scopes = try pending.toOwnedSlice(self.allocator),
            } },
        }
    }

    fn ruleExists(rules: []const Rule, rule: Rule) bool {
        for (rules) |existing| {
            if (std.mem.eql(u8, existing.tool, rule.tool) and
                existing.effect == rule.effect and
                optEql(existing.scope, rule.scope)) return true;
        }
        return false;
    }

    fn optEql(a: ?[]const u8, b: ?[]const u8) bool {
        if (a == null and b == null) return true;
        if (a == null or b == null) return false;
        return std.mem.eql(u8, a.?, b.?);
    }

    pub fn addSessionRule(self: *Manager, rule: Rule) void {
        self.session_mutex.lockUncancelable(self.io);
        defer self.session_mutex.unlock(self.io);
        self.addSessionRuleLocked(rule);
    }

    fn addSessionRuleLocked(self: *Manager, rule: Rule) void {
        if (ruleExists(self.session_rules.items, rule)) return;
        const stored = Rule{
            .tool = self.allocator.dupe(u8, rule.tool) catch return,
            .scope = if (rule.scope) |scope| self.allocator.dupe(u8, scope) catch return else null,
            .effect = rule.effect,
        };
        self.session_rules.append(self.allocator, stored) catch return;
    }

    pub fn sessionRulesSnapshot(self: *Manager, allocator: std.mem.Allocator) ![]Rule {
        self.session_mutex.lockUncancelable(self.io);
        defer self.session_mutex.unlock(self.io);
        return self.sessionRulesSnapshotLocked(allocator);
    }

    fn sessionRulesSnapshotLocked(self: *Manager, allocator: std.mem.Allocator) ![]Rule {
        const out = try allocator.alloc(Rule, self.session_rules.items.len);
        for (self.session_rules.items, 0..) |rule, i| {
            out[i] = .{
                .tool = try allocator.dupe(u8, rule.tool),
                .scope = if (rule.scope) |scope| try allocator.dupe(u8, scope) else null,
                .effect = rule.effect,
            };
        }
        return out;
    }

    pub fn rulesSnapshot(self: *Manager, allocator: std.mem.Allocator) ![]Rule {
        const session = try self.sessionRulesSnapshot(allocator);
        defer allocator.free(session);
        var out: std.ArrayList(Rule) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, session);
        try out.appendSlice(allocator, self.config_rules.items);
        try out.appendSlice(allocator, &builtin_rules);
        return out.toOwnedSlice(allocator);
    }

    pub fn toggleYolo(self: *Manager) bool {
        const current = self.yolo.load(.acquire);
        const next = !current;
        self.yolo.store(next, .release);
        return next;
    }

    pub fn isYolo(self: *const Manager) bool {
        return self.yolo.load(.acquire);
    }

    pub fn setYolo(self: *Manager, value: bool) void {
        self.yolo.store(value, .release);
    }

    pub fn allowAlways(
        self: *Manager,
        allocator: std.mem.Allocator,
        tool: []const u8,
        scopes: []const []const u8,
    ) !SaveOutcome {
        self.session_mutex.lockUncancelable(self.io);
        defer self.session_mutex.unlock(self.io);
        const generalized = try generalizeScopes(allocator, tool, scopes);
        var new_rules: std.ArrayList(Rule) = .empty;
        defer new_rules.deinit(allocator);
        if (generalized.len == 0) {
            try new_rules.append(allocator, .{ .tool = tool, .scope = null, .effect = .allow });
        } else {
            for (generalized) |scope| {
                try new_rules.append(allocator, .{ .tool = tool, .scope = scope, .effect = .allow });
            }
        }

        var reason: []const u8 = "";
        if (self.config_dir) |dir| {
            if (self.config_faults.len == 0) {
                const base = Config{
                    .default = self.default,
                    .always_yolo = self.always_yolo,
                    .tool_defaults = self.tool_defaults,
                    .rules = self.config_rules.items,
                    .faults = self.config_faults,
                };
                switch (permissions_config.saveAllowRules(self.allocator, self.io, dir, base, new_rules.items)) {
                    .ok => {
                        for (new_rules.items) |rule| {
                            if (ruleExists(self.config_rules.items, rule)) continue;
                            const stored = Rule{
                                .tool = try self.allocator.dupe(u8, rule.tool),
                                .scope = if (rule.scope) |scope| try self.allocator.dupe(u8, scope) else null,
                                .effect = rule.effect,
                            };
                            try self.config_rules.append(self.allocator, stored);
                        }
                        return .saved;
                    },
                    .err => |message| reason = try self.allocator.dupe(u8, message),
                }
            } else {
                reason = "permissions config has errors; fix the faults before saving allow rules";
            }
        } else {
            reason = "no config directory is available, so the allow rule lasts for this session only";
        }

        for (new_rules.items) |rule| self.addSessionRuleLocked(rule);
        return .{ .session_only = reason };
    }

    pub fn describe(self: *Manager, allocator: std.mem.Allocator) ![]const u8 {
        self.session_mutex.lockUncancelable(self.io);
        defer self.session_mutex.unlock(self.io);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        const header = try std.fmt.allocPrint(allocator, "permissions: default={s} yolo={s}\n", .{
            @tagName(self.default),
            if (self.isYolo()) "on" else "off",
        });
        defer allocator.free(header);
        try out.appendSlice(allocator, header);
        try out.appendSlice(allocator, "tool defaults:\n");
        if (self.tool_defaults.len == 0) try out.appendSlice(allocator, "  (none)\n");
        for (self.tool_defaults) |entry| {
            const line = try std.fmt.allocPrint(allocator, "  {s} {s}\n", .{ entry.tool, @tagName(entry.effect) });
            defer allocator.free(line);
            try out.appendSlice(allocator, line);
        }
        try out.appendSlice(allocator, "built-in rules:\n");
        for (builtin_rules) |rule| try appendRuleLine(allocator, &out, rule);
        try out.appendSlice(allocator, "config rules:\n");
        if (self.config_rules.items.len == 0) try out.appendSlice(allocator, "  (none)\n");
        for (self.config_rules.items) |rule| try appendRuleLine(allocator, &out, rule);
        const session = try self.sessionRulesSnapshotLocked(allocator);
        defer freeRules(allocator, session);
        try out.appendSlice(allocator, "session rules:\n");
        if (session.len == 0) try out.appendSlice(allocator, "  (none)\n");
        for (session) |rule| try appendRuleLine(allocator, &out, rule);
        if (self.config_faults.len > 0) {
            try out.appendSlice(allocator, "faults:\n");
            for (self.config_faults) |fault| {
                const line = try std.fmt.allocPrint(allocator, "  - {s}\n", .{fault});
                defer allocator.free(line);
                try out.appendSlice(allocator, line);
            }
        }
        return out.toOwnedSlice(allocator);
    }
};

fn freeRules(allocator: std.mem.Allocator, rules: []Rule) void {
    for (rules) |rule| {
        allocator.free(rule.tool);
        if (rule.scope) |scope| allocator.free(scope);
    }
    allocator.free(rules);
}

fn appendRuleLine(allocator: std.mem.Allocator, out: *std.ArrayList(u8), rule: Rule) !void {
    const line = if (rule.scope) |scope|
        try std.fmt.allocPrint(allocator, "  {s} {s} `{s}`\n", .{ @tagName(rule.effect), rule.tool, scope })
    else
        try std.fmt.allocPrint(allocator, "  {s} {s}\n", .{ @tagName(rule.effect), rule.tool });
    defer allocator.free(line);
    try out.appendSlice(allocator, line);
}

pub fn denialMessage(
    allocator: std.mem.Allocator,
    tool: []const u8,
    scopes: []const []const u8,
    reason: []const u8,
) ![]const u8 {
    if (scopes.len == 0) {
        return std.fmt.allocPrint(
            allocator,
            "Permission denied for `{s}`: {s}. {s}",
            .{ tool, reason, DENIAL_GUIDANCE },
        );
    }
    if (scopes.len == 1) {
        return std.fmt.allocPrint(
            allocator,
            "Permission denied for `{s}` `{s}`: {s}. {s}",
            .{ tool, scopes[0], reason, DENIAL_GUIDANCE },
        );
    }
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(allocator);
    for (scopes, 0..) |scope, i| {
        if (i > 0) try joined.appendSlice(allocator, " ; ");
        try joined.appendSlice(allocator, scope);
    }
    return std.fmt.allocPrint(
        allocator,
        "Permission denied for `{s}` ({s}): {s}. {s}",
        .{ tool, joined.items, reason, DENIAL_GUIDANCE },
    );
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "scopeMatches handles universal, boundary, prefix and exact patterns" {
    try std.testing.expect(scopeMatches("*", "anything"));
    try std.testing.expect(scopeMatches("**", "anything"));
    try std.testing.expect(scopeMatches("/**", "git status"));
    try std.testing.expect(isUniversalScope("*"));
    try std.testing.expect(isUniversalScope("**"));
    try std.testing.expect(isUniversalScope("/**"));
    try std.testing.expect(!isUniversalScope("git *"));
    try std.testing.expect(scopeMatches("git *", "git"));
    try std.testing.expect(scopeMatches("git *", "git status"));
    try std.testing.expect(!scopeMatches("git *", "gits"));
    try std.testing.expect(scopeMatches("git*", "github"));
    try std.testing.expect(scopeMatches("ls", "ls"));
    try std.testing.expect(!scopeMatches("ls", "ls -l"));
}

test "bashScopes splits top-level segments respecting quotes" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const scopes = try bashScopes(a, "cd /tmp && ls -l | grep 'a;b' ; echo \"x && y\"");
    try std.testing.expect(!scopes.force_prompt);
    try std.testing.expectEqual(@as(usize, 4), scopes.scopes.len);
    try std.testing.expectEqualStrings("cd /tmp", scopes.scopes[0]);
    try std.testing.expectEqualStrings("ls -l", scopes.scopes[1]);
    try std.testing.expectEqualStrings("grep 'a;b'", scopes.scopes[2]);
    try std.testing.expectEqualStrings("echo \"x && y\"", scopes.scopes[3]);

    const escaped = try bashScopes(a, "echo a\\;b && pwd");
    try std.testing.expectEqual(@as(usize, 2), escaped.scopes.len);
    try std.testing.expectEqualStrings("echo a\\;b", escaped.scopes[0]);
    try std.testing.expectEqualStrings("pwd", escaped.scopes[1]);
}

test "bashScopes forces prompt on complex constructs and keeps deny scopes" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const sub = try bashScopes(a, "echo $(whoami) && ls");
    try std.testing.expect(sub.force_prompt);
    try std.testing.expectEqual(@as(usize, 1), sub.scopes.len);
    try std.testing.expectEqualStrings("echo $(whoami) && ls", sub.scopes[0]);
    try std.testing.expectEqual(@as(usize, 3), sub.deny_scopes.len);
    try std.testing.expectEqualStrings("echo $(whoami)", sub.deny_scopes[0]);
    try std.testing.expectEqualStrings("ls", sub.deny_scopes[1]);

    const backtick = try bashScopes(a, "echo `ls`");
    try std.testing.expect(backtick.force_prompt);

    const heredoc = try bashScopes(a, "cat <<EOF\nhi\nEOF");
    try std.testing.expect(heredoc.force_prompt);

    const unbalanced = try bashScopes(a, "echo 'unterminated");
    try std.testing.expect(unbalanced.force_prompt);

    const kw = try bashScopes(a, "for f in *.rs; do wc -l $f; done");
    try std.testing.expect(kw.force_prompt);
    try std.testing.expect(kw.deny_scopes.len >= 3);

    const subshell = try bashScopes(a, "(cd /tmp && ls)");
    try std.testing.expect(subshell.force_prompt);

    const trailing = try bashScopes(a, "ls && (rm -rf /tmp/x)");
    try std.testing.expect(trailing.force_prompt);
    var found_rm = false;
    for (trailing.deny_scopes) |segment| {
        if (std.mem.eql(u8, segment, "rm -rf /tmp/x")) found_rm = true;
    }
    try std.testing.expect(found_rm);

    const double_sub = try bashScopes(a, "echo \"$(rm -rf /)\"");
    try std.testing.expect(double_sub.force_prompt);
    var found_inner = false;
    for (double_sub.deny_scopes) |segment| {
        if (std.mem.eql(u8, segment, "rm -rf /")) found_inner = true;
    }
    try std.testing.expect(found_inner);

    const double_backtick = try bashScopes(a, "echo \"`rm -rf /`\"");
    try std.testing.expect(double_backtick.force_prompt);
}

test "generalizeScopes wildcards command words and keeps keywords literal" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const general = try generalizeScopes(a, "bash", &.{
        "git status",
        "git log -p",
        "rm -rf /tmp/x",
        "echo a;b",
    });
    try std.testing.expectEqual(@as(usize, 3), general.len);
    try std.testing.expectEqualStrings("git *", general[0]);
    try std.testing.expectEqualStrings("rm *", general[1]);
    try std.testing.expectEqualStrings("echo *", general[2]);

    const keyword = try generalizeScopes(a, "bash", &.{"for f in *.rs"});
    try std.testing.expectEqualStrings("for f in *.rs", keyword[0]);

    const other = try generalizeScopes(a, "custom", &.{ "a", "a", "b" });
    try std.testing.expectEqual(@as(usize, 2), other.len);
    try std.testing.expectEqualStrings("a", other[0]);
}

test "manager policy order: deny wins over yolo and allow" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rules = [_]Rule{
        .{ .tool = "bash", .scope = "rm *", .effect = .deny },
        .{ .tool = "bash", .scope = "git *", .effect = .allow },
    };
    var manager = try Manager.init(a, std.testing.io, .{ .rules = &rules }, "/tmp", null, true);
    defer manager.deinit();

    switch (manager.check("bash", .{ .scopes = &.{"rm -rf /"} })) {
        .denied => |reason| try std.testing.expect(std.mem.indexOf(u8, reason, "deny rule `rm *` for `bash` in the permissions config") != null),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(manager.check("bash", .{ .scopes = &.{"git status"} }) == .allowed);
    try std.testing.expect(manager.check("bash", .{ .scopes = &.{"touch x"} }) == .allowed);
}

test "manager prompts by default and allows builtins" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var manager = try Manager.init(a, std.testing.io, .{}, "/tmp", null, false);
    defer manager.deinit();

    try std.testing.expect(manager.check("skill", .{}) == .allowed);
    try std.testing.expect(manager.check("todo_write", .{}) == .allowed);
    switch (manager.check("bash", .{ .scopes = &.{ "git status", "pwd" } })) {
        .needs_prompt => |prompt| {
            try std.testing.expectEqualStrings("bash", prompt.tool);
            try std.testing.expectEqual(@as(usize, 2), prompt.scopes.len);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (manager.check("custom", .{})) {
        .needs_prompt => |prompt| {
            try std.testing.expectEqualStrings("custom", prompt.tool);
            try std.testing.expectEqual(@as(usize, 0), prompt.scopes.len);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "manager deny rule overrides builtin allow and defaults" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rules = [_]Rule{
        .{ .tool = "skill", .scope = null, .effect = .deny },
        .{ .tool = "custom", .scope = "*", .effect = .deny },
    };
    const defaults = [_]ToolDefault{.{ .tool = "bash", .effect = .deny }};
    var manager = try Manager.init(a, std.testing.io, .{
        .default = .prompt,
        .rules = &rules,
        .tool_defaults = &defaults,
    }, "/tmp", null, false);
    defer manager.deinit();

    switch (manager.check("skill", .{})) {
        .denied => |reason| try std.testing.expect(std.mem.indexOf(u8, reason, "blanket deny rule for `skill` in the permissions config") != null),
        else => return error.TestUnexpectedResult,
    }
    switch (manager.check("bash", .{ .scopes = &.{"ls"} })) {
        .denied => |reason| try std.testing.expectEqualStrings("deny default for `bash`", reason),
        else => return error.TestUnexpectedResult,
    }
    // A universal deny scope also covers whole-tool calls.
    switch (manager.check("custom", .{})) {
        .denied => |reason| try std.testing.expect(std.mem.indexOf(u8, reason, "deny rule `*` for `custom`") != null),
        else => return error.TestUnexpectedResult,
    }
}

test "manager force_prompt prompts despite allow; yolo skips prompt" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rules = [_]Rule{.{ .tool = "bash", .scope = "*", .effect = .allow }};
    var manager = try Manager.init(a, std.testing.io, .{ .rules = &rules }, "/tmp", null, false);
    defer manager.deinit();

    try std.testing.expect(manager.check("bash", .{ .scopes = &.{"ls"} }) == .allowed);
    switch (manager.check("bash", .{
        .scopes = &.{"echo $(whoami)"},
        .deny_scopes = &.{"echo $(whoami)"},
        .force_prompt = true,
    })) {
        .needs_prompt => |prompt| {
            try std.testing.expectEqual(@as(usize, 1), prompt.scopes.len);
            try std.testing.expectEqualStrings("echo $(whoami)", prompt.scopes[0]);
        },
        else => return error.TestUnexpectedResult,
    }
    manager.setYolo(true);
    try std.testing.expect(manager.check("bash", .{
        .scopes = &.{"echo $(whoami)"},
        .force_prompt = true,
    }) == .allowed);
}

test "manager deny_scopes catch nested commands during force_prompt" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rules = [_]Rule{.{ .tool = "bash", .scope = "rm *", .effect = .deny }};
    var manager = try Manager.init(a, std.testing.io, .{ .rules = &rules }, "/tmp", null, false);
    defer manager.deinit();

    const nested = try bashScopes(a, "echo $(rm -rf /)");
    switch (manager.check("bash", nested)) {
        .denied => |reason| try std.testing.expect(std.mem.indexOf(u8, reason, "rm *") != null),
        else => return error.TestUnexpectedResult,
    }
    const quoted = try bashScopes(a, "echo \"$(rm -rf /)\"");
    switch (manager.check("bash", quoted)) {
        .denied => |reason| try std.testing.expect(std.mem.indexOf(u8, reason, "rm *") != null),
        else => return error.TestUnexpectedResult,
    }
    const trailing = try bashScopes(a, "ls && (rm -rf /)");
    switch (manager.check("bash", trailing)) {
        .denied => |reason| try std.testing.expect(std.mem.indexOf(u8, reason, "rm *") != null),
        else => return error.TestUnexpectedResult,
    }
}

test "manager session rules dedupe, snapshot and allowAlways session fallback" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var manager = try Manager.init(a, std.testing.io, .{}, "/tmp", null, false);
    defer manager.deinit();
    manager.addSessionRule(.{ .tool = "bash", .scope = "git *", .effect = .allow });
    manager.addSessionRule(.{ .tool = "bash", .scope = "git *", .effect = .allow });
    const snap = try manager.sessionRulesSnapshot(a);
    try std.testing.expectEqual(@as(usize, 1), snap.len);
    try std.testing.expect(manager.check("bash", .{ .scopes = &.{"git status"} }) == .allowed);

    const outcome = try manager.allowAlways(a, "bash", &.{"ls -la"});
    switch (outcome) {
        .session_only => |reason| try std.testing.expect(reason.len > 0),
        .saved => return error.TestUnexpectedResult,
    }
    try std.testing.expect(manager.check("bash", .{ .scopes = &.{"ls"} }) == .allowed);
    const snap2 = try manager.sessionRulesSnapshot(a);
    try std.testing.expectEqual(@as(usize, 2), snap2.len);
}

test "manager describe and denialMessage" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rules = [_]Rule{.{ .tool = "bash", .scope = "ls", .effect = .allow }};
    const defaults = [_]ToolDefault{.{ .tool = "bash", .effect = .deny }};
    var manager = try Manager.init(a, std.testing.io, .{ .rules = &rules, .tool_defaults = &defaults }, "/tmp", null, false);
    defer manager.deinit();
    _ = manager.toggleYolo();
    try std.testing.expect(manager.isYolo());

    const desc = try manager.describe(a);
    try std.testing.expect(std.mem.indexOf(u8, desc, "permissions: default=prompt yolo=on") != null);
    try std.testing.expect(std.mem.indexOf(u8, desc, "tool defaults:\n  bash deny") != null);
    try std.testing.expect(std.mem.indexOf(u8, desc, "allow bash `ls`") != null);
    try std.testing.expect(std.mem.indexOf(u8, desc, "allow skill") != null);

    const msg = try denialMessage(a, "bash", &.{"ls -l"}, USER_REJECTED_REASON);
    try std.testing.expect(std.mem.startsWith(u8, msg, "Permission denied for `bash`"));
    try std.testing.expect(std.mem.indexOf(u8, msg, "rejected by the user") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, DENIAL_GUIDANCE) != null);

    const multi = try denialMessage(a, "bash", &.{ "ls", "pwd" }, "no");
    try std.testing.expect(std.mem.indexOf(u8, multi, "(ls ; pwd)") != null);

    const whole = try denialMessage(a, "custom", &.{}, "no");
    try std.testing.expect(std.mem.indexOf(u8, whole, "`custom`:") != null);
}

test "plan mode makes user tools opaque to wildcard default allow and yolo" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plan_file = "/state/plans/test.md";
    const scopes = CallScopes{ .scopes = &.{"read repo"} };

    const wildcard_rules = [_]Rule{.{ .tool = "*", .scope = "*", .effect = .allow }};
    {
        var manager = try Manager.init(a, std.testing.io, .{ .rules = &wildcard_rules }, "/tmp", null, false);
        defer manager.deinit();
        // Outside plan mode the wildcard allow stands.
        try std.testing.expect(manager.checkWithPlan("mytool", scopes, null, false) == .allowed);
        // In plan mode a user tool is opaque and needs a prompt.
        try std.testing.expect(manager.checkWithPlan("mytool", scopes, plan_file, false) == .needs_prompt);
        try std.testing.expect(manager.checkWithPlan("mytool", .{}, plan_file, false) == .needs_prompt);
    }

    {
        var manager = try Manager.init(a, std.testing.io, .{ .default = .allow }, "/tmp", null, false);
        defer manager.deinit();
        try std.testing.expect(manager.checkWithPlan("mytool", scopes, null, false) == .allowed);
        try std.testing.expect(manager.checkWithPlan("mytool", scopes, plan_file, false) == .needs_prompt);
        try std.testing.expect(manager.checkWithPlan("mytool", .{}, plan_file, false) == .needs_prompt);
    }

    {
        var manager = try Manager.init(a, std.testing.io, .{}, "/tmp", null, false);
        defer manager.deinit();
        manager.setYolo(true);
        try std.testing.expect(manager.checkWithPlan("mytool", scopes, null, false) == .allowed);
        try std.testing.expect(manager.checkWithPlan("mytool", scopes, plan_file, false) == .needs_prompt);
        try std.testing.expect(manager.checkWithPlan("mytool", .{}, plan_file, false) == .needs_prompt);
    }
}

test "plan mode exact tool allow rule and deny rules decide for user tools" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plan_file = "/state/plans/test.md";
    const scopes = CallScopes{ .scopes = &.{"read repo"} };

    const exact_rules = [_]Rule{.{ .tool = "mytool", .scope = null, .effect = .allow }};
    {
        var manager = try Manager.init(a, std.testing.io, .{ .rules = &exact_rules }, "/tmp", null, false);
        defer manager.deinit();
        try std.testing.expect(manager.checkWithPlan("mytool", scopes, plan_file, false) == .allowed);
        try std.testing.expect(manager.checkWithPlan("mytool", .{}, plan_file, false) == .allowed);
        // Another tool is not covered by the exact rule.
        try std.testing.expect(manager.checkWithPlan("othertool", scopes, plan_file, false) == .needs_prompt);
    }

    const deny_rules = [_]Rule{
        .{ .tool = "mytool", .scope = null, .effect = .allow },
        .{ .tool = "*", .scope = "*", .effect = .deny },
    };
    {
        var manager = try Manager.init(a, std.testing.io, .{ .rules = &deny_rules }, "/tmp", null, false);
        defer manager.deinit();
        switch (manager.checkWithPlan("mytool", scopes, plan_file, false)) {
            .denied => |reason| try std.testing.expect(std.mem.indexOf(u8, reason, "deny rule") != null),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "plan mode keeps builtin flow and auto allows plan file writes" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plan_file = "/state/plans/test.md";

    const allow_bash = [_]Rule{.{ .tool = "bash", .scope = "git status", .effect = .allow }};
    var manager = try Manager.init(a, std.testing.io, .{ .rules = &allow_bash }, "/tmp", null, false);
    defer manager.deinit();
    try std.testing.expect(manager.checkWithPlan("bash", .{ .scopes = &.{"git status"} }, plan_file, true) == .allowed);
    try std.testing.expect(manager.checkWithPlan("bash", .{ .scopes = &.{"touch x"} }, plan_file, true) == .needs_prompt);
    try std.testing.expect(manager.checkWithPlan("plan_write", .{}, plan_file, true) == .allowed);
    try std.testing.expect(manager.checkWithPlan("skill", .{}, plan_file, true) == .allowed);
    try std.testing.expect(manager.checkWithPlan("todo_write", .{}, plan_file, true) == .allowed);

    // A builtin file tool scoped to the plan path is auto-allowed in plan mode.
    try std.testing.expect(manager.checkWithPlan("write", .{ .scopes = &.{plan_file} }, plan_file, true) == .allowed);
    try std.testing.expect(manager.checkWithPlan("write", .{ .scopes = &.{"/tmp/other.md"} }, plan_file, true) == .needs_prompt);

    // Yolo still applies to builtins in plan mode.
    manager.setYolo(true);
    try std.testing.expect(manager.checkWithPlan("bash", .{ .scopes = &.{"touch x"} }, plan_file, true) == .allowed);
    // ...but not to opaque user tools.
    try std.testing.expect(manager.checkWithPlan("mytool", .{ .scopes = &.{"x"} }, plan_file, false) == .needs_prompt);

    // A deny rule still blocks plan_write and the plan file write path.
    const deny_plan = [_]Rule{
        .{ .tool = "plan_write", .scope = null, .effect = .deny },
        .{ .tool = "write", .scope = "*", .effect = .deny },
    };
    var denied = try Manager.init(a, std.testing.io, .{ .rules = &deny_plan }, "/tmp", null, false);
    defer denied.deinit();
    try std.testing.expect(denied.checkWithPlan("plan_write", .{}, plan_file, true) == .denied);
    try std.testing.expect(denied.checkWithPlan("write", .{ .scopes = &.{plan_file} }, plan_file, true) == .denied);
}

test "file tools prompt by default with path scopes and plan mode auto allows only the plan path" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plan_file = "/state/plans/test.md";

    var manager = try Manager.init(a, std.testing.io, .{}, "/tmp", null, false);
    defer manager.deinit();

    inline for (.{ "read", "write", "edit" }) |tool_name| {
        switch (manager.check(tool_name, .{ .scopes = &.{"/tmp/a.txt"} })) {
            .needs_prompt => |prompt| {
                try std.testing.expectEqualStrings(tool_name, prompt.tool);
                try std.testing.expectEqual(@as(usize, 1), prompt.scopes.len);
                try std.testing.expectEqualStrings("/tmp/a.txt", prompt.scopes[0]);
            },
            else => return error.TestUnexpectedResult,
        }
        try std.testing.expect(
            manager.checkWithPlan(tool_name, .{ .scopes = &.{plan_file} }, plan_file, true) == .allowed,
        );
        try std.testing.expect(
            manager.checkWithPlan(tool_name, .{ .scopes = &.{"/tmp/other.txt"} }, plan_file, true) == .needs_prompt,
        );
    }

    const deny_rules = [_]Rule{
        .{ .tool = "read", .scope = "/secret/**", .effect = .deny },
        .{ .tool = "edit", .scope = "*", .effect = .deny },
    };
    var denied = try Manager.init(a, std.testing.io, .{ .rules = &deny_rules }, "/tmp", null, false);
    defer denied.deinit();
    switch (denied.check("read", .{ .scopes = &.{"/secret/file.txt"} })) {
        .denied => |reason| try std.testing.expect(std.mem.indexOf(u8, reason, "deny rule") != null),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(denied.check("edit", .{ .scopes = &.{plan_file} }) == .denied);
}
