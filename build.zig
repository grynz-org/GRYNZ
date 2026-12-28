const std = @import("std");
const manifest = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Release binaries ship without debug info; pass -Dstrip=false to keep it.
    const strip = b.option(bool, "strip", "Omit debug info (default: true in release modes)") orelse
        (optimize != .debug);

    const exe = b.addExecutable(.{
        .name = "grynz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
        }),
    });
    const build_info = b.addOptions();
    build_info.addOption([]const u8, "version", manifest.version);
    exe.root_module.addOptions("build_info", build_info);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Run Grynz").dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run unit tests (see also test-cli)");
    const unit_tests = b.addTest(.{ .root_module = exe.root_module });
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    const fake_tool = b.addExecutable(.{
        .name = "fake-tool",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/fake_tool.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const paths = b.addOptions();
    paths.addOptionPath("grynz", exe.getEmittedBin());
    paths.addOptionPath("fake", fake_tool.getEmittedBin());
    const integration_step = b.step("test-cli", "Run the grynz binary against temporary projects");
    // Separate programs, so they run at the same time.
    for ([_][]const u8{ "files", "new", "projects", "toolchains", "upgrade", "upkeep", "watch" }) |name| {
        const part = b.addTest(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("test/{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
            }),
        });
        part.root_module.addOptions("paths", paths);
        integration_step.dependOn(&b.addRunArtifact(part).step);
    }
}
