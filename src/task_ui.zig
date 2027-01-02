//! TUI task picker and per-task transcript tab state + drawing.

const std = @import("std");
const vaxis = @import("vaxis");
const tasks = @import("tasks.zig");
const textlib = @import("text.zig");
const tui = @import("tui.zig");

pub const AgentKind = enum { thinking, delta, tool_pending, tool_call, tool_result, tool_skipped, notice, assistant_start };

pub const EntryKind = enum { text, thinking, tool, notice };
pub const EntryStatus = enum { running, ok, err };

pub const Entry = struct {
    kind: EntryKind,
    id: []const u8 = "",
    name: []const u8 = "",
    summary: []const u8 = "",
    text: []const u8 = "",
    output: []const u8 = "",
    annotation: []const u8 = "",
    status: EntryStatus = .running,
    pending: bool = false,
};

pub const View = struct {
    id: []const u8,
    description: []const u8,
    subagent_type: []const u8,
    model_spec: []const u8,
    invocation_id: []const u8 = "",
    status: tasks.TaskStatus = .queued,
    background: bool = false,
    movable: bool = false,
    stats: @import("subagent.zig").Stats = .{},
    started_at: ?i64 = null,
    finished_at: ?i64 = null,
    duration_ns: u64 = 0,
    is_error: bool = false,
    scroll_back: usize = 0,
    max_scroll: usize = 0,
    entries: std.ArrayList(Entry) = .empty,
    active_text: ?usize = null,
    active_thinking: ?usize = null,

    fn deinit(self: *View, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.description);
        allocator.free(self.subagent_type);
        allocator.free(self.model_spec);
        allocator.free(self.invocation_id);
        for (self.entries.items) |e| {
            allocator.free(e.id);
            allocator.free(e.name);
            allocator.free(e.summary);
            allocator.free(e.text);
            allocator.free(e.output);
            allocator.free(e.annotation);
        }
        self.entries.deinit(allocator);
    }
};

