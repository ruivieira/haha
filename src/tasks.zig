//! Per-chat sub-agent task manager: task lifecycle, concurrency semaphore,
//! checkpoints/resume, permission broker hooks, and background result sinks.

const std = @import("std");
const agent = @import("agent.zig");
const checkpoint = @import("checkpoint.zig");
const config = @import("config.zig");
const http_client = @import("http_client.zig");
const permissions = @import("permissions.zig");
const provider = @import("provider.zig");
const schema = @import("schema.zig");
const skills = @import("skills.zig");
const subagent = @import("subagent.zig");
const test_support = @import("test_support.zig");
const tool = @import("tool.zig");

pub const OWNER: []const u8 = "main";

// Active checkpoint paths across all managers in the process. Protected by a
// dedicated mutex; keys are owned copies allocated with the page allocator.
var active_checkpoints_mutex: std.Io.Mutex = .init;
var active_checkpoints: std.StringHashMapUnmanaged(void) = .empty;

fn registerActiveCheckpoint(io: std.Io, path: []const u8) void {
    active_checkpoints_mutex.lockUncancelable(io);
    defer active_checkpoints_mutex.unlock(io);
    if (active_checkpoints.contains(path)) return;
    const key = std.heap.page_allocator.dupe(u8, path) catch return;
    active_checkpoints.put(std.heap.page_allocator, key, {}) catch std.heap.page_allocator.free(key);
}

fn unregisterActiveCheckpoint(io: std.Io, path: []const u8) void {
    active_checkpoints_mutex.lockUncancelable(io);
    defer active_checkpoints_mutex.unlock(io);
    if (active_checkpoints.fetchRemove(path)) |kv| std.heap.page_allocator.free(kv.key);
}

fn isActiveCheckpoint(io: std.Io, path: []const u8) bool {
    active_checkpoints_mutex.lockUncancelable(io);
    defer active_checkpoints_mutex.unlock(io);
    return active_checkpoints.contains(path);
}

pub const TaskStatus = enum { queued, running, done, @"error", cancelled, saved };

pub fn statusIcon(status: TaskStatus) []const u8 {
    return switch (status) {
        .queued => "…",
        .running => "⠋",
        .done => "●",
        .@"error" => "✗",
        .cancelled => "■",
        .saved => "□",
    };
}

pub const Runtime = struct {
    parent_cfg: config.ResolvedConfig,
    subagents: config.SubagentConfig,
    providers: []const config.ProviderEntry,
    env: test_support.Env,
    fs: test_support.Fs,
    clock: test_support.Clock,
    cwd: []const u8,
    config_dir: ?[]const u8,
    state_dir: []const u8,
    skills: ?*skills.Service,
    permissions: *permissions.Manager,
};

pub const StatusUpdate = struct {
    id: []const u8,
    description: []const u8,
    subagent_type: []const u8,
    model_spec: []const u8,
    status: TaskStatus,
    background: bool,
    started_at: ?i64,
    finished_at: ?i64,
    duration_ns: u64,
    stats: subagent.Stats,
    is_error: bool,
    invocation_id: []const u8 = "",
};

pub const Completion = struct {
    id: []const u8,
    description: []const u8,
    kind: subagent.Kind,
    model_spec: []const u8,
    status: TaskStatus,
    background: bool,
    user_stopped: bool,
    is_error: bool,
    text: []const u8,
    output: []const u8,
    annotation: []const u8,
    stats: subagent.Stats,
};

pub const Sink = struct {
    ctx: ?*anyopaque = null,
    on_event: ?*const fn (ctx: ?*anyopaque, id: []const u8, ev: agent.Event) void = null,
    on_status: ?*const fn (ctx: ?*anyopaque, update: StatusUpdate) void = null,
    on_result: ?*const fn (ctx: ?*anyopaque, completion: Completion) void = null,
    ask: ?*const fn (ctx: ?*anyopaque, id: []const u8, description: []const u8, req: permissions.Prompt, control: *agent.TurnControl) permissions.Answer = null,
    cancel_ask: ?*const fn (ctx: ?*anyopaque, id: []const u8) void = null,
};

pub const TaskInfo = struct {
    id: []const u8,
    description: []const u8,
    subagent_type: []const u8,
    model_spec: []const u8,
    status: TaskStatus,
    background: bool,
    movable: bool,
    stats: subagent.Stats,
    created_at: i64,
    started_at: ?i64,
    finished_at: ?i64,
    duration_ns: u64,
    result_text: ?[]const u8,
    is_error: bool,
    saved: bool,
    invocation_id: []const u8 = "",

    pub fn clone(self: TaskInfo, allocator: std.mem.Allocator) !TaskInfo {
        return .{
            .id = try allocator.dupe(u8, self.id),
            .description = try allocator.dupe(u8, self.description),
            .subagent_type = try allocator.dupe(u8, self.subagent_type),
            .model_spec = try allocator.dupe(u8, self.model_spec),
            .status = self.status,
            .background = self.background,
            .movable = self.movable,
            .stats = self.stats,
            .created_at = self.created_at,
            .started_at = self.started_at,
            .finished_at = self.finished_at,
            .duration_ns = self.duration_ns,
            .result_text = if (self.result_text) |t| try allocator.dupe(u8, t) else null,
            .is_error = self.is_error,
            .saved = self.saved,
            .invocation_id = try allocator.dupe(u8, self.invocation_id),
        };
    }
};

fn freeTaskInfo(allocator: std.mem.Allocator, info: TaskInfo) void {
    allocator.free(info.id);
    allocator.free(info.description);
    allocator.free(info.subagent_type);
    allocator.free(info.model_spec);
    allocator.free(info.invocation_id);
    if (info.result_text) |t| allocator.free(t);
}

pub fn freeInfos(allocator: std.mem.Allocator, infos: []const TaskInfo) void {
    for (infos) |info| freeTaskInfo(allocator, info);
    allocator.free(infos);
}

fn cloneTaskInfo(allocator: std.mem.Allocator, source: TaskInfo) !TaskInfo {
    const id = try allocator.dupe(u8, source.id);
    errdefer allocator.free(id);
    const description = try allocator.dupe(u8, source.description);
    errdefer allocator.free(description);
    const subagent_type = try allocator.dupe(u8, source.subagent_type);
    errdefer allocator.free(subagent_type);
    const model_spec = try allocator.dupe(u8, source.model_spec);
    errdefer allocator.free(model_spec);
    const invocation_id = try allocator.dupe(u8, source.invocation_id);
    errdefer allocator.free(invocation_id);
    const result_text: ?[]const u8 = if (source.result_text) |t| try allocator.dupe(u8, t) else null;
    return .{
        .id = id,
        .description = description,
        .subagent_type = subagent_type,
        .model_spec = model_spec,
        .status = source.status,
        .background = source.background,
        .movable = source.movable,
        .stats = source.stats,
        .created_at = source.created_at,
        .started_at = source.started_at,
        .finished_at = source.finished_at,
        .duration_ns = source.duration_ns,
        .result_text = result_text,
        .is_error = source.is_error,
        .saved = source.saved,
        .invocation_id = invocation_id,
    };
}

const Task = struct {
    manager: *TaskManager,
    input_arena: std.heap.ArenaAllocator,
    id: []const u8,
    description: []const u8,
    invocation_id: []const u8 = "",
    prompt: []const u8,
    kind: subagent.Kind,
    model_spec: []const u8,
    model_cfg: config.ResolvedConfig,
    output_schema_json: ?[]const u8 = null,
    checkpoint_path: ?[]const u8 = null,
    background: bool = false,
    detached: bool = false,
    is_resume: bool = false,
    initial_history: []provider.Message = &.{},
    initial_capture_json: ?[]const u8 = null,
    initial_stats: subagent.Stats = .{},
    created_at: i64 = 0,
    started_at: ?i64 = null,
    finished_at: ?i64 = null,
    duration_ns: u64 = 0,
    status: TaskStatus = .queued,
    completed: bool = false,
    slot_held: bool = false,
    stop_requested: bool = false,
    foreground_waiters: usize = 0,
    readers: usize = 0,
    cancelled: bool = false,
    is_error: bool = false,
    stats: subagent.Stats = .{},
    result_text: ?[]const u8 = null,
    result_output: ?[]const u8 = null,
    annotation: ?[]const u8 = null,
    control: agent.TurnControl,
    thread: ?std.Thread = null,
};

