//! Small HTTP/SSE client used by the provider module.
//!
//! The production transport is backed by `std.http.Client`; tests use an
//! in-memory stub transport that can be reset between tests. Both expose the
//! same streaming body interface so the provider code is transport agnostic.
//!
//! Ported from the Blood `haha.http` module (client request/response plus an
//! incremental SSE parser).

const std = @import("std");

// ---------------------------------------------------------------------------
// Public request / response types
// ---------------------------------------------------------------------------

pub const Method = enum { POST };

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

fn eq_ci(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

/// Ordered, case-insensitive header collection. Setting an existing header
/// (case-insensitively) replaces its value in place rather than appending a
/// duplicate.
pub const Headers = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayList(Header) = .empty,

    pub fn init(allocator: std.mem.Allocator) Headers {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Headers) void {
        for (self.list.items) |h| {
            self.allocator.free(h.name);
            self.allocator.free(h.value);
        }
        self.list.deinit(self.allocator);
        self.list = .empty;
    }

    pub fn set(self: *Headers, name: []const u8, value: []const u8) !void {
        for (self.list.items) |*h| {
            if (eq_ci(h.name, name)) {
                const v = try self.allocator.dupe(u8, value);
                self.allocator.free(h.value);
                h.value = v;
                return;
            }
        }
        const n = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(n);
        const v = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(v);
        try self.list.append(self.allocator, .{ .name = n, .value = v });
    }

    pub fn get(self: Headers, name: []const u8) ?[]const u8 {
        for (self.list.items) |h| {
            if (eq_ci(h.name, name)) return h.value;
        }
        return null;
    }

    pub fn getAll(self: Headers, name: []const u8, allocator: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (self.list.items) |h| {
            if (eq_ci(h.name, name)) {
                out.append(allocator, h.value) catch return error.OutOfMemory;
            }
        }
        if (out.items.len == 0) return &[_][]const u8{};
        return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
    }

    pub fn items(self: Headers) []const Header {
        return self.list.items;
    }
};

pub const ClientRequest = struct {
    method: Method = .POST,
    url: []const u8,
    headers: Headers,
    body: []const u8,
};

pub const ReadResult = union(enum) {
    chunk: struct {
        data: []const u8,
        done: bool,
    },
    err: []const u8,
};

pub const Body = struct {
    ctx: ?*anyopaque = null,
    read_fn: *const fn (ctx: ?*anyopaque, max: usize) ReadResult,
    close_fn: *const fn (ctx: ?*anyopaque) void,

    pub fn read(self: *Body, max: usize) ReadResult {
        return self.read_fn(self.ctx, max);
    }

    pub fn close(self: *Body) void {
        self.close_fn(self.ctx);
    }
};

pub const OpenedResponse = struct {
    status: u16,
    body: Body,
};

pub const OpenResult = union(enum) {
    ok: OpenedResponse,
    err: []const u8,
};

// ---------------------------------------------------------------------------
// Transport selection
// ---------------------------------------------------------------------------

const Transport = enum { host, stub };

var active_transport: Transport = .host;

/// Initialize the host transport for production use. Called once from main.
pub fn initHost(io: std.Io) void {
    host_io = io;
    stubLock();
    active_transport = .host;
    stubUnlock();
}

pub fn open(allocator: std.mem.Allocator, req: *const ClientRequest) OpenResult {
    stubLock();
    const transport = active_transport;
    stubUnlock();
    return switch (transport) {
        .host => openHost(allocator, req),
        .stub => openStub(allocator, req),
    };
}

// ---------------------------------------------------------------------------
// Host transport (std.http.Client)
// ---------------------------------------------------------------------------

var host_io: ?std.Io = null;

const HostState = struct {
    allocator: std.mem.Allocator,
    client: std.http.Client = undefined,
    request: std.http.Client.Request = undefined,
    request_created: bool = false,
    reader: ?*std.Io.Reader = null,
    /// Buffer used by `std.http` to decode the response body framing (chunked
    /// headers, ...). Kept large so streaming responses decode in useful
    /// pieces instead of tiny fragments.
    transfer_buf: [4 * 1024]u8 = undefined,
    read_buf: [16 * 1024]u8 = undefined,
    extra_headers: []const std.http.Header = &.{},
    extra_owned: bool = false,
    done: bool = false,
    closed: bool = false,
};

fn hostFail(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(allocator, fmt, args) catch "http request failed";
}

fn hostCleanup(state: *HostState) void {
    if (state.request_created) {
        state.request.deinit();
        state.request_created = false;
    }
    state.client.deinit();
    if (state.extra_owned) {
        state.allocator.free(state.extra_headers);
        state.extra_owned = false;
    }
    state.allocator.destroy(state);
}

