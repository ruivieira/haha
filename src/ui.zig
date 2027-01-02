//! Chat transcript UI state and drawing, ported from Blood's `haha.ui`.

const std = @import("std");
const vaxis = @import("vaxis");
const tui = @import("tui.zig");
const textlib = @import("text.zig");
const markdown = @import("markdown.zig");
const syntax = @import("syntax.zig");
const provider = @import("provider.zig");
const session = @import("session.zig");
const context = @import("context.zig");
const prompt = @import("prompt.zig");
const todo = @import("todo.zig");
const todo_ui = @import("todo_ui.zig");
const permissions = @import("permissions.zig");
const permission_ui = @import("permission_ui.zig");
const plan = @import("plan.zig");
const plan_ui = @import("plan_ui.zig");
const subagent = @import("subagent.zig");
const tasks = @import("tasks.zig");
const task_ui = @import("task_ui.zig");

// ============================================================================
// Public types
// ============================================================================

pub const EntryKind = enum {
    User,
    Assistant,
    Plan,
    Thinking,
    Tool,
    System,
    Error,
    Blank,
};

pub const BlockStatus = enum {
    Running,
    Ok,
    Error,
};

pub const Entry = struct {
    kind: EntryKind,
    text: []const u8 = "",
    id: []const u8 = "",
    name: []const u8 = "",
    summary: []const u8 = "",
    invocation_id: []const u8 = "",
    output: []const u8 = "",
    annotation: []const u8 = "",
    status: BlockStatus = .Ok,
    pending: bool = false,
    expanded: bool = false,
    body_rows: u64 = 0,
    live_total: u64 = 0,
};

pub const LineKind = enum {
    User,
    Assistant,
    Plan,
    System,
    Error,
    Pending,
    Blank,
    ToolHeader,
    ToolBody,
    ToolFooter,
    ThinkingHeader,
    ThinkingBody,
    ThinkingFooter,
};

pub const Line = struct {
    kind: LineKind,
    block: ?u64 = null,
    status: BlockStatus = .Ok,
    prefix: []const u8 = "",
    text: []const u8 = "",
    annotation: []const u8 = "",
    md: ?markdown.Line = null,
};

pub const ChatRequest = struct {
    messages: []const provider.Message,
    gauge: context.Gauge,
    compact: bool,
    plan_path: ?[]const u8 = null,

    pub fn deinit(self: ChatRequest, allocator: std.mem.Allocator) void {
        provider.freeMessages(allocator, self.messages);
        if (self.plan_path) |path| allocator.free(path);
    }
};

pub const UiMsg = union(enum) {
    ThinkingDelta: struct { text: []const u8 },
    Delta: struct { text: []const u8 },
    ToolPending: struct { id: []const u8, name: []const u8 },
    ToolCall: struct { id: []const u8, name: []const u8, summary: []const u8, invocation_id: []const u8 = "" },
    ToolResult: struct {
        id: []const u8,
        name: []const u8,
        text: []const u8,
        output: []const u8,
        annotation: []const u8,
        is_error: bool,
    },
    ToolSkipped: struct { id: []const u8, name: []const u8, reason: []const u8 },
    TodoList: struct { items: []const todo.Item },
    PermissionRequest: struct {
        tool: []const u8,
        scopes: []const []const u8,
        id: u64 = 0,
        label: []const u8 = "",
        task_id: []const u8 = "",
    },
    TaskStatus: struct {
        id: []const u8,
        description: []const u8,
        subagent_type: []const u8,
        model_spec: []const u8,
        status: tasks.TaskStatus,
        background: bool,
        movable: bool,
        started_at: ?i64,
        finished_at: ?i64,
        duration_ns: u64,
        stats: subagent.Stats,
        is_error: bool,
        invocation_id: []const u8 = "",
    },
    TaskAgentEvent: struct {
        task_id: []const u8,
        description: []const u8,
        kind: task_ui.AgentKind,
        id: []const u8,
        name: []const u8,
        text: []const u8,
        output: []const u8,
        annotation: []const u8,
        is_error: bool,
    },
    BackgroundTaskResult: struct {
        id: []const u8,
        description: []const u8,
        message: []const u8,
        is_error: bool,
        cancelled: bool,
        user_stopped: bool,
        deliver: bool,
    },
    AssistantStart,
    Notice: struct { text: []const u8 },
    Done: struct {
        messages: []const provider.Message,
        usage: ?provider.Usage,
        gauge: context.Gauge,
    },
    Failed: struct { message: []const u8 },
    Compacted: struct {
        messages: []const provider.Message,
        usage: ?provider.Usage,
        gauge: context.Gauge,
    },
    CompactFailed: struct { message: []const u8 },
    CompactionStarted: struct { before_tokens: u64, context_window: u64 },
    CompactionDone: struct {
        before_tokens: u64,
        after_tokens: u64,
        context_window: u64,
        summary: []const u8,
    },

    pub fn clone(self: UiMsg, allocator: std.mem.Allocator) !UiMsg {
        return switch (self) {
            .ThinkingDelta => |m| .{ .ThinkingDelta = .{ .text = try allocator.dupe(u8, m.text) } },
            .Delta => |m| .{ .Delta = .{ .text = try allocator.dupe(u8, m.text) } },
            .ToolPending => |m| blk: {
                const id = try allocator.dupe(u8, m.id);
                errdefer allocator.free(id);
                const name = try allocator.dupe(u8, m.name);
                break :blk .{ .ToolPending = .{ .id = id, .name = name } };
            },
            .ToolCall => |m| blk: {
                const id = try allocator.dupe(u8, m.id);
                errdefer allocator.free(id);
                const name = try allocator.dupe(u8, m.name);
                errdefer allocator.free(name);
                const summary = try allocator.dupe(u8, m.summary);
                errdefer allocator.free(summary);
                const invocation_id = try allocator.dupe(u8, m.invocation_id);
                break :blk .{ .ToolCall = .{ .id = id, .name = name, .summary = summary, .invocation_id = invocation_id } };
            },
            .ToolResult => |m| blk: {
                const id = try allocator.dupe(u8, m.id);
                errdefer allocator.free(id);
                const name = try allocator.dupe(u8, m.name);
                errdefer allocator.free(name);
                const text = try allocator.dupe(u8, m.text);
                errdefer allocator.free(text);
                const output = try allocator.dupe(u8, m.output);
                errdefer allocator.free(output);
                const annotation = try allocator.dupe(u8, m.annotation);
                break :blk .{ .ToolResult = .{
                    .id = id,
                    .name = name,
                    .text = text,
                    .output = output,
                    .annotation = annotation,
                    .is_error = m.is_error,
                } };
            },
            .ToolSkipped => |m| blk: {
                const id = try allocator.dupe(u8, m.id);
                errdefer allocator.free(id);
                const name = try allocator.dupe(u8, m.name);
                errdefer allocator.free(name);
                const reason = try allocator.dupe(u8, m.reason);
                break :blk .{ .ToolSkipped = .{ .id = id, .name = name, .reason = reason } };
            },
            .TodoList => |m| blk: {
                const items = try todo.cloneItems(allocator, m.items);
                break :blk .{ .TodoList = .{ .items = items } };
            },
            .PermissionRequest => |m| blk: {
                const tool_copy = try allocator.dupe(u8, m.tool);
                errdefer allocator.free(tool_copy);
                const scopes = try permission_ui.cloneScopes(allocator, m.scopes);
                errdefer permission_ui.freeScopes(allocator, scopes);
                const label = try allocator.dupe(u8, m.label);
                errdefer allocator.free(label);
                const task_id = try allocator.dupe(u8, m.task_id);
                break :blk .{ .PermissionRequest = .{
                    .tool = tool_copy,
                    .scopes = scopes,
                    .id = m.id,
                    .label = label,
                    .task_id = task_id,
                } };
            },
            .TaskStatus => |m| .{ .TaskStatus = .{
                .id = try allocator.dupe(u8, m.id),
                .description = try allocator.dupe(u8, m.description),
                .subagent_type = try allocator.dupe(u8, m.subagent_type),
                .model_spec = try allocator.dupe(u8, m.model_spec),
                .status = m.status,
                .background = m.background,
                .movable = m.movable,
                .started_at = m.started_at,
                .finished_at = m.finished_at,
                .duration_ns = m.duration_ns,
                .stats = m.stats,
                .is_error = m.is_error,
                .invocation_id = try allocator.dupe(u8, m.invocation_id),
            } },
            .TaskAgentEvent => |m| .{ .TaskAgentEvent = .{
                .task_id = try allocator.dupe(u8, m.task_id),
                .description = try allocator.dupe(u8, m.description),
                .kind = m.kind,
                .id = try allocator.dupe(u8, m.id),
                .name = try allocator.dupe(u8, m.name),
                .text = try allocator.dupe(u8, m.text),
                .output = try allocator.dupe(u8, m.output),
                .annotation = try allocator.dupe(u8, m.annotation),
                .is_error = m.is_error,
            } },
            .BackgroundTaskResult => |m| .{ .BackgroundTaskResult = .{
                .id = try allocator.dupe(u8, m.id),
                .description = try allocator.dupe(u8, m.description),
                .message = try allocator.dupe(u8, m.message),
                .is_error = m.is_error,
                .cancelled = m.cancelled,
                .user_stopped = m.user_stopped,
                .deliver = m.deliver,
            } },
            .AssistantStart => .AssistantStart,
            .Notice => |m| .{ .Notice = .{ .text = try allocator.dupe(u8, m.text) } },
            .Done => |m| .{ .Done = .{
                .messages = try cloneMessagesFallible(allocator, m.messages),
                .usage = m.usage,
                .gauge = m.gauge,
            } },
            .Failed => |m| .{ .Failed = .{ .message = try allocator.dupe(u8, m.message) } },
            .Compacted => |m| .{ .Compacted = .{
                .messages = try cloneMessagesFallible(allocator, m.messages),
                .usage = m.usage,
                .gauge = m.gauge,
            } },
            .CompactFailed => |m| .{ .CompactFailed = .{ .message = try allocator.dupe(u8, m.message) } },
            .CompactionStarted => |m| .{ .CompactionStarted = .{
                .before_tokens = m.before_tokens,
                .context_window = m.context_window,
            } },
            .CompactionDone => |m| blk: {
                const summary = try allocator.dupe(u8, m.summary);
                break :blk .{ .CompactionDone = .{
                    .before_tokens = m.before_tokens,
                    .after_tokens = m.after_tokens,
                    .context_window = m.context_window,
                    .summary = summary,
                } };
            },
        };
    }

    pub fn deinit(self: UiMsg, allocator: std.mem.Allocator) void {
        switch (self) {
            .ThinkingDelta => |m| allocator.free(m.text),
            .Delta => |m| allocator.free(m.text),
            .ToolPending => |m| {
                allocator.free(m.id);
                allocator.free(m.name);
            },
            .ToolCall => |m| {
                allocator.free(m.id);
                allocator.free(m.name);
                allocator.free(m.summary);
                allocator.free(m.invocation_id);
            },
            .ToolResult => |m| {
                allocator.free(m.id);
                allocator.free(m.name);
                allocator.free(m.text);
                allocator.free(m.output);
                allocator.free(m.annotation);
            },
            .ToolSkipped => |m| {
                allocator.free(m.id);
                allocator.free(m.name);
                allocator.free(m.reason);
            },
            .TodoList => |m| todo.freeItems(allocator, m.items),
            .PermissionRequest => |m| {
                allocator.free(m.tool);
                permission_ui.freeScopes(allocator, m.scopes);
                allocator.free(m.label);
                allocator.free(m.task_id);
            },
            .TaskStatus => |m| {
                allocator.free(m.id);
                allocator.free(m.description);
                allocator.free(m.subagent_type);
                allocator.free(m.model_spec);
                allocator.free(m.invocation_id);
            },
            .TaskAgentEvent => |m| {
                allocator.free(m.task_id);
                allocator.free(m.description);
                allocator.free(m.id);
                allocator.free(m.name);
                allocator.free(m.text);
                allocator.free(m.output);
                allocator.free(m.annotation);
            },
            .BackgroundTaskResult => |m| {
                allocator.free(m.id);
                allocator.free(m.description);
                allocator.free(m.message);
            },
            .AssistantStart => {},
            .Notice => |m| allocator.free(m.text),
            .Done => |m| provider.freeMessages(allocator, m.messages),
            .Failed => |m| allocator.free(m.message),
            .Compacted => |m| provider.freeMessages(allocator, m.messages),
            .CompactFailed => |m| allocator.free(m.message),
            .CompactionStarted => {},
            .CompactionDone => |m| allocator.free(m.summary),
        }
    }
};

const PendingPermission = struct {
    id: u64,
    tool: []const u8,
    scopes: []const []const u8,
    label: []const u8,
    task_id: []const u8,

    fn deinit(self: *PendingPermission, allocator: std.mem.Allocator) void {
        allocator.free(self.tool);
        permission_ui.freeScopes(allocator, self.scopes);
        allocator.free(self.label);
        allocator.free(self.task_id);
    }
};

