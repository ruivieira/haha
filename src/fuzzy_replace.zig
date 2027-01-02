//! Fuzzy string replacement ported from nigiri's `fuzzy_replace.lua`.
//! Pure module: `replace` returns the new content or one of the error
//! constants, never touching the filesystem.

const std = @import("std");

pub const NO_MATCH = "old_string not found in file";
pub const MULTIPLE_MATCHES = "old_string matches multiple locations; add surrounding context to make it unique";
pub const EMPTY_OLD_STRING = "old_string must not be empty";

const CONTEXT_AWARE_LINE_MIN: usize = 3;
const CONTEXT_AWARE_MATCH_RATIO_NUM: usize = 4;
const CONTEXT_AWARE_MATCH_RATIO_DEN: usize = 5;

const Allocator = std.mem.Allocator;
const Candidates = []const []const u8;

pub const Applied = struct {
    old: []const u8,
    new: []const u8,
};

pub const ReplaceResult = union(enum) {
    ok: struct {
        content: []const u8,
        approximate: bool,
        count: usize,
        applied: []const Applied,
    },
    err: []const u8,
};

fn isLuaSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn trim(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len and isLuaSpace(s[start])) : (start += 1) {}
    var end: usize = s.len;
    while (end > start and isLuaSpace(s[end - 1])) : (end -= 1) {}
    return s[start..end];
}

fn indentOf(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    return line[0..i];
}

fn dedentPrefixLen(line: []const u8) usize {
    var i: usize = 0;
    while (i < line.len and isLuaSpace(line[i])) : (i += 1) {}
    return i;
}

fn splitLines(a: Allocator, s: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, start, '\n')) |nl| {
        try out.append(a, s[start..nl]);
        start = nl + 1;
    }
    try out.append(a, s[start..]);
    return out.toOwnedSlice(a);
}

fn joinLines(a: Allocator, lines: []const []const u8, start: usize, count: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var j: usize = 0;
    while (j < count) : (j += 1) {
        if (j > 0) try out.append(a, '\n');
        try out.appendSlice(a, lines[start + j]);
    }
    return out.toOwnedSlice(a);
}

fn tableSlice(a: Allocator, lines: []const []const u8, start: usize, count: usize) ![][]const u8 {
    var out = try a.alloc([]const u8, count);
    for (0..count) |j| out[j] = lines[start + j];
    return out;
}

