//! Janet runtime wrapper: C shim bindings, protected eval/call, JSON
//! conversions, and deterministic canonical JSON serialization.

const std = @import("std");

pub const Value = u64;

pub const T_NUMBER: c_int = 0;
pub const T_NIL: c_int = 1;
pub const T_BOOLEAN: c_int = 2;
pub const T_FIBER: c_int = 3;
pub const T_STRING: c_int = 4;
pub const T_SYMBOL: c_int = 5;
pub const T_KEYWORD: c_int = 6;
pub const T_ARRAY: c_int = 7;
pub const T_TUPLE: c_int = 8;
pub const T_TABLE: c_int = 9;
pub const T_STRUCT: c_int = 10;
pub const T_BUFFER: c_int = 11;
pub const T_FUNCTION: c_int = 12;
pub const T_CFUNCTION: c_int = 13;
pub const T_ABSTRACT: c_int = 14;
pub const T_POINTER: c_int = 15;

pub const HostFn = *const fn (
    ctx: ?*anyopaque,
    index: i32,
    argc: i32,
    argv: ?[*]const Value,
    out: *Value,
    errbuf: [*]u8,
    errcap: usize,
) callconv(.c) c_int;

pub const shim = struct {
    pub extern fn jshim_init() c_int;
    pub extern fn jshim_deinit() void;
    pub extern fn jshim_interrupt() void;
    pub extern fn jshim_current_vm() ?*anyopaque;
    pub extern fn jshim_interrupt_vm(vm: ?*anyopaque) void;
    pub extern fn jshim_interrupt_vm_active(vm: ?*anyopaque) void;
    pub extern fn jshim_expire_active_interrupts() void;
    pub extern fn jshim_vm_snapshot_new() ?*anyopaque;
    pub extern fn jshim_vm_snapshot_free(snapshot: ?*anyopaque) void;
    pub extern fn jshim_vm_store(snapshot: ?*anyopaque) void;
    pub extern fn jshim_vm_load(snapshot: ?*const anyopaque) void;
    pub extern fn jshim_gc_block_count() usize;
    pub extern fn jshim_core_env() Value;
    pub extern fn jshim_env_set(env: Value, name: [*:0]const u8, value: Value) void;
    pub extern fn jshim_env_set_host(env: Value, name: [*:0]const u8, index: i32) void;
    pub extern fn jshim_type(value: Value) c_int;
    pub extern fn jshim_is_truthy(value: Value) c_int;
    pub extern fn jshim_bool(value: Value) c_int;
    pub extern fn jshim_number(value: Value) f64;
    pub extern fn jshim_bytes_len(value: Value) i32;
    pub extern fn jshim_bytes_ptr(value: Value) ?[*]const u8;
    pub extern fn jshim_nil() Value;
    pub extern fn jshim_true() Value;
    pub extern fn jshim_false() Value;
    pub extern fn jshim_bool_val(value: c_int) Value;
    pub extern fn jshim_number_val(value: f64) Value;
    pub extern fn jshim_s64_val(value: i64) Value;
    pub extern fn jshim_u64_val(value: u64) Value;
    pub extern fn jshim_string(data: ?[*]const u8, len: i32) Value;
    pub extern fn jshim_keyword(data: ?[*]const u8, len: i32) Value;
    pub extern fn jshim_symbol(data: ?[*]const u8, len: i32) Value;
    pub extern fn jshim_array_new(capacity: i32) Value;
    pub extern fn jshim_array_push(array: Value, value: Value) Value;
    pub extern fn jshim_tuple_new(values: ?[*]const Value, count: i32) Value;
    pub extern fn jshim_table_new(capacity: i32) Value;
    pub extern fn jshim_table_put(table: Value, key: Value, value: Value) void;
    pub extern fn jshim_table_get(table: Value, key: Value) Value;
    pub extern fn jshim_struct_new(keys: ?[*]const Value, values: ?[*]const Value, count: i32) Value;
    pub extern fn jshim_struct_get(st: Value, key: Value) Value;
    pub extern fn jshim_len(value: Value) i32;
    pub extern fn jshim_getindex(value: Value, index: i32) Value;
    pub extern fn jshim_dict_next(value: Value, cursor: *i32, key: *Value, value_out: *Value) c_int;
    pub extern fn jshim_identity(value: Value) u64;
    pub extern fn jshim_int_type(value: Value) c_int;
    pub extern fn jshim_s64(value: Value) i64;
    pub extern fn jshim_u64(value: Value) u64;
    pub extern fn jshim_gclock() i32;
    pub extern fn jshim_gcunlock(handle: i32) void;
    pub extern fn jshim_gcroot(value: Value) void;
    pub extern fn jshim_gcunroot(value: Value) void;
    pub extern fn jshim_eval(env: Value, bytes: ?[*]const u8, len: i32, source: ?[*:0]const u8, out: *Value) c_int;
    pub extern fn jshim_call(fn_value: Value, argc: i32, argv: ?[*]const Value, out: *Value) c_int;
    pub extern fn jshim_to_string(value: Value) Value;
    pub extern fn jshim_set_host_dispatch(fn_ptr: ?HostFn, ctx: ?*anyopaque) void;
};