pub const State = struct {
    allocator: std.mem.Allocator,
    frame_arena: std.heap.ArenaAllocator,
    manager: ?*tasks.TaskManager = null,
    picker_open: bool = false,
    tab_id: ?[]const u8 = null,
    selected: usize = 0,
    picker_offset: usize = 0,
    picker_visible_rows: usize = 0,
    running_only: bool = false,
    snapshot: []tasks.TaskInfo = &.{},
    views: std.ArrayList(*View) = .empty,

    pub fn init(allocator: std.mem.Allocator) State {
        return .{ .allocator = allocator, .frame_arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *State) void {
        self.freeSnapshot();
        for (self.views.items) |v| {
            v.deinit(self.allocator);
            self.allocator.destroy(v);
        }
        self.views.deinit(self.allocator);
        self.views = .empty;
        if (self.tab_id) |id| self.allocator.free(id);
        self.tab_id = null;
        self.frame_arena.deinit();
    }

    pub fn setManager(self: *State, manager: ?*tasks.TaskManager) void {
        self.manager = manager;
    }

    fn freeSnapshot(self: *State) void {
        if (self.snapshot.len > 0) tasks.freeInfos(self.allocator, self.snapshot);
        self.snapshot = &.{};
    }

    pub fn refresh(self: *State) void {
        const manager = self.manager orelse return;
        const infos = manager.listInfos(self.allocator) catch return;
        self.freeSnapshot();
        self.snapshot = infos;
        sortSnapshot(self.snapshot);
        self.clampSelection();
        if (self.picker_offset >= self.visibleCount()) {
            self.picker_offset = if (self.visibleCount() > 0) self.visibleCount() - 1 else 0;
        }
    }

    pub fn clampSelection(self: *State) void {
        const count = self.visibleCount();
        if (count == 0) {
            self.selected = 0;
            return;
        }
        if (self.selected >= count) self.selected = count - 1;
    }

    fn visibleAt(self: *State, index: usize) ?tasks.TaskInfo {
        if (!self.running_only) {
            if (index >= self.snapshot.len) return null;
            return self.snapshot[index];
        }
        var seen: usize = 0;
        for (self.snapshot) |info| {
            if (info.status != .running and info.status != .queued) continue;
            if (seen == index) return info;
            seen += 1;
        }
        return null;
    }

    pub fn visibleCount(self: *State) usize {
        if (!self.running_only) return self.snapshot.len;
        var count: usize = 0;
        for (self.snapshot) |info| {
            if (info.status == .running or info.status == .queued) count += 1;
        }
        return count;
    }

    pub fn selectedInfo(self: *State) ?tasks.TaskInfo {
        return self.visibleAt(self.selected);
    }

    pub fn openPicker(self: *State) void {
        self.running_only = false;
        self.refresh();
        self.selected = 0;
        self.picker_offset = 0;
        self.clampSelection();
        self.picker_open = true;
        self.closeTab();
    }

    pub fn togglePicker(self: *State) void {
        if (self.picker_open) {
            self.closePicker();
        } else self.openPicker();
    }

    pub fn closePicker(self: *State) void {
        self.picker_open = false;
    }

    pub fn pickerMove(self: *State, delta: i64) void {
        const count = self.visibleCount();
        if (count == 0) {
            self.selected = 0;
            return;
        }
        const cur: i64 = @intCast(self.selected);
        var next = cur + delta;
        if (next < 0) next = 0;
        if (next >= @as(i64, @intCast(count))) next = @intCast(count - 1);
        self.selected = @intCast(next);
        self.ensureSelectedVisible(self.picker_visible_rows);
    }

    pub fn ensureSelectedVisible(self: *State, visible_rows: usize) void {
        if (visible_rows == 0) {
            self.picker_offset = 0;
            return;
        }
        if (self.selected < self.picker_offset) self.picker_offset = self.selected;
        if (self.selected >= self.picker_offset + visible_rows) {
            self.picker_offset = self.selected + 1 - visible_rows;
        }
    }

    pub fn openTask(self: *State, id: []const u8) void {
        if (self.tab_id) |old| self.allocator.free(old);
        self.tab_id = self.allocator.dupe(u8, id) catch null;
        self.picker_open = false;
        // Make sure a view exists (saved tasks have no live events).
        var desc: []const u8 = "";
        var kind: []const u8 = "research";
        var model: []const u8 = "";
        var invocation_id: []const u8 = "";
        var status: tasks.TaskStatus = .saved;
        var stats: @import("subagent.zig").Stats = .{};
        var background = false;
        var movable = false;
        for (self.snapshot) |info| {
            if (std.mem.eql(u8, info.id, id)) {
                desc = info.description;
                kind = info.subagent_type;
                model = info.model_spec;
                invocation_id = info.invocation_id;
                status = info.status;
                stats = info.stats;
                background = info.background;
                movable = info.movable;
                break;
            }
        }
        if (self.findView(id)) |existing| existing.scroll_back = 0;
        if (self.findView(id) == null) {
            const view = self.allocator.create(View) catch return;
            view.* = .{
                .id = self.allocator.dupe(u8, id) catch "",
                .description = self.allocator.dupe(u8, desc) catch "",
                .subagent_type = self.allocator.dupe(u8, kind) catch "",
                .model_spec = self.allocator.dupe(u8, model) catch "",
                .invocation_id = self.allocator.dupe(u8, invocation_id) catch "",
                .status = status,
                .background = background,
                .movable = movable,
                .stats = stats,
            };
            self.views.append(self.allocator, view) catch {};
        }
    }

    pub fn closeTab(self: *State) void {
        if (self.tab_id) |id| self.allocator.free(id);
        self.tab_id = null;
    }

    fn findView(self: *State, id: []const u8) ?*View {
        for (self.views.items) |v| {
            if (std.mem.eql(u8, v.id, id)) return v;
        }
        return null;
    }

    fn ensureView(self: *State, id: []const u8, description: []const u8, subagent_type: []const u8, model_spec: []const u8) ?*View {
        if (self.findView(id)) |v| {
            if (description.len > 0 and v.description.len == 0) {
                self.allocator.free(v.description);
                v.description = self.allocator.dupe(u8, description) catch "";
            }
            return v;
        }
        const view = self.allocator.create(View) catch return null;
        view.* = .{
            .id = self.allocator.dupe(u8, id) catch "",
            .description = self.allocator.dupe(u8, description) catch "",
            .subagent_type = self.allocator.dupe(u8, subagent_type) catch "",
            .model_spec = self.allocator.dupe(u8, model_spec) catch "",
        };
        self.views.append(self.allocator, view) catch {
            view.deinit(self.allocator);
            self.allocator.destroy(view);
            return null;
        };
        return view;
    }

    fn activeEntry(view: *View, active: ?usize) ?*Entry {
        const idx = active orelse return null;
        if (idx >= view.entries.items.len) return null;
        return &view.entries.items[idx];
    }

    fn appendEntry(self: *State, view: *View, entry: Entry) usize {
        const copy = Entry{
            .kind = entry.kind,
            .id = self.allocator.dupe(u8, entry.id) catch "",
            .name = self.allocator.dupe(u8, entry.name) catch "",
            .summary = self.allocator.dupe(u8, entry.summary) catch "",
            .text = self.allocator.dupe(u8, entry.text) catch "",
            .output = self.allocator.dupe(u8, entry.output) catch "",
            .annotation = self.allocator.dupe(u8, entry.annotation) catch "",
            .status = entry.status,
            .pending = entry.pending,
        };
        view.entries.append(self.allocator, copy) catch return 0;
        return view.entries.items.len - 1;
    }

    fn concat(self: *State, old: []const u8, add: []const u8) []const u8 {
        const next = std.mem.concat(self.allocator, u8, &.{ old, add }) catch return self.allocator.dupe(u8, old) catch "";
        self.allocator.free(old);
        return next;
    }

    pub fn updateStatus(self: *State, info: tasks.TaskInfo) void {
        const view = self.ensureView(info.id, info.description, info.subagent_type, info.model_spec) orelse return;
        if (self.manager != null) self.refresh();
        var effective = info;
        if (self.manager != null) {
            // The manager snapshot is authoritative and avoids reviving a
            // completed task with a delayed running notification.
            for (self.snapshot) |snap| {
                if (std.mem.eql(u8, snap.id, info.id)) {
                    effective = snap;
                    break;
                }
            }
        }
        if (effective.description.len > 0) {
            self.allocator.free(view.description);
            view.description = self.allocator.dupe(u8, effective.description) catch "";
        }
        if (effective.subagent_type.len > 0) {
            self.allocator.free(view.subagent_type);
            view.subagent_type = self.allocator.dupe(u8, effective.subagent_type) catch "";
        }
        if (effective.model_spec.len > 0) {
            self.allocator.free(view.model_spec);
            view.model_spec = self.allocator.dupe(u8, effective.model_spec) catch "";
        }
        if (effective.invocation_id.len > 0) {
            self.allocator.free(view.invocation_id);
            view.invocation_id = self.allocator.dupe(u8, effective.invocation_id) catch "";
        }
        view.status = effective.status;
        view.background = effective.background;
        view.movable = effective.movable;
        view.stats = effective.stats;
        view.started_at = effective.started_at;
        view.finished_at = effective.finished_at;
        view.duration_ns = effective.duration_ns;
        view.is_error = effective.is_error;
        self.clampSelection();
    }

    pub fn onAgentEvent(
        self: *State,
        task_id: []const u8,
        description: []const u8,
        kind: AgentKind,
        id: []const u8,
        name: []const u8,
        text: []const u8,
        output: []const u8,
        annotation: []const u8,
        is_error: bool,
    ) void {
        const view = self.ensureView(task_id, description, "", "") orelse return;
        switch (kind) {
            .assistant_start => {
                view.active_text = null;
                view.active_thinking = null;
            },
            .thinking => {
                if (activeEntry(view, view.active_thinking)) |e| {
                    if (e.kind == .thinking) {
                        e.text = self.concat(e.text, text);
                        return;
                    }
                }
                const idx = self.appendEntry(view, .{ .kind = .thinking, .text = text });
                view.active_thinking = idx;
                view.active_text = null;
            },
            .delta => {
                if (activeEntry(view, view.active_text)) |e| {
                    if (e.kind == .text) {
                        e.text = self.concat(e.text, text);
                        return;
                    }
                }
                const idx = self.appendEntry(view, .{ .kind = .text, .text = text });
                view.active_text = idx;
                view.active_thinking = null;
            },
            .tool_pending => {
                view.active_text = null;
                view.active_thinking = null;
                if (id.len > 0) {
                    for (view.entries.items) |*e| {
                        if (e.kind == .tool and e.pending and std.mem.eql(u8, e.id, id)) return;
                    }
                }
                _ = self.appendEntry(view, .{
                    .kind = .tool,
                    .id = id,
                    .name = name,
                    .status = .running,
                    .pending = true,
                    .text = text,
                });
            },
            .tool_call => {
                view.active_text = null;
                view.active_thinking = null;
                var found = false;
                for (view.entries.items) |*e| {
                    if (e.kind == .tool and e.pending and std.mem.eql(u8, e.id, id)) {
                        self.allocator.free(e.name);
                        e.name = self.allocator.dupe(u8, name) catch "";
                        self.allocator.free(e.summary);
                        e.summary = self.allocator.dupe(u8, text) catch "";
                        e.status = .running;
                        e.pending = false;
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    _ = self.appendEntry(view, .{
                        .kind = .tool,
                        .id = id,
                        .name = name,
                        .summary = text,
                        .status = .running,
                    });
                }
            },
            .tool_result => {
                var found = false;
                for (view.entries.items) |*e| {
                    if (e.kind == .tool and std.mem.eql(u8, e.id, id)) {
                        self.allocator.free(e.text);
                        e.text = self.allocator.dupe(u8, text) catch "";
                        self.allocator.free(e.output);
                        e.output = self.allocator.dupe(u8, output) catch "";
                        self.allocator.free(e.annotation);
                        e.annotation = self.allocator.dupe(u8, annotation) catch "";
                        e.status = if (is_error) .err else .ok;
                        e.pending = false;
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    _ = self.appendEntry(view, .{
                        .kind = .tool,
                        .id = id,
                        .name = name,
                        .summary = name,
                        .text = text,
                        .output = output,
                        .annotation = annotation,
                        .status = if (is_error) .err else .ok,
                    });
                }
            },
            .tool_skipped => {
                view.active_text = null;
                view.active_thinking = null;
                var found = false;
                for (view.entries.items) |*e| {
                    if (e.kind == .tool and std.mem.eql(u8, e.id, id)) {
                        const label = if (annotation.len > 0) annotation else text;
                        self.allocator.free(e.annotation);
                        e.annotation = self.allocator.dupe(u8, label) catch "";
                        e.status = .err;
                        e.pending = false;
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    _ = self.appendEntry(view, .{
                        .kind = .tool,
                        .id = id,
                        .name = name,
                        .summary = name,
                        .annotation = if (annotation.len > 0) annotation else text,
                        .status = .err,
                    });
                }
            },
            .notice => {
                _ = self.appendEntry(view, .{ .kind = .notice, .text = text });
            },
        }
    }

    pub fn scrollTab(self: *State, id: []const u8, delta: i64) void {
        const view = self.findView(id) orelse return;
        if (delta > 0) {
            const step: usize = @intCast(delta);
            view.scroll_back +|= step;
        } else if (delta < 0) {
            const step: usize = @intCast(-delta);
            view.scroll_back -|= step;
        }
    }

    pub fn viewFor(self: *State, id: []const u8) ?*View {
        return self.findView(id);
    }

    pub fn viewForInvocation(self: *const State, invocation_id: []const u8) ?*View {
        if (invocation_id.len == 0) return null;
        for (self.views.items) |v| {
            if (v.invocation_id.len > 0 and std.mem.eql(u8, v.invocation_id, invocation_id)) return v;
        }
        return null;
    }
};

fn sortSnapshot(snapshot: []tasks.TaskInfo) void {
    std.mem.sort(tasks.TaskInfo, snapshot, {}, tasks.infoLessThan);
}

fn formatDuration(allocator: std.mem.Allocator, ms: u64) ![]u8 {
    if (ms >= 60_000) return std.fmt.allocPrint(allocator, "{d}m{d}s", .{ ms / 60_000, (ms % 60_000) / 1000 });
    return std.fmt.allocPrint(allocator, "{d}.{d}s", .{ ms / 1000, (ms % 1000) / 100 });
}

pub fn pickerLine(allocator: std.mem.Allocator, info: tasks.TaskInfo, now: i64) ![]u8 {
    const status_text: []const u8 = if (info.status == .@"error") "error" else @tagName(info.status);
    const ms: u64 = if ((info.status == .running or info.status == .queued) and info.started_at != null and now >= info.started_at.? and info.started_at.? > 0)
        @intCast(@max(now - info.started_at.?, 0) * 1000)
    else
        info.duration_ns / 1_000_000;
    const dur = try formatDuration(allocator, ms);
    defer allocator.free(dur);
    return std.fmt.allocPrint(allocator, "{s} {s} {s} {s} {s} · {s} · {d} turns {d} calls", .{
        tasks.statusIcon(info.status),
        info.id,
        status_text,
        info.description,
        info.subagent_type,
        dur,
        info.stats.turns,
        info.stats.tool_calls,
    });
}

pub fn drawPicker(state: *State, win: vaxis.Window, th: tui.Theme, now: i64) void {
    _ = state.frame_arena.reset(.retain_capacity);
    const a = state.frame_arena.allocator();
    var row: u16 = 0;
    if (win.height == 0) return;
    tui.printRow(win, row, &.{.{ .text = " Tasks", .style = th.title }});
    row += 1;
    const count = state.visibleCount();
    const visible_rows: usize = if (win.height > 2) win.height - 2 else 0;
    state.picker_visible_rows = visible_rows;
    if (count == 0) {
        tui.printRow(win, row, &.{.{ .text = "  No tasks", .style = th.quiet }});
    } else {
        state.ensureSelectedVisible(visible_rows);
        var idx: usize = state.picker_offset;
        var drawn: usize = 0;
        while (idx < count and drawn < visible_rows and row + 1 < win.height) : (idx += 1) {
            const info = state.visibleAt(idx) orelse continue;
            const line = pickerLine(a, info, now) catch continue;
            const selected = idx == state.selected;
            var style = th.text;
            if (selected) style.reverse = true;
            if (info.is_error) style.fg = th.danger.fg;
            tui.printRow(win, row, &.{.{ .text = line, .style = style }});
            row += 1;
            drawn += 1;
        }
    }
    if (row < win.height) {
        tui.printRow(win, row, &.{.{ .text = " Up/Down · Enter open · Ctrl+S stop · Ctrl+D delete · Ctrl+R filter · Esc close", .style = th.faint }});
    }
}

const DrawLine = struct { prefix: []const u8, text: []const u8, style: vaxis.Style };

pub fn drawTaskTab(state: *State, win: vaxis.Window, th: tui.Theme, task_id: []const u8) void {
    _ = state.frame_arena.reset(.retain_capacity);
    const a = state.frame_arena.allocator();
    if (win.height == 0) return;
    const view = state.findView(task_id);
    var row: u16 = 0;
    const wm = tui.widthMethodFor(win.screen.width_method);
    if (view) |v| {
        const status_text: []const u8 = if (v.status == .@"error") "error" else @tagName(v.status);
        const header = fmtAlloc(a, "Task {s} · {s} · {s} · {s} · {s}", .{
            v.id, v.description, status_text, v.subagent_type, v.model_spec,
        });
        tui.printRow(win, row, &.{.{ .text = header, .style = th.title }});
        row += 1;
        var lines: std.ArrayList(DrawLine) = .empty;
        const width: u64 = @max(@as(u64, win.width), 1);
        for (v.entries.items) |e| {
            const label: []const u8 = switch (e.kind) {
                .text => "assistant> ",
                .thinking => "thinking> ",
                .tool => if (e.status == .running) "tool> " else if (e.status == .err) "tool!> " else "tool> ",
                .notice => "· ",
            };
            const style: vaxis.Style = switch (e.kind) {
                .thinking, .notice => th.quiet,
                .tool => if (e.status == .err) th.tool_error else if (e.status == .ok) th.tool_success else th.accent,
                .text => th.text,
            };
            const body = if (e.kind == .tool)
                if (e.summary.len > 0) e.summary else if (e.text.len > 0) e.text else e.name
            else
                e.text;
            var at: usize = 0;
            var first = true;
            const content = if (body.len == 0) " " else body;
            while (at <= content.len) {
                const chunk = textlib.nextWrappedLineWith(content, @intCast(@max(width -| 12, 1)), &at, wm);
                const prefix = if (first) label else "  ";
                const p_dup = a.dupe(u8, prefix) catch "";
                const t_dup = a.dupe(u8, chunk) catch "";
                lines.append(a, .{ .prefix = p_dup, .text = t_dup, .style = style }) catch {};
                first = false;
                if (at >= content.len) break;
            }
            if (e.kind == .tool and e.status != .running and e.output.len > 0 and
                !std.mem.eql(u8, e.output, body))
            {
                var out_at: usize = 0;
                var out_first = true;
                while (out_at <= e.output.len) {
                    const out_chunk = textlib.nextWrappedLineWith(
                        e.output,
                        @intCast(@max(width -| 12, 1)),
                        &out_at,
                        wm,
                    );
                    lines.append(a, .{
                        .prefix = if (out_first) "  │ " else "    ",
                        .text = a.dupe(u8, out_chunk) catch "",
                        .style = th.faint,
                    }) catch {};
                    out_first = false;
                    if (out_at >= e.output.len) break;
                }
            }
            if (e.kind == .tool and e.status != .running and e.annotation.len > 0) {
                lines.append(a, .{ .prefix = "  ", .text = a.dupe(u8, e.annotation) catch "", .style = th.faint }) catch {};
            }
        }
        const avail: usize = if (win.height > 2) win.height - 2 else 0;
        v.max_scroll = lines.items.len -| avail;
        if (v.scroll_back > v.max_scroll) v.scroll_back = v.max_scroll;
        const start: usize = (lines.items.len -| avail) -| v.scroll_back;
        var i = start;
        while (i < lines.items.len and row + 1 < win.height) : (i += 1) {
            const ln = lines.items[i];
            tui.printRow(win, row, &.{
                .{ .text = ln.prefix, .style = th.faint },
                .{ .text = ln.text, .style = ln.style },
            });
            row += 1;
        }
        if (row < win.height) {
            const hint = if (v.status == .running or v.status == .queued)
                " Type to steer this task · Ctrl+S stop · Esc back"
            else
                " Esc back";
            tui.printRow(win, row, &.{.{ .text = hint, .style = th.faint }});
        }
        return;
    }
    tui.printRow(win, row, &.{.{ .text = "Task transcript unavailable", .style = th.quiet }});
}

fn fmtAlloc(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) []u8 {
    return std.fmt.allocPrint(allocator, fmt, args) catch "";
}

test "task ui state stores streamed task events and renders picker lines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var state = State.init(a);
    defer state.deinit();
    state.onAgentEvent("t-1", "look around", .tool_pending, "c1", "bash", "", "", "", false);
    state.onAgentEvent("t-1", "look around", .tool_call, "c1", "bash", "ls -la", "", "", false);
    state.onAgentEvent("t-1", "look around", .tool_result, "c1", "bash", "out\nExit code: 0", "out", "Exit code: 0", false);
    state.onAgentEvent("t-1", "look around", .delta, "", "", "final answer", "", "", false);
    const view = state.viewFor("t-1") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), view.entries.items.len);
    try std.testing.expectEqualStrings("bash", view.entries.items[0].name);
    try std.testing.expectEqualStrings("ls -la", view.entries.items[0].summary);
    try std.testing.expect(view.entries.items[0].status == .ok);
    try std.testing.expectEqualStrings("final answer", view.entries.items[1].text);
    const info = tasks.TaskInfo{
        .id = "t-1",
        .description = "look around",
        .subagent_type = "research",
        .model_spec = "p/m",
        .status = .running,
        .background = false,
        .movable = true,
        .stats = .{ .turns = 1, .tool_calls = 1, .failed_tool_calls = 0 },
        .created_at = 100,
        .started_at = 100,
        .finished_at = null,
        .duration_ns = 0,
        .result_text = null,
        .is_error = false,
        .saved = false,
    };
    const line = try pickerLine(a, info, 101);
    try std.testing.expect(std.mem.indexOf(u8, line, "t-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "look around") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "research") != null);
}

test "task ui tool_skipped clears pending and marks the entry as an error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var state = State.init(a);
    defer state.deinit();
    state.onAgentEvent("t-1", "look around", .tool_pending, "c1", "bash", "", "", "", false);
    state.onAgentEvent("t-1", "look around", .tool_skipped, "c1", "bash", "Interrupted by a new message before this tool ran.", "Interrupted by a new message before this tool ran.", "", true);
    const view = state.viewFor("t-1") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), view.entries.items.len);
    const entry = view.entries.items[0];
    try std.testing.expect(!entry.pending);
    try std.testing.expect(entry.status == .err);
    try std.testing.expectEqualStrings("Interrupted by a new message before this tool ran.", entry.annotation);
}

