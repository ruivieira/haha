//! A small, self-contained TOML reader for haha's `providers.toml`.
//!
//! Supports the TOML features haha needs: top-level tables, nested/dotted and
//! quoted keys, `[table]` headers, `[[array.of.tables]]` arrays of tables,
//! sub-tables, basic and literal strings (single and multi-line) with escapes,
//! integers (decimal/hex/octal/binary, optional sign in decimal), floats,
//! booleans, arrays, inline tables, comments and whitespace.
//!
//! All memory is allocated from the allocator passed to `parse`; callers are
//! expected to use an arena. The API is a tagged value tree plus a strict
//! accessors set.

const std = @import("std");

pub const Entry = struct {
    key: []const u8,
    value: Value,
};

pub const Value = union(enum) {
    table: []Entry,
    array: []Value,
    string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
    null: void,

    /// Look up `key` in a table value. Returns null for non-tables or missing keys.
    pub fn get(self: Value, key: []const u8) ?Value {
        switch (self) {
            .table => |entries| return lookupEntry(entries, key),
            else => return null,
        }
    }

    pub fn getStr(self: Value, key: []const u8) ?[]const u8 {
        const v = self.get(key) orelse return null;
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn getInt(self: Value, key: []const u8) ?i64 {
        const v = self.get(key) orelse return null;
        return switch (v) {
            .integer => |n| n,
            else => null,
        };
    }

    pub fn getBool(self: Value, key: []const u8) ?bool {
        const v = self.get(key) orelse return null;
        return switch (v) {
            .boolean => |b| b,
            else => null,
        };
    }

    pub fn getFloat(self: Value, key: []const u8) ?f64 {
        const v = self.get(key) orelse return null;
        return switch (v) {
            .float => |f| f,
            else => null,
        };
    }

    /// The table under `key`, when it is one.
    pub fn getTable(self: Value, key: []const u8) ?Value {
        const v = self.get(key) orelse return null;
        return switch (v) {
            .table => v,
            else => null,
        };
    }

    /// The array under `key`, when it is one.
    pub fn getArray(self: Value, key: []const u8) ?[]Value {
        const v = self.get(key) orelse return null;
        return switch (v) {
            .array => |items| items,
            else => null,
        };
    }

    pub fn asTable(self: Value) ?[]Entry {
        return switch (self) {
            .table => |entries| entries,
            else => null,
        };
    }

    pub fn asArray(self: Value) ?[]Value {
        return switch (self) {
            .array => |items| items,
            else => null,
        };
    }

    pub fn asStr(self: Value) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn asInt(self: Value) ?i64 {
        return switch (self) {
            .integer => |n| n,
            else => null,
        };
    }

    pub fn asFloat(self: Value) ?f64 {
        return switch (self) {
            .float => |f| f,
            else => null,
        };
    }

    pub fn asBool(self: Value) ?bool {
        return switch (self) {
            .boolean => |b| b,
            else => null,
        };
    }

    pub fn isTable(self: Value) bool {
        return self == .table;
    }

    pub fn isArray(self: Value) bool {
        return self == .array;
    }
};

fn lookupEntry(entries: []const Entry, key: []const u8) ?Value {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.key, key)) return entry.value;
    }
    return null;
}

pub const Result = union(enum) {
    ok: Value,
    err: []const u8,
};

/// Parse `text` as a TOML document. On success returns the root table value;
/// on failure returns a descriptive error message (allocated from `allocator`
/// where possible, otherwise a static literal).
pub fn parse(allocator: std.mem.Allocator, text: []const u8) Result {
    if (!std.unicode.utf8ValidateSlice(text)) {
        return .{ .err = "invalid UTF-8 in TOML input" };
    }
    const src = normalizeNewlines(allocator, text) catch return .{ .err = "out of memory" };
    var parser = Parser{ .allocator = allocator, .src = src };
    const root = parser.parseDocument() catch |e| switch (e) {
        error.OutOfMemory => return .{ .err = "out of memory" },
        error.Parse => {
            const msg = parser.errorMessage() catch return .{ .err = "parse error" };
            return .{ .err = msg };
        },
    };
    const value = convertNode(allocator, root) catch return .{ .err = "out of memory" };
    return .{ .ok = value };
}

// ---------------------------------------------------------------------------
// Internal parser state
// ---------------------------------------------------------------------------

const PError = error{ Parse, OutOfMemory };

const NodeKind = enum { table, array, string, integer, float, boolean };

const TableState = enum {
    root,
    implicit,
    explicit,
    dotted,
    inline_table,
    aot_element,
};

const TableEntry = struct {
    key: []const u8,
    value: *Node,
};

const Node = struct {
    kind: NodeKind,
    entries: std.ArrayList(TableEntry) = .empty,
    items: std.ArrayList(*Node) = .empty,
    is_aot: bool = false,
    state: TableState = .implicit,
    str: []const u8 = "",
    int: i64 = 0,
    float: f64 = 0,
    boolean: bool = false,
};

