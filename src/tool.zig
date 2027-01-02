//! Tool registry backed by an embedded Janet tool engine. Embedded tools and
//! user tools from the global config directory contribute tool definitions,
//! prompt hints, and host-backed handlers.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const fuzzy_replace = @import("fuzzy_replace.zig");
const file_tools = @import("file_tools.zig");
const janet = @import("janet.zig");
const permissions = @import("permissions.zig");
const schema_mod = @import("schema.zig");
const plan = @import("plan.zig");
const provider = @import("provider.zig");
const skills = @import("skills.zig");
const test_support = @import("test_support.zig");
const text_mod = @import("text.zig");
const todo = @import("todo.zig");

const shim = janet.shim;

const is_posix_group = builtin.os.tag == .linux or builtin.os.tag == .macos;

fn terminateChildTree(io: std.Io, child: *std.process.Child) void {
    if (comptime is_posix_group) {
        const pgid: ?std.posix.pid_t = if (child.id) |id| @intCast(id) else null;
        if (pgid) |p| std.posix.kill(-p, .TERM) catch {};
        child.kill(io);
        if (pgid) |p| std.posix.kill(-p, .KILL) catch {};
    } else {
        child.kill(io);
    }
}

fn statusToTerm(status: u32) std.process.Child.Term {
    if (std.posix.W.IFEXITED(status)) return .{ .exited = std.posix.W.EXITSTATUS(status) };
    if (std.posix.W.IFSIGNALED(status)) return .{ .signal = std.posix.W.TERMSIG(status) };
    if (std.posix.W.IFSTOPPED(status)) return .{ .stopped = std.posix.W.STOPSIG(status) };
    return .{ .unknown = status };
}

fn closeChildPipes(io: std.Io, child: *std.process.Child) void {
    if (child.stdin) |stdin| {
        stdin.close(io);
        child.stdin = null;
    }
    if (child.stdout) |stdout| {
        stdout.close(io);
        child.stdout = null;
    }
    if (child.stderr) |stderr| {
        stderr.close(io);
        child.stderr = null;
    }
}

fn pollReapChild(child: *std.process.Child) ?std.process.Child.Term {
    const pid = child.id orelse return null;
    var status: if (builtin.link_libc) c_int else i32 = undefined;
    const rc = std.posix.system.waitpid(@intCast(pid), &status, std.posix.W.NOHANG);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {
            if (rc == 0) return null;
            const status_i32: i32 = @intCast(status);
            const term = statusToTerm(@bitCast(status_i32));
            child.id = null;
            return term;
        },
        else => return null,
    }
}

pub const BASH_TOOL_NAME: []const u8 = "bash";
pub const BASH_TIMEOUT_NS: u64 = 120_000_000_000;
pub const MAX_TOOL_OUTPUT_BYTES: u64 = 16_384;
pub const MAX_USER_TOOL_BYTES: usize = 1024 * 1024;
pub const MAX_PROMPT_HINT_BYTES: usize = 4096;
pub const MAX_PROMPT_HINTS_TOTAL_BYTES: usize = 16 * 1024;

/// Tool audience bitflags. Tools and prompt hints declare which audiences may
/// see them; the registry's active audience filters definitions and lookup.
pub const Audience = struct {
    pub const main: u8 = 1;
    pub const research_sub: u8 = 2;
    pub const general_sub: u8 = 4;
    pub const sub: u8 = research_sub | general_sub;
    pub const model: u8 = main | research_sub | general_sub;
    pub const all: u8 = model;

    pub fn parseName(name: []const u8) ?u8 {
        if (std.mem.eql(u8, name, "main")) return main;
        if (std.mem.eql(u8, name, "research_sub")) return research_sub;
        if (std.mem.eql(u8, name, "general_sub")) return general_sub;
        if (std.mem.eql(u8, name, "sub")) return sub;
        if (std.mem.eql(u8, name, "model")) return model;
        if (std.mem.eql(u8, name, "all")) return all;
        return null;
    }
};

pub const StructuredCapture = struct {
    allocator: std.mem.Allocator,
    schema_json: []const u8,
    value_json: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, schema_json: []const u8) StructuredCapture {
        return .{ .allocator = allocator, .schema_json = schema_json };
    }

    pub fn deinit(self: *StructuredCapture) void {
        if (self.value_json) |v| self.allocator.free(v);
        self.value_json = null;
    }

    pub fn setInitialValue(self: *StructuredCapture, json: []const u8) void {
        if (self.value_json) |v| self.allocator.free(v);
        self.value_json = self.allocator.dupe(u8, json) catch null;
    }
};

/// Host bridge to the chat's sub-agent task manager. The manager is owned by
/// the session/UI runtime; tool.zig calls it without importing tasks.zig.
pub const SubagentReply = union(enum) {
    ok: []const u8,
    err: []const u8,
};

pub const SubagentBridge = struct {
    ctx: ?*anyopaque = null,
    run_fn: ?*const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, request_json: []const u8, invocation_id: []const u8) SubagentReply = null,
    message_fn: ?*const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, request_json: []const u8) SubagentReply = null,
    stop_fn: ?*const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, task_id: []const u8) SubagentReply = null,
};

pub const ToolOutcome = struct {
    text: []const u8,
    output: []const u8,
    annotation: []const u8,
    is_error: bool,
};

pub const ToolCallInfo = struct {
    name: []const u8,
    summary: []const u8,
};

/// Cooperative cancellation token checked at step, stream and tool
/// boundaries (including inside `haha/run` child process polling).
pub const CancelToken = struct {
    ctx: ?*anyopaque = null,
    is_cancelled: ?*const fn (ctx: ?*anyopaque) bool = null,

    pub fn cancelled(self: CancelToken) bool {
        if (self.is_cancelled) |f| return f(self.ctx);
        return false;
    }
};

pub const Options = struct {
    config_dir: ?[]const u8 = null,
    env: ?test_support.Env = null,
    cwd: ?[]const u8 = null,
    output: ?test_support.Output = null,
    skills: ?*skills.Service = null,
    permissions: permissions.Config = .{},
    shared_permissions: ?*permissions.Manager = null,
    yolo: bool = false,
    audience: u8 = Audience.model,
    subagent_options: config.SubagentConfig = .{},
};

const EmbeddedTool = struct {
    name: []const u8,
    source_name: []const u8,
    source: []const u8,
};

const embedded_tools = [_]EmbeddedTool{
    .{
        .name = BASH_TOOL_NAME,
        .source_name = "<embedded>/bash.janet",
        .source = @embedFile("tool_engine/tools/bash.janet"),
    },
    .{
        .name = "skill",
        .source_name = "<embedded>/skill.janet",
        .source = @embedFile("tool_engine/tools/skill.janet"),
    },
    .{
        .name = "todo_write",
        .source_name = "<embedded>/todo_write.janet",
        .source = @embedFile("tool_engine/tools/todo_write.janet"),
    },
    .{
        .name = "plan_write",
        .source_name = "<embedded>/plan_write.janet",
        .source = @embedFile("tool_engine/tools/plan_write.janet"),
    },
    .{
        .name = "task",
        .source_name = "<embedded>/task.janet",
        .source = @embedFile("tool_engine/tools/task.janet"),
    },
    .{
        .name = "task_message",
        .source_name = "<embedded>/task_message.janet",
        .source = @embedFile("tool_engine/tools/task_message.janet"),
    },
    .{
        .name = "task_stop",
        .source_name = "<embedded>/task_stop.janet",
        .source = @embedFile("tool_engine/tools/task_stop.janet"),
    },
    .{
        .name = "read",
        .source_name = "<embedded>/read.janet",
        .source = @embedFile("tool_engine/tools/read.janet"),
    },
    .{
        .name = "write",
        .source_name = "<embedded>/write.janet",
        .source = @embedFile("tool_engine/tools/write.janet"),
    },
    .{
        .name = "edit",
        .source_name = "<embedded>/edit.janet",
        .source = @embedFile("tool_engine/tools/edit.janet"),
    },
};

const RegisteredTool = struct {
    name: []const u8,
    kind: []const u8,
    description: []const u8,
    schema_json: []const u8,
    handler: janet.Value,
    header: ?janet.Value,
    scope: ?janet.Value,
    timeout_seconds: ?f64,
    examples_json: ?[]const u8,
    source: []const u8,
    builtin: bool,
    audiences: u8 = Audience.model,
};

const ActiveContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    tool_name: []const u8,
    cwd: []const u8,
    timeout_seconds: ?f64,
    invocation_id: []const u8 = "",
    plan_path: ?[]const u8 = null,
    approved_file_path: ?[]const u8 = null,
    cancel_token: CancelToken = .{},
    audience: u8 = Audience.model,
    subagent_options: config.SubagentConfig = .{},
    bridge: ?SubagentBridge = null,
    structured_capture: ?*StructuredCapture = null,
    structured_def_appended: bool = false,
};

const HostIndex = struct {
    const register_tool: i32 = 0;
    const register_prompt_hint: i32 = 1;
    const context: i32 = 2;
    const run: i32 = 3;
    const exec: i32 = 4;
    const truncate_output: i32 = 5;
    const fs_read_file: i32 = 6;
    const fs_write_file: i32 = 7;
    const fs_append_file: i32 = 8;
    const fs_exists: i32 = 9;
    const fs_stat: i32 = 10;
    const fs_list_dir: i32 = 11;
    const fs_mkdir: i32 = 12;
    const fs_remove: i32 = 13;
    const fs_rename: i32 = 14;
    const env_cwd: i32 = 15;
    const env_get: i32 = 16;
    const json_encode: i32 = 17;
    const json_decode: i32 = 18;
    const skills_info: i32 = 19;
    const skills_catalog: i32 = 20;
    const skills_search: i32 = 21;
    const skills_load: i32 = 22;
    const todo_update: i32 = 23;
    const plan_write: i32 = 24;
    const subagent_options: i32 = 25;
    const subagent_run: i32 = 26;
    const subagent_message: i32 = 27;
    const subagent_stop: i32 = 28;
    const file_read: i32 = 29;
    const file_write: i32 = 30;
    const file_edit: i32 = 31;
};

