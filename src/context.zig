//! Context-window accounting, transcript rendering, and compaction summary
//! generation. Ported from the Blood `haha.context` module.

const std = @import("std");
const config = @import("config.zig");
const http_client = @import("http_client.zig");
const provider = @import("provider.zig");

pub const DEFAULT_CONTEXT_WINDOW: u64 = 131_072;
pub const CHARS_PER_TOKEN: u64 = 4;
pub const COMPACTION_BUFFER_PERCENT: u64 = 20;
pub const MIN_OUTPUT_TOKENS: u64 = 4096;
pub const MAX_RESERVED_PERCENT: u64 = 50;
pub const RECENT_TOOL_RESULT_BUDGET: u64 = 65_536;

pub const SUMMARY_SYSTEM: []const u8 = "You summarize a conversation between a user and an AI coding agent, so the agent can carry on from the summary alone. Respond with text only. Do not call any tools. Produce the summary as your response.";
pub const SUMMARY_PROMPT: []const u8 = "Summarize the conversation so far: the goal, what was done, the current state, and the next steps. Keep file paths, names, and decisions exact. If a todo list was in use, include a '## Todo list' section repeating it verbatim with each item's current status.";
pub const SUMMARY_QUESTION: []const u8 = "What did we do so far?";
pub const CONTINUE_PROMPT: []const u8 = "Continue if you have next steps, or stop and ask for clarification if you are unsure how to proceed. If the summary contains a todo list, restore it with todo_write and keep it updated.";
pub const TOOL_RESULT_PLACEHOLDER: []const u8 = "[tool result]";

pub const Gauge = struct {
    measured: u64 = 0,
    appended: u64 = 0,

    pub fn new() Gauge {
        return .{ .measured = 0, .appended = 0 };
    }

    pub fn size(g: Gauge) u64 {
        return g.measured + g.appended;
    }

    pub fn empty(g: Gauge) bool {
        return Gauge.size(g) == 0;
    }

    pub fn reset(self: *Gauge, messages: []const provider.Message, system_prompt: []const u8, tools_bytes: u64) void {
        self.measured = 0;
        self.appended = estimatePromptTokens(messages, system_prompt, tools_bytes);
    }

    pub fn record(self: *Gauge, measured: u64) void {
        if (measured > 0) {
            self.measured = measured;
            self.appended = 0;
        }
    }

    pub fn append(self: *Gauge, messages: []const provider.Message) void {
        self.appended = self.appended + estimateMessageTokens(messages);
    }
};

pub fn estimateTextTokens(bytes: u64) u64 {
    if (bytes == 0) return 0;
    return (bytes - 1) / CHARS_PER_TOKEN + 1;
}

pub fn estimateMessageTokens(messages: []const provider.Message) u64 {
    var total: u64 = 0;
    for (messages) |message| {
        total += message.role.len;
        total += message.content.len;
        if (message.tool_call_id) |id| {
            total += id.len;
        }
        for (message.tool_calls) |call| {
            total += call.id.len;
            total += call.function.name.len;
            total += call.function.arguments.len;
        }
    }
    return estimateTextTokens(total);
}

pub fn estimatePromptTokens(
    messages: []const provider.Message,
    system_prompt: []const u8,
    tools_bytes: u64,
) u64 {
    return estimateMessageTokens(messages) + estimateTextTokens(@as(u64, system_prompt.len) + tools_bytes);
}

pub fn reserved(window: u64) u64 {
    const buffer = window * COMPACTION_BUFFER_PERCENT / 100;
    const floor = if (buffer > MIN_OUTPUT_TOKENS) buffer else MIN_OUTPUT_TOKENS;
    const cap = window * MAX_RESERVED_PERCENT / 100;
    return if (floor < cap) floor else cap;
}

pub fn usable(window: u64) u64 {
    const r = reserved(window);
    return if (r >= window) 0 else window - r;
}

pub fn shouldCompact(g: Gauge, window: u64) bool {
    return Gauge.size(g) >= usable(window);
}