const Parser = struct {
    allocator: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    depth: usize = 0,
    err_pos: usize = 0,
    err_msg: ?[]const u8 = null,

    fn fail(self: *Parser, pos: usize, comptime fmt: []const u8, args: anytype) PError {
        self.err_pos = if (pos > self.src.len) self.src.len else pos;
        self.err_msg = std.fmt.allocPrint(self.allocator, fmt, args) catch null;
        return error.Parse;
    }

    fn errorMessage(self: *Parser) ![]const u8 {
        const pos = if (self.err_pos > self.src.len) self.src.len else self.err_pos;
        var line: usize = 1;
        var col: usize = 1;
        var i: usize = 0;
        while (i < pos) : (i += 1) {
            if (self.src[i] == '\n') {
                line += 1;
                col = 1;
            } else {
                col += 1;
            }
        }
        const msg = self.err_msg orelse "parse error";
        return std.fmt.allocPrint(self.allocator, "line {d}, column {d}: {s}", .{ line, col, msg });
    }

    fn allocNode(self: *Parser, init: Node) PError!*Node {
        const node = try self.allocator.create(Node);
        node.* = init;
        return node;
    }

    fn newTable(self: *Parser, state: TableState) PError!*Node {
        return self.allocNode(.{ .kind = .table, .state = state });
    }

    fn newArray(self: *Parser) PError!*Node {
        return self.allocNode(.{ .kind = .array });
    }

    fn eof(self: *Parser) bool {
        return self.pos >= self.src.len;
    }

    fn skipSpaces(self: *Parser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c != ' ' and c != '\t') break;
            self.pos += 1;
        }
    }

    fn skipComment(self: *Parser) PError!void {
        // Assumes the current byte is '#'.
        self.pos += 1;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '\n') break;
            if (c == '\r') return self.fail(self.pos, "carriage return in a comment", .{});
            if ((c < 0x20 and c != '\t') or c == 0x7F) {
                return self.fail(self.pos, "control character in a comment", .{});
            }
            self.pos += 1;
        }
    }

    /// Skip spaces, tabs, newlines and comments. Used at document level and in arrays.
    fn skipTrivia(self: *Parser) PError!void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\n') {
                self.pos += 1;
            } else if (c == '\r') {
                return self.fail(self.pos, "carriage return is not allowed here", .{});
            } else if (c == '#') {
                try self.skipComment();
            } else {
                break;
            }
        }
    }

    fn finishLine(self: *Parser) PError!void {
        self.skipSpaces();
        if (self.pos < self.src.len and self.src[self.pos] == '#') {
            try self.skipComment();
        }
        if (self.pos >= self.src.len) return;
        if (self.src[self.pos] == '\n') {
            self.pos += 1;
            return;
        }
        return self.fail(self.pos, "expected a newline after the statement", .{});
    }

    fn parseDocument(self: *Parser) PError!*Node {
        const root = try self.newTable(.root);
        var current: *Node = root;
        while (true) {
            try self.skipTrivia();
            if (self.eof()) break;
            if (self.src[self.pos] == '[') {
                current = try self.parseHeader(root);
                try self.finishLine();
            } else {
                try self.parseKeyValue(current);
                try self.finishLine();
            }
        }
        return root;
    }

    // -- keys ---------------------------------------------------------------

    fn parseSimpleKey(self: *Parser) PError![]const u8 {
        self.skipSpaces();
        if (self.eof()) return self.fail(self.pos, "expected a key", .{});
        const c = self.src[self.pos];
        if (c == '"') {
            if (self.startsWith("\"\"\"")) {
                return self.fail(self.pos, "multiline strings are not allowed as keys", .{});
            }
            return try self.parseBasicString();
        }
        if (c == '\'') {
            if (self.startsWith("'''")) {
                return self.fail(self.pos, "multiline strings are not allowed as keys", .{});
            }
            return try self.parseLiteralString();
        }
        if (isBareKeyChar(c)) {
            const start = self.pos;
            while (self.pos < self.src.len and isBareKeyChar(self.src[self.pos])) self.pos += 1;
            return try self.allocator.dupe(u8, self.src[start..self.pos]);
        }
        return self.fail(self.pos, "expected a key", .{});
    }

    fn parseKeyPath(self: *Parser) PError![]const []const u8 {
        var segments: std.ArrayList([]const u8) = .empty;
        try segments.append(self.allocator, try self.parseSimpleKey());
        while (true) {
            self.skipSpaces();
            if (self.pos < self.src.len and self.src[self.pos] == '.') {
                self.pos += 1;
                self.skipSpaces();
                const seg = try self.parseSimpleKey();
                try segments.append(self.allocator, seg);
                if (segments.items.len > 64) {
                    return self.fail(self.pos, "key path is too deep", .{});
                }
            } else {
                break;
            }
        }
        return try segments.toOwnedSlice(self.allocator);
    }

    fn startsWith(self: *Parser, prefix: []const u8) bool {
        if (self.pos + prefix.len > self.src.len) return false;
        return std.mem.eql(u8, self.src[self.pos .. self.pos + prefix.len], prefix);
    }

    // -- headers ------------------------------------------------------------

    fn parseHeader(self: *Parser, root: *Node) PError!*Node {
        const start = self.pos;
        self.pos += 1; // '['
        var is_array = false;
        if (!self.eof() and self.src[self.pos] == '[') {
            is_array = true;
            self.pos += 1;
        }
        self.skipSpaces();
        if (self.eof()) return self.fail(start, "unterminated table header", .{});
        const segments = try self.parseKeyPath();
        self.skipSpaces();
        if (self.eof()) return self.fail(start, "unterminated table header", .{});
        if (is_array) {
            if (!(self.pos + 1 < self.src.len and self.src[self.pos] == ']' and self.src[self.pos + 1] == ']')) {
                return self.fail(self.pos, "expected ']]' to close the array-of-tables header", .{});
            }
            self.pos += 2;
            return try self.defineArrayTable(root, segments);
        }
        if (self.src[self.pos] != ']') {
            return self.fail(self.pos, "expected ']' to close the table header", .{});
        }
        self.pos += 1;
        return try self.defineTable(root, segments);
    }

    /// Walk `segments` from `root` to the parent table of a header.
    fn resolveTableParent(self: *Parser, root: *Node, segments: []const []const u8) PError!*Node {
        var current: *Node = root;
        for (segments[0 .. segments.len - 1]) |seg| {
            if (findTableEntry(current, seg)) |entry| {
                switch (entry.kind) {
                    .table => {
                        if (entry.state == .inline_table) {
                            return self.fail(self.pos, "cannot extend inline table '{s}'", .{seg});
                        }
                        current = entry;
                    },
                    .array => {
                        if (!entry.is_aot or entry.items.items.len == 0) {
                            return self.fail(self.pos, "cannot redefine '{s}' as a table", .{seg});
                        }
                        const last = entry.items.items[entry.items.items.len - 1];
                        current = last;
                    },
                    else => return self.fail(self.pos, "cannot redefine '{s}' as a table", .{seg}),
                }
            } else {
                const t = try self.newTable(.implicit);
                try current.entries.append(self.allocator, .{ .key = seg, .value = t });
                current = t;
            }
        }
        return current;
    }

    fn defineTable(self: *Parser, root: *Node, segments: []const []const u8) PError!*Node {
        const parent = try self.resolveTableParent(root, segments);
        const last = segments[segments.len - 1];
        if (findTableEntry(parent, last)) |entry| {
            if (entry.kind != .table) {
                return self.fail(self.pos, "cannot redefine '{s}' as a table", .{last});
            }
            if (entry.state == .inline_table) {
                return self.fail(self.pos, "cannot extend inline table '{s}'", .{last});
            }
            if (entry.state != .implicit) {
                return self.fail(self.pos, "table '{s}' is defined more than once", .{last});
            }
            entry.state = .explicit;
            return entry;
        }
        const t = try self.newTable(.explicit);
        try parent.entries.append(self.allocator, .{ .key = last, .value = t });
        return t;
    }

    fn defineArrayTable(self: *Parser, root: *Node, segments: []const []const u8) PError!*Node {
        const parent = try self.resolveTableParent(root, segments);
        const last = segments[segments.len - 1];
        if (findTableEntry(parent, last)) |entry| {
            if (entry.kind != .array or !entry.is_aot) {
                return self.fail(self.pos, "cannot redefine '{s}' as an array of tables", .{last});
            }
            const elem = try self.newTable(.aot_element);
            try entry.items.append(self.allocator, elem);
            return elem;
        }
        const arr = try self.newArray();
        arr.is_aot = true;
        const elem = try self.newTable(.aot_element);
        try arr.items.append(self.allocator, elem);
        try parent.entries.append(self.allocator, .{ .key = last, .value = arr });
        return elem;
    }

    // -- key/value assignments ---------------------------------------------

    fn parseKeyValue(self: *Parser, table: *Node) PError!void {
        const segments = try self.parseKeyPath();
        self.skipSpaces();
        if (self.eof() or self.src[self.pos] != '=') {
            return self.fail(self.pos, "expected '=' after a key", .{});
        }
        self.pos += 1;
        self.skipSpaces();
        if (self.eof()) return self.fail(self.pos, "expected a value", .{});
        const value = try self.parseValue();
        try self.setKeyPath(table, segments, value, self.pos);
    }

    fn setKeyPath(
        self: *Parser,
        table: *Node,
        segments: []const []const u8,
        value: *Node,
        pos: usize,
    ) PError!void {
        var current: *Node = table;
        for (segments[0 .. segments.len - 1]) |seg| {
            if (findTableEntry(current, seg)) |entry| {
                if (entry.kind != .table) {
                    return self.fail(pos, "cannot redefine '{s}' as a table", .{seg});
                }
                switch (entry.state) {
                    .dotted, .implicit => current = entry,
                    .inline_table => return self.fail(pos, "cannot extend inline table '{s}'", .{seg}),
                    else => return self.fail(pos, "cannot extend table '{s}' with a dotted key", .{seg}),
                }
            } else {
                const t = try self.newTable(.dotted);
                try current.entries.append(self.allocator, .{ .key = seg, .value = t });
                current = t;
            }
        }
        const last = segments[segments.len - 1];
        if (findTableEntry(current, last) != null) {
            return self.fail(pos, "duplicate key '{s}'", .{last});
        }
        try current.entries.append(self.allocator, .{ .key = last, .value = value });
    }

    // -- values -------------------------------------------------------------

    fn parseValue(self: *Parser) PError!*Node {
        if (self.depth >= 128) return self.fail(self.pos, "nesting is too deep", .{});
        self.depth += 1;
        defer self.depth -= 1;

        if (self.eof()) return self.fail(self.pos, "expected a value", .{});
        const c = self.src[self.pos];
        return switch (c) {
            '"' => blk: {
                const s = try self.parseBasicString();
                break :blk try self.allocNode(.{ .kind = .string, .str = s });
            },
            '\'' => blk: {
                const s = try self.parseLiteralString();
                break :blk try self.allocNode(.{ .kind = .string, .str = s });
            },
            '[' => try self.parseArray(),
            '{' => try self.parseInlineTable(),
            else => try self.parseScalar(),
        };
    }

    fn parseArray(self: *Parser) PError!*Node {
        const start = self.pos;
        self.pos += 1; // '['
        const node = try self.newArray();
        while (true) {
            try self.skipTrivia();
            if (self.eof()) return self.fail(start, "unterminated array", .{});
            if (self.src[self.pos] == ']') {
                self.pos += 1;
                break;
            }
            const val = try self.parseValue();
            try node.items.append(self.allocator, val);
            try self.skipTrivia();
            if (self.eof()) return self.fail(start, "unterminated array", .{});
            const c = self.src[self.pos];
            if (c == ',') {
                self.pos += 1;
                continue;
            }
            if (c == ']') {
                self.pos += 1;
                break;
            }
            return self.fail(self.pos, "expected ',' or ']' in array", .{});
        }
        return node;
    }

    fn parseInlineTable(self: *Parser) PError!*Node {
        const start = self.pos;
        self.pos += 1; // '{'
        const node = try self.newTable(.implicit);
        while (true) {
            try self.skipTrivia();
            if (self.eof()) return self.fail(start, "unterminated inline table", .{});
            if (self.src[self.pos] == '}') {
                self.pos += 1;
                break;
            }
            const segments = try self.parseKeyPath();
            self.skipSpaces();
            if (self.eof() or self.src[self.pos] != '=') {
                return self.fail(self.pos, "expected '=' after a key in inline table", .{});
            }
            self.pos += 1;
            self.skipSpaces();
            const val = try self.parseValue();
            try self.setKeyPath(node, segments, val, self.pos);
            try self.skipTrivia();
            if (self.eof()) return self.fail(start, "unterminated inline table", .{});
            const c = self.src[self.pos];
            if (c == ',') {
                self.pos += 1;
                continue;
            }
            if (c == '}') {
                self.pos += 1;
                break;
            }
            return self.fail(self.pos, "expected ',' or '}}' in inline table", .{});
        }
        node.state = .inline_table;
        return node;
    }

    fn parseScalar(self: *Parser) PError!*Node {
        const start = self.pos;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == ',' or c == ']' or c == '}' or c == '#') break;
            self.pos += 1;
        }
        const tok = self.src[start..self.pos];
        if (tok.len == 0) return self.fail(start, "expected a value", .{});
        if (std.mem.eql(u8, tok, "true")) return self.allocNode(.{ .kind = .boolean, .boolean = true });
        if (std.mem.eql(u8, tok, "false")) return self.allocNode(.{ .kind = .boolean, .boolean = false });
        if (specialFloat(tok)) |f| return self.allocNode(.{ .kind = .float, .float = f });
        if (isRadixPrefix(tok) or !looksLikeFloat(tok)) {
            const n = try self.parseIntToken(start, tok);
            return self.allocNode(.{ .kind = .integer, .int = n });
        }
        const f = try self.parseFloatToken(start, tok);
        return self.allocNode(.{ .kind = .float, .float = f });
    }

    fn parseIntToken(self: *Parser, start: usize, tok: []const u8) PError!i64 {
        if (isRadixPrefix(tok)) return try self.parseRadixInt(start, tok);
        var i: usize = 0;
        var neg = false;
        if (tok[i] == '+' or tok[i] == '-') {
            neg = tok[i] == '-';
            i += 1;
        }
        if (i >= tok.len or !isDigit(tok[i])) {
            return self.fail(start, "invalid integer '{s}'", .{tok});
        }
        if (tok[i] == '0' and i + 1 < tok.len) {
            const next = tok[i + 1];
            if (isDigit(next) or next == '_') {
                return self.fail(start, "leading zeros are not allowed in integer '{s}'", .{tok});
            }
        }
        var mag: u64 = 0;
        var prev_digit = false;
        while (i < tok.len) : (i += 1) {
            const c = tok[i];
            if (c == '_') {
                if (!prev_digit or i + 1 >= tok.len or !isDigit(tok[i + 1])) {
                    return self.fail(start, "invalid integer '{s}'", .{tok});
                }
                prev_digit = false;
                continue;
            }
            if (!isDigit(c)) return self.fail(start, "invalid integer '{s}'", .{tok});
            const d: u64 = c - '0';
            if (mag > (std.math.maxInt(u64) - d) / 10) {
                return self.fail(start, "integer '{s}' is out of range", .{tok});
            }
            mag = mag * 10 + d;
            prev_digit = true;
        }
        const max_i64: u64 = @intCast(std.math.maxInt(i64));
        if (neg) {
            const min_mag: u64 = @as(u64, 1) << 63;
            if (mag > min_mag) return self.fail(start, "integer '{s}' is out of range", .{tok});
            if (mag == min_mag) return std.math.minInt(i64);
            return -@as(i64, @intCast(mag));
        }
        if (mag > max_i64) return self.fail(start, "integer '{s}' is out of range", .{tok});
        return @intCast(mag);
    }

    fn parseRadixInt(self: *Parser, start: usize, tok: []const u8) PError!i64 {
        const base: u64 = switch (tok[1]) {
            'x' => 16,
            'o' => 8,
            'b' => 2,
            else => unreachable,
        };
        if (tok.len <= 2) return self.fail(start, "invalid integer '{s}'", .{tok});
        var mag: u64 = 0;
        var i: usize = 2;
        var prev_digit = false;
        var digits: usize = 0;
        while (i < tok.len) : (i += 1) {
            const c = tok[i];
            if (c == '_') {
                if (!prev_digit or i + 1 >= tok.len) {
                    return self.fail(start, "invalid integer '{s}'", .{tok});
                }
                const nd = digitValue(tok[i + 1]) orelse return self.fail(start, "invalid integer '{s}'", .{tok});
                if (nd >= base) return self.fail(start, "invalid integer '{s}'", .{tok});
                prev_digit = false;
                continue;
            }
            const d = digitValue(c) orelse return self.fail(start, "invalid integer '{s}'", .{tok});
            if (d >= base) return self.fail(start, "invalid integer '{s}'", .{tok});
            if (mag > (std.math.maxInt(u64) - @as(u64, d)) / base) {
                return self.fail(start, "integer '{s}' is out of range", .{tok});
            }
            mag = mag * base + d;
            digits += 1;
            prev_digit = true;
        }
        if (digits == 0) return self.fail(start, "invalid integer '{s}'", .{tok});
        if (mag > @as(u64, @intCast(std.math.maxInt(i64)))) {
            return self.fail(start, "integer '{s}' is out of range", .{tok});
        }
        return @intCast(mag);
    }

    fn parseFloatToken(self: *Parser, start: usize, tok: []const u8) PError!f64 {
        var cleaned: std.ArrayList(u8) = .empty;
        defer cleaned.deinit(self.allocator);

        var i: usize = 0;
        if (tok[i] == '+' or tok[i] == '-') {
            try cleaned.append(self.allocator, tok[i]);
            i += 1;
        }
        if (!try self.appendDigitRun(&cleaned, tok, &i, true)) {
            return self.fail(start, "invalid float '{s}'", .{tok});
        }
        var saw_dot = false;
        var saw_exp = false;
        if (i < tok.len and tok[i] == '.') {
            saw_dot = true;
            try cleaned.append(self.allocator, '.');
            i += 1;
            if (!try self.appendDigitRun(&cleaned, tok, &i, false)) {
                return self.fail(start, "invalid float '{s}'", .{tok});
            }
        }
        if (i < tok.len and (tok[i] == 'e' or tok[i] == 'E')) {
            saw_exp = true;
            try cleaned.append(self.allocator, 'e');
            i += 1;
            if (i < tok.len and (tok[i] == '+' or tok[i] == '-')) {
                try cleaned.append(self.allocator, tok[i]);
                i += 1;
            }
            if (!try self.appendDigitRun(&cleaned, tok, &i, false)) {
                return self.fail(start, "invalid float '{s}'", .{tok});
            }
        }
        if (i != tok.len or (!saw_dot and !saw_exp)) {
            return self.fail(start, "invalid float '{s}'", .{tok});
        }
        return std.fmt.parseFloat(f64, cleaned.items) catch
            return self.fail(start, "invalid float '{s}'", .{tok});
    }

    fn appendDigitRun(
        self: *Parser,
        out: *std.ArrayList(u8),
        tok: []const u8,
        i: *usize,
        forbid_leading_zero: bool,
    ) PError!bool {
        if (i.* >= tok.len or !isDigit(tok[i.*])) return false;
        if (forbid_leading_zero and tok[i.*] == '0') {
            if (i.* + 1 < tok.len) {
                const next = tok[i.* + 1];
                if (isDigit(next)) return false;
                if (next == '_' and i.* + 2 < tok.len and isDigit(tok[i.* + 2])) return false;
            }
        }
        while (true) {
            if (i.* >= tok.len or !isDigit(tok[i.*])) break;
            try out.append(self.allocator, tok[i.*]);
            i.* += 1;
            if (i.* < tok.len and tok[i.*] == '_') {
                if (i.* + 1 >= tok.len or !isDigit(tok[i.* + 1])) return false;
                i.* += 1;
            }
        }
        return true;
    }

    // -- strings ------------------------------------------------------------

    fn parseBasicString(self: *Parser) PError![]const u8 {
        if (self.startsWith("\"\"\"")) return try self.parseMultilineBasicString();
        const start = self.pos;
        self.pos += 1; // opening '"'
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (self.eof()) return self.fail(start, "unterminated string", .{});
            const c = self.src[self.pos];
            if (c == '"') {
                self.pos += 1;
                break;
            }
            if (c == '\n') return self.fail(self.pos, "newline in string", .{});
            if (c == '\r') return self.fail(self.pos, "carriage return in string", .{});
            if ((c < 0x20 and c != '\t') or c == 0x7F) {
                return self.fail(self.pos, "control character in string", .{});
            }
            if (c == '\\') {
                self.pos += 1;
                try self.parseEscape(&out);
            } else {
                try out.append(self.allocator, c);
                self.pos += 1;
            }
        }
        if (out.items.len == 0) return "";
        return try out.toOwnedSlice(self.allocator);
    }

    fn parseLiteralString(self: *Parser) PError![]const u8 {
        if (self.startsWith("'''")) return try self.parseMultilineLiteralString();
        const start = self.pos;
        self.pos += 1; // opening '\''
        while (true) {
            if (self.eof()) return self.fail(start, "unterminated literal string", .{});
            const c = self.src[self.pos];
            if (c == '\'') {
                const raw = self.src[start + 1 .. self.pos];
                self.pos += 1;
                return try self.allocator.dupe(u8, raw);
            }
            if (c == '\n' or c == '\r') {
                return self.fail(self.pos, "newline in literal string", .{});
            }
            if ((c < 0x20 and c != '\t') or c == 0x7F) {
                return self.fail(self.pos, "control character in literal string", .{});
            }
            self.pos += 1;
        }
    }

    fn parseMultilineBasicString(self: *Parser) PError![]const u8 {
        const start = self.pos;
        self.pos += 3; // opening """
        if (!self.eof() and self.src[self.pos] == '\n') self.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (self.eof()) return self.fail(start, "unterminated multiline string", .{});
            const c = self.src[self.pos];
            if (c == '"') {
                var run: usize = 0;
                while (self.pos + run < self.src.len and self.src[self.pos + run] == '"') run += 1;
                if (run >= 3) {
                    if (run >= 6) {
                        return self.fail(self.pos, "too many consecutive quotes in multiline string", .{});
                    }
                    var q: usize = 0;
                    while (q < run - 3) : (q += 1) try out.append(self.allocator, '"');
                    self.pos += run;
                    break;
                }
                var q: usize = 0;
                while (q < run) : (q += 1) try out.append(self.allocator, '"');
                self.pos += run;
                continue;
            }
            if (c == '\\') {
                self.pos += 1;
                if (self.eof()) return self.fail(self.pos - 1, "unterminated escape sequence", .{});
                const next = self.src[self.pos];
                if (next == '\n' or next == ' ' or next == '\t') {
                    var j = self.pos;
                    while (j < self.src.len and (self.src[j] == ' ' or self.src[j] == '\t')) j += 1;
                    if (j < self.src.len and self.src[j] == '\n') {
                        self.pos = j;
                        while (self.pos < self.src.len and
                            (self.src[self.pos] == ' ' or self.src[self.pos] == '\t' or self.src[self.pos] == '\n'))
                        {
                            self.pos += 1;
                        }
                    } else {
                        return self.fail(self.pos, "invalid escape sequence", .{});
                    }
                } else {
                    try self.parseEscape(&out);
                }
                continue;
            }
            if (c == '\r') return self.fail(self.pos, "carriage return in string", .{});
            if (c == '\n' or c == '\t') {
                try out.append(self.allocator, c);
                self.pos += 1;
                continue;
            }
            if (c < 0x20 or c == 0x7F) return self.fail(self.pos, "control character in string", .{});
            try out.append(self.allocator, c);
            self.pos += 1;
        }
        if (out.items.len == 0) return "";
        return try out.toOwnedSlice(self.allocator);
    }

    fn parseMultilineLiteralString(self: *Parser) PError![]const u8 {
        const start = self.pos;
        self.pos += 3; // opening '''
        if (!self.eof() and self.src[self.pos] == '\n') self.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (self.eof()) return self.fail(start, "unterminated multiline literal string", .{});
            const c = self.src[self.pos];
            if (c == '\'') {
                var run: usize = 0;
                while (self.pos + run < self.src.len and self.src[self.pos + run] == '\'') run += 1;
                if (run >= 3) {
                    if (run >= 6) {
                        return self.fail(self.pos, "too many consecutive quotes in multiline literal string", .{});
                    }
                    var q: usize = 0;
                    while (q < run - 3) : (q += 1) try out.append(self.allocator, '\'');
                    self.pos += run;
                    break;
                }
                var q: usize = 0;
                while (q < run) : (q += 1) try out.append(self.allocator, '\'');
                self.pos += run;
                continue;
            }
            if (c == '\r') return self.fail(self.pos, "carriage return in string", .{});
            if (c == '\n' or c == '\t') {
                try out.append(self.allocator, c);
                self.pos += 1;
                continue;
            }
            if (c < 0x20 or c == 0x7F) return self.fail(self.pos, "control character in string", .{});
            try out.append(self.allocator, c);
            self.pos += 1;
        }
        if (out.items.len == 0) return "";
        return try out.toOwnedSlice(self.allocator);
    }

    fn parseEscape(self: *Parser, out: *std.ArrayList(u8)) PError!void {
        if (self.eof()) return self.fail(self.pos, "unterminated escape sequence", .{});
        const c = self.src[self.pos];
        self.pos += 1;
        switch (c) {
            'b' => try out.append(self.allocator, 0x08),
            't' => try out.append(self.allocator, '\t'),
            'n' => try out.append(self.allocator, '\n'),
            'f' => try out.append(self.allocator, 0x0C),
            'r' => try out.append(self.allocator, '\r'),
            '"' => try out.append(self.allocator, '"'),
            '\\' => try out.append(self.allocator, '\\'),
            'u' => try self.parseUnicodeEscape(out, 4),
            'U' => try self.parseUnicodeEscape(out, 8),
            else => return self.fail(self.pos - 1, "invalid escape sequence '\\{c}'", .{c}),
        }
    }

    fn parseUnicodeEscape(self: *Parser, out: *std.ArrayList(u8), digits: usize) PError!void {
        if (self.pos + digits > self.src.len) {
            return self.fail(self.pos, "incomplete unicode escape", .{});
        }
        var cp: u32 = 0;
        var i: usize = 0;
        while (i < digits) : (i += 1) {
            const d = hexDigit(self.src[self.pos + i]) orelse
                return self.fail(self.pos + i, "invalid hex digit in unicode escape", .{});
            cp = (cp << 4) | d;
            if (cp > 0x10FFFF) return self.fail(self.pos, "unicode escape out of range", .{});
        }
        if (cp >= 0xD800 and cp <= 0xDFFF) {
            return self.fail(self.pos, "unicode escape encodes a surrogate", .{});
        }
        self.pos += digits;
        var buf: [4]u8 = undefined;
        const n = encodeUtf8(@intCast(cp), &buf);
        try out.appendSlice(self.allocator, buf[0..n]);
    }
};