const host_functions = [_]struct { name: [:0]const u8, index: i32 }{
    .{ .name = "haha/register-tool", .index = HostIndex.register_tool },
    .{ .name = "haha/register-prompt-hint", .index = HostIndex.register_prompt_hint },
    .{ .name = "haha/context", .index = HostIndex.context },
    .{ .name = "haha/run", .index = HostIndex.run },
    .{ .name = "haha/exec", .index = HostIndex.exec },
    .{ .name = "haha/truncate-output", .index = HostIndex.truncate_output },
    .{ .name = "haha/fs/read-file", .index = HostIndex.fs_read_file },
    .{ .name = "haha/fs/write-file", .index = HostIndex.fs_write_file },
    .{ .name = "haha/fs/append-file", .index = HostIndex.fs_append_file },
    .{ .name = "haha/fs/exists?", .index = HostIndex.fs_exists },
    .{ .name = "haha/fs/stat", .index = HostIndex.fs_stat },
    .{ .name = "haha/fs/list-dir", .index = HostIndex.fs_list_dir },
    .{ .name = "haha/fs/mkdir", .index = HostIndex.fs_mkdir },
    .{ .name = "haha/fs/remove", .index = HostIndex.fs_remove },
    .{ .name = "haha/fs/rename", .index = HostIndex.fs_rename },
    .{ .name = "haha/env/cwd", .index = HostIndex.env_cwd },
    .{ .name = "haha/env/get", .index = HostIndex.env_get },
    .{ .name = "haha/json/encode", .index = HostIndex.json_encode },
    .{ .name = "haha/json/decode", .index = HostIndex.json_decode },
    .{ .name = "haha/skills/info", .index = HostIndex.skills_info },
    .{ .name = "haha/skills/catalog", .index = HostIndex.skills_catalog },
    .{ .name = "haha/skills/search", .index = HostIndex.skills_search },
    .{ .name = "haha/skills/load", .index = HostIndex.skills_load },
    .{ .name = "haha/todo/update", .index = HostIndex.todo_update },
    .{ .name = "haha/plan/write", .index = HostIndex.plan_write },
    .{ .name = "haha/subagent/options", .index = HostIndex.subagent_options },
    .{ .name = "haha/subagent/run", .index = HostIndex.subagent_run },
    .{ .name = "haha/subagent/message", .index = HostIndex.subagent_message },
    .{ .name = "haha/subagent/stop", .index = HostIndex.subagent_stop },
    .{ .name = "haha/file/read", .index = HostIndex.file_read },
    .{ .name = "haha/file/write", .index = HostIndex.file_write },
    .{ .name = "haha/file/edit", .index = HostIndex.file_edit },
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    runtime: janet.Runtime,
    tools: std.ArrayList(RegisteredTool) = .empty,
    tool_defs: std.ArrayList(provider.ToolDef) = .empty,
    hints: std.ArrayList([]const u8) = .empty,
    hint_bytes: usize = 0,
    config_dir: ?[]const u8 = null,
    cwd: []const u8,
    env: ?test_support.Env = null,
    output: ?test_support.Output = null,
    skills: ?*skills.Service = null,
    permissions: *permissions.Manager,
    owns_permissions: bool = false,
    active: ?*ActiveContext = null,
    loading_builtin: bool = false,
    current_source: []const u8 = "",
    pending_todo: ?todo.List = null,
    plan_path: ?[]const u8 = null,
    cancel_token: CancelToken = .{},
    audience: u8 = Audience.model,
    subagent_options: config.SubagentConfig = .{},
    bridge: ?SubagentBridge = null,
    structured_capture: ?*StructuredCapture = null,
    structured_def_appended: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, options: Options) !Registry {
        const runtime = try janet.Runtime.init(allocator);
        var registry = Registry{
            .allocator = allocator,
            .io = io,
            .runtime = runtime,
            .cwd = undefined,
            .permissions = undefined,
            .owns_permissions = false,
        };
        errdefer registry.deinit();

        const cwd_text: []const u8 = if (options.cwd) |c|
            try allocator.dupe(u8, c)
        else blk: {
            const p = std.process.currentPathAlloc(io, allocator) catch null;
            break :blk if (p) |path| path else try allocator.dupe(u8, ".");
        };
        registry.cwd = cwd_text;
        registry.config_dir = if (options.config_dir) |d| try allocator.dupe(u8, d) else null;
        registry.env = options.env;
        registry.output = options.output;
        registry.skills = options.skills;
        registry.audience = options.audience;
        registry.subagent_options = options.subagent_options;
        if (options.shared_permissions) |shared| {
            registry.permissions = shared;
            registry.owns_permissions = false;
        } else {
            const manager_ptr = allocator.create(permissions.Manager) catch return error.OutOfMemory;
            errdefer allocator.destroy(manager_ptr);
            const manager = try permissions.Manager.init(
                allocator,
                io,
                options.permissions,
                registry.cwd,
                registry.config_dir,
                options.yolo,
            );
            manager_ptr.* = manager;
            registry.permissions = manager_ptr;
            registry.owns_permissions = true;
        }
        registry.installHostFunctions();
        registry.loadEmbedded() catch return error.EmbeddedToolLoadFailed;
        registry.loadUserTools();
        return registry;
    }

    pub fn deinit(self: *Registry) void {
        self.clearPendingTodo();
        while (self.tools.pop()) |tool| {
            if (tool.header) |header| self.runtime.unroot(header);
            if (tool.scope) |scope| self.runtime.unroot(scope);
            self.runtime.unroot(tool.handler);
        }
        self.tool_defs.clearRetainingCapacity();
        self.tools.clearRetainingCapacity();
        self.hints.clearRetainingCapacity();
        self.plan_path = null;
        if (self.owns_permissions) {
            self.permissions.deinit();
            self.allocator.destroy(self.permissions);
            self.owns_permissions = false;
        }
        self.runtime.deinit();
    }

    fn bindHost(self: *Registry) void {
        shim.jshim_set_host_dispatch(hostDispatch, @ptrCast(self));
    }

    fn installHostFunctions(self: *Registry) void {
        self.runtime.enter();
        defer self.runtime.exit();
        for (host_functions) |entry| {
            shim.jshim_env_set_host(self.runtime.env, entry.name.ptr, entry.index);
        }
    }

    fn allocatorFor(self: *Registry) std.mem.Allocator {
        return if (self.active) |a| a.allocator else self.allocator;
    }

    fn ioFor(self: *Registry) std.Io {
        return if (self.active) |a| a.io else self.io;
    }

    fn warn(self: *Registry, comptime fmt: []const u8, args: anytype) void {
        var buf: [2048]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch blk: {
            const fallback = "warning: tool warning\n";
            const n = @min(fallback.len, buf.len);
            @memcpy(buf[0..n], fallback[0..n]);
            break :blk buf[0..n];
        };
        if (self.output) |out| {
            out.writeErr(text) catch {};
        } else {
            std.Io.File.stderr().writeStreamingAll(self.io, text) catch {};
        }
    }

    fn loadEmbedded(self: *Registry) !void {
        self.bindHost();
        self.loading_builtin = true;
        defer self.loading_builtin = false;
        for (embedded_tools) |entry| {
            self.current_source = entry.source_name;
            switch (self.runtime.eval(entry.source, entry.source_name)) {
                .ok => {},
                .err => |message| {
                    self.warn("error: failed to load embedded tool '{s}': {s}\n", .{ entry.name, message });
                    self.current_source = "";
                    return error.EmbeddedToolLoadFailed;
                },
            }
        }
        self.current_source = "";
    }

    fn loadUserTools(self: *Registry) void {
        const config_dir = self.config_dir orelse return;
        const tools_dir = std.fs.path.join(self.allocator, &.{ config_dir, "tools" }) catch {
            self.warn("warning: failed to resolve user tools directory\n", .{});
            return;
        };
        var dir = std.Io.Dir.cwd().openDir(self.io, tools_dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => {
                self.warn("warning: failed to open user tools directory '{s}': {s}\n", .{ tools_dir, @errorName(err) });
                return;
            },
        };
        defer dir.close(self.io);

        var names: std.ArrayList([]const u8) = .empty;
        var iterator = dir.iterate();
        while (iterator.next(self.io) catch |err| {
            self.warn("warning: failed to read user tools directory '{s}': {s}\n", .{ tools_dir, @errorName(err) });
            return;
        }) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".janet")) continue;
            const name_copy = self.allocator.dupe(u8, entry.name) catch continue;
            names.append(self.allocator, name_copy) catch continue;
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);

        for (names.items) |name| {
            const path = std.fs.path.join(self.allocator, &.{ tools_dir, name }) catch continue;
            const bytes = std.Io.Dir.cwd().readFileAlloc(
                self.io,
                path,
                self.allocator,
                .limited(MAX_USER_TOOL_BYTES),
            ) catch |err| {
                if (err == error.StreamTooLong) {
                    self.warn("warning: failed to load tool file '{s}': file exceeds {d} bytes\n", .{ path, MAX_USER_TOOL_BYTES });
                } else {
                    self.warn("warning: failed to load tool file '{s}': {s}\n", .{ path, @errorName(err) });
                }
                continue;
            };
            const tool_count = self.tools.items.len;
            const hint_count = self.hints.items.len;
            const previous_source = self.current_source;
            self.current_source = path;
            self.loading_builtin = false;
            self.bindHost();
            const result = self.runtime.eval(bytes, path);
            self.current_source = previous_source;
            switch (result) {
                .ok => {},
                .err => |message| {
                    self.warn("warning: failed to load tool file '{s}': {s}\n", .{ path, message });
                    self.rollbackRegistrations(tool_count, hint_count);
                },
            }
        }
    }

    fn rollbackRegistrations(self: *Registry, tool_count: usize, hint_count: usize) void {
        while (self.tools.items.len > tool_count) {
            const tool = self.tools.pop().?;
            if (tool.header) |header| self.runtime.unroot(header);
            if (tool.scope) |scope| self.runtime.unroot(scope);
            self.runtime.unroot(tool.handler);
            if ((tool.audiences & self.audience) != 0) _ = self.tool_defs.pop();
        }
        while (self.hints.items.len > hint_count) {
            _ = self.hints.pop();
        }
        // Recompute the hint byte count conservatively from the remaining hints.
        var total: usize = 0;
        for (self.hints.items) |hint| total += hint.len;
        self.hint_bytes = total;
    }

    pub fn promptHints(self: *Registry) []const []const u8 {
        return self.hints.items;
    }

    pub fn definitions(self: *Registry, _: std.mem.Allocator) []provider.ToolDef {
        return self.tool_defs.items;
    }

    fn clearPendingTodo(self: *Registry) void {
        if (self.pending_todo) |*list| list.deinit();
        self.pending_todo = null;
    }

    /// Transfer ownership of the latest todo list produced by a tool call.
    pub fn takeTodoUpdate(self: *Registry) ?todo.List {
        const pending = self.pending_todo;
        self.pending_todo = null;
        return pending;
    }

    /// Set the active turn's plan path. The slice is borrowed for the
    /// duration of the turn; callers clear it when the turn ends.
    pub fn setPlanPath(self: *Registry, path: ?[]const u8) void {
        self.plan_path = path;
    }

    pub fn setCancelToken(self: *Registry, token: CancelToken) void {
        self.cancel_token = token;
    }

    fn activeCancelToken(self: *Registry) CancelToken {
        if (self.active) |active| return active.cancel_token;
        return self.cancel_token;
    }

    pub fn planPath(self: *const Registry) ?[]const u8 {
        return self.plan_path;
    }

    /// Interrupt this registry's Janet VM from any thread.
    pub fn interrupt(self: *Registry) void {
        self.runtime.interrupt();
    }

    /// Interrupt only an eval/call that is currently executing in Janet.
    pub fn interruptActive(self: *Registry) void {
        self.runtime.interruptActive();
    }

    pub fn isBuiltin(self: *Registry, name: []const u8) bool {
        if (self.findStructuredTool(name)) return true;
        if (self.findTool(name)) |tool| return tool.builtin;
        return false;
    }

    fn findTool(self: *Registry, name: []const u8) ?*RegisteredTool {
        for (self.tools.items) |*tool| {
            if (std.mem.eql(u8, tool.name, name) and (tool.audiences & self.audience) != 0) return tool;
        }
        return null;
    }

    fn findToolAny(self: *Registry, name: []const u8) ?*RegisteredTool {
        for (self.tools.items) |*tool| {
            if (std.mem.eql(u8, tool.name, name)) return tool;
        }
        return null;
    }

    pub fn setAudience(self: *Registry, audience: u8) void {
        self.audience = audience;
    }

    pub fn setSubagentBridge(self: *Registry, bridge: ?SubagentBridge) void {
        self.bridge = bridge;
    }

    pub fn setSubagentOptions(self: *Registry, options: config.SubagentConfig) void {
        self.subagent_options = options;
    }

    pub fn setStructuredOutput(self: *Registry, capture: *StructuredCapture) void {
        self.structured_capture = capture;
        if (!self.structured_def_appended) {
            self.tool_defs.append(self.allocator, .{
                .kind = "function",
                .function = .{
                    .name = "structured_output",
                    .description = "Record the final structured result for this sub-agent task. The arguments must match the required output schema.",
                    .parameters_json = capture.schema_json,
                },
            }) catch {};
            self.structured_def_appended = self.tool_defs.items.len > 0 and
                std.mem.eql(u8, self.tool_defs.items[self.tool_defs.items.len - 1].function.name, "structured_output");
        }
    }

    pub fn clearStructuredOutput(self: *Registry) void {
        self.structured_capture = null;
        if (self.structured_def_appended) {
            if (self.tool_defs.items.len > 0 and
                std.mem.eql(u8, self.tool_defs.items[self.tool_defs.items.len - 1].function.name, "structured_output"))
            {
                _ = self.tool_defs.pop();
            }
            self.structured_def_appended = false;
        }
    }

    fn findStructuredTool(self: *Registry, name: []const u8) bool {
        return self.structured_capture != null and std.mem.eql(u8, name, "structured_output");
    }

    pub fn callInfo(self: *Registry, allocator: std.mem.Allocator, call: provider.ToolCall) !ToolCallInfo {
        self.runtime.enter();
        defer self.runtime.exit();
        const name = call.function.name;
        if (self.findStructuredTool(name)) {
            return .{
                .name = try allocator.dupe(u8, name),
                .summary = try allocator.dupe(u8, call.function.arguments),
            };
        }
        if (self.findTool(name)) |tool| {
            if (tool.header) |header| {
                if (self.headerSummary(allocator, tool, header, call.function.arguments)) |summary| {
                    return .{
                        .name = try allocator.dupe(u8, tool.name),
                        .summary = summary,
                    };
                }
            }
        }
        return .{
            .name = try allocator.dupe(u8, name),
            .summary = try allocator.dupe(u8, call.function.arguments),
        };
    }

    fn headerSummary(
        self: *Registry,
        allocator: std.mem.Allocator,
        tool: *RegisteredTool,
        header: janet.Value,
        arguments_json: []const u8,
    ) ?[]u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, arguments_json, .{}) catch return null;
        const input = janet.jsonToJanet(allocator, parsed.value) catch return null;
        const previous_active = self.active;
        var active = ActiveContext{
            .allocator = allocator,
            .io = self.io,
            .tool_name = tool.name,
            .cwd = self.cwd,
            .timeout_seconds = tool.timeout_seconds,
            .plan_path = self.plan_path,
            .cancel_token = self.cancel_token,
        };
        self.active = &active;
        defer self.active = previous_active;
        self.bindHost();

        const args = [_]janet.Value{input};
        const result = self.runtime.call(header, &args);
        switch (result) {
            .err => return null,
            .ok => |value| {
                shim.jshim_gcroot(value);
                defer shim.jshim_gcunroot(value);
                const t = janet.typeOf(value);
                if (t == janet.T_STRING or t == janet.T_KEYWORD or t == janet.T_SYMBOL or t == janet.T_BUFFER) {
                    return allocator.dupe(u8, janet.bytes(value)) catch null;
                }
                return null;
            },
        }
    }

    fn resolveFileScopePaths(
        self: *Registry,
        allocator: std.mem.Allocator,
        raw_scopes: []const []const u8,
    ) ![]const []const u8 {
        if (raw_scopes.len == 0) return &.{};
        var resolved: std.ArrayList([]const u8) = .empty;
        for (raw_scopes) |raw| {
            try resolved.append(
                allocator,
                try file_tools.resolvePath(allocator, self.ioFor(), self.activeCwd(), self.activeHome(), raw),
            );
        }
        return resolved.toOwnedSlice(allocator);
    }

    fn isFilePathScopeTool(name: []const u8) bool {
        return std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit");
    }

    /// Resolve the permission scopes for a tool call. Returns `null` when the
    /// tool is unknown or its arguments are not valid JSON, in which case the
    /// permission gate is skipped because `execute` reports those errors.
    pub fn callScopes(
        self: *Registry,
        allocator: std.mem.Allocator,
        call: provider.ToolCall,
    ) !?permissions.CallScopes {
        self.runtime.enter();
        defer self.runtime.exit();
        const name = call.function.name;
        if (self.findStructuredTool(name)) {
            return try permissions.normalizeCallScopes(allocator, name, &.{});
        }
        if (self.plan_path != null and isSubagentToolName(name)) return null;
        const tool = self.findTool(name) orelse return null;
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, call.function.arguments, .{}) catch return null;
        const scope_fn = tool.scope orelse {
            // No scope hook: the call is a whole-tool call.
            return try permissions.normalizeCallScopes(allocator, tool.name, &.{});
        };
        const input = try janet.jsonToJanet(allocator, parsed.value);

        const previous_active = self.active;
        var active = ActiveContext{
            .allocator = allocator,
            .io = self.io,
            .tool_name = tool.name,
            .cwd = self.cwd,
            .timeout_seconds = tool.timeout_seconds,
            .plan_path = self.plan_path,
            .cancel_token = self.cancel_token,
        };
        self.active = &active;
        defer self.active = previous_active;
        self.bindHost();

        const args = [_]janet.Value{input};
        const result = self.runtime.call(scope_fn, &args);
        switch (result) {
            .err => return .{ .force_prompt = true },
            .ok => |value| {
                shim.jshim_gcroot(value);
                defer shim.jshim_gcunroot(value);

                // Raw scopes are copied out of Janet-managed memory so they stay
                // valid after the result is unrooted; `normalizeCallScopes` may
                // adopt these slices, so they live in `allocator` like the result.
                var raw_scopes: std.ArrayList([]const u8) = .empty;

                const t = janet.typeOf(value);
                if (t == janet.T_NIL) {
                    return try permissions.normalizeCallScopes(allocator, tool.name, &.{});
                } else if (isScopeText(t)) {
                    try raw_scopes.append(allocator, try allocator.dupe(u8, janet.bytes(value)));
                } else if (t == janet.T_ARRAY or t == janet.T_TUPLE) {
                    const len_i = shim.jshim_len(value);
                    const len: usize = if (len_i > 0) @intCast(len_i) else 0;
                    for (0..len) |i| {
                        const item = shim.jshim_getindex(value, @intCast(i));
                        const item_type = janet.typeOf(item);
                        if (!isScopeText(item_type)) return .{ .force_prompt = true };
                        try raw_scopes.append(allocator, try allocator.dupe(u8, janet.bytes(item)));
                    }
                } else {
                    return .{ .force_prompt = true };
                }

                const scopes = if (Registry.isFilePathScopeTool(tool.name))
                    try self.resolveFileScopePaths(allocator, raw_scopes.items)
                else
                    raw_scopes.items;
                return try permissions.normalizeCallScopes(allocator, tool.name, scopes);
            },
        }
    }

    pub fn execute(self: *Registry, allocator: std.mem.Allocator, io: std.Io, call: provider.ToolCall) !ToolOutcome {
        return self.executeWithApprovedScopes(allocator, io, call, null);
    }

    /// Execute a tool call using the resolved scope paths that passed the
    /// permission check, so file tools do not resolve their raw arguments a
    /// second time after approval.
    pub fn executeWithApprovedScopes(
        self: *Registry,
        allocator: std.mem.Allocator,
        io: std.Io,
        call: provider.ToolCall,
        approved_scopes: ?[]const []const u8,
    ) !ToolOutcome {
        self.runtime.enter();
        defer self.runtime.exit();
        self.clearPendingTodo();
        errdefer self.clearPendingTodo();
        const name = call.function.name;
        if (self.plan_path != null and isSubagentToolName(name)) {
            return errorOutcome(allocator, "subagents are not available in plan mode");
        }
        if (self.findStructuredTool(name)) {
            return self.executeStructuredOutput(allocator, call);
        }
        const tool = self.findTool(name) orelse {
            const message = try std.fmt.allocPrint(allocator, "unknown tool '{s}'", .{name});
            return errorOutcome(allocator, message);
        };

        const parsed = std.json.parseFromSlice(std.json.Value, allocator, call.function.arguments, .{}) catch |err| {
            const message = try std.fmt.allocPrint(
                allocator,
                "invalid arguments for {s}: {s}",
                .{ tool.name, @errorName(err) },
            );
            return errorOutcome(allocator, message);
        };
        const input = try janet.jsonToJanet(allocator, parsed.value);

        var active = ActiveContext{
            .allocator = allocator,
            .io = io,
            .tool_name = tool.name,
            .cwd = self.cwd,
            .timeout_seconds = tool.timeout_seconds,
            .invocation_id = call.id,
            .plan_path = self.plan_path,
            .cancel_token = self.cancel_token,
        };
        if (approved_scopes) |scopes| {
            if (isFilePathScopeTool(tool.name) and scopes.len == 1) {
                active.approved_file_path = scopes[0];
            }
        }
        const previous_active = self.active;
        self.active = &active;
        defer self.active = previous_active;
        self.bindHost();

        const args = [_]janet.Value{input};
        const result = self.runtime.call(tool.handler, &args);
        switch (result) {
            .err => |message| {
                self.clearPendingTodo();
                return errorOutcome(allocator, message);
            },
            .ok => |value| {
                shim.jshim_gcroot(value);
                defer shim.jshim_gcunroot(value);
                const outcome = try outcomeFromJanet(self, allocator, value);
                if (outcome.is_error) self.clearPendingTodo();
                return outcome;
            },
        }
    }

    fn handleHost(self: *Registry, index: i32, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        return switch (index) {
            HostIndex.register_tool => self.hostRegisterTool(args, errbuf),
            HostIndex.register_prompt_hint => self.hostRegisterPromptHint(args, errbuf),
            HostIndex.context => self.hostContext(args, errbuf),
            HostIndex.run, HostIndex.exec => self.hostRun(args, errbuf),
            HostIndex.truncate_output => self.hostTruncateOutput(args, errbuf),
            HostIndex.fs_read_file => self.hostFsReadFile(args, errbuf),
            HostIndex.fs_write_file => self.hostFsWriteFile(args, errbuf),
            HostIndex.fs_append_file => self.hostFsAppendFile(args, errbuf),
            HostIndex.fs_exists => self.hostFsExists(args, errbuf),
            HostIndex.fs_stat => self.hostFsStat(args, errbuf),
            HostIndex.fs_list_dir => self.hostFsListDir(args, errbuf),
            HostIndex.fs_mkdir => self.hostFsMkdir(args, errbuf),
            HostIndex.fs_remove => self.hostFsRemove(args, errbuf),
            HostIndex.fs_rename => self.hostFsRename(args, errbuf),
            HostIndex.env_cwd => self.hostEnvCwd(args, errbuf),
            HostIndex.env_get => self.hostEnvGet(args, errbuf),
            HostIndex.json_encode => self.hostJsonEncode(args, errbuf),
            HostIndex.json_decode => self.hostJsonDecode(args, errbuf),
            HostIndex.skills_info => self.hostSkillsInfo(args, errbuf),
            HostIndex.skills_catalog => self.hostSkillsCatalog(args, errbuf),
            HostIndex.skills_search => self.hostSkillsSearch(args, errbuf),
            HostIndex.skills_load => self.hostSkillsLoad(args, errbuf),
            HostIndex.todo_update => self.hostTodoUpdate(args, errbuf),
            HostIndex.plan_write => self.hostPlanWrite(args, errbuf),
            HostIndex.subagent_options => self.hostSubagentOptions(args, errbuf),
            HostIndex.subagent_run => self.hostSubagentRun(args, errbuf),
            HostIndex.subagent_message => self.hostSubagentMessage(args, errbuf),
            HostIndex.subagent_stop => self.hostSubagentStop(args, errbuf),
            HostIndex.file_read => self.hostFileRead(args, errbuf),
            HostIndex.file_write => self.hostFileWrite(args, errbuf),
            HostIndex.file_edit => self.hostFileEdit(args, errbuf),
            else => blk: {
                setErr(errbuf, "unknown host function index {d}", .{index});
                break :blk null;
            },
        };
    }

    fn hostRegisterTool(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1) {
            setErr(errbuf, "haha/register-tool expects a spec table", .{});
            return null;
        }
        const spec = args[0];
        const spec_type = janet.typeOf(spec);
        if (spec_type != janet.T_TABLE and spec_type != janet.T_STRUCT) {
            setErr(errbuf, "haha/register-tool expects a spec table", .{});
            return null;
        }

        const name_val = getField(spec, "name") orelse {
            setErr(errbuf, "tool spec requires :name", .{});
            return null;
        };
        if (janet.typeOf(name_val) != janet.T_STRING) {
            setErr(errbuf, "tool :name must be a string", .{});
            return null;
        }
        const name = janet.bytes(name_val);
        if (!validToolName(name)) {
            setErr(errbuf, "invalid tool name '{s}'", .{name});
            return null;
        }
        if (std.mem.eql(u8, name, "structured_output")) {
            setErr(errbuf, "tool name 'structured_output' is reserved for structured output capture", .{});
            return null;
        }

        const description_val = getField(spec, "description") orelse {
            setErr(errbuf, "tool '{s}' requires :description", .{name});
            return null;
        };
        if (janet.typeOf(description_val) != janet.T_STRING) {
            setErr(errbuf, "tool '{s}' :description must be a string", .{name});
            return null;
        }
        const description = janet.bytes(description_val);
        if (std.mem.trim(u8, description, " \t\r\n").len == 0) {
            setErr(errbuf, "tool '{s}' :description must not be empty", .{name});
            return null;
        }

        const handler_val = getField(spec, "handler") orelse {
            setErr(errbuf, "tool '{s}' requires :handler", .{name});
            return null;
        };
        if (janet.typeOf(handler_val) != janet.T_FUNCTION) {
            setErr(errbuf, "tool '{s}' :handler must be a function", .{name});
            return null;
        }

        var header_val: ?janet.Value = null;
        if (getField(spec, "header")) |hv| {
            if (janet.typeOf(hv) != janet.T_FUNCTION) {
                setErr(errbuf, "tool '{s}' :header must be a function", .{name});
                return null;
            }
            header_val = hv;
        }

        var scope_val: ?janet.Value = null;
        if (getField(spec, "scope")) |sv| {
            if (janet.typeOf(sv) != janet.T_FUNCTION) {
                setErr(errbuf, "tool '{s}' :scope must be a function", .{name});
                return null;
            }
            scope_val = sv;
        }

        var kind: []const u8 = "function";
        if (getField(spec, "kind")) |kv| {
            if (janet.typeOf(kv) != janet.T_STRING or janet.bytes(kv).len == 0) {
                setErr(errbuf, "tool '{s}' :kind must be a non-empty string", .{name});
                return null;
            }
            kind = janet.bytes(kv);
        }

        var timeout_seconds: ?f64 = null;
        if (getField(spec, "timeout")) |tv| {
            if (janet.typeOf(tv) != janet.T_NUMBER) {
                setErr(errbuf, "tool '{s}' :timeout must be a number of seconds", .{name});
                return null;
            }
            const secs = shim.jshim_number(tv);
            if (!std.math.isFinite(secs) or secs <= 0) {
                setErr(errbuf, "tool '{s}' :timeout must be positive", .{name});
                return null;
            }
            timeout_seconds = secs;
        }

        if (self.findToolAny(name) != null) {
            setErr(errbuf, "duplicate tool '{s}'", .{name});
            return null;
        }

        var audiences: u8 = Audience.model;
        if (getField(spec, "audiences")) |av| {
            audiences = parseAudiences(av, errbuf) orelse return null;
        }

        // Schema from :schema, or a nigiri-style top-level :properties array.
        var schema_value: std.json.Value = undefined;
        if (getField(spec, "schema")) |schema_val| {
            const st = janet.typeOf(schema_val);
            if (st != janet.T_TABLE and st != janet.T_STRUCT) {
                setErr(errbuf, "tool '{s}' :schema must be a table or struct", .{name});
                return null;
            }
            const json_schema = janet.janetToJson(self.allocator, schema_val) catch {
                setErr(errbuf, "tool '{s}' :schema could not be converted to JSON", .{name});
                return null;
            };
            schema_value = normalizeSchema(self.allocator, json_schema, errbuf, name) orelse return null;
        } else if (getField(spec, "properties")) |props_val| {
            const props_type = janet.typeOf(props_val);
            if (props_type != janet.T_ARRAY and props_type != janet.T_TUPLE and
                props_type != janet.T_TABLE and props_type != janet.T_STRUCT)
            {
                setErr(errbuf, "tool '{s}' :properties must be a table, struct, or array", .{name});
                return null;
            }
            var schema_obj: std.json.ObjectMap = .empty;
            schema_obj.put(self.allocator, "type", .{ .string = "object" }) catch {
                setErr(errbuf, "out of memory", .{});
                return null;
            };
            const props_json = janet.janetToJson(self.allocator, props_val) catch {
                setErr(errbuf, "tool '{s}' :properties could not be converted to JSON", .{name});
                return null;
            };
            schema_obj.put(self.allocator, "properties", props_json) catch {
                setErr(errbuf, "out of memory", .{});
                return null;
            };
            if (getField(spec, "required")) |req_val| {
                const req_json = janet.janetToJson(self.allocator, req_val) catch {
                    setErr(errbuf, "tool '{s}' :required could not be converted to JSON", .{name});
                    return null;
                };
                schema_obj.put(self.allocator, "required", req_json) catch {
                    setErr(errbuf, "out of memory", .{});
                    return null;
                };
            }
            schema_value = normalizeSchema(self.allocator, .{ .object = schema_obj }, errbuf, name) orelse return null;
        } else {
            setErr(errbuf, "tool '{s}' requires :schema", .{name});
            return null;
        }

        const schema_json = janet.encodeCanonicalJson(self.allocator, schema_value) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        if (!provider.isValidParametersJson(self.allocator, schema_json)) {
            setErr(errbuf, "tool '{s}' schema is not a JSON object", .{name});
            return null;
        }

        var examples_json: ?[]const u8 = null;
        if (getField(spec, "examples")) |ex_val| {
            examples_json = janet.janetToCanonicalJson(self.allocator, ex_val) catch null;
        }

        const name_copy = self.allocator.dupe(u8, name) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        const kind_copy = self.allocator.dupe(u8, kind) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        const description_copy = self.allocator.dupe(u8, description) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        const source_copy = self.allocator.dupe(u8, self.current_source) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };

        self.tools.ensureUnusedCapacity(self.allocator, 1) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        self.tool_defs.ensureUnusedCapacity(self.allocator, 1) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };

        self.runtime.root(handler_val);
        if (header_val) |hv| self.runtime.root(hv);
        if (scope_val) |sv| self.runtime.root(sv);
        self.tools.appendAssumeCapacity(.{
            .name = name_copy,
            .kind = kind_copy,
            .description = description_copy,
            .schema_json = schema_json,
            .handler = handler_val,
            .header = header_val,
            .scope = scope_val,
            .timeout_seconds = timeout_seconds,
            .examples_json = examples_json,
            .source = source_copy,
            .builtin = self.loading_builtin,
            .audiences = audiences,
        });
        if ((audiences & self.audience) != 0) {
            self.tool_defs.appendAssumeCapacity(.{
                .kind = kind_copy,
                .function = .{
                    .name = name_copy,
                    .description = description_copy,
                    .parameters_json = schema_json,
                },
            });
        } else {
            // Reserve capacity was accounted for; drop the unused slot.
            self.tool_defs.items.len = self.tool_defs.items.len;
        }
        return shim.jshim_nil();
    }

    fn hostRegisterPromptHint(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1) {
            setErr(errbuf, "haha/register-prompt-hint expects a string or table", .{});
            return null;
        }
        const arg = args[0];
        var slot: []const u8 = "tool_usage";
        var content: []const u8 = "";
        var hint_audiences: u8 = Audience.model;
        const arg_type = janet.typeOf(arg);
        if (arg_type == janet.T_STRING or arg_type == janet.T_SYMBOL or arg_type == janet.T_KEYWORD or arg_type == janet.T_BUFFER) {
            content = janet.bytes(arg);
        } else if (arg_type == janet.T_TABLE or arg_type == janet.T_STRUCT) {
            if (getField(arg, "audiences")) |av| {
                hint_audiences = parseAudiences(av, errbuf) orelse return null;
            }
            if (getField(arg, "slot")) |slot_val| {
                const st = janet.typeOf(slot_val);
                if (st == janet.T_STRING or st == janet.T_SYMBOL or st == janet.T_KEYWORD) {
                    slot = janet.bytes(slot_val);
                } else {
                    setErr(errbuf, "prompt hint :slot must be a string", .{});
                    return null;
                }
            }
            const content_val = getField(arg, "content") orelse {
                setErr(errbuf, "prompt hint requires :content", .{});
                return null;
            };
            const ct = janet.typeOf(content_val);
            if (ct != janet.T_STRING and ct != janet.T_SYMBOL and ct != janet.T_KEYWORD and ct != janet.T_BUFFER) {
                setErr(errbuf, "prompt hint :content must be a string", .{});
                return null;
            }
            content = janet.bytes(content_val);
        } else {
            setErr(errbuf, "haha/register-prompt-hint expects a string or table", .{});
            return null;
        }

        if (!std.mem.eql(u8, slot, "tool_usage") and !std.mem.eql(u8, slot, "system")) {
            return shim.jshim_nil();
        }
        if (content.len == 0) return shim.jshim_nil();
        if ((hint_audiences & self.audience) == 0) return shim.jshim_nil();
        if (content.len > MAX_PROMPT_HINT_BYTES) {
            setErr(errbuf, "prompt hint exceeds {d} bytes", .{MAX_PROMPT_HINT_BYTES});
            return null;
        }
        if (self.hint_bytes + content.len > MAX_PROMPT_HINTS_TOTAL_BYTES) {
            setErr(errbuf, "prompt hints exceed {d} bytes", .{MAX_PROMPT_HINTS_TOTAL_BYTES});
            return null;
        }
        const copy = self.allocator.dupe(u8, content) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        self.hints.ensureUnusedCapacity(self.allocator, 1) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        self.hints.appendAssumeCapacity(copy);
        self.hint_bytes += copy.len;
        return shim.jshim_nil();
    }

    fn hostContext(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        _ = args;
        const active = self.active orelse {
            setErr(errbuf, "no active tool context", .{});
            return null;
        };
        const lock = shim.jshim_gclock();
        defer shim.jshim_gcunlock(lock);
        const fields = [_]Field{
            .{ .key = "name", .value = janet.string(active.tool_name) },
            .{ .key = "cwd", .value = janet.string(active.cwd) },
            .{ .key = "timeout", .value = if (active.timeout_seconds) |t| janet.number(t) else shim.jshim_nil() },
        };
        const table = shim.jshim_table_new(@intCast(fields.len));
        for (fields) |field| {
            shim.jshim_table_put(table, janet.keyword(field.key), field.value);
        }
        return table;
    }

    fn hostRun(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1) {
            setErr(errbuf, "haha/run expects a command string", .{});
            return null;
        }
        if (janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/run: command must be a string", .{});
            return null;
        }
        const command = janet.bytes(args[0]);
        var cwd_path: ?[]const u8 = if (self.active) |active| active.cwd else self.cwd;
        var timeout_ns: u64 = BASH_TIMEOUT_NS;
        if (args.len >= 2 and janet.typeOf(args[1]) != janet.T_NIL) {
            const opts = args[1];
            const opts_type = janet.typeOf(opts);
            if (opts_type != janet.T_TABLE and opts_type != janet.T_STRUCT) {
                setErr(errbuf, "haha/run: options must be a table or struct", .{});
                return null;
            }
            if (getField(opts, "cwd")) |cwd_val| {
                if (janet.typeOf(cwd_val) != janet.T_STRING) {
                    setErr(errbuf, "haha/run: :cwd must be a string", .{});
                    return null;
                }
                cwd_path = janet.bytes(cwd_val);
            }
            if (getField(opts, "timeout")) |timeout_val| {
                if (janet.typeOf(timeout_val) != janet.T_NUMBER) {
                    setErr(errbuf, "haha/run: :timeout must be a number of seconds", .{});
                    return null;
                }
                const secs = shim.jshim_number(timeout_val);
                if (!std.math.isFinite(secs) or secs <= 0) {
                    setErr(errbuf, "haha/run: :timeout must be positive", .{});
                    return null;
                }
                const ns_float = secs * 1_000_000_000.0;
                if (ns_float >= @as(f64, @floatFromInt(std.math.maxInt(u64)))) {
                    timeout_ns = std.math.maxInt(u64);
                } else {
                    timeout_ns = @intFromFloat(ns_float);
                }
            }
        }

        const allocator = self.allocatorFor();
        const io = self.ioFor();
        const argv = [_][]const u8{ "/bin/sh", "-c", command };
        const cwd_opt: std.process.Child.Cwd = if (cwd_path) |path|
            .{ .path = path }
        else
            .inherit;
        const token = self.activeCancelToken();

        var timed_out = false;
        var cancelled = false;
        var stdout_slice: []const u8 = "";
        var stderr_slice: []const u8 = "";
        var status_val: janet.Value = shim.jshim_nil();
        var signal_val: janet.Value = shim.jshim_nil();
        var stopped = false;

        var child = std.process.spawn(io, .{
            .argv = &argv,
            .cwd = cwd_opt,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (comptime is_posix_group) 0 else null,
        }) catch |err| {
            setErr(errbuf, "failed to run command: {s}", .{@errorName(err)});
            return null;
        };
        var child_alive = true;
        defer closeChildPipes(io, &child);
        defer if (child_alive) terminateChildTree(io, &child);

        var mr_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
        var mr: std.Io.File.MultiReader = undefined;
        mr.init(allocator, io, mr_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer mr.deinit();

        const start_ns: i96 = std.Io.Timestamp.now(io, .awake).nanoseconds;
        const deadline_ns: ?i96 = if (timeout_ns == std.math.maxInt(u64))
            null
        else
            start_ns + @as(i96, @intCast(timeout_ns));
        var streams_done = false;
        while (!streams_done) {
            if (token.cancelled()) {
                cancelled = true;
                terminateChildTree(io, &child);
                child_alive = false;
                break;
            }
            var step_ns: u64 = 20_000_000;
            if (deadline_ns) |deadline| {
                const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
                if (now_ns >= deadline) {
                    timed_out = true;
                    terminateChildTree(io, &child);
                    child_alive = false;
                    break;
                }
                const remaining: i96 = deadline - now_ns;
                const remaining_u: u64 = @intCast(@min(remaining, @as(i96, std.math.maxInt(u64))));
                if (remaining_u < step_ns) step_ns = remaining_u;
                if (step_ns == 0) step_ns = 1;
            }
            const step_timeout: std.Io.Timeout = .{ .duration = .{
                .raw = .fromNanoseconds(@intCast(step_ns)),
                .clock = .awake,
            } };
            mr.fill(64, step_timeout) catch |err| switch (err) {
                error.EndOfStream => streams_done = true,
                error.Timeout => {},
                error.Canceled => {
                    cancelled = true;
                    terminateChildTree(io, &child);
                    child_alive = false;
                    break;
                },
                else => {
                    terminateChildTree(io, &child);
                    child_alive = false;
                    setErr(errbuf, "failed to run command: {s}", .{@errorName(err)});
                    return null;
                },
            };
        }

        if (streams_done) {
            mr.checkAnyError() catch |err| {
                if (child_alive) {
                    terminateChildTree(io, &child);
                    child_alive = false;
                }
                setErr(errbuf, "failed to run command: {s}", .{@errorName(err)});
                return null;
            };
        }

        var waited_term: ?std.process.Child.Term = null;
        if (!cancelled and !timed_out) {
            if (comptime is_posix_group) {
                while (true) {
                    if (token.cancelled()) {
                        cancelled = true;
                        terminateChildTree(io, &child);
                        child_alive = false;
                        break;
                    }
                    if (deadline_ns) |deadline| {
                        const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
                        if (now_ns >= deadline) {
                            timed_out = true;
                            terminateChildTree(io, &child);
                            child_alive = false;
                            break;
                        }
                    }
                    if (streams_done) {
                        if (pollReapChild(&child)) |term| {
                            waited_term = term;
                            child_alive = false;
                            break;
                        }
                    }
                    var step_ns: u64 = 20_000_000;
                    if (deadline_ns) |deadline| {
                        const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
                        if (now_ns >= deadline) continue;
                        const remaining: i96 = deadline - now_ns;
                        const remaining_u: u64 = @intCast(@min(remaining, @as(i96, std.math.maxInt(u64))));
                        if (remaining_u < step_ns) step_ns = remaining_u;
                        if (step_ns == 0) step_ns = 1;
                    }
                    std.Io.sleep(io, std.Io.Duration.fromNanoseconds(@intCast(step_ns)), .awake) catch {};
                }
            } else {
                const waited = child.wait(io) catch |err| {
                    child_alive = false;
                    setErr(errbuf, "failed to run command: {s}", .{@errorName(err)});
                    return null;
                };
                child_alive = false;
                waited_term = waited;
            }
            if (waited_term) |term| switch (term) {
                .exited => |code| {
                    status_val = janet.number(@floatFromInt(code));
                },
                .signal => |sig| {
                    signal_val = janet.number(@floatFromInt(@backingInt(sig)));
                },
                .stopped => |sig| {
                    signal_val = janet.number(@floatFromInt(@backingInt(sig)));
                    stopped = true;
                },
                .unknown => {},
            };
        }

        stdout_slice = mr.toOwnedSlice(0) catch |err| {
            if (child_alive) {
                terminateChildTree(io, &child);
                child_alive = false;
            }
            setErr(errbuf, "failed to run command: {s}", .{@errorName(err)});
            return null;
        };
        stderr_slice = mr.toOwnedSlice(1) catch |err| {
            allocator.free(stdout_slice);
            if (child_alive) {
                terminateChildTree(io, &child);
                child_alive = false;
            }
            setErr(errbuf, "failed to run command: {s}", .{@errorName(err)});
            return null;
        };

        const combined = std.mem.concat(allocator, u8, &.{ stdout_slice, stderr_slice }) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        const lock = shim.jshim_gclock();
        defer shim.jshim_gcunlock(lock);
        const fields = [_]Field{
            .{ .key = "status", .value = status_val },
            .{ .key = "signal", .value = signal_val },
            .{ .key = "stopped", .value = janet.boolean(stopped) },
            .{ .key = "timed-out", .value = janet.boolean(timed_out) },
            .{ .key = "cancelled", .value = janet.boolean(cancelled) },
            .{ .key = "stdout", .value = janet.string(stdout_slice) },
            .{ .key = "stderr", .value = janet.string(stderr_slice) },
            .{ .key = "output", .value = janet.string(combined) },
        };
        return makeStructRaw(allocator, &fields) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
    }

    fn hostTruncateOutput(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1 or args.len > 2) {
            setErr(errbuf, "haha/truncate-output expects text and an optional limit", .{});
            return null;
        }
        if (janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/truncate-output: text must be a string", .{});
            return null;
        }
        var limit: u64 = MAX_TOOL_OUTPUT_BYTES;
        if (args.len == 2) {
            if (janet.typeOf(args[1]) != janet.T_NUMBER) {
                setErr(errbuf, "haha/truncate-output: limit must be a number", .{});
                return null;
            }
            const n = shim.jshim_number(args[1]);
            if (!std.math.isFinite(n) or n < 0) {
                setErr(errbuf, "haha/truncate-output: limit must be non-negative", .{});
                return null;
            }
            const max_limit: f64 = @floatFromInt(std.math.maxInt(u64));
            if (n >= max_limit) {
                limit = std.math.maxInt(u64);
            } else {
                limit = @intFromFloat(n);
            }
        }
        const text = janet.bytes(args[0]);
        const allocator = self.allocatorFor();
        const truncated = truncateOutput(allocator, text, limit) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        return janet.string(truncated);
    }

    fn hostFsReadFile(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1 or janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/fs/read-file expects a path string", .{});
            return null;
        }
        const path = janet.bytes(args[0]);
        const allocator = self.allocatorFor();
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            self.ioFor(),
            path,
            allocator,
            .limited(16 * 1024 * 1024),
        ) catch |err| {
            setErr(errbuf, "failed to read '{s}': {s}", .{ path, @errorName(err) });
            return null;
        };
        return janet.string(bytes);
    }

    fn hostFsWriteFile(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 2) {
            setErr(errbuf, "haha/fs/write-file expects a path and data", .{});
            return null;
        }
        if (janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/fs/write-file: path must be a string", .{});
            return null;
        }
        const data_type = janet.typeOf(args[1]);
        if (data_type != janet.T_STRING and data_type != janet.T_BUFFER) {
            setErr(errbuf, "haha/fs/write-file: data must be a string", .{});
            return null;
        }
        const path = janet.bytes(args[0]);
        const data = janet.bytes(args[1]);
        if (!self.planWriteAllowed(path, errbuf)) return null;
        std.Io.Dir.cwd().writeFile(self.ioFor(), .{ .sub_path = path, .data = data }) catch |err| {
            setErr(errbuf, "failed to write '{s}': {s}", .{ path, @errorName(err) });
            return null;
        };
        return shim.jshim_nil();
    }

    fn hostFsAppendFile(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 2) {
            setErr(errbuf, "haha/fs/append-file expects a path and data", .{});
            return null;
        }
        if (janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/fs/append-file: path must be a string", .{});
            return null;
        }
        const data_type = janet.typeOf(args[1]);
        if (data_type != janet.T_STRING and data_type != janet.T_BUFFER) {
            setErr(errbuf, "haha/fs/append-file: data must be a string", .{});
            return null;
        }
        const path = janet.bytes(args[0]);
        const data = janet.bytes(args[1]);
        if (!self.planWriteAllowed(path, errbuf)) return null;
        const io = self.ioFor();
        var file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch |err| {
            setErr(errbuf, "failed to append '{s}': {s}", .{ path, @errorName(err) });
            return null;
        };
        defer file.close(io);
        const len = file.length(io) catch |err| {
            setErr(errbuf, "failed to append '{s}': {s}", .{ path, @errorName(err) });
            return null;
        };
        file.writePositionalAll(io, data, len) catch |err| {
            setErr(errbuf, "failed to append '{s}': {s}", .{ path, @errorName(err) });
            return null;
        };
        return shim.jshim_nil();
    }

    fn hostFsExists(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1 or janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/fs/exists? expects a path string", .{});
            return null;
        }
        const path = janet.bytes(args[0]);
        const stat = std.Io.Dir.cwd().statFile(self.ioFor(), path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return janet.boolean(false),
            else => {
                setErr(errbuf, "failed to stat '{s}': {s}", .{ path, @errorName(err) });
                return null;
            },
        };
        _ = stat;
        return janet.boolean(true);
    }

    fn hostFsStat(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1 or janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/fs/stat expects a path string", .{});
            return null;
        }
        const path = janet.bytes(args[0]);
        const stat = std.Io.Dir.cwd().statFile(self.ioFor(), path, .{}) catch |err| {
            setErr(errbuf, "failed to stat '{s}': {s}", .{ path, @errorName(err) });
            return null;
        };
        const allocator = self.allocatorFor();
        const lock = shim.jshim_gclock();
        defer shim.jshim_gcunlock(lock);
        const fields = [_]Field{
            .{ .key = "size", .value = janet.number(@floatFromInt(stat.size)) },
            .{ .key = "kind", .value = janet.string(@tagName(stat.kind)) },
            .{ .key = "is-dir", .value = janet.boolean(stat.kind == .directory) },
            .{ .key = "is-file", .value = janet.boolean(stat.kind == .file) },
            .{ .key = "mtime", .value = janet.number(@as(f64, @floatFromInt(stat.mtime.nanoseconds)) / 1_000_000_000.0) },
        };
        return makeStructRaw(allocator, &fields) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
    }

    fn hostFsListDir(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        var path: []const u8 = ".";
        if (args.len >= 1 and janet.typeOf(args[0]) != janet.T_NIL) {
            if (janet.typeOf(args[0]) != janet.T_STRING) {
                setErr(errbuf, "haha/fs/list-dir: path must be a string", .{});
                return null;
            }
            path = janet.bytes(args[0]);
        }
        const io = self.ioFor();
        const allocator = self.allocatorFor();
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
            setErr(errbuf, "failed to list '{s}': {s}", .{ path, @errorName(err) });
            return null;
        };
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var iterator = dir.iterate();
        while (iterator.next(io) catch |err| {
            setErr(errbuf, "failed to list '{s}': {s}", .{ path, @errorName(err) });
            return null;
        }) |entry| {
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            const copy = allocator.dupe(u8, entry.name) catch {
                setErr(errbuf, "out of memory", .{});
                return null;
            };
            names.append(allocator, copy) catch {
                setErr(errbuf, "out of memory", .{});
                return null;
            };
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        const lock = shim.jshim_gclock();
        defer shim.jshim_gcunlock(lock);
        const arr = shim.jshim_array_new(@intCast(names.items.len));
        for (names.items) |name| {
            _ = shim.jshim_array_push(arr, janet.string(name));
        }
        return arr;
    }

    fn hostFsMkdir(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1 or janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/fs/mkdir expects a path string", .{});
            return null;
        }
        const path = janet.bytes(args[0]);
        if (self.planMutationBlocked(errbuf)) return null;
        std.Io.Dir.cwd().createDirPath(self.ioFor(), path) catch |err| {
            setErr(errbuf, "failed to create directory '{s}': {s}", .{ path, @errorName(err) });
            return null;
        };
        return shim.jshim_nil();
    }

    fn hostFsRemove(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1 or janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/fs/remove expects a path string", .{});
            return null;
        }
        const path = janet.bytes(args[0]);
        if (self.planMutationBlocked(errbuf)) return null;
        const io = self.ioFor();
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
            setErr(errbuf, "failed to remove '{s}': {s}", .{ path, @errorName(err) });
            return null;
        };
        if (stat.kind == .directory) {
            std.Io.Dir.cwd().deleteTree(io, path) catch |err| {
                setErr(errbuf, "failed to remove '{s}': {s}", .{ path, @errorName(err) });
                return null;
            };
        } else {
            std.Io.Dir.cwd().deleteFile(io, path) catch |err| {
                setErr(errbuf, "failed to remove '{s}': {s}", .{ path, @errorName(err) });
                return null;
            };
        }
        return shim.jshim_nil();
    }

    fn hostFsRename(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 2 or janet.typeOf(args[0]) != janet.T_STRING or janet.typeOf(args[1]) != janet.T_STRING) {
            setErr(errbuf, "haha/fs/rename expects old and new paths", .{});
            return null;
        }
        const old_path = janet.bytes(args[0]);
        const new_path = janet.bytes(args[1]);
        if (self.planMutationBlocked(errbuf)) return null;
        const io = self.ioFor();
        const cwd = std.Io.Dir.cwd();
        cwd.rename(old_path, cwd, new_path, io) catch |err| {
            setErr(errbuf, "failed to rename '{s}' to '{s}': {s}", .{ old_path, new_path, @errorName(err) });
            return null;
        };
        return shim.jshim_nil();
    }

    fn activePlanPath(self: *Registry) ?[]const u8 {
        if (self.active) |active| {
            if (active.plan_path) |p| return p;
        }
        return self.plan_path;
    }

    fn activeApprovedFilePath(self: *Registry) ?[]const u8 {
        if (self.active) |active| return active.approved_file_path;
        return null;
    }

    fn fileToolPath(self: *Registry, allocator: std.mem.Allocator, raw_path: []const u8) ![]const u8 {
        if (self.activeApprovedFilePath()) |approved| return approved;
        return file_tools.resolvePath(allocator, self.ioFor(), self.activeCwd(), self.activeHome(), raw_path);
    }

    fn activeCwd(self: *Registry) []const u8 {
        if (self.active) |active| return active.cwd;
        return self.cwd;
    }

    fn planWriteAllowed(self: *Registry, path: []const u8, errbuf: []u8) bool {
        const plan_path = self.activePlanPath() orelse return true;
        if (plan.samePlanPath(self.allocatorFor(), self.ioFor(), self.activeCwd(), path, plan_path)) return true;
        setErr(errbuf, "{s}", .{plan.PLAN_WRITE_RESTRICTED});
        return false;
    }

    fn planMutationBlocked(self: *Registry, errbuf: []u8) bool {
        if (self.activePlanPath() == null) return false;
        setErr(errbuf, "{s}", .{plan.PLAN_WRITE_RESTRICTED});
        return true;
    }

    fn hostPlanWrite(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1 or janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/plan/write expects plan content as a string", .{});
            return null;
        }
        const plan_path = self.activePlanPath() orelse {
            setErr(errbuf, "plan mode is not active", .{});
            return null;
        };
        if (!self.planWriteAllowed(plan_path, errbuf)) return null;
        const content = janet.bytes(args[0]);
        const io = self.ioFor();
        if (std.fs.path.dirname(plan_path)) |parent| {
            std.Io.Dir.cwd().createDirPath(io, parent) catch |err| {
                setErr(errbuf, "failed to create plan directory: {s}", .{@errorName(err)});
                return null;
            };
        }
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = plan_path, .data = content }) catch |err| {
            setErr(errbuf, "failed to write plan '{s}': {s}", .{ plan_path, @errorName(err) });
            return null;
        };
        const allocator = self.allocatorFor();
        const text = std.fmt.allocPrint(allocator, "Plan written to {s} ({d} chars)", .{ plan_path, content.len }) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        return janet.string(text);
    }

    fn executeStructuredOutput(self: *Registry, allocator: std.mem.Allocator, call: provider.ToolCall) !ToolOutcome {
        const capture = self.structured_capture orelse {
            return errorOutcome(allocator, "structured_output is not available");
        };
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, call.function.arguments, .{}) catch |err| {
            const message = try std.fmt.allocPrint(allocator, "invalid arguments for structured_output: {s}", .{@errorName(err)});
            return errorOutcome(allocator, limitErrorLines(allocator, message, 3));
        };
        const validation = schema_mod.parseAndValidate(allocator, capture.schema_json, parsed.value);
        switch (validation) {
            .ok => {
                const encoded = janet.encodeCanonicalJson(allocator, parsed.value) catch {
                    return errorOutcome(allocator, "out of memory");
                };
                capture.value_json = try allocator.dupe(u8, encoded);
                return .{
                    .text = "Structured output recorded.",
                    .output = "Structured output recorded.",
                    .annotation = "",
                    .is_error = false,
                };
            },
            .invalid => |reason| {
                const message = try std.fmt.allocPrint(allocator, "output does not match output_schema: {s}", .{reason});
                return errorOutcome(allocator, limitErrorLines(allocator, message, 3));
            },
            .schema => |reason| {
                const message = try std.fmt.allocPrint(allocator, "invalid output_schema: {s}", .{reason});
                return errorOutcome(allocator, limitErrorLines(allocator, message, 3));
            },
        }
    }

    fn hostSubagentOptions(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        _ = args;
        const cfg = self.subagent_options;
        const lock = shim.jshim_gclock();
        defer shim.jshim_gcunlock(lock);
        const fields = [_]Field{
            .{ .key = "allow-background", .value = janet.boolean(cfg.allow_background) },
            .{ .key = "allow-model", .value = janet.boolean(cfg.allow_model) },
            .{ .key = "allow-model-tier", .value = janet.boolean(cfg.allow_model_tier) },
            .{ .key = "default-tier", .value = if (cfg.default_tier) |t| janet.string(t) else shim.jshim_nil() },
            .{ .key = "live", .value = janet.boolean(cfg.live) },
            .{ .key = "live-lines", .value = janet.number(@floatFromInt(cfg.live_lines)) },
            .{ .key = "max-concurrent", .value = janet.number(@floatFromInt(cfg.max_concurrent)) },
        };
        return makeStructRaw(self.allocatorFor(), &fields) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
    }

    fn hostSubagentRun(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        const bridge = self.bridge orelse {
            setErr(errbuf, "subagents are not available in this session", .{});
            return null;
        };
        const run_fn = bridge.run_fn orelse {
            setErr(errbuf, "subagents are not available in this session", .{});
            return null;
        };
        if (args.len < 1) {
            setErr(errbuf, "haha/subagent/run expects a request object", .{});
            return null;
        }
        const allocator = self.allocatorFor();
        const request_json = janet.janetToCanonicalJson(allocator, args[0]) catch {
            setErr(errbuf, "failed to encode subagent request", .{});
            return null;
        };
        const invocation_id: []const u8 = if (self.active) |active| active.invocation_id else "";
        return self.subagentReplyToJanet(bridge.ctx, run_fn(bridge.ctx, allocator, request_json, invocation_id), allocator, errbuf);
    }

    fn hostSubagentMessage(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        const bridge = self.bridge orelse {
            setErr(errbuf, "subagents are not available in this session", .{});
            return null;
        };
        const message_fn = bridge.message_fn orelse {
            setErr(errbuf, "subagents are not available in this session", .{});
            return null;
        };
        if (args.len < 1) {
            setErr(errbuf, "haha/subagent/message expects a request object", .{});
            return null;
        }
        const allocator = self.allocatorFor();
        const request_json = janet.janetToCanonicalJson(allocator, args[0]) catch {
            setErr(errbuf, "failed to encode subagent message", .{});
            return null;
        };
        return self.subagentReplyToJanet(bridge.ctx, message_fn(bridge.ctx, allocator, request_json), allocator, errbuf);
    }

    fn hostSubagentStop(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        const bridge = self.bridge orelse {
            setErr(errbuf, "subagents are not available in this session", .{});
            return null;
        };
        const stop_fn = bridge.stop_fn orelse {
            setErr(errbuf, "subagents are not available in this session", .{});
            return null;
        };
        if (args.len < 1 or janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/subagent/stop expects a task id string", .{});
            return null;
        }
        const allocator = self.allocatorFor();
        const reply = stop_fn(bridge.ctx, allocator, janet.bytes(args[0]));
        return self.subagentReplyToJanet(bridge.ctx, reply, allocator, errbuf);
    }

    fn subagentReplyToJanet(
        self: *Registry,
        ctx: ?*anyopaque,
        reply: SubagentReply,
        allocator: std.mem.Allocator,
        errbuf: []u8,
    ) ?janet.Value {
        _ = ctx;
        _ = self;
        switch (reply) {
            .err => |message| {
                setErr(errbuf, "{s}", .{message});
                return null;
            },
            .ok => |json| {
                const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch {
                    setErr(errbuf, "failed to decode subagent reply", .{});
                    return null;
                };
                defer parsed.deinit();
                return janet.jsonToJanet(allocator, parsed.value) catch {
                    setErr(errbuf, "failed to convert subagent reply", .{});
                    return null;
                };
            },
        }
    }

    fn activeHome(self: *Registry) ?[]const u8 {
        if (self.env) |env| return env.get("HOME");
        return null;
    }

    fn fileOutcomeToJanet(self: *Registry, result: file_tools.ToolResult, errbuf: []u8) ?janet.Value {
        const lock = shim.jshim_gclock();
        defer shim.jshim_gcunlock(lock);
        const fields = [_]Field{
            .{ .key = "text", .value = janet.string(result.text) },
            .{ .key = "output", .value = janet.string(result.output) },
            .{ .key = "annotation", .value = janet.string(result.annotation) },
            .{ .key = "is-error", .value = janet.boolean(result.is_error) },
        };
        return makeStructRaw(self.allocatorFor(), &fields) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
    }

    fn fileInvalid(self: *Registry, errbuf: []u8, comptime fmt: []const u8, args: anytype) ?janet.Value {
        const text = std.fmt.allocPrint(self.allocatorFor(), fmt, args) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        return self.fileOutcomeToJanet(.{
            .text = text,
            .output = text,
            .annotation = "",
            .is_error = true,
        }, errbuf);
    }

    fn hostFileRead(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1) {
            return self.fileInvalid(errbuf, "invalid arguments for read: expected a JSON object", .{});
        }
        const input = args[0];
        const input_type = janet.typeOf(input);
        if (input_type != janet.T_TABLE and input_type != janet.T_STRUCT) {
            return self.fileInvalid(errbuf, "invalid arguments for read: expected a JSON object", .{});
        }
        const path = switch (lookupStringField(input, "path", "file_path")) {
            .ok => |value| value,
            .missing => return self.fileInvalid(errbuf, "invalid arguments for read: invalid parameter 'path': required", .{}),
            .wrong_type => return self.fileInvalid(errbuf, "invalid arguments for read: invalid parameter 'path': expected string", .{}),
        };
        const offset = switch (lookupIntField(input, "offset")) {
            .ok => |value| value,
            .missing => return self.fileInvalid(
                errbuf,
                "invalid arguments for read: invalid parameter 'offset': required. Pass offset. Use offset=1 for the top of the file.",
                .{},
            ),
            .wrong_type => return self.fileInvalid(
                errbuf,
                "invalid arguments for read: invalid parameter 'offset': expected integer. Pass offset. Use offset=1 for the top of the file.",
                .{},
            ),
        };
        const limit = switch (lookupIntField(input, "limit")) {
            .ok => |value| value,
            .missing => return self.fileInvalid(
                errbuf,
                "invalid arguments for read: invalid parameter 'limit': required. Pass limit. Use limit=0 to read the whole file, capped at 2000 lines.",
                .{},
            ),
            .wrong_type => return self.fileInvalid(
                errbuf,
                "invalid arguments for read: invalid parameter 'limit': expected integer. Pass limit. Use limit=0 to read the whole file, capped at 2000 lines.",
                .{},
            ),
        };
        const allocator = self.allocatorFor();
        const resolved_path = self.fileToolPath(allocator, path) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        const result = file_tools.readResolved(
            allocator,
            self.ioFor(),
            resolved_path,
            offset,
            limit,
        ) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        return self.fileOutcomeToJanet(result, errbuf);
    }

    fn hostFileWrite(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1) {
            return self.fileInvalid(errbuf, "invalid arguments for write: expected a JSON object", .{});
        }
        const input = args[0];
        const input_type = janet.typeOf(input);
        if (input_type != janet.T_TABLE and input_type != janet.T_STRUCT) {
            return self.fileInvalid(errbuf, "invalid arguments for write: expected a JSON object", .{});
        }
        const path = switch (lookupStringField(input, "path", "file_path")) {
            .ok => |value| value,
            .missing => return self.fileInvalid(errbuf, "invalid arguments for write: invalid parameter 'path': required", .{}),
            .wrong_type => return self.fileInvalid(errbuf, "invalid arguments for write: invalid parameter 'path': expected string", .{}),
        };
        const content = switch (lookupStringField(input, "content", null)) {
            .ok => |value| value,
            .missing => return self.fileInvalid(errbuf, "invalid arguments for write: invalid parameter 'content': required", .{}),
            .wrong_type => return self.fileInvalid(errbuf, "invalid arguments for write: invalid parameter 'content': expected string", .{}),
        };
        const append = switch (lookupBoolField(input, "append")) {
            .ok => |value| value,
            .wrong_type => return self.fileInvalid(errbuf, "invalid arguments for write: invalid parameter 'append': expected boolean", .{}),
        };
        const allocator = self.allocatorFor();
        const resolved_path = self.fileToolPath(allocator, path) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        const result = file_tools.writeResolved(
            allocator,
            self.ioFor(),
            self.activeCwd(),
            resolved_path,
            content,
            append,
            self.activePlanPath(),
        ) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        return self.fileOutcomeToJanet(result, errbuf);
    }

    fn hostFileEdit(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1) {
            return self.fileInvalid(errbuf, "invalid arguments for edit: expected a JSON object", .{});
        }
        const input = args[0];
        const input_type = janet.typeOf(input);
        if (input_type != janet.T_TABLE and input_type != janet.T_STRUCT) {
            return self.fileInvalid(errbuf, "invalid arguments for edit: expected a JSON object", .{});
        }
        const path = switch (lookupStringField(input, "path", "file_path")) {
            .ok => |value| value,
            .missing => return self.fileInvalid(errbuf, "invalid arguments for edit: invalid parameter 'path': required", .{}),
            .wrong_type => return self.fileInvalid(errbuf, "invalid arguments for edit: invalid parameter 'path': expected string", .{}),
        };
        const old_string = switch (lookupStringField(input, "old_string", "old")) {
            .ok => |value| value,
            .missing => return self.fileInvalid(errbuf, "invalid arguments for edit: invalid parameter 'old_string': required", .{}),
            .wrong_type => return self.fileInvalid(errbuf, "invalid arguments for edit: invalid parameter 'old_string': expected string", .{}),
        };
        const new_string = switch (lookupStringField(input, "new_string", "new")) {
            .ok => |value| value,
            .missing => return self.fileInvalid(errbuf, "invalid arguments for edit: invalid parameter 'new_string': required", .{}),
            .wrong_type => return self.fileInvalid(errbuf, "invalid arguments for edit: invalid parameter 'new_string': expected string", .{}),
        };
        const replace_all = switch (lookupBoolField(input, "replace_all")) {
            .ok => |value| value,
            .wrong_type => return self.fileInvalid(errbuf, "invalid arguments for edit: invalid parameter 'replace_all': expected boolean", .{}),
        };
        const allocator = self.allocatorFor();
        const resolved_path = self.fileToolPath(allocator, path) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        const result = file_tools.editResolved(
            allocator,
            self.ioFor(),
            self.activeCwd(),
            resolved_path,
            old_string,
            new_string,
            replace_all,
            self.activePlanPath(),
        ) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        return self.fileOutcomeToJanet(result, errbuf);
    }

    fn hostEnvCwd(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        _ = args;
        _ = errbuf;
        const cwd_text = if (self.active) |active| active.cwd else self.cwd;
        return janet.string(cwd_text);
    }

    fn hostEnvGet(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1 or janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/env/get expects a variable name", .{});
            return null;
        }
        const name = janet.bytes(args[0]);
        if (self.env) |env| {
            if (env.get(name)) |value| return janet.string(value);
        }
        return shim.jshim_nil();
    }

    fn hostJsonEncode(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1) {
            setErr(errbuf, "haha/json/encode expects a value", .{});
            return null;
        }
        const allocator = self.allocatorFor();
        const json_value = janet.janetToJson(allocator, args[0]) catch {
            setErr(errbuf, "failed to encode JSON", .{});
            return null;
        };
        const encoded = janet.encodeCanonicalJson(allocator, json_value) catch {
            setErr(errbuf, "failed to encode JSON", .{});
            return null;
        };
        return janet.string(encoded);
    }

    fn hostJsonDecode(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1 or janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/json/decode expects a JSON string", .{});
            return null;
        }
        const text = janet.bytes(args[0]);
        const allocator = self.allocatorFor();
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| {
            setErr(errbuf, "invalid JSON: {s}", .{@errorName(err)});
            return null;
        };
        return janet.jsonToJanet(allocator, parsed.value) catch {
            setErr(errbuf, "failed to decode JSON", .{});
            return null;
        };
    }

    fn hostSkillsInfo(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        _ = args;
        const allocator = self.allocatorFor();
        var preset_text: []const u8 = "catalog";
        var supports_query = false;
        var catalog_text: []const u8 = skills.render.EMPTY_CATALOG_TEXT;
        if (self.skills) |service| {
            const info = service.info(allocator) catch |err| {
                setErr(errbuf, "failed to load skill info: {s}", .{@errorName(err)});
                return null;
            };
            preset_text = info.preset.asStr();
            supports_query = info.supports_query;
            catalog_text = info.catalog;
        }
        const lock = shim.jshim_gclock();
        defer shim.jshim_gcunlock(lock);
        const fields = [_]Field{
            .{ .key = "preset", .value = janet.string(preset_text) },
            .{ .key = "supports-query", .value = janet.boolean(supports_query) },
            .{ .key = "catalog", .value = janet.string(catalog_text) },
        };
        return makeStructRaw(allocator, &fields) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
    }

    fn hostSkillsCatalog(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        _ = args;
        if (self.skills) |service| {
            const text = service.renderCatalog(self.allocatorFor()) catch |err| {
                setErr(errbuf, "failed to render skill catalog: {s}", .{@errorName(err)});
                return null;
            };
            return janet.string(text);
        }
        return janet.string(skills.render.EMPTY_CATALOG_TEXT);
    }

    fn hostSkillsSearch(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1 or janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/skills/search expects a query string", .{});
            return null;
        }
        const query = janet.bytes(args[0]);
        const allocator = self.allocatorFor();
        var hits: []const skills.SkillHit = &.{};
        var descriptions = std.StringHashMap([]const u8).init(allocator);
        if (self.skills) |service| {
            hits = service.search(allocator, query) catch |err| {
                setErr(errbuf, "failed to search skills: {s}", .{@errorName(err)});
                return null;
            };
            const records = service.discover(allocator) catch |err| {
                setErr(errbuf, "failed to discover skills: {s}", .{@errorName(err)});
                return null;
            };
            for (records) |record| {
                descriptions.put(record.name, record.description) catch {
                    setErr(errbuf, "out of memory", .{});
                    return null;
                };
            }
        }
        const lock = shim.jshim_gclock();
        defer shim.jshim_gcunlock(lock);
        const arr = shim.jshim_array_new(@intCast(hits.len));
        for (hits) |hit| {
            const field_arr = shim.jshim_array_new(@intCast(hit.matched_fields.len));
            for (hit.matched_fields) |field| {
                _ = shim.jshim_array_push(field_arr, janet.string(field.asStr()));
            }
            const fields = [_]Field{
                .{ .key = "name", .value = janet.string(hit.name) },
                .{ .key = "description", .value = janet.string(descriptions.get(hit.name) orelse "") },
                .{ .key = "score", .value = janet.number(hit.score) },
                .{ .key = "matched-fields", .value = field_arr },
            };
            const entry = makeStructRaw(allocator, &fields) catch {
                setErr(errbuf, "out of memory", .{});
                return null;
            };
            _ = shim.jshim_array_push(arr, entry);
        }
        return arr;
    }

    fn hostSkillsLoad(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1 or janet.typeOf(args[0]) != janet.T_STRING) {
            setErr(errbuf, "haha/skills/load expects a skill name", .{});
            return null;
        }
        const name = janet.bytes(args[0]);
        const service = self.skills orelse return shim.jshim_nil();
        const allocator = self.allocatorFor();
        const loaded = service.load(allocator, name) catch |err| {
            switch (err) {
                error.ContentHashMismatch => setErr(errbuf, "content hash mismatch for skill '{s}'", .{name}),
                else => setErr(errbuf, "failed to load skill '{s}': {s}", .{ name, @errorName(err) }),
            }
            return null;
        };
        const skill = loaded orelse return shim.jshim_nil();
        const lock = shim.jshim_gclock();
        defer shim.jshim_gcunlock(lock);
        const fields = [_]Field{
            .{ .key = "location", .value = janet.string(skill.record.location) },
            .{ .key = "body", .value = janet.string(skill.body) },
        };
        return makeStructRaw(allocator, &fields) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
    }

    fn hostTodoUpdate(self: *Registry, args: []const janet.Value, errbuf: []u8) ?janet.Value {
        if (args.len < 1) {
            setErr(errbuf, "haha/todo/update expects an input object", .{});
            return null;
        }
        const allocator = self.allocatorFor();
        const json_value = janet.janetToJson(allocator, args[0]) catch {
            setErr(errbuf, "failed to read todo list", .{});
            return null;
        };
        const parsed = todo.parseArgs(self.allocator, json_value) catch {
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        var list = switch (parsed) {
            .err => |message| {
                defer self.allocator.free(message);
                setErr(errbuf, "{s}", .{message});
                return null;
            },
            .ok => |value| value,
        };
        const summary = todo.summary(allocator, list.items) catch {
            list.deinit();
            setErr(errbuf, "out of memory", .{});
            return null;
        };
        defer allocator.free(summary);
        const body = if (list.items.len == 0)
            allocator.dupe(u8, "Todos cleared") catch {
                list.deinit();
                setErr(errbuf, "out of memory", .{});
                return null;
            }
        else
            todo.bodyText(allocator, list.items) catch {
                list.deinit();
                setErr(errbuf, "out of memory", .{});
                return null;
            };
        defer allocator.free(body);
        self.clearPendingTodo();
        self.pending_todo = list;
        const lock = shim.jshim_gclock();
        defer shim.jshim_gcunlock(lock);
        const fields = [_]Field{
            .{ .key = "text", .value = janet.string(summary) },
            .{ .key = "output", .value = janet.string(body) },
        };
        return makeStructRaw(allocator, &fields) catch {
            self.clearPendingTodo();
            setErr(errbuf, "out of memory", .{});
            return null;
        };
    }
};