pub const TaskManager = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    rt: Runtime,
    chat_id: []const u8,
    sink: Sink,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    tasks: std.ArrayList(*Task) = .empty,
    resume_claims: std.StringHashMap(void),
    next_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    running_count: u32 = 0,
    shutdown_flag: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, rt: Runtime, chat_id: []const u8, sink: Sink) !*TaskManager {
        const self = try allocator.create(TaskManager);
        errdefer allocator.destroy(self);
        const chat_copy = try allocator.dupe(u8, chat_id);
        errdefer allocator.free(chat_copy);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .rt = rt,
            .chat_id = chat_copy,
            .sink = sink,
            .resume_claims = std.StringHashMap(void).init(allocator),
        };
        self.cleanupExpired();
        return self;
    }

    pub fn deinit(self: *TaskManager) void {
        self.shutdown();
        self.mutex.lockUncancelable(self.io);
        const tasks = self.tasks.toOwnedSlice(self.allocator) catch &.{};
        self.mutex.unlock(self.io);
        for (tasks) |task| self.destroyTask(task);
        self.allocator.free(tasks);
        self.tasks.deinit(self.allocator);
        var it = self.resume_claims.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.resume_claims.deinit();
        self.allocator.free(self.chat_id);
        self.allocator.destroy(self);
    }

    pub fn nowSeconds(self: *TaskManager) i64 {
        return self.now();
    }

    pub fn bridge(self: *TaskManager) tool.SubagentBridge {
        return .{
            .ctx = @ptrCast(self),
            .run_fn = runBridge,
            .message_fn = messageBridge,
            .stop_fn = stopBridge,
        };
    }

    fn runBridge(ctx: ?*anyopaque, allocator: std.mem.Allocator, request_json: []const u8, invocation_id: []const u8) tool.SubagentReply {
        const self: *TaskManager = @ptrCast(@alignCast(ctx.?));
        return self.handleRunForInvocation(allocator, request_json, invocation_id);
    }

    fn messageBridge(ctx: ?*anyopaque, allocator: std.mem.Allocator, request_json: []const u8) tool.SubagentReply {
        const self: *TaskManager = @ptrCast(@alignCast(ctx.?));
        return self.handleMessage(allocator, request_json);
    }

    fn stopBridge(ctx: ?*anyopaque, allocator: std.mem.Allocator, task_id: []const u8) tool.SubagentReply {
        const self: *TaskManager = @ptrCast(@alignCast(ctx.?));
        return self.handleStop(allocator, task_id);
    }

    fn now(self: *TaskManager) i64 {
        return self.rt.clock.nowSeconds();
    }

    fn subagentContext(self: *TaskManager) subagent.Context {
        return .{
            .io = self.io,
            .parent_cfg = self.rt.parent_cfg,
            .subagents = self.rt.subagents,
            .providers = self.rt.providers,
            .env = self.rt.env,
            .fs = self.rt.fs,
            .clock = self.rt.clock,
            .cwd = self.rt.cwd,
            .config_dir = self.rt.config_dir,
            .state_dir = self.rt.state_dir,
            .skills = self.rt.skills,
            .permissions = self.rt.permissions,
        };
    }

    fn completeTask(self: *TaskManager, task: *Task, outcome: ?*const subagent.Outcome, slot_acquired: bool) void {
        completeTaskImpl(self, task, outcome, slot_acquired);
    }

    fn emitStatus(self: *TaskManager, update: StatusUpdate) void {
        if (self.sink.on_status) |f| f(self.sink.ctx, update);
    }

    fn emitEvent(self: *TaskManager, task: *Task, ev: agent.Event) void {
        if (self.sink.on_event) |f| f(self.sink.ctx, task.id, ev);
    }

    fn acquireSlot(self: *TaskManager, control: *agent.TurnControl) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.running_count >= self.rt.subagents.max_concurrent) {
            if (self.shutdown_flag or control.isCancelled()) return false;
            self.cond.waitUncancelable(self.io, &self.mutex);
        }
        if (self.shutdown_flag or control.isCancelled()) return false;
        self.running_count += 1;
        return true;
    }

    fn releaseSlotLocked(self: *TaskManager) void {
        if (self.running_count > 0) self.running_count -= 1;
        self.cond.broadcast(self.io);
    }

    const StatusSnapshot = struct {
        id: []u8,
        description: []u8,
        subagent_type: []u8,
        model_spec: []u8,
        invocation_id: []u8,
        update: StatusUpdate,

        fn deinit(self: *StatusSnapshot, allocator: std.mem.Allocator) void {
            allocator.free(self.id);
            allocator.free(self.description);
            allocator.free(self.subagent_type);
            allocator.free(self.model_spec);
            allocator.free(self.invocation_id);
        }
    };

    /// Must be called with the manager mutex held so `task` cannot be freed
    /// before its strings are copied. The returned snapshot may be emitted
    /// after unlocking.
    fn snapshotStatusLocked(self: *TaskManager, task: *Task) !StatusSnapshot {
        const id = try self.allocator.dupe(u8, task.id);
        errdefer self.allocator.free(id);
        const description = try self.allocator.dupe(u8, task.description);
        errdefer self.allocator.free(description);
        const subagent_type = try self.allocator.dupe(u8, @tagName(task.kind));
        errdefer self.allocator.free(subagent_type);
        const model_spec = try self.allocator.dupe(u8, task.model_spec);
        errdefer self.allocator.free(model_spec);
        const invocation_id = try self.allocator.dupe(u8, task.invocation_id);
        errdefer self.allocator.free(invocation_id);
        return .{
            .id = id,
            .description = description,
            .subagent_type = subagent_type,
            .model_spec = model_spec,
            .invocation_id = invocation_id,
            .update = .{
                .id = id,
                .description = description,
                .subagent_type = subagent_type,
                .model_spec = model_spec,
                .status = task.status,
                .background = task.background,
                .started_at = task.started_at,
                .finished_at = task.finished_at,
                .duration_ns = task.duration_ns,
                .stats = task.stats,
                .is_error = task.is_error,
                .invocation_id = invocation_id,
            },
        };
    }

    fn emitSnapshot(self: *TaskManager, snap_opt: ?StatusSnapshot) void {
        var snap = snap_opt orelse return;
        self.emitStatus(snap.update);
        snap.deinit(self.allocator);
    }

    fn emitCurrentStatus(self: *TaskManager, task: *Task) void {
        self.mutex.lockUncancelable(self.io);
        const snap = self.snapshotStatusLocked(task) catch null;
        self.mutex.unlock(self.io);
        self.emitSnapshot(snap);
    }

    fn destroyTask(self: *TaskManager, task: *Task) void {
        if (task.checkpoint_path) |path| unregisterActiveCheckpoint(self.io, path);
        if (task.thread) |t| t.join();
        if (task.result_text) |v| self.allocator.free(v);
        if (task.result_output) |v| self.allocator.free(v);
        if (task.annotation) |v| self.allocator.free(v);
        task.control.deinit();
        task.input_arena.deinit();
        self.allocator.destroy(task);
    }

    pub fn shutdown(self: *TaskManager) void {
        self.mutex.lockUncancelable(self.io);
        if (self.shutdown_flag and self.tasks.items.len == 0) {
            self.mutex.unlock(self.io);
            return;
        }
        self.shutdown_flag = true;
        const snap = self.allocator.dupe(*Task, self.tasks.items) catch &.{};
        for (snap) |task| {
            if (!task.completed) {
                task.control.cancel();
                if (self.sink.cancel_ask) |f| f(self.sink.ctx, task.id);
            }
        }
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        self.allocator.free(snap);
        self.mutex.lockUncancelable(self.io);
        const ThreadEntry = struct {
            task_addr: usize,
            thread: std.Thread,
        };
        var thread_count: usize = 0;
        for (self.tasks.items) |task| {
            if (task.thread != null) thread_count += 1;
        }
        var joined_threads: ?[]ThreadEntry = null;
        if (thread_count > 0) {
            joined_threads = self.allocator.alloc(ThreadEntry, thread_count) catch null;
            if (joined_threads) |entries| {
                var idx: usize = 0;
                for (self.tasks.items) |task| {
                    if (task.thread) |t| {
                        entries[idx] = .{ .task_addr = @intFromPtr(task), .thread = t };
                        idx += 1;
                    }
                }
            }
        }
        self.mutex.unlock(self.io);
        if (joined_threads) |entries| {
            for (entries) |entry| entry.thread.join();
            self.mutex.lockUncancelable(self.io);
            for (self.tasks.items) |task| {
                for (entries) |entry| {
                    if (entry.task_addr == @intFromPtr(task)) {
                        task.thread = null;
                        break;
                    }
                }
            }
            self.mutex.unlock(self.io);
            self.allocator.free(entries);
        }
    }

    // ------------------------------------------------------------------
    // Host API: run / message / stop
    // ------------------------------------------------------------------

    pub fn handleRun(self: *TaskManager, allocator: std.mem.Allocator, request_json: []const u8) tool.SubagentReply {
        return self.handleRunForInvocation(allocator, request_json, "");
    }

    pub fn handleRunForInvocation(self: *TaskManager, allocator: std.mem.Allocator, request_json: []const u8, invocation_id: []const u8) tool.SubagentReply {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, request_json, .{}) catch |err| {
            return replyErr(allocator, "invalid subagent request: {s}", .{@errorName(err)});
        };
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return replyErr(allocator, "invalid subagent request: expected an object", .{}),
        };
        const resume_value = fieldString(root, "resume");
        if (resume_value) |rid| {
            return self.handleResume(allocator, root, rid, invocation_id);
        }
        return self.spawnNew(allocator, root, invocation_id);
    }

    fn destroyUnstarted(self: *TaskManager, task: *Task) void {
        if (task.checkpoint_path) |path| unregisterActiveCheckpoint(self.io, path);
        task.control.deinit();
        task.input_arena.deinit();
        self.allocator.destroy(task);
    }

    fn spawnNew(self: *TaskManager, allocator: std.mem.Allocator, root: std.json.ObjectMap, invocation_id: []const u8) tool.SubagentReply {
        const description_raw = fieldString(root, "description") orelse "";
        const prompt_raw = fieldString(root, "prompt") orelse "";
        if (std.mem.trim(u8, description_raw, " \t\r\n").len == 0) return replyErr(allocator, "invalid arguments for task: 'description' is required for a new task", .{});
        if (std.mem.trim(u8, prompt_raw, " \t\r\n").len == 0) return replyErr(allocator, "invalid arguments for task: 'prompt' is required for a new task", .{});
        const background = fieldBool(root, "background") orelse false;
        if (background and !self.rt.subagents.allow_background) {
            return replyErr(allocator, "invalid arguments for task: background tasks are disabled by the subagents configuration", .{});
        }
        const kind_raw = fieldString(root, "subagent_type") orelse "research";
        const kind = subagent.Kind.parse(kind_raw) orelse return replyErr(allocator, "invalid arguments for task: subagent_type must be 'research' or 'general'", .{});
        const requested_model = fieldString(root, "model");
        const requested_tier = fieldString(root, "model_tier");
        if (requested_model != null and !self.rt.subagents.allow_model) {
            return replyErr(allocator, "invalid arguments for task: exact model selection is disabled by the subagents configuration", .{});
        }
        if (requested_tier != null and !self.rt.subagents.allow_model_tier) {
            return replyErr(allocator, "invalid arguments for task: model_tier selection is disabled by the subagents configuration", .{});
        }

        const task = self.allocator.create(Task) catch return replyErr(allocator, "out of memory", .{});
        task.* = .{
            .manager = self,
            .input_arena = std.heap.ArenaAllocator.init(self.allocator),
            .id = "",
            .description = "",
            .prompt = "",
            .kind = kind,
            .model_spec = "",
            .model_cfg = undefined,
            .control = agent.TurnControl.init(self.allocator, self.io),
            .background = background,
            .created_at = self.now(),
        };
        var owned = true;
        defer if (owned) self.destroyUnstarted(task);
        const input = task.input_arena.allocator();

        const spec = switch (config.resolveTier(input, self.rt.providers, self.rt.parent_cfg.model_spec, self.rt.subagents, requested_tier, requested_model)) {
            .ok => |v| v,
            .err => |e| return replyErr(allocator, "{s}", .{e}),
        };
        const model_cfg = switch (config.resolveModel(input, self.rt.providers, self.rt.env, self.rt.fs, self.rt.state_dir, spec)) {
            .ok => |v| v,
            .err => |e| return replyErr(allocator, "{s}", .{e}),
        };

        var output_schema_json: ?[]const u8 = null;
        if (root.get("output_schema")) |schema_val| {
            if (schema_val == .null) {} else if (schema_val != .object) {
                return replyErr(allocator, "invalid arguments for task: output_schema must be a JSON Schema object", .{});
            } else {
                const root_type = schema_val.object.get("type");
                if (root_type == null or root_type.? != .string or !std.mem.eql(u8, root_type.?.string, "object")) {
                    return replyErr(allocator, "invalid arguments for task: output_schema root must have type \"object\"", .{});
                }
                const schema_text = std.json.Stringify.valueAlloc(input, schema_val, .{}) catch return replyErr(allocator, "out of memory", .{});
                switch (schema.compile(input, schema_text)) {
                    .ok => {},
                    .schema => |reason| return replyErr(allocator, "invalid output_schema: {s}", .{reason}),
                    .invalid => return replyErr(allocator, "invalid output_schema", .{}),
                }
                output_schema_json = schema_text;
            }
        }

        task.description = input.dupe(u8, description_raw) catch return replyErr(allocator, "out of memory", .{});
        task.invocation_id = input.dupe(u8, invocation_id) catch return replyErr(allocator, "out of memory", .{});
        task.prompt = input.dupe(u8, prompt_raw) catch return replyErr(allocator, "out of memory", .{});
        task.model_cfg = model_cfg;
        task.model_cfg.model_spec = input.dupe(u8, model_cfg.model_spec) catch return replyErr(allocator, "out of memory", .{});
        task.model_spec = task.model_cfg.model_spec;
        task.output_schema_json = output_schema_json;
        task.id = self.generateId(input) catch return replyErr(allocator, "out of memory", .{});
        task.checkpoint_path = checkpoint.recordPath(input, self.rt.state_dir, self.chat_id, task.id) catch return replyErr(allocator, "out of memory", .{});

        owned = false;
        return self.startTask(allocator, task, false);
    }

    fn handleResume(self: *TaskManager, allocator: std.mem.Allocator, root: std.json.ObjectMap, raw_id: []const u8, invocation_id: []const u8) tool.SubagentReply {
        if (std.mem.trim(u8, raw_id, " \t\r\n").len == 0) {
            return replyErr(allocator, "invalid arguments for task: 'resume' must be a non-empty task id", .{});
        }
        if (fieldString(root, "model") != null or fieldString(root, "model_tier") != null or fieldString(root, "subagent_type") != null or root.get("output_schema") != null) {
            return replyErr(allocator, "invalid arguments for task: with 'resume', only resume, prompt, description and background are allowed", .{});
        }
        const background = fieldBool(root, "background") orelse false;
        if (background and !self.rt.subagents.allow_background) {
            return replyErr(allocator, "invalid arguments for task: background tasks are disabled by the subagents configuration", .{});
        }
        const task = self.allocator.create(Task) catch return replyErr(allocator, "out of memory", .{});
        task.* = .{
            .manager = self,
            .input_arena = std.heap.ArenaAllocator.init(self.allocator),
            .id = "",
            .description = "",
            .prompt = "",
            .kind = .research,
            .model_spec = "",
            .model_cfg = undefined,
            .control = agent.TurnControl.init(self.allocator, self.io),
            .background = background,
            .is_resume = true,
        };
        var owned = true;
        defer if (owned) self.destroyUnstarted(task);
        const in = task.input_arena.allocator();
        const id_trim = std.mem.trim(u8, raw_id, " \t\r\n");
        const path = checkpoint.recordPath(in, self.rt.state_dir, self.chat_id, id_trim) catch return replyErr(allocator, "out of memory", .{});
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.isRunningLocked(id_trim)) return replyErr(allocator, "task '{s}' is still running", .{id_trim});
            if (self.resume_claims.contains(id_trim)) return replyErr(allocator, "task '{s}' is already being resumed", .{id_trim});
        }
        const record = (checkpoint.load(in, self.io, path) catch |err| {
            return replyErr(allocator, "failed to load checkpoint for task '{s}': {s}", .{ id_trim, @errorName(err) });
        }) orelse return replyErr(allocator, "unknown task '{s}' (no saved checkpoint)", .{id_trim});
        if (!std.mem.eql(u8, record.owner, OWNER)) {
            return replyErr(allocator, "task '{s}' belongs to another owner", .{id_trim});
        }
        const model_cfg = switch (config.resolveModel(in, self.rt.providers, self.rt.env, self.rt.fs, self.rt.state_dir, record.model_spec)) {
            .ok => |c| c,
            .err => |e| return replyErr(allocator, "{s}", .{e}),
        };
        task.id = in.dupe(u8, id_trim) catch return replyErr(allocator, "out of memory", .{});
        task.invocation_id = in.dupe(u8, invocation_id) catch return replyErr(allocator, "out of memory", .{});
        task.description = if (fieldString(root, "description")) |d| (if (std.mem.trim(u8, d, " \t\r\n").len > 0) in.dupe(u8, d) catch return replyErr(allocator, "out of memory", .{}) else record.description) else record.description;
        task.prompt = if (fieldString(root, "prompt")) |p| in.dupe(u8, p) catch return replyErr(allocator, "out of memory", .{}) else "";
        task.kind = subagent.Kind.parse(record.subagent_type) orelse .research;
        task.model_cfg = model_cfg;
        task.model_spec = record.model_spec;
        task.output_schema_json = record.output_schema_json;
        task.initial_capture_json = record.structured_value_json;
        task.initial_history = record.history;
        task.initial_stats = .{ .turns = record.turns, .tool_calls = record.tool_calls, .failed_tool_calls = record.failed_tool_calls };
        task.checkpoint_path = path;
        task.created_at = record.created_at;

        var old_task: ?*Task = null;
        {
            self.mutex.lockUncancelable(self.io);
            var i: usize = 0;
            while (i < self.tasks.items.len) {
                if (std.mem.eql(u8, self.tasks.items[i].id, id_trim)) {
                    if (!self.tasks.items[i].completed) {
                        self.mutex.unlock(self.io);
                        return replyErr(allocator, "task '{s}' is still running", .{id_trim});
                    }
                    if (self.tasks.items[i].foreground_waiters > 0) {
                        self.mutex.unlock(self.io);
                        return replyErr(allocator, "task '{s}' is still awaited by a foreground caller", .{id_trim});
                    }
                    if (self.tasks.items[i].readers > 0) {
                        self.mutex.unlock(self.io);
                        return replyErr(allocator, "task '{s}' is still in use", .{id_trim});
                    }
                    old_task = self.tasks.orderedRemove(i);
                    continue;
                }
                i += 1;
            }
            self.mutex.unlock(self.io);
        }
        if (old_task) |old| self.destroyTask(old);
        owned = false;
        return self.startTask(allocator, task, true);
    }

    fn isRunningLocked(self: *TaskManager, id: []const u8) bool {
        for (self.tasks.items) |t| {
            if (std.mem.eql(u8, t.id, id) and !t.completed) return true;
        }
        return false;
    }

    fn generateId(self: *TaskManager, allocator: std.mem.Allocator) ![]const u8 {
        while (true) {
            const n = self.next_id.fetchAdd(1, .monotonic) + 1;
            const ts: u64 = @intCast(@max(@divTrunc(std.Io.Timestamp.now(self.io, .awake).nanoseconds, 1_000_000), 0));
            const id = try std.fmt.allocPrint(allocator, "t-{x}{x}", .{ ts, n });
            var exists = false;
            self.mutex.lockUncancelable(self.io);
            for (self.tasks.items) |t| {
                if (std.mem.eql(u8, t.id, id)) {
                    exists = true;
                    break;
                }
            }
            self.mutex.unlock(self.io);
            if (!exists) return id;
        }
    }

    fn startTask(self: *TaskManager, allocator: std.mem.Allocator, task: *Task, resuming: bool) tool.SubagentReply {
        // Insert under the lock and check claims.
        var old_removed: ?*Task = null;
        self.mutex.lockUncancelable(self.io);
        if (self.shutdown_flag) {
            self.mutex.unlock(self.io);
            self.destroyUnstarted(task);
            return replyErr(allocator, "subagent manager is shutting down", .{});
        }
        if (resuming) {
            if (self.resume_claims.contains(task.id)) {
                self.mutex.unlock(self.io);
                self.destroyUnstarted(task);
                return replyErr(allocator, "task '{s}' is already being resumed", .{task.id});
            }
            const claim_key = self.allocator.dupe(u8, task.id) catch {
                self.mutex.unlock(self.io);
                self.destroyUnstarted(task);
                return replyErr(allocator, "out of memory", .{});
            };
            self.resume_claims.put(claim_key, {}) catch {
                self.allocator.free(claim_key);
                self.mutex.unlock(self.io);
                self.destroyUnstarted(task);
                return replyErr(allocator, "out of memory", .{});
            };
        }
        _ = &old_removed;
        self.tasks.append(self.allocator, task) catch {
            if (resuming) self.releaseClaimLocked(task.id);
            self.mutex.unlock(self.io);
            self.destroyUnstarted(task);
            return replyErr(allocator, "out of memory", .{});
        };
        if (task.checkpoint_path) |path| registerActiveCheckpoint(self.io, path);
        const queued_snap = self.snapshotStatusLocked(task) catch null;
        self.mutex.unlock(self.io);
        self.emitSnapshot(queued_snap);

        if (task.background) {
            self.mutex.lockUncancelable(self.io);
            if (self.shutdown_flag or task.control.isCancelled()) {
                const shutting_down = self.shutdown_flag;
                const snap = self.finishBeforeStartLocked(task, resuming);
                self.mutex.unlock(self.io);
                self.emitSnapshot(snap);
                if (shutting_down) return replyErr(allocator, "subagent manager is shutting down", .{});
                return replyErr(allocator, "subagent was cancelled before start", .{});
            }
            const spawn_res = std.Thread.spawn(.{}, taskThreadMain, .{task});
            if (spawn_res) |thread| {
                task.thread = thread;
                const receipt = self.receiptReply(allocator, task, "Started background task");
                self.mutex.unlock(self.io);
                return receipt;
            } else |_| {
                task.completed = true;
                task.status = .@"error";
                task.is_error = true;
                task.finished_at = self.now();
                task.result_text = self.allocator.dupe(u8, "failed to spawn task thread") catch null;
                task.result_output = if (task.result_text) |t| self.allocator.dupe(u8, t) catch null else null;
                if (task.checkpoint_path) |path| unregisterActiveCheckpoint(self.io, path);
                if (resuming) self.releaseClaimLocked(task.id);
                self.cond.broadcast(self.io);
                const failed_snap = self.snapshotStatusLocked(task) catch null;
                self.mutex.unlock(self.io);
                self.emitSnapshot(failed_snap);
                return replyErr(allocator, "failed to spawn task thread", .{});
            }
        }

        // Foreground: acquire a slot before the task is movable.
        if (!self.acquireSlot(&task.control)) {
            self.finishBeforeStart(task, resuming);
            return replyErr(allocator, "subagent was cancelled before start", .{});
        }
        self.mutex.lockUncancelable(self.io);
        if (self.shutdown_flag or task.control.isCancelled()) {
            self.releaseSlotLocked();
            self.mutex.unlock(self.io);
            self.finishBeforeStart(task, resuming);
            return replyErr(allocator, "subagent was cancelled before start", .{});
        }
        task.slot_held = true;
        task.status = .running;
        task.started_at = self.now();
        task.foreground_waiters += 1;
        const spawn_res = std.Thread.spawn(.{}, taskThreadMain, .{task});
        if (spawn_res) |thread| {
            task.thread = thread;
            const running_snap = self.snapshotStatusLocked(task) catch null;
            self.mutex.unlock(self.io);
            self.emitSnapshot(running_snap);
        } else |_| {
            task.completed = true;
            task.status = .@"error";
            task.is_error = true;
            task.finished_at = self.now();
            task.result_text = self.allocator.dupe(u8, "failed to spawn task thread") catch null;
            task.result_output = if (task.result_text) |t| self.allocator.dupe(u8, t) catch null else null;
            self.releaseSlotLocked();
            if (task.checkpoint_path) |path| unregisterActiveCheckpoint(self.io, path);
            if (resuming) self.releaseClaimLocked(task.id);
            if (task.foreground_waiters > 0) task.foreground_waiters -= 1;
            self.cond.broadcast(self.io);
            const failed_snap = self.snapshotStatusLocked(task) catch null;
            self.mutex.unlock(self.io);
            self.emitSnapshot(failed_snap);
            return replyErr(allocator, "failed to spawn task thread", .{});
        }

        self.mutex.lockUncancelable(self.io);
        while (!task.completed and !task.detached and !self.shutdown_flag) {
            self.cond.waitUncancelable(self.io, &self.mutex);
        }
        if (task.detached) {
            const receipt = self.receiptReply(allocator, task, "Moved task to background");
            task.foreground_waiters -= 1;
            self.mutex.unlock(self.io);
            return receipt;
        }
        if (task.completed) {
            const text = task.result_text orelse "";
            const output = task.result_output orelse text;
            const annotation = task.annotation orelse "";
            const is_error = task.is_error;
            const resumable = !task.stop_requested and if (task.checkpoint_path) |p|
                checkpoint.fileMtimeSeconds(self.io, p) != null
            else
                false;
            const id_copy = allocator.dupe(u8, task.id) catch "";
            const text_copy = allocator.dupe(u8, text) catch "";
            const output_copy = allocator.dupe(u8, output) catch "";
            const annotation_copy = allocator.dupe(u8, annotation) catch "";
            task.foreground_waiters -= 1;
            self.mutex.unlock(self.io);
            return replyOk(allocator, &.{
                .{ .key = "text", .value = .{ .string = text_copy } },
                .{ .key = "output", .value = .{ .string = output_copy } },
                .{ .key = "annotation", .value = .{ .string = annotation_copy } },
                .{ .key = "is-error", .value = .{ .bool = is_error } },
                .{ .key = "task-id", .value = .{ .string = id_copy } },
                .{ .key = "background", .value = .{ .bool = false } },
                .{ .key = "resumable", .value = .{ .bool = resumable } },
            });
        }
        // Shutdown while waiting.
        task.foreground_waiters -= 1;
        self.mutex.unlock(self.io);
        return replyErr(allocator, "subagent manager is shutting down", .{});
    }

    fn releaseClaimLocked(self: *TaskManager, id: []const u8) void {
        if (self.resume_claims.fetchRemove(id)) |kv| self.allocator.free(kv.key);
    }

    fn finishBeforeStartLocked(self: *TaskManager, task: *Task, resuming: bool) ?StatusSnapshot {
        task.completed = true;
        task.status = .cancelled;
        task.cancelled = true;
        task.is_error = true;
        task.finished_at = self.now();
        task.result_text = self.allocator.dupe(u8, "subagent cancelled before start") catch null;
        task.result_output = if (task.result_text) |t| self.allocator.dupe(u8, t) catch null else null;
        task.annotation = self.allocator.dupe(u8, "0 turns · 0 tool calls") catch null;
        if (task.checkpoint_path) |path| {
            if (task.stop_requested) checkpoint.delete(self.io, path);
            unregisterActiveCheckpoint(self.io, path);
        }
        if (resuming) self.releaseClaimLocked(task.id);
        self.cond.broadcast(self.io);
        return self.snapshotStatusLocked(task) catch null;
    }

    fn finishBeforeStart(self: *TaskManager, task: *Task, resuming: bool) void {
        self.mutex.lockUncancelable(self.io);
        const snap = self.finishBeforeStartLocked(task, resuming);
        self.mutex.unlock(self.io);
        self.emitSnapshot(snap);
    }

    fn receiptReply(self: *TaskManager, allocator: std.mem.Allocator, task: *Task, verb: []const u8) tool.SubagentReply {
        _ = self;
        const text = std.fmt.allocPrint(
            allocator,
            "{s} {s} ({s}). Message it with task_message while it runs.",
            .{ verb, task.id, task.description },
        ) catch return replyErr(allocator, "out of memory", .{});
        const id_copy = allocator.dupe(u8, task.id) catch "";
        return replyOk(allocator, &.{
            .{ .key = "text", .value = .{ .string = text } },
            .{ .key = "output", .value = .{ .string = text } },
            .{ .key = "annotation", .value = .{ .string = "background" } },
            .{ .key = "is-error", .value = .{ .bool = false } },
            .{ .key = "task-id", .value = .{ .string = id_copy } },
            .{ .key = "background", .value = .{ .bool = true } },
            .{ .key = "resumable", .value = .{ .bool = false } },
        });
    }

    pub fn handleMessage(self: *TaskManager, allocator: std.mem.Allocator, request_json: []const u8) tool.SubagentReply {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, request_json, .{}) catch |err| {
            return replyErr(allocator, "invalid subagent message request: {s}", .{@errorName(err)});
        };
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return replyErr(allocator, "invalid subagent message request: expected an object", .{}),
        };
        const id = fieldString(root, "id") orelse return replyErr(allocator, "invalid arguments for task_message: 'id' is required", .{});
        const message = fieldString(root, "message") orelse return replyErr(allocator, "invalid arguments for task_message: 'message' is required", .{});
        const interrupt = fieldBool(root, "interrupt") orelse false;
        if (std.mem.trim(u8, id, " \t\r\n").len == 0) return replyErr(allocator, "invalid arguments for task_message: 'id' must be a non-empty task id", .{});
        if (std.mem.trim(u8, message, " \t\r\n").len == 0) return replyErr(allocator, "invalid arguments for task_message: 'message' must be a non-empty string", .{});
        const id_trim = std.mem.trim(u8, id, " \t\r\n");
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const task = self.findLiveLocked(id_trim) orelse return replyErr(allocator, "unknown task '{s}'", .{id_trim});
        if (task.completed) return replyErr(allocator, "task '{s}' is not running", .{id_trim});
        task.control.pushMessage(message, interrupt) catch |err| switch (err) {
            error.TurnClosed => return replyErr(allocator, "task '{s}' is finishing and no longer accepts messages", .{id_trim}),
            else => return replyErr(allocator, "out of memory", .{}),
        };
        return replyOk(allocator, &.{
            .{ .key = "ok", .value = .{ .bool = true } },
            .{ .key = "interrupted", .value = .{ .bool = interrupt } },
        });
    }

    pub fn sendMessage(self: *TaskManager, allocator: std.mem.Allocator, id: []const u8, message: []const u8, interrupt: bool) tool.SubagentReply {
        const id_trim = std.mem.trim(u8, id, " \t\r\n");
        if (id_trim.len == 0) return replyErr(allocator, "task_message: 'id' must be a non-empty task id", .{});
        if (std.mem.trim(u8, message, " \t\r\n").len == 0) return replyErr(allocator, "task_message: 'message' must be a non-empty string", .{});
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const task = self.findLiveLocked(id_trim) orelse return replyErr(allocator, "unknown task '{s}'", .{id_trim});
        if (task.completed) return replyErr(allocator, "task '{s}' is not running", .{id_trim});
        task.control.pushMessage(message, interrupt) catch |err| switch (err) {
            error.TurnClosed => return replyErr(allocator, "task '{s}' is finishing and no longer accepts messages", .{id_trim}),
            else => return replyErr(allocator, "out of memory", .{}),
        };
        return replyOk(allocator, &.{
            .{ .key = "ok", .value = .{ .bool = true } },
            .{ .key = "interrupted", .value = .{ .bool = interrupt } },
        });
    }

    pub fn detachLastMovable(self: *TaskManager) ?[]const u8 {
        if (!self.rt.subagents.allow_background) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var i = self.tasks.items.len;
        while (i > 0) {
            i -= 1;
            const task = self.tasks.items[i];
            if (!task.completed and !task.background and task.status == .running) {
                task.background = true;
                task.detached = true;
                self.cond.broadcast(self.io);
                return task.id;
            }
        }
        return null;
    }

    pub fn handleStop(self: *TaskManager, allocator: std.mem.Allocator, raw_id: []const u8) tool.SubagentReply {
        const id = std.mem.trim(u8, raw_id, " \t\r\n");
        if (id.len == 0) return replyErr(allocator, "task_stop: task id is required", .{});
        self.mutex.lockUncancelable(self.io);
        const task = self.findLiveLocked(id) orelse {
            self.mutex.unlock(self.io);
            return replyErr(allocator, "unknown task '{s}'", .{id});
        };
        if (task.completed) {
            self.mutex.unlock(self.io);
            const text = std.fmt.allocPrint(allocator, "Task {s} is not running.", .{id}) catch return replyErr(allocator, "out of memory", .{});
            return replyOk(allocator, &.{
                .{ .key = "text", .value = .{ .string = text } },
                .{ .key = "output", .value = .{ .string = text } },
                .{ .key = "annotation", .value = .{ .string = "" } },
            });
        }
        task.readers += 1;
        task.stop_requested = true;
        task.control.cancel();
        if (self.sink.cancel_ask) |f| f(self.sink.ctx, task.id);
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        // Wait briefly for completion so immediate stop states are observable.
        self.mutex.lockUncancelable(self.io);
        var done = false;
        var waits: usize = 0;
        while (!task.completed and waits < 20) : (waits += 1) {
            const timeout: std.Io.Timeout = .{ .duration = .{
                .raw = .fromNanoseconds(10_000_000),
                .clock = .awake,
            } };
            self.cond.waitTimeout(self.io, &self.mutex, timeout) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => break,
            };
        }
        done = task.completed;
        task.readers -= 1;
        self.mutex.unlock(self.io);
        const text = std.fmt.allocPrint(allocator, "Stop requested for {s}.{s}", .{ id, if (done) "" else " Still running." }) catch return replyErr(allocator, "out of memory", .{});
        return replyOk(allocator, &.{
            .{ .key = "text", .value = .{ .string = text } },
            .{ .key = "output", .value = .{ .string = text } },
            .{ .key = "annotation", .value = .{ .string = "" } },
        });
    }

    fn findLiveLocked(self: *TaskManager, id: []const u8) ?*Task {
        var i = self.tasks.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.tasks.items[i].id, id)) return self.tasks.items[i];
        }
        return null;
    }

    /// Move an active foreground task to the background. Returns true when the
    /// task was movable and moved.
    pub fn detachTask(self: *TaskManager, id: []const u8) bool {
        if (!self.rt.subagents.allow_background) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const task = self.findLiveLocked(id) orelse return false;
        if (task.completed or task.background or task.status != .running) return false;
        task.background = true;
        task.detached = true;
        self.cond.broadcast(self.io);
        return true;
    }

    pub fn cancelTask(self: *TaskManager, id: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        const task = self.findLiveLocked(id) orelse {
            self.mutex.unlock(self.io);
            return false;
        };
        if (task.completed) {
            self.mutex.unlock(self.io);
            return false;
        }
        task.stop_requested = true;
        task.control.cancel();
        if (self.sink.cancel_ask) |f| f(self.sink.ctx, task.id);
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        return true;
    }

    /// Delete a finished live task or a saved checkpoint (Ctrl+D in TUI).
    pub fn deleteTask(self: *TaskManager, id: []const u8) bool {
        var old: ?*Task = null;
        self.mutex.lockUncancelable(self.io);
        var i: usize = self.tasks.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.tasks.items[i].id, id)) {
                if (!self.tasks.items[i].completed or self.tasks.items[i].foreground_waiters > 0 or self.tasks.items[i].readers > 0) {
                    self.mutex.unlock(self.io);
                    return false;
                }
                old = self.tasks.orderedRemove(i);
                break;
            }
        }
        if (old) |task| self.releaseClaimLocked(task.id);
        self.mutex.unlock(self.io);
        var changed = false;
        if (old) |task| {
            if (task.checkpoint_path) |p| {
                unregisterActiveCheckpoint(self.io, p);
                checkpoint.delete(self.io, p);
            }
            self.destroyTask(task);
            changed = true;
        }
        const allocator = self.allocator;
        const path = checkpoint.recordPath(allocator, self.rt.state_dir, self.chat_id, id) catch return changed;
        defer allocator.free(path);
        if (checkpoint.fileMtimeSeconds(self.io, path) != null) {
            checkpoint.delete(self.io, path);
            changed = true;
        }
        return changed;
    }

    pub fn listInfos(self: *TaskManager, allocator: std.mem.Allocator) ![]TaskInfo {
        var out: std.ArrayList(TaskInfo) = .empty;
        errdefer {
            for (out.items) |info| freeTaskInfo(allocator, info);
            out.deinit(allocator);
        }
        var live_ids = std.StringHashMap(void).init(self.allocator);
        defer {
            var it = live_ids.keyIterator();
            while (it.next()) |k| self.allocator.free(k.*);
            live_ids.deinit();
        }
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (self.tasks.items) |task| {
                const info = try cloneTaskInfo(allocator, .{
                    .id = task.id,
                    .description = task.description,
                    .subagent_type = @tagName(task.kind),
                    .model_spec = task.model_spec,
                    .status = task.status,
                    .background = task.background,
                    .movable = !task.completed and !task.background and task.status == .running,
                    .stats = task.stats,
                    .created_at = task.created_at,
                    .started_at = task.started_at,
                    .finished_at = task.finished_at,
                    .duration_ns = task.duration_ns,
                    .result_text = task.result_text,
                    .is_error = task.is_error,
                    .saved = false,
                    .invocation_id = task.invocation_id,
                });
                out.append(allocator, info) catch |err| {
                    freeTaskInfo(allocator, info);
                    return err;
                };
                const key = self.allocator.dupe(u8, task.id) catch continue;
                live_ids.put(key, {}) catch self.allocator.free(key);
            }
        }

        const dir = checkpoint.taskDir(self.allocator, self.rt.state_dir, self.chat_id) catch return out.toOwnedSlice(allocator);
        defer self.allocator.free(dir);
        var dir_handle = std.Io.Dir.cwd().openDir(self.io, dir, .{ .iterate = true }) catch return out.toOwnedSlice(allocator);
        defer dir_handle.close(self.io);
        var it = dir_handle.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
            const base = entry.name[0 .. entry.name.len - ".json".len];
            if (live_ids.contains(base)) continue;
            const path = std.fs.path.join(self.allocator, &.{ dir, entry.name }) catch continue;
            defer self.allocator.free(path);
            var rec = (checkpoint.load(self.allocator, self.io, path) catch null) orelse continue;
            defer rec.deinit(self.allocator);
            if (!std.mem.eql(u8, rec.owner, OWNER)) continue;
            if (live_ids.contains(rec.task_id)) continue;
            const info = try cloneTaskInfo(allocator, .{
                .id = rec.task_id,
                .description = rec.description,
                .subagent_type = rec.subagent_type,
                .model_spec = rec.model_spec,
                .status = .saved,
                .background = false,
                .movable = false,
                .stats = .{ .turns = rec.turns, .tool_calls = rec.tool_calls, .failed_tool_calls = rec.failed_tool_calls },
                .created_at = rec.created_at,
                .started_at = null,
                .finished_at = rec.updated_at,
                .duration_ns = 0,
                .result_text = null,
                .is_error = false,
                .saved = true,
            });
            out.append(allocator, info) catch |err| {
                freeTaskInfo(allocator, info);
                return err;
            };
            const key = self.allocator.dupe(u8, rec.task_id) catch continue;
            live_ids.put(key, {}) catch self.allocator.free(key);
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn activeCount(self: *TaskManager) u32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: u32 = 0;
        for (self.tasks.items) |task| {
            if (!task.completed) count += 1;
        }
        return count;
    }

    pub fn hasActiveTasks(self: *TaskManager) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.tasks.items) |task| {
            if (!task.completed) return true;
        }
        return false;
    }

    fn decodeSafeFileName(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] == '%' and i + 2 < raw.len) {
                const hi = std.fmt.charToDigit(raw[i + 1], 16) catch {
                    try out.append(allocator, raw[i]);
                    continue;
                };
                const lo = std.fmt.charToDigit(raw[i + 2], 16) catch {
                    try out.append(allocator, raw[i]);
                    continue;
                };
                try out.append(allocator, hi * 16 + lo);
                i += 2;
            } else {
                try out.append(allocator, raw[i]);
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn cleanupExpired(self: *TaskManager) void {
        const keep_days = self.rt.subagents.keep_days;
        if (keep_days < 0) return;
        const tasks_dir = std.fs.path.join(self.allocator, &.{ self.rt.state_dir, "tasks" }) catch return;
        defer self.allocator.free(tasks_dir);
        var root = std.Io.Dir.cwd().openDir(self.io, tasks_dir, .{ .iterate = true }) catch return;
        defer root.close(self.io);
        const now_seconds = self.now();
        const product = @mulWithOverflow(keep_days, @as(i64, 86_400));
        const keep_seconds: i64 = if (product[1] != 0) std.math.maxInt(i64) else product[0];
        const diff = @subWithOverflow(now_seconds, keep_seconds);
        const cutoff: i64 = if (diff[1] != 0) std.math.minInt(i64) else diff[0];
        var chats = root.iterate();
        while (chats.next(self.io) catch null) |chat_entry| {
            if (chat_entry.kind != .directory) continue;
            const chat_dir = std.fs.path.join(self.allocator, &.{ tasks_dir, chat_entry.name }) catch continue;
            defer self.allocator.free(chat_dir);
            var dir_handle = std.Io.Dir.cwd().openDir(self.io, chat_dir, .{ .iterate = true }) catch continue;
            defer dir_handle.close(self.io);
            var it = dir_handle.iterate();
            while (it.next(self.io) catch null) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
                const path = std.fs.path.join(self.allocator, &.{ chat_dir, entry.name }) catch continue;
                defer self.allocator.free(path);
                const mtime = checkpoint.fileMtimeSeconds(self.io, path) orelse continue;
                if (mtime < cutoff) {
                    const base_name = entry.name[0 .. entry.name.len - ".json".len];
                    const task_id = decodeSafeFileName(self.allocator, base_name) catch continue;
                    defer self.allocator.free(task_id);
                    self.mutex.lockUncancelable(self.io);
                    const active = self.isRunningLocked(task_id) or isActiveCheckpoint(self.io, path);
                    self.mutex.unlock(self.io);
                    if (!active) checkpoint.delete(self.io, path);
                }
            }
        }
    }
};