fn findTableEntry(table: *Node, key: []const u8) ?*Node {
    for (table.entries.items) |entry| {
        if (std.mem.eql(u8, entry.key, key)) return entry.value;
    }
    return null;
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isBareKeyChar(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or
        (c >= '0' and c <= '9') or c == '_' or c == '-';
}

fn digitValue(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn hexDigit(c: u8) ?u32 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn isRadixPrefix(tok: []const u8) bool {
    return tok.len >= 2 and tok[0] == '0' and (tok[1] == 'x' or tok[1] == 'o' or tok[1] == 'b');
}

fn looksLikeFloat(tok: []const u8) bool {
    if (isRadixPrefix(tok)) return false;
    for (tok) |c| {
        if (c == '.' or c == 'e' or c == 'E') return true;
    }
    return false;
}

fn specialFloat(tok: []const u8) ?f64 {
    const pos_inf = std.math.inf(f64);
    if (std.mem.eql(u8, tok, "inf") or std.mem.eql(u8, tok, "+inf")) return pos_inf;
    if (std.mem.eql(u8, tok, "-inf")) return -pos_inf;
    if (std.mem.eql(u8, tok, "nan") or std.mem.eql(u8, tok, "+nan") or std.mem.eql(u8, tok, "-nan")) {
        return std.math.nan(f64);
    }
    return null;
}

fn encodeUtf8(cp: u21, out: *[4]u8) usize {
    if (cp <= 0x7F) {
        out[0] = @intCast(cp);
        return 1;
    }
    if (cp <= 0x7FF) {
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp <= 0xFFFF) {
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    }
    out[0] = @intCast(0xF0 | (cp >> 18));
    out[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
    out[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
    out[3] = @intCast(0x80 | (cp & 0x3F));
    return 4;
}

fn normalizeNewlines(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var needs = false;
    var i: usize = 0;
    while (i + 1 < text.len) : (i += 1) {
        if (text[i] == '\r' and text[i + 1] == '\n') {
            needs = true;
            break;
        }
    }
    if (!needs) return text;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(allocator, text.len);
    i = 0;
    while (i < text.len) {
        if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') {
            try out.append(allocator, '\n');
            i += 2;
        } else {
            try out.append(allocator, text[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn convertNode(allocator: std.mem.Allocator, node: *Node) error{OutOfMemory}!Value {
    switch (node.kind) {
        .string => return .{ .string = node.str },
        .integer => return .{ .integer = node.int },
        .float => return .{ .float = node.float },
        .boolean => return .{ .boolean = node.boolean },
        .array => {
            const items = try allocator.alloc(Value, node.items.items.len);
            for (node.items.items, 0..) |child, i| {
                items[i] = try convertNode(allocator, child);
            }
            return .{ .array = items };
        },
        .table => {
            const entries = try allocator.alloc(Entry, node.entries.items.len);
            for (node.entries.items, 0..) |te, i| {
                entries[i] = .{ .key = te.key, .value = try convertNode(allocator, te.value) };
            }
            return .{ .table = entries };
        },
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn expectParseOk(allocator: std.mem.Allocator, text: []const u8) !Value {
    return switch (parse(allocator, text)) {
        .ok => |v| v,
        .err => |e| {
            std.debug.print("expected parse success, got error: {s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
}

fn expectParseErr(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    return switch (parse(allocator, text)) {
        .ok => {
            std.debug.print("expected parse error for input: {s}\n", .{text});
            return error.TestUnexpectedResult;
        },
        .err => |e| e,
    };
}

fn expectString(allocator: std.mem.Allocator, text: []const u8, key: []const u8, expected: []const u8) !void {
    const v = try expectParseOk(allocator, text);
    try std.testing.expectEqualStrings(expected, v.getStr(key) orelse return error.TestUnexpectedResult);
}

fn expectAllRejected(allocator: std.mem.Allocator, cases: []const []const u8) !void {
    for (cases) |case| {
        const err = try expectParseErr(allocator, case);
        if (err.len == 0) return error.TestUnexpectedResult;
    }
}

test "providers.toml real user shape parses into a value tree" {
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
    const doc = try expectParseOk(arena, text);
    const opencode = doc.getTable("opencode-go") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Custom (opencode-go)", opencode.getStr("display_name").?);
    try std.testing.expectEqualStrings("openai", opencode.getStr("protocol").?);
    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/openai/v1", opencode.getStr("base_url").?);
    try std.testing.expectEqualStrings("OPENCODE_GO_API_KEY", opencode.getStr("api_key_env").?);
    try std.testing.expectEqual(@as(?bool, true), opencode.getBool("discover_models"));
    try std.testing.expect(opencode.getInt("context_window") == null);

    const headers = opencode.getTable("headers") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ses_maki_static_session_01", headers.getStr("x-opencode-session").?);
    try std.testing.expectEqual(@as(usize, 1), headers.asTable().?.len);

    const ollama = doc.getTable("ollama") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?i64, 8192), ollama.getInt("context_window"));
    const models = ollama.getArray("models") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), models.len);
    try std.testing.expectEqualStrings("served-window", models[0].getStr("id").?);
    try std.testing.expectEqualStrings("medium", models[0].getStr("tier").?);
    try std.testing.expectEqual(@as(?i64, 999999), models[0].getInt("context_window"));

    const anthropic = doc.getTable("anthropic") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?i64, 100000), anthropic.getInt("context_window"));

    // Root entries preserve document order.
    const root_entries = doc.asTable().?;
    try std.testing.expectEqual(@as(usize, 3), root_entries.len);
    try std.testing.expectEqualStrings("opencode-go", root_entries[0].key);
    try std.testing.expectEqualStrings("ollama", root_entries[1].key);
    try std.testing.expectEqualStrings("anthropic", root_entries[2].key);
}

test "context window precedence fixture parses arrays of tables and negative integers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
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
    ;
    const doc = try expectParseOk(arena, text);
    const ollama = doc.getTable("ollama") orelse return error.TestUnexpectedResult;
    const models = ollama.getArray("models") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), models.len);
    try std.testing.expectEqualStrings("served-window", models[0].getStr("id").?);
    try std.testing.expectEqualStrings("inherits-provider", models[1].getStr("id").?);
    try std.testing.expectEqualStrings("zero-window", models[2].getStr("id").?);
    try std.testing.expectEqual(@as(?i64, 999999), models[0].getInt("context_window"));
    try std.testing.expect(models[1].getInt("context_window") == null);
    try std.testing.expectEqual(@as(?i64, 0), models[2].getInt("context_window"));

    const plain = doc.getTable("plain") orelse return error.TestUnexpectedResult;
    const plain_models = plain.getArray("models") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), plain_models.len);
    try std.testing.expectEqualStrings("unset", plain_models[0].getStr("id").?);

    const negative = doc.getTable("negative") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?i64, -5), negative.getInt("context_window"));
}