pub fn typeOf(value: Value) c_int {
    return shim.jshim_type(value);
}

pub fn gcBlockCount() usize {
    return shim.jshim_gc_block_count();
}

pub fn interrupt() void {
    shim.jshim_interrupt();
}

pub fn interruptVm(handle: ?*anyopaque) void {
    shim.jshim_interrupt_vm(handle);
}

pub fn isType(value: Value, t: c_int) bool {
    return typeOf(value) == t;
}

pub fn isTruthy(value: Value) bool {
    return shim.jshim_is_truthy(value) != 0;
}

pub fn bytes(value: Value) []const u8 {
    const len_i = shim.jshim_bytes_len(value);
    if (len_i <= 0) return "";
    const ptr = shim.jshim_bytes_ptr(value) orelse return "";
    return ptr[0..@intCast(len_i)];
}

pub fn keyword(text: []const u8) Value {
    const ptr: ?[*]const u8 = if (text.len == 0) null else text.ptr;
    return shim.jshim_keyword(ptr, @intCast(text.len));
}

pub fn string(text: []const u8) Value {
    const ptr: ?[*]const u8 = if (text.len == 0) null else text.ptr;
    return shim.jshim_string(ptr, @intCast(text.len));
}

pub fn symbol(text: []const u8) Value {
    const ptr: ?[*]const u8 = if (text.len == 0) null else text.ptr;
    return shim.jshim_symbol(ptr, @intCast(text.len));
}

pub fn number(value: f64) Value {
    return shim.jshim_number_val(value);
}

pub fn boolean(value: bool) Value {
    return if (value) shim.jshim_true() else shim.jshim_false();
}