pub const UiState = struct {
    allocator: std.mem.Allocator,
    session: session.Session,
    prompt: prompt.PromptState,
    entries: std.ArrayList(Entry) = .empty,
    lines: std.ArrayList(Line) = .empty,
    lines_width: u16 = 0,
    lines_dirty: bool = true,
    entry_starts: std.ArrayList(u64) = .empty,
    scroll: u64 = 0,
    follow_tail: bool = true,
    busy: bool = false,
    active_entry: ?u64 = null,
    active_thinking: ?u64 = null,
    focused_block: ?u64 = null,
    turn_start: ?u64 = null,
    view_h: u16 = 0,
    model_spec: []const u8,
    todos: todo.List,
    todos_hidden: bool = false,
    permission: ?permission_ui.PermissionPrompt = null,
    permissions: ?*permissions.Manager = null,
    mode: plan.Mode = .build,
    plan: plan.State,
    plan_form: plan_ui.PlanForm = .{},
    plan_io: ?std.Io = null,
    state_dir: ?[]const u8 = null,
    line_arena: std.heap.ArenaAllocator,
    quit: bool = false,
    quit_armed: bool = false,
    repaint: bool = false,
    task_manager: ?*tasks.TaskManager = null,
    task_ui: task_ui.State,
    live_tasks: bool = false,
    live_lines: u32 = 3,
    permission_id: u64 = 0,
    permission_task_id: []const u8 = "",
    pending_permissions: std.ArrayList(PendingPermission) = .empty,
    pending_background: std.ArrayList([]const u8) = .empty,
    background_inject_ctx: ?*anyopaque = null,
    background_inject_fn: ?*const fn (ctx: ?*anyopaque, text: []const u8) bool = null,
    send_request_ctx: ?*anyopaque = null,
    send_request_fn: ?*const fn (ctx: ?*anyopaque, req: ChatRequest) bool = null,

    pub const PlanConfig = struct {
        io: ?std.Io = null,
        state_dir: ?[]const u8 = null,
        initial_mode: plan.Mode = .build,
    };

    pub fn new(allocator: std.mem.Allocator, model_spec: []const u8) UiState {
        return newWithPlan(allocator, model_spec, .{});
    }

    pub fn newWithPlan(allocator: std.mem.Allocator, model_spec: []const u8, cfg: PlanConfig) UiState {
        var sess = session.Session.init(allocator);
        const model_copy = dupeString(allocator, model_spec);
        const hint = buildPromptHint(allocator, model_copy, &sess);
        defer allocator.free(hint);
        const state_dir_copy: ?[]const u8 = if (cfg.state_dir) |d| dupeString(allocator, d) else null;
        var state = UiState{
            .allocator = allocator,
            .session = sess,
            .prompt = prompt.PromptState.new(allocator, hint),
            .model_spec = model_copy,
            .todos = todo.List.init(allocator),
            .mode = cfg.initial_mode,
            .plan = plan.State.init(allocator),
            .plan_io = cfg.io,
            .state_dir = state_dir_copy,
            .line_arena = std.heap.ArenaAllocator.init(allocator),
            .task_ui = task_ui.State.init(allocator),
        };
        if (state.mode == .plan) {
            state.plan.allocatePath(state.plan_io, state.state_dir);
            state.refreshHint();
        }
        return state;
    }

    pub fn deinit(self: *UiState) void {
        for (self.entries.items) |entry| freeEntry(self.allocator, entry);
        self.entries.deinit(self.allocator);
        self.entries = .empty;
        self.prompt.deinit();
        self.session.deinit();
        self.todos.deinit();
        self.plan.deinit();
        if (self.state_dir) |dir| self.allocator.free(dir);
        self.state_dir = null;
        if (self.permission) |*perm| perm.deinit();
        self.permission = null;
        self.permission_id = 0;
        if (self.permission_task_id.len > 0) self.allocator.free(self.permission_task_id);
        self.permission_task_id = "";
        for (self.pending_permissions.items) |*p| p.deinit(self.allocator);
        self.pending_permissions.deinit(self.allocator);
        self.pending_permissions = .empty;
        for (self.pending_background.items) |m| self.allocator.free(m);
        self.pending_background.deinit(self.allocator);
        self.pending_background = .empty;
        self.task_ui.deinit();
        self.allocator.free(self.model_spec);
        self.model_spec = "";
        self.line_arena.deinit();
        self.lines = .empty;
        self.entry_starts = .empty;
    }

    pub fn refreshHint(self: *UiState) void {
        const base = buildPromptHint(self.allocator, self.model_spec, &self.session);
        defer self.allocator.free(base);
        const yolo = if (self.permissions) |mgr| mgr.isYolo() else false;
        const plan_mode = self.mode == .plan;
        const todos_part = if (self.todos_hidden and self.todos.items.len > 0)
            fmtAlloc(self.allocator, "todos {d}/{d} · Ctrl+T · ", .{
                self.todos.countDone(),
                self.todos.items.len,
            })
        else
            dupeString(self.allocator, "");
        defer self.allocator.free(todos_part);
        const yolo_part: []const u8 = if (yolo) "yolo · " else "";
        const plan_part: []const u8 = if (plan_mode) "plan · " else "";
        const task_count: u32 = if (self.task_manager) |m| m.activeCount() else 0;
        const tasks_part = if (task_count > 0)
            fmtAlloc(self.allocator, "{d} tasks · Ctrl+X · ", .{task_count})
        else
            dupeString(self.allocator, "");
        defer self.allocator.free(tasks_part);
        const hint = fmtAlloc(self.allocator, "{s}{s}{s}{s}{s}", .{
            yolo_part,
            plan_part,
            todos_part,
            tasks_part,
            base,
        });
        defer self.allocator.free(hint);
        if (yolo) {
            self.prompt.setHintWithPrefix(hint, "yolo".len) catch {};
        } else if (plan_mode) {
            self.prompt.setHintWithPlanPrefix(hint, "plan".len) catch {};
        } else {
            self.prompt.setHint(hint) catch {};
        }
    }

    pub fn onPermissionRequest(self: *UiState, tool: []const u8, scopes: []const []const u8) void {
        self.onPermissionRequestLabelled(tool, scopes, "", 0);
    }

    pub fn onPermissionRequestLabelled(self: *UiState, tool: []const u8, scopes: []const []const u8, label: []const u8, id: u64) void {
        self.onPermissionRequestTask(tool, scopes, label, id, "");
    }

    pub fn onPermissionRequestTask(self: *UiState, tool: []const u8, scopes: []const []const u8, label: []const u8, id: u64, task_id: []const u8) void {
        if (id == 0) {
            // Legacy single-slot request (foreground worker): replace an
            // active legacy prompt, but preserve a displaced task prompt.
            if (self.permission) |*perm| {
                if (self.permission_id != 0) {
                    const displaced = PendingPermission{
                        .id = self.permission_id,
                        .tool = dupeString(self.allocator, perm.tool),
                        .scopes = permission_ui.cloneScopes(self.allocator, perm.scopes) catch @panic("out of memory"),
                        .label = dupeString(self.allocator, perm.label),
                        .task_id = dupeString(self.allocator, self.permission_task_id),
                    };
                    self.pending_permissions.insert(self.allocator, 0, displaced) catch @panic("out of memory");
                }
                perm.deinit();
                self.permission = null;
            }
            self.installPermission(tool, scopes, label, id, task_id);
            return;
        }
        if (self.permission != null) {
            const pending = PendingPermission{
                .id = id,
                .tool = dupeString(self.allocator, tool),
                .scopes = permission_ui.cloneScopes(self.allocator, scopes) catch @panic("out of memory"),
                .label = dupeString(self.allocator, label),
                .task_id = dupeString(self.allocator, task_id),
            };
            self.pending_permissions.append(self.allocator, pending) catch @panic("out of memory");
            return;
        }
        self.installPermission(tool, scopes, label, id, task_id);
    }

    fn setPermissionTaskId(self: *UiState, task_id: []const u8) void {
        if (self.permission_task_id.len > 0) self.allocator.free(self.permission_task_id);
        self.permission_task_id = if (task_id.len > 0) dupeString(self.allocator, task_id) else "";
    }

    fn installPermission(self: *UiState, tool: []const u8, scopes: []const []const u8, label: []const u8, id: u64, task_id: []const u8) void {
        const perm_prompt = permission_ui.PermissionPrompt.initWithLabel(self.allocator, tool, scopes, label) catch @panic("out of memory");
        if (self.permission) |*old| old.deinit();
        self.permission = perm_prompt;
        self.permission_id = id;
        self.setPermissionTaskId(task_id);
        self.repaint = true;
    }

    pub fn takePermission(self: *UiState) ?permission_ui.PermissionPrompt {
        const perm_prompt = self.permission;
        self.permission = null;
        self.permission_id = 0;
        self.setPermissionTaskId("");
        if (perm_prompt != null) self.repaint = true;
        return perm_prompt;
    }

    fn promotePendingPermission(self: *UiState) void {
        if (self.permission != null) return;
        if (self.pending_permissions.items.len == 0) return;
        var next = self.pending_permissions.orderedRemove(0);
        self.installPermission(next.tool, next.scopes, next.label, next.id, next.task_id);
        next.deinit(self.allocator);
    }

    pub fn clearPermission(self: *UiState) void {
        if (self.permission) |*perm| {
            perm.deinit();
            self.permission = null;
            self.permission_id = 0;
            self.setPermissionTaskId("");
            self.repaint = true;
        }
        self.promotePendingPermission();
    }

    /// Drop active or queued permission prompts belonging to a finished task.
    pub fn dropTaskPermission(self: *UiState, task_id: []const u8) void {
        if (task_id.len == 0) return;
        var i: usize = 0;
        while (i < self.pending_permissions.items.len) {
            if (std.mem.eql(u8, self.pending_permissions.items[i].task_id, task_id)) {
                var removed = self.pending_permissions.orderedRemove(i);
                removed.deinit(self.allocator);
            } else {
                i += 1;
            }
        }
        if (self.permission != null and self.permission_id != 0 and
            std.mem.eql(u8, self.permission_task_id, task_id))
        {
            self.permission.?.deinit();
            self.permission = null;
            self.permission_id = 0;
            self.setPermissionTaskId("");
            self.repaint = true;
            self.promotePendingPermission();
        }
    }

    pub fn setTaskManager(self: *UiState, manager: ?*tasks.TaskManager) void {
        self.task_manager = manager;
        self.task_ui.setManager(manager);
    }

    pub fn configureLive(self: *UiState, enabled: bool, lines: u32) void {
        self.live_tasks = enabled;
        self.live_lines = std.math.clamp(lines, 1, 12);
        self.lines_dirty = true;
        self.repaint = true;
    }

    pub fn hasRunningTasks(self: *const UiState) bool {
        if (self.task_manager) |manager| return manager.activeCount() > 0;
        return false;
    }

    pub fn permissionPending(self: *const UiState) bool {
        return self.permission != null;
    }

    pub fn onTodoList(self: *UiState, items: []const todo.Item) void {
        self.todos.replace(items) catch @panic("out of memory");
        self.refreshHint();
        self.repaint = true;
    }

    pub fn toggleTodos(self: *UiState) bool {
        if (self.todos.items.len == 0) return false;
        self.todos_hidden = !self.todos_hidden;
        self.refreshHint();
        self.repaint = true;
        return true;
    }

    pub fn retireFinishedTodos(self: *UiState) void {
        if (!self.todos.retireIfFinished()) return;
        self.todos_hidden = false;
        self.refreshHint();
        self.repaint = true;
    }

    pub fn pushEntry(self: *UiState, kind: EntryKind, src: []const u8) u64 {
        self.repaint = true;
        const idx = self.entries.items.len;
        self.entries.append(self.allocator, newEntry(self.allocator, kind, src)) catch @panic("out of memory");
        self.lines_dirty = true;
        return @intCast(idx);
    }

    pub fn startTurn(self: *UiState, src: []const u8) ChatRequest {
        self.session.beginUser(src) catch @panic("out of memory");
        const user_idx = self.pushEntry(.User, src);
        self.turn_start = user_idx;
        const think_idx: u64 = @intCast(self.entries.items.len);
        self.entries.append(self.allocator, .{
            .kind = .Thinking,
            .text = "",
            .status = .Running,
        }) catch @panic("out of memory");
        self.active_thinking = think_idx;
        self.active_entry = null;
        self.busy = true;
        self.prompt.locked = true;
        self.follow_tail = true;
        self.refreshHint();
        if (self.mode == .plan and self.plan.path() == null) {
            self.plan.allocatePath(self.plan_io, self.state_dir);
        }
        const active_plan: ?[]const u8 = if (self.mode == .plan)
            if (self.plan.path()) |p| dupeString(self.allocator, p) else null
        else
            null;
        return .{
            .messages = cloneMessages(self.allocator, self.session.history.items),
            .gauge = self.session.gauge,
            .compact = false,
            .plan_path = active_plan,
        };
    }

    pub fn startCompact(self: *UiState) ?ChatRequest {
        if (self.session.history.items.len == 0) {
            _ = self.pushEntry(.System, "nothing to compact");
            self.follow_tail = true;
            return null;
        }
        self.busy = true;
        self.prompt.locked = true;
        self.follow_tail = true;
        return .{
            .messages = cloneMessages(self.allocator, self.session.history.items),
            .gauge = self.session.gauge,
            .compact = true,
        };
    }

    fn entryHasActiveBackgroundTask(self: *const UiState, entry: Entry) bool {
        if (entry.kind != .Tool or entry.invocation_id.len == 0) return false;
        if (self.task_ui.viewForInvocation(entry.invocation_id)) |view| {
            return view.background and (view.status == .running or view.status == .queued);
        }
        for (self.task_ui.snapshot) |info| {
            if (info.invocation_id.len > 0 and std.mem.eql(u8, info.invocation_id, entry.invocation_id)) {
                return info.background and (info.status == .running or info.status == .queued);
            }
        }
        return false;
    }

    fn keepActiveTaskEntriesFrom(self: *UiState, start: usize) void {
        if (start >= self.entries.items.len) return;
        var write = start;
        var read = start;
        while (read < self.entries.items.len) : (read += 1) {
            const entry = self.entries.items[read];
            if (self.entryHasActiveBackgroundTask(entry)) {
                if (write != read) self.entries.items[write] = entry;
                write += 1;
            } else {
                freeEntry(self.allocator, entry);
            }
        }
        self.entries.items.len = write;
    }

    fn resetLineCache(self: *UiState) void {
        _ = self.line_arena.reset(.retain_capacity);
        self.lines = .empty;
        self.entry_starts = .empty;
        self.lines_width = 0;
    }

    fn finishThinking(self: *UiState, drop_empty: bool) void {
        if (self.active_thinking) |idx| {
            self.active_thinking = null;
            const i: usize = @intCast(idx);
            if (i < self.entries.items.len) {
                if (self.entries.items[i].kind == .Thinking) {
                    const empty = self.entries.items[i].text.len == 0;
                    if (drop_empty and empty and i + 1 == self.entries.items.len) {
                        const dropped = self.entries.items[i];
                        self.entries.items.len = i;
                        freeEntry(self.allocator, dropped);
                        if (self.focused_block) |f| {
                            const flen: u64 = @intCast(self.entries.items.len);
                            if (f >= flen) self.focused_block = null;
                        }
                        self.lines_dirty = true;
                    } else if (!drop_empty or !empty) {
                        self.entries.items[i].status = .Ok;
                        self.lines_dirty = true;
                    }
                }
            }
        }
    }

    fn clampFocus(self: *UiState) void {
        if (self.focused_block) |idx| {
            const i: usize = @intCast(idx);
            if (i >= self.entries.items.len or !isBlockKind(self.entries.items[i].kind)) {
                self.focused_block = null;
            }
        }
    }

    pub fn onThinkingDelta(self: *UiState, src: []const u8) void {
        if (src.len == 0) return;
        if (self.active_thinking) |idx| {
            const i: usize = @intCast(idx);
            if (i < self.entries.items.len and self.entries.items[i].kind == .Thinking) {
                const old = self.entries.items[i].text;
                const next = concatText(self.allocator, old, src);
                self.allocator.free(old);
                self.entries.items[i].text = next;
                self.entries.items[i].status = .Running;
                self.lines_dirty = true;
                return;
            }
        }
        const idx: u64 = @intCast(self.entries.items.len);
        var entry = newEntry(self.allocator, .Thinking, src);
        entry.status = .Running;
        self.entries.append(self.allocator, entry) catch @panic("out of memory");
        self.active_thinking = idx;
        self.lines_dirty = true;
    }

    pub fn onDelta(self: *UiState, src: []const u8) void {
        self.finishThinking(true);
        if (src.len == 0) return;
        if (self.active_entry) |idx| {
            const i: usize = @intCast(idx);
            if (i < self.entries.items.len and self.entries.items[i].kind == .Assistant) {
                const old = self.entries.items[i].text;
                const next = concatText(self.allocator, old, src);
                self.allocator.free(old);
                self.entries.items[i].text = next;
                self.lines_dirty = true;
                return;
            }
        }
        const idx: u64 = @intCast(self.entries.items.len);
        self.entries.append(self.allocator, newEntry(self.allocator, .Assistant, src)) catch @panic("out of memory");
        self.active_entry = idx;
        self.lines_dirty = true;
    }

    fn closeAssistantEntry(self: *UiState) void {
        if (self.active_entry) |idx| {
            const i: usize = @intCast(idx);
            if (i < self.entries.items.len) {
                if (self.entries.items[i].kind == .Assistant and
                    self.entries.items[i].text.len == 0 and
                    i + 1 == self.entries.items.len)
                {
                    const dropped = self.entries.items[i];
                    self.entries.items.len = i;
                    freeEntry(self.allocator, dropped);
                }
            }
            self.active_entry = null;
        }
    }

    pub fn onToolPending(self: *UiState, id: []const u8, name: []const u8) void {
        self.finishThinking(true);
        self.closeAssistantEntry();
        var i = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            const entry = self.entries.items[i];
            if (entry.kind == .Tool and entry.pending and std.mem.eql(u8, entry.id, id)) return;
        }
        self.entries.append(self.allocator, .{
            .kind = .Tool,
            .text = "",
            .id = dupeString(self.allocator, id),
            .name = dupeString(self.allocator, name),
            .summary = "",
            .status = .Running,
            .pending = true,
            .expanded = false,
        }) catch @panic("out of memory");
        self.lines_dirty = true;
        self.follow_tail = true;
        if (self.active_thinking != null) self.active_thinking = null;
    }

    pub fn onToolCall(self: *UiState, id: []const u8, name: []const u8, summary: []const u8, invocation_id: []const u8) void {
        self.finishThinking(true);
        self.closeAssistantEntry();
        var i = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            const entry = &self.entries.items[i];
            if (entry.kind == .Tool and entry.pending and std.mem.eql(u8, entry.id, id)) {
                if (name.len > 0) {
                    const old_name = entry.name;
                    entry.name = dupeString(self.allocator, name);
                    self.allocator.free(old_name);
                }
                const old_summary = entry.summary;
                entry.summary = dupeString(self.allocator, summary);
                self.allocator.free(old_summary);
                const old_invocation_id = entry.invocation_id;
                entry.invocation_id = dupeString(self.allocator, invocation_id);
                self.allocator.free(old_invocation_id);
                entry.status = .Running;
                entry.pending = false;
                self.lines_dirty = true;
                self.follow_tail = true;
                return;
            }
        }
        self.entries.append(self.allocator, .{
            .kind = .Tool,
            .text = "",
            .id = dupeString(self.allocator, id),
            .name = dupeString(self.allocator, name),
            .summary = dupeString(self.allocator, summary),
            .invocation_id = dupeString(self.allocator, invocation_id),
            .status = .Running,
            .expanded = false,
        }) catch @panic("out of memory");
        self.lines_dirty = true;
        self.follow_tail = true;
        if (self.active_thinking != null) self.active_thinking = null;
    }

    pub fn onToolResult(
        self: *UiState,
        id: []const u8,
        name: []const u8,
        is_error: bool,
        src: []const u8,
        output: []const u8,
        annotation: []const u8,
    ) void {
        self.repaint = true;
        self.finishThinking(true);
        const status: BlockStatus = if (is_error) .Error else .Ok;
        var found: ?usize = null;
        var i = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            if (self.entries.items[i].kind == .Tool and std.mem.eql(u8, self.entries.items[i].id, id)) {
                found = i;
                break;
            }
        }
        if (found) |fi| {
            const old_text = self.entries.items[fi].text;
            const old_output = self.entries.items[fi].output;
            const old_annotation = self.entries.items[fi].annotation;
            self.entries.items[fi].text = dupeString(self.allocator, src);
            self.entries.items[fi].output = dupeString(self.allocator, output);
            self.entries.items[fi].annotation = dupeString(self.allocator, annotation);
            self.allocator.free(old_text);
            self.allocator.free(old_output);
            self.allocator.free(old_annotation);
            self.entries.items[fi].status = status;
            self.entries.items[fi].expanded = false;
        } else {
            self.entries.append(self.allocator, .{
                .kind = .Tool,
                .text = dupeString(self.allocator, src),
                .id = dupeString(self.allocator, id),
                .name = dupeString(self.allocator, name),
                .summary = dupeString(self.allocator, name),
                .output = dupeString(self.allocator, output),
                .annotation = dupeString(self.allocator, annotation),
                .status = status,
                .expanded = false,
            }) catch @panic("out of memory");
        }
        self.lines_dirty = true;
        self.follow_tail = true;
    }

    pub fn onToolSkipped(self: *UiState, id: []const u8, name: []const u8, reason: []const u8) void {
        self.repaint = true;
        self.finishThinking(true);
        var found: ?usize = null;
        var i = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            if (self.entries.items[i].kind == .Tool and std.mem.eql(u8, self.entries.items[i].id, id)) {
                found = i;
                break;
            }
        }
        if (found) |fi| {
            const old_annotation = self.entries.items[fi].annotation;
            self.entries.items[fi].annotation = dupeString(self.allocator, reason);
            self.allocator.free(old_annotation);
            self.entries.items[fi].status = .Error;
            self.entries.items[fi].pending = false;
        } else {
            self.entries.append(self.allocator, .{
                .kind = .Tool,
                .text = "",
                .id = dupeString(self.allocator, id),
                .name = dupeString(self.allocator, name),
                .summary = dupeString(self.allocator, name),
                .annotation = dupeString(self.allocator, reason),
                .status = .Error,
                .pending = false,
                .expanded = false,
            }) catch @panic("out of memory");
        }
        self.lines_dirty = true;
        self.follow_tail = true;
    }

    pub fn onAssistantStart(self: *UiState) void {
        self.finishThinking(true);
        self.active_entry = null;
        const idx: u64 = @intCast(self.entries.items.len);
        self.entries.append(self.allocator, .{
            .kind = .Thinking,
            .text = "",
            .status = .Running,
        }) catch @panic("out of memory");
        self.active_thinking = idx;
        self.lines_dirty = true;
        self.follow_tail = true;
    }

    pub fn onNotice(self: *UiState, src: []const u8) void {
        _ = self.pushEntry(.System, src);
        self.follow_tail = true;
    }

    pub fn onDone(
        self: *UiState,
        messages: []const provider.Message,
        usage: ?provider.Usage,
        gauge: context.Gauge,
    ) void {
        self.finishThinking(true);
        self.session.finishTurn(messages, usage, gauge) catch @panic("out of memory");
        self.active_entry = null;
        self.active_thinking = null;
        self.turn_start = null;
        self.busy = false;
        self.prompt.locked = false;
        self.clampFocus();
        self.lines_dirty = true;
        self.retireFinishedTodos();
        self.refreshHint();
        _ = self.offerPlanRevision();
    }

    pub fn onCompacted(
        self: *UiState,
        messages: []const provider.Message,
        usage: ?provider.Usage,
        gauge: context.Gauge,
    ) void {
        self.session.finishTurn(messages, usage, gauge) catch @panic("out of memory");
        self.active_entry = null;
        self.active_thinking = null;
        self.turn_start = null;
        self.busy = false;
        self.prompt.locked = false;
        self.clampFocus();
        self.lines_dirty = true;
        self.refreshHint();
    }

    pub fn onCompactFailed(self: *UiState, message: []const u8) void {
        self.active_entry = null;
        self.active_thinking = null;
        self.turn_start = null;
        self.busy = false;
        self.prompt.locked = false;
        const text = fmtAlloc(self.allocator, "error: {s}", .{message});
        defer self.allocator.free(text);
        _ = self.pushEntry(.Error, text);
        self.clampFocus();
        self.follow_tail = true;
        self.refreshHint();
    }

    pub fn onCompactionStarted(self: *UiState, before_tokens: u64, context_window: u64) void {
        const text = fmtAlloc(self.allocator, "compacting context: {d} / {d} tokens", .{ before_tokens, context_window });
        defer self.allocator.free(text);
        _ = self.pushEntry(.System, text);
        self.follow_tail = true;
    }

    pub fn onCompactionDone(
        self: *UiState,
        before_tokens: u64,
        after_tokens: u64,
        context_window: u64,
        summary: []const u8,
    ) void {
        _ = context_window;
        _ = summary;
        const text = fmtAlloc(self.allocator, "compacted context: {d} -> {d} tokens", .{ before_tokens, after_tokens });
        defer self.allocator.free(text);
        _ = self.pushEntry(.System, text);
        self.follow_tail = true;
    }

    pub fn onFailed(self: *UiState, message: []const u8) void {
        if (self.turn_start) |start| {
            const s_idx: usize = @intCast(start);
            if (s_idx < self.entries.items.len) {
                self.keepActiveTaskEntriesFrom(s_idx + 1);
                self.lines_dirty = true;
            }
        }
        self.active_entry = null;
        self.active_thinking = null;
        self.turn_start = null;
        self.session.rollbackUser();
        self.busy = false;
        self.prompt.locked = false;
        const text = fmtAlloc(self.allocator, "error: {s}", .{message});
        defer self.allocator.free(text);
        _ = self.pushEntry(.Error, text);
        self.clampFocus();
        self.follow_tail = true;
        self.refreshHint();
    }

    pub fn showUsage(self: *UiState) void {
        const line = self.session.usageLine() catch "";
        defer self.allocator.free(line);
        _ = self.pushEntry(.System, line);
        self.follow_tail = true;
    }

    pub fn clearConversation(self: *UiState) void {
        self.repaint = true;
        self.session.clear();
        self.keepActiveTaskEntriesFrom(0);
        self.resetLineCache();
        self.lines_dirty = true;
        self.active_entry = null;
        self.active_thinking = null;
        self.focused_block = null;
        self.turn_start = null;
        self.scroll = 0;
        self.follow_tail = true;
        self.todos.clear();
        self.todos_hidden = false;
        self.plan_form.reset();
        self.plan.reset();
        if (self.mode == .plan) self.plan.allocatePath(self.plan_io, self.state_dir);
        _ = self.pushEntry(.System, "Conversation history cleared.");
        self.refreshHint();
    }

    /// Toggle build and plan modes. Switching to build keeps the plan path
    /// and revision but stops injecting the plan prompt and hides the form.
    pub fn togglePlanMode(self: *UiState) void {
        if (self.mode == .plan) {
            self.mode = .build;
            self.plan_form.reset();
            self.refreshHint();
            self.onNotice(plan.PLAN_ENDED);
        } else {
            self.mode = .plan;
            self.plan.allocatePath(self.plan_io, self.state_dir);
            self.refreshHint();
            if (self.plan.path()) |path| {
                const line = fmtAlloc(self.allocator, "plan mode on ({s})", .{path});
                defer self.allocator.free(line);
                self.onNotice(line);
            }
        }
        self.repaint = true;
    }

    pub fn activePlanPath(self: *const UiState) ?[]const u8 {
        if (self.mode != .plan) return null;
        return self.plan.path();
    }

    pub fn dismissPlanForm(self: *UiState) void {
        if (!self.plan_form.hide()) return;
        self.onNotice("Plan · Ctrl+G");
        self.repaint = true;
    }

    pub fn togglePlanForm(self: *UiState) bool {
        if (!self.plan.isReady()) return false;
        if (self.plan_form.isVisible()) {
            self.dismissPlanForm();
        } else {
            self.plan_form.onPlanReady();
            self.repaint = true;
        }
        return true;
    }

    /// Read the plan file after a successful turn and offer a new revision.
    pub fn offerPlanRevision(self: *UiState) bool {
        if (self.mode != .plan) return false;
        const path = self.plan.path() orelse return false;
        const io = self.plan_io orelse return false;
        const content = plan.readFile(self.allocator, io, path) catch return false;
        defer self.allocator.free(content);
        if (!self.plan.offer(content)) return false;
        const shown_path = self.plan.path() orelse "";
        const entry = Entry{
            .kind = .Plan,
            .text = dupeString(self.allocator, content),
            .name = dupeString(self.allocator, shown_path),
        };
        self.entries.append(self.allocator, entry) catch @panic("out of memory");
        self.lines_dirty = true;
        self.repaint = true;
        self.follow_tail = true;
        self.plan_form.onPlanReady();
        return true;
    }

    pub fn scrollBy(self: *UiState, delta: i64) void {
        self.repaint = true;
        const view_h: u64 = @intCast(self.view_h);
        const total: u64 = @intCast(self.lines.items.len);
        const max_off: u64 = if (total > view_h) total - view_h else 0;
        const cur: u64 = if (self.follow_tail)
            max_off
        else if (self.scroll > max_off)
            max_off
        else
            self.scroll;
        const target: i64 = @as(i64, @intCast(cur)) + delta;
        const clamped: u64 = if (target <= 0)
            0
        else if (target >= @as(i64, @intCast(max_off)))
            max_off
        else
            @intCast(target);
        self.scroll = clamped;
        self.follow_tail = clamped >= max_off;
    }

    pub fn scrollPage(self: *UiState, direction: i64) void {
        const view_h: u64 = @intCast(self.view_h);
        const step: i64 = if (view_h > 1) @intCast(view_h - 1) else 1;
        self.scrollBy(direction * step);
    }

    pub fn hitBlock(self: *const UiState, row: u64) ?u64 {
        if (row >= @as(u64, self.view_h)) return null;
        const idx = self.scroll + row;
        if (idx >= @as(u64, @intCast(self.lines.items.len))) return null;
        return self.lines.items[@intCast(idx)].block;
    }

    pub fn blockExpandable(self: *const UiState, idx: u64) bool {
        if (idx >= @as(u64, @intCast(self.entries.items.len))) return false;
        const e = self.entries.items[@intCast(idx)];
        if (!isBlockKind(e.kind)) return false;
        if (e.body_rows > COLLAPSED_ROWS) return true;
        if (!self.live_tasks) return false;
        const cap: u64 = @intCast(@max(self.live_lines, 1));
        return e.live_total > cap;
    }

    pub fn toggleBlock(self: *UiState, idx: u64) bool {
        if (!self.blockExpandable(idx)) return false;
        const e = &self.entries.items[@intCast(idx)];
        e.expanded = !e.expanded;
        self.lines_dirty = true;
        self.repaint = true;
        return true;
    }

    pub fn cycleFocus(self: *UiState, direction: i64) bool {
        var blocks: std.ArrayList(u64) = .empty;
        defer blocks.deinit(self.allocator);
        for (self.entries.items, 0..) |e, i| {
            if (isBlockKind(e.kind)) {
                blocks.append(self.allocator, @intCast(i)) catch @panic("out of memory");
            }
        }
        if (blocks.items.len == 0) {
            if (self.focused_block != null) {
                self.focused_block = null;
                return true;
            }
            return false;
        }
        var cur_pos: ?u64 = null;
        if (self.focused_block) |f| {
            for (blocks.items, 0..) |b, i| {
                if (b == f) {
                    cur_pos = @intCast(i);
                    break;
                }
            }
        }
        const n: u64 = @intCast(blocks.items.len);
        var next_pos: u64 = 0;
        if (direction >= 0) {
            if (cur_pos) |pos| {
                next_pos = if (pos + 1 >= n) 0 else pos + 1;
            } else {
                next_pos = 0;
            }
        } else {
            if (cur_pos) |pos| {
                next_pos = if (pos == 0) n - 1 else pos - 1;
            } else {
                next_pos = n - 1;
            }
        }
        const target = blocks.items[@intCast(next_pos)];
        if (self.focused_block) |f| {
            if (f == target) return false;
        }
        self.focused_block = target;
        return true;
    }

    pub fn toggleFocusedBlock(self: *UiState) bool {
        var target: ?u64 = null;
        if (self.focused_block) |idx| {
            const i: usize = @intCast(idx);
            if (i < self.entries.items.len and isBlockKind(self.entries.items[i].kind)) {
                target = idx;
            } else {
                target = latestBlock(self);
            }
        } else {
            target = latestBlock(self);
        }
        if (target) |idx| return self.toggleBlock(idx);
        return false;
    }

    fn onBackgroundTaskResult(self: *UiState, m: anytype) void {
        if (!m.deliver) {
            self.onNotice(m.message);
            return;
        }
        if (self.background_inject_fn) |f| {
            if (f(self.background_inject_ctx, m.message)) {
                self.onNotice(m.message);
                return;
            }
        }
        if (!self.busy and self.send_request_fn != null) {
            if (self.startBackgroundTurn(m.message)) return;
        }
        if (self.busy) {
            const copy = dupeString(self.allocator, m.message);
            self.pending_background.append(self.allocator, copy) catch self.allocator.free(copy);
            return;
        }
        self.onNotice(m.message);
    }

    fn startBackgroundTurn(self: *UiState, text: []const u8) bool {
        const req = self.startTurn(text);
        if (self.send_request_fn) |f| {
            if (f(self.send_request_ctx, req)) return true;
        }
        req.deinit(self.allocator);
        self.onFailed("chat worker is not running");
        return false;
    }

    fn promotePendingBackground(self: *UiState) void {
        if (self.busy or self.pending_background.items.len == 0) return;
        if (self.send_request_fn == null) return;
        const msg = self.pending_background.orderedRemove(0);
        defer self.allocator.free(msg);
        _ = self.startBackgroundTurn(msg);
    }

    pub fn onMsg(self: *UiState, msg: UiMsg) tui.Action {
        switch (msg) {
            .ThinkingDelta => |m| self.onThinkingDelta(m.text),
            .Delta => |m| self.onDelta(m.text),
            .ToolPending => |m| self.onToolPending(m.id, m.name),
            .ToolCall => |m| self.onToolCall(m.id, m.name, m.summary, m.invocation_id),
            .ToolResult => |m| self.onToolResult(m.id, m.name, m.is_error, m.text, m.output, m.annotation),
            .ToolSkipped => |m| self.onToolSkipped(m.id, m.name, m.reason),
            .TodoList => |m| self.onTodoList(m.items),
            .PermissionRequest => |m| self.onPermissionRequestTask(m.tool, m.scopes, m.label, m.id, m.task_id),
            .TaskStatus => |m| {
                const info = tasks.TaskInfo{
                    .id = m.id,
                    .description = m.description,
                    .subagent_type = m.subagent_type,
                    .model_spec = m.model_spec,
                    .status = m.status,
                    .background = m.background,
                    .movable = m.movable,
                    .stats = m.stats,
                    .created_at = 0,
                    .started_at = m.started_at,
                    .finished_at = m.finished_at,
                    .duration_ns = m.duration_ns,
                    .result_text = null,
                    .is_error = m.is_error,
                    .saved = false,
                    .invocation_id = m.invocation_id,
                };
                self.task_ui.updateStatus(info);
                switch (m.status) {
                    .cancelled, .done, .@"error" => self.dropTaskPermission(m.id),
                    else => {},
                }
                self.lines_dirty = true;
                self.refreshHint();
                self.repaint = true;
            },
            .TaskAgentEvent => |m| {
                self.task_ui.onAgentEvent(m.task_id, m.description, m.kind, m.id, m.name, m.text, m.output, m.annotation, m.is_error);
                self.lines_dirty = true;
                self.repaint = true;
            },
            .BackgroundTaskResult => |m| self.onBackgroundTaskResult(m),
            .AssistantStart => self.onAssistantStart(),
            .Notice => |m| self.onNotice(m.text),
            .Done => |m| self.onDone(m.messages, m.usage, m.gauge),
            .Failed => |m| self.onFailed(m.message),
            .Compacted => |m| self.onCompacted(m.messages, m.usage, m.gauge),
            .CompactFailed => |m| self.onCompactFailed(m.message),
            .CompactionStarted => |m| self.onCompactionStarted(m.before_tokens, m.context_window),
            .CompactionDone => |m| self.onCompactionDone(m.before_tokens, m.after_tokens, m.context_window, m.summary),
        }
        if (!self.busy) self.promotePendingBackground();
        return .Redraw;
    }
};