fn renderMessage(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    message: provider.Message,
    content: []const u8,
) !void {
    if (std.mem.eql(u8, message.role, "tool")) {
        try out.appendSlice(allocator, "[tool id=");
        if (message.tool_call_id) |id| {
            try out.appendSlice(allocator, id);
        } else {
            try out.appendSlice(allocator, "none");
        }
        try out.appendSlice(allocator, "]\n");
        try out.appendSlice(allocator, content);
        try out.appendSlice(allocator, "\n");
        return;
    }
    try out.appendSlice(allocator, "[");
    try out.appendSlice(allocator, message.role);
    try out.appendSlice(allocator, "]\n");
    try out.appendSlice(allocator, content);
    try out.appendSlice(allocator, "\n");
    if (std.mem.eql(u8, message.role, "assistant")) {
        for (message.tool_calls) |call| {
            try out.appendSlice(allocator, "[tool_call id=");
            try out.appendSlice(allocator, call.id);
            try out.appendSlice(allocator, " name=");
            try out.appendSlice(allocator, call.function.name);
            try out.appendSlice(allocator, "]\n");
            try out.appendSlice(allocator, call.function.arguments);
            try out.appendSlice(allocator, "\n");
        }
    }
}

pub fn transcriptWithBudget(
    allocator: std.mem.Allocator,
    messages: []const provider.Message,
    budget: u64,
) ![]u8 {
    const n = messages.len;
    const keep = try allocator.alloc(bool, n);
    for (keep) |*k| k.* = false;

    var remaining = budget;
    var idx = n;
    while (idx > 0) {
        idx -= 1;
        if (std.mem.eql(u8, messages[idx].role, "tool")) {
            const size: u64 = messages[idx].content.len;
            if (size <= remaining) {
                keep[idx] = true;
                remaining -= size;
            }
        }
    }

    var out: std.ArrayList(u8) = .empty;
    for (messages, 0..) |message, j| {
        if (std.mem.eql(u8, message.role, "tool")) {
            if (keep[j]) {
                try renderMessage(&out, allocator, message, message.content);
            } else {
                try renderMessage(&out, allocator, message, TOOL_RESULT_PLACEHOLDER);
            }
        } else {
            try renderMessage(&out, allocator, message, message.content);
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn transcript(allocator: std.mem.Allocator, messages: []const provider.Message) ![]u8 {
    return transcriptWithBudget(allocator, messages, RECENT_TOOL_RESULT_BUDGET);
}

pub const Summary = struct {
    text: []const u8,
    usage: ?provider.Usage,
};

fn oomErr() provider.Error {
    return .{ .Request = .{ .message = "out of memory" } };
}

fn alwaysTruePart(_: ?*anyopaque, _: provider.StreamDelta, _: []const u8) bool {
    return true;
}

pub fn summarize(
    allocator: std.mem.Allocator,
    cfg: config.ResolvedConfig,
    messages: []const provider.Message,
) provider.Result(Summary) {
    const transcript_text = transcript(allocator, messages) catch return .{ .err = oomErr() };
    const user_content = std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ transcript_text, SUMMARY_PROMPT }) catch
        return .{ .err = oomErr() };
    const system_content = allocator.dupe(u8, SUMMARY_SYSTEM) catch return .{ .err = oomErr() };
    const request_messages = [_]provider.Message{
        .{ .role = "system", .content = system_content },
        .{ .role = "user", .content = user_content },
    };
    const reply = provider.streamChatWithToolsParts(
        allocator,
        cfg,
        &request_messages,
        &.{},
        .{ .ctx = null, .call = alwaysTruePart },
    );
    switch (reply) {
        .err => |err| return .{ .err = err },
        .ok => |r| {
            const trimmed = std.mem.trim(u8, r.text, " \t\r\n");
            if (trimmed.len == 0) return .{ .err = .NoContent };
            const summary = allocator.dupe(u8, trimmed) catch return .{ .err = oomErr() };
            return .{ .ok = .{ .text = summary, .usage = r.usage } };
        },
    }
}

pub fn hasProgress(cut: u64) bool {
    return cut > 0;
}

pub fn rebuild(
    allocator: std.mem.Allocator,
    messages: []const provider.Message,
    cut: u64,
    summary: []const u8,
    append_continue: bool,
) ![]provider.Message {
    var out: std.ArrayList(provider.Message) = .empty;
    try out.append(allocator, .{
        .role = try allocator.dupe(u8, "user"),
        .content = try allocator.dupe(u8, SUMMARY_QUESTION),
    });
    try out.append(allocator, .{
        .role = try allocator.dupe(u8, "assistant"),
        .content = try allocator.dupe(u8, summary),
    });
    const n: u64 = messages.len;
    const start: u64 = if (cut < n) cut else n;
    var i: u64 = start;
    while (i < n) : (i += 1) {
        try out.append(allocator, try messages[@intCast(i)].clone(allocator));
    }
    if (append_continue) {
        try out.append(allocator, .{
            .role = try allocator.dupe(u8, "user"),
            .content = try allocator.dupe(u8, CONTINUE_PROMPT),
        });
    }
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests (ported one-for-one from Blood)
// ---------------------------------------------------------------------------

fn testConfig() config.ResolvedConfig {
    return .{
        .slug = "test",
        .model_id = "test-model",
        .model_spec = "test/test-model",
        .protocol = "openai",
        .base_url = "https://stub.test/v1",
        .api_key = "sk-test",
        .api_key_source = "env:TEST_API_KEY",
        .headers = &.{},
        .context_window = 131_072,
        .max_steps = null,
        .max_retries = 0,
    };
}

fn requestBody(req: http_client.ClientRequest) []const u8 {
    return req.body;
}

fn userMessage(content: []const u8) provider.Message {
    return .{ .role = "user", .content = content };
}

fn assistantMessage(content: []const u8) provider.Message {
    return .{ .role = "assistant", .content = content };
}

fn toolMessage(id: []const u8, content: []const u8) provider.Message {
    return .{ .role = "tool", .content = content, .tool_call_id = id };
}

fn testCall(id: []const u8, name: []const u8, arguments: []const u8) provider.ToolCall {
    return .{
        .id = id,
        .kind = "function",
        .function = .{ .name = name, .arguments = arguments },
    };
}

fn repeated(allocator: std.mem.Allocator, ch: []const u8, count: u64) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        try out.appendSlice(allocator, ch);
    }
    return out.toOwnedSlice(allocator);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}

