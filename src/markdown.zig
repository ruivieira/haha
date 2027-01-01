//! Markdown parsing and rendering for haha, ported from Blood's
//! `haha.markdown` module. All output text and strings are allocated from the
//! allocator passed in (callers normally use an arena and do not free
//! individual strings).

const std = @import("std");
const text = @import("text.zig");
const syntax = @import("syntax.zig");

const BULLET: []const u8 = "• ";
const LIST_INDENT_STEP: u64 = 2;
const MAX_HEADING_LEVEL: u64 = 6;
const FENCE_MIN: usize = 3;

pub const CODE_BAR: []const u8 = "│ ";
pub const CODE_BAR_WRAP: []const u8 = "│";
pub const TOOL_OUTPUT_MAX_LINE_BYTES: u64 = 1_500;

const HR_CHAR: []const u8 = "─";
const MIN_COL_WIDTH: u64 = 5;
const LONG_LINE_SUFFIX: []const u8 = "...";
const ASCII_WS: []const u8 = " \t\r\n\x0b\x0c";

pub const Emphasis = struct {
    bold: bool = false,
    italic: bool = false,
    strike: bool = false,
    underline: bool = false,

    pub fn new() Emphasis {
        return .{};
    }

    pub fn boldEmphasis() Emphasis {
        return .{ .bold = true };
    }

    pub fn italicEmphasis() Emphasis {
        return .{ .italic = true };
    }

    pub fn boldItalic() Emphasis {
        return .{ .bold = true, .italic = true };
    }

    pub fn strikeEmphasis() Emphasis {
        return .{ .strike = true };
    }

    pub fn underlineEmphasis() Emphasis {
        return .{ .underline = true };
    }

    pub fn merge(a: Emphasis, b: Emphasis) Emphasis {
        return .{
            .bold = a.bold or b.bold,
            .italic = a.italic or b.italic,
            .strike = a.strike or b.strike,
            .underline = a.underline or b.underline,
        };
    }

    pub fn isEmpty(e: Emphasis) bool {
        return !e.bold and !e.italic and !e.strike and !e.underline;
    }
};

pub const SpanKind = enum {
    Text,
    Code,
};

pub const InlineSpan = struct {
    text: []const u8,
    kind: SpanKind,
    emphasis: Emphasis,

    pub fn textSpan(allocator: std.mem.Allocator, s: []const u8, emphasis: Emphasis) !InlineSpan {
        return .{
            .text = try allocator.dupe(u8, s),
            .kind = .Text,
            .emphasis = emphasis,
        };
    }

    pub fn codeSpan(allocator: std.mem.Allocator, s: []const u8, emphasis: Emphasis) !InlineSpan {
        return .{
            .text = try allocator.dupe(u8, s),
            .kind = .Code,
            .emphasis = emphasis,
        };
    }
};

pub const BlockKind = union(enum) {
    Paragraph,
    Heading: struct { level: u8 },
    UnorderedListItem: struct { depth: u64 },
    OrderedListItem: struct { depth: u64, marker: []const u8 },
    HorizontalRule,
};

pub const LineBlock = struct {
    kind: BlockKind,
    @"inline": []const u8,
};

pub const TableRow = []const []const u8;

pub const Block = union(enum) {
    Lines: struct { items: []LineBlock },
    Code: struct { lang: []const u8, code: []const u8 },
    Table: struct { rows: []TableRow, header_end: u64 },
};

pub const StyleToken = union(enum) {
    Text,
    InlineCode,
    Highlight: struct { tone: syntax.Tone },
    CodeBar,
    Heading,
    ListMarker,
    TableBorder,
    HorizontalRule,
};

pub const Span = struct {
    text: []const u8,
    style: StyleToken,
    emphasis: Emphasis,
};

pub fn spanNew(allocator: std.mem.Allocator, s: []const u8, style: StyleToken) !Span {
    return .{
        .text = try allocator.dupe(u8, s),
        .style = style,
        .emphasis = Emphasis.new(),
    };
}

pub fn spanWithEmphasis(allocator: std.mem.Allocator, s: []const u8, style: StyleToken, emphasis: Emphasis) !Span {
    return .{
        .text = try allocator.dupe(u8, s),
        .style = style,
        .emphasis = emphasis,
    };
}

pub const LineKind = enum {
    Paragraph,
    Heading,
    ListItem,
    Code,
    TableBorder,
    TableRow,
    HorizontalRule,
    Blank,
};

pub const Line = struct {
    kind: LineKind,
    spans: []Span,

    pub fn blank() Line {
        return .{ .kind = .Blank, .spans = &.{} };
    }
};

pub fn isBlank(line: Line) bool {
    if (line.spans.len == 0) return true;
    for (line.spans) |span| {
        if (span.text.len != 0) return false;
    }
    return true;
}

pub fn plainText(allocator: std.mem.Allocator, line: Line) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (line.spans) |span| {
        try out.appendSlice(allocator, span.text);
    }
    return out.toOwnedSlice(allocator);
}

pub fn width(line: Line, method: text.WidthMethod) u64 {
    var total: u64 = 0;
    for (line.spans) |span| {
        total += text.strWidthWith(span.text, method);
    }
    return total;
}

fn trimStartWhitespace(s: []const u8) []const u8 {
    return std.mem.trimStart(u8, s, ASCII_WS);
}

fn trimEndWhitespace(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, ASCII_WS);
}

fn trimWhitespace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, ASCII_WS);
}

fn trimStartNewlines(s: []const u8) []const u8 {
    var at: usize = 0;
    while (at < s.len and s[at] == '\n') : (at += 1) {}
    return s[at..];
}

fn trimEndNewlines(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0) {
        const b = s[end - 1];
        if (b == '\n' or b == '\r') {
            end -= 1;
        } else {
            break;
        }
    }
    return s[0..end];
}

fn trimBothNewlines(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len and s[start] == '\n') : (start += 1) {}
    var end = s.len;
    while (end > start and s[end - 1] == '\n') : (end -= 1) {}
    return s[start..end];
}

fn trimStartSpaces(s: []const u8) []const u8 {
    var at: usize = 0;
    while (at < s.len and s[at] == ' ') : (at += 1) {}
    return s[at..];
}

fn countLeadingNewlines(s: []const u8) usize {
    var at: usize = 0;
    while (at < s.len and s[at] == '\n') : (at += 1) {}
    return at;
}

fn countRun(s: []const u8, pos: usize, ch: u8) usize {
    var i = pos;
    while (i < s.len and s[i] == ch) : (i += 1) {}
    return i - pos;
}

fn countBacktickRun(s: []const u8, pos: usize) usize {
    return countRun(s, pos, '`');
}

fn bytesAt(s: []const u8, pos: usize, needle: []const u8) bool {
    if (pos > s.len or needle.len > s.len - pos) return false;
    var i: usize = 0;
    while (i < needle.len) : (i += 1) {
        if (s[pos + i] != needle[i]) return false;
    }
    return true;
}

fn isAsciiWs(b: u8) bool {
    return b == 32 or b == 9 or b == 10 or b == 13 or b == 12 or b == 11;
}

fn isWordChar(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_';
}

