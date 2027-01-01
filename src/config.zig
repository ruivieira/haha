//! Configuration loading for haha: XDG paths, providers.toml parsing, model
//! selection, base URL / API key / header resolution, and masked rendering.
//!
//! Ported from the Blood `haha.config` module. All returned strings are
//! allocated from the allocator passed in (callers normally use an arena and
//! do not free individual strings).

const std = @import("std");
const permissions = @import("permissions.zig");
const permissions_config = @import("permissions_config.zig");
const skill_model = @import("skills/model.zig");
const test_support = @import("test_support.zig");
const toml = @import("toml.zig");

pub const DEFAULT_CONTEXT_WINDOW: u64 = 131_072;
pub const DEFAULT_MAX_RETRIES: u32 = 5;
pub const DEFAULT_RETRY_BASE_MS: u64 = 2_000;
pub const DEFAULT_RETRY_MAX_MS: u64 = 60_000;

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const SkillsConfig = struct {
    preset: skill_model.Preset = .catalog,
};

pub const SubagentConfig = struct {
    max_concurrent: u32 = 8,
    keep_days: i64 = 7,
    live: bool = true,
    live_lines: u32 = 3,
    allow_background: bool = true,
    allow_model: bool = false,
    allow_model_tier: bool = true,
    default_tier: ?[]const u8 = null,
};

pub const ModelEntry = struct {
    id: []const u8,
    tier: []const u8,
    context_window: u64,
};

pub const ProviderEntry = struct {
    slug: []const u8,
    protocol: []const u8,
    base_url: []const u8,
    api_key_env: []const u8,
    api_key: []const u8,
    default_model: []const u8,
    headers: []const Header,
    models: []const ModelEntry,
    context_window: u64,
    max_retries: u32 = DEFAULT_MAX_RETRIES,
    retry_base_ms: u64 = DEFAULT_RETRY_BASE_MS,
    retry_max_ms: u64 = DEFAULT_RETRY_MAX_MS,
};

pub const ResolvedConfig = struct {
    slug: []const u8,
    model_id: []const u8,
    model_spec: []const u8,
    protocol: []const u8,
    base_url: []const u8,
    api_key: []const u8,
    api_key_source: []const u8,
    headers: []const Header,
    context_window: u64,
    max_steps: ?u64,
    max_retries: u32 = DEFAULT_MAX_RETRIES,
    retry_base_ms: u64 = DEFAULT_RETRY_BASE_MS,
    retry_max_ms: u64 = DEFAULT_RETRY_MAX_MS,
    skills: SkillsConfig = .{},
    permissions: permissions.Config = .{},
    subagents: SubagentConfig = .{},
    providers: []const ProviderEntry = &.{},
};

pub const KeyResolution = struct {
    key: []const u8,
    source: []const u8,
};

pub const Paths = struct {
    config_dir: []const u8,
    state_dir: []const u8,
};

pub const ModelSpecParts = struct {
    slug: []const u8,
    model_id: []const u8,
};

/// A small result union used throughout this module. Errors are descriptive
/// messages (allocated from the caller's allocator where possible).
pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: []const u8,
    };
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn toLowerAscii(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + ('a' - 'A') else c;
}

fn toUpperAscii(c: u8) u8 {
    return if (c >= 'a' and c <= 'z') c - ('a' - 'A') else c;
}

fn eq_ci(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (toLowerAscii(x) != toLowerAscii(y)) return false;
    }
    return true;
}

fn parse_context_window(raw: ?i64) u64 {
    if (raw) |n| {
        if (n > 0) return @intCast(n);
    }
    return 0;
}

fn parse_nonneg_u32(raw: ?i64, default: u32) u32 {
    if (raw) |n| {
        if (n >= 0) return std.math.cast(u32, n) orelse default;
    }
    return default;
}

fn parse_nonneg_u64(raw: ?i64, default: u64) u64 {
    if (raw) |n| {
        if (n >= 0) return @intCast(n);
    }
    return default;
}

// ---------------------------------------------------------------------------
// providers.toml parsing
// ---------------------------------------------------------------------------

pub fn parse_headers_table(allocator: std.mem.Allocator, opt: ?toml.Value) Result([]const Header) {
    const val = opt orelse return .{ .ok = &[_]Header{} };
    const entries = switch (val) {
        .table => |entries| entries,
        else => return .{ .ok = &[_]Header{} },
    };
    var out: std.ArrayList(Header) = .empty;
    for (entries) |e| {
        switch (e.value) {
            .string => |v| {
                out.append(allocator, .{ .name = e.key, .value = v }) catch
                    return .{ .err = "out of memory" };
            },
            else => {},
        }
    }
    if (out.items.len == 0) return .{ .ok = &[_]Header{} };
    const list = out.toOwnedSlice(allocator) catch return .{ .err = "out of memory" };
    return .{ .ok = list };
}

pub fn parse_models(allocator: std.mem.Allocator, items: ?[]const toml.Value) Result([]const ModelEntry) {
    const vals = items orelse return .{ .ok = &[_]ModelEntry{} };
    var out: std.ArrayList(ModelEntry) = .empty;
    for (vals) |item| {
        const id = item.getStr("id") orelse "";
        if (id.len == 0) continue;
        const tier_raw = item.getStr("tier") orelse "";
        const tier: []const u8 = if (tier_raw.len == 0) "medium" else tier_raw;
        const context_window = parse_context_window(item.getInt("context_window"));
        out.append(allocator, .{
            .id = id,
            .tier = tier,
            .context_window = context_window,
        }) catch return .{ .err = "out of memory" };
    }
    if (out.items.len == 0) return .{ .ok = &[_]ModelEntry{} };
    const list = out.toOwnedSlice(allocator) catch return .{ .err = "out of memory" };
    return .{ .ok = list };
}

pub fn parse_providers(allocator: std.mem.Allocator, text: []const u8) Result([]const ProviderEntry) {
    const doc = switch (toml.parse(allocator, text)) {
        .ok => |v| v,
        .err => |e| {
            const msg = std.fmt.allocPrint(allocator, "invalid providers.toml: {s}", .{e}) catch
                return .{ .err = "out of memory" };
            return .{ .err = msg };
        },
    };
    const entries = switch (doc) {
        .table => |entries| entries,
        else => return .{ .err = "invalid providers.toml: root is not a table" },
    };
    var providers: std.ArrayList(ProviderEntry) = .empty;
    for (entries) |entry| {
        switch (entry.value) {
            .table => {},
            else => continue,
        }
        const val = entry.value;
        if (!isProviderTable(val)) continue;

        const headers = switch (parse_headers_table(allocator, val.getTable("headers"))) {
            .ok => |h| h,
            .err => |e| return .{ .err = e },
        };
        const models = switch (parse_models(allocator, val.getArray("models"))) {
            .ok => |m| m,
            .err => |e| return .{ .err = e },
        };
        const context_window = parse_context_window(val.getInt("context_window"));
        const max_retries = parse_nonneg_u32(val.getInt("max_retries"), DEFAULT_MAX_RETRIES);
        const retry_base_ms = parse_nonneg_u64(val.getInt("retry_base_ms"), DEFAULT_RETRY_BASE_MS);
        const retry_max_ms = parse_nonneg_u64(val.getInt("retry_max_ms"), DEFAULT_RETRY_MAX_MS);
        providers.append(allocator, .{
            .slug = entry.key,
            .protocol = val.getStr("protocol") orelse "",
            .base_url = val.getStr("base_url") orelse "",
            .api_key_env = val.getStr("api_key_env") orelse "",
            .api_key = val.getStr("api_key") orelse "",
            .default_model = val.getStr("default_model") orelse "",
            .headers = headers,
            .models = models,
            .context_window = context_window,
            .max_retries = max_retries,
            .retry_base_ms = retry_base_ms,
            .retry_max_ms = retry_max_ms,
        }) catch return .{ .err = "out of memory" };
    }
    if (providers.items.len == 0) return .{ .ok = &[_]ProviderEntry{} };
    const list = providers.toOwnedSlice(allocator) catch return .{ .err = "out of memory" };
    return .{ .ok = list };
}

fn isProviderTable(val: toml.Value) bool {
    const keys = [_][]const u8{
        "protocol",
        "base_url",
        "api_key_env",
        "api_key",
        "default_model",
        "models",
        "context_window",
        "max_retries",
        "retry_base_ms",
        "retry_max_ms",
        "headers",
    };
    for (keys) |key| {
        if (val.get(key) != null) return true;
    }
    return false;
}

pub fn parse_skills(allocator: std.mem.Allocator, text: []const u8) Result(SkillsConfig) {
    const doc = switch (toml.parse(allocator, text)) {
        .ok => |v| v,
        .err => |e| {
            const msg = std.fmt.allocPrint(allocator, "invalid providers.toml: {s}", .{e}) catch
                return .{ .err = "out of memory" };
            return .{ .err = msg };
        },
    };
    const entries = switch (doc) {
        .table => |entries| entries,
        else => return .{ .err = "invalid providers.toml: root is not a table" },
    };
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.key, "skills")) continue;
        switch (entry.value) {
            .table => {},
            else => continue,
        }
        const raw = entry.value.getStr("preset") orelse return .{ .ok = .{} };
        const preset = skill_model.Preset.parse(raw) orelse {
            const msg = std.fmt.allocPrint(
                allocator,
                "unknown skill preset: {s} (expected one of: {s})",
                .{ raw, "catalog, on_demand, lexical" },
            ) catch return .{ .err = "out of memory" };
            return .{ .err = msg };
        };
        return .{ .ok = .{ .preset = preset } };
    }
    return .{ .ok = .{} };
}