pub const EvalResult = union(enum) {
    ok: Value,
    err: []const u8,
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    env: Value,
    snapshot: ?*anyopaque = null,
    active: bool = false,
    lock_held: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    state_held: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    owner_thread: ?std.Thread.Id = null,
    depth: usize = 0,
    active_handle: usize = 0,
    active_ops: usize = 0,
    pending_interrupt: bool = false,

    pub fn init(allocator: std.mem.Allocator) !Runtime {
        if (shim.jshim_init() != 0) return error.JanetInitFailed;
        var runtime = Runtime{
            .allocator = allocator,
            .env = 0,
            .active = false,
        };
        const snapshot = shim.jshim_vm_snapshot_new() orelse {
            shim.jshim_deinit();
            return error.OutOfMemory;
        };
        runtime.snapshot = snapshot;
        errdefer {
            shim.jshim_deinit();
            shim.jshim_vm_snapshot_free(snapshot);
        }
        const env = shim.jshim_core_env();
        shim.jshim_gcroot(env);
        runtime.env = env;
        shim.jshim_vm_store(snapshot);
        runtime.active = true;
        runtime.sanitize() catch return error.JanetSanitizeFailed;
        return runtime;
    }

    pub fn deinit(self: *Runtime) void {
        if (!self.active) return;
        self.enter();
        shim.jshim_gcunroot(self.env);
        shim.jshim_deinit();
        self.setActiveHandle(0);
        self.depth = 0;
        self.owner_thread = null;
        if (self.snapshot) |snapshot| shim.jshim_vm_snapshot_free(snapshot);
        self.snapshot = null;
        self.active = false;
        self.env = 0;
        self.lock_held.store(false, .release);
    }

    fn lockSpin(self: *Runtime) void {
        var spins: usize = 0;
        while (self.lock_held.swap(true, .acquire)) {
            spins += 1;
            if (spins > 512) {
                std.Thread.yield() catch {};
                spins = 0;
            } else {
                std.atomic.spinLoopHint();
            }
        }
    }

    fn unlockSpin(self: *Runtime) void {
        self.lock_held.store(false, .release);
    }

    fn lockState(self: *Runtime) void {
        while (self.state_held.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn unlockState(self: *Runtime) void {
        self.state_held.store(false, .release);
    }

    fn setActiveHandle(self: *Runtime, handle: usize) void {
        self.lockState();
        self.active_handle = handle;
        self.unlockState();
    }

    /// Make this runtime's VM available on the current thread. Reentrant for
    /// the owning thread; serializes use from different threads while allowing
    /// distinct runtimes to execute concurrently on separate threads.
    pub fn enter(self: *Runtime) void {
        const tid = std.Thread.getCurrentId();
        if (self.depth > 0) {
            if (self.owner_thread) |owner| {
                if (owner == tid) {
                    self.depth += 1;
                    return;
                }
            }
        }
        self.lockSpin();
        self.owner_thread = tid;
        self.depth = 1;
        shim.jshim_vm_load(self.snapshot);
        const handle_ptr = shim.jshim_current_vm();
        const handle: usize = if (handle_ptr) |p| @intFromPtr(p) else 0;
        var deliver_interrupt = false;
        self.lockState();
        self.active_handle = handle;
        if (self.pending_interrupt) {
            self.pending_interrupt = false;
            deliver_interrupt = true;
        }
        self.unlockState();
        if (deliver_interrupt and handle != 0) shim.jshim_interrupt_vm(handle_ptr);
    }

    pub fn exit(self: *Runtime) void {
        if (self.depth == 0) return;
        self.depth -= 1;
        if (self.depth > 0) return;
        self.owner_thread = null;
        self.setActiveHandle(0);
        if (self.active) shim.jshim_vm_store(self.snapshot);
        self.unlockSpin();
    }

    fn beginOp(self: *Runtime) void {
        self.lockState();
        self.active_ops += 1;
        self.unlockState();
    }

    fn endOp(self: *Runtime) void {
        self.lockState();
        self.active_ops -|= 1;
        // Once no operation is running, active-only interrupts that were never
        // consumed must not leak into the snapshot and the next operation.
        // Interrupts queued with interrupt() are left pending.
        if (self.active_ops == 0) shim.jshim_expire_active_interrupts();
        self.unlockState();
    }

    fn sanitize(self: *Runtime) !void {
        const source =
            \\(def os/exit (fn [& _] (error "os/exit is disabled in haha tools")))
            \\(def os/execute (fn [& _] (error "os/execute is disabled in haha tools; use haha/run instead")))
            \\(def os/shell (fn [& _] (error "os/shell is disabled in haha tools; use haha/run instead")))
            \\(def os/spawn (fn [& _] (error "os/spawn is disabled in haha tools; use haha/run instead")))
            \\
        ;
        switch (self.eval(source, "<haha-sanitize>")) {
            .ok => {},
            .err => return error.SanitizeFailed,
        }
    }

    pub fn root(self: *Runtime, value: Value) void {
        self.enter();
        defer self.exit();
        shim.jshim_gcroot(value);
    }

    pub fn unroot(self: *Runtime, value: Value) void {
        self.enter();
        defer self.exit();
        shim.jshim_gcunroot(value);
    }

    /// Interrupt this runtime's interpreter loop from any thread. If the
    /// runtime is idle the interrupt is delivered at the next entry.
    pub fn interrupt(self: *Runtime) void {
        self.lockState();
        defer self.unlockState();
        if (self.active_handle != 0) {
            const ptr: *anyopaque = @ptrFromInt(self.active_handle);
            shim.jshim_interrupt_vm(ptr);
        } else {
            self.pending_interrupt = true;
        }
    }

    /// Interrupt an eval/call currently executing on this runtime without
    /// leaving a pending interrupt for a later operation.
    pub fn interruptActive(self: *Runtime) void {
        self.lockState();
        defer self.unlockState();
        if (self.active_handle != 0 and self.active_ops > 0) {
            const ptr: *anyopaque = @ptrFromInt(self.active_handle);
            shim.jshim_interrupt_vm_active(ptr);
        }
    }

    pub fn valueToOwnedString(self: *Runtime, value: Value) ![]u8 {
        self.enter();
        defer self.exit();
        const str_value = shim.jshim_to_string(value);
        const slice = bytes(str_value);
        return self.allocator.dupe(u8, slice);
    }

    pub fn eval(self: *Runtime, source: []const u8, source_name: []const u8) EvalResult {
        const name_z = self.allocator.dupeSentinel(u8, source_name, 0) catch return .{ .err = "out of memory" };
        self.enter();
        defer self.exit();
        const ptr: ?[*]const u8 = if (source.len == 0) null else source.ptr;
        var out: Value = shim.jshim_nil();
        self.beginOp();
        defer self.endOp();
        const status = shim.jshim_eval(self.env, ptr, @intCast(source.len), name_z.ptr, &out);
        if (status == 0) return .{ .ok = out };
        shim.jshim_gcroot(out);
        defer shim.jshim_gcunroot(out);
        const message = self.valueToOwnedString(out) catch return .{ .err = "out of memory" };
        return .{ .err = message };
    }

    pub fn call(self: *Runtime, function: Value, args: []const Value) EvalResult {
        self.enter();
        defer self.exit();
        var out: Value = shim.jshim_nil();
        const argv: ?[*]const Value = if (args.len == 0) null else args.ptr;
        self.beginOp();
        defer self.endOp();
        const status = shim.jshim_call(function, @intCast(args.len), argv, &out);
        if (status == 0) return .{ .ok = out };
        shim.jshim_gcroot(out);
        defer shim.jshim_gcunroot(out);
        const message = self.valueToOwnedString(out) catch return .{ .err = "out of memory" };
        return .{ .err = message };
    }
};

// ---------------------------------------------------------------------------
// JSON <-> Janet conversion
// ---------------------------------------------------------------------------

const SAFE_INT_MIN: i64 = -9007199254740992;
const SAFE_INT_MAX: i64 = 9007199254740992;

fn integerToJanet(value: i64) Value {
    if (value >= SAFE_INT_MIN and value <= SAFE_INT_MAX) {
        return shim.jshim_number_val(@floatFromInt(value));
    }
    return shim.jshim_s64_val(value);
}

fn numberStringToJanet(text: []const u8) !Value {
    if (std.fmt.parseInt(i64, text, 10)) |value| {
        return integerToJanet(value);
    } else |_| {}
    if (std.mem.indexOfAny(u8, text, ".eE") == null) {
        if (std.fmt.parseInt(u64, text, 10)) |value| {
            return shim.jshim_u64_val(value);
        } else |_| return error.NumberOutOfRange;
    }
    const value = std.fmt.parseFloat(f64, text) catch return error.InvalidNumber;
    if (!std.math.isFinite(value)) return error.NumberOutOfRange;
    return shim.jshim_number_val(value);
}

pub fn jsonToJanet(allocator: std.mem.Allocator, value: std.json.Value) !Value {
    const lock = shim.jshim_gclock();
    defer shim.jshim_gcunlock(lock);
    return jsonToJanetInner(allocator, value);
}

fn jsonToJanetInner(allocator: std.mem.Allocator, value: std.json.Value) !Value {
    return switch (value) {
        .null => keyword("null"),
        .bool => |b| if (b) shim.jshim_true() else shim.jshim_false(),
        .integer => |i| integerToJanet(i),
        .float => |f| shim.jshim_number_val(f),
        .number_string => |s| try numberStringToJanet(s),
        .string => |s| string(s),
        .array => |arr| blk: {
            var vals = try allocator.alloc(Value, arr.items.len);
            defer allocator.free(vals);
            for (arr.items, 0..) |item, i| {
                vals[i] = try jsonToJanetInner(allocator, item);
            }
            const ptr: ?[*]const Value = if (vals.len == 0) null else vals.ptr;
            break :blk shim.jshim_tuple_new(ptr, @intCast(vals.len));
        },
        .object => |obj| blk: {
            const count = obj.count();
            var keys = try allocator.alloc(Value, count);
            defer allocator.free(keys);
            var vals = try allocator.alloc(Value, count);
            defer allocator.free(vals);
            var i: usize = 0;
            var it = obj.iterator();
            while (it.next()) |entry| : (i += 1) {
                keys[i] = keyword(entry.key_ptr.*);
                vals[i] = try jsonToJanetInner(allocator, entry.value_ptr.*);
            }
            const kptr: ?[*]const Value = if (count == 0) null else keys.ptr;
            const vptr: ?[*]const Value = if (count == 0) null else vals.ptr;
            break :blk shim.jshim_struct_new(kptr, vptr, @intCast(count));
        },
    };
}

pub fn janetToJson(allocator: std.mem.Allocator, value: Value) !std.json.Value {
    var active = std.AutoHashMap(u64, void).init(allocator);
    defer active.deinit();
    return janetToJsonInner(allocator, value, &active);
}

fn keyToString(allocator: std.mem.Allocator, key: Value) ![]u8 {
    const t = typeOf(key);
    if (t == T_STRING or t == T_KEYWORD or t == T_SYMBOL or t == T_BUFFER) {
        return allocator.dupe(u8, bytes(key));
    }
    const str_value = shim.jshim_to_string(key);
    return allocator.dupe(u8, bytes(str_value));
}

fn enterContainer(active: *std.AutoHashMap(u64, void), value: Value) !?u64 {
    const id = shim.jshim_identity(value);
    if (id == 0) return null;
    if (active.contains(id)) return error.CyclicContainer;
    try active.put(id, {});
    return id;
}

fn leaveContainer(active: *std.AutoHashMap(u64, void), id: ?u64) void {
    if (id) |container_id| _ = active.remove(container_id);
}

fn janetToJsonInner(
    allocator: std.mem.Allocator,
    value: Value,
    active: *std.AutoHashMap(u64, void),
) anyerror!std.json.Value {
    const t = typeOf(value);
    switch (t) {
        T_NIL => return .null,
        T_BOOLEAN => return .{ .bool = shim.jshim_bool(value) != 0 },
        T_NUMBER => {
            const n = shim.jshim_number(value);
            if (std.math.isFinite(n) and n == @trunc(n) and
                n >= -9007199254740992.0 and n <= 9007199254740992.0)
            {
                return .{ .integer = @intFromFloat(n) };
            }
            return .{ .float = n };
        },
        T_KEYWORD => {
            const raw = bytes(value);
            if (std.mem.eql(u8, raw, "null")) return .null;
            return .{ .string = try allocator.dupe(u8, raw) };
        },
        T_STRING, T_SYMBOL, T_BUFFER => return .{ .string = try allocator.dupe(u8, bytes(value)) },
        T_ABSTRACT => {
            switch (shim.jshim_int_type(value)) {
                1 => return .{ .integer = shim.jshim_s64(value) },
                2 => {
                    const u = shim.jshim_u64(value);
                    if (u <= std.math.maxInt(i64)) return .{ .integer = @intCast(u) };
                    return .{ .number_string = try std.fmt.allocPrint(allocator, "{d}", .{u}) };
                },
                else => {},
            }
            const str_value = shim.jshim_to_string(value);
            return .{ .string = try allocator.dupe(u8, bytes(str_value)) };
        },
        T_ARRAY, T_TUPLE => {
            const container_id = try enterContainer(active, value);
            defer leaveContainer(active, container_id);
            const len_i = shim.jshim_len(value);
            const len: usize = if (len_i > 0) @intCast(len_i) else 0;
            var arr = std.json.Array.init(allocator);
            try arr.ensureTotalCapacity(len);
            for (0..len) |i| {
                const item = shim.jshim_getindex(value, @intCast(i));
                try arr.append(try janetToJsonInner(allocator, item, active));
            }
            return .{ .array = arr };
        },
        T_TABLE, T_STRUCT => {
            const container_id = try enterContainer(active, value);
            defer leaveContainer(active, container_id);
            var obj: std.json.ObjectMap = .empty;
            var cursor: i32 = 0;
            var key: Value = 0;
            var val: Value = 0;
            while (shim.jshim_dict_next(value, &cursor, &key, &val) != 0) {
                const key_text = try keyToString(allocator, key);
                const json_val = try janetToJsonInner(allocator, val, active);
                try obj.put(allocator, key_text, json_val);
            }
            return .{ .object = obj };
        },
        else => {
            const str_value = shim.jshim_to_string(value);
            return .{ .string = try allocator.dupe(u8, bytes(str_value)) };
        },
    }
}

// ---------------------------------------------------------------------------
// Deterministic canonical JSON serialization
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

fn keyPriority(key: []const u8) u8 {
    if (std.mem.eql(u8, key, "type")) return 0;
    if (std.mem.eql(u8, key, "properties")) return 1;
    if (std.mem.eql(u8, key, "required")) return 2;
    return 3;
}

fn lessThanJsonKey(_: void, a: []const u8, b: []const u8) bool {
    const pa = keyPriority(a);
    const pb = keyPriority(b);
    if (pa != pb) return pa < pb;
    return std.mem.order(u8, a, b) == .lt;
}

fn appendCanonicalJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: std.json.Value) !void {
    switch (value) {
        .null => try out.appendSlice(allocator, "null"),
        .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .integer => |i| {
            const text = try std.fmt.allocPrint(allocator, "{d}", .{i});
            try out.appendSlice(allocator, text);
        },
        .float => |f| {
            if (!std.math.isFinite(f)) {
                try out.appendSlice(allocator, "null");
            } else {
                const text = try std.fmt.allocPrint(allocator, "{d}", .{f});
                try out.appendSlice(allocator, text);
            }
        },
        .number_string => |s| try out.appendSlice(allocator, s),
        .string => |s| try appendJsonString(out, allocator, s),
        .array => |arr| {
            try out.append(allocator, '[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try out.append(allocator, ',');
                try appendCanonicalJson(out, allocator, item);
            }
            try out.append(allocator, ']');
        },
        .object => |obj| {
            const count = obj.count();
            var keys = try allocator.alloc([]const u8, count);
            const obj_keys = obj.keys();
            for (obj_keys, 0..) |k, i| keys[i] = k;
            std.mem.sort([]const u8, keys, {}, lessThanJsonKey);
            try out.append(allocator, '{');
            for (keys, 0..) |key, i| {
                if (i > 0) try out.append(allocator, ',');
                try appendJsonString(out, allocator, key);
                try out.append(allocator, ':');
                const val = obj.get(key) orelse .null;
                try appendCanonicalJson(out, allocator, val);
            }
            try out.append(allocator, '}');
        },
    }
}

pub fn encodeCanonicalJson(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendCanonicalJson(&out, allocator, value);
    return out.toOwnedSlice(allocator);
}

pub fn janetToCanonicalJson(allocator: std.mem.Allocator, value: Value) ![]u8 {
    const json = try janetToJson(allocator, value);
    return encodeCanonicalJson(allocator, json);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "janet json roundtrip and keyword keys" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = try Runtime.init(arena);
    defer rt.deinit();

    const input_json =
        \\{"command":"ls","n":3,"flag":true,"items":[1,"x"],"nested":{"a":null}}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, input_json, .{});
    const value = try jsonToJanet(arena, parsed.value);
    rt.root(value);
    defer rt.unroot(value);

    const kw = keyword("command");
    const cmd = shim.jshim_struct_get(value, kw);
    try std.testing.expectEqual(T_STRING, typeOf(cmd));
    try std.testing.expectEqualStrings("ls", bytes(cmd));

    const output = try janetToCanonicalJson(arena, value);
    try std.testing.expectEqualStrings(
        "{\"command\":\"ls\",\"flag\":true,\"items\":[1,\"x\"],\"n\":3,\"nested\":{\"a\":null}}",
        output,
    );
}