const Field = struct {
    key: []const u8,
    value: janet.Value,
};

fn makeStructRaw(allocator: std.mem.Allocator, fields: []const Field) !janet.Value {
    if (fields.len == 0) {
        return shim.jshim_struct_new(null, null, 0);
    }
    const keys = try allocator.alloc(janet.Value, fields.len);
    defer allocator.free(keys);
    const values = try allocator.alloc(janet.Value, fields.len);
    defer allocator.free(values);
    for (fields, 0..) |field, i| {
        keys[i] = janet.keyword(field.key);
        values[i] = field.value;
    }
    return shim.jshim_struct_new(keys.ptr, values.ptr, @intCast(fields.len));
}

fn getField(value: janet.Value, name: []const u8) ?janet.Value {
    const key = janet.keyword(name);
    const t = janet.typeOf(value);
    const result = switch (t) {
        janet.T_TABLE => shim.jshim_table_get(value, key),
        janet.T_STRUCT => shim.jshim_struct_get(value, key),
        else => return null,
    };
    if (janet.typeOf(result) == janet.T_NIL) return null;
    return result;
}

fn isNullishFieldValue(value: janet.Value) bool {
    const t = janet.typeOf(value);
    if (t == janet.T_NIL) return true;
    if (t == janet.T_KEYWORD) return std.mem.eql(u8, janet.bytes(value), "null");
    return false;
}