fn openHost(allocator: std.mem.Allocator, req: *const ClientRequest) OpenResult {
    const io = host_io orelse return .{ .err = "http client not initialized (initHost not called)" };

    const state = allocator.create(HostState) catch return .{ .err = "out of memory" };
    state.allocator = allocator;
    state.client = .{ .allocator = allocator, .io = io };
    state.request_created = false;
    state.reader = null;
    state.extra_headers = &.{};
    state.extra_owned = false;
    state.done = false;
    state.closed = false;

    var standard: std.http.Client.Request.Headers = .{};
    // Request identity encoding so the stream is not compressed.
    standard.accept_encoding = .{ .override = "identity" };

    var extra_list: std.ArrayList(std.http.Header) = .empty;
    for (req.headers.items()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            standard.authorization = .{ .override = h.value };
        } else if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
            standard.content_type = .{ .override = h.value };
        } else if (std.ascii.eqlIgnoreCase(h.name, "host")) {
            standard.host = .{ .override = h.value };
        } else if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
            standard.user_agent = .{ .override = h.value };
        } else if (std.ascii.eqlIgnoreCase(h.name, "connection")) {
            standard.connection = .{ .override = h.value };
        } else if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) {
            standard.accept_encoding = .{ .override = h.value };
        } else {
            extra_list.append(allocator, .{ .name = h.name, .value = h.value }) catch {
                hostCleanup(state);
                return .{ .err = "out of memory" };
            };
        }
    }
    if (extra_list.items.len > 0) {
        state.extra_headers = extra_list.toOwnedSlice(allocator) catch {
            hostCleanup(state);
            return .{ .err = "out of memory" };
        };
        state.extra_owned = true;
    }

    const uri = std.Uri.parse(req.url) catch |err| {
        const msg = hostFail(allocator, "invalid URL '{s}': {s}", .{ req.url, @errorName(err) });
        hostCleanup(state);
        return .{ .err = msg };
    };

    state.request = state.client.request(.POST, uri, .{
        .headers = standard,
        .extra_headers = state.extra_headers,
        // Return redirects to the caller as ordinary responses.
        .redirect_behavior = .unhandled,
    }) catch |err| {
        const msg = hostFail(allocator, "request failed: {s}", .{@errorName(err)});
        hostCleanup(state);
        return .{ .err = msg };
    };
    state.request_created = true;

    state.request.transfer_encoding = .{ .content_length = req.body.len };
    var bw = state.request.sendBodyUnflushed(&.{}) catch |err| {
        const msg = hostFail(allocator, "send request failed: {s}", .{@errorName(err)});
        hostCleanup(state);
        return .{ .err = msg };
    };
    bw.writer.writeAll(req.body) catch |err| {
        const msg = hostFail(allocator, "send request failed: {s}", .{@errorName(err)});
        hostCleanup(state);
        return .{ .err = msg };
    };
    bw.end() catch |err| {
        const msg = hostFail(allocator, "send request failed: {s}", .{@errorName(err)});
        hostCleanup(state);
        return .{ .err = msg };
    };
    state.request.connection.?.flush() catch |err| {
        const msg = hostFail(allocator, "send request failed: {s}", .{@errorName(err)});
        hostCleanup(state);
        return .{ .err = msg };
    };

    var response = state.request.receiveHead(&.{}) catch |err| {
        const msg = hostFail(allocator, "receive response failed: {s}", .{@errorName(err)});
        hostCleanup(state);
        return .{ .err = msg };
    };
    const status: u16 = @intCast(@backingInt(response.head.status));
    state.reader = response.reader(&state.transfer_buf);

    return .{ .ok = .{
        .status = status,
        .body = .{
            .ctx = state,
            .read_fn = hostBodyRead,
            .close_fn = hostBodyClose,
        },
    } };
}

/// Copies at most `out.len` bytes of the data that is *currently available*
/// from `reader` into `out` and returns the copied slice.
///
/// Performs at most one underlying read and never waits for `out` to fill, so
/// streaming responses (SSE) are delivered as soon as the transport has any
/// bytes rather than only once the caller's buffer is full. An empty result
/// means the stream ended (or the transport made no progress).
fn readAvailable(reader: *std.Io.Reader, out: []u8) std.Io.Reader.Error![]const u8 {
    std.debug.assert(out.len > 0);

    // Already-decoded bytes buffered by the transport are returned as-is.
    const buffered = reader.buffered();
    if (buffered.len > 0) {
        const n = @min(buffered.len, out.len);
        @memcpy(out[0..n], buffered[0..n]);
        reader.toss(n);
        return out[0..n];
    }

    var dests: [1][]u8 = .{out};
    const n = try reader.readVec(&dests);
    if (n > 0) return out[0..n];

    // Some readers buffer the data inside `reader` and report zero bytes.
    const refilled = reader.buffered();
    const m = @min(refilled.len, out.len);
    @memcpy(out[0..m], refilled[0..m]);
    reader.toss(m);
    return out[0..m];
}