fn expectNotContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) == null);
}

test "estimate_text_tokens rounds up with zero at zero" {
    try std.testing.expectEqual(@as(u64, 0), estimateTextTokens(0));
    try std.testing.expectEqual(@as(u64, 1), estimateTextTokens(1));
    try std.testing.expectEqual(@as(u64, 1), estimateTextTokens(2));
    try std.testing.expectEqual(@as(u64, 1), estimateTextTokens(4));
    try std.testing.expectEqual(@as(u64, 2), estimateTextTokens(5));
    try std.testing.expectEqual(@as(u64, 2), estimateTextTokens(8));
    try std.testing.expectEqual(@as(u64, 3), estimateTextTokens(9));
}

test "estimate_message_tokens counts role, content, tool ids and tool calls" {
    const empty = [_]provider.Message{};
    try std.testing.expectEqual(@as(u64, 0), estimateMessageTokens(&empty));
    const simple = [_]provider.Message{userMessage("hi")};
    // role(4) + content(2) = 6 bytes -> 2 tokens
    try std.testing.expectEqual(@as(u64, 2), estimateMessageTokens(&simple));
    const call = testCall("c1", "bash", "{}");
    const tool_call_msg = [_]provider.Message{.{
        .role = "assistant",
        .content = "x",
        .tool_calls = &[_]provider.ToolCall{call},
    }};
    // assistant(9) + x(1) + id c1(2) + bash(4) + {}(2) = 18 bytes -> 5 tokens
    try std.testing.expectEqual(@as(u64, 5), estimateMessageTokens(&tool_call_msg));
    const result_msg = [_]provider.Message{toolMessage("call_1", "ok")};
    // tool(4) + ok(2) + call_1(6) = 12 bytes -> 3 tokens
    try std.testing.expectEqual(@as(u64, 3), estimateMessageTokens(&result_msg));
}