fn eqlOpt(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

const Drift = std.StringHashMap([]const u8);

fn indentDrift(a: Allocator, matched: []const u8, find: []const u8) !?Drift {
    const file_lines = try splitLines(a, matched);
    const model_lines = try splitLines(a, find);
    const paired_by_position = file_lines.len == model_lines.len;
    var drift = Drift.init(a);
    var forgave = false;
    const count = @min(file_lines.len, model_lines.len);
    for (0..count) |i| {
        const file_line = file_lines[i];
        const model_line = model_lines[i];
        const same_line = paired_by_position or std.mem.eql(u8, trim(file_line), trim(model_line));
        if (same_line and trim(file_line).len > 0 and trim(model_line).len > 0) {
            const model_indent = indentOf(model_line);
            const file_indent = indentOf(file_line);
            if (!drift.contains(model_indent)) {
                try drift.put(model_indent, file_indent);
                if (!std.mem.eql(u8, model_indent, file_indent)) forgave = true;
            }
        }
    }
    if (!forgave) return null;
    return drift;
}

fn rebase(a: Allocator, drift: *const Drift, indent: []const u8) ![]const u8 {
    if (drift.get(indent)) |exact_column| return exact_column;
    var deepest: ?[]const u8 = null;
    var it = drift.keyIterator();
    while (it.next()) |model_indent_ptr| {
        const model_indent = model_indent_ptr.*;
        if (model_indent.len < indent.len and std.mem.startsWith(u8, indent, model_indent)) {
            if (deepest == null or model_indent.len > deepest.?.len) deepest = model_indent;
        }
    }
    if (deepest) |base| {
        const mapped = drift.get(base).?;
        return std.mem.concat(a, u8, &.{ mapped, indent[base.len..] });
    }
    return indent;
}

fn indentLessThan(_: void, a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return a.len < b.len;
    return std.mem.order(u8, a, b) == .lt;
}

fn writtenInFileFrame(a: Allocator, drift: *const Drift, replacement: []const u8) !bool {
    var model_indents: std.ArrayList([]const u8) = .empty;
    var kit = drift.keyIterator();
    while (kit.next()) |key| try model_indents.append(a, key.*);
    std.mem.sort([]const u8, model_indents.items, {}, indentLessThan);

    var file_columns = std.StringHashMap(void).init(a);
    for (model_indents.items) |model_indent| {
        try file_columns.put(drift.get(model_indent).?, {});
    }
    const model_base: ?[]const u8 = if (model_indents.items.len > 0) model_indents.items[0] else null;
    const file_base: ?[]const u8 = if (model_base) |base| drift.get(base) else null;

    var every_column_known = true;
    var replacement_base: ?[]const u8 = null;
    const lines = try splitLines(a, replacement);
    for (lines) |line| {
        if (trim(line).len > 0) {
            const indent = indentOf(line);
            every_column_known = every_column_known and file_columns.contains(indent);
            if (replacement_base == null or indent.len < replacement_base.?.len) {
                replacement_base = indent;
            }
        }
    }
    return every_column_known or (eqlOpt(replacement_base, file_base) and !eqlOpt(file_base, model_base));
}

fn reindent(a: Allocator, matched: []const u8, find: []const u8, replacement: []const u8) ![]const u8 {
    var drift_opt = try indentDrift(a, matched, find);
    if (drift_opt == null) return replacement;
    const drift = &drift_opt.?;
    if (try writtenInFileFrame(a, drift, replacement)) return replacement;

    const lines = try splitLines(a, replacement);
    var out: std.ArrayList([]const u8) = .empty;
    for (lines) |line| {
        if (trim(line).len == 0) {
            try out.append(a, line);
        } else {
            const indent = indentOf(line);
            const rebased = try rebase(a, drift, indent);
            const combined = try std.mem.concat(a, u8, &.{ rebased, line[indent.len..] });
            try out.append(a, combined);
        }
    }
    return joinLines(a, out.items, 0, out.items.len);
}

const EscapeMap = struct {
    from: u8,
    to: u8,
};

const escape_map = [_]EscapeMap{
    .{ .from = 'n', .to = '\n' },
    .{ .from = 't', .to = '\t' },
    .{ .from = 'r', .to = '\r' },
    .{ .from = '\'', .to = '\'' },
    .{ .from = '"', .to = '"' },
    .{ .from = '`', .to = '`' },
    .{ .from = '\\', .to = '\\' },
    .{ .from = '$', .to = '$' },
    .{ .from = '\n', .to = '\n' },
};

fn escapeMapLookup(c: u8) ?u8 {
    for (escape_map) |entry| {
        if (entry.from == c) return entry.to;
    }
    return null;
}

fn unescape(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '\\') {
            try out.append(a, s[i]);
            i += 1;
        } else {
            if (i + 1 >= s.len) {
                try out.append(a, '\\');
                i += 1;
                continue;
            }
            const next = s[i + 1];
            if (escapeMapLookup(next)) |mapped| {
                try out.append(a, mapped);
                i += 2;
            } else {
                try out.append(a, '\\');
                try out.append(a, next);
                i += 2;
            }
        }
    }
    return out.toOwnedSlice(a);
}

const unicode_spaces = [_][]const u8{
    "\xc2\x85",
    "\xc2\xa0",
    "\xe1\x9a\x80",
    "\xe2\x80\x80",
    "\xe2\x80\x81",
    "\xe2\x80\x82",
    "\xe2\x80\x83",
    "\xe2\x80\x84",
    "\xe2\x80\x85",
    "\xe2\x80\x86",
    "\xe2\x80\x87",
    "\xe2\x80\x88",
    "\xe2\x80\x89",
    "\xe2\x80\x8a",
    "\xe2\x80\xa8",
    "\xe2\x80\xa9",
    "\xe2\x80\xaf",
    "\xe2\x81\x9f",
    "\xe3\x80\x80",
};

fn hasUnicodeSpaceLead(s: []const u8) bool {
    for (s) |c| {
        if (c == 0xc2 or c == 0xe1 or c == 0xe2 or c == 0xe3) return true;
    }
    return false;
}

fn replaceLiteralAll(a: Allocator, s: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    if (needle.len == 0) return a.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, s, pos, needle)) |idx| {
        try out.appendSlice(a, s[pos..idx]);
        try out.appendSlice(a, replacement);
        pos = idx + needle.len;
    }
    try out.appendSlice(a, s[pos..]);
    return out.toOwnedSlice(a);
}

fn normalizeWhitespace(a: Allocator, input: []const u8) ![]u8 {
    var s: []const u8 = try a.dupe(u8, input);
    if (hasUnicodeSpaceLead(s)) {
        for (unicode_spaces) |space| {
            s = try replaceLiteralAll(a, s, space, " ");
        }
    }
    var collapsed: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (isLuaSpace(s[i])) {
            while (i < s.len and isLuaSpace(s[i])) : (i += 1) {}
            try collapsed.append(a, ' ');
        } else {
            try collapsed.append(a, s[i]);
            i += 1;
        }
    }
    var result: []const u8 = collapsed.items;
    if (result.len > 0 and result[0] == ' ') result = result[1..];
    if (result.len > 0 and result[result.len - 1] == ' ') result = result[0 .. result.len - 1];
    return a.dupe(u8, result);
}

const PatternToken = union(enum) {
    literal: []const u8,
    whitespace_plus,
};