fn findSubIn(s: []const u8, from: usize, to: usize, needle: []const u8) ?usize {
    const n = @min(to, s.len);
    if (from > n) return null;
    if (needle.len == 0) return from;
    if (needle.len > n - from) return null;
    var i = from;
    while (i + needle.len <= n) : (i += 1) {
        if (std.mem.eql(u8, s[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn containsSub(s: []const u8, needle: []const u8) bool {
    return findSubIn(s, 0, s.len, needle) != null;
}

fn countSub(s: []const u8, needle: []const u8) u64 {
    if (needle.len == 0) return 0;
    var count: u64 = 0;
    var i: usize = 0;
    while (i + needle.len <= s.len) {
        if (std.mem.eql(u8, s[i .. i + needle.len], needle)) {
            count += 1;
            i += needle.len;
        } else {
            i += 1;
        }
    }
    return count;
}

fn startsWithBackticks(s: []const u8, count: usize) bool {
    if (s.len < count) return false;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (s[i] != '`') return false;
    }
    return true;
}

fn repeatStr(allocator: std.mem.Allocator, s: []const u8, count: u64) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        try out.appendSlice(allocator, s);
    }
    return out.toOwnedSlice(allocator);
}

const CodeFence = struct {
    before_end: usize,
    lang: []const u8,
    code: []const u8,
    block_end: usize,
};

fn findCodeFence(s: []const u8) ?CodeFence {
    const n = s.len;
    var search_from: usize = 0;
    while (true) {
        if (search_from >= n) return null;
        const abs = findSubIn(s, search_from, n, "```") orelse return null;
        if (abs != 0 and s[abs - 1] != '\n') {
            search_from = abs + FENCE_MIN;
            continue;
        }
        const fence_len = FENCE_MIN + countRun(s, abs + FENCE_MIN, '`');
        const after_ticks = abs + fence_len;
        const nl_abs = findSubIn(s, after_ticks, n, "\n") orelse {
            search_from = abs + fence_len;
            continue;
        };
        const nl = nl_abs - after_ticks;
        const info = s[after_ticks .. after_ticks + nl];
        if (containsSub(info, "`")) {
            search_from = abs + fence_len;
            continue;
        }
        const lang = trimWhitespace(info);
        const code_start = after_ticks + nl + 1;
        var close_off: ?usize = null;
        var close_len: usize = 0;
        var lines_it = std.mem.splitScalar(u8, s[code_start..], '\n');
        var off: usize = 0;
        while (lines_it.next()) |line| {
            if (close_off != null) break;
            const trimmed = trimEndWhitespace(line);
            const matched = trimmed.len >= fence_len and
                startsWithBackticks(trimmed, fence_len) and
                !(trimmed.len > fence_len and trimmed[fence_len] == '`');
            if (matched) {
                close_off = off;
                close_len = line.len;
            } else {
                off += line.len + 1;
            }
        }
        if (close_off) |co| {
            const raw_end = code_start + co;
            const code_end = if (raw_end > code_start and s[raw_end - 1] == '\n') raw_end - 1 else raw_end;
            const trailing_start = code_start + co + fence_len;
            const trailing_end = code_start + co + close_len;
            const trailing = s[trailing_start..trailing_end];
            const block_end = if (trimWhitespace(trailing).len == 0) trailing_end else trailing_start;
            return .{
                .before_end = abs,
                .lang = lang,
                .code = s[code_start..code_end],
                .block_end = block_end,
            };
        }
        return .{
            .before_end = abs,
            .lang = lang,
            .code = s[code_start..],
            .block_end = n,
        };
    }
}

pub fn parse(allocator: std.mem.Allocator, input: []const u8) ![]Block {
    var blocks: std.ArrayList(Block) = .empty;
    var pos: usize = 0;
    while (true) {
        const rest = input[pos..];
        const fence = findCodeFence(rest) orelse break;
        const base = pos;
        const before = input[base .. base + fence.before_end];
        const before_trimmed = trimEndNewlines(before);
        if (before_trimmed.len != 0) {
            const normal = try splitNormalBlocks(allocator, before_trimmed);
            try blocks.appendSlice(allocator, normal);
        }
        try blocks.append(allocator, .{ .Code = .{
            .lang = try allocator.dupe(u8, fence.lang),
            .code = try allocator.dupe(u8, fence.code),
        } });
        const block_end = fence.block_end;
        const after = rest[block_end..];
        const skipped = countLeadingNewlines(after);
        pos = base + block_end + skipped;
    }
    const rest = input[pos..];
    if (rest.len != 0) {
        const normal = try splitNormalBlocks(allocator, rest);
        try blocks.appendSlice(allocator, normal);
    }
    return blocks.toOwnedSlice(allocator);
}

fn splitNormalBlocks(allocator: std.mem.Allocator, input: []const u8) ![]Block {
    var lines: std.ArrayList([]const u8) = .empty;
    var offsets: std.ArrayList(usize) = .empty;
    var offset: usize = 0;
    var it = std.mem.splitScalar(u8, input, '\n');
    while (it.next()) |line| {
        try lines.append(allocator, line);
        try offsets.append(allocator, offset);
        offset += line.len + 1;
    }

    var blocks: std.ArrayList(Block) = .empty;
    var normal_start: ?usize = null;
    var i: usize = 0;
    while (i < lines.items.len) {
        const line = lines.items[i];
        var handled_table = false;
        if (isTableRow(line)) {
            const table_start = i;
            const header_cells = try parseTableCells(allocator, line);
            const header_cols = header_cells.len;
            var sep_idx: ?usize = null;
            var j = i;
            while (j < lines.items.len and isTableRow(lines.items[j])) : (j += 1) {
                if (sep_idx == null and try isSeparatorRow(allocator, lines.items[j])) {
                    const sep_cells = try parseTableCells(allocator, lines.items[j]);
                    if (sep_cells.len >= header_cols) {
                        sep_idx = j - table_start;
                    }
                }
            }
            if (sep_idx != null and j - table_start >= 2) {
                const si = sep_idx.?;
                if (normal_start) |ns| {
                    normal_start = null;
                    const start = offsets.items[ns];
                    const end = offsets.items[table_start];
                    const slice = trimBothNewlines(input[start..end]);
                    if (slice.len != 0) {
                        const items = try linesToBlocks(allocator, slice);
                        try blocks.append(allocator, .{ .Lines = .{ .items = items } });
                    }
                }
                const table_end = if (j < lines.items.len and j == lines.items.len - 1 and
                    std.mem.startsWith(u8, trimStartWhitespace(lines.items[j]), "|"))
                    j + 1
                else
                    j;
                var rows: std.ArrayList(TableRow) = .empty;
                var k: usize = 0;
                while (table_start + k < table_end) : (k += 1) {
                    if (k != si) {
                        const cells = try parseTableCells(allocator, lines.items[table_start + k]);
                        try rows.append(allocator, cells);
                    }
                }
                try blocks.append(allocator, .{ .Table = .{
                    .rows = try rows.toOwnedSlice(allocator),
                    .header_end = @intCast(si),
                } });
                i = table_end;
                handled_table = true;
            }
        }
        if (handled_table) continue;
        if (normal_start == null) normal_start = i;
        i += 1;
    }

    if (normal_start) |ns| {
        const start = offsets.items[ns];
        const content = trimStartNewlines(input[start..]);
        if (content.len != 0) {
            const items = try linesToBlocks(allocator, content);
            try blocks.append(allocator, .{ .Lines = .{ .items = items } });
        }
    }

    if (blocks.items.len == 0) {
        const items = try linesToBlocks(allocator, input);
        try blocks.append(allocator, .{ .Lines = .{ .items = items } });
    }
    return blocks.toOwnedSlice(allocator);
}

fn linesToBlocks(allocator: std.mem.Allocator, input: []const u8) ![]LineBlock {
    var out: std.ArrayList(LineBlock) = .empty;
    var it = std.mem.splitScalar(u8, input, '\n');
    while (it.next()) |line| {
        try out.append(allocator, try classifyLine(allocator, line));
    }
    return out.toOwnedSlice(allocator);
}

fn classifyLine(allocator: std.mem.Allocator, line: []const u8) !LineBlock {
    if (isHorizontalRule(line)) {
        return .{ .kind = .HorizontalRule, .@"inline" = "" };
    }
    if (parseHeading(line)) |h| {
        return .{
            .kind = .{ .Heading = .{ .level = h.level } },
            .@"inline" = try allocator.dupe(u8, h.content),
        };
    }
    if (parseUnorderedMarker(line)) |u| {
        const depth: u64 = @as(u64, @intCast(u.indent)) / LIST_INDENT_STEP;
        return .{
            .kind = .{ .UnorderedListItem = .{ .depth = depth } },
            .@"inline" = try allocator.dupe(u8, u.content),
        };
    }
    if (parseOrderedMarker(line)) |o| {
        const depth: u64 = @as(u64, @intCast(o.indent)) / LIST_INDENT_STEP;
        return .{
            .kind = .{ .OrderedListItem = .{
                .depth = depth,
                .marker = try allocator.dupe(u8, o.marker),
            } },
            .@"inline" = try allocator.dupe(u8, o.content),
        };
    }
    return .{ .kind = .Paragraph, .@"inline" = try allocator.dupe(u8, line) };
}

pub fn blockPrefix(allocator: std.mem.Allocator, kind: BlockKind) !?[]const u8 {
    switch (kind) {
        .UnorderedListItem => |item| {
            var out: std.ArrayList(u8) = .empty;
            const spaces: u64 = item.depth * LIST_INDENT_STEP;
            var i: u64 = 0;
            while (i < spaces) : (i += 1) {
                try out.append(allocator, ' ');
            }
            try out.appendSlice(allocator, BULLET);
            const owned = try out.toOwnedSlice(allocator);
            return owned;
        },
        .OrderedListItem => |item| {
            var out: std.ArrayList(u8) = .empty;
            const spaces: u64 = item.depth * LIST_INDENT_STEP;
            var i: u64 = 0;
            while (i < spaces) : (i += 1) {
                try out.append(allocator, ' ');
            }
            try out.appendSlice(allocator, item.marker);
            try out.append(allocator, ' ');
            const owned = try out.toOwnedSlice(allocator);
            return owned;
        },
        else => return null,
    }
}

const ParsedHeading = struct {
    level: u8,
    content: []const u8,
};

fn parseHeading(line: []const u8) ?ParsedHeading {
    const hashes = countRun(line, 0, '#');
    if (hashes == 0 or @as(u64, @intCast(hashes)) > MAX_HEADING_LEVEL) return null;
    const rest = line[hashes..];
    const level: u8 = @intCast(hashes);
    if (rest.len != 0 and rest[0] == ' ') {
        return .{ .level = level, .content = trimEndWhitespace(rest[1..]) };
    }
    if (rest.len == 0) {
        return .{ .level = level, .content = "" };
    }
    return null;
}

const ParsedUnordered = struct {
    indent: usize,
    content: []const u8,
};

fn parseUnorderedMarker(line: []const u8) ?ParsedUnordered {
    var indent: usize = 0;
    while (indent < line.len and line[indent] == ' ') : (indent += 1) {}
    const rest = line[indent..];
    if (rest.len == 0) return null;
    const marker = rest[0];
    if (marker != '-' and marker != '*' and marker != '+') return null;
    const after = rest[1..];
    if (after.len == 0 or after[0] != ' ') return null;
    return .{ .indent = indent, .content = after[1..] };
}

const ParsedOrdered = struct {
    indent: usize,
    marker: []const u8,
    content: []const u8,
};

fn parseOrderedMarker(line: []const u8) ?ParsedOrdered {
    var indent: usize = 0;
    while (indent < line.len and line[indent] == ' ') : (indent += 1) {}
    const rest = line[indent..];
    var digits_end: usize = 0;
    while (digits_end < rest.len and rest[digits_end] >= '0' and rest[digits_end] <= '9') : (digits_end += 1) {}
    if (digits_end == 0) return null;
    const after_digits = rest[digits_end..];
    if (after_digits.len < 2 or after_digits[0] != '.' or after_digits[1] != ' ') return null;
    return .{
        .indent = indent,
        .marker = rest[0 .. digits_end + 1],
        .content = after_digits[2..],
    };
}

fn isHorizontalRule(line: []const u8) bool {
    const trimmed = trimWhitespace(line);
    if (trimmed.len == 0) return false;
    const first = trimmed[0];
    if (first != '-' and first != '*' and first != '_') return false;
    var count: u64 = 0;
    for (trimmed) |b| {
        if (b != first and b != ' ') return false;
        if (b == first) count += 1;
    }
    return count >= 3;
}

fn isTableRow(line: []const u8) bool {
    const t = trimWhitespace(line);
    return std.mem.startsWith(u8, t, "|") and
        std.mem.endsWith(u8, t, "|") and
        countSub(t, "|") >= 2;
}

fn isSeparatorRow(allocator: std.mem.Allocator, line: []const u8) !bool {
    if (!isTableRow(line)) return false;
    const cells = try parseTableCells(allocator, line);
    for (cells) |cell| {
        var has_dash = false;
        var i: usize = 0;
        while (i < cell.len) : (i += 1) {
            const b = cell[i];
            if (b != '-' and b != ':') return false;
            if (b == '-') has_dash = true;
        }
        if (!has_dash) return false;
    }
    return true;
}

const DecodedChar = struct {
    c: u32,
    len: usize,
};

fn decodeCharBounded(s: []const u8, at: usize, end: usize) DecodedChar {
    const lim = @min(end, s.len);
    if (at >= lim) return .{ .c = 0, .len = 0 };
    const b0 = s[at];
    if (b0 < 0x80) return .{ .c = b0, .len = 1 };
    var need: usize = 0;
    var cp: u32 = 0;
    if ((b0 & 0xE0) == 0xC0) {
        need = 2;
        cp = b0 & 0x1F;
    } else if ((b0 & 0xF0) == 0xE0) {
        need = 3;
        cp = b0 & 0x0F;
    } else if ((b0 & 0xF8) == 0xF0) {
        need = 4;
        cp = b0 & 0x07;
    } else {
        return .{ .c = 0, .len = 0 };
    }
    if (at + need > lim) return .{ .c = 0, .len = 0 };
    var i: usize = 1;
    while (i < need) : (i += 1) {
        const b = s[at + i];
        if ((b & 0xC0) != 0x80) return .{ .c = 0, .len = 0 };
        cp = (cp << 6) | (b & 0x3F);
    }
    return .{ .c = cp, .len = need };
}

fn parseTableCells(allocator: std.mem.Allocator, line: []const u8) !TableRow {
    const t = trimWhitespace(line);
    var inner: []const u8 = if (std.mem.startsWith(u8, t, "|")) t[1..] else t;
    if (inner.len > 0 and std.mem.endsWith(u8, inner, "|")) {
        inner = inner[0 .. inner.len - 1];
    }

    var cells: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(allocator);
    var i: usize = 0;
    while (i < inner.len) {
        const b = inner[i];
        if (b == '`') {
            const run_len = countBacktickRun(inner, i);
            if (findCodeSpanClose(inner, i, run_len)) |close| {
                try current.appendSlice(allocator, inner[i..close.close_end]);
                i = close.close_end;
            } else {
                try current.appendSlice(allocator, inner[i..]);
                i = inner.len;
            }
        } else if (b == '\\' and i + 1 < inner.len and inner[i + 1] == '|') {
            try current.append(allocator, '|');
            i += 2;
        } else if (b == '|') {
            const cell_slice = try allocator.dupe(u8, trimWhitespace(current.items));
            try cells.append(allocator, cell_slice);
            current.clearRetainingCapacity();
            i += 1;
        } else {
            const d = decodeCharBounded(inner, i, inner.len);
            if (d.len == 0) {
                i += 1;
            } else {
                try current.appendSlice(allocator, inner[i .. i + d.len]);
                i += d.len;
            }
        }
    }
    const last = try allocator.dupe(u8, trimWhitespace(current.items));
    try cells.append(allocator, last);
    return cells.toOwnedSlice(allocator);
}

const ParseMode = enum {
    WithCode,
    EmphasisOnly,
};

const InlineMatch = union(enum) {
    Found: struct {
        emphasis: Emphasis,
        content_start: usize,
        close: usize,
        delim_len: usize,
    },
    Skip: usize,
    None,
};

pub fn parseInline(allocator: std.mem.Allocator, input: []const u8) ![]InlineSpan {
    return parseInlineImpl(allocator, input, Emphasis.new(), .WithCode);
}

const CodeSpanClose = struct {
    content_start: usize,
    close_start: usize,
    close_end: usize,
};

fn findCodeSpanClose(s: []const u8, pos: usize, run_len: usize) ?CodeSpanClose {
    const content_start = pos + run_len;
    var i = content_start;
    while (i < s.len) {
        if (s[i] == '`') {
            const close_run = countBacktickRun(s, i);
            if (close_run == run_len) {
                return .{
                    .content_start = content_start,
                    .close_start = i,
                    .close_end = i + run_len,
                };
            }
            i += close_run;
        } else {
            i += 1;
        }
    }
    return null;
}

fn appendPlain(
    allocator: std.mem.Allocator,
    spans: *std.ArrayList(InlineSpan),
    plain: []const u8,
    base: Emphasis,
    mode: ParseMode,
) std.mem.Allocator.Error!void {
    if (plain.len == 0) return;
    switch (mode) {
        .WithCode => {
            const inner = try parseInlineImpl(allocator, plain, base, .EmphasisOnly);
            try spans.appendSlice(allocator, inner);
        },
        .EmphasisOnly => {
            try spans.append(allocator, try InlineSpan.textSpan(allocator, plain, base));
        },
    }
}

fn parseInlineImpl(
    allocator: std.mem.Allocator,
    s: []const u8,
    base: Emphasis,
    mode: ParseMode,
) std.mem.Allocator.Error![]InlineSpan {
    var spans: std.ArrayList(InlineSpan) = .empty;
    var pos: usize = 0;
    var plain_start: usize = 0;
    const n = s.len;
    while (pos < n) {
        if (mode == .WithCode and s[pos] == '`') {
            const run_len = countBacktickRun(s, pos);
            if (findCodeSpanClose(s, pos, run_len)) |close| {
                if (close.close_start > close.content_start) {
                    try appendPlain(allocator, &spans, s[plain_start..pos], base, mode);
                    try spans.append(allocator, try InlineSpan.codeSpan(
                        allocator,
                        s[close.content_start..close.close_start],
                        base,
                    ));
                    pos = close.close_end;
                    plain_start = pos;
                    continue;
                }
            }
            pos += run_len;
            continue;
        }

        const outcome: InlineMatch = switch (s[pos]) {
            '*' => tryStarEmphasis(s, pos),
            '~' => tryStrikeEmphasis(s, pos),
            '_' => tryUnderscoreEmphasis(s, pos),
            else => .None,
        };

        switch (outcome) {
            .Found => |f| {
                try appendPlain(allocator, &spans, s[plain_start..pos], base, mode);
                const inner = Emphasis.merge(base, f.emphasis);
                const rec = try parseInlineImpl(allocator, s[f.content_start..f.close], inner, mode);
                try spans.appendSlice(allocator, rec);
                pos = f.close + f.delim_len;
                plain_start = pos;
            },
            .Skip => |k| pos += k,
            .None => pos += 1,
        }
    }

    if (plain_start < n) {
        try appendPlain(allocator, &spans, s[plain_start..], base, mode);
    }
    return spans.toOwnedSlice(allocator);
}

fn findEmphasisClose(s: []const u8, start: usize, delim: []const u8) ?usize {
    var pos = start;
    while (pos + delim.len <= s.len) {
        if (s[pos] == '`') {
            const run = countBacktickRun(s, pos);
            if (findCodeSpanClose(s, pos, run)) |close| {
                pos = close.close_end;
            } else {
                pos += run;
            }
            continue;
        }
        if (bytesAt(s, pos, delim)) return pos;
        pos += 1;
    }
    return null;
}

fn findItalicClose(s: []const u8, start: usize, ch: u8) ?usize {
    var pos = start;
    const n = s.len;
    while (pos < n) {
        if (s[pos] == '`') {
            const run = countBacktickRun(s, pos);
            if (findCodeSpanClose(s, pos, run)) |close| {
                pos = close.close_end;
            } else {
                pos += run;
            }
            continue;
        }
        if (s[pos] == ch) {
            if ((ch == '*' and pos + 1 < n and s[pos + 1] == '*') or
                (pos > 0 and s[pos - 1] == ch))
            {
                pos += 1;
                continue;
            }
            if (pos > start and !isAsciiWs(s[pos - 1])) {
                if (ch == '_' and pos + 1 < n and isWordChar(s[pos + 1])) {
                    pos += 1;
                    continue;
                }
                return pos;
            }
        }
        pos += 1;
    }
    return null;
}

fn isValidItalicOpen(s: []const u8, pos: usize) bool {
    if (pos + 1 >= s.len or isAsciiWs(s[pos + 1])) {
        return false;
    }
    const ch = s[pos];
    if (ch == '*') {
        if (s[pos + 1] == '*') return false;
        if (pos > 0 and s[pos - 1] == '*') return false;
        if (pos > 0 and isWordChar(s[pos - 1])) return false;
    }
    return !(ch == '_' and pos > 0 and isWordChar(s[pos - 1]));
}

fn isValidStrikeOpen(s: []const u8, pos: usize) bool {
    if (pos + 2 >= s.len) return false;
    if (s[pos + 2] == '~') return false;
    if (pos > 0 and s[pos - 1] == '~') return false;
    return !isAsciiWs(s[pos + 2]);
}

fn findStrikeClose(s: []const u8, start: usize) ?usize {
    var pos = start;
    const n = s.len;
    while (pos + 1 < n) {
        if (s[pos] == '`') {
            const run = countBacktickRun(s, pos);
            if (findCodeSpanClose(s, pos, run)) |close| {
                pos = close.close_end;
            } else {
                pos += run;
            }
            continue;
        }
        if (s[pos] == '~' and s[pos + 1] == '~') {
            if (pos + 2 < n and s[pos + 2] == '~') {
                pos += 1;
                continue;
            }
            if (pos > start and s[pos - 1] == '~') {
                pos += 1;
                continue;
            }
            if (pos > start and !isAsciiWs(s[pos - 1])) {
                return pos;
            }
        }
        pos += 1;
    }
    return null;
}

fn tryStarEmphasis(s: []const u8, pos: usize) InlineMatch {
    const run = countRun(s, pos, '*');
    if (run >= 3) {
        if (findEmphasisClose(s, pos + 3, "***")) |close| {
            if (close > pos + 3) {
                return .{ .Found = .{
                    .emphasis = Emphasis.boldItalic(),
                    .content_start = pos + 3,
                    .close = close,
                    .delim_len = 3,
                } };
            }
        }
    }
    if (run >= 2) {
        if (findEmphasisClose(s, pos + 2, "**")) |close| {
            if (close > pos + 2) {
                return .{ .Found = .{
                    .emphasis = Emphasis.boldEmphasis(),
                    .content_start = pos + 2,
                    .close = close,
                    .delim_len = 2,
                } };
            }
        }
        return .{ .Skip = 2 };
    }
    if (isValidItalicOpen(s, pos)) {
        if (findItalicClose(s, pos + 1, '*')) |close| {
            if (close > pos + 1) {
                return .{ .Found = .{
                    .emphasis = Emphasis.italicEmphasis(),
                    .content_start = pos + 1,
                    .close = close,
                    .delim_len = 1,
                } };
            }
        }
    }
    return .{ .Skip = 1 };
}

fn tryStrikeEmphasis(s: []const u8, pos: usize) InlineMatch {
    if (pos + 1 >= s.len or s[pos + 1] != '~') return .None;
    if (isValidStrikeOpen(s, pos)) {
        if (findStrikeClose(s, pos + 2)) |close| {
            if (close > pos + 2) {
                return .{ .Found = .{
                    .emphasis = Emphasis.strikeEmphasis(),
                    .content_start = pos + 2,
                    .close = close,
                    .delim_len = 2,
                } };
            }
        }
    }
    return .{ .Skip = 2 };
}

fn tryUnderscoreEmphasis(s: []const u8, pos: usize) InlineMatch {
    if (!isValidItalicOpen(s, pos)) return .None;
    if (findItalicClose(s, pos + 1, '_')) |close| {
        if (close > pos + 1) {
            return .{ .Found = .{
                .emphasis = Emphasis.italicEmphasis(),
                .content_start = pos + 1,
                .close = close,
                .delim_len = 1,
            } };
        }
    }
    return .{ .Skip = 1 };
}

fn fitWidth(s: []const u8, max_width: u64, method: text.WidthMethod) u64 {
    var used: u64 = 0;
    var i: usize = 0;
    const n = s.len;
    while (i < n) {
        const cluster_len = firstGraphemeLen(s[i..n]);
        var end: usize = i + @as(usize, @intCast(cluster_len));
        if (end > n) end = n;
        if (end <= i) break;
        const cw = text.clusterWidthWith(s, @intCast(i), @intCast(end), method);
        if (used + cw > max_width) return @intCast(i);
        used += cw;
        i = end;
    }
    return @intCast(n);
}

fn firstGraphemeLen(s: []const u8) u64 {
    return text.firstGraphemeLen(s);
}

fn rfindSpaceBefore(s: []const u8, end: usize) ?usize {
    var i = end;
    while (i > 0) {
        i -= 1;
        if (s[i] == ' ') {
            if (i > 0) return i;
            return null;
        }
    }
    return null;
}

fn stripOneLeadingSpace(s: []const u8) []const u8 {
    if (s.len != 0 and s[0] == ' ') {
        return s[1..];
    }
    return s;
}

fn spansWidth(spans: []const Span, method: text.WidthMethod) u64 {
    var total: u64 = 0;
    for (spans) |span| {
        total += text.strWidthWith(span.text, method);
    }
    return total;
}

fn wrapSpans(
    allocator: std.mem.Allocator,
    spans: []const Span,
    max_width: u64,
    method: text.WidthMethod,
) ![][]Span {
    var result: std.ArrayList([]Span) = .empty;
    if (max_width == 0) {
        const row = try allocator.dupe(Span, spans);
        try result.append(allocator, row);
        return result.toOwnedSlice(allocator);
    }
    var current: std.ArrayList(Span) = .empty;
    var remaining = max_width;
    for (spans) |span| {
        var t: []const u8 = span.text;
        const style = span.style;
        const emphasis = span.emphasis;
        while (t.len != 0) {
            const fits = fitWidth(t, remaining, method);
            const fits_usize: usize = @intCast(fits);
            const word_end: ?usize = if (fits_usize == t.len or
                (fits_usize < t.len and t[fits_usize] == ' '))
                fits_usize
            else
                rfindSpaceBefore(t, fits_usize);
            if (fits == 0 or (word_end == null and current.items.len != 0)) {
                if (current.items.len == 0) {
                    const head_raw = firstGraphemeLen(t);
                    const head: usize = if (head_raw > @as(u64, @intCast(t.len)))
                        t.len
                    else
                        @intCast(head_raw);
                    try current.append(allocator, try spanWithEmphasis(allocator, t[0..head], style, emphasis));
                    t = t[head..];
                }
                const row = try current.toOwnedSlice(allocator);
                try result.append(allocator, row);
                remaining = max_width;
                t = stripOneLeadingSpace(t);
                continue;
            }
            const take: usize = if (word_end) |v| v else fits_usize;
            const skip: usize = take + if (take < t.len and t[take] == ' ') @as(usize, 1) else 0;
            try current.append(allocator, try spanWithEmphasis(allocator, t[0..take], style, emphasis));
            const taken_width = text.strWidthRangeWith(t, 0, @intCast(take), method, 1);
            remaining = if (taken_width >= remaining) 0 else remaining - taken_width;
            t = t[skip..];
            if (take < fits_usize and t.len != 0) {
                const row = try current.toOwnedSlice(allocator);
                try result.append(allocator, row);
                remaining = max_width;
            }
        }
    }
    if (current.items.len != 0 or result.items.len == 0) {
        const row = try current.toOwnedSlice(allocator);
        try result.append(allocator, row);
    }
    return result.toOwnedSlice(allocator);
}

fn coalesceAdjacentSpans(allocator: std.mem.Allocator, spans: []const Span) ![]Span {
    if (spans.len < 2) {
        return allocator.dupe(Span, spans);
    }
    var out: std.ArrayList(Span) = .empty;
    for (spans) |span| {
        if (out.items.len != 0) {
            const last_idx = out.items.len - 1;
            const last = out.items[last_idx];
            if (std.meta.eql(last.style, span.style) and std.meta.eql(last.emphasis, span.emphasis)) {
                var merged: std.ArrayList(u8) = .empty;
                try merged.appendSlice(allocator, last.text);
                try merged.appendSlice(allocator, span.text);
                out.items[last_idx].text = try merged.toOwnedSlice(allocator);
                continue;
            }
        }
        try out.append(allocator, span);
    }
    return out.toOwnedSlice(allocator);
}

fn codeHighlightSpan(allocator: std.mem.Allocator, s: []const u8, tone: syntax.Tone) !Span {
    return spanNew(allocator, s, .{ .Highlight = .{ .tone = tone } });
}

fn renderCodeLines(allocator: std.mem.Allocator, lang: []const u8, code: []const u8) ![]Line {
    var out: std.ArrayList(Line) = .empty;
    var lexer = syntax.start(lang);
    var lex_spans: std.ArrayList(syntax.Span) = .empty;
    defer lex_spans.deinit(allocator);
    const prev_alloc = syntax.default_allocator;
    syntax.default_allocator = allocator;
    defer syntax.default_allocator = prev_alloc;
    var it = std.mem.splitScalar(u8, code, '\n');
    while (it.next()) |line| {
        try syntax.lexLine(&lexer, line, &lex_spans);
        var spans: std.ArrayList(Span) = .empty;
        try spans.append(allocator, try spanNew(allocator, CODE_BAR, .CodeBar));
        var cursor: usize = 0;
        for (lex_spans.items) |lx| {
            const s_start: usize = if (lx.start < cursor)
                cursor
            else if (lx.start > line.len)
                line.len
            else
                lx.start;
            const s_end: usize = if (lx.end > line.len) line.len else lx.end;
            if (s_start > cursor) {
                try spans.append(allocator, try codeHighlightSpan(allocator, line[cursor..s_start], .Plain));
                cursor = s_start;
            }
            if (s_end > cursor) {
                try spans.append(allocator, try codeHighlightSpan(allocator, line[cursor..s_end], lx.tone));
                cursor = s_end;
            }
        }
        if (cursor < line.len) {
            try spans.append(allocator, try codeHighlightSpan(allocator, line[cursor..], .Plain));
        }
        const coalesced = try coalesceAdjacentSpans(allocator, spans.items);
        try out.append(allocator, .{ .kind = .Code, .spans = coalesced });
    }
    return out.toOwnedSlice(allocator);
}

fn splitLineWithBar(
    allocator: std.mem.Allocator,
    line: Line,
    cols: u64,
    method: text.WidthMethod,
) ![]Line {
    if (line.spans.len == 0) {
        const only = try allocator.alloc(Line, 1);
        only[0] = line;
        return only;
    }
    const bar_span = line.spans[0];
    const bar_w = text.strWidthWith(CODE_BAR, method);
    const wrap_bar_w = text.strWidthWith(CODE_BAR_WRAP, method);
    const first_avail: u64 = if (cols > bar_w) cols - bar_w else 0;
    const cont_avail: u64 = if (cols > wrap_bar_w) cols - wrap_bar_w else 0;
    var result: std.ArrayList(Line) = .empty;
    var current: std.ArrayList(Span) = .empty;
    try current.append(allocator, bar_span);
    var remaining = first_avail;
    var i: usize = 1;
    while (i < line.spans.len) : (i += 1) {
        const span = line.spans[i];
        var t: []const u8 = span.text;
        const style = span.style;
        const emphasis = span.emphasis;
        while (t.len != 0) {
            const fits = fitWidth(t, remaining, method);
            const fits_usize: usize = @intCast(fits);
            if (fits == 0) {
                if (current.items.len > 1) {
                    const row = try current.toOwnedSlice(allocator);
                    try result.append(allocator, .{ .kind = .Code, .spans = row });
                    try current.append(allocator, try spanNew(allocator, CODE_BAR_WRAP, .CodeBar));
                    remaining = cont_avail;
                    continue;
                }
                const head_raw = firstGraphemeLen(t);
                const head: usize = if (head_raw > @as(u64, @intCast(t.len)))
                    t.len
                else
                    @intCast(head_raw);
                try current.append(allocator, try spanWithEmphasis(allocator, t[0..head], style, emphasis));
                t = t[head..];
                const row = try current.toOwnedSlice(allocator);
                try result.append(allocator, .{ .kind = .Code, .spans = row });
                try current.append(allocator, try spanNew(allocator, CODE_BAR_WRAP, .CodeBar));
                remaining = cont_avail;
                continue;
            }
            try current.append(allocator, try spanWithEmphasis(allocator, t[0..fits_usize], style, emphasis));
            const fits_w = text.strWidthRangeWith(t, 0, fits, method, 1);
            remaining = if (fits_w >= remaining) 0 else remaining - fits_w;
            t = t[fits_usize..];
            if (t.len != 0) {
                const row = try current.toOwnedSlice(allocator);
                try result.append(allocator, .{ .kind = .Code, .spans = row });
                try current.append(allocator, try spanNew(allocator, CODE_BAR_WRAP, .CodeBar));
                remaining = cont_avail;
            }
        }
    }
    if (current.items.len > 1 or result.items.len == 0) {
        const row = try current.toOwnedSlice(allocator);
        try result.append(allocator, .{ .kind = .Code, .spans = row });
    }
    return result.toOwnedSlice(allocator);
}

fn wrapCodeLines(
    allocator: std.mem.Allocator,
    lines: []const Line,
    cols: u64,
    method: text.WidthMethod,
) ![]Line {
    if (cols == 0) return allocator.dupe(Line, lines);
    var out: std.ArrayList(Line) = .empty;
    for (lines) |line| {
        if (width(line, method) <= cols) {
            try out.append(allocator, line);
        } else {
            const split = try splitLineWithBar(allocator, line, cols, method);
            try out.appendSlice(allocator, split);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn cellDisplayWidth(allocator: std.mem.Allocator, cell: []const u8, method: text.WidthMethod) !u64 {
    var total: u64 = 0;
    const spans = try parseInline(allocator, cell);
    for (spans) |s| {
        total += text.strWidthWith(s.text, method);
    }
    return total;
}

fn constrainColWidths(col_widths: []u64, available: u64) void {
    var total: u64 = 0;
    for (col_widths) |w| total += w;
    if (total <= available) return;
    var i: usize = 0;
    while (i < col_widths.len) : (i += 1) {
        const w = col_widths[i];
        const scaled = w * available / total;
        const floor = if (scaled < MIN_COL_WIDTH) MIN_COL_WIDTH else scaled;
        const capped = if (floor > w) w else floor;
        col_widths[i] = capped;
    }
    var sum: u64 = 0;
    for (col_widths) |w| sum += w;
    const excess = if (sum > available) sum - available else 0;
    var remaining = excess;
    while (remaining > 0) {
        var max_w: u64 = 0;
        for (col_widths) |w| {
            if (w > max_w) max_w = w;
        }
        if (max_w <= MIN_COL_WIDTH) break;
        var j: usize = 0;
        while (j < col_widths.len and remaining > 0) : (j += 1) {
            if (col_widths[j] == max_w and col_widths[j] > MIN_COL_WIDTH) {
                col_widths[j] -= 1;
                remaining -= 1;
            }
        }
    }
}

fn cellSpans(allocator: std.mem.Allocator, cell: []const u8, header: bool) ![]Span {
    var out: std.ArrayList(Span) = .empty;
    const inline_spans = try parseInline(allocator, cell);
    for (inline_spans) |s| {
        var emphasis = s.emphasis;
        if (header) emphasis.bold = true;
        const style: StyleToken = if (s.kind == .Code) StyleToken.InlineCode else StyleToken.Text;
        try out.append(allocator, try spanWithEmphasis(allocator, s.text, style, emphasis));
    }
    return out.toOwnedSlice(allocator);
}

fn tableCell(rows: []const TableRow, ri: usize, c: usize) []const u8 {
    if (ri < rows.len) {
        const row = rows[ri];
        if (c < row.len) {
            return row[c];
        }
    }
    return "";
}

const BorderSpec = struct {
    left: []const u8,
    mid: []const u8,
    right: []const u8,
    fill: []const u8,
};

fn tableBorderLine(
    allocator: std.mem.Allocator,
    col_widths: []const u64,
    spec: BorderSpec,
) !Line {
    var spans: std.ArrayList(Span) = .empty;
    try spans.append(allocator, try spanNew(allocator, spec.left, .TableBorder));
    var i: usize = 0;
    while (i < col_widths.len) : (i += 1) {
        const fill = try repeatStr(allocator, spec.fill, col_widths[i] + 2);
        try spans.append(allocator, try spanNew(allocator, fill, .TableBorder));
        if (i + 1 < col_widths.len) {
            try spans.append(allocator, try spanNew(allocator, spec.mid, .TableBorder));
        }
    }
    try spans.append(allocator, try spanNew(allocator, spec.right, .TableBorder));
    return .{ .kind = .TableBorder, .spans = try spans.toOwnedSlice(allocator) };
}

fn renderTableCompact(
    allocator: std.mem.Allocator,
    rows: []const TableRow,
    header_end: u64,
    cols: u64,
    method: text.WidthMethod,
) ![]Line {
    var lines: std.ArrayList(Line) = .empty;
    const header_rows: usize = @intCast(header_end);
    var ri: usize = 0;
    while (ri < rows.len) : (ri += 1) {
        const header = ri < header_rows;
        var spans: std.ArrayList(Span) = .empty;
        const row = rows[ri];
        var c: usize = 0;
        while (c < row.len) : (c += 1) {
            if (c > 0) {
                try spans.append(allocator, try spanNew(allocator, " | ", .TableBorder));
            }
            const cs = try cellSpans(allocator, row[c], header);
            try spans.appendSlice(allocator, cs);
        }
        const wrapped = try wrapSpans(allocator, spans.items, cols, method);
        for (wrapped) |row_spans| {
            try lines.append(allocator, .{ .kind = .TableRow, .spans = row_spans });
        }
    }
    return lines.toOwnedSlice(allocator);
}

fn renderTable(
    allocator: std.mem.Allocator,
    rows: []const TableRow,
    header_end: u64,
    cols: u64,
    method: text.WidthMethod,
) ![]Line {
    var col_count: usize = 0;
    for (rows) |row| {
        if (row.len > col_count) col_count = row.len;
    }
    if (col_count == 0) return allocator.alloc(Line, 0);
    const col_count_u64: u64 = @intCast(col_count);
    const overhead = col_count_u64 * 3 + 1;
    const min_box_width = overhead + col_count_u64 * MIN_COL_WIDTH;
    if (cols < min_box_width) {
        return renderTableCompact(allocator, rows, header_end, cols, method);
    }
    const col_widths = try allocator.alloc(u64, col_count);
    @memset(col_widths, 0);
    for (rows) |row| {
        var ci: usize = 0;
        while (ci < row.len) : (ci += 1) {
            const w = try cellDisplayWidth(allocator, row[ci], method);
            if (w > col_widths[ci]) col_widths[ci] = w;
        }
    }
    const available = cols - overhead;
    constrainColWidths(col_widths, available);

    var lines: std.ArrayList(Line) = .empty;
    try lines.append(allocator, try tableBorderLine(allocator, col_widths, .{
        .left = "╭",
        .mid = "┬",
        .right = "╮",
        .fill = "─",
    }));
    const header_rows: usize = @intCast(header_end);
    var r: usize = 0;
    while (r < rows.len) : (r += 1) {
        const header = r < header_rows;
        var wrapped_cells: std.ArrayList([][]Span) = .empty;
        var c: usize = 0;
        while (c < col_count) : (c += 1) {
            const cell = tableCell(rows, r, c);
            const cs = try cellSpans(allocator, cell, header);
            try wrapped_cells.append(allocator, try wrapSpans(allocator, cs, col_widths[c], method));
        }
        var row_height: usize = 1;
        for (wrapped_cells.items) |cell_rows| {
            if (cell_rows.len > row_height) row_height = cell_rows.len;
        }
        const row_emphasis: Emphasis = if (header) Emphasis.boldEmphasis() else Emphasis.new();
        var line_idx: usize = 0;
        while (line_idx < row_height) : (line_idx += 1) {
            var spans: std.ArrayList(Span) = .empty;
            try spans.append(allocator, try spanNew(allocator, "│ ", .TableBorder));
            var col: usize = 0;
            while (col < col_count) : (col += 1) {
                const w = col_widths[col];
                const has_sub = line_idx < wrapped_cells.items[col].len;
                const sub: []const Span = if (has_sub) wrapped_cells.items[col][line_idx] else &.{};
                const content_width: u64 = if (has_sub) spansWidth(sub, method) else 0;
                const pad: u64 = if (w > content_width) w - content_width else 0;
                if (has_sub) {
                    try spans.appendSlice(allocator, sub);
                }
                const pad_str = try repeatStr(allocator, " ", pad + 1);
                try spans.append(allocator, try spanWithEmphasis(allocator, pad_str, .Text, row_emphasis));
                if (col + 1 < col_count) {
                    try spans.append(allocator, try spanNew(allocator, "│ ", .TableBorder));
                } else {
                    try spans.append(allocator, try spanNew(allocator, "│", .TableBorder));
                }
            }
            try lines.append(allocator, .{ .kind = .TableRow, .spans = try spans.toOwnedSlice(allocator) });
        }
        if (r + 1 < rows.len) {
            try lines.append(allocator, try tableBorderLine(allocator, col_widths, .{
                .left = "├",
                .mid = "┼",
                .right = "┤",
                .fill = "─",
            }));
        }
    }
    try lines.append(allocator, try tableBorderLine(allocator, col_widths, .{
        .left = "╰",
        .mid = "┴",
        .right = "╯",
        .fill = "─",
    }));
    return lines.toOwnedSlice(allocator);
}

pub fn hrText(allocator: std.mem.Allocator, cols: u64) ![]u8 {
    return repeatStr(allocator, HR_CHAR, cols);
}

fn isCharBoundary(s: []const u8, idx: usize) bool {
    if (idx == 0 or idx >= s.len) return true;
    return (s[idx] & 0xC0) != 0x80;
}

fn truncateLongLinesAt(allocator: std.mem.Allocator, input: []const u8, max_bytes: u64) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    var pieces: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, input, '\n');
    while (it.next()) |piece| {
        try pieces.append(allocator, piece);
    }
    var count = pieces.items.len;
    if (input.len > 0 and input[input.len - 1] == '\n' and
        count > 0 and pieces.items[count - 1].len == 0)
    {
        count -= 1;
    }
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (i > 0) try result.append(allocator, '\n');
        const line = pieces.items[i];
        if (@as(u64, @intCast(line.len)) > max_bytes) {
            var boundary: usize = @intCast(max_bytes);
            if (boundary > line.len) boundary = line.len;
            while (boundary > 0 and !isCharBoundary(line, boundary)) : (boundary -= 1) {}
            try result.appendSlice(allocator, line[0..boundary]);
            try result.appendSlice(allocator, LONG_LINE_SUFFIX);
        } else {
            try result.appendSlice(allocator, line);
        }
    }
    if (input.len > 0 and input[input.len - 1] == '\n') {
        try result.append(allocator, '\n');
    }
    return result.toOwnedSlice(allocator);
}

fn ensureBlankLine(allocator: std.mem.Allocator, lines: *std.ArrayList(Line)) !void {
    if (lines.items.len == 0 or !isBlank(lines.items[lines.items.len - 1])) {
        try lines.append(allocator, Line.blank());
    }
}

fn finalizeLines(allocator: std.mem.Allocator, lines: []const Line) ![]Line {
    var out: std.ArrayList(Line) = .empty;
    var prev_blank = false;
    for (lines) |line| {
        const blank = isBlank(line);
        if (blank and prev_blank) continue;
        try out.append(allocator, line);
        prev_blank = blank;
    }
    var keep = out.items.len;
    while (keep > 0 and isBlank(out.items[keep - 1])) : (keep -= 1) {}
    return allocator.dupe(Line, out.items[0..keep]);
}

fn renderLineBlock(
    allocator: std.mem.Allocator,
    lb: LineBlock,
    lines: *std.ArrayList(Line),
    cols: u64,
    method: text.WidthMethod,
) !void {
    switch (lb.kind) {
        .HorizontalRule => {
            const hr = try hrText(allocator, cols);
            const spans = try allocator.alloc(Span, 1);
            spans[0] = try spanNew(allocator, hr, .HorizontalRule);
            try lines.append(allocator, .{ .kind = .HorizontalRule, .spans = spans });
            return;
        },
        else => {},
    }

    const prefix_opt = try blockPrefix(allocator, lb.kind);
    const marker: ?Span = if (prefix_opt) |p| try spanNew(allocator, p, .ListMarker) else null;
    const is_heading = std.meta.activeTag(lb.kind) == .Heading;
    const kind: LineKind = switch (lb.kind) {
        .Heading => .Heading,
        .UnorderedListItem, .OrderedListItem => .ListItem,
        else => .Paragraph,
    };

    var content_spans: std.ArrayList(Span) = .empty;
    const inline_spans = try parseInline(allocator, lb.@"inline");
    for (inline_spans) |s| {
        const style: StyleToken = if (s.kind == .Code)
            StyleToken.InlineCode
        else if (is_heading)
            StyleToken.Heading
        else
            StyleToken.Text;
        try content_spans.append(allocator, try spanWithEmphasis(allocator, s.text, style, s.emphasis));
    }

    const marker_width: u64 = if (marker) |m| text.strWidthWith(m.text, method) else 0;

    if (cols == 0) {
        var spans: std.ArrayList(Span) = .empty;
        if (marker) |m| try spans.append(allocator, m);
        try spans.appendSlice(allocator, content_spans.items);
        try lines.append(allocator, .{ .kind = kind, .spans = try spans.toOwnedSlice(allocator) });
        return;
    }

    var first_marker: ?Span = null;
    var cont_indent: ?Span = null;
    var content_width = cols;
    if (marker_width >= cols) {
        if (marker) |m| {
            const mk = try spanNew(allocator, trimStartSpaces(m.text), .ListMarker);
            const mk_spans = try allocator.alloc(Span, 1);
            mk_spans[0] = mk;
            try lines.append(allocator, .{ .kind = kind, .spans = mk_spans });
        }
    } else {
        first_marker = marker;
        if (marker != null) {
            const indent = try repeatStr(allocator, " ", marker_width);
            cont_indent = try spanNew(allocator, indent, .ListMarker);
        }
        content_width = cols - marker_width;
    }

    const wrapped = try wrapSpans(allocator, content_spans.items, content_width, method);
    if (wrapped.len == 0) {
        if (first_marker) |m| {
            const mk_spans = try allocator.alloc(Span, 1);
            mk_spans[0] = m;
            try lines.append(allocator, .{ .kind = kind, .spans = mk_spans });
        }
        return;
    }

    var row_i: usize = 0;
    for (wrapped) |row_spans| {
        var spans: std.ArrayList(Span) = .empty;
        if (row_i == 0) {
            if (first_marker) |m| try spans.append(allocator, m);
        } else {
            if (cont_indent) |ind| try spans.append(allocator, ind);
        }
        try spans.appendSlice(allocator, row_spans);
        try lines.append(allocator, .{ .kind = kind, .spans = try spans.toOwnedSlice(allocator) });
        row_i += 1;
    }
}

fn renderBlock(
    allocator: std.mem.Allocator,
    block: Block,
    lines: *std.ArrayList(Line),
    cols: u64,
    method: text.WidthMethod,
) !void {
    switch (block) {
        .Lines => |l| {
            for (l.items) |lb| {
                try renderLineBlock(allocator, lb, lines, cols, method);
            }
        },
        .Code => |c| {
            try ensureBlankLine(allocator, lines);
            const code_lines = try renderCodeLines(allocator, c.lang, c.code);
            const wrapped = try wrapCodeLines(allocator, code_lines, cols, method);
            try lines.appendSlice(allocator, wrapped);
            try ensureBlankLine(allocator, lines);
        },
        .Table => |t| {
            try ensureBlankLine(allocator, lines);
            const table_lines = try renderTable(allocator, t.rows, t.header_end, cols, method);
            try lines.appendSlice(allocator, table_lines);
            try ensureBlankLine(allocator, lines);
        },
    }
}

pub fn render(
    allocator: std.mem.Allocator,
    input: []const u8,
    cols: u64,
    method: text.WidthMethod,
) ![]Line {
    const trimmed = trimStartNewlines(input);
    const blocks = try parse(allocator, trimmed);
    var lines: std.ArrayList(Line) = .empty;
    for (blocks) |block| {
        try renderBlock(allocator, block, &lines, cols, method);
    }
    return finalizeLines(allocator, lines.items);
}

fn testMethod() text.WidthMethod {
    return .Unicode;
}

fn testRender(allocator: std.mem.Allocator, input: []const u8, cols: u64) ![]Line {
    return render(allocator, input, cols, testMethod());
}

fn testSpanText(allocator: std.mem.Allocator, spans: []const InlineSpan) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (spans) |s| {
        try out.appendSlice(allocator, s.text);
    }
    return out.toOwnedSlice(allocator);
}

fn testLines(blocks: []const Block) []const LineBlock {
    switch (blocks[0]) {
        .Lines => |l| return l.items,
        else => return &.{},
    }
}

fn testFindSpan(lines: []const Line, needle: []const u8) ?Span {
    for (lines) |line| {
        for (line.spans) |sp| {
            if (std.mem.eql(u8, sp.text, needle)) return sp;
        }
    }
    return null;
}

fn testHasTone(lines: []const Line, tone: syntax.Tone) bool {
    for (lines) |line| {
        if (line.kind == .Code) {
            for (line.spans) |sp| {
                switch (sp.style) {
                    .Highlight => |h| if (h.tone == tone) return true,
                    else => {},
                }
            }
        }
    }
    return false;
}

fn kindIsHeadingLevel(kind: BlockKind, level: u8) bool {
    return switch (kind) {
        .Heading => |h| h.level == level,
        else => false,
    };
}

fn kindIsUnorderedDepth(kind: BlockKind, depth: u64) bool {
    return switch (kind) {
        .UnorderedListItem => |item| item.depth == depth,
        else => false,
    };
}

fn kindIsOrdered(kind: BlockKind, depth: u64, marker: []const u8) bool {
    return switch (kind) {
        .OrderedListItem => |item| item.depth == depth and std.mem.eql(u8, item.marker, marker),
        else => false,
    };
}

test "markdown parse inline plain and bold italic underline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const plain = try parseInline(a, "hello world");
    try std.testing.expect(plain.len == 1);
    try std.testing.expectEqualStrings("hello world", plain[0].text);
    try std.testing.expect(plain[0].kind == .Text);
    try std.testing.expect(Emphasis.isEmpty(plain[0].emphasis));

    const bold = try parseInline(a, "a **b** c");
    try std.testing.expect(bold.len == 3);
    try std.testing.expectEqualStrings("a ", bold[0].text);
    try std.testing.expect(Emphasis.isEmpty(bold[0].emphasis));
    try std.testing.expectEqualStrings("b", bold[1].text);
    try std.testing.expect(std.meta.eql(bold[1].emphasis, Emphasis.boldEmphasis()));
    try std.testing.expectEqualStrings(" c", bold[2].text);

    const italic = try parseInline(a, "*x*");
    try std.testing.expect(italic.len == 1);
    try std.testing.expect(std.meta.eql(italic[0].emphasis, Emphasis.italicEmphasis()));
    const under = try parseInline(a, "_y_");
    try std.testing.expect(under.len == 1);
    try std.testing.expect(std.meta.eql(under[0].emphasis, Emphasis.italicEmphasis()));
}