fn getPresentField(value: janet.Value, name: []const u8) ?janet.Value {
    const v = getField(value, name) orelse return null;
    if (isNullishFieldValue(v)) return null;
    return v;
}

const StringLookup = union(enum) {
    ok: []const u8,
    missing,
    wrong_type,
};

fn lookupStringField(input: janet.Value, name: []const u8, alias: ?[]const u8) StringLookup {
    var maybe_val = getPresentField(input, name);
    if (maybe_val == null) {
        if (alias) |a| maybe_val = getPresentField(input, a);
    }
    const value = maybe_val orelse return .missing;
    if (janet.typeOf(value) == janet.T_STRING) return .{ .ok = janet.bytes(value) };
    return .wrong_type;
}

const IntLookup = union(enum) {
    ok: i64,
    missing,
    wrong_type,
};

fn lookupIntField(input: janet.Value, name: []const u8) IntLookup {
    const value = getPresentField(input, name) orelse return .missing;
    const t = janet.typeOf(value);
    if (t == janet.T_NUMBER) {
        const n = shim.jshim_number(value);
        if (!std.math.isFinite(n) or n != @floor(n)) return .wrong_type;
        if (n < -9223372036854775808.0 or n >= 9223372036854775808.0) return .wrong_type;
        return .{ .ok = @intFromFloat(n) };
    }
    if (t == janet.T_ABSTRACT) {
        const kind = shim.jshim_int_type(value);
        if (kind == 1) return .{ .ok = shim.jshim_s64(value) };
        if (kind == 2) {
            const u = shim.jshim_u64(value);
            if (u <= std.math.maxInt(i64)) return .{ .ok = @intCast(u) };
        }
    }
    return .wrong_type;
}

const BoolLookup = union(enum) {
    ok: bool,
    wrong_type,
};

fn lookupBoolField(input: janet.Value, name: []const u8) BoolLookup {
    const value = getPresentField(input, name) orelse return .{ .ok = false };
    if (janet.typeOf(value) == janet.T_BOOLEAN) return .{ .ok = janet.isTruthy(value) };
    return .wrong_type;
}

fn setErr(errbuf: []u8, comptime fmt: []const u8, args: anytype) void {
    if (errbuf.len == 0) return;
    const text = std.fmt.bufPrint(errbuf[0 .. errbuf.len - 1], fmt, args) catch {
        const fallback = "error";
        const n = @min(fallback.len, errbuf.len - 1);
        @memcpy(errbuf[0..n], fallback[0..n]);
        errbuf[n] = 0;
        return;
    };
    errbuf[text.len] = 0;
}

fn hostDispatch(
    ctx: ?*anyopaque,
    index: i32,
    argc: i32,
    argv: ?[*]const janet.Value,
    out: *janet.Value,
    errbuf: [*]u8,
    errcap: usize,
) callconv(.c) c_int {
    const registry: *Registry = @ptrCast(@alignCast(ctx orelse return 1));
    const args: []const janet.Value = if (argc > 0 and argv != null) argv.?[0..@intCast(argc)] else &.{};
    const err_slice = errbuf[0..errcap];
    if (errcap > 0) errbuf[0] = 0;
    if (registry.handleHost(index, args, err_slice)) |value| {
        out.* = value;
        return 0;
    }
    return 1;
}

fn validToolName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

fn appendRequiredUnique(required: *std.json.Array, item: std.json.Value) !void {
    if (item == .string) {
        for (required.items) |existing| {
            if (existing == .string and std.mem.eql(u8, existing.string, item.string)) return;
        }
    }
    try required.append(item);
}

fn normalizeSchema(
    allocator: std.mem.Allocator,
    raw: std.json.Value,
    errbuf: []u8,
    tool_name: []const u8,
) ?std.json.Value {
    if (raw != .object) {
        setErr(errbuf, "tool '{s}' schema must be a JSON object", .{tool_name});
        return null;
    }
    var schema = raw.object;

    const type_val = schema.get("type") orelse {
        setErr(errbuf, "tool '{s}' schema requires a \"type\" field", .{tool_name});
        return null;
    };
    if (type_val != .string or !std.mem.eql(u8, type_val.string, "object")) {
        setErr(errbuf, "tool '{s}' schema type must be \"object\"", .{tool_name});
        return null;
    }

    if (schema.get("properties")) |props_val| {
        switch (props_val) {
            .array => |arr| {
                var props: std.json.ObjectMap = .empty;
                var required = std.json.Array.init(allocator);
                var has_required = schema.get("required") != null;
                if (schema.get("required")) |existing_req| {
                    if (existing_req == .array) {
                        for (existing_req.array.items) |item| {
                            if (item != .string) {
                                setErr(errbuf, "tool '{s}' schema \"required\" entries must be strings", .{tool_name});
                                return null;
                            }
                            appendRequiredUnique(&required, item) catch {
                                setErr(errbuf, "out of memory", .{});
                                return null;
                            };
                        }
                    } else {
                        setErr(errbuf, "tool '{s}' schema \"required\" must be an array", .{tool_name});
                        return null;
                    }
                }
                for (arr.items) |entry| {
                    if (entry != .object) {
                        setErr(errbuf, "tool '{s}' schema property entries must be objects", .{tool_name});
                        return null;
                    }
                    const entry_obj = entry.object;
                    const entry_name_val = entry_obj.get("name") orelse {
                        setErr(errbuf, "tool '{s}' schema property entry requires \"name\"", .{tool_name});
                        return null;
                    };
                    if (entry_name_val != .string or entry_name_val.string.len == 0) {
                        setErr(errbuf, "tool '{s}' schema property \"name\" must be a non-empty string", .{tool_name});
                        return null;
                    }
                    var prop: std.json.ObjectMap = .empty;
                    var it = entry_obj.iterator();
                    while (it.next()) |kv| {
                        if (std.mem.eql(u8, kv.key_ptr.*, "name")) continue;
                        if (std.mem.eql(u8, kv.key_ptr.*, "required")) {
                            const entry_required = switch (kv.value_ptr.*) {
                                .bool => |b| b,
                                else => false,
                            };
                            if (entry_required) {
                                has_required = true;
                                const req_item: std.json.Value = .{ .string = entry_name_val.string };
                                appendRequiredUnique(&required, req_item) catch {
                                    setErr(errbuf, "out of memory", .{});
                                    return null;
                                };
                            }
                            continue;
                        }
                        prop.put(allocator, kv.key_ptr.*, kv.value_ptr.*) catch {
                            setErr(errbuf, "out of memory", .{});
                            return null;
                        };
                    }
                    if (prop.get("type") == null) {
                        prop.put(allocator, "type", .{ .string = "string" }) catch {
                            setErr(errbuf, "out of memory", .{});
                            return null;
                        };
                    }
                    props.put(allocator, entry_name_val.string, .{ .object = prop }) catch {
                        setErr(errbuf, "out of memory", .{});
                        return null;
                    };
                }
                var rebuilt: std.json.ObjectMap = .empty;
                var sit = schema.iterator();
                while (sit.next()) |kv| {
                    if (std.mem.eql(u8, kv.key_ptr.*, "properties") or std.mem.eql(u8, kv.key_ptr.*, "required")) continue;
                    rebuilt.put(allocator, kv.key_ptr.*, kv.value_ptr.*) catch {
                        setErr(errbuf, "out of memory", .{});
                        return null;
                    };
                }
                rebuilt.put(allocator, "properties", .{ .object = props }) catch {
                    setErr(errbuf, "out of memory", .{});
                    return null;
                };
                if (has_required and required.items.len > 0) {
                    rebuilt.put(allocator, "required", .{ .array = required }) catch {
                        setErr(errbuf, "out of memory", .{});
                        return null;
                    };
                }
                schema = rebuilt;
            },
            .object => {},
            else => {
                setErr(errbuf, "tool '{s}' schema properties must be an object or array", .{tool_name});
                return null;
            },
        }
    }

    if (schema.get("required")) |req| {
        if (req != .array) {
            setErr(errbuf, "tool '{s}' schema \"required\" must be an array", .{tool_name});
            return null;
        }
        for (req.array.items) |item| {
            if (item != .string) {
                setErr(errbuf, "tool '{s}' schema \"required\" entries must be strings", .{tool_name});
                return null;
            }
        }
    }

    return .{ .object = schema };
}

fn errorOutcome(allocator: std.mem.Allocator, message: []const u8) !ToolOutcome {
    const msg = try allocator.dupe(u8, message);
    return .{
        .text = msg,
        .output = msg,
        .annotation = "",
        .is_error = true,
    };
}

fn fieldBytes(value: janet.Value) ?[]const u8 {
    const t = janet.typeOf(value);
    if (t == janet.T_STRING or t == janet.T_KEYWORD or t == janet.T_SYMBOL or t == janet.T_BUFFER) {
        return janet.bytes(value);
    }
    return null;
}

/// Janet value types that stringify into a permission scope: strings, buffers,
/// keywords and symbols.
fn isScopeText(value_type: c_int) bool {
    return value_type == janet.T_STRING or value_type == janet.T_BUFFER or
        value_type == janet.T_KEYWORD or value_type == janet.T_SYMBOL;
}

fn outcomeFromJanet(registry: *Registry, allocator: std.mem.Allocator, value: janet.Value) !ToolOutcome {
    const t = janet.typeOf(value);
    if (t == janet.T_STRING or t == janet.T_KEYWORD or t == janet.T_SYMBOL or t == janet.T_BUFFER) {
        const text = try allocator.dupe(u8, janet.bytes(value));
        return .{
            .text = text,
            .output = text,
            .annotation = "",
            .is_error = false,
        };
    }
    if (t == janet.T_TABLE or t == janet.T_STRUCT) {
        const llm_field = if (getField(value, "llm-output")) |v| fieldBytes(v) else null;
        const llm_field2 = if (llm_field == null) (if (getField(value, "llm_output")) |v| fieldBytes(v) else null) else llm_field;
        const llm_field3 = if (llm_field2 == null) (if (getField(value, "text")) |v| fieldBytes(v) else null) else llm_field2;
        const output_field = if (getField(value, "output")) |v| fieldBytes(v) else null;
        const annotation_field = if (getField(value, "annotation")) |v| fieldBytes(v) else null;
        const annotation: []const u8 = annotation_field orelse "";
        const is_error = if (getField(value, "is-error")) |v|
            janet.isTruthy(v)
        else if (getField(value, "is_error")) |v|
            janet.isTruthy(v)
        else
            false;

        const output_src: []const u8 = output_field orelse llm_field3 orelse "";
        const output = try allocator.dupe(u8, output_src);
        const annotation_copy = try allocator.dupe(u8, annotation);
        const text = if (llm_field3) |explicit|
            try allocator.dupe(u8, explicit)
        else
            try combineOutputAnnotation(allocator, output, annotation_copy);
        return .{
            .text = text,
            .output = output,
            .annotation = annotation_copy,
            .is_error = is_error,
        };
    }
    const text = try registry.runtime.valueToOwnedString(value);
    return .{
        .text = text,
        .output = text,
        .annotation = "",
        .is_error = false,
    };
}

fn parseAudiences(value: janet.Value, errbuf: []u8) ?u8 {
    const t = janet.typeOf(value);
    if (t == janet.T_STRING or t == janet.T_SYMBOL or t == janet.T_KEYWORD) {
        const name = janet.bytes(value);
        return Audience.parseName(name) orelse {
            setErr(errbuf, "invalid audience '{s}'", .{name});
            return null;
        };
    }
    if (t == janet.T_ARRAY or t == janet.T_TUPLE) {
        const len_i = shim.jshim_len(value);
        const len: usize = if (len_i > 0) @intCast(len_i) else 0;
        if (len == 0) {
            setErr(errbuf, "audience list must not be empty", .{});
            return null;
        }
        var bits: u8 = 0;
        for (0..len) |i| {
            const item = shim.jshim_getindex(value, @intCast(i));
            const it = janet.typeOf(item);
            if (it != janet.T_STRING and it != janet.T_SYMBOL and it != janet.T_KEYWORD) {
                setErr(errbuf, "audience entries must be strings", .{});
                return null;
            }
            const name = janet.bytes(item);
            const parsed = Audience.parseName(name) orelse {
                setErr(errbuf, "invalid audience '{s}'", .{name});
                return null;
            };
            bits |= parsed;
        }
        return bits;
    }
    setErr(errbuf, "audiences must be a string or array of strings", .{});
    return null;
}

fn isSubagentToolName(name: []const u8) bool {
    return std.mem.eql(u8, name, "task") or
        std.mem.eql(u8, name, "task_message") or
        std.mem.eql(u8, name, "task_stop");
}

pub fn limitErrorLines(allocator: std.mem.Allocator, message: []const u8, max_lines: usize) []const u8 {
    var line_count: usize = 1;
    var i: usize = 0;
    while (i < message.len) : (i += 1) {
        if (message[i] == '\n') {
            if (line_count >= max_lines) {
                const clipped = std.fmt.allocPrint(allocator, "{s}\n... (more validation errors omitted)", .{message[0..i]}) catch return message;
                return clipped;
            }
            line_count += 1;
        }
    }
    return message;
}

fn combineOutputAnnotation(allocator: std.mem.Allocator, output: []const u8, annotation: []const u8) ![]u8 {
    if (annotation.len == 0) return allocator.dupe(u8, output);
    if (output.len == 0) return allocator.dupe(u8, annotation);
    const needs_newline = !std.mem.endsWith(u8, output, "\n");
    if (needs_newline) {
        return std.mem.concat(allocator, u8, &.{ output, "\n", annotation });
    }
    return std.mem.concat(allocator, u8, &.{ output, annotation });
}

pub fn truncateOutput(allocator: std.mem.Allocator, text: []const u8, limit: u64) ![]u8 {
    const n: u64 = text.len;
    if (n <= limit) return allocator.dupe(u8, text);
    const half = limit / 2;
    const head_end = text_mod.floorCharBoundary(text, half);
    const tail_start = text_mod.floorCharBoundary(text, n - half);
    const omitted = tail_start - head_end;
    const marker = try std.fmt.allocPrint(allocator, "\n... [{d} bytes omitted] ...\n", .{omitted});
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, text[0..@intCast(head_end)]);
    try out.appendSlice(allocator, marker);
    try out.appendSlice(allocator, text[@intCast(tail_start)..]);
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn testCall(name: []const u8, arguments: []const u8) provider.ToolCall {
    return .{
        .id = "call_1",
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

fn tempPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
}

fn evalInline(reg: *Registry, source: []const u8) janet.EvalResult {
    const tool_count = reg.tools.items.len;
    const hint_count = reg.hints.items.len;
    reg.loading_builtin = false;
    reg.current_source = "inline.janet";
    reg.bindHost();
    const result = reg.runtime.eval(source, "inline.janet");
    if (result == .err) {
        reg.rollbackRegistrations(tool_count, hint_count);
    }
    return result;
}

test "tool definitions describe the embedded bash function schema" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const defs = reg.definitions(arena);
    try std.testing.expectEqual(@as(usize, 10), defs.len);
    try std.testing.expectEqualStrings("todo_write", defs[2].function.name);
    try std.testing.expectEqualStrings("plan_write", defs[3].function.name);
    const def = defs[0];
    try std.testing.expectEqualStrings("function", def.kind);
    try std.testing.expectEqualStrings(BASH_TOOL_NAME, def.function.name);
    try std.testing.expect(def.function.description.len > 0);
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"The shell command to execute.\"}},\"required\":[\"command\"]}",
        def.function.parameters_json,
    );
    const encoded = try provider.encodeToolDef(arena, def);
    try expectContains(encoded, "\"type\":\"function\"");
    try expectContains(encoded, "\"name\":\"bash\"");
    try expectContains(encoded, "\"parameters\":{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"The shell command to execute.\"}},\"required\":[\"command\"]}");
}

test "tool call summary renders parsed bash commands and fallbacks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const parsed = try reg.callInfo(arena, testCall("bash", "{\"command\":\"ls -la\"}"));
    try std.testing.expectEqualStrings("bash", parsed.name);
    try std.testing.expectEqualStrings("ls -la", parsed.summary);
    const malformed = try reg.callInfo(arena, testCall("bash", "{broken"));
    try std.testing.expectEqualStrings("bash", malformed.name);
    try std.testing.expectEqualStrings("{broken", malformed.summary);
    const unknown = try reg.callInfo(arena, testCall("grep", "{\"path\":\"x\"}"));
    try std.testing.expectEqualStrings("grep", unknown.name);
    try std.testing.expectEqualStrings("{\"path\":\"x\"}", unknown.summary);
}

test "tool execute rejects malformed missing empty and unknown calls" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();
    const io = std.testing.io;

    const malformed = try reg.execute(arena, io, testCall("bash", "{broken"));
    try std.testing.expect(malformed.is_error and std.mem.indexOf(u8, malformed.text, "invalid arguments") != null);

    const missing = try reg.execute(arena, io, testCall("bash", "{}"));
    try std.testing.expect(missing.is_error and std.mem.indexOf(u8, missing.text, "invalid arguments") != null);

    const empty = try reg.execute(arena, io, testCall("bash", "{\"command\":\"\"}"));
    try std.testing.expect(empty.is_error and std.mem.indexOf(u8, empty.text, "invalid arguments") != null);
    try std.testing.expectEqualStrings(
        "invalid arguments for bash: expected a JSON object with a non-empty string field 'command'",
        empty.text,
    );

    const blank = try reg.execute(arena, io, testCall("bash", "{\"command\":\"   \"}"));
    try std.testing.expect(blank.is_error and std.mem.indexOf(u8, blank.text, "invalid arguments") != null);

    const unknown = try reg.execute(arena, io, testCall("grep", "{\"path\":\"x\"}"));
    try std.testing.expect(unknown.is_error and std.mem.indexOf(u8, unknown.text, "unknown tool 'grep'") != null);
}

test "tool execute runs bash commands through /bin/sh and annotates output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();
    const io = std.testing.io;

    const ok = try reg.execute(arena, io, testCall("bash", "{\"command\":\"printf 'out'; printf 'err' >&2\"}"));
    try std.testing.expect(!ok.is_error);
    try std.testing.expectEqualStrings("outerr\nExit code: 0", ok.text);
    try std.testing.expectEqualStrings("outerr", ok.output);
    try std.testing.expectEqualStrings("Exit code: 0", ok.annotation);

    const silent = try reg.execute(arena, io, testCall("bash", "{\"command\":\"true\"}"));
    try std.testing.expect(!silent.is_error);
    try std.testing.expectEqualStrings("Exit code: 0", silent.text);
    try std.testing.expectEqualStrings("", silent.output);
    try std.testing.expectEqualStrings("Exit code: 0", silent.annotation);

    const failed = try reg.execute(arena, io, testCall("bash", "{\"command\":\"printf 'x'; exit 3\"}"));
    try std.testing.expect(failed.is_error);
    try std.testing.expectEqualStrings("x\nExit code: 3", failed.text);
    try std.testing.expectEqualStrings("x", failed.output);
    try std.testing.expectEqualStrings("Exit code: 3", failed.annotation);

    const stderr_only = try reg.execute(arena, io, testCall("bash", "{\"command\":\"printf 'oops' >&2\"}"));
    try std.testing.expect(!stderr_only.is_error);
    try std.testing.expectEqualStrings("oops\nExit code: 0", stderr_only.text);

    const big = try reg.execute(arena, io, testCall("bash", "{\"command\":\"printf '%020000d' 1\"}"));
    try std.testing.expect(!big.is_error);
    try expectContains(big.text, "bytes omitted");
    try expectContains(big.output, "bytes omitted");
    try std.testing.expectEqualStrings("Exit code: 0", big.annotation);
}