fn buildWhitespacePattern(a: Allocator, normalized_find: []const u8) ![]PatternToken {
    var words: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, normalized_find, start, ' ')) |sp| {
        try words.append(a, normalized_find[start..sp]);
        start = sp + 1;
    }
    try words.append(a, normalized_find[start..]);

    var tokens: std.ArrayList(PatternToken) = .empty;
    for (words.items, 0..) |word, i| {
        if (i > 0) try tokens.append(a, .whitespace_plus);
        try tokens.append(a, .{ .literal = word });
    }
    return tokens.toOwnedSlice(a);
}

fn matchPatternFrom(tokens: []const PatternToken, ti: usize, line: []const u8, pos: usize) ?usize {
    if (ti >= tokens.len) return pos;
    switch (tokens[ti]) {
        .literal => |word| {
            if (pos + word.len > line.len) return null;
            if (!std.mem.eql(u8, line[pos .. pos + word.len], word)) return null;
            return matchPatternFrom(tokens, ti + 1, line, pos + word.len);
        },
        .whitespace_plus => {
            var end = pos;
            while (end < line.len and isLuaSpace(line[end])) : (end += 1) {}
            if (end == pos) return null;
            var p = end;
            while (p >= pos + 1) : (p -= 1) {
                if (matchPatternFrom(tokens, ti + 1, line, p)) |matched_end| return matched_end;
                if (p == pos + 1) break;
            }
            return null;
        },
    }
}

fn substringWhitespaceMatch(a: Allocator, line: []const u8, normalized_line: []const u8, normalized_find: []const u8) !?[]const u8 {
    if (std.mem.indexOf(u8, normalized_line, normalized_find) == null or std.mem.eql(u8, normalized_line, normalized_find)) {
        return null;
    }
    const tokens = try buildWhitespacePattern(a, normalized_find);
    if (tokens.len == 0) return null;
    var start: usize = 0;
    while (start <= line.len) : (start += 1) {
        if (matchPatternFrom(tokens, 0, line, start)) |end| {
            return line[start..end];
        }
        if (start == line.len) break;
    }
    return null;
}

fn stripCommonIndent(a: Allocator, lines: []const []const u8) ![]u8 {
    var min_indent: usize = std.math.maxInt(usize);
    for (lines) |line| {
        if (trim(line).len != 0) {
            const indent = dedentPrefixLen(line);
            if (indent < min_indent) min_indent = indent;
        }
    }
    if (min_indent == std.math.maxInt(usize)) min_indent = 0;

    var out: std.ArrayList(u8) = .empty;
    for (lines, 0..) |line, i| {
        if (i > 0) try out.append(a, '\n');
        if (trim(line).len == 0) {
            try out.appendSlice(a, line);
        } else {
            try out.appendSlice(a, line[min_indent..]);
        }
    }
    return out.toOwnedSlice(a);
}

fn exact(a: Allocator, _: []const u8, find: []const u8) !Candidates {
    var out = try a.alloc([]const u8, 1);
    out[0] = find;
    return out;
}

fn lineTrimmed(a: Allocator, content: []const u8, find: []const u8) !Candidates {
    const content_lines = try splitLines(a, content);
    var search_lines = try splitLines(a, find);
    const find_ends_with_newline = search_lines.len > 0 and search_lines[search_lines.len - 1].len == 0;
    if (find_ends_with_newline) {
        search_lines = search_lines[0 .. search_lines.len - 1];
    }
    if (search_lines.len == 0 or search_lines.len > content_lines.len) return &.{};

    var results: std.ArrayList([]const u8) = .empty;
    const limit = content_lines.len - search_lines.len + 1;
    for (0..limit) |i| {
        var all_match = true;
        for (0..search_lines.len) |j| {
            const cl = trim(content_lines[i + j]);
            const sl = trim(search_lines[j]);
            if (!std.mem.eql(u8, cl, sl)) {
                all_match = false;
                break;
            }
        }
        if (all_match) {
            const joined = try joinLines(a, content_lines, i, search_lines.len);
            if (find_ends_with_newline and i + search_lines.len < content_lines.len) {
                try results.append(a, try std.mem.concat(a, u8, &.{ joined, "\n" }));
            } else {
                try results.append(a, joined);
            }
        }
    }
    return results.toOwnedSlice(a);
}

fn indentationFlexible(a: Allocator, content: []const u8, find: []const u8) !Candidates {
    const find_lines = try splitLines(a, find);
    const content_lines = try splitLines(a, content);
    if (find_lines.len == 0 or find_lines.len > content_lines.len) return &.{};

    const normalized_find = try stripCommonIndent(a, find_lines);
    const first_dedented = find_lines[0][dedentPrefixLen(find_lines[0])..];
    var results: std.ArrayList([]const u8) = .empty;
    const limit = content_lines.len - find_lines.len + 1;
    for (0..limit) |i| {
        if (!std.mem.eql(u8, content_lines[i][dedentPrefixLen(content_lines[i])..], first_dedented)) continue;
        const block = try tableSlice(a, content_lines, i, find_lines.len);
        const stripped = try stripCommonIndent(a, block);
        if (std.mem.eql(u8, stripped, normalized_find)) {
            try results.append(a, try joinLines(a, block, 0, block.len));
        }
    }
    return results.toOwnedSlice(a);
}

