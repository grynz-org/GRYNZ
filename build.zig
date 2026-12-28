const std = @import("std");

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
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Run Grynz").dependOn(&run_cmd.step);
}