test "markdown parse inline triple star and nested emphasis" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tri = try parseInline(a, "***hi***");
    try std.testing.expect(tri.len == 1);
    try std.testing.expectEqualStrings("hi", tri[0].text);
    try std.testing.expect(std.meta.eql(tri[0].emphasis, Emphasis.boldItalic()));
    const nested = try parseInline(a, "*a **b** c*");
    try std.testing.expect(nested.len == 3);
    try std.testing.expect(std.meta.eql(nested[0].emphasis, Emphasis.italicEmphasis()));
    try std.testing.expect(std.meta.eql(nested[1].emphasis, Emphasis.boldItalic()));
    try std.testing.expectEqualStrings("b", nested[1].text);
    try std.testing.expect(std.meta.eql(nested[2].emphasis, Emphasis.italicEmphasis()));
    const under_nested = try parseInline(a, "_a **b** c_");
    try std.testing.expect(std.meta.eql(under_nested[1].emphasis, Emphasis.boldItalic()));
}

test "markdown parse inline code spans and emphasis carry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const code = try parseInline(a, "a `code **bold** code` b");
    try std.testing.expect(code.len == 3);
    try std.testing.expect(code[1].kind == .Code);
    try std.testing.expectEqualStrings("code **bold** code", code[1].text);
    try std.testing.expect(Emphasis.isEmpty(code[1].emphasis));

    const bold_code = try parseInline(a, "**bold `code` bold**");
    try std.testing.expect(bold_code.len == 3);
    try std.testing.expectEqualStrings("code", bold_code[1].text);
    try std.testing.expect(bold_code[1].kind == .Code);
    try std.testing.expect(std.meta.eql(bold_code[1].emphasis, Emphasis.boldEmphasis()));
    try std.testing.expect(std.meta.eql(bold_code[0].emphasis, Emphasis.boldEmphasis()));
    try std.testing.expect(std.meta.eql(bold_code[2].emphasis, Emphasis.boldEmphasis()));

    const atomic = try parseInline(a, "a `x|y*z` b");
    try std.testing.expect(atomic[1].kind == .Code);
    try std.testing.expectEqualStrings("x|y*z", atomic[1].text);
}