test "janet reverse conversion handles table arrays and primitives" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = try Runtime.init(arena);
    defer rt.deinit();

    const source =
        \\(def t @{:name "x" :values @[1 2] :flag false :none nil :empty :null})
        \\t
    ;
    const result = rt.eval(source, "test.janet");
    const value = switch (result) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    rt.root(value);
    defer rt.unroot(value);
    const output = try janetToCanonicalJson(arena, value);
    try std.testing.expectEqualStrings(
        "{\"empty\":null,\"flag\":false,\"name\":\"x\",\"values\":[1,2]}",
        output,
    );
}

test "janet canonical schema serialization matches provider payload order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = try Runtime.init(arena);
    defer rt.deinit();

    const schema_a =
        \\{"required":["command"],"properties":{"command":{"description":"The shell command to execute.","type":"string"}},"type":"object"}
    ;
    const schema_b =
        \\{"type":"object","properties":{"command":{"type":"string","description":"The shell command to execute."}},"required":["command"]}
    ;
    const expected =
        "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"The shell command to execute.\"}},\"required\":[\"command\"]}";
    for ([_][]const u8{ schema_a, schema_b }) |schema| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, schema, .{});
        const val = try jsonToJanet(arena, parsed.value);
        try std.testing.expectEqualStrings(expected, try janetToCanonicalJson(arena, val));
    }
}

