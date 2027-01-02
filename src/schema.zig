//! JSON-Schema subset validator for sub-agent `output_schema` and the
//! session-local `structured_output` tool. Supports the part of draft-07 that
//! sub-agent schemas need: root objects, type, properties, required,
//! additionalProperties, enum, const, items, numeric/string/array bounds, and
//! nested objects/arrays. Unsupported keywords fail clearly at validation
//! time instead of being silently ignored.

const std = @import("std");

pub const Validation = union(enum) {
    ok,
    /// The value does not match the schema. Allocated in the caller's allocator.
    invalid: []const u8,
    /// The schema itself is malformed or uses an unsupported keyword.
    schema: []const u8,
};

const Path = struct {
    buf: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator) Path {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *Path) void {
        self.buf.deinit(self.allocator);
    }

    fn pushKey(self: *Path, key: []const u8) !void {
        if (self.buf.items.len == 0) try self.buf.appendSlice(self.allocator, "$");
        try self.buf.append(self.allocator, '.');
        try self.buf.appendSlice(self.allocator, key);
    }

    fn pushIndex(self: *Path, index: usize) !void {
        if (self.buf.items.len == 0) try self.buf.appendSlice(self.allocator, "$");
        try self.buf.print(self.allocator, "[{d}]", .{index});
    }

    fn popKey(self: *Path, old_len: usize) void {
        self.buf.items.len = old_len;
    }

    fn text(self: *const Path) []const u8 {
        return if (self.buf.items.len == 0) "$" else self.buf.items;
    }
};

fn fail(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) Validation {
    const message = std.fmt.allocPrint(allocator, fmt, args) catch return .{ .schema = "out of memory" };
    return .{ .invalid = message };
}

fn schemaFail(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) Validation {
    const message = std.fmt.allocPrint(allocator, fmt, args) catch return .{ .schema = "out of memory" };
    return .{ .schema = message };
}