test "truncate_output keeps short text and splits long output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("short", try truncateOutput(arena, "short", 10));

    const long = try repeated(arena, "x", 100);
    const cut = try truncateOutput(arena, long, 20);
    try std.testing.expect(std.mem.startsWith(u8, cut, "xxxxxxxxxx"));
    try std.testing.expect(std.mem.endsWith(u8, cut, "xxxxxxxxxx"));
    try expectContains(cut, "... [80 bytes omitted] ...");
    try std.testing.expectEqual(@as(usize, 20) + "\n... [80 bytes omitted] ...\n".len, cut.len);

    const utf8 = try repeated(arena, "é", 10);
    const cut_utf8 = try truncateOutput(arena, utf8, 11);
    try std.testing.expect(std.mem.startsWith(u8, cut_utf8, "éé"));
    try std.testing.expect(std.mem.endsWith(u8, cut_utf8, "ééé"));
    try expectContains(cut_utf8, "... [10 bytes omitted] ...");
}

test "host truncate-output clamps limits above u64 range" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    switch (evalInline(&reg, "(haha/truncate-output \"short\" 1e20)")) {
        .ok => |value| try std.testing.expectEqualStrings("short", janet.bytes(value)),
        .err => |message| {
            std.debug.print("truncate limit error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }
}

test "tool registration rejects invalid required entries and deduplicates names" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const invalid =
        \\(haha/register-tool
        \\  {:name "bad"
        \\   :description "Props with bad required"
        \\   :schema {:type "object" :properties [] :required [42]}
        \\   :handler (fn [input] "ok")})
        \\
    ;
    switch (evalInline(&reg, invalid)) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try expectContains(message, "required"),
    }
    try std.testing.expect(reg.findTool("bad") == null);

    const dedup =
        \\(haha/register-tool
        \\  {:name "dedup"
        \\   :description "Dedup required names"
        \\   :schema {:type "object"
        \\            :properties [{:name "path" :required true}]
        \\            :required ["path"]}
        \\   :handler (fn [input] "ok")})
        \\
    ;
    switch (evalInline(&reg, dedup)) {
        .ok => {},
        .err => |message| {
            std.debug.print("dedup schema error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }
    const tool = reg.findTool("dedup") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}",
        tool.schema_json,
    );
}

test "tool registration custom handlers results headers and prompt hints" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();
    const io = std.testing.io;

    const source =
        \\(haha/register-tool
        \\  {:name "echo"
        \\   :description "Echo a message"
        \\   :schema {:type "object" :properties {:msg {:type "string"}} :required ["msg"]}
        \\   :header (fn [input] (when (get input :msg) (string "H:" (get input :msg))))
        \\   :handler (fn [input] (string "echo:" (get input :msg)))})
        \\(haha/register-tool
        \\  {:name "struct_result"
        \\   :description "Return a structured result"
        \\   :schema {:type "object"}
        \\   :handler (fn [input] {:text "llm text" :output "raw out" :annotation "done" :is-error true})})
        \\(haha/register-tool
        \\  {:name "derived_result"
        \\   :description "Return output and annotation"
        \\   :schema {:type "object"}
        \\   :handler (fn [input] {:output "raw" :annotation "note"})})
        \\(haha/register-tool
        \\  {:name "error_tool"
        \\   :description "Raise an error"
        \\   :schema {:type "object"}
        \\   :handler (fn [input] (error "kaboom"))})
        \\(haha/register-prompt-hint "hint one")
        \\(haha/register-prompt-hint {:slot "system" :content "hint two"})
        \\(haha/register-prompt-hint {:slot "unknown" :content "ignored"})
        \\
    ;
    switch (evalInline(&reg, source)) {
        .ok => {},
        .err => |message| {
            std.debug.print("inline source error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }

    const echo_out = try reg.execute(arena, io, testCall("echo", "{\"msg\":\"hi\"}"));
    try std.testing.expect(!echo_out.is_error);
    try std.testing.expectEqualStrings("echo:hi", echo_out.text);
    try std.testing.expectEqualStrings("echo:hi", echo_out.output);
    try std.testing.expectEqualStrings("", echo_out.annotation);

    const echo_info = try reg.callInfo(arena, testCall("echo", "{\"msg\":\"hi\"}"));
    try std.testing.expectEqualStrings("echo", echo_info.name);
    try std.testing.expectEqualStrings("H:hi", echo_info.summary);
    const echo_bad_info = try reg.callInfo(arena, testCall("echo", "{broken"));
    try std.testing.expectEqualStrings("{broken", echo_bad_info.summary);
    const echo_no_msg = try reg.callInfo(arena, testCall("echo", "{}"));
    try std.testing.expectEqualStrings("{}", echo_no_msg.summary);

    const structured = try reg.execute(arena, io, testCall("struct_result", "{}"));
    try std.testing.expect(structured.is_error);
    try std.testing.expectEqualStrings("llm text", structured.text);
    try std.testing.expectEqualStrings("raw out", structured.output);
    try std.testing.expectEqualStrings("done", structured.annotation);

    const derived = try reg.execute(arena, io, testCall("derived_result", "{}"));
    try std.testing.expect(!derived.is_error);
    try std.testing.expectEqualStrings("raw\nnote", derived.text);
    try std.testing.expectEqualStrings("raw", derived.output);
    try std.testing.expectEqualStrings("note", derived.annotation);

    const errored = try reg.execute(arena, io, testCall("error_tool", "{}"));
    try std.testing.expect(errored.is_error);
    try expectContains(errored.text, "kaboom");
    try std.testing.expectEqualStrings("", errored.annotation);

    const hints = reg.promptHints();
    try std.testing.expectEqual(@as(usize, 4), hints.len);
    try std.testing.expect(std.mem.indexOf(u8, hints[0], "todo_write") != null);
    try std.testing.expectEqualStrings(
        "- When using the **read** tool, only read the sections you actually need.",
        hints[1],
    );
    try std.testing.expectEqualStrings("hint one", hints[2]);
    try std.testing.expectEqualStrings("hint two", hints[3]);
}

test "tool execution returns an error when janet is interrupted" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const source =
        \\(haha/register-tool
        \\  {:name "loop"
        \\   :description "Never returns"
        \\   :schema {:type "object"}
        \\   :handler (fn [input] (while true nil))})
        \\
    ;
    switch (evalInline(&reg, source)) {
        .ok => {},
        .err => |message| {
            std.debug.print("loop tool error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }

    const Worker = struct {
        fn run(registry: *Registry, allocator: std.mem.Allocator, out: *?ToolOutcome, failed: *bool) void {
            out.* = registry.execute(allocator, std.testing.io, testCall("loop", "{}")) catch blk: {
                failed.* = true;
                break :blk null;
            };
        }
    };
    var outcome: ?ToolOutcome = null;
    var failed = false;
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &reg, arena, &outcome, &failed });
    reg.runtime.interrupt();
    thread.join();

    try std.testing.expect(!failed);
    const result = outcome orelse return error.TestUnexpectedResult;
    try std.testing.expect(result.is_error);
    try std.testing.expectEqualStrings("interrupted", result.text);
}

test "tool registration rejects duplicates and invalid schemas" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const duplicate_src =
        \\(haha/register-tool {:name "dup" :description "One" :schema {:type "object"} :handler (fn [input] "a")})
        \\(haha/register-tool {:name "dup" :description "Two" :schema {:type "object"} :handler (fn [input] "b")})
        \\
    ;
    switch (evalInline(&reg, duplicate_src)) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try expectContains(message, "duplicate tool 'dup'"),
    }
    try std.testing.expect(reg.findTool("dup") == null);

    const reserved_src =
        \\(haha/register-tool {:name "structured_output" :description "Shadow" :schema {:type "object"} :handler (fn [input] "x")})
        \\
    ;
    switch (evalInline(&reg, reserved_src)) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try expectContains(message, "reserved"),
    }
    try std.testing.expect(reg.findTool("structured_output") == null);

    const invalid_sources = [_][]const u8{
        "(haha/register-tool {:name \"bad\" :description \"x\" :schema {:type \"string\"} :handler (fn [input] \"a\")})",
        "(haha/register-tool {:name \"bad\" :description \"x\" :schema {} :handler (fn [input] \"a\")})",
        "(haha/register-tool {:name \"bad\" :description \"x\" :schema \"nope\" :handler (fn [input] \"a\")})",
        "(haha/register-tool {:name \"bad name\" :description \"x\" :schema {:type \"object\"} :handler (fn [input] \"a\")})",
        "(haha/register-tool {:name \"bad\" :description \"\" :schema {:type \"object\"} :handler (fn [input] \"a\")})",
        "(haha/register-tool {:name \"bad\" :description \"x\" :schema {:type \"object\"} :handler 3})",
        "(haha/register-tool {:name \"bad\" :description \"x\" :schema {:type \"object\"} :handler (fn [input] \"a\")}) (haha/register-tool {:name \"bad\" :description \"x\" :schema {:type \"object\"} :handler (fn [input] \"b\")})",
    };
    for (invalid_sources) |source| {
        switch (evalInline(&reg, source)) {
            .ok => return error.TestUnexpectedResult,
            .err => {},
        }
        try std.testing.expect(reg.findTool("bad") == null);
    }
}

test "tool registration accepts properties array schema and rejects oversized prompt hints" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const source =
        \\(haha/register-tool
        \\  {:name "props"
        \\   :description "Properties array schema"
        \\   :schema {:type "object"
        \\            :properties [{:name "path" :type "string" :description "A path" :required true}
        \\                         {:name "count" :type "integer"}]}
        \\   :handler (fn [input] "ok")})
        \\
    ;
    switch (evalInline(&reg, source)) {
        .ok => {},
        .err => |message| {
            std.debug.print("props schema error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }
    const tool = reg.findTool("props") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"count\":{\"type\":\"integer\"},\"path\":{\"type\":\"string\",\"description\":\"A path\"}},\"required\":[\"path\"]}",
        tool.schema_json,
    );

    const big_hint = try repeated(arena, "x", MAX_PROMPT_HINT_BYTES + 1);
    const hint_source = try std.fmt.allocPrint(
        arena,
        "(haha/register-prompt-hint \"{s}\")",
        .{big_hint},
    );
    switch (evalInline(&reg, hint_source)) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try expectContains(message, "prompt hint"),
    }
}

test "host run context env json and fs helpers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "work");
    const root = try tempPath(arena, &tmp);
    const work_path = try std.fs.path.join(arena, &.{ root, "work" });

    var env_map = try test_support.EnvMap.fromPairs(arena, &[_][2][]const u8{
        .{ "HAHA_TEST_ENV", "probe-value" },
    });
    var reg = try Registry.init(arena, std.testing.io, .{
        .env = env_map.env(),
        .cwd = root,
    });
    defer reg.deinit();
    const io = std.testing.io;

    const source = try std.fmt.allocPrint(arena,
        \\(haha/register-tool
        \\  {{:name "probe"
        \\   :description "Probe host functions"
        \\   :timeout 5
        \\   :schema {{:type "object"}}
        \\   :handler (fn [input]
        \\     (def ctx (haha/context))
        \\     (def cwdres (haha/run "pwd" {{:cwd "{s}"}}))
        \\     (def timeoutres (haha/run "sleep 2" {{:timeout 0.05}}))
        \\     (def decoded (haha/json/decode "{{\"b\":2,\"a\":[1,true,\"x\"]}}"))
        \\     (def data
        \\       {{:context-name (get ctx :name)
        \\         :context-cwd (get ctx :cwd)
        \\         :context-timeout (get ctx :timeout)
        \\         :cwd-output (string/trim (get cwdres :output))
        \\         :cwd-status (get cwdres :status)
        \\         :timed-out (get timeoutres :timed-out)
        \\         :encoded (haha/json/encode decoded)
        \\         :env-val (haha/env/get "HAHA_TEST_ENV")
        \\         :env-missing (haha/env/get "HAHA_MISSING_ENV")
        \\         :env-cwd (haha/env/cwd)}})
        \\     {{:text (haha/json/encode data) :output "ok"}})
        \\  }})
        \\
    , .{work_path});
    switch (evalInline(&reg, source)) {
        .ok => {},
        .err => |message| {
            std.debug.print("probe source error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }
    const out = try reg.execute(arena, io, testCall("probe", "{}"));
    try std.testing.expect(!out.is_error);
    try expectContains(out.text, "\"context-name\":\"probe\"");
    try expectContains(out.text, "\"context-cwd\":");
    try expectContains(out.text, root);
    try expectContains(out.text, "\"context-timeout\":5");
    try expectContains(out.text, "\"cwd-status\":0");
    try expectContains(out.text, "\"timed-out\":true");
    try expectContains(out.text, "\"encoded\":\"{\\\"a\\\":[1,true,\\\"x\\\"],\\\"b\\\":2}\"");
    try expectContains(out.text, "\"env-val\":\"probe-value\"");
    try expectContains(out.text, "\"env-cwd\":");
    try expectContains(out.text, "work");

    // Filesystem helper tool.
    const fs_source = try std.fmt.allocPrint(arena,
        \\(haha/register-tool
        \\  {{:name "fsprobe"
        \\   :description "Probe fs helpers"
        \\   :schema {{:type "object"}}
        \\   :handler (fn [input]
        \\     (def base "{s}")
        \\     (haha/fs/mkdir (string base "/fsdir"))
        \\     (haha/fs/write-file (string base "/fsdir/a.txt") "hello")
        \\     (haha/fs/append-file (string base "/fsdir/a.txt") " world")
        \\     (def content (haha/fs/read-file (string base "/fsdir/a.txt")))
        \\     (def st (haha/fs/stat (string base "/fsdir/a.txt")))
        \\     (haha/fs/rename (string base "/fsdir/a.txt") (string base "/fsdir/b.txt"))
        \\     (def names (haha/fs/list-dir (string base "/fsdir")))
        \\     (def exists_before (haha/fs/exists? (string base "/fsdir/b.txt")))
        \\     (haha/fs/remove (string base "/fsdir/b.txt"))
        \\     (def exists_after (haha/fs/exists? (string base "/fsdir/b.txt")))
        \\     (def data
        \\       {{:content content
        \\         :size (get st :size)
        \\         :kind (get st :kind)
        \\         :is-file (get st :is-file)
        \\         :names names
        \\         :exists-before exists_before
        \\         :exists-after exists_after}})
        \\     {{:text (haha/json/encode data) :output "fs"}})
        \\  }})
        \\
    , .{root});
    switch (evalInline(&reg, fs_source)) {
        .ok => {},
        .err => |message| {
            std.debug.print("fs source error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }
    const fs_out = try reg.execute(arena, io, testCall("fsprobe", "{}"));
    try std.testing.expect(!fs_out.is_error);
    try expectContains(fs_out.text, "\"content\":\"hello world\"");
    try expectContains(fs_out.text, "\"size\":11");
    try expectContains(fs_out.text, "\"kind\":\"file\"");
    try expectContains(fs_out.text, "\"is-file\":true");
    try expectContains(fs_out.text, "\"names\":[\"b.txt\"]");
    try expectContains(fs_out.text, "\"exists-before\":true");
    try expectContains(fs_out.text, "\"exists-after\":false");
}

test "user tools directory loads valid tools and skips missing directories" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(arena, &tmp);

    // Missing tools directory is fine.
    {
        var reg = try Registry.init(arena, std.testing.io, .{ .config_dir = root });
        defer reg.deinit();
        try std.testing.expectEqual(@as(usize, 10), reg.definitions(arena).len);
    }

    try tmp.dir.createDirPath(std.testing.io, "tools");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tools/a_valid.janet",
        .data =
        \\(haha/register-tool
        \\  {:name "valid"
        \\   :description "Valid user tool"
        \\   :schema {:type "object" :properties {:x {:type "string"}}}
        \\   :handler (fn [input] "ok")})
        \\(haha/register-prompt-hint "user hint")
        \\
        ,
    });
    var cap = test_support.Capture.init(arena);
    var reg = try Registry.init(arena, std.testing.io, .{
        .config_dir = root,
        .output = cap.output(),
    });
    defer reg.deinit();
    try std.testing.expectEqual(@as(usize, 11), reg.definitions(arena).len);
    try std.testing.expect(reg.findTool("bash") != null);
    try std.testing.expect(reg.findTool("skill") != null);
    try std.testing.expect(reg.findTool("valid") != null);
    const tool = reg.findTool("valid").?;
    try std.testing.expect(!tool.builtin);
    try std.testing.expectEqual(@as(usize, 3), reg.promptHints().len);
    try std.testing.expectEqualStrings("user hint", reg.promptHints()[2]);
}

test "user tools directory warns and rolls back syntax and runtime errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(arena, &tmp);
    try tmp.dir.createDirPath(std.testing.io, "tools");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tools/a_valid.janet",
        .data =
        \\(haha/register-tool {:name "valid" :description "Valid" :schema {:type "object"} :handler (fn [input] "ok")})
        \\
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tools/b_syntax.janet",
        .data = "(haha/register-tool {:name \"broken\"",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tools/c_partial.janet",
        .data =
        \\(haha/register-tool {:name "partial" :description "Partial" :schema {:type "object"} :handler (fn [input] "ok")})
        \\(haha/register-prompt-hint "partial hint")
        \\(error "boom")
        \\
        ,
    });

    var cap = test_support.Capture.init(arena);
    var reg = try Registry.init(arena, std.testing.io, .{
        .config_dir = root,
        .output = cap.output(),
    });
    defer reg.deinit();
    try std.testing.expectEqual(@as(usize, 11), reg.definitions(arena).len);
    try std.testing.expect(reg.findTool("valid") != null);
    try std.testing.expect(reg.findTool("broken") == null);
    try std.testing.expect(reg.findTool("partial") == null);
    try std.testing.expectEqual(@as(usize, 2), reg.promptHints().len);
    try std.testing.expect(std.mem.indexOf(u8, reg.promptHints()[0], "todo_write") != null);
    const warnings = cap.stderrText();
    try std.testing.expect(std.mem.indexOf(u8, warnings, "a_valid.janet") == null);
    try expectContains(warnings, "b_syntax.janet");
    try expectContains(warnings, "c_partial.janet");
    try expectContains(warnings, "warning:");
    try expectContains(warnings, "boom");
}

test "user tools directory warns on duplicate tools and preserves the winner" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(arena, &tmp);
    try tmp.dir.createDirPath(std.testing.io, "tools");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tools/a_first.janet",
        .data =
        \\(haha/register-tool {:name "winner" :description "First" :schema {:type "object"} :handler (fn [input] "first")})
        \\
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tools/b_second.janet",
        .data =
        \\(haha/register-tool {:name "winner" :description "Second" :schema {:type "object"} :handler (fn [input] "second")})
        \\
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tools/c_conflict.janet",
        .data =
        \\(haha/register-tool {:name "other" :description "Other" :schema {:type "object"} :handler (fn [input] "other")})
        \\(haha/register-tool {:name "bash" :description "Conflict" :schema {:type "object"} :handler (fn [input] "conflict")})
        \\
        ,
    });
    var cap = test_support.Capture.init(arena);
    var reg = try Registry.init(arena, std.testing.io, .{
        .config_dir = root,
        .output = cap.output(),
    });
    defer reg.deinit();
    const winner = reg.findTool("winner").?;
    try std.testing.expectEqualStrings("First", winner.description);
    const bash = reg.findTool("bash").?;
    try std.testing.expectEqualStrings(
        "Run a shell command with /bin/sh -c in the current working directory.",
        bash.description,
    );
    try std.testing.expect(reg.findTool("other") == null);
    try std.testing.expectEqual(@as(usize, 11), reg.definitions(arena).len);
    const warnings = cap.stderrText();
    try expectContains(warnings, "duplicate tool 'winner'");
    try expectContains(warnings, "b_second.janet");
    try expectContains(warnings, "duplicate tool 'bash'");
    try expectContains(warnings, "c_conflict.janet");
}

fn writeTestSkill(memfs: *test_support.MemFs, path: []const u8, name: []const u8, desc: []const u8) !void {
    const content = try std.fmt.allocPrint(
        memfs.allocator,
        "---\nname: {s}\ndescription: {s}\ntags: [git]\n---\nbody for {s}\n",
        .{ name, desc, name },
    );
    try memfs.writeText(path, content);
}

test "embedded skill tool definition and schema vary by preset" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memfs = test_support.MemFs.init(arena);
    try writeTestSkill(&memfs, "/cfg/skills/release/SKILL.md", "release", "Cut a tagged release");
    var env_map = try test_support.EnvMap.fromPairs(arena, &[_][2][]const u8{.{ "HOME", "/home/u" }});
    const env = env_map.env();
    const fs = memfs.fs();
    const presets = [_]struct { preset: skills.Preset, query: bool }{
        .{ .preset = .catalog, .query = false },
        .{ .preset = .on_demand, .query = true },
        .{ .preset = .lexical, .query = true },
    };
    for (presets) |case| {
        var service = skills.Service{
            .fs = fs,
            .env = env,
            .cwd = "/work",
            .config_dir = "/cfg",
            .preset = case.preset,
        };
        var reg = try Registry.init(arena, std.testing.io, .{ .skills = &service });
        defer reg.deinit();
        const defs = reg.definitions(arena);
        try std.testing.expectEqual(@as(usize, 10), defs.len);
        try std.testing.expectEqualStrings("bash", defs[0].function.name);
        try std.testing.expectEqualStrings("skill", defs[1].function.name);
        try std.testing.expectEqualStrings("todo_write", defs[2].function.name);
        try std.testing.expectEqualStrings("plan_write", defs[3].function.name);
        const def = defs[1];
        try expectContains(def.function.description, "Load a skill that provides instructions and workflows for specific tasks.");
        if (case.preset == .catalog) {
            try expectContains(def.function.description, "- release: Cut a tagged release");
            try std.testing.expectEqualStrings(
                "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"description\":\"Name of the skill to load\"}},\"required\":[\"name\"]}",
                def.function.parameters_json,
            );
        } else {
            try expectContains(def.function.description, "- release");
            try expectContains(def.function.parameters_json, "\"query\"");
            try std.testing.expect(std.mem.indexOf(u8, def.function.parameters_json, "\"required\"") == null);
        }
        const info = try reg.callInfo(arena, testCall("skill", "{\"name\":\"release\"}"));
        try std.testing.expectEqualStrings("release", info.summary);
        const query_info = try reg.callInfo(arena, testCall("skill", "{\"query\":\"tagged\"}"));
        if (case.query) {
            try std.testing.expectEqualStrings("tagged", query_info.summary);
        }
    }
}

test "skill tool loads skills and reports missing or invalid calls" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memfs = test_support.MemFs.init(arena);
    try writeTestSkill(&memfs, "/cfg/skills/release/SKILL.md", "release", "Cut a tagged release");
    var env_map = try test_support.EnvMap.fromPairs(arena, &[_][2][]const u8{.{ "HOME", "/home/u" }});
    const env = env_map.env();
    const fs = memfs.fs();
    var service = skills.Service{ .fs = fs, .env = env, .cwd = "/work", .config_dir = "/cfg", .preset = .catalog };
    var reg = try Registry.init(arena, std.testing.io, .{ .skills = &service });
    defer reg.deinit();
    const io = std.testing.io;

    const loaded = try reg.execute(arena, io, testCall("skill", "{\"name\":\"release\"}"));
    try std.testing.expect(!loaded.is_error);
    try std.testing.expectEqualStrings("/cfg/skills/release/SKILL.md\nbody for release", loaded.text);

    const missing = try reg.execute(arena, io, testCall("skill", "{\"name\":\"missing\"}"));
    try std.testing.expect(missing.is_error);
    try expectContains(missing.text, "skill not found: missing");
    try expectContains(missing.text, "\n\n<available_skills>");
    try expectContains(missing.text, "- release: Cut a tagged release");

    const no_name = try reg.execute(arena, io, testCall("skill", "{}"));
    try std.testing.expect(no_name.is_error);
    try std.testing.expectEqualStrings("error: name is required", no_name.text);
}

test "skill tool query presets search and miss and require query" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memfs = test_support.MemFs.init(arena);
    try writeTestSkill(&memfs, "/cfg/skills/release/SKILL.md", "release", "Cut a tagged release");
    var env_map = try test_support.EnvMap.fromPairs(arena, &[_][2][]const u8{.{ "HOME", "/home/u" }});
    const env = env_map.env();
    const fs = memfs.fs();
    for ([_]skills.Preset{ .on_demand, .lexical }) |preset| {
        var service = skills.Service{ .fs = fs, .env = env, .cwd = "/work", .config_dir = "/cfg", .preset = preset };
        var reg = try Registry.init(arena, std.testing.io, .{ .skills = &service });
        defer reg.deinit();
        const io = std.testing.io;

        const hits = try reg.execute(arena, io, testCall("skill", "{\"query\":\"tagged release\"}"));
        try std.testing.expect(!hits.is_error);
        try expectContains(hits.text, "- release: Cut a tagged release");
        try expectContains(hits.text, "Loading by name uses the current catalog. Search again if skill files changed.");

        const miss = try reg.execute(arena, io, testCall("skill", "{\"query\":\"zzzz\"}"));
        try std.testing.expect(!miss.is_error);
        try expectContains(miss.text, "no skills matched: zzzz");
        try expectContains(miss.text, "\n\n<available_skills>");

        const no_name_or_query = try reg.execute(arena, io, testCall("skill", "{}"));
        try std.testing.expect(no_name_or_query.is_error);
        try std.testing.expectEqualStrings("error: name or query is required", no_name_or_query.text);

        const blank_query = try reg.execute(arena, io, testCall("skill", "{\"query\":\"   \"}"));
        try std.testing.expect(blank_query.is_error);
        try std.testing.expectEqualStrings("error: query is required", blank_query.text);

        const by_name = try reg.execute(arena, io, testCall("skill", "{\"name\":\"release\"}"));
        try std.testing.expect(!by_name.is_error);
        try expectContains(by_name.text, "body for release");
    }
}