fn taskThreadMain(task: *Task) void {
    const manager = task.manager;
    var slot_acquired = task.slot_held;
    if (slot_acquired) {
        // Foreground slot is acquired before the thread is spawned.
        task.slot_held = true;
    } else {
        if (!manager.acquireSlot(&task.control)) {
            manager.completeTask(task, null, false);
            return;
        }
        slot_acquired = true;
        manager.mutex.lockUncancelable(manager.io);
        if (manager.shutdown_flag or task.control.isCancelled()) {
            manager.releaseSlotLocked();
            manager.mutex.unlock(manager.io);
            manager.completeTask(task, null, false);
            return;
        }
        task.slot_held = true;
        task.status = .running;
        task.started_at = manager.now();
        manager.mutex.unlock(manager.io);
        manager.emitCurrentStatus(task);
    }

    var arena_state = std.heap.ArenaAllocator.init(manager.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var hooks = TaskHooks{ .manager = manager, .task = task };
    const req = subagent.Request{
        .task_id = task.id,
        .owner = OWNER,
        .description = task.description,
        .prompt = task.prompt,
        .kind = task.kind,
        .model_cfg = task.model_cfg,
        .output_schema_json = task.output_schema_json,
        .checkpoint_path = task.checkpoint_path,
        .is_resume = task.is_resume,
        .initial_history = task.initial_history,
        .initial_stats = task.initial_stats,
        .initial_capture_json = task.initial_capture_json,
        .created_at = task.created_at,
        .control = &task.control,
        .hooks = .{ .ctx = &hooks, .on_event = TaskHooks.onEvent, .ask = if (manager.sink.ask != null) TaskHooks.ask else null },
    };
    const ctx = manager.subagentContext();
    var outcome: subagent.Outcome = undefined;
    if (subagent.run(&ctx, arena, req)) |o| {
        outcome = o;
    } else |err| {
        const msg = std.fmt.allocPrint(arena, "subagent failed: {s}", .{@errorName(err)}) catch "subagent failed";
        const line = subagent.statsLine(arena, task.initial_stats) catch "Stats: 0 turns, 0 tool calls, 0 failed tool calls";
        const text = std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ msg, line }) catch msg;
        const ann = subagent.annotationFor(arena, task.initial_stats) catch "";
        outcome = .{
            .text = text,
            .output = text,
            .annotation = ann,
            .is_error = true,
            .stats = task.initial_stats,
            .history = &.{},
        };
    }
    manager.completeTask(task, &outcome, slot_acquired);
}

