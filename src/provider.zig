//! OpenAI-compatible streaming provider client.
//!
//! Ported from the Blood `haha.provider` module: request serialization,
//! SSE chunk parsing, tool-call assembly, usage accounting, and error
//! classification. All returned strings are allocated from the caller's
//! allocator (callers normally use an arena).

const std = @import("std");
const config = @import("config.zig");
const http_client = @import("http_client.zig");
const test_support = @import("test_support.zig");

// ---------------------------------------------------------------------------
// Public types
// ---------------------------------------------------------------------------

pub const Message = struct {
    role: []const u8,
    content: []const u8,
    tool_calls: []const ToolCall = &.{},
    tool_call_id: ?[]const u8 = null,

    pub fn clone(self: Message, allocator: std.mem.Allocator) !Message {
        const role = try allocator.dupe(u8, self.role);
        const content = try allocator.dupe(u8, self.content);
        var tool_calls: []const ToolCall = &.{};
        if (self.tool_calls.len > 0) {
            const list = try allocator.alloc(ToolCall, self.tool_calls.len);
            for (self.tool_calls, 0..) |tc, i| {
                list[i] = try tc.clone(allocator);
            }
            tool_calls = list;
        }
        var tool_call_id: ?[]const u8 = null;
        if (self.tool_call_id) |id| {
            tool_call_id = try allocator.dupe(u8, id);
        }
        return .{
            .role = role,
            .content = content,
            .tool_calls = tool_calls,
            .tool_call_id = tool_call_id,
        };
    }
};

pub const ToolCall = struct {
    id: []const u8,
    kind: []const u8,
    function: ToolFunctionCall,

    pub fn clone(self: ToolCall, allocator: std.mem.Allocator) !ToolCall {
        return .{
            .id = try allocator.dupe(u8, self.id),
            .kind = try allocator.dupe(u8, self.kind),
            .function = .{
                .name = try allocator.dupe(u8, self.function.name),
                .arguments = try allocator.dupe(u8, self.function.arguments),
            },
        };
    }
};

pub const ToolFunctionCall = struct {
    name: []const u8,
    arguments: []const u8,
};

pub const ToolDef = struct {
    kind: []const u8,
    function: ToolFunctionDef,
};

pub const ToolFunctionDef = struct {
    name: []const u8,
    description: []const u8,
    parameters: ToolParameters,
};

pub const ToolParameters = struct {
    kind: []const u8,
    properties: ToolProperties,
    required: []const []const u8,
};

pub const ToolProperties = struct {
    command: ToolProperty,
};

pub const ToolProperty = struct {
    kind: []const u8,
    description: []const u8,
};

pub const StreamDelta = enum { Content, Reasoning };

pub const Usage = struct {
    input: u64,
    output: u64,
    cache_read: u64,
};

pub const Reply = struct {
    text: []const u8,
    usage: ?Usage,
    tool_calls: []const ToolCall,
};

pub const Error = union(enum) {
    Request: struct { message: []const u8 },
    Status: struct { status: u16, body: []const u8 },
    Malformed: struct { message: []const u8 },
    NoContent,
};

pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: Error,
    };
}

pub const PartCallback = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, kind: StreamDelta, text: []const u8) bool,
};

pub const TextCallback = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, text: []const u8) bool,
};

pub const STREAM_STOPPED_MESSAGE: []const u8 = "streaming response consumer stopped";

const READ_CHUNK_BYTES: usize = 16_384;
const ERROR_BODY_LIMIT: usize = 4096;
const MAX_STREAM_TOOL_CALLS: u64 = 32;

// ---------------------------------------------------------------------------
// Descriptions
// ---------------------------------------------------------------------------

pub fn describeUsage(allocator: std.mem.Allocator, u: Usage) ![]u8 {
    const total: u64 = u.input + u.output + u.cache_read;
    return std.fmt.allocPrint(
        allocator,
        "input: {d}, output: {d}, cache read: {d}, total: {d}",
        .{ u.input, u.output, u.cache_read, total },
    );
}

pub fn describe(allocator: std.mem.Allocator, err: Error) ![]u8 {
    return switch (err) {
        .Request => |r| std.fmt.allocPrint(allocator, "request failed: {s}", .{r.message}),
        .Status => |s| std.fmt.allocPrint(
            allocator,
            "provider returned HTTP {d}: {s}",
            .{ s.status, s.body },
        ),
        .Malformed => |m| std.fmt.allocPrint(
            allocator,
            "malformed provider response: {s}",
            .{m.message},
        ),
        .NoContent => allocator.dupe(u8, "provider returned no content"),
    };
}

fn toLowerAscii(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + ('a' - 'A') else c;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len) : (j += 1) {
            if (toLowerAscii(haystack[i + j]) != toLowerAscii(needle[j])) break;
        } else return true;
    }
    return false;
}

