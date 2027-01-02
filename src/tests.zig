const std = @import("std");

test {
    std.testing.refAllDecls(@This());
    _ = @import("agent.zig");
    _ = @import("chat.zig");
    _ = @import("checkpoint.zig");
    _ = @import("chat_ui.zig");
    _ = @import("config.zig");
    _ = @import("context.zig");
    _ = @import("http_client.zig");
    _ = @import("input.zig");
    _ = @import("instructions.zig");
    _ = @import("main.zig");
    _ = @import("markdown.zig");
    _ = @import("permissions.zig");
    _ = @import("permissions_config.zig");
    _ = @import("permission_ui.zig");
    _ = @import("plan.zig");
    _ = @import("plan_ui.zig");
    _ = @import("prompt.zig");
    _ = @import("provider.zig");
    _ = @import("schema.zig");
    _ = @import("session.zig");
    _ = @import("subagent.zig");
    _ = @import("skills.zig");
    _ = @import("syntax.zig");
    _ = @import("template.zig");
    _ = @import("task_ui.zig");
    _ = @import("tasks.zig");
    _ = @import("test_support.zig");
    _ = @import("text.zig");
    _ = @import("todo.zig");
    _ = @import("todo_ui.zig");
    _ = @import("toml.zig");
    _ = @import("tool.zig");
    _ = @import("tui.zig");
    _ = @import("ui.zig");
}
