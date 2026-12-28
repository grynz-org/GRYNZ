const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;
const Step = @import("../plan.zig").Step;

pub const ecosystem: eco.Ecosystem = .{
    .id = "cmake",
    .name = "CMake",
    .manifests = &.{"CMakeLists.txt"},
    .release = true,
    .plan = plan,
    .needs = needs,
    .ownsNested = ownsNested,
};

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    // Single-config generators read CMAKE_BUILD_TYPE; Visual Studio and Xcode
    // read --config. Each ignores the other.
    const mode = if (r.release) "Release" else "Debug";
    const configure = try eco.step(ctx, r, &tools.cmake, &.{ &.{ "-S", ".", "-B", "build" }, try ctx.arena.dupe([]const u8, &.{try ctx.print("-DCMAKE_BUILD_TYPE={s}", .{mode})}) });
    const compile = try eco.step(ctx, r, &tools.cmake, &.{ try ctx.arena.dupe([]const u8, &.{ "--build", "build", "--config", mode }), if (r.action == .build) r.args else &.{} });
    switch (r.action) {
        .build => return .{ .steps = try ctx.arena.dupe(Step, &.{ configure, compile }), .reason = "CMakeLists.txt; output goes to build/" },
        .@"test" => {
            const check = try eco.step(ctx, r, &tools.ctest, &.{ try ctx.arena.dupe([]const u8, &.{ "--test-dir", "build", "-C", mode, "--output-on-failure" }), r.args });
            return .{ .steps = try ctx.arena.dupe(Step, &.{ configure, compile, check }), .reason = "CMakeLists.txt; CTest runs what was built" };
        },
        .fmt => return ctx.inapplicable("CMake does not know how this project formats its code", .{}),
        .lint => return ctx.inapplicable("CMake has no linter of its own", .{}),
        .clean => {
            // Only a directory that CMake set up, not any directory of that name.
            const made = try ctx.existsIn(r.dir, "build/CMakeCache.txt");
            return .{ .steps = &.{}, .reason = "the directory 'grynz build' uses", .remove = if (made) try eco.existing(ctx, r.dir, &.{"build"}) else &.{} };
        },
        .run => return ctx.inapplicable("CMake does not record which program to run. Build it and start it from build/, or set  run = \"...\"  under [commands] in grynz.toml", .{}),
        .deps => return ctx.inapplicable("CMake has no standard way to install dependencies", .{}),
    }
}

fn needs(ctx: *Context, dir: []const u8) Error![]const eco.Need {
    var need: eco.Need = .{ .tool = &tools.cmake, .source = "CMakeLists.txt" };
    const text = try ctx.readIn(dir, "CMakeLists.txt") orelse "";
    if (std.mem.indexOf(u8, text, "cmake_minimum_required")) |i| {
        const end = std.mem.indexOfScalarPos(u8, text, i, ')') orelse text.len;
        const digits = std.mem.indexOfAnyPos(u8, text[0..end], i, "0123456789");
        if (digits) |d| {
            const stop = std.mem.indexOfNonePos(u8, text, d, "0123456789.") orelse text.len;
            need.requirement = try ctx.print(">={s}", .{std.mem.trimEnd(u8, text[d..stop], ".")});
        }
    }
    return ctx.arena.dupe(eco.Need, &.{ need, .{ .tool = &tools.cxx } });
}

fn ownsNested(_: *Context, _: []const u8) Error!bool {
    return true;
}