pub fn parse_subagents(allocator: std.mem.Allocator, text: []const u8) Result(SubagentConfig) {
    const doc = switch (toml.parse(allocator, text)) {
        .ok => |v| v,
        .err => |e| {
            const msg = std.fmt.allocPrint(allocator, "invalid providers.toml: {s}", .{e}) catch
                return .{ .err = "out of memory" };
            return .{ .err = msg };
        },
    };
    const entries = switch (doc) {
        .table => |entries| entries,
        else => return .{ .err = "invalid providers.toml: root is not a table" },
    };
    var cfg = SubagentConfig{};
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.key, "subagents")) continue;
        const table = switch (entry.value) {
            .table => entry.value,
            else => continue,
        };
        if (table.get("max_concurrent")) |v| {
            const n = switch (v) {
                .integer => |i| i,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "invalid [subagents] max_concurrent: expected a positive integer", .{}) catch return .{ .err = "out of memory" };
                    return .{ .err = msg };
                },
            };
            if (n < 1 or n > std.math.maxInt(u32)) {
                const msg = std.fmt.allocPrint(allocator, "invalid [subagents] max_concurrent: must be at least 1", .{}) catch return .{ .err = "out of memory" };
                return .{ .err = msg };
            }
            cfg.max_concurrent = @intCast(n);
        }
        if (table.get("keep_days")) |v| {
            const n = switch (v) {
                .integer => |i| i,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "invalid [subagents] keep_days: expected an integer >= -1", .{}) catch return .{ .err = "out of memory" };
                    return .{ .err = msg };
                },
            };
            if (n < -1) {
                const msg = std.fmt.allocPrint(allocator, "invalid [subagents] keep_days: must be at least -1", .{}) catch return .{ .err = "out of memory" };
                return .{ .err = msg };
            }
            cfg.keep_days = n;
        }
        if (table.get("live")) |v| {
            cfg.live = switch (v) {
                .boolean => |b| b,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "invalid [subagents] live: expected a boolean", .{}) catch return .{ .err = "out of memory" };
                    return .{ .err = msg };
                },
            };
        }
        if (table.get("live_lines")) |v| {
            const n = switch (v) {
                .integer => |i| i,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "invalid [subagents] live_lines: expected an integer between 1 and 12", .{}) catch return .{ .err = "out of memory" };
                    return .{ .err = msg };
                },
            };
            if (n < 1 or n > 12) {
                const msg = std.fmt.allocPrint(allocator, "invalid [subagents] live_lines: expected an integer between 1 and 12", .{}) catch return .{ .err = "out of memory" };
                return .{ .err = msg };
            }
            cfg.live_lines = @intCast(n);
        }
        if (table.get("allow_background")) |v| {
            cfg.allow_background = switch (v) {
                .boolean => |b| b,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "invalid [subagents] allow_background: expected a boolean", .{}) catch return .{ .err = "out of memory" };
                    return .{ .err = msg };
                },
            };
        }
        if (table.get("allow_model")) |v| {
            cfg.allow_model = switch (v) {
                .boolean => |b| b,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "invalid [subagents] allow_model: expected a boolean", .{}) catch return .{ .err = "out of memory" };
                    return .{ .err = msg };
                },
            };
        }
        if (table.get("allow_model_tier")) |v| {
            cfg.allow_model_tier = switch (v) {
                .boolean => |b| b,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "invalid [subagents] allow_model_tier: expected a boolean", .{}) catch return .{ .err = "out of memory" };
                    return .{ .err = msg };
                },
            };
        }
        if (table.get("default_tier")) |v| {
            const raw = switch (v) {
                .string => |str| str,
                else => {
                    const msg = std.fmt.allocPrint(allocator, "invalid [subagents] default_tier: expected one of strong, medium, weak", .{}) catch return .{ .err = "out of memory" };
                    return .{ .err = msg };
                },
            };
            if (parseTier(raw) == null) {
                const msg = std.fmt.allocPrint(allocator, "invalid [subagents] default_tier: unknown tier '{s}' (expected one of strong, medium, weak)", .{raw}) catch return .{ .err = "out of memory" };
                return .{ .err = msg };
            }
            cfg.default_tier = allocator.dupe(u8, raw) catch return .{ .err = "out of memory" };
        }
        return .{ .ok = cfg };
    }
    return .{ .ok = cfg };
}

pub const Tier = enum { weak, medium, strong };

pub fn parseTier(raw_: []const u8) ?Tier {
    const raw = trim(raw_);
    if (eq_ci(raw, "weak")) return .weak;
    if (eq_ci(raw, "medium")) return .medium;
    if (eq_ci(raw, "strong")) return .strong;
    return null;
}

pub fn tierName(tier: Tier) []const u8 {
    return switch (tier) {
        .weak => "weak",
        .medium => "medium",
        .strong => "strong",
    };
}

fn tierRank(tier: Tier) u2 {
    return switch (tier) {
        .weak => 0,
        .medium => 1,
        .strong => 2,
    };
}

fn parentModelTier(providers: []const ProviderEntry, parent_spec: []const u8) ?Tier {
    const trimmed = trim(parent_spec);
    const slash = std.mem.findScalar(u8, trimmed, '/') orelse return null;
    if (slash == 0 or slash + 1 >= trimmed.len) return null;
    const slug = trimmed[0..slash];
    const model_id = trimmed[slash + 1 ..];
    for (providers) |p| {
        if (!std.mem.eql(u8, p.slug, slug)) continue;
        for (p.models) |m| {
            if (std.mem.eql(u8, m.id, model_id)) {
                return parseTier(m.tier) orelse .medium;
            }
        }
        return null;
    }
    return null;
}

/// Resolve the model spec for a sub-agent from its requested tier or exact
/// model spec. Tier order is strong > medium > weak; the requested tier is
/// capped at the parent model's tier when known.
pub fn resolveTier(
    allocator: std.mem.Allocator,
    providers: []const ProviderEntry,
    parent_spec: []const u8,
    cfg: SubagentConfig,
    requested_tier: ?[]const u8,
    requested_model: ?[]const u8,
) Result([]const u8) {
    if (requested_model) |raw_model| {
        const spec = trim(raw_model);
        if (spec.len > 0) {
            if (!cfg.allow_model) {
                return .{ .err = "exact model selection is disabled for subagents (set allow_model = true in [subagents])" };
            }
            const parts = switch (split_spec(allocator, spec)) {
                .ok => |p| p,
                .err => |e| return .{ .err = e },
            };
            const provider = switch (find_provider(allocator, providers, parts.slug)) {
                .ok => |p| p,
                .err => |e| return .{ .err = e },
            };
            if (provider.models.len > 0) {
                var known = false;
                for (provider.models) |m| {
                    if (std.mem.eql(u8, m.id, parts.model_id)) {
                        known = true;
                        break;
                    }
                }
                if (!known and !std.mem.eql(u8, trim(provider.default_model), spec)) {
                    const msg = std.fmt.allocPrint(allocator, "unknown model '{s}' for provider '{s}'", .{ parts.model_id, parts.slug }) catch return .{ .err = "out of memory" };
                    return .{ .err = msg };
                }
            }
            return .{ .ok = allocator.dupe(u8, spec) catch return .{ .err = "out of memory" } };
        }
    }
    var desired: ?Tier = null;
    if (cfg.allow_model_tier) {
        if (requested_tier) |raw_tier| {
            if (trim(raw_tier).len > 0) {
                desired = parseTier(raw_tier) orelse {
                    const msg = std.fmt.allocPrint(allocator, "invalid model_tier '{s}' (expected strong, medium, or weak)", .{raw_tier}) catch return .{ .err = "out of memory" };
                    return .{ .err = msg };
                };
            }
        }
    }
    if (desired == null) {
        if (cfg.default_tier) |raw_default| {
            desired = parseTier(raw_default) orelse {
                const msg = std.fmt.allocPrint(allocator, "invalid default_tier '{s}' (expected strong, medium, or weak)", .{raw_default}) catch return .{ .err = "out of memory" };
                return .{ .err = msg };
            };
        }
    }
    if (desired == null) {
        return .{ .ok = allocator.dupe(u8, trim(parent_spec)) catch return .{ .err = "out of memory" } };
    }
    var target = desired.?;
    if (parentModelTier(providers, parent_spec)) |parent_tier| {
        if (tierRank(target) > tierRank(parent_tier)) target = parent_tier;
    }
    for (providers) |p| {
        for (p.models) |m| {
            if (parseTier(m.tier)) |mt| {
                if (mt == target) {
                    return join_model_spec(allocator, p.slug, m.id);
                }
            }
        }
    }
    const msg = std.fmt.allocPrint(allocator, "no model configured with tier '{s}'", .{tierName(target)}) catch return .{ .err = "out of memory" };
    return .{ .err = msg };
}

// ---------------------------------------------------------------------------
// Paths
// ---------------------------------------------------------------------------

pub fn config_base_optional(allocator: std.mem.Allocator, env: test_support.Env) ?[]const u8 {
    const home = trim(env.get("HOME") orelse "");
    const xdg_config = trim(env.get("XDG_CONFIG_HOME") orelse "");
    if (xdg_config.len > 0) {
        return allocator.dupe(u8, xdg_config) catch return null;
    }
    if (home.len > 0) {
        return std.fs.path.join(allocator, &.{ home, ".config" }) catch return null;
    }
    return null;
}

pub fn config_dir_optional(allocator: std.mem.Allocator, env: test_support.Env) ?[]u8 {
    const base = config_base_optional(allocator, env) orelse return null;
    return std.fs.path.join(allocator, &.{ base, "haha" }) catch return null;
}