fn hostBodyRead(ctx: ?*anyopaque, max: usize) ReadResult {
    const state: *HostState = @ptrCast(@alignCast(ctx.?));
    if (state.done or state.closed) return .{ .chunk = .{ .data = "", .done = true } };
    const reader = state.reader orelse return .{ .chunk = .{ .data = "", .done = true } };
    if (max == 0) return .{ .chunk = .{ .data = "", .done = false } };
    const limit = @min(max, state.read_buf.len);
    const chunk = readAvailable(reader, state.read_buf[0..limit]) catch |err| switch (err) {
        error.EndOfStream => {
            state.done = true;
            return .{ .chunk = .{ .data = "", .done = true } };
        },
        error.ReadFailed => {
            state.done = true;
            if (state.request.reader.body_err) |body_err| {
                return .{ .err = hostFail(state.allocator, "failed to read response body: {s}", .{@errorName(body_err)}) };
            }
            return .{ .err = hostFail(state.allocator, "failed to read response body: {s}", .{@errorName(err)}) };
        },
    };
    if (chunk.len == 0) {
        state.done = true;
        return .{ .chunk = .{ .data = "", .done = true } };
    }
    return .{ .chunk = .{ .data = chunk, .done = false } };
}

fn hostBodyClose(ctx: ?*anyopaque) void {
    const state: *HostState = @ptrCast(@alignCast(ctx.?));
    if (state.closed) return;
    state.closed = true;
    hostCleanup(state);
}

// ---------------------------------------------------------------------------
// Stub transport (tests / offline)
// ---------------------------------------------------------------------------

const StubRoute = struct {
    path: []const u8,
    status: u16,
    body: []const u8,
    queue: []const []const u8 = &.{},
    next_index: usize = 0,
};

const StubBodyState = struct {
    data: []const u8,
    chunk_size: usize,
    pos: usize = 0,
    done: bool = false,
    closed: bool = false,
    counted: bool = true,
};

var stub_state_lock = std.atomic.Value(bool).init(false);

fn stubLock() void {
    var spins: usize = 0;
    while (stub_state_lock.swap(true, .acquire)) {
        spins += 1;
        if (spins > 512) {
            std.Thread.yield() catch {};
            spins = 0;
        } else {
            std.atomic.spinLoopHint();
        }
    }
}

fn stubUnlock() void {
    stub_state_lock.store(false, .release);
}

var stub_arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.page_allocator);
var stub_arena_inited: bool = false;
var stub_alloc: std.mem.Allocator = std.heap.page_allocator;
var stub_routes: std.ArrayList(StubRoute) = .empty;
var stub_requests: std.ArrayList(ClientRequest) = .empty;
var stub_chunk_size: usize = 0;
var stub_open_body_count: usize = 0;

/// Switch the active transport to the stub, clear all routes/recorded requests
/// and reset the open-body counter. `chunk_size == 0` yields whole bodies in a
/// single chunk.
pub fn stubReset(chunk_size: usize) void {
    stubLock();
    defer stubUnlock();
    if (stub_arena_inited) stub_arena.deinit();
    stub_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    stub_arena_inited = true;
    stub_alloc = stub_arena.allocator();
    stub_routes = .empty;
    stub_requests = .empty;
    stub_chunk_size = chunk_size;
    stub_open_body_count = 0;
    active_transport = .stub;
}

/// Register (or replace) a POST route. Matching is by `url endsWith path`.
pub fn stubOnPost(path: []const u8, status: u16, body: []const u8) void {
    stubLock();
    defer stubUnlock();
    for (stub_routes.items) |*r| {
        if (std.mem.eql(u8, r.path, path)) {
            const body_copy = stub_alloc.dupe(u8, body) catch return;
            r.status = status;
            r.body = body_copy;
            return;
        }
    }
    const path_copy = stub_alloc.dupe(u8, path) catch return;
    const body_copy = stub_alloc.dupe(u8, body) catch return;
    stub_routes.append(stub_alloc, .{
        .path = path_copy,
        .status = status,
        .body = body_copy,
    }) catch {};
}

/// Register a route that returns successive bodies from `bodies`, repeating
/// the last body once the queue is exhausted.
pub fn stubOnPostQueue(path: []const u8, status: u16, bodies: []const []const u8) void {
    stubLock();
    defer stubUnlock();
    const path_copy = stub_alloc.dupe(u8, path) catch return;
    const queue_copy = stub_alloc.alloc([]const u8, bodies.len) catch return;
    for (bodies, 0..) |body, i| {
        queue_copy[i] = stub_alloc.dupe(u8, body) catch return;
    }
    stub_routes.append(stub_alloc, .{
        .path = path_copy,
        .status = status,
        .body = "",
        .queue = queue_copy,
        .next_index = 0,
    }) catch {};
}

pub fn stubClearRoutes() void {
    stubLock();
    defer stubUnlock();
    stub_routes = .empty;
}