/// Free-function entry point mirroring Blood's `haha.ui.on_msg`.
pub fn onMsg(s: *UiState, msg: UiMsg) tui.Action {
    return s.onMsg(msg);
}

// ============================================================================
// Constants and small helpers
// ============================================================================

const COLLAPSED_ROWS: u64 = 3;
const SPINNER_TICK_NS: u64 = 80_000_000;

fn dupeString(allocator: std.mem.Allocator, s: []const u8) []const u8 {
    return allocator.dupe(u8, s) catch @panic("out of memory");
}

fn fmtAlloc(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) []u8 {
    return std.fmt.allocPrint(allocator, fmt, args) catch @panic("out of memory");
}

fn concatText(allocator: std.mem.Allocator, a: []const u8, b: []const u8) []const u8 {
    if (a.len == 0) return dupeString(allocator, b);
    if (b.len == 0) return a;
    const out = allocator.alloc(u8, a.len + b.len) catch @panic("out of memory");
    @memcpy(out[0..a.len], a);
    @memcpy(out[a.len..], b);
    return out;
}

fn cloneMessagesFallible(allocator: std.mem.Allocator, messages: []const provider.Message) ![]const provider.Message {
    const out = try allocator.alloc(provider.Message, messages.len);
    var cloned: usize = 0;
    errdefer {
        for (out[0..cloned]) |message| message.deinit(allocator);
        allocator.free(out);
    }
    while (cloned < messages.len) : (cloned += 1) {
        out[cloned] = try messages[cloned].clone(allocator);
    }
    return out;
}

fn cloneMessages(allocator: std.mem.Allocator, messages: []const provider.Message) []const provider.Message {
    return cloneMessagesFallible(allocator, messages) catch @panic("out of memory");
}

fn freeEntry(allocator: std.mem.Allocator, entry: Entry) void {
    allocator.free(entry.text);
    allocator.free(entry.id);
    allocator.free(entry.name);
    allocator.free(entry.summary);
    allocator.free(entry.invocation_id);
    allocator.free(entry.output);
    allocator.free(entry.annotation);
}

fn buildPromptHint(allocator: std.mem.Allocator, model_spec: []const u8, sess: *session.Session) []u8 {
    const usage = sess.usageLine() catch "";
    defer sess.allocator.free(usage);
    return fmtAlloc(allocator, "{s} · {s}", .{ model_spec, usage });
}

fn newEntry(allocator: std.mem.Allocator, kind: EntryKind, src: []const u8) Entry {
    return .{
        .kind = kind,
        .text = dupeString(allocator, src),
    };
}

fn isBlockKind(kind: EntryKind) bool {
    return switch (kind) {
        .Tool, .Thinking => true,
        else => false,
    };
}

fn latestBlock(s: *const UiState) ?u64 {
    var i = s.entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = s.entries.items[i];
        if (e.kind == .Tool) return @intCast(i);
        if (e.kind == .Thinking and e.text.len != 0) return @intCast(i);
    }
    return null;
}

fn containsIn(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

// ============================================================================
// Line building
// ============================================================================

const BodyRow = struct {
    text: []const u8,
    md: ?markdown.Line = null,
};

const FittedHeader = struct {
    label: []const u8,
    ann: []const u8,
};

fn blankLine() Line {
    return .{ .kind = .Blank };
}

fn entryForOffset(s: *const UiState, offset: u64) ?u64 {
    var found: ?u64 = null;
    const n = s.entry_starts.items.len;
    const chunks: u64 = if (n > 0) @intCast(n - 1) else 0;
    var i: u64 = 0;
    while (i < chunks) : (i += 1) {
        if (s.entry_starts.items[@intCast(i)] <= offset) {
            found = i;
        } else {
            break;
        }
    }
    return found;
}

fn ensureLines(s: *UiState, width: u16, method: textlib.WidthMethod) void {
    if (!s.lines_dirty and s.lines_width == width) return;
    var anchor_entry: ?u64 = null;
    var anchor_row: u64 = 0;
    if (s.scroll < @as(u64, @intCast(s.lines.items.len))) {
        if (entryForOffset(s, s.scroll)) |e| {
            anchor_entry = e;
            anchor_row = s.scroll - s.entry_starts.items[@intCast(e)];
        }
    }
    s.resetLineCache();
    s.lines_width = width;
    s.lines_dirty = false;
    const la = s.line_arena.allocator();
    const w: u64 = @intCast(width);
    const body_w: u64 = if (w > 2) w - 2 else 1;
    for (s.entries.items, 0..) |*entry, idx_usize| {
        const idx: u64 = @intCast(idx_usize);
        s.entry_starts.append(la, @intCast(s.lines.items.len)) catch @panic("out of memory");
        if (idx > 0) {
            s.lines.append(la, blankLine()) catch @panic("out of memory");
        }
        switch (entry.kind) {
            .User => appendEntry(la, &s.lines, .User, "› ", entry.text, w, method),
            .Assistant => {
                if (entry.text.len != 0) {
                    appendAssistant(la, &s.lines, entry.text, w, method);
                }
            },
            .Plan => {
                if (entry.text.len != 0) {
                    appendMarkdownEntry(la, &s.lines, .Plan, "plan> ", entry.text, w, method);
                }
            },
            .Thinking => {
                const total = appendThinkingBlock(
                    la,
                    &s.lines,
                    idx,
                    entry.text,
                    entry.status,
                    entry.expanded,
                    w,
                    body_w,
                    method,
                );
                entry.body_rows = total;
            },
            .Tool => {
                entry.live_total = 0;
                const total = appendToolBlock(
                    la,
                    &s.lines,
                    idx,
                    entry.status,
                    entry.name,
                    entry.summary,
                    entry.expanded,
                    entry.output,
                    entry.annotation,
                    w,
                    body_w,
                    method,
                );
                entry.body_rows = total;
                if (s.live_tasks) {
                    if (s.task_ui.viewForInvocation(entry.invocation_id)) |view| {
                        if (view.status == .running or view.status == .queued) {
                            entry.live_total = view.entries.items.len;
                            appendTaskLiveRows(la, &s.lines, idx, view.entries.items, entry.expanded, s.live_lines, w, method);
                        }
                    }
                }
            },
            .System => appendEntry(la, &s.lines, .System, "", entry.text, w, method),
            .Error => appendEntry(la, &s.lines, .Error, "", entry.text, w, method),
            .Blank => s.lines.append(la, blankLine()) catch @panic("out of memory"),
        }
    }
    s.entry_starts.append(la, @intCast(s.lines.items.len)) catch @panic("out of memory");
    if (anchor_entry) |e| {
        const ei: usize = @intCast(e);
        if (ei + 1 < s.entry_starts.items.len) {
            const start = s.entry_starts.items[ei];
            const height = s.entry_starts.items[ei + 1] - start;
            const row: u64 = if (height == 0)
                0
            else if (anchor_row >= height)
                height - 1
            else
                anchor_row;
            s.scroll = start + row;
        }
    }
}

fn sanitizeLiveLine(allocator: std.mem.Allocator, src: []const u8) []const u8 {
    const safe = textlib.sanitize(allocator, src) catch @panic("out of memory");
    const out = allocator.alloc(u8, safe.len) catch @panic("out of memory");
    var n: usize = 0;
    var prev_space = false;
    for (safe) |b| {
        const is_space = b == ' ' or b == '\t' or b == '\n' or b == '\r';
        if (is_space) {
            if (n > 0 and !prev_space) {
                out[n] = ' ';
                n += 1;
            }
            prev_space = true;
        } else {
            out[n] = b;
            n += 1;
            prev_space = false;
        }
    }
    while (n > 0 and out[n - 1] == ' ') n -= 1;
    return out[0..n];
}

fn appendLiveRow(
    allocator: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    kind: LineKind,
    block: ?u64,
    prefix: []const u8,
    raw: []const u8,
    width: u64,
    method: textlib.WidthMethod,
) void {
    const clean = sanitizeLiveLine(allocator, raw);
    const prefix_w = textlib.strWidthWith(prefix, method);
    const avail: u64 = if (width > prefix_w) width - prefix_w else 1;
    const fitted = fitText(allocator, clean, avail, method);
    lines.append(allocator, .{
        .kind = kind,
        .block = block,
        .prefix = prefix,
        .text = fitted,
    }) catch @panic("out of memory");
}

fn liveEntryRow(allocator: std.mem.Allocator, entry: task_ui.Entry) []const u8 {
    return switch (entry.kind) {
        .text => fmtAlloc(allocator, "assistant> {s}", .{entry.text}),
        .thinking => fmtAlloc(allocator, "thinking> {s}", .{entry.text}),
        .notice => fmtAlloc(allocator, "· {s}", .{entry.text}),
        .tool => blk: {
            const label: []const u8 = if (entry.status == .err) "tool!> " else "tool> ";
            const body: []const u8 = if (entry.summary.len > 0)
                (if (entry.name.len > 0)
                    fmtAlloc(allocator, "{s} {s}", .{ entry.name, entry.summary })
                else
                    entry.summary)
            else if (entry.name.len > 0)
                entry.name
            else
                entry.text;
            break :blk fmtAlloc(allocator, "{s}{s}", .{ label, body });
        },
    };
}

fn appendTaskLiveRows(
    allocator: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    block: u64,
    entries: []const task_ui.Entry,
    expanded: bool,
    live_lines: u32,
    width: u64,
    method: textlib.WidthMethod,
) void {
    if (entries.len == 0) return;
    const cap: usize = @intCast(@max(live_lines, 1));
    const show_all = expanded or entries.len <= cap;
    const start: usize = if (show_all) 0 else entries.len - cap;
    for (entries[start..]) |entry| {
        const raw = liveEntryRow(allocator, entry);
        appendLiveRow(allocator, lines, .ToolBody, block, "  ", raw, width, method);
    }
    if (!show_all) {
        const raw = fmtAlloc(allocator, "… {d} more steps · Ctrl+O expands", .{entries.len - cap});
        appendLiveRow(allocator, lines, .ToolFooter, block, "  ", raw, width, method);
    }
}

fn spaces(allocator: std.mem.Allocator, n: u64) []const u8 {
    const len: usize = @intCast(n);
    const out = allocator.alloc(u8, len) catch @panic("out of memory");
    @memset(out, ' ');
    return out;
}

fn fitText(allocator: std.mem.Allocator, src: []const u8, width: u64, method: textlib.WidthMethod) []const u8 {
    if (width == 0) return "";
    if (textlib.strWidthWith(src, method) <= width) return src;
    const head = textlib.fitWith(src, width, .Right, method);
    const head_w = textlib.strWidthWith(head, method);
    if (head_w + 1 <= width) {
        return fmtAlloc(allocator, "{s}…", .{head});
    }
    return head;
}

fn appendEntry(
    allocator: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    kind: LineKind,
    label: []const u8,
    src: []const u8,
    width: u64,
    method: textlib.WidthMethod,
) void {
    const safe = textlib.sanitize(allocator, src) catch @panic("out of memory");
    const label_w = textlib.strWidthWith(label, method);
    const content_w: u64 = if (width > label_w) width - label_w else 1;
    const indent = spaces(allocator, label_w);
    var at: u64 = 0;
    var first = true;
    while (true) {
        const line = textlib.nextWrappedLineWith(safe, content_w, &at, method);
        const piece = dupeString(allocator, line);
        const prefix: []const u8 = if (first) label else indent;
        lines.append(allocator, .{
            .kind = kind,
            .prefix = prefix,
            .text = piece,
        }) catch @panic("out of memory");
        first = false;
        if (at > @as(u64, @intCast(safe.len))) break;
    }
}

fn sharesLineWithPrefix(kind: markdown.LineKind) bool {
    return switch (kind) {
        .Paragraph, .Heading, .ListItem, .Blank => true,
        else => false,
    };
}

fn appendAssistant(
    allocator: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    src: []const u8,
    width: u64,
    method: textlib.WidthMethod,
) void {
    appendMarkdownEntry(allocator, lines, .Assistant, "● ", src, width, method);
}

fn appendMarkdownEntry(
    allocator: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    kind: LineKind,
    label: []const u8,
    src: []const u8,
    width: u64,
    method: textlib.WidthMethod,
) void {
    const label_w = textlib.strWidthWith(label, method);
    const content_w: u64 = if (width > label_w) width - label_w else 1;
    const indent = spaces(allocator, label_w);
    const safe = textlib.sanitize(allocator, src) catch @panic("out of memory");
    const md_lines = markdown.render(allocator, safe, content_w, method) catch @panic("out of memory");
    if (md_lines.len == 0) {
        const row_md = markdown.Line.blank();
        lines.append(allocator, .{
            .kind = kind,
            .prefix = label,
            .text = "",
            .md = row_md,
        }) catch @panic("out of memory");
        return;
    }
    const inline_first = sharesLineWithPrefix(md_lines[0].kind);
    if (!inline_first) {
        const leader_md = markdown.Line.blank();
        lines.append(allocator, .{
            .kind = kind,
            .prefix = label,
            .text = "",
            .md = leader_md,
        }) catch @panic("out of memory");
    }
    for (md_lines, 0..) |md_line, i| {
        const prefix: []const u8 = if (i == 0 and inline_first) label else indent;
        const plain = markdown.plainText(allocator, md_line) catch @panic("out of memory");
        lines.append(allocator, .{
            .kind = kind,
            .prefix = prefix,
            .text = plain,
            .md = md_line,
        }) catch @panic("out of memory");
    }
}

fn trimEndNewlines(allocator: std.mem.Allocator, src: []const u8) []const u8 {
    var end = src.len;
    while (end > 0) {
        const b = src[end - 1];
        if (b == '\n' or b == '\r') {
            end -= 1;
        } else {
            break;
        }
    }
    if (end == src.len) return dupeString(allocator, src);
    return dupeString(allocator, src[0..end]);
}

fn wrapBody(
    allocator: std.mem.Allocator,
    src: []const u8,
    width: u64,
    method: textlib.WidthMethod,
) []const []const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    const safe = textlib.sanitize(allocator, src) catch @panic("out of memory");
    const body = trimEndNewlines(allocator, safe);
    if (body.len == 0) return rows.items;
    var at: u64 = 0;
    while (true) {
        const line = textlib.nextWrappedLineWith(body, width, &at, method);
        const piece = dupeString(allocator, line);
        rows.append(allocator, piece) catch @panic("out of memory");
        if (at > @as(u64, @intCast(body.len))) break;
    }
    return rows.items;
}