test "model selection fixtures parse provider tables and model arrays" {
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
    const doc = try expectParseOk(arena, fixture);
    const p1 = doc.getTable("p1") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("p1/from-default", p1.getStr("default_model").?);
    const p1_models = p1.getArray("models") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), p1_models.len);
    try std.testing.expectEqualStrings("strong-one", p1_models[0].getStr("id").?);
    try std.testing.expectEqualStrings("strong", p1_models[0].getStr("tier").?);
    try std.testing.expectEqualStrings("medium-one", p1_models[1].getStr("id").?);

    const default_tier =
        \\[s]
        \\protocol = "openai"
        \\base_url = "https://example.test/v1"
        \\
        \\[[s.models]]
        \\id = "defaulted"
        \\
    ;
    const sdoc = try expectParseOk(arena, default_tier);
    const s = sdoc.getTable("s") orelse return error.TestUnexpectedResult;
    const s_models = s.getArray("models") orelse return error.TestUnexpectedResult;
    try std.testing.expect(s_models[0].getStr("tier") == null);
    try std.testing.expectEqualStrings("defaulted", s_models[0].getStr("id").?);
}

test "provider fixtures with base_url and inline api_key parse" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base_fixture =
        \\[my-p]
        \\protocol = "openai"
        \\base_url = "https://config.example/v1/"
        \\
    ;
    const doc = try expectParseOk(arena, base_fixture);
    const my_p = doc.getTable("my-p") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("https://config.example/v1/", my_p.getStr("base_url").?);

    const key_fixture =
        \\[opencode-go]
        \\protocol = "openai"
        \\base_url = "https://example.test/v1"
        \\api_key_env = "TEST_PROVIDER_KEY"
        \\api_key = "inline-key"
        \\
    ;
    const kdoc = try expectParseOk(arena, key_fixture);
    const opencode = kdoc.getTable("opencode-go") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("inline-key", opencode.getStr("api_key").?);
    try std.testing.expectEqualStrings("TEST_PROVIDER_KEY", opencode.getStr("api_key_env").?);
}