test "janet json preserves integers beyond double precision" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = try Runtime.init(arena);
    defer rt.deinit();

    const input_json = "{\"id\":9007199254740993,\"min\":-9007199254740993}";
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, input_json, .{});
    const value = try jsonToJanet(arena, parsed.value);
    rt.root(value);
    defer rt.unroot(value);

    const id = shim.jshim_struct_get(value, keyword("id"));
    try std.testing.expectEqual(T_ABSTRACT, typeOf(id));
    try std.testing.expectEqual(@as(c_int, 1), shim.jshim_int_type(id));
    try std.testing.expectEqual(@as(i64, 9007199254740993), shim.jshim_s64(id));
    try std.testing.expectEqualStrings(input_json, try janetToCanonicalJson(arena, value));

    const min_res = rt.eval("(int/s64 \"-9007199254740993\")", "test.janet");
    const min_value = switch (min_res) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    const min_json = try janetToJson(arena, min_value);
    try std.testing.expectEqual(@as(i64, -9007199254740993), min_json.integer);

    const u64_json = "{\"v\":18446744073709551615}";
    const u64_parsed = try std.json.parseFromSlice(std.json.Value, arena, u64_json, .{});
    const u64_value = try jsonToJanet(arena, u64_parsed.value);
    rt.root(u64_value);
    defer rt.unroot(u64_value);
    try std.testing.expectEqualStrings(u64_json, try janetToCanonicalJson(arena, u64_value));

    const too_large = try std.json.parseFromSlice(
        std.json.Value,
        arena,
        "{\"v\":999999999999999999999999999999}",
        .{},
    );
    try std.testing.expectError(error.NumberOutOfRange, jsonToJanet(arena, too_large.value));
}

