//! Minimal frontmatter parsing for `SKILL.md` files.

const std = @import("std");

pub const Fields = struct {
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
    requires: []const []const u8 = &.{},
};

pub const Parsed = struct {
    fields: Fields = .{},
    body: []const u8,
};

pub const SkillFields = struct {
    name: []const u8,
    description: []const u8,
};

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

fn noFrontmatter(source: []const u8) Parsed {
    return .{ .fields = .{}, .body = source };
}

/// Parse optional `---` frontmatter and return fields plus body. Without an
/// opening or closing delimiter the whole content is the body.
pub fn parse(allocator: std.mem.Allocator, source: []const u8) !Parsed {
    const first_nl = std.mem.findScalar(u8, source, '\n') orelse return noFrontmatter(source);
    var first_line = source[0..first_nl];
    if (first_line.len > 0 and first_line[first_line.len - 1] == '\r') {
        first_line = first_line[0 .. first_line.len - 1];
    }
    if (!std.mem.eql(u8, trim(first_line), "---")) return noFrontmatter(source);

    var pos = first_nl + 1;
    while (pos <= source.len) {
        const rest = source[pos..];
        const next_nl = std.mem.findScalar(u8, rest, '\n');
        const line_end = if (next_nl) |n| pos + n else source.len;
        var line = source[pos..line_end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (std.mem.eql(u8, trim(line), "---")) {
            const yaml_text = source[first_nl + 1 .. pos];
            const body_start = if (line_end < source.len) line_end + 1 else source.len;
            const fields = try parseYaml(allocator, yaml_text);
            return .{ .fields = fields, .body = trim(source[body_start..]) };
        }
        if (next_nl == null) break;
        pos = line_end + 1;
    }
    return noFrontmatter(source);
}

pub fn skillFields(fields: Fields, fallback_name: []const u8) SkillFields {
    const name: []const u8 = if (fields.name) |n|
        (if (trim(n).len > 0) n else fallback_name)
    else
        fallback_name;
    return .{
        .name = name,
        .description = fields.description orelse "",
    };
}

const CurrentKey = enum { none, name, description, tags, requires, other };

fn parseYaml(allocator: std.mem.Allocator, yaml_text: []const u8) !Fields {
    var fields = Fields{};
    var tags: std.ArrayList([]const u8) = .empty;
    var requires: std.ArrayList([]const u8) = .empty;
    var current: CurrentKey = .none;
    var lines = std.mem.splitScalar(u8, yaml_text, '\n');
    while (lines.next()) |raw_line| {
        var line = raw_line;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        const trimmed = trim(line);
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        if (std.mem.eql(u8, trimmed, "-") or std.mem.startsWith(u8, trimmed, "- ")) {
            const item_text = trim(trimmed[1..]);
            if (item_text.len == 0) continue;
            const scalar = try parseScalar(allocator, item_text);
            if (scalar) |value| {
                switch (current) {
                    .tags => tags.append(allocator, value) catch return error.OutOfMemory,
                    .requires => requires.append(allocator, value) catch return error.OutOfMemory,
                    else => {},
                }
            }
            continue;
        }

        const colon = findKeyColon(trimmed) orelse {
            current = .none;
            continue;
        };
        const key = trim(trimmed[0..colon]);
        const value = trim(trimmed[colon + 1 ..]);
        if (std.mem.eql(u8, key, "name")) {
            current = .name;
            if (value.len > 0) {
                if (try parseScalar(allocator, value)) |text| fields.name = text;
            }
        } else if (std.mem.eql(u8, key, "description")) {
            current = .description;
            if (value.len > 0) {
                if (try parseScalar(allocator, value)) |text| fields.description = text;
            }
        } else if (std.mem.eql(u8, key, "tags")) {
            current = .tags;
            tags.clearRetainingCapacity();
            try parseListValue(allocator, value, &tags);
        } else if (std.mem.eql(u8, key, "requires")) {
            current = .requires;
            requires.clearRetainingCapacity();
            try parseListValue(allocator, value, &requires);
        } else {
            current = .other;
        }
    }
    fields.tags = tags.toOwnedSlice(allocator) catch return error.OutOfMemory;
    fields.requires = requires.toOwnedSlice(allocator) catch return error.OutOfMemory;
    return fields;
}

fn findKeyColon(line: []const u8) ?usize {
    var quote: u8 = 0;
    for (line, 0..) |ch, index| {
        if (quote != 0) {
            if (ch == quote) quote = 0;
            continue;
        }
        if (ch == '"' or ch == '\'') {
            quote = ch;
            continue;
        }
        if (ch == ':') return index;
    }
    return null;
}

fn parseListValue(allocator: std.mem.Allocator, value: []const u8, out: *std.ArrayList([]const u8)) !void {
    if (value.len == 0) return;
    if (value.len >= 2 and value[0] == '[' and value[value.len - 1] == ']') {
        const inner = value[1 .. value.len - 1];
        var start: usize = 0;
        var quote: u8 = 0;
        var i: usize = 0;
        while (i <= inner.len) : (i += 1) {
            const at_end = i == inner.len;
            const ch: u8 = if (at_end) 0 else inner[i];
            if (!at_end and quote != 0) {
                if (ch == quote) quote = 0;
                continue;
            }
            if (!at_end and (ch == '"' or ch == '\'')) {
                quote = ch;
                continue;
            }
            if (at_end or ch == ',') {
                const part = trim(inner[start..i]);
                if (part.len > 0) {
                    if (try parseScalar(allocator, part)) |item| {
                        out.append(allocator, item) catch return error.OutOfMemory;
                    }
                }
                start = i + 1;
            }
        }
        return;
    }
    if (try parseScalar(allocator, value)) |item| {
        out.append(allocator, item) catch return error.OutOfMemory;
    }
}

fn parseScalar(allocator: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    const text = trim(raw);
    if (text.len == 0) return null;
    if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') {
        const inner = text[1 .. text.len - 1];
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            if (inner[i] == '\\' and i + 1 < inner.len) {
                i += 1;
                const escaped = switch (inner[i]) {
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    '"' => '"',
                    '\\' => '\\',
                    else => inner[i],
                };
                out.append(allocator, escaped) catch return error.OutOfMemory;
            } else {
                out.append(allocator, inner[i]) catch return error.OutOfMemory;
            }
        }
        return out.toOwnedSlice(allocator) catch error.OutOfMemory;
    }
    if (text.len >= 2 and text[0] == '\'' and text[text.len - 1] == '\'') {
        const inner = text[1 .. text.len - 1];
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            if (inner[i] == '\'' and i + 1 < inner.len and inner[i + 1] == '\'') {
                out.append(allocator, '\'') catch return error.OutOfMemory;
                i += 1;
            } else {
                out.append(allocator, inner[i]) catch return error.OutOfMemory;
            }
        }
        return out.toOwnedSlice(allocator) catch error.OutOfMemory;
    }
    if (isNonStringScalar(text)) return null;
    return text;
}