test "scalar types, dotted keys, arrays, inline tables, and comments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        \\# leading comment
        \\title = "hello" # trailing comment
        \\lit = 'no \escapes \u0041 here'
        \\empty = ""
        \\neg = -42
        \\under = 1_000_000
        \\hex = 0xff
        \\oct = 0o755
        \\bin = 0b1010
        \\floaty = 3.5
        \\exp = 1e10
        \\neg_exp = -2.5e-3
        \\flag = true
        \\off = false
        \\arr = [1, 2, 3,]
        \\nested = [[1, 2], ["a", "b"]]
        \\tbl = { x = 1, y = "two", nested = { z = true } }
        \\dotted.key.leaf = "deep"
        \\site."google.com" = true
        \\"quoted key" = 7
        \\[server]
        \\host = "localhost"
        \\[server.tls]
        \\enabled = false
        \\
    ;
    const v = try expectParseOk(arena, text);
    try std.testing.expectEqualStrings("hello", v.getStr("title").?);
    try std.testing.expectEqualStrings("no \\escapes \\u0041 here", v.getStr("lit").?);
    try std.testing.expectEqualStrings("", v.getStr("empty").?);
    try std.testing.expectEqual(@as(?i64, -42), v.getInt("neg"));
    try std.testing.expectEqual(@as(?i64, 1_000_000), v.getInt("under"));
    try std.testing.expectEqual(@as(?i64, 255), v.getInt("hex"));
    try std.testing.expectEqual(@as(?i64, 493), v.getInt("oct"));
    try std.testing.expectEqual(@as(?i64, 10), v.getInt("bin"));
    try std.testing.expect(v.getFloat("floaty").? == 3.5);
    try std.testing.expect(v.getFloat("exp").? == 1e10);
    try std.testing.expect(v.getFloat("neg_exp").? == -2.5e-3);
    try std.testing.expectEqual(@as(?bool, true), v.getBool("flag"));
    try std.testing.expectEqual(@as(?bool, false), v.getBool("off"));

    const arr = v.getArray("arr") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), arr.len);
    try std.testing.expectEqual(@as(?i64, 3), arr[2].asInt());
    const nested = v.getArray("nested") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), nested.len);
    try std.testing.expectEqual(@as(usize, 2), nested[0].asArray().?.len);
    try std.testing.expectEqualStrings("b", nested[1].asArray().?[1].asStr().?);

    const tbl = v.getTable("tbl") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?i64, 1), tbl.getInt("x"));
    try std.testing.expectEqualStrings("two", tbl.getStr("y").?);
    const inner = tbl.getTable("nested") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?bool, true), inner.getBool("z"));

    const dotted = v.getTable("dotted") orelse return error.TestUnexpectedResult;
    const key = dotted.getTable("key") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("deep", key.getStr("leaf").?);
    const site = v.getTable("site") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?bool, true), site.getBool("google.com"));
    try std.testing.expectEqual(@as(?i64, 7), v.getInt("quoted key"));

    const server = v.getTable("server") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("localhost", server.getStr("host").?);
    const tls = server.getTable("tls") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?bool, false), tls.getBool("enabled"));
}