pub fn isContextOverflow(err: Error) bool {
    const status_body = switch (err) {
        .Status => |s| s,
        else => return false,
    };
    if (status_body.status != 400 and status_body.status != 413) return false;
    const phrases = [_][]const u8{
        "context length",
        "context_length",
        "maximum context",
        "too many tokens",
        "prompt is too long",
        "input is too long",
        "reduce the length",
    };
    for (phrases) |phrase| {
        if (containsIgnoreCase(status_body.body, phrase)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// JSON serialization (manual, to preserve exact field order/omission)
// ---------------------------------------------------------------------------

fn appendJsonString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    const hex = "0123456789abcdef";
    try out.append(allocator, '"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const esc: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            0x08 => "\\b",
            0x0c => "\\f",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => null,
        };
        if (esc) |e| {
            try out.appendSlice(allocator, s[start..i]);
            try out.appendSlice(allocator, e);
            start = i + 1;
        } else if (c < 0x20) {
            try out.appendSlice(allocator, s[start..i]);
            try out.appendSlice(allocator, "\\u00");
            try out.append(allocator, hex[c >> 4]);
            try out.append(allocator, hex[c & 0x0f]);
            start = i + 1;
        }
    }
    try out.appendSlice(allocator, s[start..]);
    try out.append(allocator, '"');
}

fn appendToolCall(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tc: ToolCall) !void {
    try out.appendSlice(allocator, "{\"id\":");
    try appendJsonString(out, allocator, tc.id);
    try out.appendSlice(allocator, ",\"type\":");
    try appendJsonString(out, allocator, tc.kind);
    try out.appendSlice(allocator, ",\"function\":{\"name\":");
    try appendJsonString(out, allocator, tc.function.name);
    try out.appendSlice(allocator, ",\"arguments\":");
    try appendJsonString(out, allocator, tc.function.arguments);
    try out.appendSlice(allocator, "}}");
}

fn appendMessage(out: *std.ArrayList(u8), allocator: std.mem.Allocator, m: Message) !void {
    try out.appendSlice(allocator, "{\"role\":");
    try appendJsonString(out, allocator, m.role);
    try out.appendSlice(allocator, ",\"content\":");
    try appendJsonString(out, allocator, m.content);
    if (m.tool_calls.len > 0) {
        try out.appendSlice(allocator, ",\"tool_calls\":[");
        for (m.tool_calls, 0..) |tc, i| {
            if (i > 0) try out.append(allocator, ',');
            try appendToolCall(out, allocator, tc);
        }
        try out.append(allocator, ']');
    }
    if (m.tool_call_id) |id| {
        try out.appendSlice(allocator, ",\"tool_call_id\":");
        try appendJsonString(out, allocator, id);
    }
    try out.append(allocator, '}');
}

fn appendToolDef(out: *std.ArrayList(u8), allocator: std.mem.Allocator, def: ToolDef) !void {
    try out.appendSlice(allocator, "{\"type\":");
    try appendJsonString(out, allocator, def.kind);
    try out.appendSlice(allocator, ",\"function\":{\"name\":");
    try appendJsonString(out, allocator, def.function.name);
    try out.appendSlice(allocator, ",\"description\":");
    try appendJsonString(out, allocator, def.function.description);
    try out.appendSlice(allocator, ",\"parameters\":{\"type\":");
    try appendJsonString(out, allocator, def.function.parameters.kind);
    try out.appendSlice(allocator, ",\"properties\":{\"command\":{\"type\":");
    try appendJsonString(out, allocator, def.function.parameters.properties.command.kind);
    try out.appendSlice(allocator, ",\"description\":");
    try appendJsonString(out, allocator, def.function.parameters.properties.command.description);
    try out.appendSlice(allocator, "}},\"required\":[");
    for (def.function.parameters.required, 0..) |req, i| {
        if (i > 0) try out.append(allocator, ',');
        try appendJsonString(out, allocator, req);
    }
    try out.appendSlice(allocator, "]}}}");
}

pub fn encodeToolDef(allocator: std.mem.Allocator, def: ToolDef) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendToolDef(&out, allocator, def);
    return out.toOwnedSlice(allocator);
}

fn buildPayload(
    allocator: std.mem.Allocator,
    cfg: config.ResolvedConfig,
    messages: []const Message,
    tools: []const ToolDef,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, "{\"model\":");
    try appendJsonString(&out, allocator, cfg.model_id);
    try out.appendSlice(allocator, ",\"messages\":[");
    for (messages, 0..) |m, i| {
        if (i > 0) try out.append(allocator, ',');
        try appendMessage(&out, allocator, m);
    }
    try out.appendSlice(allocator, "],\"stream\":true,\"stream_options\":{\"include_usage\":true}");
    if (tools.len > 0) {
        try out.appendSlice(allocator, ",\"tools\":[");
        for (tools, 0..) |def, i| {
            if (i > 0) try out.append(allocator, ',');
            try appendToolDef(&out, allocator, def);
        }
        try out.append(allocator, ']');
    }
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// SSE chunk parsing
// ---------------------------------------------------------------------------

const ToolCallDelta = struct {
    index: u64 = 0,
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
};

const StreamChunk = struct {
    content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    tool_calls: []const ToolCallDelta = &.{},
    usage: ?Usage = null,
};

const ParseChunkError = error{ Malformed, OutOfMemory };

fn objectField(v: std.json.Value, name: []const u8) ?std.json.Value {
    return switch (v) {
        .object => |obj| {
            const f = obj.get(name) orelse return null;
            if (f == .null) return null;
            return f;
        },
        else => null,
    };
}

fn optString(v: std.json.Value, name: []const u8) ParseChunkError!?[]const u8 {
    const f = objectField(v, name) orelse return null;
    return switch (f) {
        .string => |s| s,
        else => error.Malformed,
    };
}

fn u64Value(v: std.json.Value) ParseChunkError!u64 {
    return switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else error.Malformed,
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch error.Malformed,
        else => error.Malformed,
    };
}

fn optU64(v: std.json.Value, name: []const u8) ParseChunkError!?u64 {
    const f = objectField(v, name) orelse return null;
    return try u64Value(f);
}