pub fn stubRequestCount() usize {
    stubLock();
    defer stubUnlock();
    return stub_requests.items.len;
}

/// Return all recorded requests. Only valid while no worker threads are
/// running against the stub transport; the returned slice is borrowed.
pub fn stubRequests() []const ClientRequest {
    return stub_requests.items;
}

pub fn stubOpenBodyCount() usize {
    stubLock();
    defer stubUnlock();
    return stub_open_body_count;
}

pub fn stubSetChunkSize(n: usize) void {
    stubLock();
    defer stubUnlock();
    stub_chunk_size = n;
}

fn stubRelease(state: *StubBodyState) void {
    stubLock();
    defer stubUnlock();
    if (state.counted) {
        state.counted = false;
        if (stub_open_body_count > 0) stub_open_body_count -= 1;
    }
}

fn stubBodyRead(ctx: ?*anyopaque, max: usize) ReadResult {
    const state: *StubBodyState = @ptrCast(@alignCast(ctx.?));
    if (state.closed or state.done) return .{ .chunk = .{ .data = "", .done = true } };
    const remaining = state.data[state.pos..];
    if (state.chunk_size == 0) {
        state.pos = state.data.len;
        state.done = true;
        stubRelease(state);
        return .{ .chunk = .{ .data = remaining, .done = true } };
    }
    if (max == 0) return .{ .chunk = .{ .data = "", .done = false } };
    var take = @min(state.chunk_size, remaining.len);
    take = @min(take, max);
    const slice = remaining[0..take];
    state.pos += take;
    const done = state.pos >= state.data.len;
    if (done) {
        state.done = true;
        stubRelease(state);
    }
    return .{ .chunk = .{ .data = slice, .done = done } };
}

fn stubBodyClose(ctx: ?*anyopaque) void {
    const state: *StubBodyState = @ptrCast(@alignCast(ctx.?));
    if (state.closed) return;
    state.closed = true;
    state.done = true;
    stubRelease(state);
}

fn openStub(allocator: std.mem.Allocator, req: *const ClientRequest) OpenResult {
    _ = allocator;
    stubLock();
    defer stubUnlock();

    const url_copy = stub_alloc.dupe(u8, req.url) catch return .{ .err = "out of memory" };
    var rec_headers = Headers.init(stub_alloc);
    for (req.headers.items()) |h| {
        rec_headers.set(h.name, h.value) catch return .{ .err = "out of memory" };
    }
    const body_copy = stub_alloc.dupe(u8, req.body) catch return .{ .err = "out of memory" };
    stub_requests.append(stub_alloc, .{
        .method = req.method,
        .url = url_copy,
        .headers = rec_headers,
        .body = body_copy,
    }) catch return .{ .err = "out of memory" };

    // Find the last route whose path is a suffix of the request URL.
    var route_index: ?usize = null;
    var i = stub_routes.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.endsWith(u8, req.url, stub_routes.items[i].path)) {
            route_index = i;
            break;
        }
    }
    var chosen = StubRoute{ .path = "", .status = 404, .body = "not found" };
    if (route_index) |idx| {
        const route = &stub_routes.items[idx];
        chosen = route.*;
        if (route.queue.len > 0) {
            const qidx = @min(route.next_index, route.queue.len - 1);
            chosen.body = route.queue[qidx];
            route.next_index += 1;
        }
    }

    const state = stub_alloc.create(StubBodyState) catch return .{ .err = "out of memory" };
    state.* = .{
        .data = chosen.body,
        .chunk_size = stub_chunk_size,
        .pos = 0,
        .done = false,
        .closed = false,
        .counted = true,
    };
    stub_open_body_count += 1;
    return .{ .ok = .{
        .status = chosen.status,
        .body = .{
            .ctx = state,
            .read_fn = stubBodyRead,
            .close_fn = stubBodyClose,
        },
    } };
}

// ---------------------------------------------------------------------------
// Server-Sent Events parser
// ---------------------------------------------------------------------------

pub const SseEvent = struct {
    data: []const u8,
};

pub const SseCallback = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, data: []const u8) bool,
};

pub const FeedResult = union(enum) {
    ok: void,
    err: struct {
        at: usize,
        message: []const u8,
    },
};

const MAX_SSE_LINE_BYTES: usize = 1024 * 1024;
const MAX_SSE_EVENT_BYTES: usize = 16 * 1024 * 1024;

fn utf8ErrorOffset(bytes: []const u8) usize {
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return i;
        if (i + n > bytes.len) return i;
        _ = std.unicode.utf8Decode(bytes[i .. i + n]) catch return i;
        i += n;
    }
    return bytes.len;
}