test "janet json rejects cyclic containers and allows shared acyclic values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = try Runtime.init(arena);
    defer rt.deinit();

    const cyclic_array = switch (rt.eval("(let [a @[1]] (array/push a a) a)", "test.janet")) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectError(error.CyclicContainer, janetToJson(arena, cyclic_array));

    const cyclic_table = switch (rt.eval("(let [t @{}] (put t :self t) t)", "test.janet")) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectError(error.CyclicContainer, janetToJson(arena, cyclic_table));

    const shared = switch (rt.eval("(let [x @[1 2]] [x x])", "test.janet")) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("[[1,2],[1,2]]", try janetToCanonicalJson(arena, shared));
}

test "janet interrupt stops a running handler" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = try Runtime.init(arena);
    defer rt.deinit();

    const loop_fn = switch (rt.eval("(fn [] (while true nil))", "test.janet")) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    rt.root(loop_fn);
    defer rt.unroot(loop_fn);

    const Worker = struct {
        fn run(runtime: *Runtime, function: Value, out: *EvalResult) void {
            out.* = runtime.call(function, &.{});
        }
    };
    var result: EvalResult = .{ .err = "" };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &rt, loop_fn, &result });
    rt.interrupt();
    thread.join();

    switch (result) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try std.testing.expectEqualStrings("interrupted", message),
    }
}