const TaskHooks = struct {
    manager: *TaskManager,
    task: *Task,

    fn onEvent(raw: ?*anyopaque, ev: agent.Event) bool {
        const self: *TaskHooks = @ptrCast(@alignCast(raw.?));
        if (self.task.control.isCancelled()) return false;
        self.manager.emitEvent(self.task, ev);
        return true;
    }

    fn ask(raw: ?*anyopaque, req: permissions.Prompt) permissions.Answer {
        const self: *TaskHooks = @ptrCast(@alignCast(raw.?));
        if (self.task.control.isCancelled()) return .deny;
        const ask_fn = self.manager.sink.ask orelse return .deny; // unattended => caller denies
        // If there is no ask function, subagent passes no asker; this is a fallback.
        return ask_fn(self.manager.sink.ctx, self.task.id, self.task.description, req, &self.task.control);
    }
};

fn completeTaskImpl(manager: *TaskManager, task: *Task, outcome: ?*const subagent.Outcome, slot_acquired: bool) void {
    manager.mutex.lockUncancelable(manager.io);
    const now = manager.now();
    task.finished_at = now;
    const created_or_started = task.started_at orelse task.created_at;
    if (now >= created_or_started) task.duration_ns = @intCast(@as(i64, now - created_or_started) * 1_000_000_000);
    if (outcome) |o| {
        task.stats = o.stats;
        task.is_error = o.is_error;
        task.cancelled = o.cancelled or task.stop_requested;
        task.result_text = manager.allocator.dupe(u8, o.text) catch null;
        task.result_output = manager.allocator.dupe(u8, o.output) catch null;
        task.annotation = manager.allocator.dupe(u8, o.annotation) catch null;
    } else {
        task.cancelled = true;
        task.is_error = true;
        task.result_text = manager.allocator.dupe(u8, "subagent cancelled before start") catch null;
        task.result_output = if (task.result_text) |t| manager.allocator.dupe(u8, t) catch null else null;
        task.annotation = manager.allocator.dupe(u8, "0 turns · 0 tool calls") catch null;
    }
    if (task.cancelled and task.result_text != null) {
        // Keep is_error true for interrupted tasks per spec.
        task.is_error = true;
    }
    task.status = if (task.cancelled) .cancelled else if (task.is_error) .@"error" else .done;
    if (task.checkpoint_path) |path| {
        const save_failed = if (outcome) |o| o.checkpoint_failed else false;
        if ((!task.is_error and !task.cancelled and !save_failed) or task.stop_requested) {
            checkpoint.delete(manager.io, path);
        }
    }
    const update = StatusUpdate{
        .id = task.id,
        .description = task.description,
        .subagent_type = @tagName(task.kind),
        .model_spec = task.model_spec,
        .status = task.status,
        .background = task.background,
        .started_at = task.started_at,
        .finished_at = task.finished_at,
        .duration_ns = task.duration_ns,
        .stats = task.stats,
        .is_error = task.is_error,
        .invocation_id = task.invocation_id,
    };
    const background = task.background;
    const completion = Completion{
        .id = task.id,
        .description = task.description,
        .kind = task.kind,
        .model_spec = task.model_spec,
        .status = task.status,
        .background = background,
        .user_stopped = task.stop_requested,
        .is_error = task.is_error,
        .text = task.result_text orelse "",
        .output = task.result_output orelse (task.result_text orelse ""),
        .annotation = task.annotation orelse "",
        .stats = task.stats,
    };
    manager.mutex.unlock(manager.io);
    manager.emitStatus(update);
    if (background) {
        if (manager.sink.on_result) |f| f(manager.sink.ctx, completion);
    }
    manager.mutex.lockUncancelable(manager.io);
    task.completed = true;
    if (task.checkpoint_path) |path| unregisterActiveCheckpoint(manager.io, path);
    if (slot_acquired and task.slot_held) {
        task.slot_held = false;
        manager.releaseSlotLocked();
    }
    if (task.is_resume) manager.releaseClaimLocked(task.id);
    manager.cond.broadcast(manager.io);
    manager.mutex.unlock(manager.io);
}

fn statusRank(status: TaskStatus) u8 {
    return switch (status) {
        .running => 0,
        .queued => 1,
        .saved => 2,
        .done => 3,
        .@"error" => 4,
        .cancelled => 5,
    };
}

/// Order tasks with active (running/queued) rows first, then newer first.
pub fn infoLessThan(_: void, a: TaskInfo, b: TaskInfo) bool {
    const ra = statusRank(a.status);
    const rb = statusRank(b.status);
    if (ra != rb) return ra < rb;
    return a.created_at > b.created_at;
}

pub fn formatList(self: *TaskManager, allocator: std.mem.Allocator) ![]u8 {
    const infos = try self.listInfos(allocator);
    defer freeInfos(allocator, infos);
    std.mem.sort(TaskInfo, infos, {}, infoLessThan);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (infos.len == 0) {
        try out.appendSlice(allocator, "No tasks.\n");
        return out.toOwnedSlice(allocator);
    }
    try out.appendSlice(allocator, "Tasks:\n");
    const now = self.now();
    for (infos) |info| {
        const status_text: []const u8 = switch (info.status) {
            .@"error" => "error",
            else => @tagName(info.status),
        };
        const dur_ms: u64 = if (info.status == .running and info.started_at != null and now >= info.started_at.? and info.started_at.? > 0)
            @intCast(@max(now - info.started_at.?, 0) * 1000)
        else if (info.duration_ns > 0)
            info.duration_ns / 1_000_000
        else
            0;
        const dur_text = if (dur_ms >= 60_000)
            try std.fmt.allocPrint(allocator, "{d}m{d}s", .{ dur_ms / 60_000, (dur_ms % 60_000) / 1000 })
        else
            try std.fmt.allocPrint(allocator, "{d}.{d}s", .{ dur_ms / 1000, (dur_ms % 1000) / 100 });
        defer allocator.free(dur_text);
        try out.print(allocator, "  {s} {s} {s} · {s} · {s} · {s} · {d} turns, {d} tool calls ({d} failed)\n", .{
            statusIcon(info.status),
            info.id,
            status_text,
            info.description,
            info.subagent_type,
            dur_text,
            info.stats.turns,
            info.stats.tool_calls,
            info.stats.failed_tool_calls,
        });
    }
    return out.toOwnedSlice(allocator);
}

pub fn formatCompletionMessage(allocator: std.mem.Allocator, completion: Completion) ![]u8 {
    const status_word: []const u8 = if (completion.user_stopped)
        "stopped"
    else if (completion.is_error or completion.status == .cancelled)
        "failed"
    else
        "finished";
    return std.fmt.allocPrint(
        allocator,
        "Background task {s} ({s}) {s}:\n{s}",
        .{ completion.id, completion.description, status_word, completion.text },
    );
}

const EmptyEnv = struct {
    fn get(_: ?*anyopaque, _: []const u8) ?[]const u8 {
        return null;
    }
};

const EmptyFs = struct {
    fn exists(_: ?*anyopaque, _: []const u8) bool {
        return false;
    }
    fn readText(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8) test_support.ReadResult {
        return .missing;
    }
    fn listDir(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8) test_support.ListResult {
        return .missing;
    }
    fn isSymlink(_: ?*anyopaque, _: []const u8) bool {
        return false;
    }
};

const EmptyClock = struct {
    fn now(_: ?*anyopaque) i64 {
        return 0;
    }
};

pub fn fallbackRuntime(cfg: config.ResolvedConfig, state_dir: []const u8, perm_manager: *permissions.Manager) Runtime {
    const env = test_support.Env{ .ctx = null, .get_fn = EmptyEnv.get };
    const fs = test_support.Fs{
        .ctx = null,
        .exists_fn = EmptyFs.exists,
        .read_text_fn = EmptyFs.readText,
        .list_dir_fn = EmptyFs.listDir,
        .is_symlink_fn = EmptyFs.isSymlink,
    };
    const clock = test_support.Clock{ .ctx = null, .now_seconds_fn = EmptyClock.now };
    return .{
        .parent_cfg = cfg,
        .subagents = cfg.subagents,
        .providers = cfg.providers,
        .env = env,
        .fs = fs,
        .clock = clock,
        .cwd = ".",
        .config_dir = null,
        .state_dir = state_dir,
        .skills = null,
        .permissions = perm_manager,
    };
}

fn replyErr(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) tool.SubagentReply {
    return .{ .err = std.fmt.allocPrint(allocator, fmt, args) catch "out of memory" };
}

const JsonField = struct { key: []const u8, value: std.json.Value };

