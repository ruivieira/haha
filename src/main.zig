//! CLI entry point. Ported from the Blood `haha` app module: argument parsing,
//! `config` output, system prompt assembly, and choosing between the
//! full-screen chat UI and the line-mode REPL.

const std = @import("std");
const vaxis = @import("vaxis");
const chat = @import("chat.zig");
const chat_ui = @import("chat_ui.zig");
const config = @import("config.zig");
const http_client = @import("http_client.zig");
const instructions = @import("instructions.zig");
const plan = @import("plan.zig");
const skills = @import("skills.zig");
const tasks = @import("tasks.zig");
const test_support = @import("test_support.zig");
const tool = @import("tool.zig");

pub const panic = vaxis.Panic;

pub const CliArgs = struct {
    command: []const u8 = "chat",
    model: ?[]const u8 = null,
    max_steps: ?u64 = null,
    yolo: bool = false,
    plan: bool = false,
    help: bool = false,
};

pub const USAGE = "usage: haha [--model SPEC] [-m SPEC] [--max-steps N] [--yolo] [--plan] [chat]\n       haha config [--model SPEC] [-m SPEC]\n       haha --help | -h";

var parse_err_buf: [512]u8 = undefined;

fn parseErr(comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(&parse_err_buf, fmt, args) catch "invalid arguments";
}

pub fn parseArgs(args: []const []const u8) union(enum) { ok: CliArgs, err: []const u8 } {
    var command: []const u8 = "chat";
    var command_set = false;
    var model: ?[]const u8 = null;
    var max_steps: ?u64 = null;
    var yolo = false;
    var plan_mode = false;
    var help = false;
    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            help = true;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--model") or std.mem.eql(u8, arg, "-m")) {
            if (i + 1 >= args.len) {
                return .{ .err = parseErr("missing value for {s}", .{arg}) };
            }
            model = args[i + 1];
            i += 2;
            continue;
        }
        if (std.mem.eql(u8, arg, "--yolo")) {
            yolo = true;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--plan")) {
            plan_mode = true;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--max-steps")) {
            if (i + 1 >= args.len) {
                return .{ .err = parseErr("missing value for {s}", .{arg}) };
            }
            const raw = args[i + 1];
            const parsed = std.fmt.parseInt(u64, raw, 10) catch {
                return .{ .err = parseErr("invalid value for --max-steps: '{s}'", .{raw}) };
            };
            if (parsed == 0) {
                return .{ .err = "--max-steps must be at least 1" };
            }
            max_steps = parsed;
            i += 2;
            continue;
        }
        if (std.mem.eql(u8, arg, "chat") or std.mem.eql(u8, arg, "config")) {
            if (command_set) {
                return .{ .err = parseErr("unexpected argument '{s}'", .{arg}) };
            }
            command = arg;
            command_set = true;
            i += 1;
            continue;
        }
        return .{ .err = parseErr("unknown argument '{s}'", .{arg}) };
    }
    return .{ .ok = .{
        .command = command,
        .model = model,
        .max_steps = max_steps,
        .yolo = yolo,
        .plan = plan_mode,
        .help = help,
    } };
}

const HostOutput = struct {
    io: std.Io,

    fn writeOutFn(ctx: ?*anyopaque, data: []const u8) anyerror!void {
        const self: *HostOutput = @ptrCast(@alignCast(ctx.?));
        try std.Io.File.stdout().writeStreamingAll(self.io, data);
    }

    fn writeErrFn(ctx: ?*anyopaque, data: []const u8) anyerror!void {
        const self: *HostOutput = @ptrCast(@alignCast(ctx.?));
        try std.Io.File.stderr().writeStreamingAll(self.io, data);
    }

    fn output(self: *HostOutput) test_support.Output {
        return .{
            .ctx = self,
            .write_out_fn = writeOutFn,
            .write_err_fn = writeErrFn,
        };
    }
};