fn typeName(value: std.json.Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "boolean",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

/// Format a JSON number as f64 for validation messages. Comparisons must use
/// `compareNumbers` instead so large integers are not rounded.
fn jsonNumber(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

const Number = union(enum) {
    int: i64,
    float: f64,
    big_int: []const u8,
};

fn toNumber(value: std.json.Value) ?Number {
    return switch (value) {
        .integer => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .number_string => |s| blk: {
            if (std.mem.indexOfAny(u8, s, ".eE") == null) {
                if (std.fmt.parseInt(i64, s, 10)) |i| break :blk .{ .int = i } else |_| {}
                break :blk .{ .big_int = s };
            }
            const f = std.fmt.parseFloat(f64, s) catch break :blk null;
            if (std.math.isNan(f)) break :blk null;
            break :blk .{ .float = f };
        },
        else => null,
    };
}

const DecimalParts = struct { negative: bool, digits: []const u8 };

fn splitDecimalInteger(s: []const u8) DecimalParts {
    var digits = s;
    var negative = false;
    if (digits.len > 0 and digits[0] == '-') {
        negative = true;
        digits = digits[1..];
    }
    while (digits.len > 0 and digits[0] == '0') digits = digits[1..];
    if (digits.len == 0) negative = false;
    return .{ .negative = negative, .digits = digits };
}

fn compareDecimalParts(a: DecimalParts, b: DecimalParts) std.math.Order {
    if (a.negative != b.negative) return if (a.negative) .lt else .gt;
    const cmp = if (a.digits.len != b.digits.len)
        (if (a.digits.len < b.digits.len) std.math.Order.lt else std.math.Order.gt)
    else
        std.mem.order(u8, a.digits, b.digits);
    if (cmp == .eq) return .eq;
    if (a.negative) return if (cmp == .lt) .gt else .lt;
    return cmp;
}

fn compareBigToInt(big: []const u8, i: i64) std.math.Order {
    var buf: [24]u8 = undefined;
    const formatted = std.fmt.bufPrint(&buf, "{d}", .{i}) catch return .eq;
    return compareDecimalParts(splitDecimalInteger(big), splitDecimalInteger(formatted));
}

fn compareBigToFloat(big: []const u8, f: f64) ?std.math.Order {
    if (std.math.isNan(f)) return null;
    const parsed = std.fmt.parseFloat(f64, big) catch {
        return if (splitDecimalInteger(big).negative) .lt else .gt;
    };
    return std.math.order(parsed, f);
}

fn compareIntFloat(i: i64, f: f64) ?std.math.Order {
    if (std.math.isNan(f)) return null;
    if (f == std.math.inf(f64)) return .lt;
    if (f == -std.math.inf(f64)) return .gt;
    const two_63: f64 = 9223372036854775808.0;
    if (f >= two_63) return .lt;
    if (f < -two_63) return .gt;
    const truncated = @trunc(f);
    const fi: i64 = @intFromFloat(truncated);
    if (i < fi) return .lt;
    if (i > fi) return .gt;
    const frac = f - truncated;
    if (frac > 0) return .lt;
    if (frac < 0) return .gt;
    return .eq;
}

/// Compare two JSON numbers exactly, returning null when either is not a
/// number or is NaN (bounds checks skip those as before).
fn compareNumbers(a: std.json.Value, b: std.json.Value) ?std.math.Order {
    const na = toNumber(a) orelse return null;
    const nb = toNumber(b) orelse return null;
    switch (na) {
        .int => |ia| switch (nb) {
            .int => |ib| return std.math.order(ia, ib),
            .float => |fb| return compareIntFloat(ia, fb),
            .big_int => |sb| return ordinalReverse(compareBigToInt(sb, ia)),
        },
        .float => |fa| switch (nb) {
            .int => |ib| return if (compareIntFloat(ib, fa)) |ord| ordinalReverse(ord) else null,
            .float => |fb| {
                if (std.math.isNan(fa) or std.math.isNan(fb)) return null;
                return std.math.order(fa, fb);
            },
            .big_int => |sb| return if (compareBigToFloat(sb, fa)) |ord| ordinalReverse(ord) else null,
        },
        .big_int => |sa| switch (nb) {
            .int => |ib| return compareBigToInt(sa, ib),
            .float => |fb| return compareBigToFloat(sa, fb),
            .big_int => |sb| return compareDecimalParts(splitDecimalInteger(sa), splitDecimalInteger(sb)),
        },
    }
}

fn ordinalReverse(ord: std.math.Order) std.math.Order {
    return switch (ord) {
        .lt => .gt,
        .eq => .eq,
        .gt => .lt,
    };
}

fn isIntegerValue(value: std.json.Value) bool {
    return switch (value) {
        .integer => true,
        .float => |f| std.math.isFinite(f) and f == @trunc(f),
        .number_string => |s| blk: {
            if (std.fmt.parseInt(i64, s, 10)) |_| break :blk true else |_| {}
            const f = std.fmt.parseFloat(f64, s) catch break :blk false;
            break :blk std.math.isFinite(f) and f == @trunc(f);
        },
        else => false,
    };
}

fn utf8Len(text: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const step = if (i + n <= text.len) n else 1;
        i += @max(step, 1);
        count += 1;
    }
    return count;
}

fn deepEqual(a: std.json.Value, b: std.json.Value) bool {
    if (@as(std.meta.Tag(std.json.Value), a) != @as(std.meta.Tag(std.json.Value), b)) {
        if (compareNumbers(a, b)) |ord| return ord == .eq;
        return false;
    }
    return switch (a) {
        .null => true,
        .bool => |x| x == b.bool,
        .integer => |x| switch (b) {
            .integer => |y| x == y,
            .float => |y| @as(f64, @floatFromInt(x)) == y,
            else => false,
        },
        .float => |x| switch (b) {
            .float => |y| x == y,
            .integer => |y| x == @as(f64, @floatFromInt(y)),
            else => false,
        },
        .number_string => |s| if (b == .number_string) std.mem.eql(u8, s, b.number_string) else false,
        .string => |x| std.mem.eql(u8, x, b.string),
        .array => |x| blk: {
            if (x.items.len != b.array.items.len) break :blk false;
            for (x.items, b.array.items) |xitem, bitem| {
                if (!deepEqual(xitem, bitem)) break :blk false;
            }
            break :blk true;
        },
        .object => |x| blk: {
            if (x.count() != b.object.count()) break :blk false;
            var it = x.iterator();
            while (it.next()) |entry| {
                const ov = b.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!deepEqual(entry.value_ptr.*, ov)) break :blk false;
            }
            break :blk true;
        },
    };
}