fn trimmedBoundary(a: Allocator, content: []const u8, find: []const u8) !Candidates {
    const trimmed = trim(find);
    if (std.mem.eql(u8, trimmed, find)) return &.{};

    var results: std.ArrayList([]const u8) = .empty;
    if (std.mem.indexOf(u8, content, trimmed) != null) {
        try results.append(a, trimmed);
    }

    const find_lines = try splitLines(a, find);
    const content_lines = try splitLines(a, content);
    if (find_lines.len > 1 and find_lines.len <= content_lines.len) {
        const limit = content_lines.len - find_lines.len + 1;
        for (0..limit) |i| {
            const joined = try joinLines(a, content_lines, i, find_lines.len);
            if (std.mem.eql(u8, trim(joined), trimmed)) {
                try results.append(a, joined);
            }
        }
    }
    return results.toOwnedSlice(a);
}

fn joinNormalized(a: Allocator, normalized_lines: []const []const u8, start: usize, count: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var first = true;
    for (0..count) |k| {
        const line = normalized_lines[start + k];
        if (line.len == 0) continue;
        if (!first) try out.append(a, ' ');
        first = false;
        try out.appendSlice(a, line);
    }
    return out.toOwnedSlice(a);
}

fn whitespaceNormalized(a: Allocator, content: []const u8, find: []const u8) !Candidates {
    const normalized_find = try normalizeWhitespace(a, find);
    const content_lines = try splitLines(a, content);
    const normalized_lines = try a.alloc([]const u8, content_lines.len);
    var results: std.ArrayList([]const u8) = .empty;

    for (content_lines, 0..) |line, i| {
        const normalized_line = try normalizeWhitespace(a, line);
        normalized_lines[i] = normalized_line;
        if (std.mem.eql(u8, normalized_line, normalized_find)) {
            try results.append(a, line);
        } else if (try substringWhitespaceMatch(a, line, normalized_line, normalized_find)) |matched| {
            try results.append(a, matched);
        }
    }

    const find_lines = try splitLines(a, find);
    const count = find_lines.len;
    if (count > 1 and count <= content_lines.len) {
        const limit = content_lines.len - count + 1;
        for (0..limit) |i| {
            const first = normalized_lines[i];
            const first_ok = normalized_find.len >= first.len and std.mem.startsWith(u8, normalized_find, first);
            if (!first_ok) continue;
            const joined_norm = try joinNormalized(a, normalized_lines, i, count);
            if (std.mem.eql(u8, joined_norm, normalized_find)) {
                try results.append(a, try joinLines(a, content_lines, i, count));
            }
        }
    }
    return results.toOwnedSlice(a);
}

fn escapeNormalized(a: Allocator, content: []const u8, unescaped_find: []const u8) !Candidates {
    var results: std.ArrayList([]const u8) = .empty;
    if (std.mem.indexOf(u8, content, unescaped_find) != null) {
        try results.append(a, unescaped_find);
    }

    const content_lines = try splitLines(a, content);
    const find_lines = try splitLines(a, unescaped_find);
    if (find_lines.len > 1 and find_lines.len <= content_lines.len) {
        const limit = content_lines.len - find_lines.len + 1;
        for (0..limit) |i| {
            const joined = try joinLines(a, content_lines, i, find_lines.len);
            const unescaped_joined = try unescape(a, joined);
            if (std.mem.eql(u8, unescaped_joined, unescaped_find)) {
                try results.append(a, joined);
            }
        }
    }
    return results.toOwnedSlice(a);
}

fn contextAware(a: Allocator, content: []const u8, find: []const u8) !Candidates {
    const content_lines = try splitLines(a, content);
    var find_lines = try splitLines(a, find);
    const find_ends_with_newline = find_lines.len > 0 and find_lines[find_lines.len - 1].len == 0;
    if (find_ends_with_newline) {
        find_lines = find_lines[0 .. find_lines.len - 1];
    }
    if (find_lines.len < CONTEXT_AWARE_LINE_MIN) return &.{};

    const first_trimmed = trim(find_lines[0]);
    const last_trimmed = trim(find_lines[find_lines.len - 1]);
    var results: std.ArrayList([]const u8) = .empty;
    for (0..content_lines.len) |i| {
        if (!std.mem.eql(u8, trim(content_lines[i]), first_trimmed)) continue;
        const e = i + find_lines.len;
        if (e > content_lines.len) continue;
        if (!std.mem.eql(u8, trim(content_lines[e - 1]), last_trimmed)) continue;

        var matching: usize = 0;
        var total: usize = 0;
        var k: usize = 1;
        while (k + 1 < find_lines.len) : (k += 1) {
            const bl = trim(content_lines[i + k]);
            const fl = trim(find_lines[k]);
            if (bl.len != 0 or fl.len != 0) {
                total += 1;
                if (std.mem.eql(u8, bl, fl)) matching += 1;
            }
        }
        if (total == 0 or matching * CONTEXT_AWARE_MATCH_RATIO_DEN >= total * CONTEXT_AWARE_MATCH_RATIO_NUM) {
            const joined = try joinLines(a, content_lines, i, find_lines.len);
            if (find_ends_with_newline and i + find_lines.len < content_lines.len) {
                try results.append(a, try std.mem.concat(a, u8, &.{ joined, "\n" }));
            } else {
                try results.append(a, joined);
            }
        }
    }
    return results.toOwnedSlice(a);
}