test "task ui draw task tab does not free arena-owned rows" {
    const a = std.testing.allocator;
    var state = State.init(a);
    defer state.deinit();
    state.onAgentEvent("t-draw", "look around", .tool_call, "c1", "bash", "ls -la", "", "", false);
    state.onAgentEvent("t-draw", "look around", .tool_result, "c1", "bash", "out\nExit code: 0", "out-detail", "Exit code: 0", false);
    state.onAgentEvent("t-draw", "look around", .delta, "", "", "final answer", "", "", false);
    const DrawCtx = struct {
        state: *State,
        task_id: []const u8,
        fn draw(self: *@This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            drawTaskTab(self.state, win, th, self.task_id);
        }
    };
    var app = tui.TestApp(u32).new(a, 48, 12);
    defer app.deinit();
    var ctx = DrawCtx{ .state = &state, .task_id = "t-draw" };
    try app.drawWith(&ctx, DrawCtx.draw);
    try std.testing.expect(app.contains("ls -la"));
    try std.testing.expect(app.contains("out-detail"));
    try std.testing.expect(app.contains("final answer"));

    state.snapshot = try a.alloc(tasks.TaskInfo, 1);
    state.snapshot[0] = .{
        .id = try a.dupe(u8, "t-pick"),
        .description = try a.dupe(u8, "pick me"),
        .subagent_type = try a.dupe(u8, "research"),
        .model_spec = try a.dupe(u8, "p/m"),
        .status = .running,
        .background = false,
        .movable = true,
        .stats = .{},
        .created_at = 100,
        .started_at = 100,
        .finished_at = null,
        .duration_ns = 0,
        .result_text = null,
        .is_error = false,
        .saved = false,
    };
    const PickerCtx = struct {
        state: *State,
        fn draw(self: *@This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            drawPicker(self.state, win, th, @intCast(now / 1_000_000_000));
        }
    };
    var picker_ctx = PickerCtx{ .state = &state };
    try app.drawWith(&picker_ctx, PickerCtx.draw);
    try std.testing.expect(app.contains("t-pick"));
    try std.testing.expect(app.contains("pick me"));
}