pub fn resolve_paths(allocator: std.mem.Allocator, env: test_support.Env) Result(Paths) {
    const home = trim(env.get("HOME") orelse "");
    const xdg_state = trim(env.get("XDG_STATE_HOME") orelse "");
    const config_base = config_base_optional(allocator, env) orelse
        return .{ .err = "cannot determine config directory: set HOME or XDG_CONFIG_HOME" };
    const state_base: []const u8 = if (xdg_state.len > 0)
        (allocator.dupe(u8, xdg_state) catch return .{ .err = "out of memory" })
    else if (home.len > 0)
        (std.fs.path.join(allocator, &.{ home, ".local/state" }) catch return .{ .err = "out of memory" })
    else
        return .{ .err = "cannot determine state directory: set HOME or XDG_STATE_HOME" };

    const config_dir = std.fs.path.join(allocator, &.{ config_base, "haha" }) catch
        return .{ .err = "out of memory" };
    const state_dir = std.fs.path.join(allocator, &.{ state_base, "haha" }) catch
        return .{ .err = "out of memory" };
    return .{ .ok = .{ .config_dir = config_dir, .state_dir = state_dir } };
}

// ---------------------------------------------------------------------------
// Environment expansion, headers, masking
// ---------------------------------------------------------------------------

fn findDollarBrace(s: []const u8, from: usize) ?usize {
    if (s.len < 2 or from >= s.len) return null;
    var i = from;
    while (i + 1 < s.len) : (i += 1) {
        if (s[i] == '$' and s[i + 1] == '{') return i;
    }
    return null;
}

pub fn expand_env_with(
    allocator: std.mem.Allocator,
    value: []const u8,
    env: test_support.Env,
) Result([]const u8) {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < value.len) {
        const start = findDollarBrace(value, at) orelse value.len;
        if (start >= value.len) {
            out.appendSlice(allocator, value[at..]) catch return .{ .err = "out of memory" };
            break;
        }
        out.appendSlice(allocator, value[at..start]) catch return .{ .err = "out of memory" };
        const name_start = start + 2;
        const close = std.mem.findScalarPos(u8, value, name_start, '}') orelse value.len;
        if (close >= value.len) {
            out.appendSlice(allocator, value[start..]) catch return .{ .err = "out of memory" };
            break;
        }
        const var_name = value[name_start..close];
        if (env.get(var_name)) |v| {
            if (v.len > 0) {
                out.appendSlice(allocator, v) catch return .{ .err = "out of memory" };
            } else {
                const msg = std.fmt.allocPrint(
                    allocator,
                    "environment variable '{s}' is unset or empty",
                    .{var_name},
                ) catch return .{ .err = "out of memory" };
                return .{ .err = msg };
            }
        } else {
            const msg = std.fmt.allocPrint(
                allocator,
                "environment variable '{s}' is unset or empty",
                .{var_name},
            ) catch return .{ .err = "out of memory" };
            return .{ .err = msg };
        }
        at = close + 1;
    }
    if (out.items.len == 0) return .{ .ok = "" };
    const owned = out.toOwnedSlice(allocator) catch return .{ .err = "out of memory" };
    return .{ .ok = owned };
}