fn fitBlockHeader(
    allocator: std.mem.Allocator,
    label: []const u8,
    annotation: []const u8,
    width: u64,
    method: textlib.WidthMethod,
) FittedHeader {
    const maxw: u64 = if (width > 2) width - 2 else 1;
    const ann_w: u64 = if (annotation.len == 0) 0 else textlib.strWidthWith(annotation, method) + 1;
    const label_budget: u64 = if (maxw > ann_w) maxw - ann_w else maxw;
    const fitted_label = fitText(allocator, label, label_budget, method);
    const used = textlib.strWidthWith(fitted_label, method);
    var fitted_ann: []const u8 = "";
    if (annotation.len != 0) {
        if (used + 1 < maxw) {
            const avail: u64 = maxw - used - 1;
            fitted_ann = fitText(allocator, annotation, avail, method);
        }
    }
    return .{ .label = fitted_label, .ann = fitted_ann };
}

fn makeFooter(
    allocator: std.mem.Allocator,
    start: u64,
    end: u64,
    total: u64,
    tail: []const u8,
    width: u64,
    method: textlib.WidthMethod,
) []const u8 {
    const full = fmtAlloc(allocator, "... {d}-{d} of {d} · {s}", .{ start, end, total, tail });
    const avail: u64 = if (width > 2) width - 2 else 1;
    return fitText(allocator, full, avail, method);
}

fn appendBodyWindow(
    allocator: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    idx: u64,
    rows: []const BodyRow,
    total: u64,
    expanded: bool,
    body_kind: LineKind,
    footer_kind: LineKind,
    width: u64,
    method: textlib.WidthMethod,
) void {
    if (total == 0) return;
    var start: u64 = 0;
    var end: u64 = total;
    var footer: []const u8 = "";
    if (expanded) {
        if (total > COLLAPSED_ROWS) {
            footer = makeFooter(allocator, 1, total, total, "click collapses", width, method);
        }
    } else if (total > COLLAPSED_ROWS) {
        if (footer_kind == .ThinkingFooter) {
            start = total - COLLAPSED_ROWS;
        } else {
            end = COLLAPSED_ROWS;
        }
        footer = makeFooter(allocator, start + 1, end, total, "click expands", width, method);
    }
    var i = start;
    while (i < end and i < total) : (i += 1) {
        const row = rows[@intCast(i)];
        lines.append(allocator, .{
            .kind = body_kind,
            .block = idx,
            .prefix = "  ",
            .text = row.text,
            .md = row.md,
        }) catch @panic("out of memory");
    }
    if (footer.len != 0) {
        lines.append(allocator, .{
            .kind = footer_kind,
            .block = idx,
            .prefix = "  ",
            .text = footer,
        }) catch @panic("out of memory");
    }
}

fn appendToolBlock(
    allocator: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    idx: u64,
    status: BlockStatus,
    name: []const u8,
    summary: []const u8,
    expanded: bool,
    output: []const u8,
    annotation: []const u8,
    width: u64,
    body_w: u64,
    method: textlib.WidthMethod,
) u64 {
    const label: []const u8 = if (summary.len == 0)
        fmtAlloc(allocator, "{s}>", .{name})
    else
        fmtAlloc(allocator, "{s}> {s}", .{ name, summary });
    const ann: []const u8 = if (annotation.len == 0) "" else fmtAlloc(allocator, "({s})", .{annotation});
    const fitted = fitBlockHeader(allocator, label, ann, width, method);
    lines.append(allocator, .{
        .kind = .ToolHeader,
        .block = idx,
        .status = status,
        .prefix = "",
        .text = fitted.label,
        .annotation = fitted.ann,
    }) catch @panic("out of memory");
    const raw_rows = wrapBody(allocator, output, body_w, method);
    var rows: std.ArrayList(BodyRow) = .empty;
    for (raw_rows) |row| {
        rows.append(allocator, .{ .text = row, .md = null }) catch @panic("out of memory");
    }
    const total: u64 = @intCast(rows.items.len);
    appendBodyWindow(
        allocator,
        lines,
        idx,
        rows.items,
        total,
        expanded,
        .ToolBody,
        .ToolFooter,
        width,
        method,
    );
    return total;
}

fn appendThinkingBlock(
    allocator: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    idx: u64,
    src: []const u8,
    status: BlockStatus,
    expanded: bool,
    width: u64,
    body_w: u64,
    method: textlib.WidthMethod,
) u64 {
    const safe = textlib.sanitize(allocator, src) catch @panic("out of memory");
    const md_lines = markdown.render(allocator, safe, body_w, method) catch @panic("out of memory");
    var rows: std.ArrayList(BodyRow) = .empty;
    for (md_lines) |md_line| {
        const plain = markdown.plainText(allocator, md_line) catch @panic("out of memory");
        rows.append(allocator, .{ .text = plain, .md = md_line }) catch @panic("out of memory");
    }
    const total: u64 = @intCast(rows.items.len);
    var annotation: []const u8 = "";
    if (total == 0) {
        if (status == .Running) annotation = "thinking...";
    } else {
        annotation = fmtAlloc(allocator, "({d} lines)", .{total});
    }
    const fitted = fitBlockHeader(allocator, "thinking>", annotation, width, method);
    lines.append(allocator, .{
        .kind = .ThinkingHeader,
        .block = idx,
        .status = status,
        .prefix = "",
        .text = fitted.label,
        .annotation = fitted.ann,
    }) catch @panic("out of memory");
    appendBodyWindow(
        allocator,
        lines,
        idx,
        rows.items,
        total,
        expanded,
        .ThinkingBody,
        .ThinkingFooter,
        width,
        method,
    );
    return total;
}

fn updateScroll(s: *UiState, view_h: u16) void {
    s.view_h = view_h;
    const total: u64 = @intCast(s.lines.items.len);
    const vh: u64 = @intCast(view_h);
    const max_off: u64 = if (total > vh) total - vh else 0;
    if (s.follow_tail) {
        s.scroll = max_off;
    } else if (s.scroll >= max_off) {
        s.scroll = max_off;
        s.follow_tail = true;
    }
}

// ============================================================================
// Styles
// ============================================================================

fn markdownToneInk(tone: syntax.Tone) tui.Ink {
    return switch (tone) {
        .Keyword => .{ .Code = .{ .tok = .Keyword } },
        .Type => .{ .Code = .{ .tok = .Type } },
        .Function => .{ .Code = .{ .tok = .Type } },
        .StringLit => .{ .Code = .{ .tok = .Str } },
        .Comment => .{ .Code = .{ .tok = .Comment } },
        .Number => .{ .Code = .{ .tok = .Literal } },
        .Constant => .{ .Code = .{ .tok = .Literal } },
        .Addition => .Ok,
        .Deletion => .Danger,
        .Info => .Link,
        .Plain => .{ .Code = .{ .tok = .Plain } },
        .Space => .{ .Code = .{ .tok = .Plain } },
        .Punctuation => .{ .Code = .{ .tok = .Plain } },
        .Operator => .{ .Code = .{ .tok = .Plain } },
        .Property => .{ .Code = .{ .tok = .Plain } },
        .Parameter => .{ .Code = .{ .tok = .Plain } },
        .Variable => .{ .Code = .{ .tok = .Plain } },
    };
}

pub fn markdownEmphasisStyle(base: vaxis.Style, emphasis: markdown.Emphasis) vaxis.Style {
    if (emphasis.isEmpty()) return base;
    var out = base;
    if (emphasis.bold) out.bold = true;
    if (emphasis.italic) out.italic = true;
    if (emphasis.strike) out.strikethrough = true;
    if (emphasis.underline) out.ul_style = .single;
    return out;
}

pub fn markdownStyleForToken(
    token: markdown.StyleToken,
    emphasis: markdown.Emphasis,
    base: vaxis.Style,
    preserve_base_color: bool,
    th: tui.Theme,
) vaxis.Style {
    _ = preserve_base_color;
    switch (token) {
        .Text => return markdownEmphasisStyle(base, emphasis),
        .Heading => {
            var heading_base = th.title;
            heading_base.bold = true;
            return markdownEmphasisStyle(heading_base, emphasis);
        },
        .InlineCode => {
            var style = markdownEmphasisStyle(base, emphasis);
            style.fg = th.link.fg;
            return style;
        },
        .Highlight => |hit| {
            const ink = markdownToneInk(hit.tone);
            const style = th.ink(ink);
            return markdownEmphasisStyle(style, emphasis);
        },
        .CodeBar => return th.faint,
        .ListMarker => return th.accent,
        .TableBorder => return .{ .fg = th.border.fg },
        .HorizontalRule => return th.faint,
    }
}

// ============================================================================
// Drawing
// ============================================================================

pub fn draw(s: *UiState, win: vaxis.Window, th: tui.Theme, now: u64) void {
    const cols = win.width;
    const rows = win.height;
    const prompt_h = prompt.panelHeight(&s.prompt, rows);
    const perm_h: u16 = if (s.permission) |*perm| permission_ui.panelHeight(perm, cols, rows) else 0;
    const form_h = plan_ui.panelHeight(&s.plan_form, rows, prompt_h +| perm_h);
    const todo_h = todo_ui.panelHeight(s.todos.items, s.todos_hidden, rows, prompt_h +| perm_h +| form_h);
    const view_h: u16 = rows -| prompt_h -| form_h -| todo_h -| perm_h;
    const wrap_w: u16 = if (cols > 2) cols - 2 else 1;
    ensureLines(s, wrap_w, tui.widthMethodFor(win.screen.width_method));
    updateScroll(s, view_h);
    const focused = s.focused_block;
    const transcript = win.child(.{
        .x_off = 1,
        .y_off = 0,
        .width = wrap_w,
        .height = view_h,
    });
    var segs: std.ArrayList(vaxis.Segment) = .empty;
    defer segs.deinit(s.allocator);
    const total: u64 = @intCast(s.lines.items.len);
    const start = s.scroll;
    const end: u64 = if (start >= total)
        total
    else if (total - start > @as(u64, view_h))
        start + @as(u64, view_h)
    else
        total;
    if (s.task_ui.tab_id) |task_id| {
        task_ui.drawTaskTab(&s.task_ui, transcript, th, task_id);
    } else if (s.task_ui.picker_open) {
        const picker_now: i64 = if (s.task_manager) |manager|
            manager.nowSeconds()
        else
            @intCast(now / 1_000_000_000);
        task_ui.drawPicker(&s.task_ui, transcript, th, picker_now);
    } else {
        var i = start;
        while (i < end) : (i += 1) {
            segs.clearRetainingCapacity();
            const row: u16 = @intCast(i - start);
            drawLine(&segs, s.allocator, transcript, row, s.lines.items[@intCast(i)], th, now, focused);
        }
    }
    if (form_h > 0) plan_ui.draw(&s.plan_form, win, th, view_h, form_h);
    if (todo_h > 0) todo_ui.draw(s.todos.items, win, th, view_h + form_h, todo_h);
    if (s.permission) |*perm| permission_ui.draw(perm, win, th, view_h + form_h + todo_h, perm_h);
    prompt.drawAt(&s.prompt, win, th, view_h + form_h + todo_h + perm_h);
}

fn blockIsFocused(line: Line, focused: ?u64) bool {
    if (line.block) |block| {
        if (focused) |f| return block == f;
    }
    return false;
}

fn appendSegment(
    segs: *std.ArrayList(vaxis.Segment),
    allocator: std.mem.Allocator,
    text: []const u8,
    style: vaxis.Style,
) void {
    if (text.len == 0) return;
    segs.append(allocator, .{ .text = text, .style = style }) catch {};
}

fn drawMarkdownLine(
    segs: *std.ArrayList(vaxis.Segment),
    allocator: std.mem.Allocator,
    transcript: vaxis.Window,
    row: u16,
    prefix: []const u8,
    md: markdown.Line,
    base_style: vaxis.Style,
    prefix_style: vaxis.Style,
    fill_bg: ?vaxis.Color,
    th: tui.Theme,
) void {
    var base: vaxis.Style = base_style;
    switch (md.kind) {
        .Heading => {
            base = th.title;
            base.bold = true;
        },
        .Code => {
            base = .{};
        },
        else => {
            base = base_style;
        },
    }
    var effective_prefix = prefix_style;
    if (fill_bg) |bg| effective_prefix.bg = bg;
    if (prefix.len != 0) appendSegment(segs, allocator, prefix, effective_prefix);
    for (md.spans) |sp| {
        var style = markdownStyleForToken(sp.style, sp.emphasis, base, false, th);
        if (fill_bg) |bg| style.bg = bg;
        appendSegment(segs, allocator, sp.text, style);
    }
    tui.printRow(transcript, row, segs.items);
}

fn drawLine(
    segs: *std.ArrayList(vaxis.Segment),
    allocator: std.mem.Allocator,
    transcript: vaxis.Window,
    row: u16,
    line: Line,
    th: tui.Theme,
    now: u64,
    focused: ?u64,
) void {
    switch (line.kind) {
        .Blank => {},
        .User => drawRoleLine(segs, allocator, transcript, row, line, th.accent.fg, th.text.fg),
        .Assistant => {
            if (line.md) |md| {
                const base = vaxis.Style{ .fg = th.text.fg };
                const prefix_style = vaxis.Style{ .fg = th.ok.fg, .bold = true };
                drawMarkdownLine(segs, allocator, transcript, row, line.prefix, md, base, prefix_style, null, th);
            } else {
                drawRoleLine(segs, allocator, transcript, row, line, th.ok.fg, th.text.fg);
            }
        },
        .Plan => {
            if (line.md) |md| {
                const base = vaxis.Style{ .fg = th.text.fg };
                var prefix_style = th.mode_plan;
                prefix_style.bold = true;
                drawMarkdownLine(segs, allocator, transcript, row, line.prefix, md, base, prefix_style, null, th);
            } else {
                drawRoleLine(segs, allocator, transcript, row, line, th.mode_plan.fg, th.text.fg);
            }
        },
        .System => tui.printRow(transcript, row, &.{.{ .text = line.text, .style = .{
            .fg = th.quiet.fg,
            .dim = true,
        } }}),
        .Pending => tui.printRow(transcript, row, &.{.{ .text = line.text, .style = .{
            .fg = th.quiet.fg,
            .italic = true,
        } }}),
        .Error => tui.printRow(transcript, row, &.{.{ .text = line.text, .style = .{
            .fg = th.danger.fg,
        } }}),
        .ToolHeader, .ThinkingHeader => drawBlockHeader(segs, allocator, transcript, row, line, th, now, blockIsFocused(line, focused)),
        .ToolBody => {
            tui.fillRow(transcript, row, .{ .bg = th.block_bg });
            const style = vaxis.Style{ .fg = th.text.fg, .bg = th.block_bg };
            drawStyledLine(segs, allocator, transcript, row, line, style);
        },
        .ThinkingBody => {
            tui.fillRow(transcript, row, .{ .bg = th.block_bg });
            if (line.md) |md| {
                const style = vaxis.Style{ .fg = th.quiet.fg };
                drawMarkdownLine(segs, allocator, transcript, row, line.prefix, md, style, style, th.block_bg, th);
            } else {
                const style = vaxis.Style{ .fg = th.quiet.fg, .bg = th.block_bg };
                drawStyledLine(segs, allocator, transcript, row, line, style);
            }
        },
        .ToolFooter => {
            tui.fillRow(transcript, row, .{ .bg = th.block_bg });
            const style = vaxis.Style{ .fg = th.quiet.fg, .dim = true, .bg = th.block_bg };
            drawStyledLine(segs, allocator, transcript, row, line, style);
        },
        .ThinkingFooter => {
            tui.fillRow(transcript, row, .{ .bg = th.block_bg });
            const style = vaxis.Style{ .fg = th.quiet.fg, .dim = true, .bg = th.block_bg };
            drawStyledLine(segs, allocator, transcript, row, line, style);
        },
    }
}

fn drawStyledLine(
    segs: *std.ArrayList(vaxis.Segment),
    allocator: std.mem.Allocator,
    transcript: vaxis.Window,
    row: u16,
    line: Line,
    style: vaxis.Style,
) void {
    appendSegment(segs, allocator, line.prefix, style);
    appendSegment(segs, allocator, line.text, style);
    tui.printRow(transcript, row, segs.items);
}

fn drawRoleLine(
    segs: *std.ArrayList(vaxis.Segment),
    allocator: std.mem.Allocator,
    transcript: vaxis.Window,
    row: u16,
    line: Line,
    label_color: vaxis.Color,
    text_color: vaxis.Color,
) void {
    const label_style = vaxis.Style{ .fg = label_color, .bold = true };
    const text_style = vaxis.Style{ .fg = text_color };
    appendSegment(segs, allocator, line.prefix, label_style);
    appendSegment(segs, allocator, line.text, text_style);
    tui.printRow(transcript, row, segs.items);
}

fn drawBlockHeader(
    segs: *std.ArrayList(vaxis.Segment),
    allocator: std.mem.Allocator,
    transcript: vaxis.Window,
    row: u16,
    line: Line,
    th: tui.Theme,
    now: u64,
    focused: bool,
) void {
    tui.fillRow(transcript, row, .{ .bg = th.block_bg });
    const spinner = tui.kit.spinnerGlyph(now / SPINNER_TICK_NS, .Braille);
    const glyph: []const u8 = switch (line.status) {
        .Running => spinner,
        else => "●",
    };
    const indicator_color: vaxis.Color = if (line.kind == .ToolHeader)
        switch (line.status) {
            .Running => th.accent.fg,
            .Ok => th.tool_success.fg,
            .Error => th.tool_error.fg,
        }
    else switch (line.status) {
        .Running => th.accent.fg,
        .Ok => th.quiet.fg,
        .Error => th.quiet.fg,
    };
    const indicator_style = vaxis.Style{ .fg = indicator_color, .bold = true, .bg = th.block_bg };
    const label_style = vaxis.Style{ .fg = th.accent.fg, .bold = true, .reverse = focused, .bg = th.block_bg };
    const annotation_style = vaxis.Style{ .fg = th.quiet.fg, .dim = true, .bg = th.block_bg };
    appendSegment(segs, allocator, glyph, indicator_style);
    appendSegment(segs, allocator, " ", indicator_style);
    if (line.kind == .ToolHeader) {
        const prefix_style = vaxis.Style{
            .fg = th.tool_prefix.fg,
            .bold = true,
            .reverse = focused,
            .bg = th.block_bg,
        };
        const path_style = vaxis.Style{
            .fg = th.tool_path.fg,
            .reverse = focused,
            .bg = th.block_bg,
        };
        if (std.mem.indexOfScalar(u8, line.text, '>')) |gt| {
            appendSegment(segs, allocator, line.text[0 .. gt + 1], prefix_style);
            appendSegment(segs, allocator, line.text[gt + 1 ..], path_style);
        } else {
            appendSegment(segs, allocator, line.text, prefix_style);
        }
    } else {
        appendSegment(segs, allocator, line.text, label_style);
    }
    if (line.annotation.len != 0) {
        appendSegment(segs, allocator, " ", annotation_style);
        appendSegment(segs, allocator, line.annotation, annotation_style);
    }
    tui.printRow(transcript, row, segs.items);
}

// ============================================================================
// Tests
// ============================================================================

fn entryAt(s: *UiState, idx: u64) *Entry {
    return &s.entries.items[@intCast(idx)];
}

test "ui renders fullscreen transcript with fixed bottom prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.pushEntry(.User, "hello there");
    _ = s.pushEntry(.Assistant, "general kenobi");
    var app = tui.TestApp(UiMsg).new(a, 48, 14);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("hello there"));
    try std.testing.expect(app.contains("general kenobi"));
    try std.testing.expect(app.contains("Message haha..."));
    try std.testing.expect(containsIn(app.row(9), "╭"));
    try std.testing.expect(containsIn(app.row(12), "test/test-model"));
    try std.testing.expect(containsIn(app.row(13), "Enter send"));
}