fn parseChunk(allocator: std.mem.Allocator, data: []const u8) ParseChunkError!StreamChunk {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, data, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Malformed,
    };
    if (parsed != .object) return error.Malformed;

    var chunk = StreamChunk{};

    if (objectField(parsed, "choices")) |choices_val| {
        const arr = switch (choices_val) {
            .array => |a| a,
            else => return error.Malformed,
        };
        if (arr.items.len > 0) {
            const first = arr.items[0];
            if (first != .null) {
                if (first != .object) return error.Malformed;
                if (objectField(first, "delta")) |delta| {
                    if (delta != .object) return error.Malformed;

                    chunk.content = try optString(delta, "content");

                    const rc = try optString(delta, "reasoning_content");
                    if (rc) |text| {
                        if (text.len > 0) chunk.reasoning = text;
                    }
                    if (chunk.reasoning == null) {
                        const alt = try optString(delta, "reasoning");
                        if (alt) |text| {
                            if (text.len > 0) chunk.reasoning = text;
                        }
                    }

                    if (objectField(delta, "tool_calls")) |tc_val| {
                        const tc_arr = switch (tc_val) {
                            .array => |a| a,
                            else => return error.Malformed,
                        };
                        var list: std.ArrayList(ToolCallDelta) = .empty;
                        for (tc_arr.items) |elem| {
                            if (elem == .null) continue;
                            if (elem != .object) return error.Malformed;
                            var d = ToolCallDelta{};
                            if (try optU64(elem, "index")) |idx| d.index = idx;
                            d.id = try optString(elem, "id");
                            if (objectField(elem, "function")) |func| {
                                if (func != .object) return error.Malformed;
                                d.name = try optString(func, "name");
                                d.arguments = try optString(func, "arguments");
                            }
                            list.append(allocator, d) catch return error.OutOfMemory;
                        }
                        chunk.tool_calls = list.items;
                    }
                }
            }
        }
    }

    if (objectField(parsed, "usage")) |usage_val| {
        if (usage_val != .object) return error.Malformed;
        var cached: u64 = 0;
        if (objectField(usage_val, "prompt_tokens_details")) |details| {
            if (details != .object) return error.Malformed;
            if (try optU64(details, "cached_tokens")) |v| cached = v;
        }
        if (try optU64(usage_val, "prompt_cache_hit_tokens")) |hit| {
            if (hit > cached) cached = hit;
        }
        const prompt = (try optU64(usage_val, "prompt_tokens")) orelse 0;
        const completion = (try optU64(usage_val, "completion_tokens")) orelse 0;
        const input: u64 = if (prompt > cached) prompt - cached else 0;
        chunk.usage = .{ .input = input, .output = completion, .cache_read = cached };
    }

    return chunk;
}

// ---------------------------------------------------------------------------
// Streaming provider
// ---------------------------------------------------------------------------

const ToolCallBuilder = struct {
    index: u64,
    id: []const u8 = "",
    name: []const u8 = "",
    arguments: std.ArrayList(u8) = .empty,
};

fn lessThanIndex(_: void, a: ToolCallBuilder, b: ToolCallBuilder) bool {
    return a.index < b.index;
}