pub fn resolve_headers(
    allocator: std.mem.Allocator,
    raw_headers: []const Header,
    env: test_support.Env,
) Result([]const Header) {
    var out: std.ArrayList(Header) = .empty;
    for (raw_headers) |h| {
        const expanded = switch (expand_env_with(allocator, h.value, env)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        var dup = false;
        for (out.items) |existing| {
            if (eq_ci(existing.name, h.name)) {
                dup = true;
                break;
            }
        }
        if (dup) {
            const msg = std.fmt.allocPrint(
                allocator,
                "header '{s}' is given twice (header names are case-insensitive)",
                .{h.name},
            ) catch return .{ .err = "out of memory" };
            return .{ .err = msg };
        }
        const name = allocator.dupe(u8, h.name) catch return .{ .err = "out of memory" };
        out.append(allocator, .{ .name = name, .value = expanded }) catch
            return .{ .err = "out of memory" };
    }
    if (out.items.len == 0) return .{ .ok = &[_]Header{} };
    const list = out.toOwnedSlice(allocator) catch return .{ .err = "out of memory" };
    return .{ .ok = list };
}

fn isCharBoundary(s: []const u8, i: usize) bool {
    if (i == 0 or i >= s.len) return true;
    return (s[i] & 0xC0) != 0x80;
}

pub fn mask_api_key(allocator: std.mem.Allocator, key: []const u8) []const u8 {
    const n = key.len;
    if (n > 8 and isCharBoundary(key, 4) and isCharBoundary(key, n - 4)) {
        return std.fmt.allocPrint(allocator, "{s}...{s}", .{ key[0..4], key[n - 4 .. n] }) catch "****";
    }
    return "****";
}

// ---------------------------------------------------------------------------
// API key resolution
// ---------------------------------------------------------------------------

const AuthFile = struct {
    api_key: ?[]const u8 = null,
};

pub fn parse_auth_api_key(allocator: std.mem.Allocator, text: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSlice(AuthFile, allocator, text, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    defer parsed.deinit();
    if (parsed.value.api_key) |k| {
        if (k.len > 0) return allocator.dupe(u8, k) catch null;
    }
    return null;
}

pub fn first_env_key(allocator: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const k = trim(part);
        if (k.len > 0) return allocator.dupe(u8, k) catch null;
    }
    return null;
}

fn env_name_from_slug(
    allocator: std.mem.Allocator,
    slug: []const u8,
    suffix: []const u8,
) Result([]const u8) {
    var out: std.ArrayList(u8) = .empty;
    for (slug) |c| {
        const up = toUpperAscii(c);
        const mapped = if (up == '-') '_' else up;
        out.append(allocator, mapped) catch return .{ .err = "out of memory" };
    }
    out.appendSlice(allocator, suffix) catch return .{ .err = "out of memory" };
    const owned = out.toOwnedSlice(allocator) catch return .{ .err = "out of memory" };
    return .{ .ok = owned };
}

pub fn base_url_env_name(allocator: std.mem.Allocator, slug: []const u8) Result([]const u8) {
    return env_name_from_slug(allocator, slug, "_BASE_URL");
}

pub fn api_key_env_name(
    allocator: std.mem.Allocator,
    provider: ProviderEntry,
) Result([]const u8) {
    if (provider.api_key_env.len > 0) {
        const owned = allocator.dupe(u8, provider.api_key_env) catch
            return .{ .err = "out of memory" };
        return .{ .ok = owned };
    }
    return env_name_from_slug(allocator, provider.slug, "_API_KEY");
}

pub fn resolve_base_url(
    allocator: std.mem.Allocator,
    slug: []const u8,
    config_base_url: []const u8,
    env: test_support.Env,
) Result([]const u8) {
    const env_name = switch (base_url_env_name(allocator, slug)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const raw: []const u8 = if (env.get(env_name)) |v|
        (if (trim(v).len > 0) v else config_base_url)
    else
        config_base_url;
    var url = trim(raw);
    while (url.len > 0 and url[url.len - 1] == '/') {
        url = url[0 .. url.len - 1];
    }
    if (url.len == 0) {
        const msg = std.fmt.allocPrint(
            allocator,
            "provider '{s}': no base_url configured (set {s} or base_url in providers.toml)",
            .{ slug, env_name },
        ) catch return .{ .err = "out of memory" };
        return .{ .err = msg };
    }
    const owned = allocator.dupe(u8, url) catch return .{ .err = "out of memory" };
    return .{ .ok = owned };
}

pub fn resolve_api_key(
    allocator: std.mem.Allocator,
    provider: ProviderEntry,
    env: test_support.Env,
    auth_key: ?[]const u8,
    auth_path: []const u8,
) Result(KeyResolution) {
    const env_name = switch (api_key_env_name(allocator, provider)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    if (env.get(env_name)) |raw| {
        if (first_env_key(allocator, raw)) |k| {
            const source = std.fmt.allocPrint(allocator, "env:{s}", .{env_name}) catch
                return .{ .err = "out of memory" };
            return .{ .ok = .{ .key = k, .source = source } };
        }
    }
    if (auth_key) |k| {
        const trimmed = trim(k);
        if (trimmed.len > 0) {
            const key = allocator.dupe(u8, trimmed) catch return .{ .err = "out of memory" };
            const source = std.fmt.allocPrint(allocator, "auth:{s}", .{auth_path}) catch
                return .{ .err = "out of memory" };
            return .{ .ok = .{ .key = key, .source = source } };
        }
    }
    const inline_key = trim(provider.api_key);
    if (inline_key.len > 0) {
        const key = allocator.dupe(u8, inline_key) catch return .{ .err = "out of memory" };
        return .{ .ok = .{ .key = key, .source = "providers.toml" } };
    }
    const msg = std.fmt.allocPrint(
        allocator,
        "{s} not set and no saved credentials for '{s}' (expected {s})",
        .{ env_name, provider.slug, auth_path },
    ) catch return .{ .err = "out of memory" };
    return .{ .err = msg };
}

// ---------------------------------------------------------------------------
// Model selection and spec splitting
// ---------------------------------------------------------------------------

fn join_model_spec(
    allocator: std.mem.Allocator,
    slug: []const u8,
    id: []const u8,
) Result([]const u8) {
    const owned = std.fmt.allocPrint(allocator, "{s}/{s}", .{ slug, id }) catch
        return .{ .err = "out of memory" };
    return .{ .ok = owned };
}

pub fn select_model_spec(
    allocator: std.mem.Allocator,
    cli_model: ?[]const u8,
    state_model: ?[]const u8,
    providers: []const ProviderEntry,
) Result([]const u8) {
    if (cli_model) |v| {
        const s = trim(v);
        if (s.len > 0) {
            const owned = allocator.dupe(u8, s) catch return .{ .err = "out of memory" };
            return .{ .ok = owned };
        }
    }
    if (state_model) |v| {
        const s = trim(v);
        if (s.len > 0) {
            const owned = allocator.dupe(u8, s) catch return .{ .err = "out of memory" };
            return .{ .ok = owned };
        }
    }
    for (providers) |p| {
        const dm = trim(p.default_model);
        if (dm.len > 0) {
            const owned = allocator.dupe(u8, dm) catch return .{ .err = "out of memory" };
            return .{ .ok = owned };
        }
    }
    for (providers) |p| {
        for (p.models) |m| {
            if (std.mem.eql(u8, m.tier, "strong")) {
                return join_model_spec(allocator, p.slug, m.id);
            }
        }
    }
    for (providers) |p| {
        for (p.models) |m| {
            if (std.mem.eql(u8, m.tier, "medium")) {
                return join_model_spec(allocator, p.slug, m.id);
            }
        }
    }
    for (providers) |p| {
        if (p.models.len > 0) {
            return join_model_spec(allocator, p.slug, p.models[0].id);
        }
    }
    return .{ .err = "no model configured: pass --model <provider>/<model>" };
}

pub fn split_spec(allocator: std.mem.Allocator, spec: []const u8) Result(ModelSpecParts) {
    const trimmed = trim(spec);
    const slash = std.mem.findScalar(u8, trimmed, '/') orelse trimmed.len;
    if (slash == 0 or slash + 1 >= trimmed.len) {
        const msg = std.fmt.allocPrint(
            allocator,
            "invalid model spec '{s}': expected <provider>/<model>",
            .{trimmed},
        ) catch return .{ .err = "out of memory" };
        return .{ .err = msg };
    }
    const slug = allocator.dupe(u8, trimmed[0..slash]) catch return .{ .err = "out of memory" };
    const model_id = allocator.dupe(u8, trimmed[slash + 1 ..]) catch
        return .{ .err = "out of memory" };
    return .{ .ok = .{ .slug = slug, .model_id = model_id } };
}

pub fn resolve_context_window(provider: ProviderEntry, model_id: []const u8) u64 {
    for (provider.models) |m| {
        if (std.mem.eql(u8, m.id, model_id) and m.context_window > 0) {
            return m.context_window;
        }
    }
    if (provider.context_window > 0) return provider.context_window;
    return DEFAULT_CONTEXT_WINDOW;
}

pub fn find_provider(
    allocator: std.mem.Allocator,
    providers: []const ProviderEntry,
    slug: []const u8,
) Result(ProviderEntry) {
    for (providers) |p| {
        if (std.mem.eql(u8, p.slug, slug)) return .{ .ok = p };
    }
    const msg = std.fmt.allocPrint(
        allocator,
        "provider '{s}' not found in providers.toml",
        .{slug},
    ) catch return .{ .err = "out of memory" };
    return .{ .err = msg };
}

// ---------------------------------------------------------------------------
// Masked description
// ---------------------------------------------------------------------------

pub fn describe_masked(allocator: std.mem.Allocator, cfg: ResolvedConfig) []u8 {
    var out: std.ArrayList(u8) = .empty;
    out.print(allocator, "model: {s}\n", .{cfg.model_spec}) catch @panic("out of memory");
    out.print(allocator, "provider: {s}\n", .{cfg.slug}) catch @panic("out of memory");
    out.print(allocator, "protocol: {s}\n", .{cfg.protocol}) catch @panic("out of memory");
    out.print(allocator, "base_url: {s}\n", .{cfg.base_url}) catch @panic("out of memory");
    out.print(allocator, "api_key: {s}\n", .{mask_api_key(allocator, cfg.api_key)}) catch
        @panic("out of memory");
    out.print(allocator, "api_key_source: {s}\n", .{cfg.api_key_source}) catch @panic("out of memory");
    out.print(allocator, "context_window: {d}\n", .{cfg.context_window}) catch @panic("out of memory");
    out.print(allocator, "skills_preset: {s}\n", .{cfg.skills.preset.asStr()}) catch @panic("out of memory");
    out.appendSlice(allocator, "headers:") catch @panic("out of memory");
    if (cfg.headers.len == 0) {
        out.appendSlice(allocator, " (none)\n") catch @panic("out of memory");
    } else {
        for (cfg.headers, 0..) |h, i| {
            if (i == 0) {
                out.appendSlice(allocator, " ") catch @panic("out of memory");
            } else {
                out.appendSlice(allocator, ", ") catch @panic("out of memory");
            }
            out.appendSlice(allocator, h.name) catch @panic("out of memory");
        }
        out.appendSlice(allocator, "\n") catch @panic("out of memory");
    }
    return out.toOwnedSlice(allocator) catch @panic("out of memory");
}

// ---------------------------------------------------------------------------
// Resolution
// ---------------------------------------------------------------------------

fn read_optional(
    allocator: std.mem.Allocator,
    fs: test_support.Fs,
    path: []const u8,
) Result(?[]const u8) {
    if (!fs.exists(path)) return .{ .ok = null };
    switch (fs.readText(allocator, path)) {
        .ok => |bytes| return .{ .ok = bytes },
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

/// Resolve a provider/model spec into a complete model configuration. Used by
/// both the main resolve path and sub-agent model selection.
pub fn resolveModel(
    allocator: std.mem.Allocator,
    providers: []const ProviderEntry,
    env: test_support.Env,
    fs: test_support.Fs,
    state_dir: []const u8,
    spec: []const u8,
) Result(ResolvedConfig) {
    const parts = switch (split_spec(allocator, spec)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const provider = switch (find_provider(allocator, providers, parts.slug)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    if (!std.mem.eql(u8, provider.protocol, "openai")) {
        if (provider.protocol.len == 0) {
            const msg = std.fmt.allocPrint(
                allocator,
                "provider '{s}' has no protocol configured; only OpenAI-compatible protocol is supported",
                .{parts.slug},
            ) catch return .{ .err = "out of memory" };
            return .{ .err = msg };
        }
        const msg = std.fmt.allocPrint(
            allocator,
            "provider '{s}' uses protocol '{s}'; only OpenAI-compatible protocol is supported",
            .{ parts.slug, provider.protocol },
        ) catch return .{ .err = "out of memory" };
        return .{ .err = msg };
    }

    const base_url = switch (resolve_base_url(allocator, parts.slug, provider.base_url, env)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };

    const auth_dir = std.fs.path.join(allocator, &.{ state_dir, "auth" }) catch
        return .{ .err = "out of memory" };
    const auth_file = std.fmt.allocPrint(allocator, "{s}.json", .{parts.slug}) catch
        return .{ .err = "out of memory" };
    const auth_path = std.fs.path.join(allocator, &.{ auth_dir, auth_file }) catch
        return .{ .err = "out of memory" };
    const auth_text = switch (read_optional(allocator, fs, auth_path)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    var auth_key: ?[]const u8 = null;
    if (auth_text) |text| auth_key = parse_auth_api_key(allocator, text);

    const key = switch (resolve_api_key(allocator, provider, env, auth_key, auth_path)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const headers = switch (resolve_headers(allocator, provider.headers, env)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const context_window = resolve_context_window(provider, parts.model_id);
    return .{ .ok = .{
        .slug = parts.slug,
        .model_id = parts.model_id,
        .model_spec = allocator.dupe(u8, trim(spec)) catch return .{ .err = "out of memory" },
        .protocol = provider.protocol,
        .base_url = base_url,
        .api_key = key.key,
        .api_key_source = key.source,
        .headers = headers,
        .context_window = context_window,
        .max_steps = null,
        .max_retries = provider.max_retries,
        .retry_base_ms = provider.retry_base_ms,
        .retry_max_ms = provider.retry_max_ms,
    } };
}

pub fn resolve(
    allocator: std.mem.Allocator,
    env: test_support.Env,
    fs: test_support.Fs,
    model_arg: ?[]const u8,
    max_steps: ?u64,
) Result(ResolvedConfig) {
    const paths = switch (resolve_paths(allocator, env)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };

    const providers_path = std.fs.path.join(allocator, &.{ paths.config_dir, "providers.toml" }) catch
        return .{ .err = "out of memory" };
    const providers_text = switch (read_optional(allocator, fs, providers_path)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    var providers: []const ProviderEntry = &[_]ProviderEntry{};
    var skills_cfg = SkillsConfig{};
    var subagents_cfg = SubagentConfig{};
    if (providers_text) |text| {
        providers = switch (parse_providers(allocator, text)) {
            .ok => |p| p,
            .err => |e| return .{ .err = e },
        };
        skills_cfg = switch (parse_skills(allocator, text)) {
            .ok => |c| c,
            .err => |e| return .{ .err = e },
        };
        subagents_cfg = switch (parse_subagents(allocator, text)) {
            .ok => |c| c,
            .err => |e| return .{ .err = e },
        };
    }

    const permissions_cfg = switch (permissions_config.load(allocator, fs, paths.config_dir)) {
        .ok => |c| c,
        .err => |e| return .{ .err = e },
    };

    const model_path = std.fs.path.join(allocator, &.{ paths.state_dir, "model" }) catch
        return .{ .err = "out of memory" };
    const model_text = switch (read_optional(allocator, fs, model_path)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    var state_model: ?[]const u8 = null;
    if (model_text) |text| {
        const trimmed = trim(text);
        if (trimmed.len > 0) state_model = trimmed;
    }

    const spec = switch (select_model_spec(allocator, model_arg, state_model, providers)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    var cfg = switch (resolveModel(allocator, providers, env, fs, paths.state_dir, spec)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    cfg.max_steps = max_steps;
    cfg.skills = skills_cfg;
    cfg.permissions = permissions_cfg;
    cfg.subagents = subagents_cfg;
    cfg.providers = providers;
    return .{ .ok = cfg };
}

// ---------------------------------------------------------------------------
// Test helpers
// ---------------------------------------------------------------------------

fn unwrapOk(comptime T: type, res: Result(T)) !T {
    return switch (res) {
        .ok => |v| v,
        .err => |e| {
            std.debug.print("unexpected config error: {s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
}

fn unwrapErr(comptime T: type, res: Result(T)) ![]const u8 {
    return switch (res) {
        .ok => {
            std.debug.print("expected a config error, got ok\n", .{});
            return error.TestUnexpectedResult;
        },
        .err => |e| e,
    };
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}

fn expectNotContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) == null);
}

// ---------------------------------------------------------------------------
// Tests (ported one-for-one from the Blood config module)
// ---------------------------------------------------------------------------

test "providers.toml parses the real user shape" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        \\[opencode-go]
        \\display_name = "Custom (opencode-go)"
        \\protocol = "openai"
        \\base_url = "https://opencode.ai/inference/go/openai/v1"
        \\api_key_env = "OPENCODE_GO_API_KEY"
        \\discover_models = true
        \\
        \\[opencode-go.headers]
        \\"x-opencode-session" = "ses_maki_static_session_01"
        \\
        \\[ollama]
        \\context_window = 8192
        \\
        \\[[ollama.models]]
        \\id = "served-window"
        \\tier = "medium"
        \\context_window = 999999
        \\
        \\[anthropic]
        \\context_window = 100000
        \\
    ;
    const providers = try unwrapOk([]const ProviderEntry, parse_providers(arena, text));
    try std.testing.expectEqual(@as(usize, 3), providers.len);
    try std.testing.expectEqualStrings("opencode-go", providers[0].slug);
    try std.testing.expectEqualStrings("openai", providers[0].protocol);
    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/openai/v1", providers[0].base_url);
    try std.testing.expectEqualStrings("OPENCODE_GO_API_KEY", providers[0].api_key_env);
    try std.testing.expectEqual(@as(usize, 1), providers[0].headers.len);
    try std.testing.expectEqualStrings("x-opencode-session", providers[0].headers[0].name);
    try std.testing.expectEqualStrings("ses_maki_static_session_01", providers[0].headers[0].value);

    try std.testing.expectEqualStrings("ollama", providers[1].slug);
    try std.testing.expectEqual(@as(usize, 0), providers[1].protocol.len);
    try std.testing.expectEqual(@as(usize, 1), providers[1].models.len);
    try std.testing.expectEqualStrings("served-window", providers[1].models[0].id);
    try std.testing.expectEqualStrings("medium", providers[1].models[0].tier);

    try std.testing.expectEqual(@as(u64, 0), providers[0].context_window);
    try std.testing.expectEqual(@as(u64, 8192), providers[1].context_window);
    try std.testing.expectEqual(@as(u64, 999_999), providers[1].models[0].context_window);

    try std.testing.expectEqualStrings("anthropic", providers[2].slug);
    try std.testing.expectEqual(@as(usize, 0), providers[2].protocol.len);
    try std.testing.expectEqual(@as(u64, 100_000), providers[2].context_window);
}

test "context window precedence is model, provider, then default" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const providers = try unwrapOk([]const ProviderEntry, parse_providers(arena,
        \\[ollama]
        \\context_window = 8192
        \\
        \\[[ollama.models]]
        \\id = "served-window"
        \\tier = "medium"
        \\context_window = 999999
        \\
        \\[[ollama.models]]
        \\id = "inherits-provider"
        \\tier = "medium"
        \\
        \\[[ollama.models]]
        \\id = "zero-window"
        \\tier = "medium"
        \\context_window = 0
        \\
        \\[plain]
        \\
        \\[[plain.models]]
        \\id = "unset"
        \\tier = "medium"
        \\
        \\[negative]
        \\context_window = -5
        \\
    ));
    const ollama = providers[0];
    try std.testing.expectEqual(@as(u64, 999_999), resolve_context_window(ollama, "served-window"));
    try std.testing.expectEqual(@as(u64, 8192), resolve_context_window(ollama, "inherits-provider"));
    try std.testing.expectEqual(@as(u64, 8192), resolve_context_window(ollama, "zero-window"));
    try std.testing.expectEqual(@as(u64, 8192), resolve_context_window(ollama, "unknown-model"));

    const plain = providers[1];
    try std.testing.expectEqual(@as(u64, 0), plain.context_window);
    try std.testing.expectEqual(DEFAULT_CONTEXT_WINDOW, resolve_context_window(plain, "unset"));
    try std.testing.expectEqual(@as(u64, 131_072), resolve_context_window(plain, "unset"));

    const negative = providers[2];
    try std.testing.expectEqual(@as(u64, 0), negative.context_window);
    try std.testing.expectEqual(DEFAULT_CONTEXT_WINDOW, resolve_context_window(negative, "anything"));
}

test "model selection follows CLI, state, provider default, then tier" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fixture =
        \\[p1]
        \\protocol = "openai"
        \\base_url = "https://example.test/v1"
        \\default_model = "p1/from-default"
        \\
        \\[[p1.models]]
        \\id = "strong-one"
        \\tier = "strong"
        \\
        \\[[p1.models]]
        \\id = "medium-one"
        \\tier = "medium"
        \\
    ;
    const providers = try unwrapOk([]const ProviderEntry, parse_providers(arena, fixture));
    try std.testing.expectEqualStrings("cli/model-x", try unwrapOk(
        []const u8,
        select_model_spec(arena, "cli/model-x", "state/model-y", providers),
    ));
    try std.testing.expectEqualStrings("state/model-y", try unwrapOk(
        []const u8,
        select_model_spec(arena, null, "state/model-y", providers),
    ));
    try std.testing.expectEqualStrings("p1/from-default", try unwrapOk(
        []const u8,
        select_model_spec(arena, null, null, providers),
    ));

    const no_default =
        \\[q]
        \\protocol = "openai"
        \\base_url = "https://example.test/v1"
        \\
        \\[[q.models]]
        \\id = "med"
        \\tier = "medium"
        \\
        \\[[q.models]]
        \\id = "str"
        \\tier = "strong"
        \\
    ;
    const q = try unwrapOk([]const ProviderEntry, parse_providers(arena, no_default));
    try std.testing.expectEqualStrings("q/str", try unwrapOk(
        []const u8,
        select_model_spec(arena, null, null, q),
    ));

    const only_medium =
        \\[r]
        \\protocol = "openai"
        \\base_url = "https://example.test/v1"
        \\
        \\[[r.models]]
        \\id = "weak-one"
        \\tier = "weak"
        \\
        \\[[r.models]]
        \\id = "med-one"
        \\tier = "medium"
        \\
    ;
    const r = try unwrapOk([]const ProviderEntry, parse_providers(arena, only_medium));
    try std.testing.expectEqualStrings("r/med-one", try unwrapOk(
        []const u8,
        select_model_spec(arena, null, null, r),
    ));

    const default_tier =
        \\[s]
        \\protocol = "openai"
        \\base_url = "https://example.test/v1"
        \\
        \\[[s.models]]
        \\id = "defaulted"
        \\
    ;
    const s = try unwrapOk([]const ProviderEntry, parse_providers(arena, default_tier));
    try std.testing.expectEqualStrings("s/defaulted", try unwrapOk(
        []const u8,
        select_model_spec(arena, null, null, s),
    ));
}

test "model spec splits on the first slash" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try unwrapOk(ModelSpecParts, split_spec(arena, "opencode-go/deepseek-v4.1-flash"));
    try std.testing.expectEqualStrings("opencode-go", first.slug);
    try std.testing.expectEqualStrings("deepseek-v4.1-flash", first.model_id);

    const second = try unwrapOk(ModelSpecParts, split_spec(arena, "provider/team/model"));
    try std.testing.expectEqualStrings("provider", second.slug);
    try std.testing.expectEqualStrings("team/model", second.model_id);

    const err = try unwrapErr(ModelSpecParts, split_spec(arena, "missing-slash"));
    try expectContains(err, "invalid model spec");
}

test "base URL prefers env override, trims slashes, and errors when absent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const providers = try unwrapOk([]const ProviderEntry, parse_providers(arena,
        \\[my-p]
        \\protocol = "openai"
        \\base_url = "https://config.example/v1/"
        \\
    ));

    var empty_map = test_support.EnvMap.init(arena);
    const empty_env = empty_map.env();
    try std.testing.expectEqualStrings(
        "https://config.example/v1",
        try unwrapOk([]const u8, resolve_base_url(arena, "my-p", providers[0].base_url, empty_env)),
    );

    var env_map = try test_support.EnvMap.fromPairs(
        arena,
        &[_][2][]const u8{.{ "MY_P_BASE_URL", "https://env.example/v2///" }},
    );
    const env = env_map.env();
    try std.testing.expectEqualStrings(
        "https://env.example/v2",
        try unwrapOk([]const u8, resolve_base_url(arena, "my-p", providers[0].base_url, env)),
    );

    const err = try unwrapErr([]const u8, resolve_base_url(arena, "my-p", "", empty_env));
    try expectContains(err, "MY_P_BASE_URL");
}

test "API key precedence is env, then auth file, then providers.toml" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const providers = try unwrapOk([]const ProviderEntry, parse_providers(arena,
        \\[opencode-go]
        \\protocol = "openai"
        \\base_url = "https://example.test/v1"
        \\api_key_env = "TEST_PROVIDER_KEY"
        \\api_key = "inline-key"
        \\
    ));

    var env_map = try test_support.EnvMap.fromPairs(
        arena,
        &[_][2][]const u8{.{ "TEST_PROVIDER_KEY", " , first-key , second-key " }},
    );
    const env = env_map.env();
    const from_env = try unwrapOk(
        KeyResolution,
        resolve_api_key(arena, providers[0], env, "auth-key", "/state/auth/opencode-go.json"),
    );
    try std.testing.expectEqualStrings("first-key", from_env.key);
    try std.testing.expectEqualStrings("env:TEST_PROVIDER_KEY", from_env.source);

    var empty_map = test_support.EnvMap.init(arena);
    const empty_env = empty_map.env();
    const from_auth = try unwrapOk(
        KeyResolution,
        resolve_api_key(arena, providers[0], empty_env, "auth-key", "/state/auth/opencode-go.json"),
    );
    try std.testing.expectEqualStrings("auth-key", from_auth.key);
    try std.testing.expectEqualStrings("auth:/state/auth/opencode-go.json", from_auth.source);

    const from_inline = try unwrapOk(
        KeyResolution,
        resolve_api_key(arena, providers[0], empty_env, null, "/state/auth/opencode-go.json"),
    );
    try std.testing.expectEqualStrings("inline-key", from_inline.key);
    try std.testing.expectEqualStrings("providers.toml", from_inline.source);

    const no_key = try unwrapOk([]const ProviderEntry, parse_providers(arena,
        \\[opencode-go]
        \\protocol = "openai"
        \\base_url = "https://example.test/v1"
        \\
    ));
    const env_name = try unwrapOk([]const u8, api_key_env_name(arena, no_key[0]));
    try std.testing.expectEqualStrings("OPENCODE_GO_API_KEY", env_name);
    const err = try unwrapErr(
        KeyResolution,
        resolve_api_key(arena, no_key[0], empty_env, null, "/state/auth/opencode-go.json"),
    );
    try expectContains(err, "OPENCODE_GO_API_KEY");
    try expectContains(err, "/state/auth/opencode-go.json");
}

test "header expansion reads env and rejects unset or empty variables" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env_map = try test_support.EnvMap.fromPairs(
        arena,
        &[_][2][]const u8{.{ "TOKEN", "secret-token" }},
    );
    const env = env_map.env();
    const raw_headers = [_]Header{
        .{ .name = "x-test", .value = "Bearer ${TOKEN}" },
        .{ .name = "x-plain", .value = "ok" },
    };
    const headers = try unwrapOk([]const Header, resolve_headers(arena, &raw_headers, env));
    try std.testing.expectEqual(@as(usize, 2), headers.len);
    try std.testing.expectEqualStrings("x-test", headers[0].name);
    try std.testing.expectEqualStrings("Bearer secret-token", headers[0].value);
    try std.testing.expectEqualStrings("ok", headers[1].value);

    const missing_raw = [_]Header{.{ .name = "x-test", .value = "${MISSING_HEADER_VAR}" }};
    const missing_err = try unwrapErr([]const Header, resolve_headers(arena, &missing_raw, env));
    try expectContains(missing_err, "MISSING_HEADER_VAR");

    var empty_var_map = try test_support.EnvMap.fromPairs(
        arena,
        &[_][2][]const u8{.{ "EMPTY_HEADER_VAR", "" }},
    );
    const empty_env = empty_var_map.env();
    const empty_raw = [_]Header{.{ .name = "x-test", .value = "${EMPTY_HEADER_VAR}" }};
    const empty_err = try unwrapErr([]const Header, resolve_headers(arena, &empty_raw, empty_env));
    try expectContains(empty_err, "EMPTY_HEADER_VAR");
}

test "masking and description never expose the raw key or header values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw_key = "oc_sk_1234567890abcdef"; // gitleaks:allow
    try std.testing.expectEqualStrings("oc_s...cdef", mask_api_key(arena, raw_key));
    try std.testing.expectEqualStrings("****", mask_api_key(arena, "short"));

    const cfg = ResolvedConfig{
        .slug = "opencode-go",
        .model_id = "deepseek-v4.1-flash",
        .model_spec = "opencode-go/deepseek-v4.1-flash",
        .protocol = "openai",
        .base_url = "https://opencode.ai/inference/go/openai/v1",
        .api_key = raw_key,
        .api_key_source = "auth:/state/auth/opencode-go.json",
        .headers = &[_]Header{.{ .name = "x-opencode-session", .value = "header-secret-value" }},
        .context_window = 131_072,
        .max_steps = null,
    };
    const shown = describe_masked(arena, cfg);
    try expectContains(shown, "model: opencode-go/deepseek-v4.1-flash");
    try expectContains(shown, "provider: opencode-go");
    try expectContains(shown, "protocol: openai");
    try expectContains(shown, "base_url: https://opencode.ai/inference/go/openai/v1");
    try expectContains(shown, "api_key: oc_s...cdef");
    try expectContains(shown, "api_key_source: auth:/state/auth/opencode-go.json");
    try expectContains(shown, "context_window: 131072");
    try expectContains(shown, "headers: x-opencode-session");
    try expectNotContains(shown, raw_key);
    try expectNotContains(shown, "header-secret-value");
}

test "paths prefer XDG directories and fall back to HOME" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var xdg_map = try test_support.EnvMap.fromPairs(
        arena,
        &[_][2][]const u8{
            .{ "HOME", "/home/rui" },
            .{ "XDG_CONFIG_HOME", "/cfg" },
            .{ "XDG_STATE_HOME", "/state" },
        },
    );
    const xdg = try unwrapOk(Paths, resolve_paths(arena, xdg_map.env()));
    try std.testing.expectEqualStrings("/cfg/haha", xdg.config_dir);
    try std.testing.expectEqualStrings("/state/haha", xdg.state_dir);

    var home_map = try test_support.EnvMap.fromPairs(
        arena,
        &[_][2][]const u8{.{ "HOME", "/home/rui" }},
    );
    const home = try unwrapOk(Paths, resolve_paths(arena, home_map.env()));
    try std.testing.expectEqualStrings("/home/rui/.config/haha", home.config_dir);
    try std.testing.expectEqualStrings("/home/rui/.local/state/haha", home.state_dir);
}

test "config dir optional resolves XDG_CONFIG_HOME then HOME then None" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var xdg_map = try test_support.EnvMap.fromPairs(
        arena,
        &[_][2][]const u8{
            .{ "HOME", "/home/rui" },
            .{ "XDG_CONFIG_HOME", "/cfg" },
        },
    );
    const xdg_dir = config_dir_optional(arena, xdg_map.env()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/cfg/haha", xdg_dir);

    var home_map = try test_support.EnvMap.fromPairs(
        arena,
        &[_][2][]const u8{.{ "HOME", "/home/rui" }},
    );
    const home_dir = config_dir_optional(arena, home_map.env()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/home/rui/.config/haha", home_dir);

    var empty_map = test_support.EnvMap.init(arena);
    const empty_dir = config_dir_optional(arena, empty_map.env());
    try std.testing.expect(empty_dir == null);
}

// ---------------------------------------------------------------------------
// Additional integration tests for resolve() and JSON auth parsing
// ---------------------------------------------------------------------------

test "resolve loads providers, state model, auth JSON, headers, and env overrides" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var memfs = test_support.MemFs.init(arena);
    const providers_text =
        \\[opencode-go]
        \\protocol = "openai"
        \\base_url = "https://config.example/v1/"
        \\api_key_env = "TEST_PROVIDER_KEY"
        \\
        \\[opencode-go.headers]
        \\Authorization = "Bearer ${TOKEN}"
        \\
        \\[[opencode-go.models]]
        \\id = "shared-model"
        \\tier = "medium"
        \\context_window = 65536
        \\
        \\[[opencode-go.models]]
        \\id = "other-model"
        \\tier = "strong"
        \\
        \\[plain]
        \\protocol = "openai"
        \\base_url = "https://plain.example/v1"
        \\
    ;
    try memfs.writeText("/home/rui/.config/haha/providers.toml", providers_text);
    try memfs.writeText("/home/rui/.local/state/haha/auth/opencode-go.json", "{\"api_key\":\"auth-key\",\"extra\":true}");

    var env_map = try test_support.EnvMap.fromPairs(
        arena,
        &[_][2][]const u8{
            .{ "HOME", "/home/rui" },
            .{ "TOKEN", "secret-token" },
        },
    );
    const fs = memfs.fs();
    const cfg = try unwrapOk(
        ResolvedConfig,
        resolve(arena, env_map.env(), fs, "opencode-go/shared-model", 12),
    );
    try std.testing.expectEqualStrings("opencode-go", cfg.slug);
    try std.testing.expectEqualStrings("shared-model", cfg.model_id);
    try std.testing.expectEqualStrings("opencode-go/shared-model", cfg.model_spec);
    try std.testing.expectEqualStrings("openai", cfg.protocol);
    try std.testing.expectEqualStrings("https://config.example/v1", cfg.base_url);
    try std.testing.expectEqualStrings("auth-key", cfg.api_key);
    try std.testing.expectEqualStrings("auth:/home/rui/.local/state/haha/auth/opencode-go.json", cfg.api_key_source);
    try std.testing.expectEqual(@as(usize, 1), cfg.headers.len);
    try std.testing.expectEqualStrings("Authorization", cfg.headers[0].name);
    try std.testing.expectEqualStrings("Bearer secret-token", cfg.headers[0].value);
    try std.testing.expectEqual(@as(u64, 65536), cfg.context_window);
    try std.testing.expectEqual(@as(?u64, 12), cfg.max_steps);

    // A model without a model-level context window inherits the default.
    const other = try unwrapOk(
        ResolvedConfig,
        resolve(arena, env_map.env(), fs, "opencode-go/other-model", null),
    );
    try std.testing.expectEqual(DEFAULT_CONTEXT_WINDOW, other.context_window);
    try std.testing.expectEqual(@as(?u64, null), other.max_steps);

    // The masked description never leaks the auth key or expanded header.
    const shown = describe_masked(arena, cfg);
    try expectNotContains(shown, "auth-key");
    try expectNotContains(shown, "secret-token");
}

test "resolve reports config, provider, protocol, and credential errors verbatim" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env_map = try test_support.EnvMap.fromPairs(
        arena,
        &[_][2][]const u8{.{ "HOME", "/home/rui" }},
    );
    const env = env_map.env();

    // Missing config and state directories.
    var bare_map = test_support.EnvMap.init(arena);
    const bare_err = try unwrapErr(
        Paths,
        resolve_paths(arena, bare_map.env()),
    );
    try std.testing.expectEqualStrings(
        "cannot determine config directory: set HOME or XDG_CONFIG_HOME",
        bare_err,
    );

    // State directory fallback error when HOME is absent but XDG_CONFIG_HOME is set.
    var only_xdg_map = try test_support.EnvMap.fromPairs(
        arena,
        &[_][2][]const u8{.{ "XDG_CONFIG_HOME", "/cfg" }},
    );
    const only_xdg_err = try unwrapErr(Paths, resolve_paths(arena, only_xdg_map.env()));
    try std.testing.expectEqualStrings(
        "cannot determine state directory: set HOME or XDG_STATE_HOME",
        only_xdg_err,
    );

    var memfs = test_support.MemFs.init(arena);
    const fs = memfs.fs();

    // No providers.toml and no model configured.
    const no_model = try unwrapErr(ResolvedConfig, resolve(arena, env, fs, null, null));
    try std.testing.expectEqualStrings(
        "no model configured: pass --model <provider>/<model>",
        no_model,
    );

    // Provider not found.
    const missing_provider = try unwrapErr(
        ResolvedConfig,
        resolve(arena, env, fs, "nope/model", null),
    );
    try std.testing.expectEqualStrings("provider 'nope' not found in providers.toml", missing_provider);

    // Invalid providers.toml.
    try memfs.writeText("/home/rui/.config/haha/providers.toml", "bad = [\n");
    const bad_toml = try unwrapErr(ResolvedConfig, resolve(arena, env, fs, "p/m", null));
    try expectContains(bad_toml, "invalid providers.toml:");

    // Missing protocol and unsupported protocol messages.
    try memfs.writeText("/home/rui/.config/haha/providers.toml",
        \\[noproto]
        \\base_url = "https://example.test/v1"
        \\api_key = "k"
        \\
        \\[verbose]
        \\protocol = "anthropic"
        \\base_url = "https://example.test/v1"
        \\api_key = "k"
        \\
    );
    const no_proto = try unwrapErr(ResolvedConfig, resolve(arena, env, fs, "noproto/m", null));
    try std.testing.expectEqualStrings(
        "provider 'noproto' has no protocol configured; only OpenAI-compatible protocol is supported",
        no_proto,
    );
    const bad_proto = try unwrapErr(ResolvedConfig, resolve(arena, env, fs, "verbose/m", null));
    try std.testing.expectEqualStrings(
        "provider 'verbose' uses protocol 'anthropic'; only OpenAI-compatible protocol is supported",
        bad_proto,
    );

    // Missing credentials message includes the env var name and auth file path.
    try memfs.writeText("/home/rui/.config/haha/providers.toml",
        \\[openai-provider]
        \\protocol = "openai"
        \\base_url = "https://example.test/v1"
        \\
    );
    const no_key = try unwrapErr(
        ResolvedConfig,
        resolve(arena, env, fs, "openai-provider/m", null),
    );
    try std.testing.expectEqualStrings(
        "OPENAI_PROVIDER_API_KEY not set and no saved credentials for 'openai-provider' (expected /home/rui/.local/state/haha/auth/openai-provider.json)",
        no_key,
    );
}

test "auth JSON parsing tolerates unknown fields and rejects malformed input" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("secret", parse_auth_api_key(arena, "{\"api_key\":\"secret\"}").?);
    try std.testing.expectEqualStrings(
        "secret",
        parse_auth_api_key(arena, "{\"api_key\":\"secret\",\"other\":123,\"nested\":{\"a\":true}}").?,
    );
    try std.testing.expect(parse_auth_api_key(arena, "{\"api_key\":\"\"}") == null);
    try std.testing.expect(parse_auth_api_key(arena, "{}") == null);
    try std.testing.expect(parse_auth_api_key(arena, "not json") == null);
    try std.testing.expect(parse_auth_api_key(arena, "{\"api_key\":123}") == null);
    try std.testing.expect(parse_auth_api_key(arena, "[]") == null);
    try std.testing.expect(parse_auth_api_key(arena, "") == null);
}

test "header expansion rejects unset variables and duplicate header names case-insensitively" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env_map = try test_support.EnvMap.fromPairs(
        arena,
        &[_][2][]const u8{.{ "TOKEN", "secret-token" }},
    );
    const env = env_map.env();

    // Literal text with an unterminated ${ is kept verbatim, matching Blood.
    try std.testing.expectEqualStrings(
        "prefix ${UNTERMINATED",
        try unwrapOk([]const u8, expand_env_with(arena, "prefix ${UNTERMINATED", env)),
    );
    try std.testing.expectEqualStrings(
        "a secret-token b",
        try unwrapOk([]const u8, expand_env_with(arena, "a ${TOKEN} b", env)),
    );

    // Case-insensitive duplicate header names are rejected.
    const dup = [_]Header{
        .{ .name = "X-Test", .value = "one" },
        .{ .name = "x-test", .value = "two" },
    };
    const dup_err = try unwrapErr([]const Header, resolve_headers(arena, &dup, env));
    try std.testing.expectEqualStrings(
        "header 'x-test' is given twice (header names are case-insensitive)",
        dup_err,
    );

    // Header names keep their original case, and values are expanded.
    const ok_headers = [_]Header{
        .{ .name = "X-Test", .value = "Bearer ${TOKEN}" },
        .{ .name = "X-Other", .value = "plain" },
    };
    const resolved = try unwrapOk([]const Header, resolve_headers(arena, &ok_headers, env));
    try std.testing.expectEqualStrings("X-Test", resolved[0].name);
    try std.testing.expectEqualStrings("Bearer secret-token", resolved[0].value);
    try std.testing.expectEqualStrings("X-Other", resolved[1].name);
    try std.testing.expectEqualStrings("plain", resolved[1].value);
}