const Known = struct {
    fn compileCheck(allocator: std.mem.Allocator, schema: std.json.Value, path: *Path) ?Validation {
        if (schema != .object) {
            return schemaFail(allocator, "invalid output_schema at {s}: schema must be a JSON object", .{path.text()});
        }
        const obj = schema.object;
        const checked = [_][]const u8{
            "type",      "properties",       "required",         "additionalProperties",
            "enum",      "const",            "items",            "minimum",
            "maximum",   "exclusiveMinimum", "exclusiveMaximum", "minLength",
            "maxLength", "minItems",         "maxItems",         "uniqueItems",
            "title",     "description",      "default",          "examples",
            "$schema",   "$id",              "format",
        };
        var it = obj.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            var known = false;
            for (checked) |candidate| {
                if (std.mem.eql(u8, key, candidate)) {
                    known = true;
                    break;
                }
            }
            if (!known) {
                return schemaFail(allocator, "invalid output_schema at {s}: unsupported keyword '{s}'", .{ path.text(), key });
            }
            const value = entry.value_ptr.*;
            if (std.mem.eql(u8, key, "type")) {
                if (value == .string) {
                    if (!validTypeName(value.string)) {
                        return schemaFail(allocator, "invalid output_schema at {s}.type: unknown type '{s}'", .{ path.text(), value.string });
                    }
                } else if (value == .array) {
                    if (value.array.items.len == 0) {
                        return schemaFail(allocator, "invalid output_schema at {s}.type: type array must not be empty", .{path.text()});
                    }
                    for (value.array.items) |item| {
                        if (item != .string or !validTypeName(item.string)) {
                            return schemaFail(allocator, "invalid output_schema at {s}.type: type array must contain known type names", .{path.text()});
                        }
                    }
                } else {
                    return schemaFail(allocator, "invalid output_schema at {s}.type: type must be a string or array of strings", .{path.text()});
                }
            } else if (std.mem.eql(u8, key, "properties")) {
                if (value != .object) {
                    return schemaFail(allocator, "invalid output_schema at {s}.properties: properties must be an object", .{path.text()});
                }
                var pit = value.object.iterator();
                while (pit.next()) |prop| {
                    const old_len = path.buf.items.len;
                    path.pushKey(prop.key_ptr.*) catch return .{ .schema = "out of memory" };
                    if (compileCheck(allocator, prop.value_ptr.*, path)) |res| return res;
                    path.popKey(old_len);
                }
            } else if (std.mem.eql(u8, key, "required")) {
                if (value != .array) {
                    return schemaFail(allocator, "invalid output_schema at {s}.required: required must be an array of strings", .{path.text()});
                }
                for (value.array.items) |item| {
                    if (item != .string) {
                        return schemaFail(allocator, "invalid output_schema at {s}.required: required must contain only strings", .{path.text()});
                    }
                }
            } else if (std.mem.eql(u8, key, "additionalProperties")) {
                switch (value) {
                    .bool => {},
                    .object => {
                        const old_len = path.buf.items.len;
                        path.pushKey("additionalProperties") catch return .{ .schema = "out of memory" };
                        if (compileCheck(allocator, value, path)) |res| return res;
                        path.popKey(old_len);
                    },
                    else => return schemaFail(allocator, "invalid output_schema at {s}.additionalProperties: expected boolean or schema object", .{path.text()}),
                }
            } else if (std.mem.eql(u8, key, "enum")) {
                if (value != .array or value.array.items.len == 0) {
                    return schemaFail(allocator, "invalid output_schema at {s}.enum: enum must be a non-empty array", .{path.text()});
                }
            } else if (std.mem.eql(u8, key, "items")) {
                if (value != .object) {
                    return schemaFail(allocator, "invalid output_schema at {s}.items: items must be a schema object", .{path.text()});
                }
                const old_len = path.buf.items.len;
                path.pushKey("items") catch return .{ .schema = "out of memory" };
                if (compileCheck(allocator, value, path)) |res| return res;
                path.popKey(old_len);
            } else if (std.mem.eql(u8, key, "minimum") or std.mem.eql(u8, key, "maximum") or
                std.mem.eql(u8, key, "exclusiveMinimum") or std.mem.eql(u8, key, "exclusiveMaximum"))
            {
                if (toNumber(value) == null) {
                    return schemaFail(allocator, "invalid output_schema at {s}.{s}: expected a number", .{ path.text(), key });
                }
            } else if (std.mem.eql(u8, key, "minLength") or std.mem.eql(u8, key, "maxLength") or
                std.mem.eql(u8, key, "minItems") or std.mem.eql(u8, key, "maxItems"))
            {
                if (value != .integer or value.integer < 0) {
                    return schemaFail(allocator, "invalid output_schema at {s}.{s}: expected a non-negative integer", .{ path.text(), key });
                }
            } else if (std.mem.eql(u8, key, "uniqueItems")) {
                if (value != .bool) {
                    return schemaFail(allocator, "invalid output_schema at {s}.uniqueItems: expected a boolean", .{path.text()});
                }
            }
        }
        return null;
    }

    fn validTypeName(name: []const u8) bool {
        const allowed = [_][]const u8{ "object", "array", "string", "number", "integer", "boolean", "null" };
        for (allowed) |candidate| {
            if (std.mem.eql(u8, name, candidate)) return true;
        }
        return false;
    }
};