fn replyOk(allocator: std.mem.Allocator, fields: []const JsonField) tool.SubagentReply {
    var obj: std.json.ObjectMap = .empty;
    for (fields) |f| {
        obj.put(allocator, f.key, f.value) catch return replyErr(allocator, "out of memory", .{});
    }
    const text = std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = obj }, .{}) catch return replyErr(allocator, "out of memory", .{});
    return .{ .ok = text };
}

fn fieldString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        .null => null,
        else => null,
    };
}

fn fieldBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

test "task message on a finishing task returns a clear TurnClosed error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-closed", sink_state.sink());
    defer manager.deinit();

    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"sleep 0.2\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ tool_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    var reply = try okReplyJson(a, manager.handleRun(a,
        \\{"description":"closed job","prompt":"run","background":true}
    ));
    defer reply.deinit();
    const id = try a.dupe(u8, reply.value.object.get("task-id").?.string);

    var closed = false;
    var tries: usize = 0;
    while (tries < 500 and !closed) : (tries += 1) {
        manager.mutex.lockUncancelable(manager.io);
        if (manager.findLiveLocked(id)) |task| {
            if (!task.completed) {
                task.control.close();
                closed = true;
            }
        }
        manager.mutex.unlock(manager.io);
        if (!closed) std.Io.sleep(manager.io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(closed);
    const err_text = try errReplyText(a, manager.sendMessage(a, id, "steer", false));
    try expectContains(err_text, "no longer accepts messages");
    _ = manager.handleStop(a, id);
}

test "tasks module compiles all declarations" {
    std.testing.refAllDecls(@This());
}

const TestSinkState = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    completions: std.ArrayList(CompletionRecord) = .empty,
    statuses: std.ArrayList(StatusUpdate) = .empty,
    events_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    const CompletionRecord = struct {
        id: []const u8,
        description: []const u8,
        status: TaskStatus,
        background: bool,
        user_stopped: bool,
        is_error: bool,
        text: []const u8,
        stats: subagent.Stats,
    };

    fn init(allocator: std.mem.Allocator, io: std.Io) TestSinkState {
        return .{ .allocator = allocator, .io = io };
    }

    fn deinit(self: *TestSinkState) void {
        for (self.completions.items) |c| {
            self.allocator.free(c.id);
            self.allocator.free(c.description);
            self.allocator.free(c.text);
        }
        for (self.statuses.items) |u| {
            if (u.invocation_id.len > 0) self.allocator.free(u.invocation_id);
        }
        self.completions.deinit(self.allocator);
        self.statuses.deinit(self.allocator);
    }

    fn sink(self: *TestSinkState) Sink {
        return .{
            .ctx = @ptrCast(self),
            .on_result = onResult,
            .on_status = onStatus,
            .on_event = onEvent,
        };
    }

    fn onEvent(ctx: ?*anyopaque, id: []const u8, ev: agent.Event) void {
        _ = id;
        _ = ev;
        const self: *TestSinkState = @ptrCast(@alignCast(ctx.?));
        _ = self.events_count.fetchAdd(1, .monotonic);
    }

    fn onStatus(ctx: ?*anyopaque, update: StatusUpdate) void {
        const self: *TestSinkState = @ptrCast(@alignCast(ctx.?));
        var copy = update;
        copy.invocation_id = self.allocator.dupe(u8, update.invocation_id) catch "";
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.statuses.append(self.allocator, copy) catch {
            if (copy.invocation_id.len > 0) self.allocator.free(copy.invocation_id);
        };
    }

    fn onResult(ctx: ?*anyopaque, completion: Completion) void {
        const self: *TestSinkState = @ptrCast(@alignCast(ctx.?));
        const rec = CompletionRecord{
            .id = self.allocator.dupe(u8, completion.id) catch return,
            .description = self.allocator.dupe(u8, completion.description) catch return,
            .status = completion.status,
            .background = completion.background,
            .user_stopped = completion.user_stopped,
            .is_error = completion.is_error,
            .text = self.allocator.dupe(u8, completion.text) catch return,
            .stats = completion.stats,
        };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.completions.append(self.allocator, rec) catch {};
    }

    fn waitCompletion(self: *TestSinkState, timeout_ms: u64) ?CompletionRecord {
        var waited: u64 = 0;
        while (waited < timeout_ms) : (waited += 5) {
            self.mutex.lockUncancelable(self.io);
            const found: ?CompletionRecord = if (self.completions.items.len > 0) self.completions.items[0] else null;
            self.mutex.unlock(self.io);
            if (found) |rec| return rec;
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
        }
        return null;
    }
};

fn testTasksRuntime(a: std.mem.Allocator, base: []const u8, subagents: config.SubagentConfig) !Runtime {
    const providers = switch (config.parse_providers(a,
        \\[p]
        \\protocol = "openai"
        \\base_url = "https://stub.test/v1"
        \\api_key = "sk-test"
        \\default_model = "p/m"
        \\
        \\[[p.models]]
        \\id = "m"
        \\tier = "medium"
        \\
        \\[[p.models]]
        \\id = "small"
        \\tier = "weak"
        \\
        \\[[p.models]]
        \\id = "big"
        \\tier = "strong"
        \\
    )) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    const parent_cfg = config.ResolvedConfig{
        .slug = "p",
        .model_id = "m",
        .model_spec = "p/m",
        .protocol = "openai",
        .base_url = "https://stub.test/v1",
        .api_key = "sk-test",
        .api_key_source = "providers.toml",
        .headers = &.{},
        .context_window = 131_072,
        .max_steps = null,
        .max_retries = 0,
        .subagents = subagents,
        .providers = providers,
    };
    var memfs = try a.create(test_support.MemFs);
    memfs.* = test_support.MemFs.init(a);
    var env_map = try a.create(test_support.EnvMap);
    env_map.* = test_support.EnvMap.init(a);
    const clock = try a.create(test_support.FakeClock);
    clock.* = test_support.FakeClock.init(1000);
    const manager = try a.create(permissions.Manager);
    manager.* = try permissions.Manager.init(a, std.testing.io, .{ .default = .allow }, "/", null, false);
    return .{
        .parent_cfg = parent_cfg,
        .subagents = subagents,
        .providers = providers,
        .env = env_map.env(),
        .fs = memfs.fs(),
        .clock = clock.clock(),
        .cwd = "/",
        .config_dir = null,
        .state_dir = base,
        .skills = null,
        .permissions = manager,
    };
}

fn okReplyJson(a: std.mem.Allocator, reply: tool.SubagentReply) !std.json.Parsed(std.json.Value) {
    const json = switch (reply) {
        .ok => |v| v,
        .err => |e| {
            std.debug.print("unexpected subagent error: {s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
    defer a.free(json);
    return try std.json.parseFromSlice(std.json.Value, a, json, .{});
}

fn errReplyText(a: std.mem.Allocator, reply: tool.SubagentReply) ![]const u8 {
    _ = a;
    return switch (reply) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| e,
    };
}

fn waitForResumeClaim(manager: *TaskManager, id: []const u8, timeout_ms: u64) bool {
    var waited: u64 = 0;
    while (waited < timeout_ms) : (waited += 5) {
        manager.mutex.lockUncancelable(manager.io);
        const pending = manager.resume_claims.contains(id);
        manager.mutex.unlock(manager.io);
        if (pending) return true;
        std.Io.sleep(manager.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    return false;
}

fn waitForTaskStatus(manager: *TaskManager, id: []const u8, want: TaskStatus, timeout_ms: u64) bool {
    var waited: u64 = 0;
    while (waited < timeout_ms) : (waited += 5) {
        const infos = manager.listInfos(manager.allocator) catch return false;
        defer freeInfos(manager.allocator, infos);
        for (infos) |info| {
            if (std.mem.eql(u8, info.id, id) and info.status == want) return true;
        }
        std.Io.sleep(manager.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    return false;
}

test "task manager background task returns receipt and delivers completion" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-1", sink_state.sink());
    defer manager.deinit();

    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"bg done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var reply = try okReplyJson(a, manager.handleRun(a,
        \\{"description":"background job","prompt":"do background work","background":true}
    ));
    defer reply.deinit();
    try std.testing.expect(reply.value.object.get("is-error").?.bool == false);
    try std.testing.expect(reply.value.object.get("background").?.bool == true);
    const id = reply.value.object.get("task-id").?.string;
    try std.testing.expect(std.mem.startsWith(u8, id, "t-"));
    try expectContains(reply.value.object.get("text").?.string, "Started background task");

    const comp = sink_state.waitCompletion(2000) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(id, comp.id);
    try std.testing.expect(comp.background);
    try std.testing.expect(!comp.is_error);
    try std.testing.expectEqual(TaskStatus.done, comp.status);
    try expectContains(comp.text, "bg done");
    try expectContains(comp.text, "Stats: 1 turns, 0 tool calls, 0 failed tool calls");
    // Successful tasks delete their checkpoint.
    const ckpt = try checkpoint.recordPath(a, base, "chat-1", id);
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, ckpt) == null);
}

test "task manager bridge forwards call id to status updates and task info" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-call-id", sink_state.sink());
    defer manager.deinit();
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"linked done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    const bridge = manager.bridge();
    const run_fn = bridge.run_fn orelse return error.TestUnexpectedResult;
    var reply = try okReplyJson(a, run_fn(bridge.ctx, a, "{\"description\":\"linked\",\"prompt\":\"work\",\"background\":true}", "call-42"));
    defer reply.deinit();
    try std.testing.expect(!reply.value.object.get("is-error").?.bool);
    const id = try a.dupe(u8, reply.value.object.get("task-id").?.string);
    try std.testing.expect(waitForTaskStatus(manager, id, .done, 2000));

    var saw_status = false;
    sink_state.mutex.lockUncancelable(std.testing.io);
    for (sink_state.statuses.items) |update| {
        if (std.mem.eql(u8, update.invocation_id, "call-42")) saw_status = true;
    }
    sink_state.mutex.unlock(std.testing.io);
    try std.testing.expect(saw_status);

    const infos = try manager.listInfos(a);
    defer freeInfos(a, infos);
    var found_info = false;
    for (infos) |info| {
        if (std.mem.eql(u8, info.id, id)) {
            found_info = true;
            try std.testing.expectEqualStrings("call-42", info.invocation_id);
            try std.testing.expectEqualStrings("linked", info.description);
        }
    }
    try std.testing.expect(found_info);

    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"direct done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var direct = try okReplyJson(a, manager.handleRun(a, "{\"description\":\"direct\",\"prompt\":\"work\",\"background\":true}"));
    defer direct.deinit();
    const direct_id = try a.dupe(u8, direct.value.object.get("task-id").?.string);
    try std.testing.expect(waitForTaskStatus(manager, direct_id, .done, 2000));
    const direct_infos = try manager.listInfos(a);
    defer freeInfos(a, direct_infos);
    var found_direct = false;
    for (direct_infos) |info| {
        if (std.mem.eql(u8, info.id, direct_id)) {
            found_direct = true;
            try std.testing.expectEqual(@as(usize, 0), info.invocation_id.len);
        }
    }
    try std.testing.expect(found_direct);
}

test "task manager foreground task returns result directly" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-2", sink_state.sink());
    defer manager.deinit();
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"fg answer"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var reply = try okReplyJson(a, manager.handleRun(a,
        \\{"description":"foreground job","prompt":"do foreground work"}
    ));
    defer reply.deinit();
    try std.testing.expect(reply.value.object.get("background").?.bool == false);
    try std.testing.expect(reply.value.object.get("is-error").?.bool == false);
    try expectContains(reply.value.object.get("text").?.string, "fg answer");
    try expectContains(reply.value.object.get("text").?.string, "Stats: 1 turns");
    // Foreground results are not delivered through the background sink.
    try std.testing.expect(sink_state.completions.items.len == 0);
}

test "task manager detach moves foreground task to background and delivers result" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-3", sink_state.sink());
    defer manager.deinit();
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"sleep 0.25\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"late result"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ tool_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);

    const RunCtx = struct {
        manager: *TaskManager,
        allocator: std.mem.Allocator,
        result: ?tool.SubagentReply = null,
        fn run(self: *@This()) void {
            self.result = self.manager.handleRun(self.allocator,
                \\{"description":"detach me","prompt":"run sleep"}
            );
        }
    };
    var run_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer run_arena_state.deinit();
    var run_ctx = RunCtx{ .manager = manager, .allocator = run_arena_state.allocator() };
    const thread = try std.Thread.spawn(.{}, RunCtx.run, .{&run_ctx});

    // Wait until the foreground task is running and visible to the UI.
    var id_buf: [64]u8 = undefined;
    var id_len: usize = 0;
    var waited: u64 = 0;
    while (waited < 1000) : (waited += 5) {
        const infos = manager.listInfos(a) catch &.{};
        defer freeInfos(a, infos);
        for (infos) |info| {
            if (info.status == .running and info.movable) {
                @memcpy(id_buf[0..info.id.len], info.id);
                id_len = info.id.len;
                break;
            }
        }
        if (id_len > 0) break;
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(id_len > 0);
    const id = id_buf[0..id_len];
    try std.testing.expect(manager.detachTask(id));
    thread.join();
    var reply = try okReplyJson(run_arena_state.allocator(), run_ctx.result.?);
    defer reply.deinit();
    try std.testing.expect(reply.value.object.get("background").?.bool == true);
    try expectContains(reply.value.object.get("text").?.string, "Moved task to background");

    const comp = sink_state.waitCompletion(2000) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(id, comp.id);
    try std.testing.expect(comp.background);
    try expectContains(comp.text, "late result");
}

test "task manager detach respects allow_background" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{ .allow_background = false });
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-no-detach", sink_state.sink());
    defer manager.deinit();
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"sleep 5\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    const RunCtx = struct {
        manager: *TaskManager,
        allocator: std.mem.Allocator,
        fn run(self: *@This()) void {
            _ = self.manager.handleRun(self.allocator,
                \\{"description":"keep foreground","prompt":"work"}
            );
        }
    };
    var run_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer run_arena_state.deinit();
    var run_ctx = RunCtx{ .manager = manager, .allocator = run_arena_state.allocator() };
    const thread = try std.Thread.spawn(.{}, RunCtx.run, .{&run_ctx});
    var id_buf: [64]u8 = undefined;
    var id_len: usize = 0;
    var waited: u64 = 0;
    while (waited < 1000) : (waited += 5) {
        const infos = manager.listInfos(a) catch &.{};
        defer freeInfos(a, infos);
        for (infos) |info| {
            if (info.status == .running and info.movable) {
                @memcpy(id_buf[0..info.id.len], info.id);
                id_len = info.id.len;
                break;
            }
        }
        if (id_len > 0) break;
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(id_len > 0);
    const id = id_buf[0..id_len];
    try std.testing.expect(!manager.detachTask(id));
    try std.testing.expect(manager.detachLastMovable() == null);
    try std.testing.expect(manager.cancelTask(id));
    thread.join();
}

test "task manager max_concurrent queues background tasks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{ .max_concurrent = 1 });
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-4", sink_state.sink());
    defer manager.deinit();
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"sleep 0.2\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"queued done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ tool_body, final_body, tool_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    var r1 = try okReplyJson(a, manager.handleRun(a,
        \\{"description":"one","prompt":"run one","background":true}
    ));
    defer r1.deinit();
    var r2 = try okReplyJson(a, manager.handleRun(a,
        \\{"description":"two","prompt":"run two","background":true}
    ));
    defer r2.deinit();
    const id1 = try a.dupe(u8, r1.value.object.get("task-id").?.string);
    const id2 = try a.dupe(u8, r2.value.object.get("task-id").?.string);
    try std.testing.expect(waitForTaskStatus(manager, id1, .running, 1000));
    var saw_queued = false;
    var waited: u64 = 0;
    while (waited < 1000) : (waited += 10) {
        const infos = manager.listInfos(a) catch &.{};
        defer freeInfos(a, infos);
        var running: usize = 0;
        for (infos) |info| {
            if (info.status == .running) running += 1;
            if (std.mem.eql(u8, info.id, id2) and info.status == .queued) saw_queued = true;
        }
        try std.testing.expect(running <= 1);
        if (saw_queued) break;
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(saw_queued);
    // Wait for both completions.
    var got: usize = 0;
    waited = 0;
    while (waited < 3000 and got < 2) : (waited += 10) {
        sink_state.mutex.lockUncancelable(std.testing.io);
        got = sink_state.completions.items.len;
        sink_state.mutex.unlock(std.testing.io);
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 2), got);
}