test "providers.toml parses retry settings with defaults" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        \\[one]
        \\protocol = "openai"
        \\base_url = "https://one.test/v1"
        \\max_retries = 2
        \\retry_base_ms = 10
        \\retry_max_ms = 50
        \\
        \\[two]
        \\protocol = "openai"
        \\base_url = "https://two.test/v1"
        \\
    ;
    const providers = try unwrapOk([]const ProviderEntry, parse_providers(arena, text));
    try std.testing.expectEqual(@as(usize, 2), providers.len);
    try std.testing.expectEqual(@as(u32, 2), providers[0].max_retries);
    try std.testing.expectEqual(@as(u64, 10), providers[0].retry_base_ms);
    try std.testing.expectEqual(@as(u64, 50), providers[0].retry_max_ms);
    try std.testing.expectEqual(DEFAULT_MAX_RETRIES, providers[1].max_retries);
    try std.testing.expectEqual(DEFAULT_RETRY_BASE_MS, providers[1].retry_base_ms);
    try std.testing.expectEqual(DEFAULT_RETRY_MAX_MS, providers[1].retry_max_ms);
}

test "skills preset parses from providers.toml and rejects unknown names" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const default_cfg = try unwrapOk(SkillsConfig, parse_skills(arena, "[p]\nprotocol = \"openai\"\n"));
    try std.testing.expectEqual(skill_model.Preset.catalog, default_cfg.preset);

    const lexical_cfg = try unwrapOk(SkillsConfig, parse_skills(arena,
        \\[skills]
        \\preset = "lexical"
        \\
    ));
    try std.testing.expectEqual(skill_model.Preset.lexical, lexical_cfg.preset);

    const on_demand_cfg = try unwrapOk(SkillsConfig, parse_skills(arena, "[skills]\npreset = \"on_demand\"\n"));
    try std.testing.expectEqual(skill_model.Preset.on_demand, on_demand_cfg.preset);

    const invalid = try unwrapErr(SkillsConfig, parse_skills(arena, "[skills]\npreset = \"graph\"\n"));
    try expectContains(invalid, "unknown skill preset: graph");
    try expectContains(invalid, "catalog, on_demand, lexical");
}