fn typeMatches(schema_type: []const u8, value: std.json.Value) bool {
    if (std.mem.eql(u8, schema_type, "integer")) return isIntegerValue(value);
    if (std.mem.eql(u8, schema_type, "number")) return toNumber(value) != null;
    if (std.mem.eql(u8, schema_type, "object")) return value == .object;
    if (std.mem.eql(u8, schema_type, "array")) return value == .array;
    if (std.mem.eql(u8, schema_type, "string")) return value == .string;
    if (std.mem.eql(u8, schema_type, "boolean")) return value == .bool;
    if (std.mem.eql(u8, schema_type, "null")) return value == .null;
    return false;
}

fn validateAt(
    allocator: std.mem.Allocator,
    schema: std.json.Value,
    value: std.json.Value,
    path: *Path,
) Validation {
    if (schema != .object) return .{ .schema = "schema must be an object" };
    const obj = schema.object;

    if (obj.get("type")) |type_val| {
        if (type_val == .string) {
            if (!typeMatches(type_val.string, value)) {
                return fail(allocator, "{s}: expected {s}, got {s}", .{ path.text(), type_val.string, typeName(value) });
            }
        } else if (type_val == .array) {
            var matched = false;
            for (type_val.array.items) |item| {
                if (item == .string and typeMatches(item.string, value)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) return fail(allocator, "{s}: value does not match any allowed type", .{path.text()});
        }
    }

    if (obj.get("const")) |const_val| {
        if (!deepEqual(value, const_val)) {
            return fail(allocator, "{s}: value does not match const", .{path.text()});
        }
    }
    if (obj.get("enum")) |enum_val| {
        if (enum_val == .array) {
            var matched = false;
            for (enum_val.array.items) |item| {
                if (deepEqual(value, item)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) return fail(allocator, "{s}: value is not one of the allowed enum values", .{path.text()});
        }
    }

    if (obj.get("minimum")) |limit_val| {
        if (compareNumbers(value, limit_val)) |ord| {
            if (ord == .lt) return fail(allocator, "{s}: value must be >= {d}", .{ path.text(), jsonNumber(limit_val) orelse 0 });
        }
    }
    if (obj.get("maximum")) |limit_val| {
        if (compareNumbers(value, limit_val)) |ord| {
            if (ord == .gt) return fail(allocator, "{s}: value must be <= {d}", .{ path.text(), jsonNumber(limit_val) orelse 0 });
        }
    }
    if (obj.get("exclusiveMinimum")) |limit_val| {
        if (compareNumbers(value, limit_val)) |ord| {
            if (ord != .gt) return fail(allocator, "{s}: value must be > {d}", .{ path.text(), jsonNumber(limit_val) orelse 0 });
        }
    }
    if (obj.get("exclusiveMaximum")) |limit_val| {
        if (compareNumbers(value, limit_val)) |ord| {
            if (ord != .lt) return fail(allocator, "{s}: value must be < {d}", .{ path.text(), jsonNumber(limit_val) orelse 0 });
        }
    }

    switch (value) {
        .string => |text| {
            const n = utf8Len(text);
            if (obj.get("minLength")) |v| {
                if (v == .integer and n < @as(usize, @intCast(v.integer))) {
                    return fail(allocator, "{s}: string is shorter than minLength {d}", .{ path.text(), v.integer });
                }
            }
            if (obj.get("maxLength")) |v| {
                if (v == .integer and n > @as(usize, @intCast(v.integer))) {
                    return fail(allocator, "{s}: string is longer than maxLength {d}", .{ path.text(), v.integer });
                }
            }
        },
        .array => |arr| {
            if (obj.get("minItems")) |v| {
                if (v == .integer and arr.items.len < @as(usize, @intCast(v.integer))) {
                    return fail(allocator, "{s}: array has fewer than minItems {d}", .{ path.text(), v.integer });
                }
            }
            if (obj.get("maxItems")) |v| {
                if (v == .integer and arr.items.len > @as(usize, @intCast(v.integer))) {
                    return fail(allocator, "{s}: array has more than maxItems {d}", .{ path.text(), v.integer });
                }
            }
            if (obj.get("uniqueItems")) |v| {
                if (v == .bool and v.bool) {
                    for (arr.items, 0..) |item, i| {
                        for (arr.items[i + 1 ..]) |other| {
                            if (deepEqual(item, other)) {
                                return fail(allocator, "{s}[{d}]: array items must be unique", .{ path.text(), i });
                            }
                        }
                    }
                }
            }
            if (obj.get("items")) |item_schema| {
                for (arr.items, 0..) |item, i| {
                    const old_len = path.buf.items.len;
                    path.pushIndex(i) catch return .{ .schema = "out of memory" };
                    const res = validateAt(allocator, item_schema, item, path);
                    path.popKey(old_len);
                    if (res != .ok) return res;
                }
            }
        },
        .object => |map| {
            if (obj.get("required")) |req_val| {
                if (req_val == .array) {
                    for (req_val.array.items) |item| {
                        if (item == .string and map.get(item.string) == null) {
                            return fail(allocator, "{s}: missing required property '{s}'", .{ path.text(), item.string });
                        }
                    }
                }
            }
            const props: ?std.json.ObjectMap = if (obj.get("properties")) |p| (if (p == .object) p.object else null) else null;
            var it = map.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                const val = entry.value_ptr.*;
                const old_len = path.buf.items.len;
                path.pushKey(key) catch return .{ .schema = "out of memory" };
                defer path.popKey(old_len);
                if (props) |p| {
                    if (p.get(key)) |prop_schema| {
                        const res = validateAt(allocator, prop_schema, val, path);
                        if (res != .ok) return res;
                        continue;
                    }
                }
                if (obj.get("additionalProperties")) |add| {
                    switch (add) {
                        .bool => |allowed| {
                            if (!allowed) {
                                return fail(allocator, "{s}: additional property '{s}' is not allowed", .{ path.text(), key });
                            }
                        },
                        .object => {
                            const res = validateAt(allocator, add, val, path);
                            if (res != .ok) return res;
                        },
                        else => {},
                    }
                }
            }
        },
        else => {},
    }
    return .ok;
}

/// Validate `value` against `schema`, compiling/checking the schema first.
/// Returned error messages are allocated in `allocator`.
pub fn validate(
    allocator: std.mem.Allocator,
    schema: std.json.Value,
    value: std.json.Value,
) Validation {
    var path = Path.init(allocator);
    defer path.deinit();
    if (Known.compileCheck(allocator, schema, &path)) |res| return res;
    return validateAt(allocator, schema, value, &path);
}

/// Parse a JSON schema and check it is valid for the supported subset.
pub fn compile(allocator: std.mem.Allocator, schema_json: []const u8) Validation {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, schema_json, .{}) catch |err| {
        return .{ .schema = std.fmt.allocPrint(allocator, "invalid output_schema JSON: {s}", .{@errorName(err)}) catch "invalid output_schema JSON" };
    };
    defer parsed.deinit();
    // Copy out of the parser's arena so the result stays alive.
    var path = Path.init(allocator);
    defer path.deinit();
    if (Known.compileCheck(allocator, parsed.value, &path)) |res| return res;
    return .ok;
}