test "task manager message queues steering and stop cancels quickly" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-5", sink_state.sink());
    defer manager.deinit();
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"sleep 5\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"reported"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ tool_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    var receipt = try okReplyJson(a, manager.handleRun(a,
        \\{"description":"steer me","prompt":"run a long command","background":true}
    ));
    defer receipt.deinit();
    const id = try a.dupe(u8, receipt.value.object.get("task-id").?.string);
    try std.testing.expect(waitForTaskStatus(manager, id, .running, 1000));
    // Wait until the tool call was issued (first provider request).
    var waited: u64 = 0;
    while (waited < 1000 and http_client.stubRequestCount() < 1) : (waited += 5) {
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    const msg_json = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"message\":\"stop now\",\"interrupt\":true}}", .{id});
    var msg_reply = try okReplyJson(a, manager.handleMessage(a, msg_json));
    defer msg_reply.deinit();
    try std.testing.expect(msg_reply.value.object.get("interrupted").?.bool == true);
    const comp = sink_state.waitCompletion(3000) orelse return error.TestUnexpectedResult;
    // Interrupting with steering continues the task with the injected message.
    try std.testing.expect(!comp.is_error);
    try expectContains(comp.text, "reported");
    const reqs = http_client.stubRequests();
    try std.testing.expect(reqs.len >= 2);
    try expectContains(reqs[reqs.len - 1].body, "stop now");

    // Stop test with a fresh task sleeping.
    http_client.stubReset(0);
    const bodies2 = [_][]const u8{ tool_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies2);
    var receipt2 = try okReplyJson(a, manager.handleRun(a,
        \\{"description":"stop me","prompt":"run another long command","background":true}
    ));
    defer receipt2.deinit();
    const id2 = try a.dupe(u8, receipt2.value.object.get("task-id").?.string);
    try std.testing.expect(waitForTaskStatus(manager, id2, .running, 1000));
    var stopped = try okReplyJson(a, manager.handleStop(a, id2));
    defer stopped.deinit();
    try expectContains(stopped.value.object.get("text").?.string, "Stop requested for");
    var done_waited: u64 = 0;
    while (done_waited < 3000) : (done_waited += 5) {
        const infos = manager.listInfos(a) catch &.{};
        defer freeInfos(a, infos);
        var finished = false;
        for (infos) |info| {
            if (std.mem.eql(u8, info.id, id2) and info.status != .running and info.status != .queued) finished = true;
        }
        if (finished) break;
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(done_waited < 3000);
    // Unknown task errors.
    const err_text = try errReplyText(a, manager.handleStop(a, "t-does-not-exist"));
    try expectContains(err_text, "unknown task");
}

test "task manager checkpoints survive failure resume succeeds and delete cleans up" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-6", sink_state.sink());
    defer manager.deinit();

    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"plain"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    const schema_json = "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"integer\"}},\"required\":[\"value\"]}";
    const run_json = try std.fmt.allocPrint(a,
        \\{{"description":"structured fail","prompt":"produce structured","output_schema":{s}}}
    , .{schema_json});
    var fail_reply = try okReplyJson(a, manager.handleRun(a, run_json));
    defer fail_reply.deinit();
    try std.testing.expect(fail_reply.value.object.get("is-error").?.bool == true);
    const id = try a.dupe(u8, fail_reply.value.object.get("task-id").?.string);
    const ckpt = try checkpoint.recordPath(a, base, "chat-6", id);
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, ckpt) != null);

    // Resume the failed structured task: first call structured_output, then final.
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"structured_output","arguments":"{\"value\":7}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ tool_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    const resume_json = try std.fmt.allocPrint(a, "{{\"resume\":\"{s}\",\"prompt\":\"finish it\"}}", .{id});
    var ok_reply = try okReplyJson(a, manager.handleRun(a, resume_json));
    defer ok_reply.deinit();
    try std.testing.expect(ok_reply.value.object.get("is-error").?.bool == false);
    try expectContains(ok_reply.value.object.get("text").?.string, "{\"value\":7}");
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, ckpt) == null);

    // A missing checkpoint is an unknown task error.
    const missing = try errReplyText(a, manager.handleRun(a, "{\"resume\":\"t-missing\"}"));
    try expectContains(missing, "unknown task");

    // Saved tasks appear in listings and delete removes them.
    const record = checkpoint.Record{
        .task_id = "t-saved",
        .owner = OWNER,
        .description = "saved task",
        .prompt = "old",
        .subagent_type = "research",
        .model_spec = "p/m",
        .created_at = 100,
        .updated_at = 200,
        .history = &.{},
    };
    const saved_path = try checkpoint.recordPath(a, base, "chat-6", "t-saved");
    try checkpoint.saveAtomic(a, std.testing.io, saved_path, record);
    const infos = try manager.listInfos(a);
    defer freeInfos(a, infos);
    var found_saved = false;
    for (infos) |info| {
        if (std.mem.eql(u8, info.id, "t-saved")) {
            found_saved = true;
            try std.testing.expectEqual(TaskStatus.saved, info.status);
        }
    }
    try std.testing.expect(found_saved);
    try std.testing.expect(manager.deleteTask("t-saved"));
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, saved_path) == null);
}

test "task manager expired checkpoints are cleaned up but active ones are kept" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{ .keep_days = 7 });
    var clock = test_support.FakeClock.init(1000);
    var rt2 = rt;
    rt2.clock = clock.clock();
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt2, "chat-7", sink_state.sink());
    defer manager.deinit();
    const record = checkpoint.Record{
        .task_id = "t-old",
        .owner = OWNER,
        .description = "old",
        .prompt = "p",
        .subagent_type = "research",
        .model_spec = "p/m",
        .created_at = 100,
        .updated_at = 100,
        .history = &.{},
    };
    const path = try checkpoint.recordPath(a, base, "chat-7", "t-old");
    try checkpoint.saveAtomic(a, std.testing.io, path, record);
    const real_mtime = checkpoint.fileMtimeSeconds(std.testing.io, path).?;
    clock.seconds = real_mtime + 8 * 86_400;
    manager.cleanupExpired();
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, path) == null);

    // keep_days = -1 disables cleanup.
    const record2 = checkpoint.Record{
        .task_id = "t-keep",
        .owner = OWNER,
        .description = "keep",
        .prompt = "p",
        .subagent_type = "research",
        .model_spec = "p/m",
        .created_at = 100,
        .updated_at = 100,
        .history = &.{},
    };
    const path2 = try checkpoint.recordPath(a, base, "chat-7", "t-keep");
    try checkpoint.saveAtomic(a, std.testing.io, path2, record2);
    manager.rt.subagents.keep_days = -1;
    manager.cleanupExpired();
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, path2) != null);

    // An absurd keep_days saturates instead of overflowing the cutoff.
    manager.rt.subagents.keep_days = std.math.maxInt(i64);
    manager.cleanupExpired();
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, path2) != null);
}

test "task manager shutdown preserves checkpoints and is not a user stop" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-shutdown", sink_state.sink());
    defer manager.deinit();

    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const sleep_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c2","function":{"name":"bash","arguments":"{\"command\":\"sleep 5\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ tool_body, sleep_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    var receipt = try okReplyJson(a, manager.handleRun(a,
        \\{"description":"shutdown job","prompt":"work","background":true}
    ));
    defer receipt.deinit();
    const id = try a.dupe(u8, receipt.value.object.get("task-id").?.string);
    const ckpt = try checkpoint.recordPath(a, base, "chat-shutdown", id);
    var waited: u64 = 0;
    while (waited < 2000 and checkpoint.fileMtimeSeconds(std.testing.io, ckpt) == null) : (waited += 5) {
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, ckpt) != null);
    manager.shutdown();
    const comp = sink_state.waitCompletion(2000) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(id, comp.id);
    try std.testing.expect(!comp.user_stopped);
    try std.testing.expect(comp.is_error);
    try std.testing.expectEqual(TaskStatus.cancelled, comp.status);
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, ckpt) != null);
}

test "task manager explicit stop deletes the checkpoint and marks user stop" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-stop", sink_state.sink());
    defer manager.deinit();

    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"printf out\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const sleep_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c2","function":{"name":"bash","arguments":"{\"command\":\"sleep 5\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const final_body =
        \\data: {"choices":[{"delta":{"content":"done"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const bodies = [_][]const u8{ tool_body, sleep_body, final_body };
    http_client.stubOnPostQueue("/v1/chat/completions", 200, &bodies);
    var receipt = try okReplyJson(a, manager.handleRun(a,
        \\{"description":"stop job","prompt":"work","background":true}
    ));
    defer receipt.deinit();
    const id = try a.dupe(u8, receipt.value.object.get("task-id").?.string);
    const ckpt = try checkpoint.recordPath(a, base, "chat-stop", id);
    var waited: u64 = 0;
    while (waited < 2000 and checkpoint.fileMtimeSeconds(std.testing.io, ckpt) == null) : (waited += 5) {
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, ckpt) != null);
    try std.testing.expect(manager.cancelTask(id));
    const comp = sink_state.waitCompletion(2000) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(id, comp.id);
    try std.testing.expect(comp.user_stopped);
    try std.testing.expectEqual(TaskStatus.cancelled, comp.status);
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, ckpt) == null);
}

test "task manager append failure releases the resume claim" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-append-fail", sink_state.sink());
    defer manager.deinit();
    const id = "t-append-fail";
    const ckpt = try checkpoint.recordPath(a, base, "chat-append-fail", id);
    const record = checkpoint.Record{
        .task_id = id,
        .owner = OWNER,
        .description = "saved",
        .prompt = "p",
        .subagent_type = "research",
        .model_spec = "p/m",
        .created_at = 100,
        .updated_at = 200,
        .history = &.{},
    };
    try checkpoint.saveAtomic(a, std.testing.io, ckpt, record);

    const ArmedFail = struct {
        base: std.mem.Allocator,
        armed: bool = false,
        failed: bool = false,
        fail_len: usize,
        fail_align: usize,
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.armed and len == self.fail_len and alignment.toByteUnits() == self.fail_align) {
                self.failed = true;
                return null;
            }
            return self.base.rawAlloc(len, alignment, ra);
        }
        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.base.rawResize(memory, alignment, new_len, ra);
        }
        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.base.rawRemap(memory, alignment, new_len, ra);
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.base.rawFree(memory, alignment, ra);
        }
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }
    };
    const append_capacity = 1 + @max(1, std.atomic.cache_line / @sizeOf(*Task));
    var armed = ArmedFail{
        .base = std.testing.allocator,
        .fail_len = append_capacity * @sizeOf(*Task),
        .fail_align = @alignOf(*Task),
    };
    const resume_json = try std.fmt.allocPrint(a, "{{\"resume\":\"{s}\",\"prompt\":\"continue\"}}", .{id});
    {
        manager.mutex.lockUncancelable(manager.io);
        try std.testing.expect(manager.tasks.items.len == 0);
        manager.mutex.unlock(manager.io);
    }
    manager.allocator = armed.allocator();
    armed.armed = true;
    const fail_text = try errReplyText(a, manager.handleRun(a, resume_json));
    manager.allocator = std.testing.allocator;
    armed.armed = false;
    try std.testing.expect(armed.failed);
    try expectContains(fail_text, "out of memory");
    {
        manager.mutex.lockUncancelable(manager.io);
        try std.testing.expect(!manager.resume_claims.contains(id));
        try std.testing.expect(manager.tasks.items.len == 0);
        manager.mutex.unlock(manager.io);
    }
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, ckpt) != null);

    // A retry proceeds normally now that the claim was released.
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"retried"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var retry = try okReplyJson(a, manager.handleRun(a, resume_json));
    defer retry.deinit();
    try std.testing.expect(retry.value.object.get("is-error").?.bool == false);
    try expectContains(retry.value.object.get("text").?.string, "retried");
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, ckpt) == null);
}

test "task manager stop before start deletes a resumed checkpoint" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{ .max_concurrent = 1 });
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-before-stop", sink_state.sink());
    defer manager.deinit();
    const saved_id = "t-before-stop";
    const ckpt = try checkpoint.recordPath(a, base, "chat-before-stop", saved_id);
    const record = checkpoint.Record{
        .task_id = saved_id,
        .owner = OWNER,
        .description = "saved",
        .prompt = "p",
        .subagent_type = "research",
        .model_spec = "p/m",
        .created_at = 100,
        .updated_at = 200,
        .history = &.{},
    };
    try checkpoint.saveAtomic(a, std.testing.io, ckpt, record);
    {
        manager.mutex.lockUncancelable(manager.io);
        manager.running_count = manager.rt.subagents.max_concurrent;
        manager.mutex.unlock(manager.io);
    }
    const RunCtx = struct {
        manager: *TaskManager,
        allocator: std.mem.Allocator,
        reply: ?tool.SubagentReply = null,
        fn run(self: *@This()) void {
            self.reply = self.manager.handleRun(self.allocator, "{\"resume\":\"t-before-stop\",\"prompt\":\"continue\"}");
        }
    };
    var run_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer run_arena_state.deinit();
    var run_ctx = RunCtx{ .manager = manager, .allocator = run_arena_state.allocator() };
    const thread = try std.Thread.spawn(.{}, RunCtx.run, .{&run_ctx});
    try std.testing.expect(waitForResumeClaim(manager, saved_id, 2000));
    var stop_reply = try okReplyJson(a, manager.handleStop(a, saved_id));
    defer stop_reply.deinit();
    try expectContains(stop_reply.value.object.get("text").?.string, "Stop requested for");
    thread.join();
    const err_text = try errReplyText(run_arena_state.allocator(), run_ctx.reply.?);
    try expectContains(err_text, "cancelled before start");
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, ckpt) == null);
    {
        manager.mutex.lockUncancelable(manager.io);
        manager.running_count = 0;
        manager.mutex.unlock(manager.io);
    }
}

test "task manager shutdown before start preserves a resumed checkpoint" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{ .max_concurrent = 1 });
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-before-shutdown", sink_state.sink());
    defer manager.deinit();
    const saved_id = "t-before-shutdown";
    const ckpt = try checkpoint.recordPath(a, base, "chat-before-shutdown", saved_id);
    const record = checkpoint.Record{
        .task_id = saved_id,
        .owner = OWNER,
        .description = "saved",
        .prompt = "p",
        .subagent_type = "research",
        .model_spec = "p/m",
        .created_at = 100,
        .updated_at = 200,
        .history = &.{},
    };
    try checkpoint.saveAtomic(a, std.testing.io, ckpt, record);
    {
        manager.mutex.lockUncancelable(manager.io);
        manager.running_count = manager.rt.subagents.max_concurrent;
        manager.mutex.unlock(manager.io);
    }
    const RunCtx = struct {
        manager: *TaskManager,
        allocator: std.mem.Allocator,
        reply: ?tool.SubagentReply = null,
        fn run(self: *@This()) void {
            self.reply = self.manager.handleRun(self.allocator, "{\"resume\":\"t-before-shutdown\",\"prompt\":\"continue\"}");
        }
    };
    var run_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer run_arena_state.deinit();
    var run_ctx = RunCtx{ .manager = manager, .allocator = run_arena_state.allocator() };
    const thread = try std.Thread.spawn(.{}, RunCtx.run, .{&run_ctx});
    try std.testing.expect(waitForResumeClaim(manager, saved_id, 2000));
    manager.shutdown();
    thread.join();
    const err_text = try errReplyText(run_arena_state.allocator(), run_ctx.reply.?);
    try expectContains(err_text, "cancelled before start");
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, ckpt) != null);
    {
        manager.mutex.lockUncancelable(manager.io);
        manager.running_count = 0;
        manager.mutex.unlock(manager.io);
    }
}