test "parse_providers ignores unrelated tables including skills" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        \\[skills]
        \\preset = "lexical"
        \\
        \\[one]
        \\protocol = "openai"
        \\base_url = "https://one.test/v1"
        \\default_model = "one/default"
        \\
        \\[notes]
        \\note = "ignore me"
        \\
        \\[two]
        \\protocol = "openai"
        \\base_url = "https://two.test/v1"
        \\
        \\[[two.models]]
        \\id = "strong-model"
        \\tier = "strong"
        \\
    ;
    const providers = try unwrapOk([]const ProviderEntry, parse_providers(arena, text));
    try std.testing.expectEqual(@as(usize, 2), providers.len);
    try std.testing.expectEqualStrings("one", providers[0].slug);
    try std.testing.expectEqualStrings("two", providers[1].slug);
    const spec = try unwrapOk([]const u8, select_model_spec(arena, null, null, providers));
    try std.testing.expectEqualStrings("one/default", spec);
}

test "resolve applies skills preset and describes it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var memfs = test_support.MemFs.init(arena);
    try memfs.writeText("/home/rui/.config/haha/providers.toml",
        \\[skills]
        \\preset = "on_demand"
        \\
        \\[p]
        \\protocol = "openai"
        \\base_url = "https://example.test/v1"
        \\api_key = "k"
        \\default_model = "p/m"
        \\
    );
    var env_map = try test_support.EnvMap.fromPairs(arena, &[_][2][]const u8{.{ "HOME", "/home/rui" }});
    const cfg = try unwrapOk(
        ResolvedConfig,
        resolve(arena, env_map.env(), memfs.fs(), null, null),
    );
    try std.testing.expectEqual(skill_model.Preset.on_demand, cfg.skills.preset);
    try expectContains(describe_masked(arena, cfg), "skills_preset: on_demand");
}