test "ui streams deltas updates usage and finalizes session" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    const req = s.startTurn("hi");
    try std.testing.expect(req.messages.len == 1);
    try std.testing.expect(s.busy and s.prompt.locked);
    try std.testing.expect(s.entries.items.len == 2);
    try std.testing.expect(s.entries.items[1].kind == .Thinking and s.entries.items[1].text.len == 0);
    try std.testing.expect(s.onMsg(.{ .Delta = .{ .text = "Hel" } }) == .Redraw);
    try std.testing.expect(s.onMsg(.{ .Delta = .{ .text = "lo" } }) == .Redraw);
    try std.testing.expect(s.entries.items[1].kind == .Assistant);
    try std.testing.expectEqualStrings("Hello", s.entries.items[1].text);
    var app = tui.TestApp(UiMsg).new(a, 48, 14);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("Hello"));
    try std.testing.expect(!app.contains("thinking..."));
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "hi" },
        .{ .role = "assistant", .content = "Hello" },
    };
    const gauge = context.Gauge{ .measured = 42, .appended = 3 };
    try std.testing.expect(s.onMsg(.{ .Done = .{
        .messages = messages[0..],
        .usage = provider.Usage{ .input = 10, .output = 5, .cache_read = 2 },
        .gauge = gauge,
    } }) == .Redraw);
    try std.testing.expect(!s.busy and !s.prompt.locked);
    try std.testing.expect(s.session.history.items.len == 2);
    try std.testing.expectEqualStrings("assistant", s.session.history.items[1].role);
    try std.testing.expectEqualStrings("Hello", s.session.history.items[1].content);
    try std.testing.expect(s.session.usage.input == 10);
    try std.testing.expect(s.session.gauge.measured == 42 and s.session.gauge.appended == 3);
    try std.testing.expect(containsIn(s.prompt.hint, "input: 10, output: 5, cache read: 2, total: 17"));
}

test "ui failure rolls back turn and reports error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("hi");
    try std.testing.expect(s.onMsg(.{ .Delta = .{ .text = "par" } }) == .Redraw);
    try std.testing.expect(s.onMsg(.{ .Failed = .{ .message = "boom" } }) == .Redraw);
    try std.testing.expect(!s.busy and !s.prompt.locked);
    try std.testing.expect(s.session.history.items.len == 0);
    try std.testing.expect(s.entries.items.len == 2);
    try std.testing.expect(s.entries.items[1].kind == .Error);
    try std.testing.expect(containsIn(s.entries.items[1].text, "error: boom"));
    var app = tui.TestApp(UiMsg).new(a, 48, 14);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("error: boom"));
    try std.testing.expect(!app.contains("par"));
}

test "ui structured tool call and result render as blocks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("list files");
    try std.testing.expect(s.entries.items.len == 2);
    try std.testing.expect(s.onMsg(.{ .ToolCall = .{
        .id = "c1",
        .name = "bash",
        .summary = "ls -la",
    } }) == .Redraw);
    try std.testing.expect(s.entries.items.len == 2);
    try std.testing.expect(s.entries.items[1].kind == .Tool);
    try std.testing.expectEqualStrings("bash", s.entries.items[1].name);
    try std.testing.expectEqualStrings("ls -la", s.entries.items[1].summary);
    try std.testing.expect(s.entries.items[1].status == .Running);
    try std.testing.expect(s.active_entry == null);
    try std.testing.expect(s.onMsg(.{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "a.txt\nb.txt\nc.txt\nd.txt\nExit code: 0",
        .output = "a.txt\nb.txt\nc.txt\nd.txt",
        .annotation = "Exit code: 0",
        .is_error = false,
    } }) == .Redraw);
    try std.testing.expect(s.entries.items.len == 2);
    try std.testing.expect(s.entries.items[1].status == .Ok);
    try std.testing.expectEqualStrings("Exit code: 0", s.entries.items[1].annotation);
    var app = tui.TestApp(UiMsg).new(a, 60, 16);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("bash> ls -la"));
    try std.testing.expect(app.contains("(Exit code: 0)"));
    try std.testing.expect(app.contains("a.txt"));
    try std.testing.expect(!app.contains("d.txt"));
    try std.testing.expect(app.contains("1-3 of 4 · click expands"));
    try std.testing.expect(!app.contains("wheel scrolls"));
    const block: u64 = 1;
    try std.testing.expect(s.toggleBlock(block));
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("d.txt"));
    try std.testing.expect(app.contains("click collapses"));
    try std.testing.expect(s.onMsg(.AssistantStart) == .Redraw);
    try std.testing.expect(s.entries.items.len == 3);
    try std.testing.expect(s.entries.items[2].kind == .Thinking and s.entries.items[2].text.len == 0);
    try std.testing.expect(s.onMsg(.{ .Delta = .{ .text = "Done" } }) == .Redraw);
    try std.testing.expect(s.entries.items.len == 3);
    try std.testing.expect(s.entries.items[2].kind == .Assistant);
    try std.testing.expectEqualStrings("Done", s.entries.items[2].text);
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "list files" },
        .{ .role = "assistant", .content = "Done" },
    };
    try std.testing.expect(s.onMsg(.{ .Done = .{
        .messages = messages[0..],
        .usage = null,
        .gauge = context.Gauge{ .measured = 7, .appended = 0 },
    } }) == .Redraw);
    try std.testing.expect(!s.busy and !s.prompt.locked);
    try std.testing.expect(s.session.history.items.len == 2);
    try std.testing.expectEqualStrings("Done", s.session.history.items[1].content);
    try std.testing.expect(s.session.gauge.measured == 7 and s.session.gauge.appended == 0);
    try std.testing.expect(s.turn_start == null);
    try std.testing.expect(s.active_entry == null);
}

test "ui tool headers and indicators use theme colors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("run");
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "ls -la" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "ok\nExit code: 0",
        .output = "ok",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c2", .name = "bash", .summary = "bad cmd" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c2",
        .name = "bash",
        .text = "boom\nExit code: 1",
        .output = "boom",
        .annotation = "Exit code: 1",
        .is_error = true,
    } });
    var app = tui.TestApp(UiMsg).new(a, 60, 24);
    defer app.deinit();
    try app.drawWith(&s, draw);
    const th = app.theme;

    const ok_row = try testFindRow(&app, "bash> ls -la");
    try std.testing.expect(std.mem.startsWith(u8, app.row(ok_row), " ● bash> ls -la"));
    try std.testing.expect(vaxis.Color.eql(th.tool_success.fg, app.styleAt(1, ok_row).fg));
    try std.testing.expect(vaxis.Color.eql(th.tool_prefix.fg, app.styleAt(3, ok_row).fg));
    try std.testing.expect(app.styleAt(3, ok_row).bold);
    try std.testing.expect(vaxis.Color.eql(th.tool_path.fg, app.styleAt(9, ok_row).fg));

    const err_row = try testFindRow(&app, "bash> bad cmd");
    try std.testing.expect(std.mem.startsWith(u8, app.row(err_row), " ● bash> bad cmd"));
    try std.testing.expect(vaxis.Color.eql(th.tool_error.fg, app.styleAt(1, err_row).fg));
    try std.testing.expect(vaxis.Color.eql(th.tool_prefix.fg, app.styleAt(3, err_row).fg));
    try std.testing.expect(vaxis.Color.eql(th.tool_path.fg, app.styleAt(9, err_row).fg));
}

test "ui failure rolls back all entries after the user message" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("run it");
    _ = s.onMsg(.{ .Delta = .{ .text = "par" } });
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "ls" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "out\nExit code: 0",
        .output = "out",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    _ = s.onMsg(.AssistantStart);
    _ = s.onMsg(.{ .Delta = .{ .text = "more" } });
    try std.testing.expect(s.entries.items.len == 4);
    try std.testing.expect(s.onMsg(.{ .Failed = .{ .message = "boom" } }) == .Redraw);
    try std.testing.expect(!s.busy and !s.prompt.locked);
    try std.testing.expect(s.session.history.items.len == 0);
    try std.testing.expect(s.entries.items.len == 2);
    try std.testing.expect(s.entries.items[0].kind == .User and std.mem.eql(u8, s.entries.items[0].text, "run it"));
    try std.testing.expect(s.entries.items[1].kind == .Error);
    try std.testing.expect(containsIn(s.entries.items[1].text, "error: boom"));
    try std.testing.expect(s.turn_start == null);
    try std.testing.expect(s.active_entry == null);
    var app = tui.TestApp(UiMsg).new(a, 48, 14);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("run it") and app.contains("error: boom"));
    try std.testing.expect(!app.contains("par") and !app.contains("bash>") and !app.contains("more"));
}

test "ui long transcript follows tail and scrolls" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    var i: u64 = 0;
    while (i < 20) : (i += 1) {
        _ = s.pushEntry(.System, try std.fmt.allocPrint(a, "line {d}", .{i}));
    }
    var app = tui.TestApp(UiMsg).new(a, 40, 12);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("line 19"));
    try std.testing.expect(!app.contains("line 0"));
    try std.testing.expect(s.follow_tail);
    s.scrollPage(-1);
    try std.testing.expect(!s.follow_tail);
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("line 0") or app.contains("line 1"));
    try std.testing.expect(!app.contains("line 19"));
    s.scrollPage(100);
    try std.testing.expect(s.follow_tail);
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("line 19"));
}

test "ui slash helpers update transcript and preserve usage" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("hi");
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "hi" },
        .{ .role = "assistant", .content = "ok" },
    };
    _ = s.onMsg(.{ .Done = .{
        .messages = messages[0..],
        .usage = provider.Usage{ .input = 3, .output = 3, .cache_read = 4 },
        .gauge = context.Gauge{ .measured = 11, .appended = 5 },
    } });
    try std.testing.expect(s.session.gauge.measured == 11 and s.session.gauge.appended == 5);
    s.showUsage();
    try std.testing.expect(containsIn(s.entries.items[s.entries.items.len - 1].text, "total: 10"));
    s.clearConversation();
    try std.testing.expect(s.session.history.items.len == 0);
    try std.testing.expect(context.Gauge.empty(s.session.gauge));
    try std.testing.expect(s.entries.items.len == 1);
    try std.testing.expect(containsIn(s.entries.items[0].text, "Conversation history cleared"));
    try std.testing.expect(s.session.usage.input == 3);
}

test "ui tool block shows three row head window footer and expands" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("show lines");
    _ = s.onMsg(.{ .Delta = .{ .text = "checking" } });
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "cat" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "l1\nl2\nl3\nl4\nl5\nl6\nExit code: 0",
        .output = "l1\nl2\nl3\nl4\nl5\nl6",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    var app = tui.TestApp(UiMsg).new(a, 60, 20);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("bash> cat"));
    try std.testing.expect(app.contains("(Exit code: 0)"));
    try std.testing.expect(app.contains("l1") and app.contains("l2") and app.contains("l3"));
    try std.testing.expect(!app.contains("l4"));
    try std.testing.expect(app.contains("1-3 of 6 · click expands"));
    const tool_idx: u64 = 2;
    try std.testing.expect(entryAt(&s, tool_idx).kind == .Tool);
    try std.testing.expect(entryAt(&s, tool_idx).body_rows == 6);
    try std.testing.expect(s.blockExpandable(tool_idx));
    try std.testing.expect(s.toggleBlock(tool_idx));
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("l6"));
    try std.testing.expect(app.contains("l4") and app.contains("l5"));
    try std.testing.expect(app.contains("1-6 of 6 · click collapses"));
    try std.testing.expect(!app.contains("wheel scrolls"));
    try std.testing.expect(s.toggleBlock(tool_idx));
    try app.drawWith(&s, draw);
    try std.testing.expect(!app.contains("l4"));
}

test "ui thinking block defaults to tail and expands" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("think");
    _ = s.onMsg(.{ .ThinkingDelta = .{ .text = "t1\nt2\nt3" } });
    _ = s.onMsg(.{ .ThinkingDelta = .{ .text = "\nt4\nt5\nt6" } });
    try std.testing.expect(s.entries.items[1].kind == .Thinking);
    try std.testing.expect(containsIn(s.entries.items[1].text, "t1"));
    try std.testing.expect(s.entries.items[1].status == .Running);
    var app = tui.TestApp(UiMsg).new(a, 60, 20);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("thinking>"));
    try std.testing.expect(app.contains("(6 lines)"));
    try std.testing.expect(app.contains("t4") and app.contains("t5") and app.contains("t6"));
    try std.testing.expect(!app.contains("t1"));
    try std.testing.expect(app.contains("4-6 of 6 · click expands"));
    const think_idx: u64 = 1;
    _ = s.onMsg(.{ .ThinkingDelta = .{ .text = "\nt7" } });
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("(7 lines)"));
    try std.testing.expect(app.contains("t5") and app.contains("t7"));
    try std.testing.expect(!app.contains("t1"));
    try std.testing.expect(app.contains("5-7 of 7 · click expands"));
    try std.testing.expect(s.toggleBlock(think_idx));
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("t1") and app.contains("t7"));
    try std.testing.expect(app.contains("1-7 of 7 · click collapses"));
}

test "ui pending thinking placeholder is replaced by content or tool" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("hi");
    try std.testing.expect(s.entries.items.len == 2);
    try std.testing.expect(s.entries.items[1].kind == .Thinking and s.entries.items[1].text.len == 0);
    var app = tui.TestApp(UiMsg).new(a, 48, 14);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("thinking>"));
    try std.testing.expect(app.contains("thinking..."));
    _ = s.onMsg(.{ .Delta = .{ .text = "Hi" } });
    try std.testing.expect(s.entries.items.len == 2);
    try std.testing.expect(s.entries.items[1].kind == .Assistant);
    try app.drawWith(&s, draw);
    try std.testing.expect(!app.contains("thinking..."));

    var s2 = UiState.new(a, "test/test-model");
    _ = s2.startTurn("hi");
    _ = s2.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "pwd" } });
    try std.testing.expect(s2.entries.items.len == 2);
    try std.testing.expect(s2.entries.items[1].kind == .Tool);
    try std.testing.expectEqualStrings("pwd", s2.entries.items[1].summary);
}

test "ui error tool annotation and status render" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("run");
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "bad" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "boom\nExit code: 1",
        .output = "boom",
        .annotation = "Exit code: 1",
        .is_error = true,
    } });
    try std.testing.expect(s.entries.items[1].status == .Error);
    try std.testing.expectEqualStrings("Exit code: 1", s.entries.items[1].annotation);
    var app = tui.TestApp(UiMsg).new(a, 48, 14);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("bash> bad"));
    try std.testing.expect(app.contains("(Exit code: 1)"));
    try std.testing.expect(app.contains("boom"));
    try std.testing.expect(app.contains("●"));
}

test "ui block focus cycle and expansion" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("run");
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "one" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "a1\na2\na3\na4\na5\nExit code: 0",
        .output = "a1\na2\na3\na4\na5",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c2", .name = "bash", .summary = "two" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c2",
        .name = "bash",
        .text = "b1\nb2\nb3\nb4\nb5\nExit code: 0",
        .output = "b1\nb2\nb3\nb4\nb5",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    var app = tui.TestApp(UiMsg).new(a, 60, 20);
    defer app.deinit();
    try app.drawWith(&s, draw);
    const idx1: u64 = 1;
    const idx2: u64 = 2;
    try std.testing.expect(entryAt(&s, idx1).kind == .Tool and entryAt(&s, idx2).kind == .Tool);
    try std.testing.expect(app.contains("1-3 of 5 · click expands"));
    try std.testing.expect(app.contains("a1") and app.contains("a3"));
    const header_line: u64 = 2;
    const row: u64 = if (header_line >= s.scroll) header_line - s.scroll else 0;
    const hit = s.hitBlock(row);
    try std.testing.expect(hit != null and hit.? == idx1);
    try std.testing.expect(s.hitBlock(999) == null);

    try std.testing.expect(s.cycleFocus(1));
    const f1 = s.focused_block;
    try std.testing.expect(f1 != null and f1.? == idx1);
    try std.testing.expect(s.cycleFocus(1));
    const f2 = s.focused_block;
    try std.testing.expect(f2 != null and f2.? == idx2);
    try std.testing.expect(s.cycleFocus(-1));
    const f3 = s.focused_block;
    try std.testing.expect(f3 != null and f3.? == idx1);
    try std.testing.expect(s.toggleFocusedBlock());
    try std.testing.expect(entryAt(&s, idx1).expanded);
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("a5"));
    try std.testing.expect(s.toggleFocusedBlock());
    try std.testing.expect(!entryAt(&s, idx1).expanded);
}

test "ui expanding a block at the tail preserves rows below" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.pushEntry(.User, "run");
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "cat" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "l1\nl2\nl3\nl4\nl5\nl6\nExit code: 0",
        .output = "l1\nl2\nl3\nl4\nl5\nl6",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    var i: u64 = 0;
    while (i < 4) : (i += 1) {
        _ = s.pushEntry(.System, try std.fmt.allocPrint(a, "below {d}", .{i}));
    }
    var app = tui.TestApp(UiMsg).new(a, 60, 16);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(s.follow_tail);
    try std.testing.expect(s.view_h == 11);
    try std.testing.expect(s.scroll == @as(u64, @intCast(s.lines.items.len)) - @as(u64, s.view_h));
    try std.testing.expect(containsIn(app.row(8), "below 2"));
    const block: u64 = 1;
    try std.testing.expect(s.toggleBlock(block));
    try app.drawWith(&s, draw);
    try std.testing.expect(s.follow_tail);
    try std.testing.expect(s.scroll == @as(u64, @intCast(s.lines.items.len)) - @as(u64, s.view_h));
    try std.testing.expect(containsIn(app.row(8), "below 2"));
    try std.testing.expect(app.contains("l5"));
    try std.testing.expect(app.contains("l6"));
    try std.testing.expect(app.contains("1-6 of 6 · click collapses"));
    try std.testing.expect(s.toggleBlock(block));
    try app.drawWith(&s, draw);
    try std.testing.expect(s.follow_tail);
    try std.testing.expect(containsIn(app.row(8), "below 2"));
    try std.testing.expect(app.contains("1-3 of 6"));
    try std.testing.expect(!app.contains("l4"));
}

test "ui expanding a block above the viewport holds the top line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.pushEntry(.User, "run");
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "cat" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "l1\nl2\nl3\nl4\nl5\nl6\nExit code: 0",
        .output = "l1\nl2\nl3\nl4\nl5\nl6",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    var i: u64 = 0;
    while (i < 12) : (i += 1) {
        _ = s.pushEntry(.System, try std.fmt.allocPrint(a, "below {d}", .{i}));
    }
    var app = tui.TestApp(UiMsg).new(a, 60, 16);
    defer app.deinit();
    try app.drawWith(&s, draw);
    s.scrollBy(-1000);
    s.scrollBy(12);
    try app.drawWith(&s, draw);
    try std.testing.expect(!s.follow_tail);
    try std.testing.expect(s.scroll == 12);
    try std.testing.expect(containsIn(app.row(0), "below 2"));
    const block: u64 = 1;
    try std.testing.expect(s.toggleBlock(block));
    try app.drawWith(&s, draw);
    try std.testing.expect(!s.follow_tail);
    try std.testing.expect(s.scroll == 15);
    try std.testing.expect(containsIn(app.row(0), "below 2"));
    try std.testing.expect(s.toggleBlock(block));
    try app.drawWith(&s, draw);
    try std.testing.expect(!s.follow_tail);
    try std.testing.expect(s.scroll == 12);
    try std.testing.expect(containsIn(app.row(0), "below 2"));
}

test "ui collapsing a block clamps the top row inside it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.pushEntry(.User, "run");
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "cat" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "l1\nl2\nl3\nl4\nl5\nl6\nExit code: 0",
        .output = "l1\nl2\nl3\nl4\nl5\nl6",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    var i: u64 = 0;
    while (i < 12) : (i += 1) {
        _ = s.pushEntry(.System, try std.fmt.allocPrint(a, "below {d}", .{i}));
    }
    var app = tui.TestApp(UiMsg).new(a, 60, 16);
    defer app.deinit();
    try app.drawWith(&s, draw);
    const block: u64 = 1;
    try std.testing.expect(s.toggleBlock(block));
    try app.drawWith(&s, draw);
    try std.testing.expect(s.follow_tail);
    s.scrollBy(-1000);
    s.scrollBy(7);
    try app.drawWith(&s, draw);
    try std.testing.expect(!s.follow_tail);
    try std.testing.expect(s.scroll == 7);
    try std.testing.expect(containsIn(app.row(0), "l5"));
    try std.testing.expect(s.toggleBlock(block));
    try app.drawWith(&s, draw);
    try std.testing.expect(!s.follow_tail);
    try std.testing.expect(s.scroll == 6);
    try std.testing.expect(containsIn(app.row(0), "1-3 of 6"));
    try std.testing.expect(!app.contains("l4"));
}

test "ui resize keeps the anchored top line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    const long = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau";
    _ = s.pushEntry(.Assistant, long);
    var i: u64 = 0;
    while (i < 20) : (i += 1) {
        _ = s.pushEntry(.System, try std.fmt.allocPrint(a, "row {d}", .{i}));
    }
    var app = tui.TestApp(UiMsg).new(a, 60, 14);
    defer app.deinit();
    try app.drawWith(&s, draw);
    var target: u64 = 0;
    for (s.lines.items, 0..) |line, li| {
        if (std.mem.eql(u8, line.text, "row 5")) target = @intCast(li);
    }
    s.scrollBy(-1000);
    s.scrollBy(@intCast(target));
    try app.drawWith(&s, draw);
    try std.testing.expect(!s.follow_tail);
    try std.testing.expect(containsIn(app.row(0), "row 5"));
    app.resize(28, 14);
    try app.drawWith(&s, draw);
    try std.testing.expect(!s.follow_tail);
    try std.testing.expect(containsIn(app.row(0), "row 5"));
}