test "task manager keeps completed tasks alive for foreground waiters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-19", sink_state.sink());
    defer manager.deinit();
    http_client.stubReset(0);
    const plain_body =
        \\data: {"choices":[{"delta":{"content":"first"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, plain_body);
    var reply = try okReplyJson(a, manager.handleRun(a, "{\"description\":\"fg\",\"prompt\":\"work\"}"));
    defer reply.deinit();
    const id = try a.dupe(u8, reply.value.object.get("task-id").?.string);

    // Force an active foreground waiter on the completed task.
    {
        manager.mutex.lockUncancelable(manager.io);
        for (manager.tasks.items) |task| {
            if (std.mem.eql(u8, task.id, id)) task.foreground_waiters = 1;
        }
        manager.mutex.unlock(manager.io);
    }
    try std.testing.expect(!manager.deleteTask(id));
    {
        manager.mutex.lockUncancelable(manager.io);
        for (manager.tasks.items) |task| {
            if (std.mem.eql(u8, task.id, id)) task.foreground_waiters = 0;
        }
        manager.mutex.unlock(manager.io);
    }
    try std.testing.expect(manager.deleteTask(id));

    // Resume replacement is guarded by the same foreground waiter count.
    var reply2 = try okReplyJson(a, manager.handleRun(a, "{\"description\":\"fg2\",\"prompt\":\"work\"}"));
    defer reply2.deinit();
    const id2 = try a.dupe(u8, reply2.value.object.get("task-id").?.string);
    const ckpt = try checkpoint.recordPath(a, base, "chat-19", id2);
    const record = checkpoint.Record{
        .task_id = id2,
        .owner = OWNER,
        .description = "fg2",
        .prompt = "old",
        .subagent_type = "research",
        .model_spec = "p/m",
        .created_at = 100,
        .updated_at = 200,
        .history = &.{},
    };
    try checkpoint.saveAtomic(a, std.testing.io, ckpt, record);
    {
        manager.mutex.lockUncancelable(manager.io);
        for (manager.tasks.items) |task| {
            if (std.mem.eql(u8, task.id, id2)) task.foreground_waiters = 1;
        }
        manager.mutex.unlock(manager.io);
    }
    const resume_json = try std.fmt.allocPrint(a, "{{\"resume\":\"{s}\",\"prompt\":\"finish\"}}", .{id2});
    const guard_err = try errReplyText(a, manager.handleRun(a, resume_json));
    try expectContains(guard_err, "foreground caller");
    {
        manager.mutex.lockUncancelable(manager.io);
        for (manager.tasks.items) |task| {
            if (std.mem.eql(u8, task.id, id2)) task.foreground_waiters = 0;
        }
        manager.mutex.unlock(manager.io);
    }
    const resumed_body =
        \\data: {"choices":[{"delta":{"content":"resumed"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200, resumed_body);
    var resumed = try okReplyJson(a, manager.handleRun(a, resume_json));
    defer resumed.deinit();
    try expectContains(resumed.value.object.get("text").?.string, "resumed");
}

test "task manager keeps completed tasks alive for stop readers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-30", sink_state.sink());
    defer manager.deinit();
    http_client.stubReset(0);
    const plain_body =
        \\data: {"choices":[{"delta":{"content":"first"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, plain_body);
    var reply = try okReplyJson(a, manager.handleRun(a, "{\"description\":\"fg\",\"prompt\":\"work\"}"));
    defer reply.deinit();
    const id = try a.dupe(u8, reply.value.object.get("task-id").?.string);

    {
        manager.mutex.lockUncancelable(manager.io);
        for (manager.tasks.items) |task| {
            if (std.mem.eql(u8, task.id, id)) task.readers = 1;
        }
        manager.mutex.unlock(manager.io);
    }
    try std.testing.expect(!manager.deleteTask(id));
    {
        manager.mutex.lockUncancelable(manager.io);
        for (manager.tasks.items) |task| {
            if (std.mem.eql(u8, task.id, id)) task.readers = 0;
        }
        manager.mutex.unlock(manager.io);
    }
    try std.testing.expect(manager.deleteTask(id));

    // Resume replacement is guarded by the same reader count.
    var reply2 = try okReplyJson(a, manager.handleRun(a, "{\"description\":\"fg2\",\"prompt\":\"work\"}"));
    defer reply2.deinit();
    const id2 = try a.dupe(u8, reply2.value.object.get("task-id").?.string);
    const ckpt = try checkpoint.recordPath(a, base, "chat-30", id2);
    const record = checkpoint.Record{
        .task_id = id2,
        .owner = OWNER,
        .description = "fg2",
        .prompt = "old",
        .subagent_type = "research",
        .model_spec = "p/m",
        .created_at = 100,
        .updated_at = 200,
        .history = &.{},
    };
    try checkpoint.saveAtomic(a, std.testing.io, ckpt, record);
    {
        manager.mutex.lockUncancelable(manager.io);
        for (manager.tasks.items) |task| {
            if (std.mem.eql(u8, task.id, id2)) task.readers = 1;
        }
        manager.mutex.unlock(manager.io);
    }
    const resume_json = try std.fmt.allocPrint(a, "{{\"resume\":\"{s}\",\"prompt\":\"finish\"}}", .{id2});
    const guard_err = try errReplyText(a, manager.handleRun(a, resume_json));
    try expectContains(guard_err, "still in use");
    {
        manager.mutex.lockUncancelable(manager.io);
        for (manager.tasks.items) |task| {
            if (std.mem.eql(u8, task.id, id2)) task.readers = 0;
        }
        manager.mutex.unlock(manager.io);
    }
    const resumed_body =
        \\data: {"choices":[{"delta":{"content":"resumed"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200, resumed_body);
    var resumed = try okReplyJson(a, manager.handleRun(a, resume_json));
    defer resumed.deinit();
    try expectContains(resumed.value.object.get("text").?.string, "resumed");
}

test "task manager concurrent stop waiter and delete are safe" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, io, rt, "chat-31", sink_state.sink());
    defer manager.deinit();
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"sleep 5\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const StopCtx = struct {
        manager: *TaskManager,
        allocator: std.mem.Allocator,
        id: []const u8 = "",
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        reply: ?tool.SubagentReply = null,
        fn run(self: *@This()) void {
            self.reply = self.manager.handleStop(self.allocator, self.id);
            self.done.store(true, .release);
        }
    };
    var iter: usize = 0;
    while (iter < 4) : (iter += 1) {
        http_client.stubReset(0);
        http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
        var receipt = try okReplyJson(a, manager.handleRun(a,
            \\{"description":"stop me","prompt":"work","background":true}
        ));
        defer receipt.deinit();
        const id = try a.dupe(u8, receipt.value.object.get("task-id").?.string);
        try std.testing.expect(waitForTaskStatus(manager, id, .running, 2000));
        var stop_ctx = StopCtx{ .manager = manager, .allocator = a, .id = id };
        const stop_thread = try std.Thread.spawn(.{}, StopCtx.run, .{&stop_ctx});
        var deleted = false;
        while (!stop_ctx.done.load(.acquire)) {
            if (manager.deleteTask(id)) {
                deleted = true;
                break;
            }
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
        }
        stop_thread.join();
        if (!deleted) {
            try std.testing.expect(waitForTaskStatus(manager, id, .cancelled, 2000));
            try std.testing.expect(manager.deleteTask(id));
        }
    }
}

test "task manager listInfos releases the lock and frees partial infos on OOM" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-20", sink_state.sink());
    defer manager.deinit();
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"ok"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var reply = try okReplyJson(a, manager.handleRun(a, "{\"description\":\"one\",\"prompt\":\"work\"}"));
    defer reply.deinit();

    var failing_state = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 2 });
    const failing = failing_state.allocator();
    try std.testing.expectError(error.OutOfMemory, manager.listInfos(failing));
    try std.testing.expect(failing_state.has_induced_failure);
    try std.testing.expectEqual(failing_state.allocated_bytes, failing_state.freed_bytes);

    // The manager mutex was released, so a subsequent list call must not hang.
    const infos = try manager.listInfos(a);
    defer freeInfos(a, infos);
    try std.testing.expectEqual(@as(usize, 1), infos.len);
}

test "task manager completion stays active until the result sink returns" {
    const Blocking = struct {
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        entered: bool = false,
        release: bool = false,
        delivered: bool = false,

        fn onStatus(_: ?*anyopaque, _: StatusUpdate) void {}
        fn onEvent(_: ?*anyopaque, _: []const u8, _: agent.Event) void {}
        fn onResult(ctx: ?*anyopaque, completion: Completion) void {
            _ = completion;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.mutex.lockUncancelable(self.io);
            self.entered = true;
            self.cond.broadcast(self.io);
            while (!self.release) self.cond.waitUncancelable(self.io, &self.mutex);
            self.delivered = true;
            self.mutex.unlock(self.io);
        }
    };
    var blocking = Blocking{ .io = std.testing.io };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, "chat-21", .{
        .ctx = @ptrCast(&blocking),
        .on_status = Blocking.onStatus,
        .on_event = Blocking.onEvent,
        .on_result = Blocking.onResult,
    });
    defer manager.deinit();
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"ok"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var reply = try okReplyJson(a, manager.handleRun(a, "{\"description\":\"blocking\",\"prompt\":\"work\",\"background\":true}"));
    defer reply.deinit();
    var waited: u64 = 0;
    while (waited < 2000) : (waited += 5) {
        blocking.mutex.lockUncancelable(blocking.io);
        const entered = blocking.entered;
        blocking.mutex.unlock(blocking.io);
        if (entered) break;
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(blocking.entered);
    try std.testing.expect(manager.hasActiveTasks());
    try std.testing.expect(!blocking.delivered);
    blocking.mutex.lockUncancelable(blocking.io);
    blocking.release = true;
    blocking.cond.broadcast(blocking.io);
    blocking.mutex.unlock(blocking.io);
    waited = 0;
    while (waited < 2000) : (waited += 5) {
        if (!manager.hasActiveTasks()) break;
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(!manager.hasActiveTasks());
    try std.testing.expect(blocking.delivered);
}

test "task manager expiry keeps checkpoints active in another manager" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    var clock_a = test_support.FakeClock.init(1000);
    var rt_a = try testTasksRuntime(a, base, .{ .keep_days = 7 });
    rt_a.clock = clock_a.clock();
    var sink_a = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_a.deinit();
    const manager_a = try TaskManager.init(std.testing.allocator, std.testing.io, rt_a, "chat-active", sink_a.sink());
    defer manager_a.deinit();

    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"sleep 5\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var receipt = try okReplyJson(a, manager_a.handleRun(a,
        \\{"description":"active","prompt":"work","background":true}
    ));
    defer receipt.deinit();
    const active_id = try a.dupe(u8, receipt.value.object.get("task-id").?.string);
    try std.testing.expect(waitForTaskStatus(manager_a, active_id, .running, 2000));

    const make_record = struct {
        fn make(id: []const u8) checkpoint.Record {
            return .{
                .task_id = id,
                .owner = OWNER,
                .description = "old",
                .prompt = "p",
                .subagent_type = "research",
                .model_spec = "p/m",
                .created_at = 100,
                .updated_at = 100,
                .history = &.{},
            };
        }
    }.make;
    const active_path = try checkpoint.recordPath(a, base, "chat-active", active_id);
    try checkpoint.saveAtomic(a, std.testing.io, active_path, make_record(active_id));
    const active_mtime = checkpoint.fileMtimeSeconds(std.testing.io, active_path).?;
    const dead_path = try checkpoint.recordPath(a, base, "dead-workspace", "t-dead");
    try checkpoint.saveAtomic(a, std.testing.io, dead_path, make_record("t-dead"));
    const other_path = try checkpoint.recordPath(a, base, "other-chat", "t-other");
    try checkpoint.saveAtomic(a, std.testing.io, other_path, make_record("t-other"));

    var clock_b = test_support.FakeClock.init(active_mtime + 8 * 86_400);
    var rt_b = try testTasksRuntime(a, base, .{ .keep_days = 7 });
    rt_b.clock = clock_b.clock();
    var sink_b = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_b.deinit();
    const manager_b = try TaskManager.init(std.testing.allocator, std.testing.io, rt_b, "chat-cleanup", sink_b.sink());
    defer manager_b.deinit();
    // init runs cleanupExpired: another manager's active path is kept.
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, active_path) != null);
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, dead_path) == null);
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, other_path) == null);
    manager_b.cleanupExpired();
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, active_path) != null);

    // Once manager A's task stops and unregisters, stale cleanup can delete it.
    try std.testing.expect(manager_a.cancelTask(active_id));
    try std.testing.expect(waitForTaskStatus(manager_a, active_id, .cancelled, 2000));
    try checkpoint.saveAtomic(a, std.testing.io, active_path, make_record(active_id));
    manager_b.cleanupExpired();
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, active_path) == null);
}

test "task manager expiry scans all workspace chat directories" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{ .keep_days = 7 });
    var clock = test_support.FakeClock.init(1000);
    var rt2 = rt;
    rt2.clock = clock.clock();
    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt2, "chat-current", sink_state.sink());
    defer manager.deinit();

    const make_record = struct {
        fn make(id: []const u8) checkpoint.Record {
            return .{
                .task_id = id,
                .owner = OWNER,
                .description = "old",
                .prompt = "p",
                .subagent_type = "research",
                .model_spec = "p/m",
                .created_at = 100,
                .updated_at = 100,
                .history = &.{},
            };
        }
    }.make;
    const dead_path = try checkpoint.recordPath(a, base, "dead-workspace", "t-dead");
    try checkpoint.saveAtomic(a, std.testing.io, dead_path, make_record("t-dead"));
    const other_path = try checkpoint.recordPath(a, base, "other-chat", "t-other");
    try checkpoint.saveAtomic(a, std.testing.io, other_path, make_record("t-other"));
    const real_mtime = checkpoint.fileMtimeSeconds(std.testing.io, dead_path).?;
    clock.seconds = real_mtime + 8 * 86_400;

    // Keep a running task's checkpoint in another chat directory.
    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"sleep 5\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var receipt = try okReplyJson(a, manager.handleRun(a,
        \\{"description":"running","prompt":"work","background":true}
    ));
    defer receipt.deinit();
    const running_id = try a.dupe(u8, receipt.value.object.get("task-id").?.string);
    const running_path = try checkpoint.recordPath(a, base, "chat-current", running_id);
    try checkpoint.saveAtomic(a, std.testing.io, running_path, make_record(running_id));

    manager.cleanupExpired();
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, dead_path) == null);
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, other_path) == null);
    try std.testing.expect(checkpoint.fileMtimeSeconds(std.testing.io, running_path) != null);
    manager.shutdown();
}