test "basic and literal strings handle escapes and unicode" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectString(arena, "plain = \"hello world café 😀\"\n" ++
        "esc = \"\\b\\t\\n\\f\\r\\\"\\\\\"\n" ++
        "uni = \"\\u0000\\u007f\\u00e9\\uD7FF\\uE000\\uFFFF\\U0001F600\\U0010FFFF\"\n" ++
        "lit = 'no \\escapes \\u0041 \there'\n", "plain", "hello world café 😀");
    try expectString(arena, "esc = \"\\b\\t\\n\\f\\r\\\"\\\\\"\n", "esc", "\x08\t\n\x0c\r\"\\");
    try expectString(arena, "uni = \"\\u0000\\u007f\\u00e9\\uD7FF\\uE000\\uFFFF\\U0001F600\\U0010FFFF\"\n", "uni", "\x00\x7fé\u{D7FF}\u{E000}\u{FFFF}😀\u{10FFFF}");
    try expectString(arena, "lit = 'no \\escapes \\u0041 \there'\n", "lit", "no \\escapes \\u0041 \there");

    try expectAllRejected(arena, &.{
        "a = \"\\uD800\"",
        "a = \"\\uDBFF\"",
        "a = \"\\uDC00\"",
        "a = \"\\uDFFF\"",
        "a = \"\\uD83D\\uDE00\"",
        "a = \"\\U0000D800\"",
        "a = \"\\U0000DFFF\"",
        "a = \"\\U00110000\"",
        "a = \"\\UFFFFFFFF\"",
        "a = \"\\u123\"",
        "a = \"\\u123g\"",
        "a = \"\\U1234567\"",
        "a = \"\\u+041\"",
        "a = \"\\q\"",
        "a = \"\\/\"",
        "a = \"\\'\"",
        "a = \"\\0\"",
        "a = \"\\a\"",
        "a = \"\\v\"",
        "a = \"\\ \"",
        "a = \"\\\n\"",
        "a = \"a\nb\"",
        "a = \"a\r\nb\"",
        "a = 'a\nb'",
        "a = 'a\r\nb'",
        "a = \"unterminated",
        "a = \"\\",
        "a = 'unterminated",
    });
}