test "registry without skills service exposes empty catalog defaults" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();
    const defs = reg.definitions(arena);
    try std.testing.expectEqual(@as(usize, 10), defs.len);
    try expectContains(defs[1].function.description, "No skills available.");
    try std.testing.expectEqualStrings("todo_write", defs[2].function.name);
    try std.testing.expectEqualStrings("plan_write", defs[3].function.name);

    const missing = try reg.execute(arena, std.testing.io, testCall("skill", "{\"name\":\"anything\"}"));
    try std.testing.expect(missing.is_error);
    try expectContains(missing.text, "skill not found: anything");
    try expectContains(missing.text, "No skills available.");

    const source =
        \\(haha/register-tool
        \\  {:name "skills_probe"
        \\   :description "Probe skill host defaults"
        \\   :schema {:type "object"}
        \\   :handler (fn [input]
        \\     (def hits (haha/skills/search "anything"))
        \\     {:text (string (haha/skills/catalog) "|" (length hits) "|" (if (nil? (haha/skills/load "anything")) "nil" "set"))})})
        \\
    ;
    switch (evalInline(&reg, source)) {
        .ok => {},
        .err => |message| {
            std.debug.print("skills probe error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }
    const probe = try reg.execute(arena, std.testing.io, testCall("skills_probe", "{}"));
    try std.testing.expect(!probe.is_error);
    try expectContains(probe.text, "No skills available.");
    try expectContains(probe.text, "|0|nil");
}

test "embedded todo_write tool definition schema description and prompt hint" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const defs = reg.definitions(arena);
    try std.testing.expectEqual(@as(usize, 10), defs.len);
    const def = defs[2];
    try std.testing.expectEqualStrings("todo_write", def.function.name);
    try expectContains(def.function.description, "Create or update a structured todo list to track tasks.");
    try expectContains(def.function.description, "**Use after EACH completed step!**");
    try expectContains(def.function.description, "- Send the complete list each time (replace-all semantics).");
    try expectContains(def.function.parameters_json, "\"required\":[\"todos\"]");
    try expectContains(def.function.parameters_json, "\"content\"");
    try expectContains(def.function.parameters_json, "\"pending\",\"in_progress\",\"completed\",\"cancelled\"");
    try expectContains(def.function.parameters_json, "\"high\",\"medium\",\"low\"");

    const hints = reg.promptHints();
    try std.testing.expectEqual(@as(usize, 2), hints.len);
    try std.testing.expectEqualStrings(
        "- Use todo_write for multi-step tasks (3+ steps); update **after EACH step** (done + next in_progress), never batched at the end.",
        hints[0],
    );
    try std.testing.expectEqualStrings(
        "- When using the **read** tool, only read the sections you actually need.",
        hints[1],
    );
}

test "todo_write callInfo header and fallback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const two = try reg.callInfo(
        arena,
        testCall("todo_write", "{\"todos\":[{\"content\":\"a\",\"status\":\"pending\"},{\"content\":\"b\",\"status\":\"done\"}]}"),
    );
    try std.testing.expectEqualStrings("todo_write", two.name);
    try std.testing.expectEqualStrings("2 todos", two.summary);

    const empty = try reg.callInfo(arena, testCall("todo_write", "{\"todos\":[]}"));
    try std.testing.expectEqualStrings("0 todos", empty.summary);

    const fallback = try reg.callInfo(arena, testCall("todo_write", "{\"todos\":\"nope\"}"));
    try std.testing.expectEqualStrings("{\"todos\":\"nope\"}", fallback.summary);

    const broken = try reg.callInfo(arena, testCall("todo_write", "{broken"));
    try std.testing.expectEqualStrings("{broken", broken.summary);
}

test "todo_write execute updates pending list with summary body and alias" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();
    const io = std.testing.io;

    const args =
        "{\"todos\":[{\"content\":\"write code\",\"status\":\"done\"},{\"content\":\"test it\",\"status\":\"in_progress\",\"priority\":\"high\"}]}";
    const outcome = try reg.execute(arena, io, testCall("todo_write", args));
    try std.testing.expect(!outcome.is_error);
    try std.testing.expectEqualStrings("Todos updated: 1 completed, 1 in progress", outcome.text);
    try std.testing.expectEqualStrings("[✓] write code\n[•] test it", outcome.output);
    try std.testing.expectEqualStrings("", outcome.annotation);

    var pending = reg.takeTodoUpdate() orelse return error.TestUnexpectedResult;
    defer pending.deinit();
    try std.testing.expectEqual(@as(usize, 2), pending.items.len);
    try std.testing.expectEqual(todo.Status.completed, pending.items[0].status);
    try std.testing.expectEqual(todo.Status.in_progress, pending.items[1].status);
    try std.testing.expect(reg.takeTodoUpdate() == null);
}

test "todo_write header update survives temporary allocator release" {
    var reg_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer reg_arena_state.deinit();
    const reg_allocator = reg_arena_state.allocator();
    var reg = try Registry.init(reg_allocator, std.testing.io, .{});
    defer reg.deinit();

    const source =
        \\(haha/register-tool
        \\  {:name "header_todo"
        \\   :description "Header updates todo"
        \\   :schema {:type "object"}
        \\   :header (fn [input] (do (haha/todo/update {:todos [{:content "from header" :status "pending"}]}) "header"))
        \\   :handler (fn [input] "ok")})
    ;
    switch (evalInline(&reg, source)) {
        .ok => {},
        .err => |message| {
            std.debug.print("header todo registration error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }

    var temp_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    const temp = temp_state.allocator();
    const info = try reg.callInfo(temp, testCall("header_todo", "{}"));
    try std.testing.expectEqualStrings("header", info.summary);
    temp_state.deinit();

    var pending = reg.takeTodoUpdate() orelse return error.TestUnexpectedResult;
    defer pending.deinit();
    try std.testing.expect(pending.allocator.ptr == reg_allocator.ptr);
    try std.testing.expectEqualStrings("from header", pending.items[0].content);
}

test "todo_write execute clears the list and malformed calls leave no pending update" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();
    const io = std.testing.io;

    const cleared = try reg.execute(arena, io, testCall("todo_write", "{\"todos\":[]}"));
    try std.testing.expect(!cleared.is_error);
    try std.testing.expectEqualStrings("Todos cleared", cleared.text);
    try std.testing.expectEqualStrings("Todos cleared", cleared.output);
    try std.testing.expect(cleared.annotation.len == 0);
    var pending_empty = reg.takeTodoUpdate() orelse return error.TestUnexpectedResult;
    defer pending_empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), pending_empty.items.len);

    const invalid = try reg.execute(
        arena,
        io,
        testCall("todo_write", "{\"todos\":[{\"content\":\"x\",\"status\":\"foo\"}]}"),
    );
    try std.testing.expect(invalid.is_error);
    try std.testing.expectEqualStrings(
        "invalid arguments for todo_write: todo item 1 has invalid status 'foo'",
        invalid.text,
    );
    try std.testing.expectEqualStrings(invalid.text, invalid.output);
    try std.testing.expect(reg.takeTodoUpdate() == null);

    const missing = try reg.execute(arena, io, testCall("todo_write", "{}"));
    try std.testing.expect(missing.is_error);
    try std.testing.expectEqualStrings(
        "invalid arguments for todo_write: expected a JSON object with a 'todos' array",
        missing.text,
    );
    try std.testing.expect(reg.takeTodoUpdate() == null);

    // A later successful call is cleared when the next tool call fails.
    const ok = try reg.execute(arena, io, testCall("todo_write", "{\"todos\":[{\"content\":\"a\",\"status\":\"pending\"}]}"));
    try std.testing.expect(!ok.is_error);
    const broken = try reg.execute(arena, io, testCall("bash", "{broken"));
    try std.testing.expect(broken.is_error);
    try std.testing.expect(reg.takeTodoUpdate() == null);
}

test "tool scope registration validates functions and rolls back with the file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const bad =
        \\(haha/register-tool
        \\  {:name "bad_scope"
        \\   :description "Scope is not a function"
        \\   :schema {:type "object"}
        \\   :scope "command"
        \\   :handler (fn [input] "ok")})
    ;
    switch (evalInline(&reg, bad)) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try expectContains(message, "tool 'bad_scope' :scope must be a function"),
    }
    try std.testing.expect(reg.findTool("bad_scope") == null);

    // A file that registers a scoped tool and then fails is rolled back whole.
    const partial =
        \\(haha/register-tool
        \\  {:name "scoped_partial"
        \\   :description "Has a scope hook"
        \\   :schema {:type "object"}
        \\   :scope (fn [input] (get input :command))
        \\   :handler (fn [input] "ok")})
        \\(haha/register-tool
        \\  {:name "scoped_partial"
        \\   :description "Duplicate name"
        \\   :schema {:type "object"}
        \\   :handler (fn [input] "ok")})
    ;
    switch (evalInline(&reg, partial)) {
        .ok => return error.TestUnexpectedResult,
        .err => |message| try expectContains(message, "duplicate tool 'scoped_partial'"),
    }
    try std.testing.expect(reg.findTool("scoped_partial") == null);

    // The same name registers cleanly after the rollback and keeps its scope.
    const good =
        \\(haha/register-tool
        \\  {:name "scoped_partial"
        \\   :description "Has a scope hook"
        \\   :schema {:type "object"}
        \\   :scope (fn [input] (get input :command))
        \\   :handler (fn [input] "ok")})
    ;
    switch (evalInline(&reg, good)) {
        .ok => {},
        .err => |message| {
            std.debug.print("scoped tool registration error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }
    const tool = reg.findTool("scoped_partial") orelse return error.TestUnexpectedResult;
    try std.testing.expect(tool.scope != null);

    // The embedded bash tool registers a scope hook.
    const bash_tool = reg.findTool(BASH_TOOL_NAME) orelse return error.TestUnexpectedResult;
    try std.testing.expect(bash_tool.scope != null);
}

test "registry deinit releases scope roots and permission state" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rules = [_]permissions.Rule{
        .{ .tool = "bash", .scope = "ls *", .effect = .allow },
    };
    var reg = try Registry.init(arena, std.testing.io, .{
        .permissions = .{ .default = .allow, .rules = &rules },
        .yolo = true,
    });
    try std.testing.expect(reg.permissions.isYolo());
    try std.testing.expectEqual(@as(usize, 1), reg.permissions.config_rules.items.len);

    const source =
        \\(haha/register-tool
        \\  {:name "scoped_deinit"
        \\   :description "Has a scope hook"
        \\   :schema {:type "object"}
        \\   :scope (fn [input] (get input :mode))
        \\   :handler (fn [input] "ok")})
    ;
    switch (evalInline(&reg, source)) {
        .ok => {},
        .err => |message| {
            std.debug.print("scoped tool registration error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }
    const scopes = try reg.callScopes(arena, testCall("scoped_deinit", "{\"mode\":\"write\"}"));
    try std.testing.expect(scopes != null);
    try std.testing.expectEqual(@as(usize, 1), scopes.?.scopes.len);
    try std.testing.expectEqualStrings("write", scopes.?.scopes[0]);

    reg.deinit();
    try std.testing.expectEqual(@as(usize, 0), reg.tools.items.len);
    try std.testing.expectEqual(@as(usize, 0), reg.hints.items.len);
    try std.testing.expectEqual(@as(usize, 0), reg.permissions.config_rules.items.len);
    try std.testing.expectEqual(@as(usize, 0), reg.permissions.session_rules.items.len);
}

test "callScopes reports bash command scopes and forces prompts for complex shells" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const simple = (try reg.callScopes(arena, testCall("bash", "{\"command\":\"ls -la\"}"))).?;
    try std.testing.expect(!simple.force_prompt);
    try std.testing.expectEqual(@as(usize, 1), simple.scopes.len);
    try std.testing.expectEqualStrings("ls -la", simple.scopes[0]);
    try std.testing.expectEqual(@as(usize, 0), simple.deny_scopes.len);

    const compound = (try reg.callScopes(arena, testCall("bash", "{\"command\":\"ls && rm -rf /tmp/x\"}"))).?;
    try std.testing.expect(!compound.force_prompt);
    try std.testing.expectEqual(@as(usize, 2), compound.scopes.len);
    try std.testing.expectEqualStrings("ls", compound.scopes[0]);
    try std.testing.expectEqualStrings("rm -rf /tmp/x", compound.scopes[1]);

    const complex = (try reg.callScopes(arena, testCall("bash", "{\"command\":\"echo $(x)\"}"))).?;
    try std.testing.expect(complex.force_prompt);
    try std.testing.expectEqual(@as(usize, 1), complex.scopes.len);
    try std.testing.expectEqualStrings("echo $(x)", complex.scopes[0]);
    try std.testing.expect(complex.deny_scopes.len >= 1);

    // Missing argument JSON and unknown tools skip the permission gate.
    try std.testing.expect(try reg.callScopes(arena, testCall("bash", "{broken")) == null);
    try std.testing.expect(try reg.callScopes(arena, testCall("missing_tool", "{}")) == null);
}

test "callScopes treats scope-less tools as whole-tool calls" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const skill_scopes = (try reg.callScopes(arena, testCall("skill", "{\"name\":\"anything\"}"))).?;
    try std.testing.expect(!skill_scopes.force_prompt);
    try std.testing.expectEqual(@as(usize, 0), skill_scopes.scopes.len);

    const todo_scopes = (try reg.callScopes(arena, testCall("todo_write", "{}"))).?;
    try std.testing.expect(!todo_scopes.force_prompt);
    try std.testing.expectEqual(@as(usize, 0), todo_scopes.scopes.len);

    const source =
        \\(haha/register-tool
        \\  {:name "no_scope"
        \\   :description "No scope hook"
        \\   :schema {:type "object"}
        \\   :handler (fn [input] "ok")})
    ;
    switch (evalInline(&reg, source)) {
        .ok => {},
        .err => |message| {
            std.debug.print("tool registration error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }
    const no_scope = (try reg.callScopes(arena, testCall("no_scope", "{\"a\":1}"))).?;
    try std.testing.expect(!no_scope.force_prompt);
    try std.testing.expectEqual(@as(usize, 0), no_scope.scopes.len);
}

test "callScopes handles custom scope return types and failures" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const source =
        \\(haha/register-tool
        \\  {:name "scope_string"
        \\   :description "Returns a string scope"
        \\   :schema {:type "object"}
        \\   :scope (fn [input] (get input :mode))
        \\   :handler (fn [input] "ok")})
        \\(haha/register-tool
        \\  {:name "scope_tuple"
        \\   :description "Returns a tuple of scopes"
        \\   :schema {:type "object"}
        \\   :scope (fn [input] [(get input :a) (get input :b)])
        \\   :handler (fn [input] "ok")})
        \\(haha/register-tool
        \\  {:name "scope_array"
        \\   :description "Returns an array of scopes"
        \\   :schema {:type "object"}
        \\   :scope (fn [input] @[(get input :a)])
        \\   :handler (fn [input] "ok")})
        \\(haha/register-tool
        \\  {:name "scope_nil"
        \\   :description "Returns nil"
        \\   :schema {:type "object"}
        \\   :scope (fn [input] nil)
        \\   :handler (fn [input] "ok")})
        \\(haha/register-tool
        \\  {:name "scope_error"
        \\   :description "Raises"
        \\   :schema {:type "object"}
        \\   :scope (fn [input] (error "boom"))
        \\   :handler (fn [input] "ok")})
        \\(haha/register-tool
        \\  {:name "scope_number"
        \\   :description "Returns a number"
        \\   :schema {:type "object"}
        \\   :scope (fn [input] 7)
        \\   :handler (fn [input] "ok")})
        \\(haha/register-tool
        \\  {:name "scope_mixed"
        \\   :description "Returns a tuple with a non-string"
        \\   :schema {:type "object"}
        \\   :scope (fn [input] ["ok" 3])
        \\   :handler (fn [input] "ok")})
    ;
    switch (evalInline(&reg, source)) {
        .ok => {},
        .err => |message| {
            std.debug.print("scope tool registration error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }

    const single = (try reg.callScopes(arena, testCall("scope_string", "{\"mode\":\"read\"}"))).?;
    try std.testing.expect(!single.force_prompt);
    try std.testing.expectEqual(@as(usize, 1), single.scopes.len);
    try std.testing.expectEqualStrings("read", single.scopes[0]);

    const tuple = (try reg.callScopes(arena, testCall("scope_tuple", "{\"a\":\"one\",\"b\":\"two\"}"))).?;
    try std.testing.expect(!tuple.force_prompt);
    try std.testing.expectEqual(@as(usize, 2), tuple.scopes.len);
    try std.testing.expectEqualStrings("one", tuple.scopes[0]);
    try std.testing.expectEqualStrings("two", tuple.scopes[1]);

    const array = (try reg.callScopes(arena, testCall("scope_array", "{\"a\":\"only\"}"))).?;
    try std.testing.expect(!array.force_prompt);
    try std.testing.expectEqual(@as(usize, 1), array.scopes.len);
    try std.testing.expectEqualStrings("only", array.scopes[0]);

    const nil_scope = (try reg.callScopes(arena, testCall("scope_nil", "{}"))).?;
    try std.testing.expect(!nil_scope.force_prompt);
    try std.testing.expectEqual(@as(usize, 0), nil_scope.scopes.len);

    const errored = (try reg.callScopes(arena, testCall("scope_error", "{}"))).?;
    try std.testing.expect(errored.force_prompt);
    try std.testing.expectEqual(@as(usize, 0), errored.scopes.len);

    const numbered = (try reg.callScopes(arena, testCall("scope_number", "{}"))).?;
    try std.testing.expect(numbered.force_prompt);

    const mixed = (try reg.callScopes(arena, testCall("scope_mixed", "{}"))).?;
    try std.testing.expect(mixed.force_prompt);
    try std.testing.expectEqual(@as(usize, 0), mixed.scopes.len);
}

test "embedded plan_write tool definition header and host errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const defs = reg.definitions(arena);
    try std.testing.expectEqual(@as(usize, 10), defs.len);
    const def = defs[3];
    try std.testing.expectEqualStrings("plan_write", def.function.name);
    try expectContains(def.function.description, "plan mode");
    try expectContains(def.function.description, "plan file");
    try expectContains(def.function.parameters_json, "\"required\":[\"content\"]");

    const info = try reg.callInfo(arena, testCall("plan_write", "{\"content\":\"# Plan\\nbody\"}"));
    try std.testing.expectEqualStrings("plan_write", info.name);
    try std.testing.expectEqualStrings("plan (11 chars)", info.summary);
    const fallback = try reg.callInfo(arena, testCall("plan_write", "{}"));
    try std.testing.expectEqualStrings("{}", fallback.summary);

    // Build mode has no active plan path.
    const build = try reg.execute(arena, std.testing.io, testCall("plan_write", "{\"content\":\"x\"}"));
    try std.testing.expect(build.is_error);
    try expectContains(build.text, "plan mode is not active");

    const invalid = try reg.execute(arena, std.testing.io, testCall("plan_write", "{}"));
    try std.testing.expect(invalid.is_error);
    try expectContains(invalid.text, "invalid arguments for plan_write");
}

test "plan_write writes the active plan file and host fs guard blocks other mutations" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];
    try tmp.dir.createDirPath(io, "plans");
    try tmp.dir.createDirPath(io, "decoy");
    const plan_path = try std.fs.path.join(arena, &.{ base, "plans", "plan.md" });
    const other_path = try std.fs.path.join(arena, &.{ base, "other.md" });
    const alias_path = try std.fs.path.join(arena, &.{ base, "alias" });
    const traversal_path = try std.fs.path.join(arena, &.{ base, "plans", "escape", "..", "..", "plans", "plan.md" });
    const sub_path = try std.fs.path.join(arena, &.{ base, "sub" });
    try tmp.dir.symLink(io, "plans/plan.md", "alias", .{});
    try tmp.dir.symLink(io, "../decoy", "plans/escape", .{});

    var reg = try Registry.init(arena, io, .{ .cwd = base });
    defer reg.deinit();
    reg.setPlanPath(plan_path);

    const written = try reg.execute(arena, io, testCall("plan_write", "{\"content\":\"# Plan\\nbody\"}"));
    try std.testing.expect(!written.is_error);
    try expectContains(written.text, "Plan written to");
    var file_buf: [256]u8 = undefined;
    const file_data = try tmp.dir.readFile(io, "plans/plan.md", &file_buf);
    try std.testing.expectEqualStrings("# Plan\nbody", file_data);
    try std.testing.expect(reg.isBuiltin("plan_write"));
    try std.testing.expect(!reg.isBuiltin("nope"));

    const source =
        \\(haha/register-tool
        \\  {:name "fs_probe"
        \\   :description "Probe host fs guards"
        \\   :schema {:type "object"}
        \\   :handler (fn [input]
        \\     (def op (get input :op))
        \\     (def path (get input :path))
        \\     (def data (or (get input :data) ""))
        \\     (def ok {:text "ok" :output "ok" :annotation "" :is-error false})
        \\     (try
        \\       (cond
        \\         (= op "write") (do (haha/fs/write-file path data) ok)
        \\         (= op "append") (do (haha/fs/append-file path data) ok)
        \\         (= op "mkdir") (do (haha/fs/mkdir path) ok)
        \\         (= op "remove") (do (haha/fs/remove path) ok)
        \\         (= op "rename") (do (haha/fs/rename path (get input :to)) ok)
        \\         (= op "read") (do (haha/fs/read-file path) ok)
        \\         (error "unknown op"))
        \\       ([err] (let [msg (string err)]
        \\                {:text msg :output msg :annotation "" :is-error true}))))})
        \\
    ;
    switch (evalInline(&reg, source)) {
        .ok => {},
        .err => |message| {
            std.debug.print("fs probe error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }

    const blocked_args = try std.fmt.allocPrint(arena, "{{\"op\":\"write\",\"path\":\"{s}\",\"data\":\"x\"}}", .{other_path});
    const blocked = try reg.execute(arena, io, testCall("fs_probe", blocked_args));
    try std.testing.expect(blocked.is_error);
    try expectContains(blocked.text, "write restricted to plan file in plan mode");

    const alias_args = try std.fmt.allocPrint(arena, "{{\"op\":\"write\",\"path\":\"{s}\",\"data\":\"via alias\"}}", .{alias_path});
    const alias_write = try reg.execute(arena, io, testCall("fs_probe", alias_args));
    try std.testing.expect(!alias_write.is_error);
    const after_alias = try tmp.dir.readFile(io, "plans/plan.md", &file_buf);
    try std.testing.expectEqualStrings("via alias", after_alias);

    const append_blocked_args = try std.fmt.allocPrint(arena, "{{\"op\":\"append\",\"path\":\"{s}\",\"data\":\"x\"}}", .{other_path});
    const append_blocked = try reg.execute(arena, io, testCall("fs_probe", append_blocked_args));
    try std.testing.expect(append_blocked.is_error);
    try expectContains(append_blocked.text, "write restricted to plan file in plan mode");

    const append_plan_args = try std.fmt.allocPrint(arena, "{{\"op\":\"append\",\"path\":\"{s}\",\"data\":\"!\"}}", .{plan_path});
    const append_plan = try reg.execute(arena, io, testCall("fs_probe", append_plan_args));
    try std.testing.expect(!append_plan.is_error);
    const after_append = try tmp.dir.readFile(io, "plans/plan.md", &file_buf);
    try std.testing.expectEqualStrings("via alias!", after_append);

    // A symlinked traversal that lands outside the plan file is rejected even
    // when lexical normalization would look like the plan path.
    const traversal_args = try std.fmt.allocPrint(arena, "{{\"op\":\"write\",\"path\":\"{s}\",\"data\":\"bad\"}}", .{traversal_path});
    const traversal = try reg.execute(arena, io, testCall("fs_probe", traversal_args));
    try std.testing.expect(traversal.is_error);
    try expectContains(traversal.text, "write restricted to plan file in plan mode");

    // Reads stay unrestricted.
    const read_args = try std.fmt.allocPrint(arena, "{{\"op\":\"read\",\"path\":\"{s}\"}}", .{other_path});
    const unreadable = try reg.execute(arena, io, testCall("fs_probe", read_args));
    // Missing file errors are plain fs errors, not the plan restriction.
    try std.testing.expect(unreadable.is_error);
    try std.testing.expect(std.mem.indexOf(u8, unreadable.text, "write restricted") == null);

    const mkdir_args = try std.fmt.allocPrint(arena, "{{\"op\":\"mkdir\",\"path\":\"{s}\"}}", .{sub_path});
    const mkdir_blocked = try reg.execute(arena, io, testCall("fs_probe", mkdir_args));
    try std.testing.expect(mkdir_blocked.is_error);
    try expectContains(mkdir_blocked.text, "write restricted to plan file in plan mode");
    const remove_args = try std.fmt.allocPrint(arena, "{{\"op\":\"remove\",\"path\":\"{s}\"}}", .{plan_path});
    const remove_blocked = try reg.execute(arena, io, testCall("fs_probe", remove_args));
    try std.testing.expect(remove_blocked.is_error);
    try expectContains(remove_blocked.text, "write restricted to plan file in plan mode");
    const rename_args = try std.fmt.allocPrint(arena, "{{\"op\":\"rename\",\"path\":\"{s}\",\"to\":\"{s}\"}}", .{ plan_path, other_path });
    const rename_blocked = try reg.execute(arena, io, testCall("fs_probe", rename_args));
    try std.testing.expect(rename_blocked.is_error);
    try expectContains(rename_blocked.text, "write restricted to plan file in plan mode");

    // Clearing the plan path restores normal host fs behavior.
    reg.setPlanPath(null);
    const allowed_other = try reg.execute(arena, io, testCall("fs_probe", blocked_args));
    try std.testing.expect(!allowed_other.is_error);
}

test "registry host installation keeps Janet GC blocks in the runtime snapshot" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();
    const before_install = @import("janet.zig").gcBlockCount();
    reg.installHostFunctions();
    const after_install = @import("janet.zig").gcBlockCount();
    try std.testing.expect(after_install >= before_install);
    switch (reg.runtime.eval("(+ 1 2)", "test.janet")) {
        .ok => {},
        .err => return error.TestUnexpectedResult,
    }
    const after_eval = @import("janet.zig").gcBlockCount();
    try std.testing.expect(after_eval >= after_install);
}

test "registries run concurrently on separate threads with thread-local Janet VMs" {
    const Worker = struct {
        fn run(ok: *std.atomic.Value(usize)) void {
            var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            var reg = Registry.init(a, std.testing.io, .{ .yolo = true, .cwd = "/" }) catch return;
            defer reg.deinit();
            reg.bindHost();
            const src =
                \\(haha/register-tool
                \\  {:name "echo_thread"
                \\   :description "echo"
                \\   :schema {:type "object" :properties {:text {:type "string"}} :required ["text"]}
                \\   :handler (fn [input] (string "echo:" (get input :text)))})
                \\
            ;
            switch (reg.runtime.eval(src, "<thread-test>")) {
                .ok => {},
                .err => return,
            }
            var i: usize = 0;
            while (i < 20) : (i += 1) {
                const args = std.fmt.allocPrint(a, "{{\"text\":\"{d}\"}}", .{i}) catch return;
                const outcome = reg.execute(a, std.testing.io, testCall("echo_thread", args)) catch return;
                if (outcome.is_error) return;
                if (!std.mem.startsWith(u8, outcome.text, "echo:")) return;
            }
            _ = ok.fetchAdd(1, .monotonic);
        }
    };
    var ok = std.atomic.Value(usize).init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{&ok});
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, 4), ok.load(.monotonic));
}

test "embedded tools register in deterministic order with task tools main-only" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{ .audience = Audience.main });
    defer reg.deinit();
    const defs = reg.definitions(arena);
    try std.testing.expectEqual(@as(usize, 10), defs.len);
    try std.testing.expectEqualStrings("bash", defs[0].function.name);
    try std.testing.expectEqualStrings("skill", defs[1].function.name);
    try std.testing.expectEqualStrings("todo_write", defs[2].function.name);
    try std.testing.expectEqualStrings("plan_write", defs[3].function.name);
    try std.testing.expectEqualStrings("task", defs[4].function.name);
    try std.testing.expectEqualStrings("task_message", defs[5].function.name);
    try std.testing.expectEqualStrings("task_stop", defs[6].function.name);
    try std.testing.expectEqualStrings("read", defs[7].function.name);
    try std.testing.expectEqualStrings("write", defs[8].function.name);
    try std.testing.expectEqualStrings("edit", defs[9].function.name);
}

test "tool audiences filter definitions, calls, hints and reject invalid values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{ .audience = Audience.main, .yolo = true });
    defer reg.deinit();
    const src =
        \\(haha/register-tool
        \\  {:name "sub_only"
        \\   :description "sub only"
        \\   :audiences ["research_sub"]
        \\   :schema {:type "object"}
        \\   :handler (fn [input] "ok")})
        \\(haha/register-tool
        \\  {:name "main_only"
        \\   :description "main only"
        \\   :audiences "main"
        \\   :schema {:type "object"}
        \\   :handler (fn [input] "ok")})
        \\(haha/register-tool
        \\  {:name "sub_tool"
        \\   :description "sub tool"
        \\   :audiences ["research_sub"]
        \\   :schema {:type "object"}
        \\   :handler (fn [input] "ok")})
        \\(haha/register-prompt-hint {:content "main hint" :audiences "main"})
        \\(haha/register-prompt-hint {:content "sub hint" :audiences ["research_sub"]})
        \\
    ;
    switch (evalInline(&reg, src)) {
        .ok => {},
        .err => |msg| {
            std.debug.print("audience eval err: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    }
    var main_defs: usize = 0;
    for (reg.definitions(arena)) |def| {
        if (std.mem.startsWith(u8, def.function.name, "sub")) main_defs += 1;
    }
    try std.testing.expectEqual(@as(usize, 10 + 1), reg.definitions(arena).len);
    try std.testing.expectEqual(@as(usize, 0), main_defs);
    try std.testing.expect(reg.findTool("sub_only") == null);
    try std.testing.expect(reg.findTool("sub_tool") == null);
    try std.testing.expect(reg.findTool("main_only") != null);
    const hidden = try reg.execute(arena, std.testing.io, testCall("sub_only", "{}"));
    try std.testing.expect(hidden.is_error);
    try expectContains(hidden.text, "unknown tool 'sub_only'");
    var main_hint = false;
    var sub_hint = false;
    for (reg.promptHints()) |h| {
        if (std.mem.eql(u8, h, "main hint")) main_hint = true;
        if (std.mem.eql(u8, h, "sub hint")) sub_hint = true;
    }
    try std.testing.expect(main_hint);
    try std.testing.expect(!sub_hint);

    // Invalid audiences fail registration and roll back the file.
    const bad =
        \\(haha/register-tool
        \\  {:name "bad_audience"
        \\   :description "bad"
        \\   :audiences "nope"
        \\   :schema {:type "object"}
        \\   :handler (fn [input] "ok")})
        \\
    ;
    switch (evalInline(&reg, bad)) {
        .ok => return error.TestUnexpectedResult,
        .err => |msg| try expectContains(msg, "invalid audience"),
    }
    try std.testing.expect(reg.findToolAny("bad_audience") == null);

    // Research sub-agents see model tools and research tools, never main tools.
    var sub = try Registry.init(arena, std.testing.io, .{ .audience = Audience.research_sub, .yolo = true });
    defer sub.deinit();
    try std.testing.expect(sub.findTool("bash") != null);
    try std.testing.expect(sub.findTool("read") != null);
    try std.testing.expect(sub.findTool("write") == null);
    try std.testing.expect(sub.findTool("edit") == null);
    try std.testing.expect(sub.findTool("plan_write") == null);
    try std.testing.expect(sub.findTool("task") == null);
    for (sub.definitions(arena)) |def| {
        try std.testing.expect(!std.mem.eql(u8, def.function.name, "plan_write"));
        try std.testing.expect(!std.mem.eql(u8, def.function.name, "task"));
        try std.testing.expect(!std.mem.eql(u8, def.function.name, "write"));
        try std.testing.expect(!std.mem.eql(u8, def.function.name, "edit"));
    }
    var general = try Registry.init(arena, std.testing.io, .{ .audience = Audience.general_sub, .yolo = true });
    defer general.deinit();
    try std.testing.expect(general.findTool("read") != null);
    try std.testing.expect(general.findTool("write") != null);
    try std.testing.expect(general.findTool("edit") != null);
    try std.testing.expect(general.findTool("plan_write") == null);
    try std.testing.expect(general.findTool("task") == null);
}

test "task tool schema follows subagent options and plan mode blocks subagents" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{
        .audience = Audience.main,
        .yolo = true,
        .subagent_options = .{ .allow_background = false, .allow_model = false, .allow_model_tier = false },
    });
    defer reg.deinit();
    var task_schema: ?[]const u8 = null;
    for (reg.definitions(arena)) |def| {
        if (std.mem.eql(u8, def.function.name, "task")) task_schema = def.function.parameters_json;
    }
    const schema = task_schema orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, schema, "\"background\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "\"model_tier\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "\"model\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "\"resume\"") != null);

    reg.setSubagentOptions(.{ .allow_background = true, .allow_model = true, .allow_model_tier = true });
    reg.setPlanPath("/tmp/plan.md");
    defer reg.setPlanPath(null);
    const scopes = try reg.callScopes(arena, testCall("task", "{\"description\":\"d\",\"prompt\":\"p\"}"));
    try std.testing.expect(scopes == null);
    const outcome = try reg.execute(arena, std.testing.io, testCall("task", "{\"description\":\"d\",\"prompt\":\"p\"}"));
    try std.testing.expect(outcome.is_error);
    try expectContains(outcome.text, "subagents are not available in plan mode");
}