/// Incremental SSE parser. The caller accumulates stream bytes in `buffer`
/// and feeds only the newly appended range `[from, to)`; the parser keeps
/// partial lines across feeds and emits events on blank lines.
pub const SseParser = struct {
    allocator: std.mem.Allocator,
    line_buf: std.ArrayList(u8) = .empty,
    event_buf: std.ArrayList(u8) = .empty,
    has_data: bool = false,
    line_start: usize = 0,
    skip_lf: bool = false,
    stopped: bool = false,

    pub fn init(allocator: std.mem.Allocator) SseParser {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *SseParser) void {
        self.line_buf.deinit(self.allocator);
        self.event_buf.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn feed(
        self: *SseParser,
        buffer: []const u8,
        from: usize,
        to: usize,
        cb: SseCallback,
        allocator: std.mem.Allocator,
    ) FeedResult {
        if (self.stopped) return .{ .ok = {} };
        const end = @min(to, buffer.len);
        if (from >= end) return .{ .ok = {} };
        var i = from;
        // A CRLF pair may be split across feeds; the LF of a completed CR line
        // terminator must not end a second (empty) line.
        if (self.skip_lf) {
            self.skip_lf = false;
            if (buffer[i] == '\n') i += 1;
        }
        if (self.line_buf.items.len == 0) self.line_start = i;

        while (i < end) {
            if (self.stopped) break;
            var term_at: ?usize = null;
            var term_len: usize = 1;
            var j = i;
            while (j < end) : (j += 1) {
                if (buffer[j] == '\n') {
                    term_at = j;
                    term_len = 1;
                    break;
                }
                if (buffer[j] == '\r') {
                    term_at = j;
                    if (j + 1 < end and buffer[j + 1] == '\n') {
                        term_len = 2;
                    } else {
                        term_len = 1;
                        if (j + 1 == end) self.skip_lf = true;
                    }
                    break;
                }
            }
            if (term_at) |pos| {
                if (self.line_buf.items.len + (pos - i) > MAX_SSE_LINE_BYTES) {
                    return .{ .err = .{ .at = self.line_start, .message = "SSE line too long" } };
                }
                self.line_buf.appendSlice(self.allocator, buffer[i..pos]) catch {
                    return .{ .err = .{ .at = self.line_start, .message = "out of memory" } };
                };
                const res = self.processLine(allocator, cb);
                switch (res) {
                    .ok => {},
                    .err => |e| return .{ .err = e },
                }
                self.line_buf.clearRetainingCapacity();
                i = pos + term_len;
                self.line_start = i;
            } else {
                const rest = end - i;
                if (self.line_buf.items.len + rest > MAX_SSE_LINE_BYTES) {
                    return .{ .err = .{ .at = self.line_start, .message = "SSE line too long" } };
                }
                self.line_buf.appendSlice(self.allocator, buffer[i..end]) catch {
                    return .{ .err = .{ .at = self.line_start, .message = "out of memory" } };
                };
                i = end;
            }
        }
        return .{ .ok = {} };
    }

    fn processLine(self: *SseParser, allocator: std.mem.Allocator, cb: SseCallback) FeedResult {
        var line: []const u8 = self.line_buf.items;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];

        if (!std.unicode.utf8ValidateSlice(line)) {
            return .{ .err = .{
                .at = self.line_start + utf8ErrorOffset(line),
                .message = "invalid UTF-8 in SSE stream",
            } };
        }

        if (line.len == 0) {
            if (self.has_data) {
                const data = allocator.dupe(u8, self.event_buf.items) catch {
                    return .{ .err = .{ .at = self.line_start, .message = "out of memory" } };
                };
                const keep_going = cb.call(cb.ctx, data);
                self.event_buf.clearRetainingCapacity();
                self.has_data = false;
                if (!keep_going) self.stopped = true;
            }
            return .{ .ok = {} };
        }

        if (line[0] == ':') return .{ .ok = {} }; // comment

        var field: []const u8 = line;
        var value: []const u8 = "";
        if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
            field = line[0..colon];
            value = line[colon + 1 ..];
            if (value.len > 0 and value[0] == ' ') value = value[1..];
        }

        if (std.mem.eql(u8, field, "data")) {
            if (self.has_data) {
                self.event_buf.append(self.allocator, '\n') catch {
                    return .{ .err = .{ .at = self.line_start, .message = "out of memory" } };
                };
            }
            if (self.event_buf.items.len + value.len > MAX_SSE_EVENT_BYTES) {
                return .{ .err = .{ .at = self.line_start, .message = "SSE event too large" } };
            }
            self.event_buf.appendSlice(self.allocator, value) catch {
                return .{ .err = .{ .at = self.line_start, .message = "out of memory" } };
            };
            self.has_data = true;
        }
        return .{ .ok = {} };
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// Minimal `std.Io.Reader` whose first underlying read yields `data` and whose
/// every later read fails (standing in for a transport that would block waiting
/// for more bytes). Used to prove that the host body reader never issues a
/// second underlying read to fill the caller's buffer.
const FakeReader = struct {
    iface: std.Io.Reader = undefined,
    data: []const u8 = "",
    /// When true, reads after the first return `error.ReadFailed`; otherwise
    /// they return `error.EndOfStream`.
    fail_after_first: bool = true,
    reads: usize = 0,
    buf: [32]u8 = undefined,

    fn init(self: *FakeReader, data: []const u8, fail_after_first: bool) void {
        self.data = data;
        self.fail_after_first = fail_after_first;
        self.reads = 0;
        self.iface = .{
            .vtable = &.{ .stream = stream, .discard = discard, .readVec = readVec },
            .buffer = &self.buf,
            .seek = 0,
            .end = 0,
        };
    }

    fn self_(io_r: *std.Io.Reader) *FakeReader {
        return @alignCast(@fieldParentPtr("iface", io_r));
    }

    fn readVec(io_r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self = self_(io_r);
        self.reads += 1;
        if (self.reads > 1) {
            return if (self.fail_after_first) error.ReadFailed else error.EndOfStream;
        }
        const n = @min(self.data.len, data[0].len);
        @memcpy(data[0][0..n], self.data[0..n]);
        return n;
    }

    fn stream(io_r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        // Never exercised by the host body reader; report the stream as ended.
        _ = io_r;
        _ = w;
        _ = limit;
        return error.EndOfStream;
    }

    fn discard(io_r: *std.Io.Reader, limit: std.Io.Limit) std.Io.Reader.Error!usize {
        _ = io_r;
        _ = limit;
        return error.ReadFailed;
    }
};

test "host body read returns available bytes without filling the buffer" {
    var fake: FakeReader = .{};
    fake.init("data: hi\n\n", true);

    const state = try std.testing.allocator.create(HostState);
    defer std.testing.allocator.destroy(state);
    state.* = .{
        .allocator = std.testing.allocator,
        .reader = &fake.iface,
    };

    // `max == 0` never touches the transport.
    const empty = hostBodyRead(@ptrCast(state), 0);
    try std.testing.expectEqual(@as(usize, 0), fake.reads);
    try std.testing.expectEqualStrings("", empty.chunk.data);
    try std.testing.expect(!empty.chunk.done);

    // A 16 KiB request must still return the few available bytes immediately,
    // i.e. without a follow-up underlying read (the fake would fail it).
    const first = hostBodyRead(@ptrCast(state), 16 * 1024);
    try std.testing.expectEqual(@as(usize, 1), fake.reads);
    try std.testing.expectEqualStrings("data: hi\n\n", first.chunk.data);
    try std.testing.expect(!first.chunk.done);
    try std.testing.expect(!state.done);
}

test "host body read maps end of stream to done" {
    var fake: FakeReader = .{};
    fake.init("", false);

    const state = try std.testing.allocator.create(HostState);
    defer std.testing.allocator.destroy(state);
    state.* = .{
        .allocator = std.testing.allocator,
        .reader = &fake.iface,
    };

    const chunk = hostBodyRead(@ptrCast(state), 16 * 1024);
    try std.testing.expectEqualStrings("", chunk.chunk.data);
    try std.testing.expect(chunk.chunk.done);
    try std.testing.expect(state.done);
}

test "Headers is ordered, case-insensitive, and replaces duplicates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var headers = Headers.init(arena);
    try headers.set("Content-Type", "application/json");
    try headers.set("Authorization", "Bearer first");
    try headers.set("x-custom", "one");
    try headers.set("AUTHORIZATION", "Bearer second");

    try std.testing.expectEqualStrings("Bearer second", headers.get("Authorization").?);
    try std.testing.expectEqualStrings("Bearer second", headers.get("authorization").?);
    try std.testing.expectEqualStrings("application/json", headers.get("content-type").?);
    try std.testing.expect(headers.get("missing") == null);

    const all = try headers.getAll("Authorization", arena);
    try std.testing.expectEqual(@as(usize, 1), all.len);
    try std.testing.expectEqualStrings("Bearer second", all[0]);

    const items = headers.items();
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("Content-Type", items[0].name);
    try std.testing.expectEqualStrings("Authorization", items[1].name);
    try std.testing.expectEqualStrings("x-custom", items[2].name);
}

