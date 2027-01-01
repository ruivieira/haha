const std = @import("std");

const tool_engine_c_flags = [_][]const u8{
    "-std=c99",
    "-DJANET_SINGLE_THREADED",
    "-DJANET_NO_DYNAMIC_MODULES",
    "-DJANET_NO_EV",
    "-DJANET_NO_NET",
    "-DJANET_NO_FILEWATCH",
};

fn addToolEngine(b: *std.Build, module: *std.Build.Module) void {
    module.addIncludePath(b.path("src/tool_engine/janet"));
    module.addCSourceFile(.{
        .file = b.path("src/tool_engine/janet/janet.c"),
        .flags = &tool_engine_c_flags,
    });
    module.addCSourceFile(.{
        .file = b.path("src/tool_engine/janet/shim.c"),
        .flags = &tool_engine_c_flags,
    });
    module.link_libc = true;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });

    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_module.addImport("vaxis", vaxis.module("vaxis"));
    addToolEngine(b, exe_module);
    const exe = b.addExecutable(.{
        .name = "haha",
        .root_module = exe_module,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run haha");
    run_step.dependOn(&run_cmd.step);

    const test_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_module.addImport("vaxis", vaxis.module("vaxis"));
    addToolEngine(b, test_module);
    const tests = b.addTest(.{
        .root_module = test_module,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests.step);
}