test "ui Ctrl+O toggles latest block when nothing is focused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("run");
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "one" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "x1\nx2\nx3\nx4\nExit code: 0",
        .output = "x1\nx2\nx3\nx4",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    var app = tui.TestApp(UiMsg).new(a, 60, 20);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(s.focused_block == null);
    try std.testing.expect(s.toggleFocusedBlock());
    try std.testing.expect(s.entries.items[1].expanded);
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("x4"));
}

test "ui assistant markdown renders emphasis and inline styles" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.pushEntry(.Assistant, "**bold** and *italic* and ~~gone~~ and `code`");
    var app = tui.TestApp(UiMsg).new(a, 80, 24);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("bold and italic and gone and code"));
    try std.testing.expect(!app.contains("**"));
    try std.testing.expect(!app.contains("~~"));
    try std.testing.expect(!app.contains("`"));
}

test "ui assistant markdown renders heading list table rule" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    const text = "# Title\n\n- one\n- two\n\n---\n\n| H | V |\n| --- | --- |\n| a | b |";
    _ = s.pushEntry(.Assistant, text);
    var app = tui.TestApp(UiMsg).new(a, 80, 30);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("Title"));
    try std.testing.expect(!app.contains("# Title"));
    try std.testing.expect(app.contains("• one") and app.contains("• two"));
    try std.testing.expect(app.contains("───"));
    try std.testing.expect(app.contains("╭") and app.contains("╰"));
    try std.testing.expect(app.contains("│ H"));
    try std.testing.expect(app.contains("a") and app.contains("b"));
}

test "ui assistant fenced code shows gutter highlight and wraps" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    const code = "```rust\nfn main() { let x = 1; }\n```";
    _ = s.pushEntry(.Assistant, code);
    var app = tui.TestApp(UiMsg).new(a, 60, 24);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("│ fn main"));
    var found_highlight = false;
    for (s.lines.items) |line| {
        if (line.md) |md| {
            for (md.spans) |sp| {
                switch (sp.style) {
                    .Highlight => |h| {
                        if (h.tone != .Plain) found_highlight = true;
                    },
                    else => {},
                }
            }
        }
    }
    try std.testing.expect(found_highlight);

    var s2 = UiState.new(a, "test/test-model");
    var xs: [50]u8 = undefined;
    @memset(&xs, 'x');
    const long_code = try std.fmt.allocPrint(a, "```\n{s}\n```", .{xs[0..]});
    _ = s2.pushEntry(.Assistant, long_code);
    var app2 = tui.TestApp(UiMsg).new(a, 24, 24);
    defer app2.deinit();
    try app2.drawWith(&s2, draw);
    var code_rows: u64 = 0;
    for (s2.lines.items) |line| {
        if (line.md) |md| {
            if (md.kind == .Code) code_rows += 1;
        }
    }
    try std.testing.expect(code_rows > 1);
    try std.testing.expect(app2.contains("│ x"));
    try std.testing.expect(app2.contains("xxxxx"));
}

test "ui assistant markdown updates while streaming deltas" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("hi");
    var app = tui.TestApp(UiMsg).new(a, 50, 20);
    defer app.deinit();
    try std.testing.expect(s.onMsg(.{ .Delta = .{ .text = "**bo" } }) == .Redraw);
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("**bo"));
    try std.testing.expectEqualStrings("**bo", s.entries.items[1].text);
    try std.testing.expect(s.onMsg(.{ .Delta = .{ .text = "ld** and `co" } }) == .Redraw);
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("bold and `co") and !app.contains("**"));
    try std.testing.expectEqualStrings("**bold** and `co", s.entries.items[1].text);
    try std.testing.expect(s.onMsg(.{ .Delta = .{ .text = "de`" } }) == .Redraw);
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("bold and code"));
    try std.testing.expect(!app.contains("**") and !app.contains("`"));
}

test "ui thinking block renders markdown with tail and expansion" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("think");
    _ = s.onMsg(.{ .ThinkingDelta = .{ .text = "**t1**\nt2\n- t3\nt4\nt5" } });
    try std.testing.expect(s.entries.items[1].kind == .Thinking);
    var app = tui.TestApp(UiMsg).new(a, 60, 20);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(s.entries.items[1].body_rows == 5);
    try std.testing.expect(app.contains("thinking>") and app.contains("(5 lines)"));
    try std.testing.expect(app.contains("• t3") and app.contains("t4") and app.contains("t5"));
    try std.testing.expect(!app.contains("t1") and !app.contains("t2"));
    try std.testing.expect(app.contains("3-5 of 5"));
    const think_idx: u64 = 1;
    try std.testing.expect(s.toggleBlock(think_idx));
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("t1") and app.contains("t2"));
    try std.testing.expect(app.contains("1-5 of 5 · click collapses"));
    try std.testing.expect(s.toggleBlock(think_idx));
    try app.drawWith(&s, draw);
    try std.testing.expect(!app.contains("t1"));
}

fn testFindRow(app: anytype, needle: []const u8) !u64 {
    const rows: u64 = @intCast(app.rows);
    var r: u64 = 0;
    while (r < rows) : (r += 1) {
        if (std.mem.indexOf(u8, app.row(r), needle) != null) return r;
    }
    return error.TestUnexpectedResult;
}

fn testExpectBlockBg(app: anytype, row: u64, bg: vaxis.Color) !void {
    const cols: u64 = @intCast(app.cols);
    var col: u64 = 1;
    while (col + 1 < cols) : (col += 1) {
        try std.testing.expect(vaxis.Color.eql(app.styleAt(col, row).bg, bg));
    }
}

fn testExpectNoBlockBg(app: anytype, row: u64, bg: vaxis.Color) !void {
    const cols: u64 = @intCast(app.cols);
    var col: u64 = 0;
    while (col < cols) : (col += 1) {
        try std.testing.expect(!vaxis.Color.eql(app.styleAt(col, row).bg, bg));
    }
}

test "ui tool and thinking blocks paint background across rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("run");
    _ = s.onMsg(.{ .ThinkingDelta = .{ .text = "t1\n**t2**\nt3\n**t4**" } });
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "cat" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "l1\nl2\nl3\nl4\nExit code: 0",
        .output = "l1\nl2\nl3\nl4",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    _ = s.onMsg(.{ .Delta = .{ .text = "Done" } });
    var app = tui.TestApp(UiMsg).new(a, 40, 24);
    defer app.deinit();
    try app.drawWith(&s, draw);
    const th = app.theme;
    try std.testing.expect(!vaxis.Color.eql(th.block_bg, .default));

    try testExpectNoBlockBg(&app, try testFindRow(&app, "run"), th.block_bg);
    try testExpectNoBlockBg(&app, try testFindRow(&app, "Done"), th.block_bg);
    try testExpectBlockBg(&app, try testFindRow(&app, "thinking>"), th.block_bg);
    try testExpectBlockBg(&app, try testFindRow(&app, "t2"), th.block_bg);
    try testExpectBlockBg(&app, try testFindRow(&app, "2-4 of 4 · click expands"), th.block_bg);
    try testExpectBlockBg(&app, try testFindRow(&app, "bash> cat"), th.block_bg);
    try testExpectBlockBg(&app, try testFindRow(&app, "l1"), th.block_bg);
    try testExpectBlockBg(&app, try testFindRow(&app, "1-3 of 4 · click expands"), th.block_bg);

    const think_idx: u64 = 1;
    const tool_idx: u64 = 2;
    try std.testing.expect(s.toggleBlock(think_idx));
    try std.testing.expect(s.toggleBlock(tool_idx));
    try app.drawWith(&s, draw);
    try testExpectBlockBg(&app, try testFindRow(&app, "t1"), th.block_bg);
    try testExpectBlockBg(&app, try testFindRow(&app, "l4"), th.block_bg);
    try testExpectBlockBg(&app, try testFindRow(&app, "1-4 of 4 · click collapses"), th.block_bg);
    try testExpectNoBlockBg(&app, try testFindRow(&app, "run"), th.block_bg);
    try testExpectNoBlockBg(&app, try testFindRow(&app, "Done"), th.block_bg);
}

test "ui plain entries keep markdown syntax literal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.pushEntry(.User, "**user** # h");
    _ = s.pushEntry(.System, "## sys **x**");
    _ = s.pushEntry(.Error, "**err** - item");
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "cat" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "**tool** - item\nExit code: 0",
        .output = "**tool** - item",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    var app = tui.TestApp(UiMsg).new(a, 80, 30);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("**user** # h"));
    try std.testing.expect(app.contains("## sys **x**"));
    try std.testing.expect(app.contains("**err** - item"));
    try std.testing.expect(app.contains("**tool** - item"));
}

test "ui assistant markdown prefix placement and continuation alignment" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.pushEntry(.Assistant, "**bold**");
    _ = s.pushEntry(.Assistant, "```\ncode\n```");
    _ = s.pushEntry(.Assistant, "---");
    _ = s.pushEntry(.Assistant, "| H |\n| --- |\n| d |");
    ensureLines(&s, 30, .Unicode);
    var assistant_lines: std.ArrayList(Line) = .empty;
    for (s.lines.items) |line| {
        if (line.kind == .Assistant) try assistant_lines.append(a, line);
    }
    try std.testing.expectEqualStrings("● ", assistant_lines.items[0].prefix);
    try std.testing.expect(assistant_lines.items[0].md != null and assistant_lines.items[0].md.?.kind == .Paragraph);
    try std.testing.expectEqualStrings("● ", assistant_lines.items[1].prefix);
    try std.testing.expectEqualStrings("", assistant_lines.items[1].text);
    try std.testing.expectEqualStrings("  ", assistant_lines.items[2].prefix);
    try std.testing.expect(containsIn(assistant_lines.items[2].text, "│ code"));
    try std.testing.expectEqualStrings("● ", assistant_lines.items[3].prefix);
    try std.testing.expectEqualStrings("", assistant_lines.items[3].text);
    try std.testing.expectEqualStrings("  ", assistant_lines.items[4].prefix);
    try std.testing.expect(containsIn(assistant_lines.items[4].text, "─"));
    try std.testing.expectEqualStrings("● ", assistant_lines.items[5].prefix);
    try std.testing.expectEqualStrings("", assistant_lines.items[5].text);
    try std.testing.expectEqualStrings("  ", assistant_lines.items[6].prefix);
    try std.testing.expect(containsIn(assistant_lines.items[6].text, "╭"));

    var s2 = UiState.new(a, "test/test-model");
    const long_para = "**this is a long styled paragraph that wraps across several rows**";
    _ = s2.pushEntry(.Assistant, long_para);
    ensureLines(&s2, 20, .Unicode);
    var first = true;
    for (s2.lines.items) |line| {
        if (line.kind == .Assistant) {
            if (first) {
                try std.testing.expectEqualStrings("● ", line.prefix);
                first = false;
            } else {
                try std.testing.expectEqualStrings("  ", line.prefix);
            }
            if (line.md) |md| {
                const total = textlib.strWidthWith(line.prefix, .Unicode) + markdown.width(md, .Unicode);
                try std.testing.expect(total <= 20);
            } else {
                try std.testing.expect(false);
            }
        }
    }
}

test "ui markdown style mapping helpers" {
    const th = tui.Theme.dark(.Truecolor);
    const base = vaxis.Style{ .fg = th.text.fg };
    const heading = markdownStyleForToken(
        .Heading,
        markdown.Emphasis.boldItalic(),
        base,
        true,
        th,
    );
    try std.testing.expect(vaxis.Color.eql(heading.fg, th.title.fg));
    try std.testing.expect(heading.bold and heading.italic);

    const txt = markdownStyleForToken(
        .Text,
        markdown.Emphasis.italicEmphasis(),
        base,
        false,
        th,
    );
    try std.testing.expect(vaxis.Color.eql(txt.fg, base.fg) and txt.italic and !txt.bold);

    const inline_style = markdownStyleForToken(
        .InlineCode,
        markdown.Emphasis.boldEmphasis(),
        base,
        false,
        th,
    );
    try std.testing.expect(vaxis.Color.eql(inline_style.fg, th.link.fg) and inline_style.bold);

    const kw = markdownStyleForToken(
        .{ .Highlight = .{ .tone = .Keyword } },
        markdown.Emphasis.new(),
        base,
        false,
        th,
    );
    const expected = th.ink(.{ .Code = .{ .tok = .Keyword } });
    try std.testing.expect(vaxis.Style.eql(kw, expected));

    const bar = markdownStyleForToken(
        .CodeBar,
        markdown.Emphasis.new(),
        base,
        false,
        th,
    );
    try std.testing.expect(vaxis.Style.eql(bar, th.faint));
}

test "ui start_turn request is not compact and carries session gauge" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    const req = s.startTurn("hi");
    try std.testing.expect(!req.compact);
    try std.testing.expect(req.messages.len == 1);
    try std.testing.expectEqualStrings("user", req.messages[0].role);
    try std.testing.expectEqualStrings("hi", req.messages[0].content);
    const expected = context.estimateMessageTokens(req.messages);
    try std.testing.expect(expected > 0);
    try std.testing.expect(s.session.gauge.appended == expected);
    try std.testing.expect(req.gauge.appended == expected);
    try std.testing.expect(req.gauge.measured == s.session.gauge.measured);
    try std.testing.expect(!context.Gauge.empty(req.gauge));
}

test "ui start_compact refuses empty history without locking" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    try std.testing.expect(s.entries.items.len == 0);
    const req = s.startCompact();
    try std.testing.expect(req == null);
    try std.testing.expect(!s.busy and !s.prompt.locked);
    try std.testing.expect(s.entries.items.len == 1);
    try std.testing.expect(s.entries.items[0].kind == .System);
    try std.testing.expect(containsIn(s.entries.items[0].text, "nothing to compact"));
    try std.testing.expect(s.follow_tail);
    try std.testing.expect(s.turn_start == null);
    try std.testing.expect(s.session.history.items.len == 0);
}

test "ui start_compact requests compaction and keeps history and transcript" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("hi");
    _ = s.onMsg(.{ .Delta = .{ .text = "ok" } });
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "hi" },
        .{ .role = "assistant", .content = "ok" },
    };
    _ = s.onMsg(.{ .Done = .{
        .messages = messages[0..],
        .usage = null,
        .gauge = context.Gauge{ .measured = 123, .appended = 0 },
    } });
    try std.testing.expect(s.turn_start == null);
    const entries_before = s.entries.items.len;
    try std.testing.expect(entries_before == 2);
    const req = s.startCompact();
    try std.testing.expect(req != null);
    const r = req.?;
    try std.testing.expect(r.compact);
    try std.testing.expect(r.messages.len == 2);
    try std.testing.expectEqualStrings("user", r.messages[0].role);
    try std.testing.expectEqualStrings("hi", r.messages[0].content);
    try std.testing.expectEqualStrings("assistant", r.messages[1].role);
    try std.testing.expectEqualStrings("ok", r.messages[1].content);
    try std.testing.expect(r.gauge.measured == 123 and r.gauge.appended == 0);
    try std.testing.expect(s.busy and s.prompt.locked);
    try std.testing.expect(s.follow_tail);
    try std.testing.expect(s.turn_start == null);
    try std.testing.expect(s.entries.items.len == entries_before);
    try std.testing.expect(s.session.history.items.len == 2);
    try std.testing.expect(s.entries.items[0].kind == .User);
    try std.testing.expect(s.entries.items[1].kind == .Assistant);
}

test "ui compacted stores session state and leaves transcript intact" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("hi");
    _ = s.onMsg(.{ .Delta = .{ .text = "ok" } });
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "hi" },
        .{ .role = "assistant", .content = "ok" },
    };
    _ = s.onMsg(.{ .Done = .{
        .messages = messages[0..],
        .usage = provider.Usage{ .input = 5, .output = 2, .cache_read = 0 },
        .gauge = context.Gauge{ .measured = 50, .appended = 0 },
    } });
    _ = s.startCompact();
    const entries_before = s.entries.items.len;
    try std.testing.expect(s.busy and s.prompt.locked);
    const compacted = [_]provider.Message{
        .{ .role = "user", .content = context.SUMMARY_QUESTION },
        .{ .role = "assistant", .content = "summary" },
    };
    try std.testing.expect(s.onMsg(.{ .Compacted = .{
        .messages = compacted[0..],
        .usage = provider.Usage{ .input = 7, .output = 3, .cache_read = 1 },
        .gauge = context.Gauge{ .measured = 40, .appended = 0 },
    } }) == .Redraw);
    try std.testing.expect(!s.busy and !s.prompt.locked);
    try std.testing.expect(s.session.history.items.len == 2);
    try std.testing.expectEqualStrings(context.SUMMARY_QUESTION, s.session.history.items[0].content);
    try std.testing.expectEqualStrings("summary", s.session.history.items[1].content);
    try std.testing.expect(s.session.usage.input == 12);
    try std.testing.expect(s.session.usage.output == 5);
    try std.testing.expect(s.session.usage.cache_read == 1);
    try std.testing.expect(s.session.gauge.measured == 40 and s.session.gauge.appended == 0);
    try std.testing.expect(s.turn_start == null);
    try std.testing.expect(s.active_entry == null and s.active_thinking == null);
    try std.testing.expect(s.entries.items.len == entries_before);
    try std.testing.expect(s.entries.items[0].kind == .User and std.mem.eql(u8, s.entries.items[0].text, "hi"));
    try std.testing.expect(s.entries.items[1].kind == .Assistant and std.mem.eql(u8, s.entries.items[1].text, "ok"));
    var has_error = false;
    for (s.entries.items) |e| {
        if (e.kind == .Error) has_error = true;
    }
    try std.testing.expect(!has_error);
}

test "ui compact failed clears flags and keeps session unchanged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("hi");
    _ = s.onMsg(.{ .Delta = .{ .text = "ok" } });
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "hi" },
        .{ .role = "assistant", .content = "ok" },
    };
    _ = s.onMsg(.{ .Done = .{
        .messages = messages[0..],
        .usage = provider.Usage{ .input = 5, .output = 2, .cache_read = 0 },
        .gauge = context.Gauge{ .measured = 50, .appended = 0 },
    } });
    _ = s.startCompact();
    try std.testing.expect(s.busy and s.prompt.locked);
    try std.testing.expect(s.onMsg(.{ .CompactFailed = .{ .message = "boom" } }) == .Redraw);
    try std.testing.expect(!s.busy and !s.prompt.locked);
    try std.testing.expect(s.session.history.items.len == 2);
    try std.testing.expectEqualStrings("hi", s.session.history.items[0].content);
    try std.testing.expectEqualStrings("ok", s.session.history.items[1].content);
    try std.testing.expect(s.session.usage.input == 5);
    try std.testing.expect(s.session.usage.output == 2);
    try std.testing.expect(s.session.gauge.measured == 50 and s.session.gauge.appended == 0);
    try std.testing.expect(s.turn_start == null);
    try std.testing.expect(s.active_entry == null and s.active_thinking == null);
    try std.testing.expect(s.entries.items.len == 3);
    try std.testing.expect(s.entries.items[0].kind == .User and std.mem.eql(u8, s.entries.items[0].text, "hi"));
    try std.testing.expect(s.entries.items[1].kind == .Assistant and std.mem.eql(u8, s.entries.items[1].text, "ok"));
    try std.testing.expect(s.entries.items[2].kind == .Error);
    try std.testing.expectEqualStrings("error: boom", s.entries.items[2].text);
    try std.testing.expect(s.follow_tail);
}

test "ui notice pushes a system entry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    try std.testing.expect(s.onMsg(.{ .Notice = .{ .text = "agent stopped after 2 steps (max-steps limit)" } }) == .Redraw);
    try std.testing.expect(s.entries.items.len == 1);
    try std.testing.expect(s.entries.items[0].kind == .System);
    try std.testing.expectEqualStrings("agent stopped after 2 steps (max-steps limit)", s.entries.items[0].text);
    try std.testing.expect(s.follow_tail);
}

test "ui compaction notices push system entries" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    try std.testing.expect(s.onMsg(.{ .CompactionStarted = .{
        .before_tokens = 1000,
        .context_window = 8192,
    } }) == .Redraw);
    try std.testing.expect(s.entries.items.len == 1);
    try std.testing.expect(s.entries.items[0].kind == .System);
    try std.testing.expectEqualStrings("compacting context: 1000 / 8192 tokens", s.entries.items[0].text);
    try std.testing.expect(s.follow_tail);
    try std.testing.expect(s.onMsg(.{ .CompactionDone = .{
        .before_tokens = 1000,
        .after_tokens = 250,
        .context_window = 8192,
        .summary = "summary text",
    } }) == .Redraw);
    try std.testing.expect(s.entries.items.len == 2);
    try std.testing.expect(s.entries.items[1].kind == .System);
    try std.testing.expectEqualStrings("compacted context: 1000 -> 250 tokens", s.entries.items[1].text);
    try std.testing.expect(s.follow_tail);
}