fn occurrences(a: Allocator, content: []const u8, matched: []const u8) ![]usize {
    var at: std.ArrayList(usize) = .empty;
    if (matched.len == 0) return at.toOwnedSlice(a);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, content, pos, matched)) |s| {
        try at.append(a, s);
        pos = s + matched.len;
    }
    return at.toOwnedSlice(a);
}

const Span = struct {
    start: usize,
    len: usize,
    matched: []const u8,
};

fn spanOrder(_: void, lhs: Span, rhs: Span) bool {
    if (lhs.start != rhs.start) return lhs.start < rhs.start;
    return lhs.len > rhs.len;
}

fn collectSpans(a: Allocator, content: []const u8, candidates: Candidates) ![]Span {
    var all: std.ArrayList(Span) = .empty;
    var seen = std.StringHashMap(void).init(a);
    defer seen.deinit();
    for (candidates) |matched| {
        if (matched.len == 0) continue;
        if (seen.contains(matched)) continue;
        try seen.put(matched, {});
        const at = try occurrences(a, content, matched);
        for (at) |start| {
            try all.append(a, .{ .start = start, .len = matched.len, .matched = matched });
        }
    }
    std.mem.sort(Span, all.items, {}, spanOrder);

    var spans: std.ArrayList(Span) = .empty;
    var last_end: usize = 0;
    var have_prev = false;
    for (all.items) |span| {
        if (have_prev and span.start < last_end) continue;
        try spans.append(a, span);
        last_end = span.start + span.len;
        have_prev = true;
    }
    return spans.toOwnedSlice(a);
}

const StrategyResult = union(enum) {
    none,
    multiple,
    ok: struct {
        content: []const u8,
        count: usize,
        applied: []const Applied,
    },
};

fn applyStrategy(
    a: Allocator,
    content: []const u8,
    candidates: Candidates,
    find: []const u8,
    replacement: []const u8,
    replace_all: bool,
) !StrategyResult {
    const spans = try collectSpans(a, content, candidates);
    if (spans.len == 0) return .none;
    if (!replace_all and spans.len > 1) return .multiple;

    var out: std.ArrayList(u8) = .empty;
    var applied: std.ArrayList(Applied) = .empty;
    var pos: usize = 0;
    for (spans) |span| {
        try out.appendSlice(a, content[pos..span.start]);
        const starts_line = span.start == 0 or content[span.start - 1] == '\n';
        const text = if (starts_line)
            try reindent(a, span.matched, find, replacement)
        else
            replacement;
        try out.appendSlice(a, text);
        try applied.append(a, .{ .old = span.matched, .new = text });
        pos = span.start + span.len;
    }
    try out.appendSlice(a, content[pos..]);
    return .{ .ok = .{
        .content = try out.toOwnedSlice(a),
        .count = spans.len,
        .applied = try applied.toOwnedSlice(a),
    } };
}

fn finishResult(allocator: Allocator, res: anytype, approximate: bool) !ReplaceResult {
    const applied = try allocator.alloc(Applied, res.applied.len);
    for (res.applied, 0..) |span, i| {
        applied[i] = .{
            .old = try allocator.dupe(u8, span.old),
            .new = try allocator.dupe(u8, span.new),
        };
    }
    return .{ .ok = .{
        .content = try allocator.dupe(u8, res.content),
        .approximate = approximate,
        .count = res.count,
        .applied = applied,
    } };
}

fn tryStrategy(
    allocator: Allocator,
    a: Allocator,
    content: []const u8,
    candidates: Candidates,
    find: []const u8,
    replacement: []const u8,
    replace_all: bool,
    approximate: bool,
) !?ReplaceResult {
    switch (try applyStrategy(a, content, candidates, find, replacement, replace_all)) {
        .none => return null,
        .multiple => return .{ .err = MULTIPLE_MATCHES },
        .ok => |res| return try finishResult(allocator, res, approximate),
    }
}

const Replacer = *const fn (Allocator, []const u8, []const u8) anyerror!Candidates;

const replacers = [_]Replacer{
    exact,
    lineTrimmed,
    whitespaceNormalized,
    indentationFlexible,
};