test "task manager workspace chat id lists and resumes across restarts and isolates workspaces" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    const chat_a = try checkpoint.workspaceChatId(a, "/workspaces/alpha");
    const chat_b = try checkpoint.workspaceChatId(a, "/workspaces/beta");
    try std.testing.expect(!std.mem.eql(u8, chat_a, chat_b));
    const saved_path = try checkpoint.recordPath(a, base, chat_a, "t-saved");
    const record = checkpoint.Record{
        .task_id = "t-saved",
        .owner = OWNER,
        .description = "saved workspace task",
        .prompt = "old prompt",
        .subagent_type = "research",
        .model_spec = "p/m",
        .created_at = 100,
        .updated_at = 200,
        .history = &.{},
    };
    try checkpoint.saveAtomic(a, std.testing.io, saved_path, record);

    var sink_state = TestSinkState.init(std.testing.allocator, std.testing.io);
    defer sink_state.deinit();
    {
        const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, chat_a, sink_state.sink());
        defer manager.deinit();
        const infos = try manager.listInfos(a);
        defer freeInfos(a, infos);
        var found = false;
        for (infos) |info| {
            if (std.mem.eql(u8, info.id, "t-saved")) found = true;
        }
        try std.testing.expect(found);
    }
    {
        // Another workspace's manager cannot see it.
        const manager_b = try TaskManager.init(std.testing.allocator, std.testing.io, rt, chat_b, sink_state.sink());
        defer manager_b.deinit();
        const infos = try manager_b.listInfos(a);
        defer freeInfos(a, infos);
        for (infos) |info| {
            try std.testing.expect(!std.mem.eql(u8, info.id, "t-saved"));
        }
    }
    {
        // Restart in the same workspace lists and resumes it.
        const manager = try TaskManager.init(std.testing.allocator, std.testing.io, rt, chat_a, sink_state.sink());
        defer manager.deinit();
        const infos = try manager.listInfos(a);
        freeInfos(a, infos);
        http_client.stubReset(0);
        const body =
            \\data: {"choices":[{"delta":{"content":"resumed"}}]}
            \\
            \\data: [DONE]
            \\
            \\
        ;
        http_client.stubOnPost("/v1/chat/completions", 200, body);
        var reply = try okReplyJson(a, manager.handleRun(a, "{\"resume\":\"t-saved\",\"prompt\":\"continue\"}"));
        defer reply.deinit();
        try expectContains(reply.value.object.get("text").?.string, "resumed");
    }
}

test "task manager shutdown unblocks a foreground handleRun waiter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, io, rt, "chat-29", sink_state.sink());
    defer manager.deinit();

    http_client.stubReset(0);
    const tool_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"sleep 5\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, tool_body);
    var run_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer run_arena_state.deinit();
    const RunCtx = struct {
        manager: *TaskManager,
        allocator: std.mem.Allocator,
        reply: ?tool.SubagentReply = null,
        fn run(self: *@This()) void {
            self.reply = self.manager.handleRun(self.allocator,
                \\{"description":"fg blocked","prompt":"work"}
            );
        }
    };
    var run_ctx = RunCtx{ .manager = manager, .allocator = run_arena_state.allocator() };
    const thread = try std.Thread.spawn(.{}, RunCtx.run, .{&run_ctx});
    var waited: u64 = 0;
    var running = false;
    while (waited < 2000 and !running) : (waited += 5) {
        const infos = manager.listInfos(a) catch &.{};
        defer freeInfos(a, infos);
        for (infos) |info| {
            if (info.status == .running) {
                running = true;
                break;
            }
        }
        if (!running) std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(running);
    manager.shutdown();
    thread.join();
    const reply = run_ctx.reply orelse return error.TestUnexpectedResult;
    switch (reply) {
        .ok => |json| {
            var parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
            defer parsed.deinit();
            try std.testing.expect(parsed.value.object.get("is-error").?.bool);
        },
        .err => |err_text| {
            const shutdown_error = std.mem.indexOf(u8, err_text, "shutting down") != null;
            const prestart_error = std.mem.indexOf(u8, err_text, "cancelled before start") != null;
            try std.testing.expect(shutdown_error or prestart_error);
        },
    }
    const infos = try manager.listInfos(a);
    defer freeInfos(a, infos);
    try std.testing.expect(infos.len > 0);
    var cancelled = false;
    for (infos) |info| {
        if (info.status == .cancelled) cancelled = true;
    }
    try std.testing.expect(cancelled);
}

test "task manager background start rechecks shutdown and releases claim" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    const ShutdownSink = struct {
        manager: ?*TaskManager = null,
        fired: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn onStatus(ctx: ?*anyopaque, update: StatusUpdate) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (update.status == .queued and update.background) {
                if (!self.fired.swap(true, .acq_rel)) {
                    if (self.manager) |m| m.shutdown();
                }
            }
        }
    };
    var sink_cb = ShutdownSink{};
    const manager = try TaskManager.init(std.testing.allocator, io, rt, "chat-race-bg", .{
        .ctx = @ptrCast(&sink_cb),
        .on_status = ShutdownSink.onStatus,
    });
    defer manager.deinit();
    sink_cb.manager = manager;
    const saved_id = "t-race-bg";
    const ckpt = try checkpoint.recordPath(a, base, "chat-race-bg", saved_id);
    const record = checkpoint.Record{
        .task_id = saved_id,
        .owner = OWNER,
        .description = "saved",
        .prompt = "p",
        .subagent_type = "research",
        .model_spec = "p/m",
        .created_at = 100,
        .updated_at = 200,
        .history = &.{},
    };
    try checkpoint.saveAtomic(a, io, ckpt, record);
    const resume_json = try std.fmt.allocPrint(a, "{{\"resume\":\"{s}\",\"prompt\":\"continue\",\"background\":true}}", .{saved_id});
    const err_text = try errReplyText(a, manager.handleRun(a, resume_json));
    try expectContains(err_text, "shutting down");
    try std.testing.expect(sink_cb.fired.load(.acquire));
    var found = false;
    var task_completed = false;
    var task_status: TaskStatus = .queued;
    var task_thread_null = false;
    var claim_present = true;
    manager.mutex.lockUncancelable(manager.io);
    for (manager.tasks.items) |task| {
        if (std.mem.eql(u8, task.id, saved_id)) {
            found = true;
            task_completed = task.completed;
            task_status = task.status;
            task_thread_null = task.thread == null;
        }
    }
    claim_present = manager.resume_claims.contains(saved_id);
    manager.mutex.unlock(manager.io);
    try std.testing.expect(found);
    try std.testing.expect(task_completed);
    try std.testing.expectEqual(TaskStatus.cancelled, task_status);
    try std.testing.expect(task_thread_null);
    try std.testing.expect(!claim_present);
    try std.testing.expect(checkpoint.fileMtimeSeconds(io, ckpt) != null);
}

test "task manager shutdown leaves thread handles when snapshot allocation fails" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    const manager = try TaskManager.init(std.testing.allocator, io, rt, "chat-shutdown-snap", .{});
    var deinited = false;
    defer if (!deinited) {
        manager.allocator = std.testing.allocator;
        manager.deinit();
    };
    const Dummy = struct {
        fn run() void {}
    };
    const task = try std.testing.allocator.create(Task);
    task.* = .{
        .manager = manager,
        .input_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .id = "t-dummy",
        .description = "",
        .prompt = "",
        .kind = .research,
        .model_spec = "",
        .model_cfg = undefined,
        .control = agent.TurnControl.init(std.testing.allocator, io),
    };
    task.thread = try std.Thread.spawn(.{}, Dummy.run, .{});
    {
        manager.mutex.lockUncancelable(manager.io);
        try manager.tasks.append(manager.allocator, task);
        manager.mutex.unlock(manager.io);
    }
    const ArmedFailAt = struct {
        base: std.mem.Allocator,
        armed: bool = false,
        allocations: usize = 0,
        fail_at_alloc: usize = 0,
        failed: bool = false,
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.armed and self.allocations == self.fail_at_alloc) {
                self.failed = true;
                return null;
            }
            const ptr = self.base.rawAlloc(len, alignment, ra) orelse return null;
            self.allocations += 1;
            return ptr;
        }
        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.base.rawResize(memory, alignment, new_len, ra);
        }
        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.base.rawRemap(memory, alignment, new_len, ra);
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.base.rawFree(memory, alignment, ra);
        }
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }
    };
    var failing = ArmedFailAt{ .base = std.testing.allocator, .armed = true, .fail_at_alloc = 1 };
    manager.allocator = failing.allocator();
    manager.shutdown();
    manager.allocator = std.testing.allocator;
    failing.armed = false;
    try std.testing.expect(failing.failed);
    var tasks_before: usize = 0;
    var thread_present = false;
    manager.mutex.lockUncancelable(manager.io);
    tasks_before = manager.tasks.items.len;
    if (tasks_before > 0) thread_present = manager.tasks.items[0].thread != null;
    manager.mutex.unlock(manager.io);
    try std.testing.expectEqual(@as(usize, 1), tasks_before);
    try std.testing.expect(thread_present);
    // A later snapshot that succeeds joins and clears the handle so deinit
    // does not double-join.
    manager.shutdown();
    var thread_cleared = false;
    manager.mutex.lockUncancelable(manager.io);
    thread_cleared = manager.tasks.items[0].thread == null;
    manager.mutex.unlock(manager.io);
    try std.testing.expect(thread_cleared);
    deinited = true;
    manager.deinit();
}

test "task manager result resumable reflects preserved checkpoints" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, io, rt, "chat-resumable", sink_state.sink());
    defer manager.deinit();

    // Failed task with a preserved checkpoint is resumable.
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"plain"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    const schema_json = "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"integer\"}},\"required\":[\"value\"]}";
    const run_json = try std.fmt.allocPrint(a,
        \\{{"description":"structured fail","prompt":"produce structured","output_schema":{s}}}
    , .{schema_json});
    var fail_reply = try okReplyJson(a, manager.handleRun(a, run_json));
    defer fail_reply.deinit();
    try std.testing.expect(fail_reply.value.object.get("is-error").?.bool == true);
    try std.testing.expect(fail_reply.value.object.get("resumable").?.bool == true);
    const fail_id = try a.dupe(u8, fail_reply.value.object.get("task-id").?.string);
    const fail_ckpt = try checkpoint.recordPath(a, base, "chat-resumable", fail_id);
    try std.testing.expect(checkpoint.fileMtimeSeconds(io, fail_ckpt) != null);

    // Successful task deletes its checkpoint and is not resumable.
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"ok"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var ok_reply = try okReplyJson(a, manager.handleRun(a, "{\"description\":\"ok\",\"prompt\":\"work\"}"));
    defer ok_reply.deinit();
    try std.testing.expect(ok_reply.value.object.get("is-error").?.bool == false);
    try std.testing.expect(ok_reply.value.object.get("resumable").?.bool == false);
    const ok_id = try a.dupe(u8, ok_reply.value.object.get("task-id").?.string);
    const ok_ckpt = try checkpoint.recordPath(a, base, "chat-resumable", ok_id);
    try std.testing.expect(checkpoint.fileMtimeSeconds(io, ok_ckpt) == null);

    // Intentionally stopped foreground task is not resumable.
    http_client.stubReset(0);
    const sleep_body =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"command\":\"sleep 5\"}"}}]}}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    http_client.stubOnPost("/v1/chat/completions", 200, sleep_body);
    const RunCtx = struct {
        manager: *TaskManager,
        allocator: std.mem.Allocator,
        reply: ?tool.SubagentReply = null,
        fn run(self: *@This()) void {
            self.reply = self.manager.handleRun(self.allocator, "{\"description\":\"stop me\",\"prompt\":\"work\"}");
        }
    };
    var run_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer run_arena_state.deinit();
    var run_ctx = RunCtx{ .manager = manager, .allocator = run_arena_state.allocator() };
    const thread = try std.Thread.spawn(.{}, RunCtx.run, .{&run_ctx});
    var id_buf: [64]u8 = undefined;
    var id_len: usize = 0;
    var waited: u64 = 0;
    while (waited < 2000) : (waited += 5) {
        const infos = manager.listInfos(a) catch &.{};
        defer freeInfos(a, infos);
        for (infos) |info| {
            if (info.status == .running) {
                @memcpy(id_buf[0..info.id.len], info.id);
                id_len = info.id.len;
                break;
            }
        }
        if (id_len > 0) break;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(id_len > 0);
    const stop_id = id_buf[0..id_len];
    var stop_reply = try okReplyJson(a, manager.handleStop(a, stop_id));
    defer stop_reply.deinit();
    thread.join();
    var stop_result = try okReplyJson(run_arena_state.allocator(), run_ctx.reply.?);
    defer stop_result.deinit();
    try std.testing.expect(stop_result.value.object.get("is-error").?.bool == true);
    try std.testing.expect(stop_result.value.object.get("resumable").?.bool == false);
    const stop_ckpt = try checkpoint.recordPath(a, base, "chat-resumable", stop_id);
    try std.testing.expect(checkpoint.fileMtimeSeconds(io, stop_ckpt) == null);
}

test "task manager resumable is false when the checkpoint cannot be saved" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];
    const chat_id = "chat-no-ckpt";
    const tasks_dir = try std.fs.path.join(a, &.{ base, "tasks" });
    try std.Io.Dir.cwd().createDirPath(io, tasks_dir);
    const blocked = try std.fs.path.join(a, &.{ tasks_dir, chat_id });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = blocked, .data = "blocked" });
    const rt = try testTasksRuntime(a, base, .{});
    var sink_state = TestSinkState.init(std.testing.allocator, io);
    defer sink_state.deinit();
    const manager = try TaskManager.init(std.testing.allocator, io, rt, chat_id, sink_state.sink());
    defer manager.deinit();
    http_client.stubReset(0);
    http_client.stubOnPost("/v1/chat/completions", 200,
        \\data: {"choices":[{"delta":{"content":"plain"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    const schema_json = "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"integer\"}},\"required\":[\"value\"]}";
    const run_json = try std.fmt.allocPrint(a,
        \\{{"description":"structured fail","prompt":"produce structured","output_schema":{s}}}
    , .{schema_json});
    var fail_reply = try okReplyJson(a, manager.handleRun(a, run_json));
    defer fail_reply.deinit();
    try std.testing.expect(fail_reply.value.object.get("is-error").?.bool == true);
    try std.testing.expect(fail_reply.value.object.get("resumable").?.bool == false);
    const id = try a.dupe(u8, fail_reply.value.object.get("task-id").?.string);
    const ckpt = try checkpoint.recordPath(a, base, chat_id, id);
    try std.testing.expect(checkpoint.fileMtimeSeconds(io, ckpt) == null);
}

test "task info comparator orders running tasks before finished ones" {
    const base_info = struct {
        fn make(id: []const u8, status: TaskStatus, created_at: i64) TaskInfo {
            return .{
                .id = id,
                .description = id,
                .subagent_type = "research",
                .model_spec = "p/m",
                .status = status,
                .background = false,
                .movable = false,
                .stats = .{},
                .created_at = created_at,
                .started_at = null,
                .finished_at = null,
                .duration_ns = 0,
                .result_text = null,
                .is_error = false,
                .saved = false,
            };
        }
    }.make;
    const running = base_info("running", .running, 10);
    const done = base_info("done", .done, 100);
    try std.testing.expect(infoLessThan({}, running, done));
    try std.testing.expect(!infoLessThan({}, done, running));
    const older = base_info("older", .done, 50);
    try std.testing.expect(!infoLessThan({}, older, done));
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}