test "multiline strings trim first newline and handle trailing quotes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectString(arena, "a = \"\"\"\nhello\nworld\"\"\"", "a", "hello\nworld");
    try expectString(arena, "a = \"\"\"\r\nhello\r\nworld\"\"\"", "a", "hello\nworld");
    try expectString(arena, "a = \"\"\"\n\nonly-first\"\"\"", "a", "\nonly-first");
    try expectString(arena, "a = \"\"\" \nkeep-space\"\"\"", "a", " \nkeep-space");
    try expectString(arena, "a = \"\"\"one \\  \t\n  \t\n   two\"\"\"", "a", "one two");
    try expectString(arena, "a = \"\"\"one \\  \r\n   two\"\"\"", "a", "one two");
    try expectString(arena, "a = \"\"\"\\\\\n  keep\"\"\"", "a", "\\\n  keep");
    try expectString(arena, "a = \"\"\"\\ \n\"\"\"", "a", "");
    try expectString(arena, "a = \"\"\"\"\"\"", "a", "");
    try expectString(arena, "a = \"\"\"\"\"\"\"", "a", "\"");
    try expectString(arena, "a = \"\"\"\"\"\"\"\"", "a", "\"\"");
    try expectString(arena, "a = \"\"\"x\"\"\"\"", "a", "x\"");
    try expectString(arena, "a = \"\"\"x\"\"\"\"\"", "a", "x\"\"");
    try expectString(arena, "a = \"\"\"say \"\"hi\"\"\"\"\"", "a", "say \"\"hi\"\"");
    try expectString(arena, "a = \"\"\" \"\"\\\" \"\"\"", "a", " \"\"\" ");
    try expectString(arena, "a = \"\"\"\\\"\"\"\"\"\"", "a", "\"\"\"");
    try expectString(arena, "a = \"\"\"\\\\\"\"\"\"", "a", "\\\"");

    try expectString(arena, "a = '''\nraw \\n text'''", "a", "raw \\n text");
    try expectString(arena, "a = '''\r\nraw'''", "a", "raw");
    try expectString(arena, "a = '''\n\nkeep'''", "a", "\nkeep");
    try expectString(arena, "a = ''''''", "a", "");
    try expectString(arena, "a = '''''''", "a", "'");
    try expectString(arena, "a = ''''''''", "a", "''");
    try expectString(arena, "a = '''x''''", "a", "x'");
    try expectString(arena, "a = '''x'''''", "a", "x''");

    try expectAllRejected(arena, &.{
        "a = \"\"\"\"\"\"\"\"\"",
        "a = \"\"\"x\"\"\"\"\"\"",
        "a = \"\"\"a\"\"\"b\"\"\"",
        "a = \"\"\"a\"\"\"\"b\"\"\"",
        "a = '''''''''",
        "a = '''x''''''",
        "a = '''a'''b'''",
        "a = \"\"\"hi \\ # comment\nthere\"\"\"",
        "a = \"\"\"hi \\ x\nthere\"\"\"",
        "a = \"\"\"hi \\ \r there\"\"\"",
        "a = \"\"\"\rhi\"\"\"",
        "a = \"\"\"a\rb\"\"\"",
        "a = '''a\rb'''",
        "a = \"\"\"unterminated",
        "a = '''unterminated",
    });
}

test "booleans and numbers are strict" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try expectParseOk(arena, "t = true\nf = false\ni = -0\nj = +7\n");
    try std.testing.expectEqual(@as(?bool, true), v.getBool("t"));
    try std.testing.expectEqual(@as(?bool, false), v.getBool("f"));
    try std.testing.expectEqual(@as(?i64, 0), v.getInt("i"));
    try std.testing.expectEqual(@as(?i64, 7), v.getInt("j"));

    try expectAllRejected(arena, &.{
        "a = True",
        "a = False",
        "a = TRUE",
        "a = FALSE",
        "a = trUe",
        "a = falsE",
        "a = tru",
        "a = fals",
        "a = truer",
        "a = falsey",
        "a = t",
        "a = f",
        "a = 01",
        "a = -01",
        "a = 1__2",
        "a = 1_",
        "a = _1",
        "a = +",
        "a = -",
        "a = 1abc",
        "a = 9223372036854775808",
        "a = -9223372036854775809",
        "a = 0x",
        "a = 0xZZ",
        "a = 0xFFFFFFFFFFFFFFFF",
        "a = 01.5",
        "a = 1.",
        "a = .5",
        "a = 1e",
        "a = 1e+",
        "a = 1.2.3",
        "a = 1_000_",
    });
}