test "janet protected eval returns error text and remains usable" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = try Runtime.init(arena);
    defer rt.deinit();

    const runtime_err = rt.eval("(error \"boom\")", "test.janet");
    switch (runtime_err) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try std.testing.expectEqualStrings("boom", message),
    }

    const parse_err = rt.eval("(+ 1", "test.janet");
    switch (parse_err) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try std.testing.expect(std.mem.indexOf(u8, message, "parse error") != null),
    }

    const compile_err = rt.eval("(defn)", "test.janet");
    switch (compile_err) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try std.testing.expect(std.mem.indexOf(u8, message, "compile error") != null),
    }

    const ok = rt.eval("(+ 1 2)", "test.janet");
    switch (ok) {
        .ok => |value| {
            try std.testing.expectEqual(T_NUMBER, typeOf(value));
            try std.testing.expectEqual(@as(f64, 3), shim.jshim_number(value));
        },
        .err => return error.TestUnexpectedResult,
    }
}

test "janet core restrictions block exit and subprocess helpers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = try Runtime.init(arena);
    defer rt.deinit();

    const exit_res = rt.eval("(os/exit 7)", "test.janet");
    switch (exit_res) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try std.testing.expect(std.mem.indexOf(u8, message, "os/exit is disabled") != null),
    }
    for ([_][]const u8{
        "(os/execute [\"true\"])",
        "(os/shell \"true\")",
        "(os/spawn [\"true\"])",
    }) |source| {
        const res = rt.eval(source, "test.janet");
        switch (res) {
            .ok => return error.TestUnexpectedResult,
            .err => |message| try std.testing.expect(std.mem.indexOf(u8, message, "haha/run") != null),
        }
    }
    const ok = rt.eval("(+ 2 2)", "test.janet");
    switch (ok) {
        .ok => |value| try std.testing.expectEqual(@as(f64, 4), shim.jshim_number(value)),
        .err => return error.TestUnexpectedResult,
    }
}