test "structured output local tool validates captures and reports short schema errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{ .audience = Audience.research_sub });
    defer reg.deinit();
    const schema_text = "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"integer\"}},\"required\":[\"value\"],\"additionalProperties\":false}";
    var capture = StructuredCapture.init(arena, schema_text);
    reg.setStructuredOutput(&capture);
    defer reg.clearStructuredOutput();
    var has_structured = false;
    for (reg.definitions(arena)) |def| {
        if (std.mem.eql(u8, def.function.name, "structured_output")) has_structured = true;
    }
    try std.testing.expect(has_structured);
    const bad = try reg.execute(arena, std.testing.io, testCall("structured_output", "{\"value\":\"x\",\"extra\":1}"));
    try std.testing.expect(bad.is_error);
    try expectContains(bad.text, "does not match output_schema");
    var lines: usize = 1;
    for (bad.text) |c| {
        if (c == '\n') lines += 1;
    }
    try std.testing.expect(lines <= 4);
    try std.testing.expect(capture.value_json == null);
    const good = try reg.execute(arena, std.testing.io, testCall("structured_output", "{\"value\":5}"));
    try std.testing.expect(!good.is_error);
    try std.testing.expectEqualStrings("{\"value\":5}", capture.value_json.?);
    reg.clearStructuredOutput();
    var still_present = false;
    for (reg.definitions(arena)) |def| {
        if (std.mem.eql(u8, def.function.name, "structured_output")) still_present = true;
    }
    try std.testing.expect(!still_present);
}

test "task tool omits subagent_type when resuming and defaults new tasks to research" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{ .audience = Audience.main, .yolo = true });
    defer reg.deinit();
    const Capture = struct {
        allocator: std.mem.Allocator,
        last: []const u8 = "",
        last_invocation_id: []const u8 = "",
        fn run(ctx: ?*anyopaque, allocator: std.mem.Allocator, request_json: []const u8, invocation_id: []const u8) SubagentReply {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.last = self.allocator.dupe(u8, request_json) catch "";
            self.last_invocation_id = self.allocator.dupe(u8, invocation_id) catch "";
            const reply = allocator.dupe(u8, "{\"text\":\"ok\",\"is-error\":false,\"task-id\":\"t-1\"}") catch
                return .{ .err = "out of memory" };
            return .{ .ok = reply };
        }
    };
    var capture = Capture{ .allocator = arena };
    reg.setSubagentBridge(.{ .ctx = &capture, .run_fn = Capture.run });

    const resumed = try reg.execute(arena, std.testing.io, testCall("task", "{\"resume\":\"t-1\",\"prompt\":\"p\"}"));
    try std.testing.expect(!resumed.is_error);
    try expectContains(capture.last, "\"resume\":\"t-1\"");
    try std.testing.expectEqualStrings("call_1", capture.last_invocation_id);
    try std.testing.expect(std.mem.indexOf(u8, capture.last, "subagent_type") == null);

    const fresh = try reg.execute(arena, std.testing.io, testCall("task", "{\"description\":\"d\",\"prompt\":\"p\"}"));
    try std.testing.expect(!fresh.is_error);
    try expectContains(capture.last, "\"subagent_type\":\"research\"");
}

test "task tool appends the resume hint only for resumable error results" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{ .audience = Audience.main, .yolo = true });
    defer reg.deinit();
    const Fake = struct {
        body: []const u8 = "",
        fn run(ctx: ?*anyopaque, allocator: std.mem.Allocator, request_json: []const u8, invocation_id: []const u8) SubagentReply {
            _ = request_json;
            _ = invocation_id;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const reply = allocator.dupe(u8, self.body) catch return .{ .err = "out of memory" };
            return .{ .ok = reply };
        }
    };
    var fake = Fake{};
    reg.setSubagentBridge(.{ .ctx = &fake, .run_fn = Fake.run });

    fake.body = "{\"text\":\"failed\",\"is-error\":true,\"task-id\":\"t-1\",\"resumable\":true}";
    const resumable = try reg.execute(arena, std.testing.io, testCall("task", "{\"description\":\"d\",\"prompt\":\"p\"}"));
    try std.testing.expect(resumable.is_error);
    try expectContains(resumable.text, "Resume this task with the task tool using resume: \"t-1\"");

    fake.body = "{\"text\":\"failed\",\"is-error\":true,\"task-id\":\"t-1\",\"resumable\":false}";
    const explicit_false = try reg.execute(arena, std.testing.io, testCall("task", "{\"description\":\"d\",\"prompt\":\"p\"}"));
    try std.testing.expect(explicit_false.is_error);
    try std.testing.expect(std.mem.indexOf(u8, explicit_false.text, "Resume this task") == null);

    fake.body = "{\"text\":\"failed\",\"is-error\":true,\"task-id\":\"t-1\"}";
    const missing_flag = try reg.execute(arena, std.testing.io, testCall("task", "{\"description\":\"d\",\"prompt\":\"p\"}"));
    try std.testing.expect(missing_flag.is_error);
    try std.testing.expect(std.mem.indexOf(u8, missing_flag.text, "Resume this task") == null);

    fake.body = "{\"text\":\"ok\",\"is-error\":false,\"task-id\":\"t-1\",\"resumable\":true}";
    const success = try reg.execute(arena, std.testing.io, testCall("task", "{\"description\":\"d\",\"prompt\":\"p\"}"));
    try std.testing.expect(!success.is_error);
    try std.testing.expect(std.mem.indexOf(u8, success.text, "Resume this task") == null);
}

test "task tool without host bridge reports unavailable and task_message/stop are built-in allows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{ .audience = Audience.main });
    defer reg.deinit();
    const outcome = try reg.execute(arena, std.testing.io, testCall("task", "{\"description\":\"d\",\"prompt\":\"p\"}"));
    try std.testing.expect(outcome.is_error);
    try expectContains(outcome.text, "subagents are not available in this session");
    const msg_scopes = try permissions.normalizeCallScopes(arena, "task_message", &.{});
    try std.testing.expect(reg.permissions.check("task_message", msg_scopes) == .allowed);
    const task_scopes = try permissions.normalizeCallScopes(arena, "task", &.{});
    try std.testing.expect(reg.permissions.check("task", task_scopes) == .needs_prompt);
}

fn fileExists(io: std.Io, path: []const u8) bool {
    if (std.Io.Dir.cwd().statFile(io, path, .{})) |_| {
        return true;
    } else |_| {
        return false;
    }
}

test "host run kills the process group on cancellation and timeout" {
    if (!is_posix_group) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(arena, &tmp);
    const io = std.testing.io;

    // Cancel: nested shell would touch the file after 0.3s unless the group dies.
    const cancelled_path = try std.fs.path.join(arena, &.{ root, "cancelled.txt" });
    const cancel_cmd = try std.fmt.allocPrint(arena, "sh -c 'sleep 0.3; touch {s}'; echo done", .{cancelled_path});
    var cancelled_flag = std.atomic.Value(bool).init(false);
    const CancelCtx = struct {
        flag: *std.atomic.Value(bool),
        fn cancelled(ctx: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return self.flag.load(.acquire);
        }
    };
    var cancel_ctx = CancelCtx{ .flag = &cancelled_flag };
    var reg = try Registry.init(arena, io, .{});
    defer reg.deinit();
    reg.setCancelToken(.{ .ctx = &cancel_ctx, .is_cancelled = CancelCtx.cancelled });
    const Worker = struct {
        fn run(registry: *Registry, allocator: std.mem.Allocator, cmd: []const u8, out: *?ToolOutcome) void {
            out.* = registry.execute(allocator, std.testing.io, testCall("bash", cmd)) catch null;
        }
    };
    const cancel_json = try std.fmt.allocPrint(arena, "{{\"command\":\"{s}\"}}", .{cancel_cmd});
    var cancel_outcome: ?ToolOutcome = null;
    const cancel_thread = try std.Thread.spawn(.{}, Worker.run, .{ &reg, arena, cancel_json, &cancel_outcome });
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    cancelled_flag.store(true, .release);
    cancel_thread.join();
    cancelled_flag.store(false, .release);
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(400), .awake) catch {};
    try std.testing.expect(!fileExists(io, cancelled_path));

    // Timeout through a user tool with a short :timeout.
    const timeout_path = try std.fs.path.join(arena, &.{ root, "timeout.txt" });
    const source = try std.fmt.allocPrint(arena,
        \\(haha/register-tool
        \\  {{:name "tmo"
        \\   :description "Timeout probe"
        \\   :schema {{:type "object"}}
        \\   :handler (fn [input]
        \\     (def res (haha/run "sh -c 'sleep 0.3; touch {s}'; echo done" {{:timeout 0.05}}))
        \\     {{:text (haha/json/encode res) :output "out"}})}})
        \\
    , .{timeout_path});
    switch (evalInline(&reg, source)) {
        .ok => {},
        .err => |message| {
            std.debug.print("timeout probe source error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }
    const tmo = try reg.execute(arena, io, testCall("tmo", "{}"));
    try expectContains(tmo.text, "\"timed-out\":true");
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(400), .awake) catch {};
    try std.testing.expect(!fileExists(io, timeout_path));
}

test "host run keeps checking timeout and cancel after output pipes close" {
    if (!is_posix_group) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    // Timeout after stdout/stderr close immediately.
    var reg = try Registry.init(arena, io, .{});
    defer reg.deinit();
    const source =
        \\(haha/register-tool
        \\  {:name "closed-pipes-timeout"
        \\   :description "Timeout after pipes close"
        \\   :schema {:type "object"}
        \\   :handler (fn [input]
        \\     (def res (haha/run "exec 1>&- 2>&-; sleep 2" {:timeout 0.05}))
        \\     {:text (haha/json/encode res) :output "out"})})
        \\
    ;
    switch (evalInline(&reg, source)) {
        .ok => {},
        .err => |message| {
            std.debug.print("closed-pipes-timeout source error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }
    const start_t = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const tmo = try reg.execute(arena, io, testCall("closed-pipes-timeout", "{}"));
    const end_t = std.Io.Timestamp.now(io, .awake).nanoseconds;
    try expectContains(tmo.text, "\"timed-out\":true");
    try std.testing.expect(end_t - start_t < 1_000_000_000);

    // Cancel after stdout/stderr close immediately.
    var cancelled_flag = std.atomic.Value(bool).init(false);
    const CancelCtx = struct {
        flag: *std.atomic.Value(bool),
        fn cancelled(ctx: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return self.flag.load(.acquire);
        }
    };
    var cancel_ctx = CancelCtx{ .flag = &cancelled_flag };
    var reg2 = try Registry.init(arena, io, .{});
    defer reg2.deinit();
    reg2.setCancelToken(.{ .ctx = &cancel_ctx, .is_cancelled = CancelCtx.cancelled });
    const Worker = struct {
        fn run(registry: *Registry, allocator: std.mem.Allocator, out: *?ToolOutcome, elapsed: *i96, start: i96) void {
            out.* = registry.execute(allocator, std.testing.io, testCall("bash", "{\"command\":\"exec 1>&- 2>&-; sleep 2\"}")) catch null;
            elapsed.* = std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds - start;
        }
    };
    var cancel_outcome: ?ToolOutcome = null;
    var elapsed: i96 = 0;
    const start_c = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &reg2, arena, &cancel_outcome, &elapsed, start_c });
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    cancelled_flag.store(true, .release);
    thread.join();
    const out = cancel_outcome orelse return error.TestUnexpectedResult;
    try std.testing.expect(out.is_error);
    try expectContains(out.text, "Cancelled");
    try std.testing.expect(elapsed < 1_000_000_000);
}

fn tempAbsPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buf);
    return allocator.dupe(u8, buf[0..n]);
}

test "embedded read write edit tool definitions schemas headers and scopes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reg = try Registry.init(arena, std.testing.io, .{});
    defer reg.deinit();

    const defs = reg.definitions(arena);
    try std.testing.expectEqual(@as(usize, 10), defs.len);
    try std.testing.expectEqualStrings("read", defs[7].function.name);
    try std.testing.expectEqualStrings("write", defs[8].function.name);
    try std.testing.expectEqualStrings("edit", defs[9].function.name);

    const read_def = defs[7];
    try expectContains(read_def.function.description, "Read a file. Returns contents with line numbers (1-indexed).");
    try expectContains(read_def.function.parameters_json, "\"required\":[\"path\",\"offset\",\"limit\"]");
    try expectContains(read_def.function.parameters_json, "Negative counts from the end");
    try expectContains(read_def.function.parameters_json, "capped at 2000 lines");

    const write_def = defs[8];
    try expectContains(write_def.function.description, "Write content to a file, replacing existing content.");
    try expectContains(write_def.function.parameters_json, "\"required\":[\"path\",\"content\"]");
    try expectContains(write_def.function.parameters_json, "\"append\"");

    const edit_def = defs[9];
    try expectContains(edit_def.function.description, "Replace an exact string match in a file.");
    try expectContains(edit_def.function.parameters_json, "\"required\":[\"path\",\"old_string\",\"new_string\"]");
    try expectContains(edit_def.function.parameters_json, "\"replace_all\"");

    const read_info = try reg.callInfo(arena, testCall("read", "{\"path\":\"/tmp/a.txt\",\"offset\":2,\"limit\":3}"));
    try std.testing.expectEqualStrings("/tmp/a.txt:2-4", read_info.summary);
    const read_info0 = try reg.callInfo(arena, testCall("read", "{\"path\":\"/tmp/a.txt\",\"offset\":-2,\"limit\":0}"));
    try std.testing.expectEqualStrings("/tmp/a.txt:-2", read_info0.summary);
    const read_info1 = try reg.callInfo(arena, testCall("read", "{\"path\":\"/tmp/a.txt\",\"offset\":1,\"limit\":0}"));
    try std.testing.expectEqualStrings("/tmp/a.txt:1", read_info1.summary);
    const read_info_null = try reg.callInfo(arena, testCall("read", "{\"path\":\"/tmp/a.txt\",\"offset\":null,\"limit\":2}"));
    try std.testing.expectEqualStrings("/tmp/a.txt:1-2", read_info_null.summary);
    const read_info_alias = try reg.callInfo(arena, testCall("read", "{\"file_path\":\"rel.txt\",\"offset\":1,\"limit\":1}"));
    try std.testing.expectEqualStrings("rel.txt:1-1", read_info_alias.summary);

    const write_info = try reg.callInfo(arena, testCall("write", "{\"path\":\"/tmp/x.txt\",\"content\":\"alpha\\nbeta\"}"));
    try std.testing.expectEqualStrings("/tmp/x.txt", write_info.summary);
    const write_alias_info = try reg.callInfo(arena, testCall("write", "{\"file_path\":\"x.txt\",\"content\":\"html\"}"));
    try std.testing.expectEqualStrings("x.txt", write_alias_info.summary);
    const edit_info = try reg.callInfo(arena, testCall("edit", "{\"file_path\":\"/tmp/e.txt\",\"old\":\"a\",\"new\":\"b\"}"));
    try std.testing.expectEqualStrings("/tmp/e.txt", edit_info.summary);

    const read_scopes = (try reg.callScopes(arena, testCall("read", "{\"path\":\"/tmp/a.txt\",\"offset\":1,\"limit\":1}"))).?;
    const read_path = try file_tools.resolvePath(arena, std.testing.io, reg.cwd, null, "/tmp/a.txt");
    try std.testing.expectEqual(@as(usize, 1), read_scopes.scopes.len);
    try std.testing.expectEqualStrings(read_path, read_scopes.scopes[0]);
    const write_scopes = (try reg.callScopes(arena, testCall("write", "{\"file_path\":\"/tmp/b.txt\",\"content\":\"x\"}"))).?;
    const write_path = try file_tools.resolvePath(arena, std.testing.io, reg.cwd, null, "/tmp/b.txt");
    try std.testing.expectEqualStrings(write_path, write_scopes.scopes[0]);
    const edit_scopes = (try reg.callScopes(arena, testCall("edit", "{\"path\":\"/tmp/e.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}"))).?;
    const edit_path = try file_tools.resolvePath(arena, std.testing.io, reg.cwd, null, "/tmp/e.txt");
    try std.testing.expectEqualStrings(edit_path, edit_scopes.scopes[0]);

    const hints = reg.promptHints();
    try std.testing.expectEqual(@as(usize, 2), hints.len);
    try std.testing.expectEqualStrings(
        "- When using the **read** tool, only read the sections you actually need.",
        hints[1],
    );
}

test "file tool permission scopes resolve relative tilde and dotdot paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = try tempAbsPath(arena, &tmp);
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.createDirPath(io, "etc");
    try tmp.dir.createDirPath(io, "secret");

    var env_map = try test_support.EnvMap.fromPairs(arena, &[_][2][]const u8{.{ "HOME", root }});
    const allow_scope = try std.fmt.allocPrint(arena, "{s}/repo/*", .{root});
    const deny_read_scope = try std.fmt.allocPrint(arena, "{s}/secret/file.txt", .{root});
    const deny_edit_scope = try std.fmt.allocPrint(arena, "{s}/secret/edit.txt", .{root});
    const rules = [_]permissions.Rule{
        .{ .tool = "read", .scope = allow_scope, .effect = .allow },
        .{ .tool = "read", .scope = deny_read_scope, .effect = .deny },
        .{ .tool = "edit", .scope = deny_edit_scope, .effect = .deny },
    };
    var reg = try Registry.init(arena, io, .{
        .cwd = root,
        .env = env_map.env(),
        .permissions = .{ .rules = &rules },
    });
    defer reg.deinit();

    const repo_file = try std.fs.path.join(arena, &.{ root, "repo", "ok.txt" });
    inline for (.{ "repo/ok.txt", "./repo/./ok.txt", "~/repo/ok.txt", "repo/../repo/ok.txt" }) |raw| {
        const args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":1,\"limit\":1}}", .{raw});
        const scopes = (try reg.callScopes(arena, testCall("read", args))).?;
        try std.testing.expectEqualStrings(repo_file, scopes.scopes[0]);
        try std.testing.expect(reg.permissions.check("read", scopes) == .allowed);
    }

    const escape_args = "{\"path\":\"repo/../etc/x.txt\",\"offset\":1,\"limit\":1}";
    const escape_scopes = (try reg.callScopes(arena, testCall("read", escape_args))).?;
    const etc_file = try std.fs.path.join(arena, &.{ root, "etc", "x.txt" });
    try std.testing.expectEqualStrings(etc_file, escape_scopes.scopes[0]);
    try std.testing.expect(reg.permissions.check("read", escape_scopes) == .needs_prompt);

    reg.permissions.setYolo(true);
    const denied_args = "{\"path\":\"secret/./file.txt\",\"offset\":1,\"limit\":1}";
    const denied_scopes = (try reg.callScopes(arena, testCall("read", denied_args))).?;
    try std.testing.expect(reg.permissions.check("read", denied_scopes) == .denied);

    const edit_args = "{\"path\":\"secret/./edit.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}";
    const edit_scopes = (try reg.callScopes(arena, testCall("edit", edit_args))).?;
    try std.testing.expect(reg.permissions.check("edit", edit_scopes) == .denied);

    const write_args = "{\"path\":\"etc/./write.txt\",\"content\":\"x\"}";
    const write_scopes = (try reg.callScopes(arena, testCall("write", write_args))).?;
    const etc_write = try std.fs.path.join(arena, &.{ root, "etc", "write.txt" });
    try std.testing.expectEqualStrings(etc_write, write_scopes.scopes[0]);
}