test "ui tool pending entry is completed in place by its tool call" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.startTurn("run");
    try std.testing.expect(s.onMsg(.{ .ToolPending = .{ .id = "c1", .name = "bash" } }) == .Redraw);
    try std.testing.expectEqual(@as(usize, 2), s.entries.items.len);
    try std.testing.expect(s.entries.items[1].kind == .Tool);
    try std.testing.expect(s.entries.items[1].pending);
    try std.testing.expectEqualStrings("bash", s.entries.items[1].name);
    try std.testing.expectEqualStrings("", s.entries.items[1].summary);
    try std.testing.expect(s.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "ls" } }) == .Redraw);
    try std.testing.expectEqual(@as(usize, 2), s.entries.items.len);
    try std.testing.expect(!s.entries.items[1].pending);
    try std.testing.expectEqualStrings("ls", s.entries.items[1].summary);
    try std.testing.expectEqual(@as(usize, 2), s.entries.items.len);
}

test "ui state releases transcript session prompt and line cache allocations" {
    const a = std.testing.allocator;
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();

    const req = s.startTurn("hello");
    req.deinit(a);

    _ = s.onMsg(.{ .Delta = .{ .text = "Hi " } });
    _ = s.onMsg(.{ .Delta = .{ .text = "there" } });
    _ = s.onMsg(.AssistantStart);
    _ = s.onMsg(.{ .ThinkingDelta = .{ .text = "thinking about it" } });
    _ = s.onMsg(.{ .ToolPending = .{ .id = "c1", .name = "bash" } });
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c1", .name = "bash", .summary = "ls" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "c1",
        .name = "bash",
        .text = "a\nb\nc\nd\ne\nExit code: 0",
        .output = "a\nb\nc\nd\ne",
        .annotation = "Exit code: 0",
        .is_error = false,
    } });
    const messages = [_]provider.Message{
        .{ .role = "user", .content = "hello" },
        .{ .role = "assistant", .content = "Hi there" },
    };
    _ = s.onMsg(.{ .Done = .{
        .messages = messages[0..],
        .usage = provider.Usage{ .input = 4, .output = 3, .cache_read = 1 },
        .gauge = context.Gauge{ .measured = 20, .appended = 4 },
    } });

    var app_wide = tui.TestApp(UiMsg).new(a, 72, 18);
    defer app_wide.deinit();
    try app_wide.drawWith(&s, draw);
    var app_narrow = tui.TestApp(UiMsg).new(a, 40, 18);
    defer app_narrow.deinit();
    try app_narrow.drawWith(&s, draw);

    const fail_req = s.startTurn("fails");
    fail_req.deinit(a);
    _ = s.onMsg(.{ .ToolCall = .{ .id = "c2", .name = "bash", .summary = "bad" } });
    _ = s.onMsg(.{ .Failed = .{ .message = "boom" } });
    _ = s.onMsg(.{ .CompactionStarted = .{ .before_tokens = 10, .context_window = 100 } });
    _ = s.onMsg(.{ .CompactionDone = .{
        .before_tokens = 10,
        .after_tokens = 5,
        .context_window = 100,
        .summary = "short",
    } });

    try app_wide.drawWith(&s, draw);
    s.clearConversation();
    s.onNotice("after clear");
    s.showUsage();
    _ = s.onMsg(.{ .CompactFailed = .{ .message = "compact boom" } });
    try app_narrow.drawWith(&s, draw);
}

test "ui todo list message replaces items and owns cloned allocations" {
    const a = std.testing.allocator;
    const items = [_]todo.Item{
        .{ .content = "first", .status = .completed },
        .{ .content = "second", .status = .in_progress },
        .{ .content = "third", .status = .pending },
    };
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();

    try std.testing.expectEqual(@as(usize, 0), s.todos.items.len);
    _ = s.onMsg(.{ .TodoList = .{ .items = &items } });
    try std.testing.expectEqual(@as(usize, 3), s.todos.items.len);
    try std.testing.expectEqualStrings("first", s.todos.items[0].content);
    try std.testing.expectEqual(todo.Status.in_progress, s.todos.items[1].status);
    try std.testing.expect(std.mem.indexOf(u8, s.prompt.hint, "todos ") == null);

    const replacement = [_]todo.Item{.{ .content = "only", .status = .cancelled }};
    _ = s.onMsg(.{ .TodoList = .{ .items = &replacement } });
    try std.testing.expectEqual(@as(usize, 1), s.todos.items.len);
    try std.testing.expectEqualStrings("only", s.todos.items[0].content);

    const msg = UiMsg{ .TodoList = .{ .items = &items } };
    const cloned = try msg.clone(a);
    var owned = cloned;
    owned.deinit(a);
}

test "ui todo toggle flips visibility and hidden hint prefix" {
    const a = std.testing.allocator;
    const items = [_]todo.Item{
        .{ .content = "done", .status = .completed },
        .{ .content = "doing", .status = .in_progress },
        .{ .content = "todo", .status = .pending },
    };
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();

    try std.testing.expect(!s.toggleTodos());
    _ = s.onMsg(.{ .TodoList = .{ .items = &items } });
    try std.testing.expect(std.mem.indexOf(u8, s.prompt.hint, "todos ") == null);
    try std.testing.expect(s.toggleTodos());
    try std.testing.expect(s.todos_hidden);
    try std.testing.expect(std.mem.startsWith(u8, s.prompt.hint, "todos 1/3 · Ctrl+T · "));
    try std.testing.expect(s.toggleTodos());
    try std.testing.expect(!s.todos_hidden);
    try std.testing.expect(std.mem.indexOf(u8, s.prompt.hint, "todos ") == null);

    // A cleared list has no toggle, and a hidden flag alone adds no suffix.
    _ = s.onMsg(.{ .TodoList = .{ .items = &.{} } });
    try std.testing.expect(!s.toggleTodos());
    try std.testing.expect(std.mem.indexOf(u8, s.prompt.hint, "todos ") == null);
}

test "ui hidden todo hint stays visible in a narrow prompt row" {
    const a = std.testing.allocator;
    const long_model = "opencode-go/deepseek-v4.1-flash-with-a-very-long-model-name-that-fills-the-hint-row";
    var s = UiState.new(a, long_model);
    defer s.deinit();
    const items = [_]todo.Item{
        .{ .content = "a", .status = .completed },
        .{ .content = "b", .status = .in_progress },
        .{ .content = "c", .status = .pending },
    };
    _ = s.onMsg(.{ .TodoList = .{ .items = &items } });
    try std.testing.expect(s.toggleTodos());

    var app = tui.TestApp(UiMsg).new(a, 40, 12);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(std.mem.startsWith(u8, app.row(10), "todos 1/3 · Ctrl+T"));
}

test "ui done retires finished todos while failed and open lists remain" {
    const a = std.testing.allocator;
    const finished = [_]todo.Item{
        .{ .content = "done", .status = .completed },
        .{ .content = "skip", .status = .cancelled },
    };
    const open = [_]todo.Item{.{ .content = "still", .status = .pending }};
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();

    _ = s.onMsg(.{ .TodoList = .{ .items = &finished } });
    try std.testing.expect(s.toggleTodos());
    try std.testing.expect(s.todos_hidden);
    _ = s.onMsg(.{ .Failed = .{ .message = "boom" } });
    try std.testing.expectEqual(@as(usize, 2), s.todos.items.len);
    try std.testing.expect(s.todos_hidden);

    _ = s.onMsg(.{ .TodoList = .{ .items = &open } });
    _ = s.onMsg(.{ .Done = .{ .messages = &.{}, .usage = null, .gauge = .{} } });
    try std.testing.expectEqual(@as(usize, 1), s.todos.items.len);
    try std.testing.expectEqualStrings("still", s.todos.items[0].content);

    _ = s.onMsg(.{ .TodoList = .{ .items = &finished } });
    try std.testing.expect(s.todos_hidden);
    _ = s.onMsg(.{ .Done = .{ .messages = &.{}, .usage = null, .gauge = .{} } });
    try std.testing.expectEqual(@as(usize, 0), s.todos.items.len);
    try std.testing.expect(!s.todos_hidden);
    try std.testing.expect(std.mem.indexOf(u8, s.prompt.hint, "todos ") == null);

    _ = s.onMsg(.{ .TodoList = .{ .items = &open } });
    s.clearConversation();
    try std.testing.expectEqual(@as(usize, 0), s.todos.items.len);
    try std.testing.expect(!s.todos_hidden);
}

test "ui permission request message clones and frees strings" {
    const a = std.testing.allocator;
    const msg = UiMsg{ .PermissionRequest = .{ .tool = "bash", .scopes = &.{ "git status", "ls" } } };
    const cloned = try msg.clone(a);
    var owned = cloned;
    try std.testing.expectEqualStrings("bash", owned.PermissionRequest.tool);
    try std.testing.expectEqual(@as(usize, 2), owned.PermissionRequest.scopes.len);
    try std.testing.expectEqualStrings("git status", owned.PermissionRequest.scopes[0]);
    try std.testing.expectEqualStrings("ls", owned.PermissionRequest.scopes[1]);
    owned.deinit(a);
}

test "ui permission prompt state is owned replaced and cleared" {
    const a = std.testing.allocator;
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();
    try std.testing.expect(!s.permissionPending());
    _ = s.onMsg(.{ .PermissionRequest = .{ .tool = "bash", .scopes = &.{ "ls -la", "pwd" } } });
    try std.testing.expect(s.permissionPending());
    try std.testing.expectEqualStrings("bash", s.permission.?.tool);
    try std.testing.expectEqual(@as(usize, 2), s.permission.?.always_scopes.len);
    try std.testing.expectEqualStrings("ls *", s.permission.?.always_scopes[0]);

    s.onPermissionRequest("custom", &.{});
    try std.testing.expect(s.permissionPending());
    try std.testing.expectEqualStrings("custom", s.permission.?.tool);
    try std.testing.expectEqual(@as(usize, 0), s.permission.?.always_scopes.len);

    const taken = s.takePermission();
    try std.testing.expect(taken != null);
    var taken_prompt = taken.?;
    taken_prompt.deinit();
    try std.testing.expect(!s.permissionPending());

    s.onPermissionRequest("bash", &.{"pwd"});
    s.clearPermission();
    try std.testing.expect(!s.permissionPending());
}

test "ui yolo mode prefixes hint and keeps hidden todo segment" {
    const a = std.testing.allocator;
    var manager = try permissions.Manager.init(a, std.testing.io, .{}, "/tmp", null, false);
    defer manager.deinit();
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();
    try std.testing.expect(std.mem.indexOf(u8, s.prompt.hint, "yolo") == null);
    s.permissions = &manager;
    s.refreshHint();
    try std.testing.expect(std.mem.indexOf(u8, s.prompt.hint, "yolo") == null);
    try std.testing.expect(std.mem.startsWith(u8, s.prompt.hint, "test/test-model"));
    try std.testing.expectEqual(@as(usize, 0), s.prompt.hint_prefix_len);

    _ = manager.toggleYolo();
    s.refreshHint();
    try std.testing.expect(std.mem.startsWith(u8, s.prompt.hint, "yolo · test/test-model"));
    try std.testing.expectEqual(@as(usize, 4), s.prompt.hint_prefix_len);

    const items = [_]todo.Item{
        .{ .content = "done", .status = .completed },
        .{ .content = "todo", .status = .pending },
    };
    _ = s.onMsg(.{ .TodoList = .{ .items = &items } });
    try std.testing.expect(s.toggleTodos());
    try std.testing.expect(std.mem.startsWith(u8, s.prompt.hint, "yolo · todos 1/2 · Ctrl+T · "));

    manager.setYolo(false);
    s.refreshHint();
    try std.testing.expect(std.mem.startsWith(u8, s.prompt.hint, "todos 1/2 · Ctrl+T · "));
    try std.testing.expectEqual(@as(usize, 0), s.prompt.hint_prefix_len);
}

test "ui permission panel sits between todos and prompt and handles tiny screens" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.pushEntry(.User, "run");
    const items = [_]todo.Item{
        .{ .content = "todo one", .status = .pending },
        .{ .content = "todo two", .status = .completed },
    };
    _ = s.onMsg(.{ .TodoList = .{ .items = &items } });
    s.onPermissionRequest("bash", &.{ "rm -rf /tmp/x", "git status" });

    var app = tui.TestApp(UiMsg).new(a, 60, 24);
    defer app.deinit();
    try app.drawWith(&s, draw);
    const todo_row = try testFindRow(&app, "todo one");
    const perm_row = try testFindRow(&app, "Permission");
    const hint_row = try testFindRow(&app, "y allow");
    const always_row = try testFindRow(&app, "a: rm *");
    const prompt_row = try testFindRow(&app, "Message haha...");
    try std.testing.expect(todo_row < perm_row);
    try std.testing.expect(perm_row < always_row);
    try std.testing.expect(always_row < hint_row);
    try std.testing.expect(hint_row < prompt_row);

    // Narrow and short terminals do not underflow or overlap the prompt.
    const sizes = [_]struct { cols: u16, rows: u16 }{
        .{ .cols = 40, .rows = 14 },
        .{ .cols = 30, .rows = 10 },
        .{ .cols = 20, .rows = 6 },
        .{ .cols = 8, .rows = 3 },
        .{ .cols = 2, .rows = 2 },
    };
    for (sizes) |size| {
        app.resize(size.cols, size.rows);
        try app.drawWith(&s, draw);
    }
}

test "ui plan mode toggles hint allocates path and emits ended notice" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    var s = UiState.newWithPlan(a, "test/test-model", .{
        .io = std.testing.io,
        .state_dir = base,
    });
    defer s.deinit();
    try std.testing.expectEqual(plan.Mode.build, s.mode);
    try std.testing.expect(std.mem.indexOf(u8, s.prompt.hint, "plan") == null);

    s.togglePlanMode();
    try std.testing.expectEqual(plan.Mode.plan, s.mode);
    try std.testing.expect(s.plan.path() != null);
    try std.testing.expect(std.mem.startsWith(u8, s.plan.path().?, base));
    try std.testing.expect(std.mem.startsWith(u8, s.prompt.hint, "plan · test/test-model"));
    try std.testing.expectEqual(@as(usize, 4), s.prompt.hint_prefix_len);
    try std.testing.expect(s.prompt.hint_prefix_plan);
    try std.testing.expect(std.mem.startsWith(u8, s.entries.items[s.entries.items.len - 1].text, "plan mode on ("));

    const saved_path = try a.dupe(u8, s.plan.path().?);
    defer a.free(saved_path);
    s.togglePlanMode();
    try std.testing.expectEqual(plan.Mode.build, s.mode);
    try std.testing.expectEqualStrings(saved_path, s.plan.path().?);
    try std.testing.expect(std.mem.indexOf(u8, s.prompt.hint, "plan") == null);
    try std.testing.expect(!s.prompt.hint_prefix_plan);
    try std.testing.expectEqualStrings(plan.PLAN_ENDED, s.entries.items[s.entries.items.len - 1].text);
}

test "ui plan revision offer appends markdown entry opens form and ignores unchanged or failed turns" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    var s = UiState.newWithPlan(a, "test/test-model", .{
        .io = std.testing.io,
        .state_dir = base,
        .initial_mode = .plan,
    });
    defer s.deinit();
    try std.testing.expect(s.plan.path() != null);
    try std.testing.expect(std.mem.startsWith(u8, s.prompt.hint, "plan · "));

    const no_messages = [_]provider.Message{};

    // Missing plan file is a no-op.
    var req = s.startTurn("draft");
    req.deinit(a);
    s.onDone(&no_messages, null, .{});
    try std.testing.expect(!s.plan.isReady());
    try std.testing.expect(!s.plan_form.isVisible());

    // Failed turns never offer even when the file exists.
    req = s.startTurn("draft again");
    req.deinit(a);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = s.plan.path().?,
        .data = "# First plan\n\nbody\n",
    });
    s.onFailed("provider down");
    try std.testing.expect(!s.plan.isReady());
    try std.testing.expect(!s.plan_form.isVisible());

    // A successful turn offers the new revision once and opens the form.
    req = s.startTurn("draft once more");
    req.deinit(a);
    s.onDone(&no_messages, null, .{});
    try std.testing.expect(s.plan.isReady());
    try std.testing.expect(s.plan_form.isVisible());
    try std.testing.expectEqual(EntryKind.Plan, s.entries.items[s.entries.items.len - 1].kind);
    try std.testing.expectEqualStrings("# First plan\n\nbody\n", s.entries.items[s.entries.items.len - 1].text);
    try std.testing.expectEqualStrings(s.plan.path().?, s.entries.items[s.entries.items.len - 1].name);
    // Same content does nothing, even after dismissing the form.
    s.dismissPlanForm();
    try std.testing.expect(!s.plan_form.isVisible());
    try std.testing.expectEqualStrings("Plan · Ctrl+G", s.entries.items[s.entries.items.len - 1].text);
    try std.testing.expect(s.plan_form.isDismissed());
    const count_before_same = s.entries.items.len;
    s.onDone(&no_messages, null, .{});
    try std.testing.expectEqual(count_before_same, s.entries.items.len);
    try std.testing.expect(!s.plan_form.isVisible());

    // Changed content appends another plan entry and reopens the form.
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = s.plan.path().?,
        .data = "# Second plan\n",
    });
    s.onDone(&no_messages, null, .{});
    try std.testing.expectEqual(count_before_same + 1, s.entries.items.len);
    try std.testing.expectEqualStrings("# Second plan\n", s.entries.items[s.entries.items.len - 1].text);
    try std.testing.expect(s.plan_form.isVisible());

    // /clear resets plan state and allocates a fresh draft path in plan mode.
    const old_path = try a.dupe(u8, s.plan.path().?);
    defer a.free(old_path);
    s.clearConversation();
    try std.testing.expect(!s.plan.isReady());
    try std.testing.expect(s.plan.path() != null);
    try std.testing.expect(!s.plan_form.isVisible());
    try std.testing.expectEqual(plan.Mode.plan, s.mode);
    try std.testing.expect(std.mem.indexOf(u8, s.entries.items[s.entries.items.len - 1].text, "Conversation history cleared") != null);
}

test "ui plan entry renders with plan label and plan form layout sits above todos and prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = UiState.new(a, "test/test-model");
    _ = s.pushEntry(.Plan, "# Ship plan\n\n- item one\n- item two\n");
    _ = s.onMsg(.{ .TodoList = .{ .items = &.{.{ .content = "todo one", .status = .pending }} } });
    s.plan_form.onPlanReady();

    var app = tui.TestApp(UiMsg).new(a, 60, 24);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("plan>"));
    try std.testing.expect(app.contains("Ship plan"));
    const form_row = try testFindRow(&app, "Plan complete");
    const todo_row = try testFindRow(&app, "todo one");
    const prompt_row = try testFindRow(&app, "Message haha...");
    try std.testing.expect(form_row < todo_row);
    try std.testing.expect(todo_row < prompt_row);
    try std.testing.expect(app.contains("Refine plan"));
    try std.testing.expect(app.contains("↑↓ select · Enter confirm · Esc dismiss"));

    const sizes = [_]struct { cols: u16, rows: u16 }{
        .{ .cols = 40, .rows = 14 },
        .{ .cols = 30, .rows = 10 },
        .{ .cols = 20, .rows = 6 },
        .{ .cols = 8, .rows = 3 },
        .{ .cols = 2, .rows = 2 },
    };
    for (sizes) |size| {
        app.resize(size.cols, size.rows);
        try app.drawWith(&s, draw);
    }
}

test "ui background task result starts a turn when idle and injects when busy" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();
    const Sender = struct {
        fn send(ctx: ?*anyopaque, req: ChatRequest) bool {
            const allocator: *const std.mem.Allocator = @ptrCast(@alignCast(ctx.?));
            req.deinit(allocator.*);
            return true;
        }
    };
    var alloc_holder = a;
    s.send_request_ctx = @ptrCast(&alloc_holder);
    s.send_request_fn = Sender.send;
    _ = s.onMsg(.{ .BackgroundTaskResult = .{
        .id = "t-1",
        .description = "bg",
        .message = "Background task t-1 (bg) finished:\nanswer",
        .is_error = false,
        .cancelled = false,
        .user_stopped = false,
        .deliver = true,
    } });
    try std.testing.expect(s.busy);
    try std.testing.expect(s.entries.items.len >= 2);
    try std.testing.expectEqualStrings("Background task t-1 (bg) finished:\nanswer", s.entries.items[0].text);
    // While busy, a second result is queued for the next turn.
    _ = s.onMsg(.{ .BackgroundTaskResult = .{
        .id = "t-2",
        .description = "bg2",
        .message = "Background task t-2 (bg2) finished:\nsecond",
        .is_error = false,
        .cancelled = false,
        .user_stopped = false,
        .deliver = true,
    } });
    try std.testing.expectEqual(@as(usize, 1), s.pending_background.items.len);
    // An inject callback delivers into the active turn instead of queueing.
    const Inject = struct {
        fn inject(_: ?*anyopaque, _: []const u8) bool {
            return true;
        }
    };
    s.background_inject_ctx = null;
    s.background_inject_fn = Inject.inject;
    _ = s.onMsg(.{ .BackgroundTaskResult = .{
        .id = "t-3",
        .description = "bg3",
        .message = "Background task t-3 (bg3) finished:\ninjected",
        .is_error = false,
        .cancelled = false,
        .user_stopped = false,
        .deliver = true,
    } });
    try std.testing.expectEqual(@as(usize, 1), s.pending_background.items.len);
}