test "markdown parse inline strike and unmatched delimiters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const strike = try parseInline(a, "~~gone~~");
    try std.testing.expect(strike.len == 1);
    try std.testing.expect(std.meta.eql(strike[0].emphasis, Emphasis.strikeEmphasis()));
    try std.testing.expectEqualStrings("gone", strike[0].text);
    const cases = [_][]const u8{ "a*b", "~~foo", "~not~", "foo_bar_baz", "a*b*c" };
    for (cases) |input| {
        const spans = try parseInline(a, input);
        const joined = try testSpanText(a, spans);
        try std.testing.expectEqualStrings(input, joined);
        for (spans) |sp| {
            try std.testing.expect(Emphasis.isEmpty(sp.emphasis));
            try std.testing.expect(sp.kind == .Text);
        }
    }
    const uns = try parseInline(a, "foo_bar_baz");
    try std.testing.expect(uns.len == 1);
    const stars = try parseInline(a, "a*b*c");
    try std.testing.expect(stars.len == 1);
    const empty = try parseInline(a, "");
    try std.testing.expect(empty.len == 0);
}

test "markdown parse headings levels and rejects seven hashes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h1 = testLines(try parse(a, "# h1"));
    try std.testing.expect(kindIsHeadingLevel(h1[0].kind, 1));
    try std.testing.expect(kindIsHeadingLevel(testLines(try parse(a, "## h2"))[0].kind, 2));
    try std.testing.expect(kindIsHeadingLevel(testLines(try parse(a, "### h3"))[0].kind, 3));
    try std.testing.expect(kindIsHeadingLevel(testLines(try parse(a, "#### h4"))[0].kind, 4));
    try std.testing.expect(kindIsHeadingLevel(testLines(try parse(a, "##### h5"))[0].kind, 5));
    try std.testing.expect(kindIsHeadingLevel(testLines(try parse(a, "###### h6"))[0].kind, 6));
    try std.testing.expect(std.meta.activeTag(testLines(try parse(a, "####### nope"))[0].kind) == .Paragraph);
    try std.testing.expect(parseHeading("#nospace") == null);
    const bare = testLines(try parse(a, "#"));
    try std.testing.expect(kindIsHeadingLevel(bare[0].kind, 1));
    try std.testing.expect(bare[0].@"inline".len == 0);
}