test "stub transport records requests and streams chunks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    stubReset(3);
    stubOnPost("/v1/chat/completions", 200, "abcdefg");

    var headers = Headers.init(arena);
    try headers.set("Content-Type", "application/json");
    const req = ClientRequest{
        .url = "https://stub.test/v1/chat/completions",
        .headers = headers,
        .body = "{\"x\":1}",
    };
    var opened = switch (open(arena, &req)) {
        .ok => |o| o,
        .err => |e| {
            std.debug.print("stub open failed: {s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(@as(u16, 200), opened.status);
    try std.testing.expectEqual(@as(usize, 1), stubOpenBodyCount());
    try std.testing.expectEqual(@as(usize, 1), stubRequestCount());

    var acc: std.ArrayList(u8) = .empty;
    var done = false;
    while (!done) {
        switch (opened.body.read(16)) {
            .err => return error.TestUnexpectedResult,
            .chunk => |c| {
                try acc.appendSlice(arena, c.data);
                done = c.done;
            },
        }
    }
    try std.testing.expectEqualStrings("abcdefg", acc.items);
    try std.testing.expectEqual(@as(usize, 0), stubOpenBodyCount());
    opened.body.close();
    try std.testing.expectEqual(@as(usize, 0), stubOpenBodyCount());

    const sent = stubRequests();
    try std.testing.expectEqual(@as(usize, 1), sent.len);
    try std.testing.expectEqualStrings("https://stub.test/v1/chat/completions", sent[0].url);
    try std.testing.expectEqualStrings("{\"x\":1}", sent[0].body);
    try std.testing.expectEqualStrings("application/json", sent[0].headers.get("content-type").?);
}

const SseCollect = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList([]const u8) = .empty,

    fn callback(ctx: ?*anyopaque, data: []const u8) bool {
        const self: *SseCollect = @ptrCast(@alignCast(ctx.?));
        const copy = self.allocator.dupe(u8, data) catch return false;
        self.items.append(self.allocator, copy) catch return false;
        return !std.mem.eql(u8, data, "[DONE]");
    }
};

fn driveSse(
    allocator: std.mem.Allocator,
    parser: *SseParser,
    text: []const u8,
    chunk: usize,
    collect: *SseCollect,
) FeedResult {
    var acc: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (pos < text.len) {
        const end = @min(text.len, pos + chunk);
        const from = acc.items.len;
        acc.appendSlice(allocator, text[pos..end]) catch {
            return .{ .err = .{ .at = from, .message = "out of memory" } };
        };
        const res = parser.feed(acc.items, from, acc.items.len, .{
            .ctx = collect,
            .call = SseCollect.callback,
        }, allocator);
        switch (res) {
            .ok => {},
            .err => return res,
        }
        pos = end;
    }
    return .{ .ok = {} };
}

test "SSE parser splits events across chunks including mid-UTF8" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        "data: h\xc3\xa9llo\n\n" ++
        "data: w\xc3\xb6rld\n\n" ++
        "data: [DONE]\n\n" ++
        "data: after\n\n";

    var chunk: usize = 1;
    while (chunk <= 7) : (chunk += 1) {
        var parser = SseParser.init(arena);
        var collect = SseCollect{ .allocator = arena };
        switch (driveSse(arena, &parser, text, chunk, &collect)) {
            .ok => {},
            .err => |e| {
                std.debug.print("unexpected SSE error at {d}: {s}\n", .{ e.at, e.message });
                return error.TestUnexpectedResult;
            },
        }
        try std.testing.expectEqual(@as(usize, 3), collect.items.items.len);
        try std.testing.expectEqualStrings("h\xc3\xa9llo", collect.items.items[0]);
        try std.testing.expectEqualStrings("w\xc3\xb6rld", collect.items.items[1]);
        try std.testing.expectEqualStrings("[DONE]", collect.items.items[2]);
    }
}