test "estimate_prompt_tokens adds system prompt and tools overhead" {
    const empty = [_]provider.Message{};
    try std.testing.expectEqual(@as(u64, 0), estimatePromptTokens(&empty, "", 0));
    try std.testing.expectEqual(@as(u64, 1), estimatePromptTokens(&empty, "abc", 0));
    try std.testing.expectEqual(@as(u64, 2), estimatePromptTokens(&empty, "abcd", 1));
    const messages = [_]provider.Message{userMessage("hi")};
    // messages: role(4)+content(2)=6 -> 2; system abcd(4)+tools 1=5 -> 2; total 4
    try std.testing.expectEqual(@as(u64, 4), estimatePromptTokens(&messages, "abcd", 1));
}

test "gauge new, reset, record and append semantics" {
    var g = Gauge.new();
    try std.testing.expect(Gauge.empty(g));
    try std.testing.expectEqual(@as(u64, 0), Gauge.size(g));
    try std.testing.expect(g.measured == 0 and g.appended == 0);

    const messages = [_]provider.Message{userMessage("hello")};
    g.reset(&messages, "sys", 7);
    try std.testing.expectEqual(@as(u64, 0), g.measured);
    try std.testing.expectEqual(estimatePromptTokens(&messages, "sys", 7), g.appended);
    try std.testing.expect(!Gauge.empty(g));
    try std.testing.expectEqual(g.appended, Gauge.size(g));

    g.record(0);
    try std.testing.expectEqual(@as(u64, 0), g.measured);
    try std.testing.expectEqual(estimatePromptTokens(&messages, "sys", 7), g.appended);

    g.record(100);
    try std.testing.expect(g.measured == 100 and g.appended == 0);
    try std.testing.expectEqual(@as(u64, 100), Gauge.size(g));

    g.append(&messages);
    try std.testing.expectEqual(@as(u64, 100), g.measured);
    try std.testing.expectEqual(estimateMessageTokens(&messages), g.appended);
    try std.testing.expectEqual(@as(u64, 100) + g.appended, Gauge.size(g));

    g.record(200);
    try std.testing.expect(g.measured == 200 and g.appended == 0);

    g.reset(&messages, "another", 0);
    try std.testing.expectEqual(@as(u64, 0), g.measured);
    try std.testing.expectEqual(estimatePromptTokens(&messages, "another", 0), g.appended);
}

test "reserved and usable thresholds include the 50 percent cap" {
    try std.testing.expectEqual(@as(u64, 0), reserved(0));
    try std.testing.expectEqual(@as(u64, 0), usable(0));
    try std.testing.expectEqual(@as(u64, 2048), reserved(4096));
    try std.testing.expectEqual(@as(u64, 2048), usable(4096));
    try std.testing.expectEqual(@as(u64, 4096), reserved(10000));
    try std.testing.expectEqual(@as(u64, 5904), usable(10000));
    try std.testing.expectEqual(@as(u64, 26_214), reserved(131_072));
    try std.testing.expectEqual(@as(u64, 104_858), usable(131_072));
}

test "should_compact uses >= on total gauge size" {
    const below = Gauge{ .measured = 2047, .appended = 0 };
    try std.testing.expect(!shouldCompact(below, 4096));
    const boundary = Gauge{ .measured = 2048, .appended = 0 };
    try std.testing.expect(shouldCompact(boundary, 4096));
    const appended_boundary = Gauge{ .measured = 2040, .appended = 8 };
    try std.testing.expect(shouldCompact(appended_boundary, 4096));
    const empty = Gauge.new();
    try std.testing.expect(!shouldCompact(empty, 4096));
}

test "transcript renders roles, tool calls, arguments and tool results" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const call = testCall("call_1", "bash", "{\"command\":\"ls\"}");
    const messages = [_]provider.Message{
        userMessage("hello"),
        .{
            .role = "assistant",
            .content = "checking",
            .tool_calls = &[_]provider.ToolCall{call},
        },
        toolMessage("call_1", "file.txt"),
    };
    const rendered = try transcript(arena, &messages);
    const expected = "[user]\nhello\n[assistant]\nchecking\n[tool_call id=call_1 name=bash]\n{\"command\":\"ls\"}\n[tool id=call_1]\nfile.txt\n";
    try std.testing.expectEqualStrings(expected, rendered);
    const no_id = [_]provider.Message{.{ .role = "tool", .content = "out" }};
    try std.testing.expectEqualStrings("[tool id=none]\nout\n", try transcript(arena, &no_id));
}