test "markdown parse list depths markers and prefixes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lines = testLines(try parse(a, "- item\n  - nested"));
    try std.testing.expect(kindIsUnorderedDepth(lines[0].kind, 0));
    try std.testing.expect(kindIsUnorderedDepth(lines[1].kind, 1));

    const ordered = testLines(try parse(a, "1. a\n   2. nested\n10. ten"));
    try std.testing.expect(kindIsOrdered(ordered[0].kind, 0, "1."));
    try std.testing.expect(kindIsOrdered(ordered[1].kind, 1, "2."));
    try std.testing.expect(kindIsOrdered(ordered[2].kind, 0, "10."));

    const p0 = try blockPrefix(a, .{ .UnorderedListItem = .{ .depth = 0 } });
    try std.testing.expect(p0 != null);
    try std.testing.expectEqualStrings("• ", p0.?);
    const p1 = try blockPrefix(a, .{ .UnorderedListItem = .{ .depth = 1 } });
    try std.testing.expect(p1 != null);
    try std.testing.expectEqualStrings("  • ", p1.?);
    const o0 = try blockPrefix(a, .{ .OrderedListItem = .{ .depth = 0, .marker = "1." } });
    try std.testing.expect(o0 != null);
    try std.testing.expectEqualStrings("1. ", o0.?);
    const o2 = try blockPrefix(a, .{ .OrderedListItem = .{ .depth = 2, .marker = "42." } });
    try std.testing.expect(o2 != null);
    try std.testing.expectEqualStrings("    42. ", o2.?);
    try std.testing.expect((try blockPrefix(a, .Paragraph)) == null);
}