test "SSE parser handles CRLF, multiple data lines, comments, and other fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        ": keep-alive comment\r\n" ++
        "event: message\r\n" ++
        "id: 42\r\n" ++
        "retry: 1000\r\n" ++
        "data: first line\r\n" ++
        "data: second line\r\n" ++
        "\r\n" ++
        ": another comment\r\n" ++
        "\r\n" ++
        "data: no-space\r\n" ++
        "\r\n" ++
        "data\r\n" ++
        "\r\n" ++
        "data: [DONE]\r\n" ++
        "\r\n";

    var parser = SseParser.init(arena);
    var collect = SseCollect{ .allocator = arena };
    switch (driveSse(arena, &parser, text, 4, &collect)) {
        .ok => {},
        .err => |e| {
            std.debug.print("unexpected SSE error at {d}: {s}\n", .{ e.at, e.message });
            return error.TestUnexpectedResult;
        },
    }
    try std.testing.expectEqual(@as(usize, 4), collect.items.items.len);
    try std.testing.expectEqualStrings("first line\nsecond line", collect.items.items[0]);
    try std.testing.expectEqualStrings("no-space", collect.items.items[1]);
    try std.testing.expectEqualStrings("", collect.items.items[2]);
    try std.testing.expectEqualStrings("[DONE]", collect.items.items[3]);
}

test "SSE parser buffers partial lines and ignores incomplete events" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = "data: hel";
    const rest = "lo\n\ndata: trailing";

    var parser = SseParser.init(arena);
    var collect = SseCollect{ .allocator = arena };

    switch (driveSse(arena, &parser, first, first.len, &collect)) {
        .ok => {},
        .err => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 0), collect.items.items.len);

    // Feed the continuation while preserving the accumulated buffer.
    var acc: std.ArrayList(u8) = .empty;
    try acc.appendSlice(arena, first);
    const from = acc.items.len;
    try acc.appendSlice(arena, rest);
    switch (parser.feed(acc.items, from, acc.items.len, .{
        .ctx = &collect,
        .call = SseCollect.callback,
    }, arena)) {
        .ok => {},
        .err => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 1), collect.items.items.len);
    try std.testing.expectEqualStrings("hello", collect.items.items[0]);
}