fn fromUtf8Lossy(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return allocator.dupe(u8, bytes);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        if (n > 0 and i + n <= bytes.len) {
            if (std.unicode.utf8Decode(bytes[i .. i + n])) |_| {
                out.appendSlice(allocator, bytes[i .. i + n]) catch return error.OutOfMemory;
                i += n;
                continue;
            } else |_| {}
        }
        out.appendSlice(allocator, "\xef\xbf\xbd") catch return error.OutOfMemory;
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

const EventsCtx = struct {
    allocator: std.mem.Allocator,
    events: *std.ArrayList(http_client.SseEvent),
    oom: *bool,

    fn collect(ctx: ?*anyopaque, data: []const u8) bool {
        const self: *EventsCtx = @ptrCast(@alignCast(ctx.?));
        self.events.append(self.allocator, .{ .data = data }) catch {
            self.oom.* = true;
            return false;
        };
        return !std.mem.eql(u8, data, "[DONE]");
    }
};

fn requestOom() Error {
    return .{ .Request = .{ .message = "out of memory" } };
}

pub fn streamChatWithToolsParts(
    allocator: std.mem.Allocator,
    cfg: config.ResolvedConfig,
    messages: []const Message,
    tools: []const ToolDef,
    on_part: PartCallback,
) Result(Reply) {
    // Headers: Authorization first, then configured headers so they can
    // override it case-insensitively.
    var headers = http_client.Headers.init(allocator);
    headers.set("Content-Type", "application/json") catch return .{ .err = requestOom() };
    const auth_value = std.fmt.allocPrint(allocator, "Bearer {s}", .{cfg.api_key}) catch
        return .{ .err = requestOom() };
    headers.set("Authorization", auth_value) catch |err| {
        const msg = std.fmt.allocPrint(
            allocator,
            "invalid Authorization header: {s}",
            .{@errorName(err)},
        ) catch "out of memory";
        return .{ .err = .{ .Request = .{ .message = msg } } };
    };
    for (cfg.headers) |h| {
        headers.set(h.name, h.value) catch |err| {
            const msg = std.fmt.allocPrint(
                allocator,
                "invalid header '{s}': {s}",
                .{ h.name, @errorName(err) },
            ) catch "out of memory";
            return .{ .err = .{ .Request = .{ .message = msg } } };
        };
    }

    const payload = buildPayload(allocator, cfg, messages, tools) catch
        return .{ .err = requestOom() };
    const url = std.fmt.allocPrint(allocator, "{s}/chat/completions", .{cfg.base_url}) catch
        return .{ .err = requestOom() };

    const req = http_client.ClientRequest{
        .method = .POST,
        .url = url,
        .headers = headers,
        .body = payload,
    };
    const opened = switch (http_client.open(allocator, &req)) {
        .ok => |o| o,
        .err => |e| return .{ .err = .{ .Request = .{ .message = e } } },
    };
    var body = opened.body;
    defer body.close();

    if (opened.status < 200 or opened.status >= 300) {
        var acc: std.ArrayList(u8) = .empty;
        while (acc.items.len < ERROR_BODY_LIMIT) {
            const ask = ERROR_BODY_LIMIT - acc.items.len;
            switch (body.read(ask)) {
                .err => |e| return .{ .err = .{ .Request = .{ .message = e } } },
                .chunk => |c| {
                    const take = @min(c.data.len, ask);
                    if (take > 0) {
                        acc.appendSlice(allocator, c.data[0..take]) catch
                            return .{ .err = requestOom() };
                    }
                    if (c.done) break;
                },
            }
        }
        const lossy = fromUtf8Lossy(allocator, acc.items) catch return .{ .err = requestOom() };
        const trimmed = std.mem.trim(u8, lossy, " \t\r\n");
        const body_text = allocator.dupe(u8, trimmed) catch return .{ .err = requestOom() };
        return .{ .err = .{ .Status = .{ .status = opened.status, .body = body_text } } };
    }

    var acc: std.ArrayList(u8) = .empty;
    var parser = http_client.SseParser.init(allocator);
    defer parser.deinit();

    var reply_text: std.ArrayList(u8) = .empty;
    var usage: ?Usage = null;
    var has_content = false;
    var builders: std.ArrayList(ToolCallBuilder) = .empty;
    var finished = false;

    while (!finished) {
        switch (body.read(READ_CHUNK_BYTES)) {
            .err => |e| return .{ .err = .{ .Request = .{ .message = e } } },
            .chunk => |c| {
                const from = acc.items.len;
                if (c.data.len > 0) {
                    acc.appendSlice(allocator, c.data) catch return .{ .err = requestOom() };
                }
                const to = acc.items.len;
                if (to > from) {
                    var events: std.ArrayList(http_client.SseEvent) = .empty;
                    var oom_flag = false;
                    const ctx = EventsCtx{
                        .allocator = allocator,
                        .events = &events,
                        .oom = &oom_flag,
                    };
                    const feed_res = parser.feed(
                        acc.items,
                        from,
                        to,
                        .{ .ctx = @constCast(&ctx), .call = EventsCtx.collect },
                        allocator,
                    );
                    switch (feed_res) {
                        .ok => {},
                        .err => |e| {
                            const msg = std.fmt.allocPrint(
                                allocator,
                                "invalid SSE stream at byte {d}",
                                .{e.at},
                            ) catch "out of memory";
                            return .{ .err = .{ .Malformed = .{ .message = msg } } };
                        },
                    }
                    if (oom_flag) return .{ .err = requestOom() };

                    for (events.items) |ev| {
                        if (std.mem.eql(u8, ev.data, "[DONE]")) {
                            finished = true;
                            break;
                        }
                        const chunk = parseChunk(allocator, ev.data) catch |err| switch (err) {
                            error.OutOfMemory => return .{ .err = requestOom() },
                            error.Malformed => return .{ .err = .{ .Malformed = .{
                                .message = "malformed JSON chunk from provider",
                            } } },
                        };

                        if (chunk.reasoning) |reasoning| {
                            if (reasoning.len > 0) {
                                if (!on_part.call(on_part.ctx, .Reasoning, reasoning)) {
                                    return .{ .err = .{ .Request = .{ .message = STREAM_STOPPED_MESSAGE } } };
                                }
                            }
                        }
                        if (chunk.content) |delta| {
                            if (delta.len > 0) {
                                if (!on_part.call(on_part.ctx, .Content, delta)) {
                                    return .{ .err = .{ .Request = .{ .message = STREAM_STOPPED_MESSAGE } } };
                                }
                                reply_text.appendSlice(allocator, delta) catch
                                    return .{ .err = requestOom() };
                                has_content = true;
                            }
                        }
                        if (chunk.usage) |u| {
                            if (usage) |prev| {
                                usage = .{
                                    .input = prev.input + u.input,
                                    .output = prev.output + u.output,
                                    .cache_read = prev.cache_read + u.cache_read,
                                };
                            } else {
                                usage = u;
                            }
                        }
                        for (chunk.tool_calls) |tc| {
                            if (tc.index >= MAX_STREAM_TOOL_CALLS) continue;
                            var slot: usize = builders.items.len;
                            for (builders.items, 0..) |b, idx| {
                                if (b.index == tc.index) {
                                    slot = idx;
                                    break;
                                }
                            }
                            if (slot == builders.items.len) {
                                builders.append(allocator, .{ .index = tc.index }) catch
                                    return .{ .err = requestOom() };
                            }
                            const builder = &builders.items[slot];
                            if (tc.id) |id| {
                                if (id.len > 0) builder.id = id;
                            }
                            if (tc.name) |name| {
                                if (name.len > 0) builder.name = name;
                            }
                            if (tc.arguments) |args| {
                                builder.arguments.appendSlice(allocator, args) catch
                                    return .{ .err = requestOom() };
                            }
                        }
                    }
                }
                if (c.done) finished = true;
            },
        }
    }

    std.mem.sort(ToolCallBuilder, builders.items, {}, lessThanIndex);

    var tool_calls: std.ArrayList(ToolCall) = .empty;
    for (builders.items) |b| {
        tool_calls.append(allocator, .{
            .id = b.id,
            .kind = "function",
            .function = .{
                .name = b.name,
                .arguments = b.arguments.items,
            },
        }) catch return .{ .err = requestOom() };
    }

    if (!has_content and tool_calls.items.len == 0) {
        return .{ .err = .NoContent };
    }

    if (!std.unicode.utf8ValidateSlice(reply_text.items)) {
        const at = test_support.utf8ErrorOffset(reply_text.items);
        const msg = std.fmt.allocPrint(
            allocator,
            "assistant reply was not valid UTF-8 at byte {d}",
            .{at},
        ) catch "out of memory";
        return .{ .err = .{ .Malformed = .{ .message = msg } } };
    }

    const text = reply_text.toOwnedSlice(allocator) catch return .{ .err = requestOom() };
    const calls = tool_calls.toOwnedSlice(allocator) catch return .{ .err = requestOom() };
    return .{ .ok = .{
        .text = text,
        .usage = usage,
        .tool_calls = calls,
    } };
}

// ---------------------------------------------------------------------------
// Convenience wrappers
// ---------------------------------------------------------------------------

const ToolCallbacksBridge = struct {
    on_delta: TextCallback,
    on_reasoning: TextCallback,

    fn call(ctx: ?*anyopaque, kind: StreamDelta, text: []const u8) bool {
        const self: *ToolCallbacksBridge = @ptrCast(@alignCast(ctx.?));
        return switch (kind) {
            .Content => self.on_delta.call(self.on_delta.ctx, text),
            .Reasoning => self.on_reasoning.call(self.on_reasoning.ctx, text),
        };
    }
};

pub fn streamChatWithTools(
    allocator: std.mem.Allocator,
    cfg: config.ResolvedConfig,
    messages: []const Message,
    tools: []const ToolDef,
    on_delta: TextCallback,
    on_reasoning: TextCallback,
) Result(Reply) {
    var bridge = ToolCallbacksBridge{
        .on_delta = on_delta,
        .on_reasoning = on_reasoning,
    };
    return streamChatWithToolsParts(
        allocator,
        cfg,
        messages,
        tools,
        .{ .ctx = &bridge, .call = ToolCallbacksBridge.call },
    );
}

pub fn streamChatWith(
    allocator: std.mem.Allocator,
    output: test_support.Output,
    cfg: config.ResolvedConfig,
    messages: []const Message,
    on_delta: TextCallback,
) Result(Reply) {
    _ = output;
    const NoReasoning = struct {
        fn call(_: ?*anyopaque, _: []const u8) bool {
            return true;
        }
    };
    return streamChatWithTools(
        allocator,
        cfg,
        messages,
        &.{},
        on_delta,
        .{ .ctx = null, .call = NoReasoning.call },
    );
}

const StreamWriteCtx = struct {
    output: test_support.Output,
    allocator: std.mem.Allocator,
    write_err: ?[]const u8 = null,
    write_failed: bool = false,
};

fn streamWriteCallback(ctx: ?*anyopaque, delta: []const u8) bool {
    const self: *StreamWriteCtx = @ptrCast(@alignCast(ctx.?));
    if (self.write_failed) return false;
    self.output.writeOut(delta) catch |err| {
        self.write_err = std.fmt.allocPrint(
            self.allocator,
            "failed to write response to stdout: {s}",
            .{@errorName(err)},
        ) catch "failed to write response to stdout";
        self.write_failed = true;
        return false;
    };
    return true;
}

pub fn streamChat(
    allocator: std.mem.Allocator,
    output: test_support.Output,
    cfg: config.ResolvedConfig,
    messages: []const Message,
) Result(Reply) {
    var ctx = StreamWriteCtx{
        .output = output,
        .allocator = allocator,
    };
    const stream_res = streamChatWith(
        allocator,
        output,
        cfg,
        messages,
        .{ .ctx = &ctx, .call = streamWriteCallback },
    );
    switch (stream_res) {
        .err => |e| {
            if (ctx.write_failed) {
                switch (e) {
                    .Request => return .{ .err = .{ .Request = .{
                        .message = ctx.write_err orelse "failed to write response to stdout",
                    } } },
                    else => return .{ .err = e },
                }
            }
            return .{ .err = e };
        },
        .ok => |reply| {
            output.writeOut("\n") catch |err| {
                const msg = std.fmt.allocPrint(
                    allocator,
                    "failed to write response to stdout: {s}",
                    .{@errorName(err)},
                ) catch "failed to write response to stdout";
                return .{ .err = .{ .Request = .{ .message = msg } } };
            };
            return .{ .ok = reply };
        },
    }
}

// ---------------------------------------------------------------------------
// Test helpers
// ---------------------------------------------------------------------------

fn unwrapOk(comptime T: type, res: Result(T)) !T {
    return switch (res) {
        .ok => |v| v,
        .err => |e| {
            const msg = describe(std.testing.allocator, e) catch "provider error";
            defer std.testing.allocator.free(msg);
            std.debug.print("unexpected provider error: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    };
}

fn unwrapErr(comptime T: type, res: Result(T)) !Error {
    return switch (res) {
        .ok => {
            std.debug.print("expected a provider error, got ok\n", .{});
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

fn testConfig(headers: []const config.Header) config.ResolvedConfig {
    return .{
        .slug = "test",
        .model_id = "test-model",
        .model_spec = "test/test-model",
        .protocol = "openai",
        .base_url = "https://stub.test/v1",
        .api_key = "sk-test",
        .api_key_source = "env:TEST_API_KEY",
        .headers = headers,
        .context_window = 131_072,
        .max_steps = null,
    };
}

const ChunkList = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList([]const u8) = .empty,

    fn callback(ctx: ?*anyopaque, text: []const u8) bool {
        const self: *ChunkList = @ptrCast(@alignCast(ctx.?));
        const copy = self.allocator.dupe(u8, text) catch return false;
        self.items.append(self.allocator, copy) catch return false;
        return true;
    }
};

fn alwaysTrue(_: ?*anyopaque, _: []const u8) bool {
    return true;
}

fn alwaysFalse(_: ?*anyopaque, _: []const u8) bool {
    return false;
}

// ---------------------------------------------------------------------------
// Tests (ported one-for-one from Blood)
// ---------------------------------------------------------------------------

test "stream_chat streams SSE deltas and sends the expected request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(5);

    const body =
        \\data: {"choices":[{"delta":{"content":"Hel"}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"lo"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();
    const cfg = testConfig(&[_]config.Header{.{ .name = "x-opencode-session", .value = "ses_test" }});
    const messages = [_]Message{.{ .role = "user", .content = "hello" }};
    const reply = try unwrapOk(Reply, streamChat(arena, out, cfg, &messages));
    try std.testing.expectEqualStrings("Hello", reply.text);
    try std.testing.expect(reply.usage == null);
    try std.testing.expectEqualStrings("Hello\n", capture.stdoutText());
    try std.testing.expectEqual(@as(usize, 0), http_client.stubOpenBodyCount());
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 1), sent.len);
    const req = sent[0];
    const auth = req.headers.get("Authorization");
    try std.testing.expect(auth != null and std.mem.eql(u8, auth.?, "Bearer sk-test"));
    const session = req.headers.get("x-opencode-session");
    try std.testing.expect(session != null and std.mem.eql(u8, session.?, "ses_test"));
    const body_text = req.body;
    try expectContains(body_text, "\"stream\":true");
    try expectContains(body_text, "\"stream_options\":{\"include_usage\":true}");
    try expectContains(body_text, "\"model\":\"test-model\"");
    try expectContains(body_text, "\"role\":\"user\"");
    try expectContains(body_text, "\"content\":\"hello\"");
}

test "configured header overrides Authorization case-insensitively" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(7);

    const body =
        \\data: {"choices":[{"delta":{"content":"ok"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();
    const cfg = testConfig(&[_]config.Header{.{ .name = "authorization", .value = "Bearer override-token" }});
    const messages = [_]Message{.{ .role = "user", .content = "hi" }};
    const reply = try unwrapOk(Reply, streamChat(arena, out, cfg, &messages));
    try std.testing.expectEqualStrings("ok", reply.text);
    try std.testing.expect(reply.usage == null);
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 1), sent.len);
    const req = sent[0];
    const auth = req.headers.get("Authorization");
    try std.testing.expect(auth != null and std.mem.eql(u8, auth.?, "Bearer override-token"));
    const all = try req.headers.getAll("Authorization", arena);
    try std.testing.expectEqual(@as(usize, 1), all.len);
}

test "non-2xx response reports status and body" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(3);

    const body = "{\"error\":{\"message\":\"invalid api key\"}}";
    http_client.stubOnPost("/v1/chat/completions", 401, body);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();
    const cfg = testConfig(&.{});
    const messages = [_]Message{.{ .role = "user", .content = "hi" }};
    const err = try unwrapErr(Reply, streamChat(arena, out, cfg, &messages));
    const caught = switch (err) {
        .Status => |s| s.status == 401 and std.mem.indexOf(u8, s.body, "invalid api key") != null,
        else => false,
    };
    try std.testing.expect(caught);
    try std.testing.expectEqual(@as(usize, 0), http_client.stubOpenBodyCount());
}

test "stream with no content fails with NoContent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(0);

    const body =
        \\data: {"choices":[{"delta":{"role":"assistant"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();
    const cfg = testConfig(&.{});
    const messages = [_]Message{.{ .role = "user", .content = "hi" }};
    const err = try unwrapErr(Reply, streamChat(arena, out, cfg, &messages));
    const caught = switch (err) {
        .NoContent => true,
        else => false,
    };
    try std.testing.expect(caught);
    try std.testing.expectEqual(@as(usize, 0), http_client.stubOpenBodyCount());
}

test "stream_chat parses usage from a final usage-only chunk" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(6);

    const body =
        \\data: {"choices":[{"delta":{"content":"Hi"}}],"usage":null}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":40},"unknown_field":true}}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();
    const cfg = testConfig(&.{});
    const messages = [_]Message{.{ .role = "user", .content = "hello" }};
    const reply = try unwrapOk(Reply, streamChat(arena, out, cfg, &messages));
    try std.testing.expectEqualStrings("Hi", reply.text);
    const usage = reply.usage orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 60), usage.input);
    try std.testing.expectEqual(@as(u64, 10), usage.output);
    try std.testing.expectEqual(@as(u64, 40), usage.cache_read);
    try std.testing.expectEqualStrings("Hi\n", capture.stdoutText());
}

test "stream_chat accepts DeepSeek prompt_cache_hit_tokens" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(6);

    const body =
        \\data: {"choices":[{"delta":{"content":"ok"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_cache_hit_tokens":80,"prompt_cache_miss_tokens":20}}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();
    const cfg = testConfig(&.{});
    const messages = [_]Message{.{ .role = "user", .content = "hello" }};
    const reply = try unwrapOk(Reply, streamChat(arena, out, cfg, &messages));
    try std.testing.expectEqualStrings("ok", reply.text);
    const usage = reply.usage orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 20), usage.input);
    try std.testing.expectEqual(@as(u64, 10), usage.output);
    try std.testing.expectEqual(@as(u64, 80), usage.cache_read);
}

test "malformed JSON chunk still fails with Malformed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(4);

    const body =
        \\data: {"choices":
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();
    const cfg = testConfig(&.{});
    const messages = [_]Message{.{ .role = "user", .content = "hi" }};
    const err = try unwrapErr(Reply, streamChat(arena, out, cfg, &messages));
    const caught = switch (err) {
        .Malformed => true,
        else => false,
    };
    try std.testing.expect(caught);
}

test "stream_chat_with deltas go to the callback without stdout" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(5);

    const body =
        \\data: {"choices":[{"delta":{"content":"Hel"}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"lo"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();
    var chunks = ChunkList{ .allocator = arena };
    const cfg = testConfig(&.{});
    const messages = [_]Message{.{ .role = "user", .content = "hello" }};
    const reply = try unwrapOk(Reply, streamChatWith(
        arena,
        out,
        cfg,
        &messages,
        .{ .ctx = &chunks, .call = ChunkList.callback },
    ));
    try std.testing.expectEqualStrings("Hello", reply.text);
    try std.testing.expectEqual(@as(usize, 2), chunks.items.items.len);
    try std.testing.expectEqualStrings("Hel", chunks.items.items[0]);
    try std.testing.expectEqualStrings("lo", chunks.items.items[1]);
    try std.testing.expectEqualStrings("", capture.stdoutText());
}

test "plain requests omit tools and message tool fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(4);

    const body =
        \\data: {"choices":[{"delta":{"content":"ok"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();
    const cfg = testConfig(&.{});
    const messages = [_]Message{.{ .role = "user", .content = "hi" }};
    const reply = try unwrapOk(Reply, streamChatWith(
        arena,
        out,
        cfg,
        &messages,
        .{ .ctx = null, .call = alwaysTrue },
    ));
    try std.testing.expectEqualStrings("ok", reply.text);
    try std.testing.expectEqual(@as(usize, 0), reply.tool_calls.len);
    const sent = http_client.stubRequests();
    const sent_body = sent[0].body;
    try expectContains(sent_body, "\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]");
    try expectNotContains(sent_body, "\"tools\"");
    try expectNotContains(sent_body, "\"tool_calls\"");
    try expectNotContains(sent_body, "\"tool_call_id\"");
}

test "tool definitions are serialized when provided" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(4);

    const body =
        \\data: {"choices":[{"delta":{"content":"ok"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const cfg = testConfig(&.{});
    const messages = [_]Message{.{ .role = "user", .content = "hi" }};
    const tools = [_]ToolDef{.{
        .kind = "function",
        .function = .{
            .name = "bash",
            .description = "Run",
            .parameters = .{
                .kind = "object",
                .properties = .{
                    .command = .{ .kind = "string", .description = "Command" },
                },
                .required = &[_][]const u8{"command"},
            },
        },
    }};
    const reply = try unwrapOk(Reply, streamChatWithTools(
        arena,
        cfg,
        &messages,
        &tools,
        .{ .ctx = null, .call = alwaysTrue },
        .{ .ctx = null, .call = alwaysTrue },
    ));
    try std.testing.expectEqualStrings("ok", reply.text);
    const sent = http_client.stubRequests();
    const sent_body = sent[0].body;
    try expectContains(sent_body, "\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"bash\"");
    try expectContains(sent_body, "\"parameters\":{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"Command\"}},\"required\":[\"command\"]}");
}

test "assistant tool call and tool result messages use the wire shape" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(4);

    const body =
        \\data: {"choices":[{"delta":{"content":"ok"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const out = capture.output();
    const cfg = testConfig(&.{});
    const call = ToolCall{
        .id = "tc_1",
        .kind = "function",
        .function = .{ .name = "bash", .arguments = "{\"command\":\"ls\"}" },
    };
    const messages = [_]Message{
        .{ .role = "user", .content = "list" },
        .{ .role = "assistant", .content = "", .tool_calls = &[_]ToolCall{call} },
        .{ .role = "tool", .content = "out", .tool_call_id = "tc_1" },
    };
    _ = try unwrapOk(Reply, streamChatWith(
        arena,
        out,
        cfg,
        &messages,
        .{ .ctx = null, .call = alwaysTrue },
    ));
    const sent = http_client.stubRequests();
    const sent_body = sent[0].body;
    try expectContains(sent_body, "\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"tc_1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}}]");
    try expectContains(sent_body, "\"role\":\"tool\",\"content\":\"out\",\"tool_call_id\":\"tc_1\"");
}

test "SSE tool call deltas across chunks assemble by index" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(7);

    const body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":""}}]}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"c2","function":{"name":"read","arguments":""}}]}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"","arguments":"{\"command\":"}}]}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"name":"","arguments":"{\"path\":\"/tmp\"}"}}]}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"ls\"}"}}]}}]}
        \\
        \\data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const cfg = testConfig(&.{});
    const messages = [_]Message{.{ .role = "user", .content = "hi" }};
    const reply = try unwrapOk(Reply, streamChatWithTools(
        arena,
        cfg,
        &messages,
        &[_]ToolDef{},
        .{ .ctx = null, .call = alwaysTrue },
        .{ .ctx = null, .call = alwaysTrue },
    ));
    try std.testing.expectEqualStrings("", reply.text);
    try std.testing.expect(reply.usage == null);
    try std.testing.expectEqual(@as(usize, 2), reply.tool_calls.len);
    const first = reply.tool_calls[0];
    try std.testing.expectEqualStrings("c1", first.id);
    try std.testing.expectEqualStrings("function", first.kind);
    try std.testing.expectEqualStrings("bash", first.function.name);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", first.function.arguments);
    const second = reply.tool_calls[1];
    try std.testing.expectEqualStrings("c2", second.id);
    try std.testing.expectEqualStrings("function", second.kind);
    try std.testing.expectEqualStrings("read", second.function.name);
    try std.testing.expectEqualStrings("{\"path\":\"/tmp\"}", second.function.arguments);
}

test "streaming forwards reasoning_content and reasoning deltas to the reasoning callback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(5);

    const body =
        \\data: {"choices":[{"delta":{"reasoning_content":"think "}}]}
        \\
        \\data: {"choices":[{"delta":{"reasoning":"more"}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"Hi"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    var capture = test_support.Capture.init(arena);
    defer capture.deinit();
    const cfg = testConfig(&.{});
    const messages = [_]Message{.{ .role = "user", .content = "hello" }};
    var reasoning_chunks = ChunkList{ .allocator = arena };
    var content_chunks = ChunkList{ .allocator = arena };
    const reply = try unwrapOk(Reply, streamChatWithTools(
        arena,
        cfg,
        &messages,
        &[_]ToolDef{},
        .{ .ctx = &content_chunks, .call = ChunkList.callback },
        .{ .ctx = &reasoning_chunks, .call = ChunkList.callback },
    ));
    try std.testing.expectEqualStrings("Hi", reply.text);
    try std.testing.expectEqual(@as(usize, 1), content_chunks.items.items.len);
    try std.testing.expectEqualStrings("Hi", content_chunks.items.items[0]);
    try std.testing.expectEqual(@as(usize, 2), reasoning_chunks.items.items.len);
    try std.testing.expectEqualStrings("think ", reasoning_chunks.items.items[0]);
    try std.testing.expectEqualStrings("more", reasoning_chunks.items.items[1]);
    try std.testing.expectEqualStrings("", capture.stdoutText());
}

test "reasoning-only stream still reports NoContent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(4);

    const body =
        \\data: {"choices":[{"delta":{"reasoning_content":"only thinking"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const cfg = testConfig(&.{});
    const messages = [_]Message{.{ .role = "user", .content = "hello" }};
    var reasoning_chunks = ChunkList{ .allocator = arena };
    const err = try unwrapErr(Reply, streamChatWithTools(
        arena,
        cfg,
        &messages,
        &[_]ToolDef{},
        .{ .ctx = null, .call = alwaysTrue },
        .{ .ctx = &reasoning_chunks, .call = ChunkList.callback },
    ));
    const caught = switch (err) {
        .NoContent => true,
        else => false,
    };
    try std.testing.expect(caught);
    try std.testing.expectEqual(@as(usize, 1), reasoning_chunks.items.items.len);
    try std.testing.expectEqualStrings("only thinking", reasoning_chunks.items.items[0]);
}

test "reasoning callback cancellation stops the stream" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(4);

    const body =
        \\data: {"choices":[{"delta":{"reasoning_content":"stop"}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"Hi"}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const cfg = testConfig(&.{});
    const messages = [_]Message{.{ .role = "user", .content = "hello" }};
    const err = try unwrapErr(Reply, streamChatWithTools(
        arena,
        cfg,
        &messages,
        &[_]ToolDef{},
        .{ .ctx = null, .call = alwaysTrue },
        .{ .ctx = null, .call = alwaysFalse },
    ));
    const caught = switch (err) {
        .Request => |r| std.mem.eql(u8, r.message, STREAM_STOPPED_MESSAGE),
        else => false,
    };
    try std.testing.expect(caught);
}

test "context overflow matches 400 and 413 overflow phrases regardless of case" {
    const bodies = [_][]const u8{
        "{\"error\":{\"message\":\"maximum context length is 8192 tokens\"}}",
        "{\"error\":{\"message\":\"context_length_exceeded\"}}",
        "{\"error\":{\"message\":\"request has too many tokens\"}}",
        "{\"error\":{\"message\":\"Prompt is too long for this model\"}}",
        "{\"error\":{\"message\":\"INPUT IS TOO LONG\"}}",
        "{\"error\":{\"message\":\"please reduce the length of the messages\"}}",
        "{\"error\":{\"message\":\"Maximum Context window exceeded\"}}",
    };
    for (bodies) |body| {
        try std.testing.expect(isContextOverflow(.{ .Status = .{ .status = 400, .body = body } }));
        try std.testing.expect(isContextOverflow(.{ .Status = .{ .status = 413, .body = body } }));
    }
}

test "non-overflow statuses and errors are not context overflow" {
    try std.testing.expect(!isContextOverflow(.{ .Status = .{
        .status = 400,
        .body = "{\"error\":{\"message\":\"invalid api key\"}}",
    } }));
    try std.testing.expect(!isContextOverflow(.{ .Status = .{
        .status = 401,
        .body = "{\"error\":{\"message\":\"invalid api key\"}}",
    } }));
    try std.testing.expect(!isContextOverflow(.{ .Status = .{
        .status = 500,
        .body = "{\"error\":{\"message\":\"maximum context length exceeded\"}}",
    } }));
    try std.testing.expect(!isContextOverflow(.{ .Status = .{ .status = 400, .body = "" } }));
    try std.testing.expect(!isContextOverflow(.{ .Request = .{ .message = "connection refused" } }));
    try std.testing.expect(!isContextOverflow(.{ .Malformed = .{ .message = "bad json" } }));
    try std.testing.expect(!isContextOverflow(.NoContent));
}