test "markdown horizontal rule variants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const good = [_][]const u8{ "---", "***", "___", "- - -", "* * *", "-- -" };
    for (good) |input| {
        const lines = testLines(try parse(a, input));
        try std.testing.expect(std.meta.activeTag(lines[0].kind) == .HorizontalRule);
    }
    const bad = [_][]const u8{ "--", "-a-", "**a", "---x" };
    for (bad) |input| {
        const lines = testLines(try parse(a, input));
        try std.testing.expect(std.meta.activeTag(lines[0].kind) != .HorizontalRule);
    }
}

test "markdown parse fenced code variants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const blocks = try parse(a, "```rust\nfn x() {}\nlet y;\n```");
    switch (blocks[0]) {
        .Code => |c| {
            try std.testing.expectEqualStrings("rust", c.lang);
            try std.testing.expectEqualStrings("fn x() {}\nlet y;", c.code);
        },
        else => try std.testing.expect(false),
    }
    const no_lang = try parse(a, "```\ncode\n```");
    switch (no_lang[0]) {
        .Code => |c| {
            try std.testing.expect(c.lang.len == 0);
            try std.testing.expectEqualStrings("code", c.code);
        },
        else => try std.testing.expect(false),
    }
    const unclosed = try parse(a, "```\nfoo\nbar");
    switch (unclosed[0]) {
        .Code => |c| try std.testing.expectEqualStrings("foo\nbar", c.code),
        else => try std.testing.expect(false),
    }
    const four = try parse(a, "````\n```\ninner\n```\n````");
    switch (four[0]) {
        .Code => |c| {
            try std.testing.expect(c.lang.len == 0);
            try std.testing.expectEqualStrings("```\ninner\n```", c.code);
        },
        else => try std.testing.expect(false),
    }
    const midline = testLines(try parse(a, "text ``` text"));
    try std.testing.expect(std.meta.activeTag(midline[0].kind) == .Paragraph);
    try std.testing.expectEqualStrings("text ``` text", midline[0].@"inline");
}

