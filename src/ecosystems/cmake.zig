const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Exit = @import("../context.zig").Exit;
const Locate = @import("../plan.zig").Locate;
const Plan = @import("../plan.zig").Plan;
const Step = @import("../plan.zig").Step;
const toml = @import("../toml.zig");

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
    const compile = try eco.step(ctx, r, &tools.cmake, &.{ try ctx.arena.dupe([]const u8, &.{ "--build", "build", "--config", mode }), if (r.bin) |name| try ctx.arena.dupe([]const u8, &.{ "--target", name }) else &.{}, if (r.action == .build) r.args else &.{} });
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
        .run => {
            // Only CMake knows what the program will be called and where it
            // goes. It says so after configuring, if this file asks for it.
            const program: tools.Resolved = .{
                .label = try ctx.print("build/{s}", .{r.bin orelse "<program>"}),
                .argv = try ctx.arena.dupe([]const u8, &.{try ctx.print("build/{s}", .{r.bin orelse "<program>"})}),
                .found = true,
                .spec = &tools.local,
            };
            const start: Step = .{ .tool = program, .args = r.args, .cwd = r.dir, .locate = .{ .find = findProgram, .name = r.bin, .mode = mode } };
            return .{
                .steps = try ctx.arena.dupe(Step, &.{ configure, compile, start }),
                .files = try ctx.arena.dupe(@import("../plan.zig").File, &.{.{ .path = try ctx.join(&.{ r.dir, "build", ".cmake", "api", "v1", "query", "codemodel-v2" }), .internal = true }}),
                .reason = "CMakeLists.txt; runs the program that CMake reports",
            };
        },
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

/// Reads the answer CMake left in build/.cmake/api/v1/reply.
fn findProgram(ctx: *Context, step: Step, wanted: Locate) Error!Step {
    const build_dir = try ctx.join(&.{ step.cwd.?, "build" });
    const reply = try ctx.join(&.{ build_dir, ".cmake", "api", "v1", "reply" });
    var index: ?[]const u8 = null;
    // Names contain the time, so the last one is the newest.
    for (try eco.filesIn(ctx, reply)) |name| if (std.mem.startsWith(u8, name, "index-")) {
        index = name;
    };
    const silent = "CMake did not report what it built. This needs CMake 3.14 or newer";
    const answer = try json(ctx, reply, index orelse return ctx.fail(Exit.failure, silent, .{}));
    const model = try json(ctx, reply, toml.string(answer, &.{ "reply", "codemodel-v2", "jsonFile" }) orelse return ctx.fail(Exit.failure, silent, .{}));

    var names: std.ArrayList([]const u8) = .empty;
    var path: ?[]const u8 = null;
    for (items(model, "configurations")) |configuration| {
        const name = toml.string(configuration, &.{"name"}) orelse "";
        if (name.len > 0 and !std.mem.eql(u8, name, wanted.mode)) continue;
        for (items(configuration, "targets")) |entry| {
            const target = try json(ctx, reply, toml.string(entry, &.{"jsonFile"}) orelse continue);
            if (!std.mem.eql(u8, toml.string(target, &.{"type"}) orelse "", "EXECUTABLE")) continue;
            const label = toml.string(target, &.{"name"}) orelse continue;
            if (wanted.name) |only| {
                if (!std.mem.eql(u8, only, label)) continue;
            } else if (!isOwn(toml.string(target, &.{ "paths", "source" }) orelse "")) continue;
            const artifacts = items(target, "artifacts");
            if (artifacts.len == 0) continue;
            path = try std.fs.path.resolve(ctx.arena, &.{ build_dir, toml.string(artifacts[0], &.{"path"}) orelse continue });
            try names.append(ctx.arena, label);
        }
    }
    if (names.items.len == 0) {
        if (wanted.name) |name| return ctx.fail(Exit.usage, "CMakeLists.txt builds no program called '{s}'", .{name});
        return ctx.fail(Exit.usage, "CMakeLists.txt builds no program, so there is nothing to run", .{});
    }
    if (names.items.len > 1) return ctx.fail(Exit.usage, "this project builds several programs. Pick one with --bin: {s}", .{try std.mem.join(ctx.arena, ", ", names.items)});
    var found = step;
    found.tool = try tools.program(ctx, path.?);
    return found;
}

/// Fetched dependencies live below the build directory or outside the project.
fn isOwn(source: []const u8) bool {
    return !std.fs.path.isAbsolute(source) and !std.mem.startsWith(u8, source, "build/") and !std.mem.startsWith(u8, source, "..");
}

fn items(value: std.json.Value, key: []const u8) []const std.json.Value {
    const list = toml.get(value, &.{key}) orelse return &.{};
    return if (list == .array) list.array.items else &.{};
}

fn json(ctx: *Context, dir: []const u8, name: []const u8) Error!std.json.Value {
    const text = try ctx.readIn(dir, name) orelse return ctx.fail(Exit.failure, "cannot read {s}{c}{s}", .{ dir, std.fs.path.sep, name });
    return std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{}) catch
        ctx.fail(Exit.failure, "{s}{c}{s} is not valid JSON", .{ dir, std.fs.path.sep, name });
}