test "ui frees promoted permission requests once installed" {
    const a = std.testing.allocator;
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();
    const scopes = [_][]const u8{"a"};
    _ = s.onMsg(.{ .PermissionRequest = .{ .tool = "bash", .scopes = &scopes, .id = 1, .label = "one" } });
    _ = s.onMsg(.{ .PermissionRequest = .{ .tool = "bash", .scopes = &scopes, .id = 2, .label = "two" } });
    _ = s.onMsg(.{ .PermissionRequest = .{ .tool = "bash", .scopes = &scopes, .id = 3, .label = "three" } });
    try std.testing.expectEqual(@as(u64, 1), s.permission_id);
    s.clearPermission();
    try std.testing.expectEqual(@as(u64, 2), s.permission_id);
    s.clearPermission();
    try std.testing.expectEqual(@as(u64, 3), s.permission_id);
    s.clearPermission();
    try std.testing.expect(!s.permissionPending());
}

test "ui preserves a displaced task permission prompt when a legacy request arrives" {
    const a = std.testing.allocator;
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();
    const scopes = [_][]const u8{"scope-5"};
    _ = s.onMsg(.{ .PermissionRequest = .{
        .tool = "bash",
        .scopes = &scopes,
        .id = 5,
        .label = "task prompt",
    } });
    try std.testing.expectEqual(@as(u64, 5), s.permission_id);
    _ = s.onMsg(.{ .PermissionRequest = .{
        .tool = "edit",
        .scopes = &.{},
        .id = 0,
        .label = "",
    } });
    try std.testing.expectEqual(@as(u64, 0), s.permission_id);
    s.clearPermission();
    try std.testing.expectEqual(@as(u64, 5), s.permission_id);
    try std.testing.expectEqualStrings("bash", s.permission.?.tool);
    try std.testing.expectEqualStrings("task prompt", s.permission.?.label);
    s.clearPermission();
    try std.testing.expect(!s.permissionPending());

    // Legacy id-0 replacement keeps its old behavior (no queueing).
    _ = s.onMsg(.{ .PermissionRequest = .{ .tool = "bash", .scopes = &.{}, .id = 0, .label = "one" } });
    _ = s.onMsg(.{ .PermissionRequest = .{ .tool = "edit", .scopes = &.{}, .id = 0, .label = "two" } });
    try std.testing.expectEqual(@as(usize, 0), s.pending_permissions.items.len);
    try std.testing.expectEqualStrings("edit", s.permission.?.tool);
    try std.testing.expectEqualStrings("two", s.permission.?.label);
}

test "ui drops permission prompts when their task ends" {
    const a = std.testing.allocator;
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();
    const scopes = [_][]const u8{"scope"};
    const make_status = struct {
        fn make(id: []const u8, status: tasks.TaskStatus) UiMsg {
            return .{ .TaskStatus = .{
                .id = id,
                .description = "d",
                .subagent_type = "research",
                .model_spec = "p/m",
                .status = status,
                .background = true,
                .movable = false,
                .started_at = 1,
                .finished_at = 2,
                .duration_ns = 1000,
                .stats = .{},
                .is_error = false,
            } };
        }
    }.make;

    // Active prompt for t-1, queued prompt for t-2.
    _ = s.onMsg(.{ .PermissionRequest = .{
        .tool = "bash",
        .scopes = &scopes,
        .id = 5,
        .label = "t1",
        .task_id = "t-1",
    } });
    _ = s.onMsg(.{ .PermissionRequest = .{
        .tool = "bash",
        .scopes = &scopes,
        .id = 6,
        .label = "t2",
        .task_id = "t-2",
    } });
    try std.testing.expectEqual(@as(u64, 5), s.permission_id);
    _ = s.onMsg(make_status("t-1", .cancelled));
    try std.testing.expect(s.permissionPending());
    try std.testing.expectEqual(@as(u64, 6), s.permission_id);
    try std.testing.expectEqualStrings("t-2", s.permission_task_id);
    _ = s.onMsg(make_status("t-1", .cancelled));
    try std.testing.expectEqual(@as(u64, 6), s.permission_id);

    // Queued prompt for a finished task never appears.
    _ = s.onMsg(.{ .PermissionRequest = .{
        .tool = "bash",
        .scopes = &scopes,
        .id = 7,
        .label = "t3",
        .task_id = "t-3",
    } });
    _ = s.onMsg(make_status("t-3", .done));
    _ = s.onMsg(.{ .PermissionRequest = .{
        .tool = "bash",
        .scopes = &scopes,
        .id = 8,
        .label = "t4",
        .task_id = "t-4",
    } });
    _ = s.onMsg(make_status("t-2", .@"error"));
    try std.testing.expect(s.permissionPending());
    try std.testing.expectEqual(@as(u64, 8), s.permission_id);
    try std.testing.expectEqualStrings("t-4", s.permission_task_id);
    _ = s.onMsg(make_status("t-4", .done));
    try std.testing.expect(!s.permissionPending());
}

test "ui renders live sub-agent rows under the task tool block" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();
    _ = s.pushEntry(.User, "hello");
    s.configureLive(true, 2);

    _ = s.onMsg(.{ .ToolCall = .{ .id = "call-1", .name = "task", .summary = "look around", .invocation_id = "inv-1" } });
    const make_status = struct {
        fn make(invocation_id: []const u8, status: tasks.TaskStatus) UiMsg {
            return .{ .TaskStatus = .{
                .id = "t-live",
                .description = "look around",
                .subagent_type = "research",
                .model_spec = "p/m",
                .status = status,
                .background = true,
                .movable = false,
                .started_at = 1,
                .finished_at = if (status == .running) null else 2,
                .duration_ns = 1000,
                .stats = .{},
                .is_error = false,
                .invocation_id = invocation_id,
            } };
        }
    }.make;
    const make_event = struct {
        fn make(kind: task_ui.AgentKind, id: []const u8, name: []const u8, text: []const u8) UiMsg {
            return .{ .TaskAgentEvent = .{
                .task_id = "t-live",
                .description = "look around",
                .kind = kind,
                .id = id,
                .name = name,
                .text = text,
                .output = "",
                .annotation = "",
                .is_error = false,
            } };
        }
    }.make;
    _ = s.onMsg(make_status("inv-1", .running));
    _ = s.onMsg(make_event(.tool_call, "c1", "bash", "ls -la"));
    _ = s.onMsg(make_event(.delta, "", "", "working"));
    _ = s.onMsg(make_event(.notice, "", "", "act-2"));
    _ = s.onMsg(make_event(.notice, "", "", "act-3"));
    _ = s.onMsg(make_event(.notice, "", "", "act-4"));

    var app = tui.TestApp(UiMsg).new(a, 70, 24);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("task> look around"));
    try std.testing.expect(!app.contains("task> t-live look around"));
    try std.testing.expect(app.contains("· act-4"));
    try std.testing.expect(app.contains("· act-3"));
    try std.testing.expect(!app.contains("· act-2"));
    try std.testing.expect(!app.contains("tool> bash ls -la"));
    try std.testing.expect(!app.contains("assistant> working"));
    try std.testing.expect(app.contains("… 3 more steps · Ctrl+O expands"));
    try std.testing.expect(try testFindRow(&app, "task> look around") < try testFindRow(&app, "· act-4"));

    // Wider cap shows all but the oldest entries.
    s.configureLive(true, 4);
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("assistant> working"));
    try std.testing.expect(app.contains("· act-2"));
    try std.testing.expect(!app.contains("tool> bash ls -la"));
    try std.testing.expect(app.contains("… 1 more steps · Ctrl+O expands"));

    // Expanding the block shows every live step.
    s.configureLive(true, 2);
    const tool_idx: u64 = 1;
    try std.testing.expect(s.toggleBlock(tool_idx));
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("tool> bash ls -la"));
    try std.testing.expect(app.contains("assistant> working"));
    try std.testing.expect(app.contains("· act-2"));
    try std.testing.expect(!app.contains("more steps"));
    try std.testing.expect(s.toggleBlock(tool_idx));

    // New events update the rows.
    _ = s.onMsg(make_event(.notice, "", "", "late-event"));
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("· late-event"));

    // live=false hides live rows but keeps the tool block.
    s.configureLive(false, 2);
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("task> look around"));
    try std.testing.expect(!app.contains("· late-event"));
    try std.testing.expect(!app.contains("tool> bash ls -la"));
    s.configureLive(true, 2);
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("· late-event"));

    // Completion removes the live rows while the block remains.
    _ = s.onMsg(make_status("inv-1", .done));
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("task> look around"));
    try std.testing.expect(!app.contains("· late-event"));
    try std.testing.expect(!app.contains("tool> bash ls -la"));
    try std.testing.expect(!app.contains("more steps"));
}

test "ui keeps live rows under background task receipt blocks until completion" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();
    s.configureLive(true, 3);

    _ = s.onMsg(.{ .ToolCall = .{ .id = "call-bg", .name = "task", .summary = "background job", .invocation_id = "inv-bg" } });
    _ = s.onMsg(.{ .ToolResult = .{
        .id = "call-bg",
        .name = "task",
        .text = "Started background task t-bg",
        .output = "Started background task t-bg",
        .annotation = "background",
        .is_error = false,
    } });
    const make_status = struct {
        fn make(status: tasks.TaskStatus) UiMsg {
            return .{ .TaskStatus = .{
                .id = "t-bg",
                .description = "background job",
                .subagent_type = "research",
                .model_spec = "p/m",
                .status = status,
                .background = true,
                .movable = false,
                .started_at = 1,
                .finished_at = if (status == .running) null else 2,
                .duration_ns = 1000,
                .stats = .{},
                .is_error = false,
                .invocation_id = "inv-bg",
            } };
        }
    }.make;
    _ = s.onMsg(make_status(.running));
    _ = s.onMsg(.{ .TaskAgentEvent = .{
        .task_id = "t-bg",
        .description = "background job",
        .kind = .notice,
        .id = "",
        .name = "",
        .text = "bg-step",
        .output = "",
        .annotation = "",
        .is_error = false,
    } });

    var app = tui.TestApp(UiMsg).new(a, 70, 20);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("task> background job"));
    try std.testing.expect(app.contains("Started background task t-bg"));
    try std.testing.expect(app.contains("· bg-step"));
    try std.testing.expect(try testFindRow(&app, "task> background job") < try testFindRow(&app, "Started background task t-bg"));
    try std.testing.expect(try testFindRow(&app, "Started background task t-bg") < try testFindRow(&app, "· bg-step"));

    _ = s.onMsg(make_status(.done));
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("task> background job"));
    try std.testing.expect(app.contains("Started background task t-bg"));
    try std.testing.expect(!app.contains("· bg-step"));
}

test "ui nests concurrent task live rows under their own blocks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();
    s.configureLive(true, 3);

    _ = s.onMsg(.{ .ToolCall = .{ .id = "call-a", .name = "task", .summary = "one", .invocation_id = "inv-a" } });
    _ = s.onMsg(.{ .ToolCall = .{ .id = "call-b", .name = "task", .summary = "two", .invocation_id = "inv-b" } });
    _ = s.onMsg(.{ .ToolCall = .{ .id = "call-c", .name = "task", .summary = "three", .invocation_id = "inv-c" } });
    const make_status = struct {
        fn make(id: []const u8, invocation_id: []const u8, description: []const u8) UiMsg {
            return .{ .TaskStatus = .{
                .id = id,
                .description = description,
                .subagent_type = "research",
                .model_spec = "p/m",
                .status = .running,
                .background = true,
                .movable = false,
                .started_at = 1,
                .finished_at = null,
                .duration_ns = 0,
                .stats = .{},
                .is_error = false,
                .invocation_id = invocation_id,
            } };
        }
    }.make;
    const make_event = struct {
        fn make(task_id: []const u8, description: []const u8, text: []const u8) UiMsg {
            return .{ .TaskAgentEvent = .{
                .task_id = task_id,
                .description = description,
                .kind = .notice,
                .id = "",
                .name = "",
                .text = text,
                .output = "",
                .annotation = "",
                .is_error = false,
            } };
        }
    }.make;
    _ = s.onMsg(make_status("t-a", "inv-a", "one"));
    _ = s.onMsg(make_status("t-b", "inv-b", "two"));
    _ = s.onMsg(make_status("t-c", "inv-c", "three"));
    _ = s.onMsg(make_event("t-a", "one", "alpha"));
    _ = s.onMsg(make_event("t-b", "two", "bravo"));
    _ = s.onMsg(make_event("t-c", "three", "charlie"));

    var app = tui.TestApp(UiMsg).new(a, 70, 24);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("task> one"));
    try std.testing.expect(app.contains("task> two"));
    try std.testing.expect(app.contains("task> three"));
    const r1 = try testFindRow(&app, "task> one");
    const ra = try testFindRow(&app, "· alpha");
    const r2 = try testFindRow(&app, "task> two");
    const rb = try testFindRow(&app, "· bravo");
    const r3 = try testFindRow(&app, "task> three");
    const rc = try testFindRow(&app, "· charlie");
    try std.testing.expect(r1 < ra and ra < r2 and r2 < rb and rb < r3 and r3 < rc);

    const findBlock = struct {
        fn find(state: *UiState, needle: []const u8) ?u64 {
            for (state.lines.items) |line| {
                if (std.mem.indexOf(u8, line.text, needle) != null) return line.block orelse std.math.maxInt(u64);
            }
            return null;
        }
    }.find;
    const block_a = findBlock(&s, "task> one") orelse return error.TestUnexpectedResult;
    const block_b = findBlock(&s, "task> two") orelse return error.TestUnexpectedResult;
    const block_c = findBlock(&s, "task> three") orelse return error.TestUnexpectedResult;
    try std.testing.expect(block_a != block_b and block_b != block_c and block_a != block_c);
    try std.testing.expectEqual(block_a, findBlock(&s, "alpha").?);
    try std.testing.expectEqual(block_b, findBlock(&s, "bravo").?);
    try std.testing.expectEqual(block_c, findBlock(&s, "charlie").?);
}

test "ui configureLive clamps live lines and accepts config values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();
    try std.testing.expect(!s.live_tasks);
    try std.testing.expectEqual(@as(u32, 3), s.live_lines);
    s.configureLive(true, 0);
    try std.testing.expect(s.live_tasks);
    try std.testing.expectEqual(@as(u32, 1), s.live_lines);
    s.configureLive(true, 99);
    try std.testing.expectEqual(@as(u32, 12), s.live_lines);
}

test "ui distinguishes task blocks that reuse a provider call id" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();
    s.configureLive(true, 3);

    _ = s.onMsg(.{ .ToolCall = .{ .id = "call-1", .name = "task", .summary = "first", .invocation_id = "inv-first" } });
    _ = s.onMsg(.{ .ToolCall = .{ .id = "call-1", .name = "task", .summary = "second", .invocation_id = "inv-second" } });
    const make_status = struct {
        fn make(id: []const u8, invocation_id: []const u8, description: []const u8) UiMsg {
            return .{ .TaskStatus = .{
                .id = id,
                .description = description,
                .subagent_type = "research",
                .model_spec = "p/m",
                .status = .running,
                .background = true,
                .movable = false,
                .started_at = 1,
                .finished_at = null,
                .duration_ns = 0,
                .stats = .{},
                .is_error = false,
                .invocation_id = invocation_id,
            } };
        }
    }.make;
    const make_event = struct {
        fn make(task_id: []const u8, description: []const u8, text: []const u8) UiMsg {
            return .{ .TaskAgentEvent = .{
                .task_id = task_id,
                .description = description,
                .kind = .notice,
                .id = "",
                .name = "",
                .text = text,
                .output = "",
                .annotation = "",
                .is_error = false,
            } };
        }
    }.make;
    _ = s.onMsg(make_status("t-first", "inv-first", "first"));
    _ = s.onMsg(make_status("t-second", "inv-second", "second"));
    _ = s.onMsg(make_event("t-first", "first", "first-step"));
    _ = s.onMsg(make_event("t-second", "second", "second-step"));

    var app = tui.TestApp(UiMsg).new(a, 70, 20);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("task> first"));
    try std.testing.expect(app.contains("task> second"));
    try std.testing.expect(app.contains("· first-step"));
    try std.testing.expect(app.contains("· second-step"));
    const r1 = try testFindRow(&app, "task> first");
    const ra = try testFindRow(&app, "· first-step");
    const r2 = try testFindRow(&app, "task> second");
    const rb = try testFindRow(&app, "· second-step");
    try std.testing.expect(r1 < ra and ra < r2 and r2 < rb);

    const findBlock = struct {
        fn find(state: *UiState, needle: []const u8) ?u64 {
            for (state.lines.items) |line| {
                if (std.mem.indexOf(u8, line.text, needle) != null) return line.block orelse std.math.maxInt(u64);
            }
            return null;
        }
    }.find;
    const block_first = findBlock(&s, "task> first") orelse return error.TestUnexpectedResult;
    const block_second = findBlock(&s, "task> second") orelse return error.TestUnexpectedResult;
    try std.testing.expect(block_first != block_second);
    try std.testing.expectEqual(block_first, findBlock(&s, "first-step").?);
    try std.testing.expectEqual(block_second, findBlock(&s, "second-step").?);
}

test "ui retains active background task blocks when a turn fails" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();
    s.configureLive(true, 3);

    _ = s.startTurn("hello");
    _ = s.onMsg(.{ .ToolCall = .{ .id = "call-bg", .name = "task", .summary = "bg job", .invocation_id = "inv-bg" } });
    const make_status = struct {
        fn make(status: tasks.TaskStatus) UiMsg {
            return .{ .TaskStatus = .{
                .id = "t-bg",
                .description = "bg job",
                .subagent_type = "research",
                .model_spec = "p/m",
                .status = status,
                .background = true,
                .movable = false,
                .started_at = 1,
                .finished_at = if (status == .running) null else 2,
                .duration_ns = 1000,
                .stats = .{},
                .is_error = false,
                .invocation_id = "inv-bg",
            } };
        }
    }.make;
    _ = s.onMsg(make_status(.running));
    _ = s.onMsg(.{ .TaskAgentEvent = .{
        .task_id = "t-bg",
        .description = "bg job",
        .kind = .notice,
        .id = "",
        .name = "",
        .text = "bg-progress",
        .output = "",
        .annotation = "",
        .is_error = false,
    } });

    var app = tui.TestApp(UiMsg).new(a, 70, 20);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("bg-progress"));

    s.onFailed("boom");
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("error: boom"));
    try std.testing.expect(app.contains("task> bg job"));
    try std.testing.expect(app.contains("· bg-progress"));

    _ = s.onMsg(make_status(.done));
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("task> bg job"));
    try std.testing.expect(!app.contains("· bg-progress"));
}

test "ui clear conversation keeps active background task blocks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = UiState.new(a, "test/test-model");
    defer s.deinit();
    s.configureLive(true, 3);

    _ = s.pushEntry(.User, "hello");
    _ = s.onMsg(.{ .ToolCall = .{ .id = "call-clear", .name = "task", .summary = "clear job", .invocation_id = "inv-clear" } });
    const make_status = struct {
        fn make(status: tasks.TaskStatus) UiMsg {
            return .{ .TaskStatus = .{
                .id = "t-clear",
                .description = "clear job",
                .subagent_type = "research",
                .model_spec = "p/m",
                .status = status,
                .background = true,
                .movable = false,
                .started_at = 1,
                .finished_at = if (status == .running) null else 2,
                .duration_ns = 1000,
                .stats = .{},
                .is_error = false,
                .invocation_id = "inv-clear",
            } };
        }
    }.make;
    _ = s.onMsg(make_status(.running));
    _ = s.onMsg(.{ .TaskAgentEvent = .{
        .task_id = "t-clear",
        .description = "clear job",
        .kind = .notice,
        .id = "",
        .name = "",
        .text = "clear-progress",
        .output = "",
        .annotation = "",
        .is_error = false,
    } });

    s.clearConversation();
    var app = tui.TestApp(UiMsg).new(a, 70, 20);
    defer app.deinit();
    try app.drawWith(&s, draw);
    try std.testing.expect(!app.contains("hello"));
    try std.testing.expect(app.contains("Conversation history cleared."));
    try std.testing.expect(app.contains("task> clear job"));
    try std.testing.expect(app.contains("· clear-progress"));

    _ = s.onMsg(make_status(.done));
    try app.drawWith(&s, draw);
    try std.testing.expect(app.contains("task> clear job"));
    try std.testing.expect(!app.contains("· clear-progress"));
}