test "markdown parse tables escaped and backtick pipes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const blocks = try parse(a, "| Name | Value |\n| --- | --- |\n| foo | 42 |");
    switch (blocks[0]) {
        .Table => |t| {
            try std.testing.expect(t.header_end == 1);
            try std.testing.expect(t.rows.len == 2);
            try std.testing.expectEqualStrings("Name", t.rows[0][0]);
            try std.testing.expectEqualStrings("Value", t.rows[0][1]);
            try std.testing.expectEqualStrings("foo", t.rows[1][0]);
            try std.testing.expectEqualStrings("42", t.rows[1][1]);
        },
        else => try std.testing.expect(false),
    }
    const escaped = try parse(a, "| a | b\\|c | d |\n| --- | --- | --- |\n| 1 | 2 | 3 |");
    switch (escaped[0]) {
        .Table => |t| {
            try std.testing.expect(t.header_end == 1);
            try std.testing.expectEqualStrings("b|c", t.rows[0][1]);
        },
        else => try std.testing.expect(false),
    }
    const backtick = try parse(a, "| `x|y` | z |\n|---|---|");
    switch (backtick[0]) {
        .Table => |t| {
            try std.testing.expectEqualStrings("`x|y`", t.rows[0][0]);
            try std.testing.expectEqualStrings("z", t.rows[0][1]);
        },
        else => try std.testing.expect(false),
    }
}

test "markdown render emphasis and inline code tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lines = try testRender(a, "**bold**", 80);
    try std.testing.expect(lines.len == 1);
    const sp = testFindSpan(lines, "bold");
    if (sp) |s| {
        try std.testing.expect(std.meta.eql(s.style, .Text));
        try std.testing.expect(std.meta.eql(s.emphasis, Emphasis.boldEmphasis()));
    } else {
        try std.testing.expect(false);
    }
    const lines2 = try testRender(a, "a *i* ~~s~~ `c` b", 80);
    const italic_span = testFindSpan(lines2, "i");
    try std.testing.expect(italic_span != null);
    if (italic_span) |s| try std.testing.expect(std.meta.eql(s.emphasis, Emphasis.italicEmphasis()));
    const strike_span = testFindSpan(lines2, "s");
    try std.testing.expect(strike_span != null);
    if (strike_span) |s| try std.testing.expect(std.meta.eql(s.emphasis, Emphasis.strikeEmphasis()));
    const code_span = testFindSpan(lines2, "c");
    try std.testing.expect(code_span != null);
    if (code_span) |s| try std.testing.expect(std.meta.eql(s.style, .InlineCode));
}