fn isNonStringScalar(text: []const u8) bool {
    if (std.mem.eql(u8, text, "~")) return true;
    if (std.ascii.eqlIgnoreCase(text, "true") or std.ascii.eqlIgnoreCase(text, "false") or
        std.ascii.eqlIgnoreCase(text, "null")) return true;
    if (text[0] == '{') return true;
    if (std.fmt.parseInt(i64, text, 10)) |_| return true else |_| {}
    if (std.fmt.parseFloat(f64, text)) |_| return true else |_| {}
    return false;
}

test "frontmatter missing delimiters scalar list inline and unknown keys" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const plain = try parse(a, "Just body\n");
    try std.testing.expect(plain.fields.name == null);
    try std.testing.expectEqualStrings("Just body\n", plain.body);

    const missing_close = try parse(a, "---\nname: broken\nbody");
    try std.testing.expect(missing_close.fields.name == null);
    try std.testing.expectEqualStrings("---\nname: broken\nbody", missing_close.body);

    const full = try parse(a,
        \\---
        \\name: "release"
        \\description: Cut a tagged release
        \\tags: [git, "release notes"]
        \\requires:
        \\  - changelog
        \\  - 123
        \\unknown: ignored
        \\---
        \\  Body text here
        \\
    );
    try std.testing.expectEqualStrings("release", full.fields.name.?);
    try std.testing.expectEqualStrings("Cut a tagged release", full.fields.description.?);
    try std.testing.expectEqual(@as(usize, 2), full.fields.tags.len);
    try std.testing.expectEqualStrings("git", full.fields.tags[0]);
    try std.testing.expectEqualStrings("release notes", full.fields.tags[1]);
    try std.testing.expectEqual(@as(usize, 1), full.fields.requires.len);
    try std.testing.expectEqualStrings("changelog", full.fields.requires[0]);
    try std.testing.expectEqualStrings("Body text here", full.body);

    const scalar_list = try parse(a,
        \\---
        \\name: solo
        \\tags: one
        \\requires: two
        \\---
        \\body
    );
    try std.testing.expectEqual(@as(usize, 1), scalar_list.fields.tags.len);
    try std.testing.expectEqualStrings("one", scalar_list.fields.tags[0]);
    try std.testing.expectEqual(@as(usize, 1), scalar_list.fields.requires.len);
    try std.testing.expectEqualStrings("two", scalar_list.fields.requires[0]);

    const fallback = skillFields(.{ .name = "", .description = null }, "dir-name");
    try std.testing.expectEqualStrings("dir-name", fallback.name);
    try std.testing.expectEqualStrings("", fallback.description);
}

test "frontmatter ignores non-string fields and empty body" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = try parse(a,
        \\---
        \\name: 42
        \\description: true
        \\tags: [ok, 7, false]
        \\---
        \\body
    );
    try std.testing.expect(parsed.fields.name == null);
    try std.testing.expect(parsed.fields.description == null);
    try std.testing.expectEqual(@as(usize, 1), parsed.fields.tags.len);
    try std.testing.expectEqualStrings("ok", parsed.fields.tags[0]);

    const empty_body = try parse(a, "---\nname: empty\n---\n   \n");
    try std.testing.expectEqualStrings("", empty_body.body);
}