test "SSE parser treats lone CR and CRLF as line endings across chunk splits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "data: a\r\n\r\ndata: b\r\rdata: c\r\n\r\n";
    var chunk: usize = 1;
    while (chunk <= text.len) : (chunk += 1) {
        var parser = SseParser.init(arena);
        var collect = SseCollect{ .allocator = arena };
        switch (driveSse(arena, &parser, text, chunk, &collect)) {
            .ok => {},
            .err => |e| {
                std.debug.print("unexpected SSE error at {d}: {s}\n", .{ e.at, e.message });
                return error.TestUnexpectedResult;
            },
        }
        try std.testing.expectEqual(@as(usize, 3), collect.items.items.len);
        try std.testing.expectEqualStrings("a", collect.items.items[0]);
        try std.testing.expectEqualStrings("b", collect.items.items[1]);
        try std.testing.expectEqualStrings("c", collect.items.items[2]);
    }
}

test "SSE parser reports invalid UTF-8 with the absolute byte offset" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "data: ok\n\ndata: bad\xff\n\n";
    var parser = SseParser.init(arena);
    var collect = SseCollect{ .allocator = arena };
    const res = driveSse(arena, &parser, text, text.len, &collect);
    switch (res) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| {
            try std.testing.expectEqual(@as(usize, 19), e.at);
            try std.testing.expectEqualStrings("invalid UTF-8 in SSE stream", e.message);
        },
    }
    try std.testing.expectEqual(@as(usize, 1), collect.items.items.len);
    try std.testing.expectEqualStrings("ok", collect.items.items[0]);
}

test "stub transport synchronizes concurrent opens and queue indexes" {
    const open_threads = 2;
    const opens_per_thread = 8;
    const total = open_threads * opens_per_thread;
    var bodies_storage: [total][32]u8 = undefined;
    var lens: [total]usize = @splat(0);
    var ok_flags: [open_threads]bool = @splat(true);

    var queue_bodies: [total][]const u8 = undefined;
    var queue_text: [total][16]u8 = undefined;
    for (0..total) |i| {
        const slice = std.fmt.bufPrint(&queue_text[i], "body-{d}", .{i}) catch unreachable;
        queue_bodies[i] = slice;
    }
    stubReset(3);
    stubOnPostQueue("/v1/chat/completions", 200, &queue_bodies);

    const Worker = struct {
        fn run(thread_idx: usize, storage: *[total][32]u8, lengths: *[total]usize, ok: *[open_threads]bool) void {
            const headers = Headers.init(std.heap.page_allocator);
            const req = ClientRequest{
                .url = "https://stub.test/v1/chat/completions",
                .headers = headers,
                .body = "{}",
            };
            var i: usize = 0;
            while (i < opens_per_thread) : (i += 1) {
                var opened = switch (open(std.heap.page_allocator, &req)) {
                    .ok => |o| o,
                    .err => {
                        ok[thread_idx] = false;
                        return;
                    },
                };
                var len: usize = 0;
                var done = false;
                while (!done) {
                    switch (opened.body.read(16)) {
                        .err => {
                            ok[thread_idx] = false;
                            return;
                        },
                        .chunk => |c| {
                            const n = @min(c.data.len, storage[0].len - len);
                            @memcpy(storage[thread_idx * opens_per_thread + i][len .. len + n], c.data[0..n]);
                            len += n;
                            done = c.done;
                        },
                    }
                }
                lengths[thread_idx * opens_per_thread + i] = len;
                opened.body.close();
            }
        }
    };
    var threads: [open_threads]std.Thread = undefined;
    for (0..open_threads) |t| {
        threads[t] = try std.Thread.spawn(.{}, Worker.run, .{ t, &bodies_storage, &lens, &ok_flags });
    }
    for (threads) |t| t.join();
    for (ok_flags) |ok| try std.testing.expect(ok);
    try std.testing.expectEqual(@as(usize, total), stubRequestCount());
    try std.testing.expectEqual(@as(usize, 0), stubOpenBodyCount());
    var seen: [total]bool = @splat(false);
    for (0..total) |i| {
        const body = bodies_storage[i][0..lens[i]];
        try std.testing.expect(std.mem.startsWith(u8, body, "body-"));
        const idx = std.fmt.parseInt(usize, body["body-".len..], 10) catch return error.TestUnexpectedResult;
        try std.testing.expect(idx < total);
        try std.testing.expect(!seen[idx]);
        seen[idx] = true;
    }
}