test "transcript collapses tool results newest-first under budget" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const messages = [_]provider.Message{
        toolMessage("old", "12345678"),
        toolMessage("mid", "abcde"),
        toolMessage("new", "vwxyz"),
    };
    // budget 10: newest 5 kept (5 left), middle 5 kept (0 left), oldest 8 collapsed
    const rendered = try transcriptWithBudget(arena, &messages, 10);
    const expected = "[tool id=old]\n[tool result]\n[tool id=mid]\nabcde\n[tool id=new]\nvwxyz\n";
    try std.testing.expectEqualStrings(expected, rendered);
    try expectContains(rendered, TOOL_RESULT_PLACEHOLDER);
    try expectNotContains(rendered, "12345678");
}

test "transcript budget keeps newest result when it consumes most of the budget" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const messages = [_]provider.Message{
        toolMessage("old", "abcde"),
        toolMessage("mid", "fghij"),
        toolMessage("new", "12345678"),
    };
    // budget 10: newest 8 kept (2 left), older 5-byte results both collapsed
    const rendered = try transcriptWithBudget(arena, &messages, 10);
    const expected = "[tool id=old]\n[tool result]\n[tool id=mid]\n[tool result]\n[tool id=new]\n12345678\n";
    try std.testing.expectEqualStrings(expected, rendered);
}

test "oversized newest tool result leaves budget for older results" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const huge = try repeated(arena, "x", 100);
    const messages = [_]provider.Message{
        toolMessage("old", "abcd"),
        toolMessage("mid", "efgh"),
        toolMessage("new", huge),
    };
    const rendered = try transcriptWithBudget(arena, &messages, 10);
    const expected = "[tool id=old]\nabcd\n[tool id=mid]\nefgh\n[tool id=new]\n[tool result]\n";
    try std.testing.expectEqualStrings(expected, rendered);
}

test "transcript uses the recent tool result budget by default" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(@as(u64, 65_536), RECENT_TOOL_RESULT_BUDGET);
    const huge = try repeated(arena, "y", 65_537);
    const messages = [_]provider.Message{
        toolMessage("old", "keep"),
        toolMessage("new", huge),
    };
    const rendered = try transcript(arena, &messages);
    try std.testing.expectEqualStrings("[tool id=old]\nkeep\n[tool id=new]\n[tool result]\n", rendered);
}

test "rebuild produces summary head then tail and optional continue prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const messages = [_]provider.Message{
        userMessage("u1"),
        assistantMessage("a1"),
        userMessage("u2"),
        assistantMessage("a2"),
    };
    const rebuilt = try rebuild(arena, &messages, 2, "summary", false);
    try std.testing.expectEqual(@as(usize, 4), rebuilt.len);
    try std.testing.expectEqualStrings("user", rebuilt[0].role);
    try std.testing.expectEqualStrings(SUMMARY_QUESTION, rebuilt[0].content);
    try std.testing.expectEqualStrings("assistant", rebuilt[1].role);
    try std.testing.expectEqualStrings("summary", rebuilt[1].content);
    try std.testing.expectEqualStrings("user", rebuilt[2].role);
    try std.testing.expectEqualStrings("u2", rebuilt[2].content);
    try std.testing.expectEqualStrings("assistant", rebuilt[3].role);
    try std.testing.expectEqualStrings("a2", rebuilt[3].content);

    const with_continue = try rebuild(arena, &messages, 1, "summary", true);
    try std.testing.expectEqual(@as(usize, 6), with_continue.len);
    try std.testing.expectEqualStrings(SUMMARY_QUESTION, with_continue[0].content);
    try std.testing.expectEqualStrings("summary", with_continue[1].content);
    try std.testing.expectEqualStrings("a1", with_continue[2].content);
    try std.testing.expectEqualStrings("user", with_continue[5].role);
    try std.testing.expectEqualStrings(CONTINUE_PROMPT, with_continue[5].content);
}