test "markdown render heading and list marker and hr" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lines = try testRender(a, "# hello", 80);
    try std.testing.expect(lines[0].kind == .Heading);
    const hello = testFindSpan(lines, "hello");
    try std.testing.expect(hello != null);
    if (hello) |h| try std.testing.expect(std.meta.eql(h.style, .Heading));

    const styled = try testRender(a, "## ***hi***", 80);
    try std.testing.expect(styled[0].kind == .Heading);
    const hi = testFindSpan(styled, "hi");
    try std.testing.expect(hi != null);
    if (hi) |s| {
        try std.testing.expect(std.meta.eql(s.style, .Heading));
        try std.testing.expect(std.meta.eql(s.emphasis, Emphasis.boldItalic()));
    }

    const list = try testRender(a, "- item", 80);
    try std.testing.expect(list[0].kind == .ListItem);
    try std.testing.expectEqualStrings("• ", list[0].spans[0].text);
    try std.testing.expect(std.meta.eql(list[0].spans[0].style, .ListMarker));
    try std.testing.expectEqualStrings("item", list[0].spans[1].text);

    const ordered = try testRender(a, "1. first", 80);
    try std.testing.expect(std.meta.eql(ordered[0].spans[0].style, .ListMarker));
    try std.testing.expectEqualStrings("1. ", ordered[0].spans[0].text);

    const hr = try testRender(a, "---", 10);
    try std.testing.expect(hr[0].kind == .HorizontalRule);
    try std.testing.expect(std.meta.eql(hr[0].spans[0].style, .HorizontalRule));
    try std.testing.expectEqualStrings("──────────", hr[0].spans[0].text);
}

test "markdown render code block gutter tones wrapping and multiline state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lines = try testRender(a, "```rust\nfn x() {}\n```", 80);
    var code_lines: std.ArrayList(Line) = .empty;
    for (lines) |l| {
        if (l.kind == .Code) try code_lines.append(a, l);
    }
    try std.testing.expect(code_lines.items.len == 1);
    try std.testing.expectEqualStrings(CODE_BAR, code_lines.items[0].spans[0].text);
    try std.testing.expect(std.meta.eql(code_lines.items[0].spans[0].style, .CodeBar));
    try std.testing.expect(testHasTone(lines, .Keyword));

    const many = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const long_input = try std.fmt.allocPrint(a, "```\n{s}\n```", .{many});
    const wrapped = try testRender(a, long_input, 15);
    var wrapped_code: std.ArrayList(Line) = .empty;
    for (wrapped) |l| {
        if (l.kind == .Code) try wrapped_code.append(a, l);
    }
    try std.testing.expect(wrapped_code.items.len > 1);
    for (wrapped_code.items) |l| {
        try std.testing.expect(width(l, testMethod()) <= 15);
    }
    try std.testing.expectEqualStrings(CODE_BAR, wrapped_code.items[0].spans[0].text);
    try std.testing.expectEqualStrings(CODE_BAR_WRAP, wrapped_code.items[1].spans[0].text);

    const c_block = "```c\n/* start\nend */ int ok;\n```";
    const c_lines = try testRender(a, c_block, 80);
    var mut_code: std.ArrayList(Line) = .empty;
    for (c_lines) |l| {
        if (l.kind == .Code) try mut_code.append(a, l);
    }
    try std.testing.expect(mut_code.items.len == 2);
    try std.testing.expect(testHasTone(mut_code.items, .Comment));
    const first_has = std.meta.eql(
        mut_code.items[0].spans[1].style,
        StyleToken{ .Highlight = .{ .tone = .Comment } },
    );
    try std.testing.expect(first_has);
}

test "markdown render widths zero one two cjk and cluster safety" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cjk = "```\n世界\n```";
    var w: u64 = 0;
    while (w <= 3) : (w += 1) {
        const lines = try testRender(a, cjk, w);
        var code_lines: std.ArrayList(Line) = .empty;
        for (lines) |l| {
            if (l.kind == .Code) try code_lines.append(a, l);
        }
        try std.testing.expect(code_lines.items.len != 0);
        var joined: std.ArrayList(u8) = .empty;
        for (code_lines.items) |l| {
            const plain = try plainText(a, l);
            try joined.appendSlice(a, plain);
        }
        try std.testing.expect(containsSub(joined.items, "世"));
        try std.testing.expect(containsSub(joined.items, "界"));
    }
    const warn = "⚠️ partly";
    var w2: u64 = 1;
    while (w2 <= 12) : (w2 += 1) {
        const lines = try testRender(a, warn, w2);
        var joined: std.ArrayList(u8) = .empty;
        for (lines) |l| {
            const plain = try plainText(a, l);
            try joined.appendSlice(a, plain);
        }
        try std.testing.expect(containsSub(joined.items, "⚠️"));
    }
    const empty = try testRender(a, "", 80);
    try std.testing.expect(empty.len == 0);
    const leading = try testRender(a, "\n\n\nhello", 80);
    try std.testing.expect(testFindSpan(leading, "hello") != null);
}

test "markdown render table box wrap compact and header bold" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lines = try testRender(a, "| H |\n| --- |\n| d |", 80);
    var border_count: u64 = 0;
    var row_count: u64 = 0;
    for (lines) |l| {
        if (l.kind == .TableBorder) border_count += 1;
        if (l.kind == .TableRow) row_count += 1;
    }
    try std.testing.expect(border_count >= 2 and row_count >= 1);
    const header = testFindSpan(lines, "H");
    try std.testing.expect(header != null);
    if (header) |h| try std.testing.expect(h.emphasis.bold);

    const long_cell = try repeatStr(a, "x", 60);
    const input = try std.fmt.allocPrint(a, "| Col1 | Col2 |\n| --- | --- |\n| short | {s} |", .{long_cell});
    const wrapped = try testRender(a, input, 40);
    for (wrapped) |l| {
        try std.testing.expect(width(l, testMethod()) <= 40);
    }
    var joined: std.ArrayList(u8) = .empty;
    for (wrapped) |l| {
        const plain = try plainText(a, l);
        try joined.appendSlice(a, plain);
    }
    try std.testing.expect(countSub(joined.items, "x") == 60);
    const compact = try testRender(a, "| aa | bb |\n| --- | --- |\n| cc | dd |", 10);
    for (compact) |l| {
        try std.testing.expect(l.kind != .TableBorder);
    }
    var has_rows = false;
    for (compact) |l| {
        if (l.kind == .TableRow) has_rows = true;
    }
    try std.testing.expect(has_rows);
}

test "markdown render blank normalization" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lines = try testRender(a, "before\n```\ncode\n```\nafter", 80);
    try std.testing.expect(!isBlank(lines[lines.len - 1]));
    var prev = false;
    for (lines) |l| {
        const blank = isBlank(l);
        try std.testing.expect(!(blank and prev));
        prev = blank;
    }
    const blank_only = try testRender(a, "\n\n\n", 80);
    try std.testing.expect(blank_only.len == 0);
}

test "markdown wrap and truncation helpers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const long_word = try repeatStr(a, "x", 30);
    var one = [_]Span{try spanNew(a, long_word, .Text)};
    const rows = try wrapSpans(a, &one, 10, testMethod());
    try std.testing.expect(rows.len >= 3);
    var joined: std.ArrayList(u8) = .empty;
    for (rows) |row| {
        try std.testing.expect(spansWidth(row, testMethod()) <= 10);
        for (row) |sp| {
            try joined.appendSlice(a, sp.text);
        }
    }
    try std.testing.expectEqualStrings(long_word, joined.items);
    try std.testing.expect(fitWidth("abc", 2, testMethod()) == 2);
    try std.testing.expect(fitWidth("⚠️", 1, testMethod()) == 0);
    try std.testing.expect(fitWidth("⚠️", 2, testMethod()) == 6);
    try std.testing.expect(firstGraphemeLen("⚠️x") == 6);

    const max = TOOL_OUTPUT_MAX_LINE_BYTES;
    try std.testing.expectEqualStrings(
        "short\nlines\n",
        try truncateLongLinesAt(a, "short\nlines\n", max),
    );
    const exact = try repeatStr(a, "a", max);
    try std.testing.expectEqualStrings(exact, try truncateLongLinesAt(a, exact, max));
    const over = try repeatStr(a, "a", max + 1);
    const expected_over = try std.fmt.allocPrint(a, "{s}...", .{exact});
    try std.testing.expectEqualStrings(expected_over, try truncateLongLinesAt(a, over, max));
    var multibyte: std.ArrayList(u8) = .empty;
    try multibyte.appendSlice(a, try repeatStr(a, "a", max - 1));
    try multibyte.appendSlice(a, "é");
    const tr = try truncateLongLinesAt(a, multibyte.items, max);
    try std.testing.expect(std.mem.endsWith(u8, tr, "..."));
    try std.testing.expect(!containsSub(tr, "é"));
    const with_nl = try repeatStr(a, "z", max + 10);
    try std.testing.expect(!std.mem.endsWith(u8, try truncateLongLinesAt(a, with_nl, max), "\n"));
    const with_nl2 = try std.fmt.allocPrint(a, "{s}\n", .{with_nl});
    try std.testing.expect(std.mem.endsWith(u8, try truncateLongLinesAt(a, with_nl2, max), "\n"));

    const coalesce_input = [_]Span{
        try spanNew(a, "aa", .Text),
        try spanNew(a, "bb", .Text),
        try spanNew(a, "cc", .InlineCode),
        try spanWithEmphasis(a, "bold", .Text, Emphasis.boldEmphasis()),
    };
    const coalesced = try coalesceAdjacentSpans(a, &coalesce_input);
    try std.testing.expect(coalesced.len == 3);
    try std.testing.expectEqualStrings("aabb", coalesced[0].text);
    try std.testing.expectEqualStrings("cc", coalesced[1].text);
}