test "resolve loads permissions.toml from config dir and keeps faults non-fatal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var memfs = test_support.MemFs.init(arena);
    try memfs.writeText("/home/rui/.config/haha/providers.toml",
        \\[p]
        \\protocol = "openai"
        \\base_url = "https://example.test/v1"
        \\api_key = "k"
        \\default_model = "p/m"
        \\
    );
    var env_map = try test_support.EnvMap.fromPairs(arena, &[_][2][]const u8{.{ "HOME", "/home/rui" }});
    const env = env_map.env();

    // Absent permissions.toml defaults to prompt with no faults or rules.
    const defaults = try unwrapOk(ResolvedConfig, resolve(arena, env, memfs.fs(), null, null));
    try std.testing.expectEqual(permissions.DefaultEffect.prompt, defaults.permissions.default);
    try std.testing.expectEqual(@as(usize, 0), defaults.permissions.faults.len);
    try std.testing.expectEqual(@as(usize, 0), defaults.permissions.rules.len);

    try memfs.writeText("/home/rui/.config/haha/permissions.toml",
        \\default = "deny"
        \\always_yolo = true
        \\[tools.bash]
        \\allow = ["git *"]
        \\bogus = true
        \\
    );
    const cfg = try unwrapOk(ResolvedConfig, resolve(arena, env, memfs.fs(), null, null));
    try std.testing.expectEqual(permissions.DefaultEffect.deny, cfg.permissions.default);
    try std.testing.expect(cfg.permissions.always_yolo);
    try std.testing.expect(cfg.permissions.faults.len > 0);
    // The section is in doubt, so its allows were dropped.
    try std.testing.expectEqual(@as(usize, 0), cfg.permissions.rules.len);

    // Invalid TOML syntax is a startup configuration error.
    try memfs.writeText("/home/rui/.config/haha/permissions.toml", "default = [\n");
    const bad = try unwrapErr(ResolvedConfig, resolve(arena, env, memfs.fs(), null, null));
    try expectContains(bad, "invalid permissions.toml:");
}