test "rebuild handles no tail, cut boundaries and clamping" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const messages = [_]provider.Message{
        userMessage("u1"),
        assistantMessage("a1"),
    };
    const no_tail = try rebuild(arena, &messages, 2, "summary", false);
    try std.testing.expectEqual(@as(usize, 2), no_tail.len);
    try std.testing.expectEqualStrings("user", no_tail[0].role);
    try std.testing.expectEqualStrings(SUMMARY_QUESTION, no_tail[0].content);
    try std.testing.expectEqualStrings("assistant", no_tail[1].role);
    try std.testing.expectEqualStrings("summary", no_tail[1].content);

    const no_tail_continue = try rebuild(arena, &messages, 2, "summary", true);
    try std.testing.expectEqual(@as(usize, 3), no_tail_continue.len);
    try std.testing.expectEqualStrings("user", no_tail_continue[2].role);
    try std.testing.expectEqualStrings(CONTINUE_PROMPT, no_tail_continue[2].content);

    const from_start = try rebuild(arena, &messages, 0, "summary", false);
    try std.testing.expectEqual(@as(usize, 4), from_start.len);
    try std.testing.expectEqualStrings("u1", from_start[2].content);
    try std.testing.expectEqualStrings("a1", from_start[3].content);
    try std.testing.expect(!hasProgress(0));
    try std.testing.expect(hasProgress(1));

    const clamped = try rebuild(arena, &messages, 99, "summary", false);
    try std.testing.expectEqual(@as(usize, 2), clamped.len);
}

test "summarize sends transcript without tools and returns text and usage" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(5);

    const body =
        \\data: {"choices":[{"delta":{"content":"Sum"}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"mary"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":20}}}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const cfg = testConfig();
    const messages = [_]provider.Message{
        userMessage("first topic"),
        assistantMessage("did work"),
    };
    const result = summarize(arena, cfg, &messages);
    const summary = switch (result) {
        .ok => |s| s,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("Summary", summary.text);
    const usage = summary.usage orelse return error.TestUnexpectedResult;
    try std.testing.expect(usage.input == 80 and usage.output == 10 and usage.cache_read == 20);
    try std.testing.expectEqual(@as(usize, 0), http_client.stubOpenBodyCount());
    const sent = http_client.stubRequests();
    try std.testing.expectEqual(@as(usize, 1), sent.len);
    const sent_body = requestBody(sent[0]);
    try expectContains(sent_body, SUMMARY_SYSTEM);
    try expectContains(sent_body, "first topic");
    try expectContains(sent_body, "did work");
    try expectContains(sent_body, SUMMARY_PROMPT);
    try expectContains(sent_body, "## Todo list");
    try expectContains(sent_body, "\"role\":\"system\"");
    try expectContains(sent_body, "\"role\":\"user\"");
    try expectNotContains(sent_body, "\"tools\"");
}

test "summarize rejects whitespace-only response with NoContent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(5);

    const body =
        \\data: {"choices":[{"delta":{"content":"   "}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":1}}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const cfg = testConfig();
    const messages = [_]provider.Message{userMessage("hello")};
    const result = summarize(arena, cfg, &messages);
    const caught = switch (result) {
        .err => |err| err == .NoContent,
        .ok => false,
    };
    try std.testing.expect(caught);
}

test "summarize rejects tool-call-only response with NoContent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(5);

    const body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{}"}}]}}]}
        \\
        \\data: [DONE]
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, body);
    const cfg = testConfig();
    const messages = [_]provider.Message{userMessage("hello")};
    const result = summarize(arena, cfg, &messages);
    const caught = switch (result) {
        .err => |err| err == .NoContent,
        .ok => false,
    };
    try std.testing.expect(caught);
}

test "summarize propagates provider HTTP errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    http_client.stubReset(3);

    const body = "{\"error\":{\"message\":\"boom\"}}";
    http_client.stubOnPost("/v1/chat/completions", 500, body);
    const cfg = testConfig();
    const messages = [_]provider.Message{userMessage("hello")};
    const result = summarize(arena, cfg, &messages);
    const caught = switch (result) {
        .err => |err| switch (err) {
            .Status => |s| s.status == 500 and std.mem.indexOf(u8, s.body, "boom") != null,
            else => false,
        },
        .ok => false,
    };
    try std.testing.expect(caught);
}

test "compaction prompts mention todo list preservation" {
    try expectContains(SUMMARY_PROMPT, "## Todo list");
    try expectContains(SUMMARY_PROMPT, "repeating it verbatim");
    try expectContains(CONTINUE_PROMPT, "todo_write");
    try expectContains(CONTINUE_PROMPT, "restore it");
}