/// Replace `old_string` with `new_string` in `content`, tolerating small
/// whitespace and indentation drift. Returns the new content plus whether a
/// span was matched approximately, how many spans were replaced, and the
/// matched/replacement text actually applied, or one of the error constants.
pub fn replace(
    allocator: Allocator,
    content: []const u8,
    old_string: []const u8,
    new_string: []const u8,
    replace_all: bool,
) !ReplaceResult {
    if (old_string.len == 0) return .{ .err = EMPTY_OLD_STRING };

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    for (replacers) |replacer| {
        const candidates = try replacer(a, content, old_string);
        if (try tryStrategy(allocator, a, content, candidates, old_string, new_string, replace_all, false)) |res| {
            return res;
        }
    }

    const unescaped = try unescape(a, old_string);
    if (!std.mem.eql(u8, unescaped, old_string)) {
        const candidates = try escapeNormalized(a, content, unescaped);
        const unescaped_new = try unescape(a, new_string);
        if (try tryStrategy(allocator, a, content, candidates, unescaped, unescaped_new, replace_all, false)) |res| {
            return res;
        }
    }

    {
        const candidates = try trimmedBoundary(a, content, old_string);
        if (try tryStrategy(allocator, a, content, candidates, old_string, new_string, replace_all, false)) |res| {
            return res;
        }
    }
    {
        const candidates = try contextAware(a, content, old_string);
        if (try tryStrategy(allocator, a, content, candidates, old_string, new_string, replace_all, true)) |res| {
            return res;
        }
    }

    return .{ .err = NO_MATCH };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectReplace(
    content: []const u8,
    old: []const u8,
    new: []const u8,
    replace_all: bool,
    expected: []const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const res = try replace(arena, content, old, new, replace_all);
    switch (res) {
        .ok => |ok| try testing.expectEqualStrings(expected, ok.content),
        .err => |msg| {
            std.debug.print("unexpected error: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    }
}

fn expectReplaceErr(content: []const u8, old: []const u8, new: []const u8, replace_all: bool, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const res = try replace(arena, content, old, new, replace_all);
    switch (res) {
        .ok => return error.TestUnexpectedResult,
        .err => |msg| try testing.expectEqualStrings(expected, msg),
    }
}

test "fuzzy replace upstream cases" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const R = "REPLACED";

    try expectReplace("fn foo() {}\nfn bar() {}", "fn foo() {}", R, false, "REPLACED\nfn bar() {}");
    try expectReplace("aaa\nbbb\n", "bbb", R, false, "aaa\nREPLACED\n");
    try expectReplace("aaa\nbbb", "bbb", R, false, "aaa\nREPLACED");

    const exact_res = try replace(arena, "fn foo() {}", "fn foo() {}", R, false);
    try testing.expect(!exact_res.ok.approximate);
    const collapsed = try replace(arena, "let   x  =   1;", "let x = 1;", R, false);
    try testing.expect(!collapsed.ok.approximate);
    const indented = try replace(arena, "    fn f() {}", "fn f() {}", R, false);
    try testing.expect(!indented.ok.approximate);
    const escaped = try replace(arena, "let s = \"hello\nworld\";", "let s = \"hello\\nworld\";", R, false);
    try testing.expect(!escaped.ok.approximate);
    const anchored = try replace(
        arena,
        "fn h() {\n    validate();\n    process();\n    save();\n    log();\n    respond();\n}",
        "fn h() {\n    validate();\n    WRONG();\n    save();\n    log();\n    respond();\n}",
        R,
        false,
    );
    try testing.expect(anchored.ok.approximate);

    try expectReplace("foo:\n  bar\nbaz", "\nfoo:\n  bar\n", "\nfoo:\n  qux\n", false, "\nfoo:\n  qux\n\nbaz");
    try expectReplace(
        "class Foo\n  def bar\n    baz(\n      a,\n    )\n  end\nend\n",
        "def bar\n  baz(\n    a,\n  )\nend",
        "def bar\n  baz(\n    a,\n    b,\n  )\nend",
        false,
        "class Foo\n  def bar\n    baz(\n      a,\n      b,\n    )\n  end\nend\n",
    );
    try expectReplace(
        "class A\n  def f\n    x\n  end\nend\n",
        "def f\n  x\nend",
        "  def f\n    y\n  end",
        false,
        "class A\n  def f\n    y\n  end\nend\n",
    );
    try expectReplace(
        "\tfn f() {\n\t\tif x {\n\t\t\tg();\n\t\t}\n\t}",
        "fn f() {\n    if x {\n        g();\n    }\n}",
        "fn f() {\n    if x {\n        h();\n    }\n}",
        false,
        "\tfn f() {\n\t\tif x {\n\t\t\th();\n\t\t}\n\t}",
    );
    try expectReplace(
        "def f():\n    a = 1 \n    return a\n",
        "    a = 1\n    return a",
        "    a = 1\n    return a\n\n\ndef g():\n    return 2",
        false,
        "def f():\n    a = 1\n    return a\n\n\ndef g():\n    return 2\n",
    );
    try expectReplace(
        "def f():\n    if x:\n        a()\n    return 1\n",
        "if x:\na()",
        "    if x:\n        if y:\n            a()",
        false,
        "def f():\n    if x:\n        if y:\n            a()\n    return 1\n",
    );
    try expectReplace(
        "def f():\n    if x:\n        a()\n    return 1\n",
        "if x:\na()",
        "if x:\n    if y:\n        a()",
        false,
        "def f():\n    if x:\n        if y:\n            a()\n    return 1\n",
    );
    try expectReplace(
        "if x:\n    a()\n",
        "if x:\n  a()",
        "if x:\n    a()\n    b()",
        false,
        "if x:\n    a()\n    b()\n",
    );
    try expectReplace(
        "if x:\n    a()\n",
        "if x:\n  a()",
        "if x:\n  a()\n  b()",
        false,
        "if x:\n    a()\n    b()\n",
    );
    try expectReplace(
        "def f():\n    if x:\n        a()\n    return 1\n",
        "  if x:\n    a()",
        "    if x:\n        if y:\n            a()",
        false,
        "def f():\n    if x:\n        if y:\n            a()\n    return 1\n",
    );
    try expectReplace(
        "def f():\n    a = 1\n    return a\n",
        "  a = 1\n  return a",
        "  a = 1\n  return a\n\n\ndef g():\n  return 2",
        false,
        "def f():\n    a = 1\n    return a\n\n\ndef g():\n    return 2\n",
    );
    try expectReplace(
        "def f():\n    a = 1\n# TODO\n    b = 2\n",
        "  a = 1\n# TODO\n  b = 2",
        "  a = 1\n  b = 2",
        false,
        "def f():\n    a = 1\n    b = 2\n",
    );
    try expectReplace(
        "M = \"\"\"\n\tgcc x.c\n\"\"\"\n\ndef g():\n    if x:\n        foo()\n",
        "  if x:\n    foo()",
        "  if x:\n    foo()\n    baz()",
        false,
        "M = \"\"\"\n\tgcc x.c\n\"\"\"\n\ndef g():\n    if x:\n        foo()\n        baz()\n",
    );
    try expectReplace(
        "    let x = compute(a,  b);",
        "compute(a, b)",
        "compute(c, d)",
        false,
        "    let x = compute(c, d);",
    );
    try expectReplace(
        "  a();\n  b();\nx\n  a();\n  b();\n",
        "a();\nb();",
        "a();\nc();\nb();",
        true,
        "  a();\n  c();\n  b();\nx\n  a();\n  c();\n  b();\n",
    );
    try expectReplace(
        "  a\n  b\n",
        "  a\n  b",
        "  a\n      b",
        false,
        "  a\n      b\n",
    );
    try expectReplace("let   x  =   1;", "let x = 1;", R, false, "REPLACED");
    try expectReplace("    let   x  =   compute(a,  b);", "compute(a, b)", R, false, "    let   x  =   REPLACED;");
    try expectReplace("let s = \"hello\nworld\";", "let s = \"hello\\nworld\";", R, false, "REPLACED");
    try expectReplace("col1\tcol2\tcol3", "col1\\tcol2\\tcol3", R, false, "REPLACED");
    try expectReplace(
        "fn h() {\n    validate();\n    process();\n    save();\n    log();\n    respond();\n}",
        "fn h() {\n    validate();\n    WRONG();\n    save();\n    log();\n    respond();\n}",
        R,
        false,
        "REPLACED",
    );
    try expectReplaceErr(
        "fn test() {\n    let x = 1;\n    let y = 2;\n}",
        "fn test() {\n    let x = 99;\n    let y = 2;\n}",
        R,
        false,
        NO_MATCH,
    );
    try expectReplaceErr("fn foo() {}", "MISSING", "x", false, NO_MATCH);
    try expectReplaceErr("let x = 1;\nlet x = 1;", "let x = 1;", "x", false, MULTIPLE_MATCHES);
    try expectReplace(
        "fn a() {\n    unrelated();\n}\nfn a() {\n    target();\n}",
        "fn a() {\n    target();\n}",
        R,
        false,
        "fn a() {\n    unrelated();\n}\nREPLACED",
    );
    try expectReplace(
        "fn foo() {}\n  fn foo() {}",
        "  fn foo() {}",
        R,
        false,
        "fn foo() {}\nREPLACED",
    );
    try expectReplace("    a\n\n    b", "a\n\nb", R, false, "    REPLACED");
    try expectReplaceErr(
        "aaa\nbbb\nccc\nfn test() {",
        "fn test() {\n    body();\n}",
        "x",
        false,
        NO_MATCH,
    );
    try expectReplaceErr(
        "impl Widget {\n    fn tick(&mut self) {\n        let counter = self.ticks;\n        if counter > 0 {\n            return;\n        }\n        self.turn(counter);\n    }\n}\n",
        "    fn tick(&mut self) {\n        let counter = self.ticks;\n        if counter > 0 {\n            return;\n        }\n        self.turn(counter + self.spool());\n    }\n\n    fn stop(&mut self) {\n        self.motor.halt();\n    }",
        R,
        false,
        NO_MATCH,
    );
    try expectReplace("print(\"hello\")", "print(\\\"hello\\\")", "print(\\\"world\\\")", false, "print(\"world\")");
    try expectReplace("say(\"a\")\nsay(\"b\")", "say(\\\"a\\\")", "say(\\\"x\\\")", true, "say(\"x\")\nsay(\"b\")");
    try expectReplace("aXbXc", "X", "Y", true, "aYbYc");
    try expectReplaceErr("", "x", "y", false, NO_MATCH);
    try expectReplaceErr("abc", "", "x", false, EMPTY_OLD_STRING);
    try expectReplaceErr("abc", "", "x", true, EMPTY_OLD_STRING);
    try expectReplaceErr("a\n\nb", "   ", "x", true, NO_MATCH);
    try expectReplaceErr("abc", "xyz", "y", true, NO_MATCH);
    try expectReplace("let  x = 1;\nlet  x = 1;", "let x = 1;", "let x = 2;", true, "let x = 2;\nlet x = 2;");
    try expectReplace(
        "fn f() {\n    a();\n}\nfn f() {\n    a();\n}",
        "fn f() {\n    a();\n}",
        "fn g() {}",
        true,
        "fn g() {}\nfn g() {}",
    );
    try expectReplace("assert(x % 2 == 0);\nfoo(a+b).bar;", "assert(x % 2 == 0);", R, false, "REPLACED\nfoo(a+b).bar;");
    try expectReplace("path\\name", "path\\\\name", R, false, "REPLACED");
    try expectReplace("aaa", "aa", "b", true, "ba");
    try expectReplace("let x = 1;\nlet  x = 1;", "let x = 1;", R, false, "REPLACED\nlet  x = 1;");
    try expectReplace(
        "if x:\n    a()\n        b()\n",
        "\ta()\n b()",
        "    a()\n      c()",
        false,
        "if x:\n    a()\n      c()\n",
    );
    try expectReplace("// こんにちは世界\n// hello", "// こんにちは世界", R, false, "REPLACED\n// hello");
}

test "fuzzy replace preserves trailing newline in line trimmed matches" {
    try expectReplace(
        "  a\n  b\nc\n",
        "a\nb\n",
        "x\ny\n",
        false,
        "  x\n  y\nc\n",
    );
    try expectReplace(
        "  a\n  b",
        "a\nb\n",
        "x\ny\n",
        false,
        "  x\n  y\n",
    );
}

test "fuzzy replace treats ambiguous matches across candidates as multiple" {
    try expectReplaceErr("  foo\n\tfoo\n", "foo", "x", false, MULTIPLE_MATCHES);
    try expectReplace("  foo\n\tfoo\n", "foo", "x", true, "  x\n\tx\n");
}

test "fuzzy replace replace_all applies every matching span with its indentation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try replace(arena, "  a\n  b\n\ta\n\tb\n", "a\nb", "x\ny", true);
    try testing.expectEqual(@as(usize, 2), res.ok.count);
    try testing.expectEqualStrings("  x\n  y\n\tx\n\ty\n", res.ok.content);
}

test "fuzzy replace reports the applied text after escape normalization" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try replace(arena, "say(\"a\")\n", "say(\\\"a\\\")", "say(\\\"x\\ny\\\")", false);
    try testing.expectEqualStrings("say(\"x\ny\")\n", res.ok.content);
    try testing.expectEqual(@as(usize, 1), res.ok.applied.len);
    try testing.expectEqualStrings("say(\"a\")", res.ok.applied[0].old);
    try testing.expectEqualStrings("say(\"x\ny\")", res.ok.applied[0].new);
}

test "fuzzy replace consumes trailing newline in context-aware matches" {
    try expectReplace(
        "header\na\nb\nc\nSTALE\ne\nf\ng\ntail\n",
        "a\nb\nc\nWRONG\ne\nf\ng\n",
        "A\nB\nC\nD\nE\nF\nG\n",
        false,
        "header\nA\nB\nC\nD\nE\nF\nG\ntail\n",
    );
}

test "fuzzy replace deduplicates identical candidate matches" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var content: std.ArrayList(u8) = .empty;
    var expected: std.ArrayList(u8) = .empty;
    for (0..200) |_| {
        try content.appendSlice(arena, "  a\n  b\n");
        try expected.appendSlice(arena, "  x\n  y\n");
    }
    const res = try replace(arena, content.items, "a\nb", "x\ny", true);
    try testing.expectEqual(@as(usize, 200), res.ok.count);
    try testing.expectEqualStrings(expected.items, res.ok.content);
}