test "task ui picker snapshot sorts running tasks first" {
    const make = struct {
        fn make(id: []const u8, status: tasks.TaskStatus, created_at: i64) tasks.TaskInfo {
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
    var infos = [_]tasks.TaskInfo{ make("done", .done, 100), make("running", .running, 10) };
    sortSnapshot(&infos);
    try std.testing.expectEqualStrings("running", infos[0].id);
    var reversed = [_]tasks.TaskInfo{ make("running", .running, 10), make("done", .done, 100) };
    sortSnapshot(&reversed);
    try std.testing.expectEqualStrings("running", reversed[0].id);
}

test "task ui clamps selection after filtering shrinks visible rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var state = State.init(a);
    defer state.deinit();
    const infos = try a.alloc(tasks.TaskInfo, 2);
    for (infos, 0..) |*info, i| {
        info.* = .{
            .id = try std.fmt.allocPrint(a, "t-{d}", .{i}),
            .description = "running",
            .subagent_type = "research",
            .model_spec = "p/m",
            .status = .running,
            .background = false,
            .movable = false,
            .stats = .{},
            .created_at = @intCast(i),
            .started_at = 1,
            .finished_at = null,
            .duration_ns = 0,
            .result_text = null,
            .is_error = false,
            .saved = false,
        };
    }
    state.snapshot = infos;
    state.running_only = true;
    state.selected = 1;
    try std.testing.expect(state.selectedInfo() != null);
    state.snapshot[1].status = .done;
    state.clampSelection();
    try std.testing.expectEqual(@as(usize, 0), state.selected);
    try std.testing.expect(state.selectedInfo() != null);
    try std.testing.expectEqualStrings("t-0", state.selectedInfo().?.id);
    state.snapshot = &.{};
}

test "task ui picker scrolls to keep the selected row visible" {
    const a = std.testing.allocator;
    var state = State.init(a);
    defer state.deinit();
    const infos = try a.alloc(tasks.TaskInfo, 8);
    for (infos, 0..) |*info, i| {
        info.* = .{
            .id = try std.fmt.allocPrint(a, "id-{d}", .{i}),
            .description = try a.dupe(u8, "desc"),
            .subagent_type = try a.dupe(u8, "research"),
            .model_spec = try a.dupe(u8, "p/m"),
            .status = .running,
            .background = false,
            .movable = false,
            .stats = .{},
            .created_at = @intCast(8 - i),
            .started_at = 1,
            .finished_at = null,
            .duration_ns = 0,
            .result_text = null,
            .is_error = false,
            .saved = false,
        };
    }
    state.snapshot = infos;
    state.selected = 0;
    state.picker_offset = 0;
    const PickerCtx = struct {
        state: *State,
        fn draw(self: *@This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            drawPicker(self.state, win, th, @intCast(now / 1_000_000_000));
        }
    };
    var ctx = PickerCtx{ .state = &state };
    var app = tui.TestApp(u32).new(a, 60, 5);
    defer app.deinit();
    try app.drawWith(&ctx, PickerCtx.draw);
    try std.testing.expect(app.contains("id-0"));
    state.pickerMove(6);
    try app.drawWith(&ctx, PickerCtx.draw);
    try std.testing.expectEqual(@as(usize, 6), state.selected);
    try std.testing.expect(app.contains("id-6"));
    try std.testing.expect(!app.contains("id-0"));
}

test "task ui task tab scrolls back through earlier rows" {
    const a = std.testing.allocator;
    var state = State.init(a);
    defer state.deinit();
    for (0..12) |i| {
        const text = try std.fmt.allocPrint(a, "notice-{d}", .{i});
        defer a.free(text);
        state.onAgentEvent("t-scroll", "d", .notice, "", "", text, "", "", false);
    }
    state.openTask("t-scroll");
    const DrawCtx = struct {
        state: *State,
        task_id: []const u8,
        fn draw(self: *@This(), win: vaxis.Window, th: tui.Theme, now: u64) void {
            _ = now;
            drawTaskTab(self.state, win, th, self.task_id);
        }
    };
    var ctx = DrawCtx{ .state = &state, .task_id = "t-scroll" };
    var app = tui.TestApp(u32).new(a, 40, 8);
    defer app.deinit();
    try app.drawWith(&ctx, DrawCtx.draw);
    try std.testing.expect(app.contains("notice-11"));
    try std.testing.expect(!app.contains("notice-0"));
    state.scrollTab("t-scroll", 100);
    try std.testing.expect(state.viewFor("t-scroll").?.scroll_back > 0);
    const scrolled = state.viewFor("t-scroll").?.scroll_back;
    state.onAgentEvent("t-scroll", "d", .notice, "", "", "notice-12", "", "", false);
    try std.testing.expectEqual(scrolled, state.viewFor("t-scroll").?.scroll_back);
    try app.drawWith(&ctx, DrawCtx.draw);
    try std.testing.expect(app.contains("notice-0"));
    try std.testing.expect(!app.contains("notice-11"));
    state.scrollTab("t-scroll", -1000);
    try std.testing.expectEqual(@as(usize, 0), state.viewFor("t-scroll").?.scroll_back);
}

test "task ui updateStatus stores and frees call ids for view lookup" {
    const a = std.testing.allocator;
    var state = State.init(a);
    defer state.deinit();
    state.onAgentEvent("t-plain", "plain", .notice, "", "", "hi", "", "", false);
    try std.testing.expect(state.viewForInvocation("") == null);
    try std.testing.expect(state.viewForInvocation("call-x") == null);

    const make = struct {
        fn make(invocation_id: []const u8) tasks.TaskInfo {
            return .{
                .id = "t-1",
                .description = "linked",
                .subagent_type = "research",
                .model_spec = "p/m",
                .status = .running,
                .background = true,
                .movable = false,
                .stats = .{},
                .created_at = 100,
                .started_at = 100,
                .finished_at = null,
                .duration_ns = 0,
                .result_text = null,
                .is_error = false,
                .saved = false,
                .invocation_id = invocation_id,
            };
        }
    }.make;

    state.updateStatus(make("call-x"));
    const view = state.viewForInvocation("call-x") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("t-1", view.id);
    try std.testing.expect(state.viewForInvocation("call-y") == null);

    state.updateStatus(make("call-y"));
    const replaced = state.viewForInvocation("call-y") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("t-1", replaced.id);
    try std.testing.expect(state.viewForInvocation("call-x") == null);
}