test "subagents config parses defaults and validates values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const defaults = try unwrapOk(SubagentConfig, parse_subagents(a, ""));
    try std.testing.expectEqual(@as(u32, 8), defaults.max_concurrent);
    try std.testing.expectEqual(@as(i64, 7), defaults.keep_days);
    try std.testing.expect(defaults.live);
    try std.testing.expectEqual(@as(u32, 3), defaults.live_lines);
    try std.testing.expect(defaults.allow_background);
    try std.testing.expect(!defaults.allow_model);
    try std.testing.expect(defaults.allow_model_tier);
    try std.testing.expect(defaults.default_tier == null);

    const custom = try unwrapOk(SubagentConfig, parse_subagents(a,
        \\[subagents]
        \\max_concurrent = 2
        \\keep_days = -1
        \\live = false
        \\live_lines = 12
        \\allow_background = false
        \\allow_model = true
        \\allow_model_tier = false
        \\default_tier = "weak"
        \\
    ));
    try std.testing.expectEqual(@as(u32, 2), custom.max_concurrent);
    try std.testing.expectEqual(@as(i64, -1), custom.keep_days);
    try std.testing.expect(!custom.live);
    try std.testing.expectEqual(@as(u32, 12), custom.live_lines);
    try std.testing.expect(!custom.allow_background);
    try std.testing.expect(custom.allow_model);
    try std.testing.expect(!custom.allow_model_tier);
    try std.testing.expectEqualStrings("weak", custom.default_tier.?);

    const bad_concurrent = try unwrapErr(SubagentConfig, parse_subagents(a, "[subagents]\nmax_concurrent = 0\n"));
    try expectContains(bad_concurrent, "max_concurrent");
    const bad_keep = try unwrapErr(SubagentConfig, parse_subagents(a, "[subagents]\nkeep_days = -2\n"));
    try expectContains(bad_keep, "keep_days");
    const bad_lines = try unwrapErr(SubagentConfig, parse_subagents(a, "[subagents]\nlive_lines = 13\n"));
    try expectContains(bad_lines, "live_lines");
    const bad_tier = try unwrapErr(SubagentConfig, parse_subagents(a, "[subagents]\ndefault_tier = \"huge\"\n"));
    try expectContains(bad_tier, "default_tier");
    const bad_type = try unwrapErr(SubagentConfig, parse_subagents(a, "[subagents]\nlive = \"yes\"\n"));
    try expectContains(bad_type, "live");
}

test "subagent tier resolution caps at parent and gates exact models" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const providers = try unwrapOk([]const ProviderEntry, parse_providers(a,
        \\[p1]
        \\protocol = "openai"
        \\base_url = "https://one.test/v1"
        \\api_key = "k"
        \\default_model = "p1/med-m"
        \\
        \\[[p1.models]]
        \\id = "strong-s"
        \\tier = "strong"
        \\
        \\[[p1.models]]
        \\id = "med-m"
        \\tier = "medium"
        \\
        \\[[p1.models]]
        \\id = "weak-w"
        \\tier = "weak"
        \\
    ));
    const cfg = SubagentConfig{};
    const capped = try unwrapOk([]const u8, resolveTier(a, providers, "p1/med-m", cfg, "strong", null));
    try std.testing.expectEqualStrings("p1/med-m", capped);
    const weak = try unwrapOk([]const u8, resolveTier(a, providers, "p1/med-m", cfg, "weak", null));
    try std.testing.expectEqualStrings("p1/weak-w", weak);
    const unset = try unwrapOk([]const u8, resolveTier(a, providers, "p1/med-m", cfg, null, null));
    try std.testing.expectEqualStrings("p1/med-m", unset);
    const strong_parent = try unwrapOk([]const u8, resolveTier(a, providers, "p1/strong-s", cfg, "strong", null));
    try std.testing.expectEqualStrings("p1/strong-s", strong_parent);
    const invalid_tier = try unwrapErr([]const u8, resolveTier(a, providers, "p1/med-m", cfg, "huge", null));
    try expectContains(invalid_tier, "invalid model_tier");
    const gated = try unwrapErr([]const u8, resolveTier(a, providers, "p1/med-m", cfg, null, "p1/strong-s"));
    try expectContains(gated, "allow_model");
    const allow = SubagentConfig{ .allow_model = true };
    const exact = try unwrapOk([]const u8, resolveTier(a, providers, "p1/med-m", allow, "weak", "p1/strong-s"));
    try std.testing.expectEqualStrings("p1/strong-s", exact);
    const unknown_model = try unwrapErr([]const u8, resolveTier(a, providers, "p1/med-m", allow, null, "p1/nope"));
    try expectContains(unknown_model, "unknown model");
    const unknown_provider = try unwrapErr([]const u8, resolveTier(a, providers, "p1/med-m", allow, null, "nope/model"));
    try expectContains(unknown_provider, "not found");
    const default_tier = SubagentConfig{ .default_tier = "strong" };
    const defaulted = try unwrapOk([]const u8, resolveTier(a, providers, "p1/med-m", default_tier, null, null));
    try std.testing.expectEqualStrings("p1/med-m", defaulted);
    const ignored_tier = SubagentConfig{ .allow_model_tier = false };
    const fallback = try unwrapOk([]const u8, resolveTier(a, providers, "p1/med-m", ignored_tier, "weak", null));
    try std.testing.expectEqualStrings("p1/med-m", fallback);
}

test "subagent exact model accepts a padded provider default_model" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const providers = try unwrapOk([]const ProviderEntry, parse_providers(a,
        \\[p1]
        \\protocol = "openai"
        \\base_url = "https://one.test/v1"
        \\api_key = "k"
        \\default_model = " p1/m "
        \\
        \\[[p1.models]]
        \\id = "weak-w"
        \\tier = "weak"
        \\
    ));
    const allow = SubagentConfig{ .allow_model = true };
    const spec = try unwrapOk([]const u8, resolveTier(a, providers, "p1/weak-w", allow, null, "p1/m"));
    try std.testing.expectEqualStrings("p1/m", spec);
    const selected = try unwrapOk([]const u8, select_model_spec(a, null, null, providers));
    try std.testing.expectEqualStrings("p1/m", selected);
}

test "resolve exposes providers and subagents config" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var memfs = test_support.MemFs.init(a);
    try memfs.writeText("/home/rui/.config/haha/providers.toml",
        \\[subagents]
        \\max_concurrent = 3
        \\
        \\[p]
        \\protocol = "openai"
        \\base_url = "https://example.test/v1"
        \\api_key = "k"
        \\default_model = "p/m"
        \\
    );
    var env_map = try test_support.EnvMap.fromPairs(a, &[_][2][]const u8{.{ "HOME", "/home/rui" }});
    const cfg = try unwrapOk(ResolvedConfig, resolve(a, env_map.env(), memfs.fs(), null, null));
    try std.testing.expectEqual(@as(u32, 3), cfg.subagents.max_concurrent);
    try std.testing.expectEqual(@as(usize, 1), cfg.providers.len);
}