fn printErr(arena: std.mem.Allocator, out: test_support.Output, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(arena, fmt, args) catch return;
    out.writeErr(text) catch {};
}

fn readAllStdin(allocator: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = std.posix.read(0, &buf) catch |err| return err;
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

pub fn main(init: std.process.Init) u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var host_out = HostOutput{ .io = io };
    const out = host_out.output();

    const raw_args = init.minimal.args.toSlice(arena) catch {
        printErr(arena, out, "error: out of memory\n", .{});
        return 1;
    };
    var args_list: std.ArrayList([]const u8) = .empty;
    if (raw_args.len > 1) {
        for (raw_args[1..]) |arg| {
            args_list.append(arena, arg) catch {
                printErr(arena, out, "error: out of memory\n", .{});
                return 1;
            };
        }
    }

    const cli = switch (parseArgs(args_list.items)) {
        .ok => |c| c,
        .err => |message| {
            printErr(arena, out, "error: {s}\n", .{message});
            out.writeErr(USAGE) catch {};
            out.writeErr("\n") catch {};
            return 2;
        },
    };
    if (cli.help) {
        out.writeOut(USAGE) catch return 1;
        out.writeOut("\n") catch return 1;
        return 0;
    }

    var host_env = test_support.HostEnv{ .environ_map = init.environ_map };
    var host_fs = test_support.HostFs.init(io);
    var host_clock = test_support.HostClock.init(io);
    const env = host_env.env();
    const fs = host_fs.fs();
    const clock = host_clock.clock();

    const cfg = switch (config.resolve(arena, env, fs, cli.model, cli.max_steps)) {
        .ok => |c| c,
        .err => |message| {
            printErr(arena, out, "error: {s}\n", .{message});
            return 1;
        },
    };
    if (std.mem.eql(u8, cli.command, "config")) {
        const text = config.describe_masked(arena, cfg);
        out.writeOut(text) catch return 1;
        return 0;
    }

    for (cfg.permissions.faults) |fault| {
        printErr(arena, out, "warning: permissions.toml: {s}\n", .{fault});
    }

    const paths = switch (config.resolve_paths(arena, env)) {
        .ok => |p| p,
        .err => |message| {
            printErr(arena, out, "error: {s}\n", .{message});
            return 1;
        },
    };
    const initial_mode: plan.Mode = if (cli.plan) .plan else .build;

    http_client.initHost(io);

    const cwd_owned: ?[:0]u8 = std.process.currentPathAlloc(io, arena) catch null;
    const cwd: []const u8 = if (cwd_owned) |p| p else ".";
    const global_dir: ?[]const u8 = config.config_dir_optional(arena, env);
    const skill_service = arena.create(skills.Service) catch {
        printErr(arena, out, "error: out of memory\n", .{});
        return 1;
    };
    skill_service.* = .{
        .fs = fs,
        .env = env,
        .cwd = cwd,
        .config_dir = global_dir,
        .preset = cfg.skills.preset,
    };
    var registry = tool.Registry.init(arena, io, .{
        .config_dir = global_dir,
        .env = env,
        .cwd = cwd,
        .output = out,
        .skills = skill_service,
        .permissions = cfg.permissions,
        .yolo = cli.yolo,
        .audience = tool.Audience.main,
        .subagent_options = cfg.subagents,
    }) catch |err| {
        printErr(arena, out, "error: failed to initialize tool engine: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer registry.deinit();
    const system_prompt = instructions.systemPromptForWithHints(
        arena,
        fs,
        clock,
        cwd,
        global_dir,
        cfg.model_spec,
        registry.promptHints(),
    ) catch |err| {
        printErr(arena, out, "error: {s}\n", .{@errorName(err)});
        return 1;
    };

    const task_runtime: tasks.Runtime = .{
        .parent_cfg = cfg,
        .subagents = cfg.subagents,
        .providers = cfg.providers,
        .env = env,
        .fs = fs,
        .clock = clock,
        .cwd = cwd,
        .config_dir = global_dir,
        .state_dir = paths.state_dir,
        .skills = skill_service,
        .permissions = registry.permissions,
    };

    const is_tty = std.Io.File.stdin().isTty(io) catch false;
    if (is_tty) {
        chat_ui.run(init.gpa, io, init.environ_map, &registry, cfg, system_prompt, paths.state_dir, initial_mode, task_runtime) catch |err| {
            printErr(arena, out, "error: {s}\n", .{@errorName(err)});
            return 1;
        };
    } else {
        const input = readAllStdin(arena) catch |err| {
            printErr(arena, out, "error: {s}\n", .{@errorName(err)});
            return 1;
        };
        chat.runWithOptions(arena, io, &registry, cfg, system_prompt, input, false, out, .{
            .state_dir = paths.state_dir,
            .initial_mode = initial_mode,
            .task_runtime = task_runtime,
            .thread_allocator = init.gpa,
        }) catch |err| {
            printErr(arena, out, "error: {s}\n", .{@errorName(err)});
            return 1;
        };
    }
    return 0;
}

fn expectOk(res: @TypeOf(parseArgs(&.{}))) !CliArgs {
    return switch (res) {
        .ok => |v| v,
        .err => error.TestUnexpectedResult,
    };
}

fn expectErr(res: @TypeOf(parseArgs(&.{}))) ![]const u8 {
    return switch (res) {
        .ok => error.TestUnexpectedResult,
        .err => |msg| msg,
    };
}

test "parse_args parses chat, config, model, max steps and help" {
    const a = try expectOk(parseArgs(&.{}));
    try std.testing.expectEqualStrings("chat", a.command);
    try std.testing.expect(a.model == null);
    try std.testing.expect(a.max_steps == null);
    try std.testing.expect(!a.help);
    try std.testing.expect(!a.yolo);

    const b = try expectOk(parseArgs(&.{ "config", "--model", "openai/gpt" }));
    try std.testing.expectEqualStrings("config", b.command);
    try std.testing.expect(b.model != null and std.mem.eql(u8, b.model.?, "openai/gpt"));

    const c = try expectOk(parseArgs(&.{ "-m", "p/m", "chat" }));
    try std.testing.expectEqualStrings("chat", c.command);
    try std.testing.expect(c.model != null and std.mem.eql(u8, c.model.?, "p/m"));

    const d = try expectOk(parseArgs(&.{"--help"}));
    try std.testing.expect(d.help);

    const y = try expectOk(parseArgs(&.{ "--yolo", "chat" }));
    try std.testing.expect(y.yolo);
    try std.testing.expectEqualStrings("chat", y.command);

    const f = try expectOk(parseArgs(&.{ "--max-steps", "12", "chat" }));
    try std.testing.expectEqualStrings("chat", f.command);
    try std.testing.expect(f.max_steps != null and f.max_steps.? == 12);

    const plan_arg = try expectOk(parseArgs(&.{ "--plan", "chat" }));
    try std.testing.expect(plan_arg.plan);
    try std.testing.expectEqualStrings("chat", plan_arg.command);
    try std.testing.expect(!a.plan);

    const e = try expectErr(parseArgs(&.{"--model"}));
    try std.testing.expect(std.mem.indexOf(u8, e, "missing value") != null);

    const missing_steps = try expectErr(parseArgs(&.{"--max-steps"}));
    try std.testing.expect(std.mem.indexOf(u8, missing_steps, "missing value") != null);

    const bad_steps = try expectErr(parseArgs(&.{ "--max-steps", "abc" }));
    try std.testing.expect(std.mem.indexOf(u8, bad_steps, "invalid value for --max-steps") != null);

    const zero_steps = try expectErr(parseArgs(&.{ "--max-steps", "0" }));
    try std.testing.expect(std.mem.indexOf(u8, zero_steps, "at least 1") != null);
}