test "janet idle interruptActive does not queue an interrupt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = try Runtime.init(arena);
    defer rt.deinit();

    switch (rt.eval("(+ 1 1)", "test.janet")) {
        .ok => {},
        .err => return error.TestUnexpectedResult,
    }
    rt.interruptActive();
    const res = rt.eval("(+ 2 2)", "test.janet");
    switch (res) {
        .ok => |value| try std.testing.expectEqual(@as(f64, 4), shim.jshim_number(value)),
        .err => return error.TestUnexpectedResult,
    }
}

test "janet active interruptActive expires when the operation ends unconsumed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = try Runtime.init(arena);
    defer rt.deinit();

    // An interruptActive() aimed at a running operation still interrupts
    // work performed while that operation is active.
    rt.enter();
    rt.beginOp();
    rt.interruptActive();
    const nested = rt.eval("(while true nil)", "test.janet");
    rt.endOp();
    rt.exit();
    switch (nested) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try std.testing.expectEqualStrings("interrupted", message),
    }

    // An interruptActive() that the operation never consumed must not leak
    // into the next eval through the runtime snapshot.
    rt.enter();
    rt.beginOp();
    rt.interruptActive();
    rt.endOp();
    rt.exit();
    const res = rt.eval("(+ 2 2)", "test.janet");
    switch (res) {
        .ok => |value| try std.testing.expectEqual(@as(f64, 4), shim.jshim_number(value)),
        .err => return error.TestUnexpectedResult,
    }
}

test "janet queued interrupt survives active interrupt expiry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = try Runtime.init(arena);
    defer rt.deinit();

    rt.enter();
    rt.beginOp();
    rt.interruptActive();
    rt.interrupt();
    rt.endOp();
    rt.exit();

    const interrupted = rt.eval("(while true nil)", "test.janet");
    switch (interrupted) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try std.testing.expectEqualStrings("interrupted", message),
    }

    const ok = rt.eval("(+ 2 2)", "test.janet");
    switch (ok) {
        .ok => |value| try std.testing.expectEqual(@as(f64, 4), shim.jshim_number(value)),
        .err => return error.TestUnexpectedResult,
    }
}

test "janet idle exit then interrupt is delivered on next enter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = try Runtime.init(arena);
    defer rt.deinit();

    switch (rt.eval("(+ 1 1)", "test.janet")) {
        .ok => {},
        .err => return error.TestUnexpectedResult,
    }
    rt.interrupt();
    const res = rt.eval("(while true nil)", "test.janet");
    switch (res) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try std.testing.expectEqualStrings("interrupted", message),
    }
}

test "janet interrupt and eval race keeps the worker interrupted" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = try Runtime.init(arena);
    defer rt.deinit();

    const Worker = struct {
        fn run(runtime: *Runtime, out: *EvalResult) void {
            out.* = runtime.eval("(while true nil)", "test.janet");
        }
    };
    var iter: usize = 0;
    while (iter < 20) : (iter += 1) {
        var result: EvalResult = .{ .ok = 0 };
        const thread = try std.Thread.spawn(.{}, Worker.run, .{ &rt, &result });
        rt.interrupt();
        thread.join();
        switch (result) {
            .ok => return error.TestUnexpectedResult,
            .err => |message| try std.testing.expectEqualStrings("interrupted", message),
        }
    }
    switch (rt.eval("(+ 2 2)", "test.janet")) {
        .ok => {},
        .err => return error.TestUnexpectedResult,
    }
}