pub fn parseAndValidate(
    allocator: std.mem.Allocator,
    schema_json: []const u8,
    value: std.json.Value,
) Validation {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, schema_json, .{}) catch |err| {
        return .{ .schema = std.fmt.allocPrint(allocator, "invalid output_schema JSON: {s}", .{@errorName(err)}) catch "invalid output_schema JSON" };
    };
    defer parsed.deinit();
    return validate(allocator, parsed.value, value);
}

fn parseValue(allocator: std.mem.Allocator, json_text: []const u8) std.json.Value {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_text, .{}) catch |err| {
        std.debug.panic("test json parse failed: {s}", .{@errorName(err)});
    };
    return parsed.value;
}

test "schema validates object properties required and additionalProperties" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const schema = parseValue(a,
        \\{"type":"object","properties":{"summary":{"type":"string"},"count":{"type":"integer","minimum":1}},"required":["summary"],"additionalProperties":false}
    );
    try std.testing.expect(validate(a, schema, parseValue(a, "{\"summary\":\"ok\",\"count\":2}")) == .ok);
    const missing = validate(a, schema, parseValue(a, "{\"count\":2}"));
    try std.testing.expect(missing == .invalid);
    try std.testing.expect(std.mem.indexOf(u8, missing.invalid, "missing required property 'summary'") != null);
    const extra = validate(a, schema, parseValue(a, "{\"summary\":\"ok\",\"extra\":1}"));
    try std.testing.expect(extra == .invalid);
    try std.testing.expect(std.mem.indexOf(u8, extra.invalid, "additional property 'extra'") != null);
    const low = validate(a, schema, parseValue(a, "{\"summary\":\"ok\",\"count\":0}"));
    try std.testing.expect(low == .invalid);
}