test "approved file scopes pin execution to the checked path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = try tempAbsPath(arena, &tmp);
    try tmp.dir.writeFile(io, .{ .sub_path = "public.txt", .data = "public\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "private.txt", .data = "private\n" });
    try tmp.dir.symLink(io, "public.txt", "alias.txt", .{});

    var reg = try Registry.init(arena, io, .{ .cwd = root });
    defer reg.deinit();

    const public_path = try std.fs.path.join(arena, &.{ root, "public.txt" });
    const read_args = "{\"path\":\"alias.txt\",\"offset\":1,\"limit\":0}";
    const read_scopes = (try reg.callScopes(arena, testCall("read", read_args))).?;
    try std.testing.expectEqualStrings(public_path, read_scopes.scopes[0]);

    const write_args = "{\"path\":\"alias.txt\",\"content\":\"replaced\"}";
    const write_scopes = (try reg.callScopes(arena, testCall("write", write_args))).?;
    try std.testing.expectEqualStrings(public_path, write_scopes.scopes[0]);

    // Retarget the symlink after the paths were approved.
    try tmp.dir.deleteFile(io, "alias.txt");
    try tmp.dir.symLink(io, "private.txt", "alias.txt", .{});

    const pinned_read = try reg.executeWithApprovedScopes(arena, io, testCall("read", read_args), read_scopes.scopes);
    try std.testing.expect(!pinned_read.is_error);
    try std.testing.expectEqualStrings("1: public", pinned_read.text);

    const pinned_write = try reg.executeWithApprovedScopes(arena, io, testCall("write", write_args), write_scopes.scopes);
    try std.testing.expect(!pinned_write.is_error);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("replaced\n", try tmp.dir.readFile(io, "public.txt", &buf));
    try std.testing.expectEqualStrings("private\n", try tmp.dir.readFile(io, "private.txt", &buf));

    // Without approved scopes, execution resolves the raw path again.
    const raw_read = try reg.execute(arena, io, testCall("read", read_args));
    try std.testing.expect(!raw_read.is_error);
    try std.testing.expectEqualStrings("1: private", raw_read.text);
}

const READ_OFFSET_HINT = "Use offset=1 for the top of the file";
const READ_LIMIT_HINT = "Use limit=0 to read the whole file";

test "embedded read tool validates required fields aliases nulls and hints" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "line 1\nline 2\n" });
    const root = try tempPath(arena, &tmp);
    const path = try std.fs.path.join(arena, &.{ root, "log.txt" });

    var reg = try Registry.init(arena, io, .{});
    defer reg.deinit();

    const args_missing_offset = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"limit\":2}}", .{path});
    const missing_offset = try reg.execute(arena, io, testCall("read", args_missing_offset));
    try std.testing.expect(missing_offset.is_error);
    try expectContains(missing_offset.text, "invalid arguments for read");
    try expectContains(missing_offset.text, "invalid parameter 'offset': required");
    try expectContains(missing_offset.text, READ_OFFSET_HINT);

    const args_null_offset = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":null,\"limit\":2}}", .{path});
    const null_offset = try reg.execute(arena, io, testCall("read", args_null_offset));
    try std.testing.expect(null_offset.is_error);
    try expectContains(null_offset.text, READ_OFFSET_HINT);

    const args_missing_limit = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":1}}", .{path});
    const missing_limit = try reg.execute(arena, io, testCall("read", args_missing_limit));
    try std.testing.expect(missing_limit.is_error);
    try expectContains(missing_limit.text, "invalid parameter 'limit': required");
    try expectContains(missing_limit.text, READ_LIMIT_HINT);

    const args_null_limit = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":1,\"limit\":null}}", .{path});
    const null_limit = try reg.execute(arena, io, testCall("read", args_null_limit));
    try std.testing.expect(null_limit.is_error);
    try expectContains(null_limit.text, READ_LIMIT_HINT);

    const args_alias = try std.fmt.allocPrint(arena, "{{\"file_path\":\"{s}\",\"offset\":1,\"limit\":1}}", .{path});
    const alias = try reg.execute(arena, io, testCall("read", args_alias));
    try std.testing.expect(!alias.is_error);
    try std.testing.expectEqualStrings("1: line 1\n\n...\n\nTruncated lines: 2-2. Use offset=2 to read further.", alias.text);
    try std.testing.expectEqualStrings("1 of 2 lines", alias.annotation);

    const args_null_path = try std.fmt.allocPrint(arena, "{{\"path\":null,\"file_path\":\"{s}\",\"offset\":1,\"limit\":2}}", .{path});
    const null_path = try reg.execute(arena, io, testCall("read", args_null_path));
    try std.testing.expect(!null_path.is_error);
    try std.testing.expectEqualStrings("1: line 1\n2: line 2", null_path.text);

    const bad_offset = try reg.execute(arena, io, testCall("read", "{\"path\":\"x\",\"offset\":\"1\",\"limit\":1}"));
    try std.testing.expect(bad_offset.is_error);
    try expectContains(bad_offset.text, "invalid arguments for read");

    const no_path = try reg.execute(arena, io, testCall("read", "{\"offset\":1,\"limit\":1}"));
    try std.testing.expect(no_path.is_error);
    try expectContains(no_path.text, "invalid parameter 'path': required");
}

test "embedded read tool pages lines truncates cuts and reports errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = try tempPath(arena, &tmp);
    var reg = try Registry.init(arena, io, .{});
    defer reg.deinit();

    // Right-aligned line numbers, limit=0 reads to the end.
    var big = std.ArrayList(u8).empty;
    var num_buf: [32]u8 = undefined;
    for (1..101) |i| {
        const line = try std.fmt.bufPrint(&num_buf, "line {d}\n", .{i});
        try big.appendSlice(arena, line);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = big.items });
    const big_path = try std.fs.path.join(arena, &.{ root, "big.txt" });
    const big_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":1,\"limit\":0}}", .{big_path});
    const big_out = try reg.execute(arena, io, testCall("read", big_args));
    try std.testing.expect(!big_out.is_error);
    try std.testing.expect(std.mem.startsWith(u8, big_out.text, "  1: line 1\n"));
    try std.testing.expect(std.mem.endsWith(u8, big_out.text, "\n100: line 100"));
    try std.testing.expectEqualStrings("100 lines", big_out.annotation);

    // Negative offsets and limited pages.
    try tmp.dir.writeFile(io, .{ .sub_path = "small.txt", .data = "line 1\nline 2\nline 3\nline 4\nline 5\n" });
    const small_path = try std.fs.path.join(arena, &.{ root, "small.txt" });
    const neg_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":-3,\"limit\":0}}", .{small_path});
    const neg = try reg.execute(arena, io, testCall("read", neg_args));
    try std.testing.expectEqualStrings("3: line 3\n4: line 4\n5: line 5", neg.text);
    const neg_lim_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":-3,\"limit\":2}}", .{small_path});
    const neg_lim = try reg.execute(arena, io, testCall("read", neg_lim_args));
    try std.testing.expectEqualStrings(
        "3: line 3\n4: line 4\n\n...\n\nTruncated lines: 5-5. Use offset=5 to read further.",
        neg_lim.text,
    );

    // 2000 line output cap for limit=0 and explicit limits.
    var huge = std.ArrayList(u8).empty;
    for (1..2501) |i| {
        const line = try std.fmt.bufPrint(&num_buf, "line {d}\n", .{i});
        try huge.appendSlice(arena, line);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "huge.txt", .data = huge.items });
    const huge_path = try std.fs.path.join(arena, &.{ root, "huge.txt" });
    const huge_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":1,\"limit\":0}}", .{huge_path});
    const huge_out = try reg.execute(arena, io, testCall("read", huge_args));
    try std.testing.expect(std.mem.indexOf(u8, huge_out.text, "2000: line 2000") != null);
    try std.testing.expect(std.mem.indexOf(u8, huge_out.text, "2001: line 2001") == null);
    try expectContains(huge_out.text, "Truncated lines: 2001-2500. Use offset=2001 to read further.");
    try std.testing.expectEqualStrings("2000 of 2500 lines", huge_out.annotation);

    const huge_lim_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":1,\"limit\":2500}}", .{huge_path});
    const huge_lim = try reg.execute(arena, io, testCall("read", huge_lim_args));
    try std.testing.expect(std.mem.indexOf(u8, huge_lim.text, "2000: line 2000") != null);
    try std.testing.expect(std.mem.indexOf(u8, huge_lim.text, "2001: line 2001") == null);

    // Empty and past-end messages.
    try tmp.dir.writeFile(io, .{ .sub_path = "empty.txt", .data = "" });
    const empty_path = try std.fs.path.join(arena, &.{ root, "empty.txt" });
    const empty_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":1,\"limit\":0}}", .{empty_path});
    const empty = try reg.execute(arena, io, testCall("read", empty_args));
    try std.testing.expectEqualStrings("(empty file)", empty.text);
    const past_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":100,\"limit\":10}}", .{small_path});
    const past = try reg.execute(arena, io, testCall("read", past_args));
    try expectContains(past.text, "offset 100 is past the end of the file (5 lines)");

    // CRLF is stripped.
    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = "a\r\nb\r\n" });
    const crlf_path = try std.fs.path.join(arena, &.{ root, "crlf.txt" });
    const crlf_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":1,\"limit\":0}}", .{crlf_path});
    const crlf = try reg.execute(arena, io, testCall("read", crlf_args));
    try std.testing.expectEqualStrings("1: a\n2: b", crlf.text);

    // Long line cuts at 500 bytes and 8192 when read alone.
    const long_line = try repeated(arena, "x", 9000);
    const long_content = try std.mem.concat(arena, u8, &.{ "short\n", long_line, "\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "long.txt", .data = long_content });
    const long_path = try std.fs.path.join(arena, &.{ root, "long.txt" });
    const alone_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":2,\"limit\":1}}", .{long_path});
    const alone = try reg.execute(arena, io, testCall("read", alone_args));
    const expected_alone = try std.mem.concat(arena, u8, &.{
        "2: ",
        long_line[0..8192],
        "...\n\nLines cut at 8192 bytes, the `...` at their end is not in the file: 2 (9000 bytes).",
    });
    try std.testing.expectEqualStrings(expected_alone, alone.text);
    const page_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":1,\"limit\":2}}", .{long_path});
    const page_out = try reg.execute(arena, io, testCall("read", page_args));
    try expectContains(page_out.text, "Lines cut at 500 bytes");
    try expectContains(page_out.text, "Read one alone (limit=1) for up to 8192 bytes of it.");

    // Missing, directory, and invalid UTF-8 errors.
    const missing_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":1,\"limit\":0}}", .{try std.fs.path.join(arena, &.{ root, "nope.txt" })});
    const missing = try reg.execute(arena, io, testCall("read", missing_args));
    try std.testing.expect(missing.is_error);
    try expectContains(missing.text, "path not found");

    const dir_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":1,\"limit\":0}}", .{root});
    const dir_out = try reg.execute(arena, io, testCall("read", dir_args));
    try std.testing.expect(dir_out.is_error);
    try expectContains(dir_out.text, "path is a directory");

    try tmp.dir.writeFile(io, .{ .sub_path = "bad.txt", .data = "ok\n\xff\n" });
    const bad_path = try std.fs.path.join(arena, &.{ root, "bad.txt" });
    const bad_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":1,\"limit\":0}}", .{bad_path});
    const bad = try reg.execute(arena, io, testCall("read", bad_args));
    try std.testing.expect(bad.is_error);
    try expectContains(bad.text, "non-utf8 content; use bash to inspect it");
    try expectContains(dir_out.text, "use bash to list it");
}

test "embedded write tool handles files append newline paths and plan guard" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = try tempAbsPath(arena, &tmp);

    var env_map = try test_support.EnvMap.fromPairs(arena, &[_][2][]const u8{.{ "HOME", root }});
    var reg = try Registry.init(arena, io, .{
        .cwd = root,
        .env = env_map.env(),
    });
    defer reg.deinit();

    const nested_args = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"a/b/c/new.txt\",\"content\":\"hello\"}}",
        .{},
    );
    const created = try reg.execute(arena, io, testCall("write", nested_args));
    try std.testing.expect(!created.is_error);
    try std.testing.expect(std.mem.startsWith(u8, created.text, "wrote 5 bytes to "));
    try std.testing.expectEqualStrings("5 bytes", created.annotation);
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("hello", try tmp.dir.readFile(io, "a/b/c/new.txt", &buf));

    const overwrite_args = try std.fmt.allocPrint(arena, "{{\"path\":\"a/b/c/new.txt\",\"content\":\"bye\"}}", .{});
    const overwritten = try reg.execute(arena, io, testCall("write", overwrite_args));
    try std.testing.expect(!overwritten.is_error);
    try std.testing.expectEqualStrings("bye", try tmp.dir.readFile(io, "a/b/c/new.txt", &buf));

    const append_args = try std.fmt.allocPrint(arena, "{{\"path\":\"a/b/c/new.txt\",\"content\":\" world\",\"append\":true}}", .{});
    const appended = try reg.execute(arena, io, testCall("write", append_args));
    try std.testing.expect(!appended.is_error);
    try std.testing.expect(std.mem.startsWith(u8, appended.text, "appended 6 bytes to "));
    try std.testing.expect(std.mem.endsWith(u8, appended.text, "(file now 9 bytes)"));
    try std.testing.expectEqualStrings("bye world", try tmp.dir.readFile(io, "a/b/c/new.txt", &buf));

    const empty_args = try std.fmt.allocPrint(arena, "{{\"path\":\"empty.txt\",\"content\":\"\"}}", .{});
    const empty = try reg.execute(arena, io, testCall("write", empty_args));
    try std.testing.expect(!empty.is_error);
    try std.testing.expectEqualStrings("0 bytes", empty.annotation);
    try std.testing.expectEqualStrings("", try tmp.dir.readFile(io, "empty.txt", &buf));

    // Trailing newline preservation on overwrite, but not on append.
    try tmp.dir.writeFile(io, .{ .sub_path = "nl.txt", .data = "alpha\n" });
    const nl_args = try std.fmt.allocPrint(arena, "{{\"path\":\"nl.txt\",\"content\":\"beta\"}}", .{});
    _ = try reg.execute(arena, io, testCall("write", nl_args));
    try std.testing.expectEqualStrings("beta\n", try tmp.dir.readFile(io, "nl.txt", &buf));
    const nl_append_args = try std.fmt.allocPrint(arena, "{{\"path\":\"nl.txt\",\"content\":\"gamma\"}}", .{});
    _ = try reg.execute(arena, io, testCall("write", nl_append_args));
    try std.testing.expectEqualStrings("gamma\n", try tmp.dir.readFile(io, "nl.txt", &buf));
    const append_verbatim_args = try std.fmt.allocPrint(arena, "{{\"path\":\"nl.txt\",\"content\":\"delta\",\"append\":true}}", .{});
    _ = try reg.execute(arena, io, testCall("write", append_verbatim_args));
    try std.testing.expectEqualStrings("gamma\ndelta", try tmp.dir.readFile(io, "nl.txt", &buf));

    // Tilde path via HOME.
    const tilde_args = try std.fmt.allocPrint(arena, "{{\"path\":\"~/tilde.txt\",\"content\":\"x\"}}", .{});
    const tilde = try reg.execute(arena, io, testCall("write", tilde_args));
    try std.testing.expect(!tilde.is_error);
    try std.testing.expectEqualStrings("x", try tmp.dir.readFile(io, "tilde.txt", &buf));

    // Validation of optional append and required fields, plus aliases/nulls.
    const bad_append = try reg.execute(arena, io, testCall("write", "{\"path\":\"x\",\"content\":\"y\",\"append\":\"no\"}"));
    try std.testing.expect(bad_append.is_error);
    try expectContains(bad_append.text, "invalid parameter 'append'");
    const missing_content = try reg.execute(arena, io, testCall("write", "{\"path\":\"x\"}"));
    try std.testing.expect(missing_content.is_error);
    try expectContains(missing_content.text, "invalid parameter 'content': required");
    const alias_args = try std.fmt.allocPrint(arena, "{{\"file_path\":\"alias.txt\",\"content\":\"ok\"}}", .{});
    const aliased = try reg.execute(arena, io, testCall("write", alias_args));
    try std.testing.expect(!aliased.is_error);
    try std.testing.expectEqualStrings("ok", try tmp.dir.readFile(io, "alias.txt", &buf));

    // Plan guard blocks non-plan writes and does not create parent dirs.
    try tmp.dir.createDirPath(io, "plans");
    const plan_path = try std.fs.path.join(arena, &.{ root, "plans", "plan.md" });
    reg.setPlanPath(plan_path);
    const blocked_args = try std.fmt.allocPrint(arena, "{{\"path\":\"blocked/deep/file.txt\",\"content\":\"bad\"}}", .{});
    const blocked = try reg.execute(arena, io, testCall("write", blocked_args));
    try std.testing.expect(blocked.is_error);
    try std.testing.expectEqualStrings("write restricted to plan file in plan mode", blocked.text);
    try std.testing.expect((std.Io.Dir.cwd().statFile(io, try std.fs.path.join(arena, &.{ root, "blocked" }), .{}) catch null) == null);

    const plan_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"content\":\"# Plan\"}}", .{plan_path});
    const plan_out = try reg.execute(arena, io, testCall("write", plan_args));
    try std.testing.expect(!plan_out.is_error);
    try std.testing.expectEqualStrings("# Plan", try tmp.dir.readFile(io, "plans/plan.md", &buf));

    const read_plan_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":1,\"limit\":0}}", .{plan_path});
    const read_plan = try reg.execute(arena, io, testCall("read", read_plan_args));
    try std.testing.expect(!read_plan.is_error);
    try std.testing.expectEqualStrings("1: # Plan", read_plan.text);
}

test "embedded edit tool handles fuzzy replace_all errors crlf shift approx and guard" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = try tempAbsPath(arena, &tmp);
    var reg = try Registry.init(arena, io, .{ .cwd = root });
    defer reg.deinit();
    var buf: [256]u8 = undefined;

    // Exact edit with shift note and diff-stat annotation.
    try tmp.dir.writeFile(io, .{ .sub_path = "shift.txt", .data = "a\nb\nc\nd\n" });
    const shift_edit = try reg.execute(arena, io, testCall("edit", "{\"path\":\"shift.txt\",\"old_string\":\"b\",\"new_string\":\"X\\nY\"}"));
    try std.testing.expect(!shift_edit.is_error);
    try expectContains(shift_edit.text, "edited ");
    try expectContains(shift_edit.text, "lines after 2 shifted by +1");
    try std.testing.expectEqualStrings("+2 -1", shift_edit.annotation);
    try std.testing.expectEqualStrings("a\nX\nY\nc\nd\n", try tmp.dir.readFile(io, "shift.txt", &buf));

    // Fuzzy indentation edit and replace_all with aliases.
    try tmp.dir.writeFile(io, .{ .sub_path = "fuzzy.txt", .data = "foo\nfoo\n" });
    const fuzzy_args =
        \\{"file_path":"fuzzy.txt","old":"foo","new":"bar"}
    ;
    const fuzzy = try reg.execute(arena, io, testCall("edit", fuzzy_args));
    try std.testing.expect(fuzzy.is_error);
    try std.testing.expectEqualStrings(fuzzy_replace.MULTIPLE_MATCHES, fuzzy.text);

    const replace_all_args =
        \\{"file_path":"fuzzy.txt","old":"foo","new":"bar","replace_all":true}
    ;
    const replaced = try reg.execute(arena, io, testCall("edit", replace_all_args));
    try std.testing.expect(!replaced.is_error);
    try std.testing.expectEqualStrings("+2 -2", replaced.annotation);
    try std.testing.expectEqualStrings("bar\nbar\n", try tmp.dir.readFile(io, "fuzzy.txt", &buf));

    try tmp.dir.writeFile(io, .{ .sub_path = "indent.txt", .data = "class Foo\n  def bar\n    baz(\n      a,\n    )\n  end\nend\n" });
    const indent_old = "def bar\n  baz(\n    a,\n  )\nend";
    const indent_new = "def bar\n  baz(\n    a,\n    b,\n  )\nend";
    const indent_args = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"indent.txt\",\"old_string\":{f},\"new_string\":{f}}}",
        .{ std.json.fmt(indent_old, .{}), std.json.fmt(indent_new, .{}) },
    );
    const indent_edit = try reg.execute(arena, io, testCall("edit", indent_args));
    try std.testing.expect(!indent_edit.is_error);
    try std.testing.expectEqualStrings(
        "class Foo\n  def bar\n    baz(\n      a,\n      b,\n    )\n  end\nend\n",
        try tmp.dir.readFile(io, "indent.txt", &buf),
    );

    // CRLF preservation.
    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = "fn f() {\r\n    a();\r\n}\r\n" });
    const crlf_edit = try reg.execute(arena, io, testCall("edit", "{\"path\":\"crlf.txt\",\"old_string\":\"    a();\",\"new_string\":\"    b();\\n    c();\"}"));
    try std.testing.expect(!crlf_edit.is_error);
    try std.testing.expectEqualStrings("fn f() {\r\n    b();\r\n    c();\r\n}\r\n", try tmp.dir.readFile(io, "crlf.txt", &buf));

    // No match and empty old string errors leave the file untouched.
    const before_fail = try arena.dupe(u8, try tmp.dir.readFile(io, "crlf.txt", &buf));
    const no_match = try reg.execute(arena, io, testCall("edit", "{\"path\":\"crlf.txt\",\"old_string\":\"missing\",\"new_string\":\"x\"}"));
    try std.testing.expect(no_match.is_error);
    try std.testing.expectEqualStrings(fuzzy_replace.NO_MATCH, no_match.text);
    const empty_old = try reg.execute(arena, io, testCall("edit", "{\"path\":\"crlf.txt\",\"old_string\":\"\",\"new_string\":\"x\"}"));
    try std.testing.expect(empty_old.is_error);
    try std.testing.expectEqualStrings(fuzzy_replace.EMPTY_OLD_STRING, empty_old.text);
    try std.testing.expectEqualStrings(before_fail, try tmp.dir.readFile(io, "crlf.txt", &buf));

    // Approximate-match warning and diff stat.
    try tmp.dir.writeFile(io, .{
        .sub_path = "approx.txt",
        .data = "fn h() {\n    validate();\n    process();\n    save();\n    log();\n    respond();\n}\n",
    });
    const approx_old = "fn h() {\n    validate();\n    WRONG();\n    save();\n    log();\n    respond();\n}";
    const approx_new = "fn h() {\n    validate();\n    fixed();\n    save();\n    log();\n    respond();\n}";
    const approx_args = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"approx.txt\",\"old_string\":{f},\"new_string\":{f}}}",
        .{ std.json.fmt(approx_old, .{}), std.json.fmt(approx_new, .{}) },
    );
    const approx = try reg.execute(arena, io, testCall("edit", approx_args));
    try std.testing.expect(!approx.is_error);
    try expectContains(approx.text, "old_string matched approximately. Re-read the file before editing it again");
    try std.testing.expectEqualStrings("+1 -1", approx.annotation);

    // Argument validation for replace_all and required alias handling.
    const bad_replace_all = try reg.execute(arena, io, testCall("edit", "{\"path\":\"crlf.txt\",\"old_string\":\"a\",\"new_string\":\"b\",\"replace_all\":\"yes\"}"));
    try std.testing.expect(bad_replace_all.is_error);
    try expectContains(bad_replace_all.text, "invalid parameter 'replace_all'");

    try tmp.dir.writeFile(io, .{ .sub_path = "nulls.txt", .data = "old text\n" });
    const null_args = "{\"path\":\"nulls.txt\",\"old_string\":\"old\",\"new_string\":\"new\",\"replace_all\":null}";
    const null_edit = try reg.execute(arena, io, testCall("edit", null_args));
    try std.testing.expect(!null_edit.is_error);
    try std.testing.expectEqualStrings("new text\n", try tmp.dir.readFile(io, "nulls.txt", &buf));

    // Plan guard.
    try tmp.dir.createDirPath(io, "plans");
    const plan_path = try std.fs.path.join(arena, &.{ root, "plans", "plan.md" });
    reg.setPlanPath(plan_path);
    const blocked = try reg.execute(arena, io, testCall("edit", "{\"path\":\"nulls.txt\",\"old_string\":\"new\",\"new_string\":\"x\"}"));
    try std.testing.expect(blocked.is_error);
    try std.testing.expectEqualStrings("write restricted to plan file in plan mode", blocked.text);
    try std.testing.expectEqualStrings("new text\n", try tmp.dir.readFile(io, "nulls.txt", &buf));

    const plan_write = try reg.execute(arena, io, testCall("write", "{\"path\":\"plans/plan.md\",\"content\":\"old plan\\n\"}"));
    try std.testing.expect(!plan_write.is_error);
    const plan_edit = try reg.execute(arena, io, testCall("edit", "{\"path\":\"plans/plan.md\",\"old_string\":\"old plan\",\"new_string\":\"new plan\"}"));
    try std.testing.expect(!plan_edit.is_error);
    try std.testing.expectEqualStrings("new plan\n", try tmp.dir.readFile(io, "plans/plan.md", &buf));
}