test "bare, empty quoted, unicode quoted, and dotted keys follow TOML" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try expectParseOk(
        arena,
        "\"\" = 0\n\"a b\" = 1\n'c.d' = 2\nx . y . z = 3\n2024-01-01 = 4\n001 = 5\n- = 6\n_ = 7\n1.2 = 8\n\"café\" = 9\n'日本語' = 10\n\"ʎǝʞ\" = 11\n",
    );
    try std.testing.expectEqual(@as(?i64, 0), v.getInt(""));
    try std.testing.expectEqual(@as(?i64, 1), v.getInt("a b"));
    try std.testing.expectEqual(@as(?i64, 2), v.getInt("c.d"));
    try std.testing.expectEqual(@as(?i64, 4), v.getInt("2024-01-01"));
    try std.testing.expectEqual(@as(?i64, 5), v.getInt("001"));
    try std.testing.expectEqual(@as(?i64, 6), v.getInt("-"));
    try std.testing.expectEqual(@as(?i64, 7), v.getInt("_"));
    try std.testing.expectEqual(@as(?i64, 9), v.getInt("café"));
    try std.testing.expectEqual(@as(?i64, 10), v.getInt("日本語"));
    try std.testing.expectEqual(@as(?i64, 11), v.getInt("ʎǝʞ"));
    const x = v.getTable("x") orelse return error.TestUnexpectedResult;
    const y = x.getTable("y") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?i64, 3), y.getInt("z"));
    const one = v.getTable("1") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?i64, 8), one.getInt("2"));

    try expectAllRejected(arena, &.{
        " = 1",
        "= 1",
        "\"\" = 1\n'' = 2",
        "\"\\u0061\" = 1\na = 2",
        "café = 1",
        "a b = 1",
        "\"\"\"a\"\"\" = 1",
        "'''a''' = 1",
        "[\"\"\"a\"\"\"]",
        "['''a''']",
        ".a = 1",
        "a. = 1",
        "a..b = 1",
        "[]",
        "[[]]",
        "[.]",
        "[..]",
        "[.a]",
        "[a.]",
        "[a..b]",
        "[!]",
        "[key#group]",
        "[name=bad]",
        "[invalid key]",
        "[ [a]]",
        "[[a] ]",
        "[[a]",
        "[a]]",
        "[a] extra",
        "[a\n]",
        "[a\n.b]",
    });
}

test "value accessors are strict" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try expectParseOk(
        arena,
        "s = \"hi\"\ni = 42\nf = 3.5\nb = true\narr = [1, 2]\n'c.d' = 9\n[tbl]\nk = \"v\"\n",
    );
    try std.testing.expectEqualStrings("hi", v.getStr("s").?);
    try std.testing.expectEqual(@as(?i64, 42), v.getInt("i"));
    try std.testing.expectEqual(@as(?f64, 3.5), v.getFloat("f"));
    try std.testing.expectEqual(@as(?bool, true), v.getBool("b"));
    try std.testing.expectEqual(@as(?i64, 9), v.getInt("c.d"));

    const tbl = v.getTable("tbl") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("v", tbl.getStr("k").?);
    const arr = v.getArray("arr") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), arr.len);

    // Mismatched types and missing keys return null.
    try std.testing.expect(v.get("missing") == null);
    try std.testing.expect(v.getStr("tbl") == null);
    try std.testing.expect(v.getInt("s") == null);
    try std.testing.expect(v.getBool("i") == null);
    try std.testing.expect(v.getTable("arr") == null);
    try std.testing.expect(v.getArray("tbl") == null);

    // Accessors on a non-table scalar return null.
    const scalar = Value{ .integer = 7 };
    try std.testing.expect(scalar.get("a") == null);
    try std.testing.expect(scalar.getStr("a") == null);
    try std.testing.expect(scalar.getInt("a") == null);
    try std.testing.expect(scalar.getBool("a") == null);
    try std.testing.expect(scalar.getTable("a") == null);
    try std.testing.expect(scalar.getArray("a") == null);
}

test "comments, whitespace, CRLF, and control characters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try expectParseOk(
        arena,
        "# comment at top\r\n" ++
            "a = 1\r\n" ++
            "\r\n" ++
            "[t]\r\n" ++
            "b = \"\"\"\r\nline1\r\nline2\"\"\"\r\n" ++
            "# trailing comment",
    );
    try std.testing.expectEqual(@as(?i64, 1), v.getInt("a"));
    const t = v.getTable("t") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("line1\nline2", t.getStr("b").?);

    try std.testing.expect((try expectParseErr(arena, "a = 1\nb = [")).len > 0);
    try std.testing.expect((try expectParseErr(arena, "a = 1\r\nb = [")).len > 0);
    try std.testing.expect((try expectParseErr(arena, "a = True")).len > 0);
    const err = try expectParseErr(arena, "a = True");
    try std.testing.expect(std.mem.startsWith(u8, err, "line 1, column 5:"));

    // Tab is legal in strings and comments; other control bytes and DEL are not.
    try expectAllRejected(arena, &.{
        "a = \"\x00\"",
        "a = \"\x07\"",
        "a = \"\x0b\"",
        "a = \"\x1f\"",
        "a = \"\x7f\"",
        "a = '\x7f'",
        "# comment \x7f\na = 1",
        "# comment \x00\na = 1",
        "a = 1\n# comment \x0b",
    });
    _ = try expectParseOk(arena, "a = \"\t\"\n# tab\tcomment\n");
    _ = try expectParseOk(arena, "a = '\t'\n");
    _ = try expectParseOk(arena, "a = '''\t'''\n");
    _ = try expectParseOk(arena, "a = \"\"\"\t\"\"\"\n");
}

test "malformed documents are rejected with descriptive errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_][]const u8{
        "a =",
        "a = ",
        "a",
        "a = # comment",
        "a = 1\nb",
        "a = 1\na = 2",
        "a = 1\na.b = 2",
        "a.b = 1\na.b.c = 2",
        "a = { x = 1 }\na.y = 2",
        "a = { x = 1 }\n[a.b]",
        "a = [",
        "a = [1, 2",
        "a = [1 2]",
        "a = [1,, 2]",
        "a = {",
        "a = { x = 1",
        "a = { x = 1 y = 2 }",
        "a = { x }",
        "a = { x = }",
        "[a]\n[a]",
        "[a.b]\n[a.b]",
        "a = 1\n[a]",
        "[[a]]\n[a]",
        "[a]\n[[a]]",
        "a = { b = 1 }\n[a.b]",
        "[a]\nb = { c = 1 }\n[a.b.d]",
        "[a",
        "[a.]",
        "[[a]",
        "a = 1 b = 2",
        "a = 1\na = [1]",
        "x = \"unterminated\n",
        "x = [1] garbage",
        "x = 1\r",
    };
    for (cases) |case| {
        const err = try expectParseErr(arena, case);
        try std.testing.expect(err.len > 0);
    }
}