test "schema validates arrays enums consts and bounds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const schema = parseValue(a,
        \\{"type":"object","properties":{"items":{"type":"array","minItems":1,"maxItems":2,"items":{"type":"string","enum":["a","b"]}},"kind":{"const":"report"},"n":{"type":"number","exclusiveMinimum":0,"maximum":10}},"required":["items","kind"]}
    );
    try std.testing.expect(validate(a, schema, parseValue(a, "{\"items\":[\"a\",\"b\"],\"kind\":\"report\",\"n\":5}")) == .ok);
    const bad_item = validate(a, schema, parseValue(a, "{\"items\":[\"a\",\"c\"],\"kind\":\"report\"}"));
    try std.testing.expect(bad_item == .invalid);
    const too_many = validate(a, schema, parseValue(a, "{\"items\":[\"a\",\"b\",\"a\"],\"kind\":\"report\"}"));
    try std.testing.expect(too_many == .invalid);
    const bad_const = validate(a, schema, parseValue(a, "{\"items\":[\"a\"],\"kind\":\"other\"}"));
    try std.testing.expect(bad_const == .invalid);
    const bad_num = validate(a, schema, parseValue(a, "{\"items\":[\"a\"],\"kind\":\"report\",\"n\":0}"));
    try std.testing.expect(bad_num == .invalid);
}

test "schema reports malformed schemas clearly" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ok = compile(a, "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"string\"}}}");
    try std.testing.expect(ok == .ok);
    const unknown = compile(a, "{\"type\":\"object\",\"pattern\":\"x\"}");
    try std.testing.expect(unknown == .schema);
    try std.testing.expect(std.mem.indexOf(u8, unknown.schema, "unsupported keyword 'pattern'") != null);
    const bad_type = compile(a, "{\"type\":\"nope\"}");
    try std.testing.expect(bad_type == .schema);
    const bad_props = compile(a, "{\"type\":\"object\",\"properties\":[]}");
    try std.testing.expect(bad_props == .schema);
    const bad_json = compile(a, "{");
    try std.testing.expect(bad_json == .schema);
    const bad_items = compile(a, "{\"type\":\"array\",\"items\":[]}");
    try std.testing.expect(bad_items == .schema);
}

test "schema numeric bounds compare without f64 rounding" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const max_big = parseValue(a, "{\"type\":\"integer\",\"maximum\":9007199254740992}");
    const over = validate(a, max_big, parseValue(a, "9007199254740993"));
    try std.testing.expect(over == .invalid);
    try std.testing.expect(validate(a, max_big, parseValue(a, "9007199254740992")) == .ok);

    const min_big = parseValue(a, "{\"minimum\":9007199254740992}");
    try std.testing.expect(validate(a, min_big, parseValue(a, "9007199254740991")) == .invalid);
    try std.testing.expect(validate(a, min_big, parseValue(a, "9007199254740993")) == .ok);

    const mixed = parseValue(a, "{\"maximum\":1.5,\"exclusiveMinimum\":1}");
    try std.testing.expect(validate(a, mixed, parseValue(a, "1.5")) == .ok);
    try std.testing.expect(validate(a, mixed, parseValue(a, "2")) == .invalid);
    try std.testing.expect(validate(a, mixed, parseValue(a, "1")) == .invalid);
    try std.testing.expect(validate(a, mixed, parseValue(a, "1.25")) == .ok);

    const max_i64 = parseValue(a, "{\"maximum\":9223372036854775807}");
    try std.testing.expect(validate(a, max_i64, parseValue(a, "9223372036854775807")) == .ok);
    try std.testing.expect(validate(a, max_i64, parseValue(a, "9223372036854775808")) == .invalid);
    const min_i64 = parseValue(a, "{\"minimum\":-9223372036854775808}");
    try std.testing.expect(validate(a, min_i64, parseValue(a, "-9223372036854775808")) == .ok);
    try std.testing.expect(validate(a, min_i64, parseValue(a, "-9223372036854775809")) == .invalid);
    try std.testing.expect(validate(a, min_i64, parseValue(a, "-9223372036854775808.0")) == .ok);
}
