const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const ecosystem: eco.Ecosystem = .{
    .id = "zig",
    .name = "Zig",
    .manifests = &.{"build.zig"},
    .release = true,
    .targets = true,
    .plan = plan,
    .needs = needs,
    .covers = covers,
    .links = links,
};

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    const release: []const []const u8 = if (r.release) &.{"--release=safe"} else &.{};
    const name: []const u8 = switch (r.action) {
        .build => {
            if (r.target != null and !eco.contains(try ctx.readIn(r.dir, "build.zig"), "standardTargetOptions"))
                return ctx.inapplicable("build.zig does not offer a choice of target (standardTargetOptions)", .{});
            const wanted: []const []const u8 = if (r.target) |t| try ctx.arena.dupe([]const u8, &.{try ctx.print("-Dtarget={s}", .{t.zig()})}) else &.{};
            return eco.single(ctx, r, &tools.zig, &.{ &.{"build"}, release, wanted, r.args }, "build.zig");
        },
        .deps => return eco.single(ctx, r, &tools.zig, &.{ &.{ "build", "--fetch" }, r.args }, "build.zig.zon"),
        .fmt => return eco.single(ctx, r, &tools.zig, &.{ &.{"fmt"}, if (r.check) &.{"--check"} else &.{}, r.args, &.{"."} }, "build.zig"),
        .lint => return ctx.inapplicable("Zig has no separate linter; the compiler does that job", .{}),
        .fix => return ctx.inapplicable("Zig has no separate linter, so there is nothing to fix problems with", .{}),
        .clean => return .{ .steps = &.{}, .reason = "Zig has no command for this", .remove = try eco.existing(ctx, r.dir, &.{ ".zig-cache", "zig-cache", "zig-out" }) },
        .run => r.bin orelse "run",
        .@"test" => "test",
    };
    const text = try ctx.readIn(r.dir, "build.zig");
    if (!eco.contains(text, try ctx.print("step(\"{s}\"", .{name})))
        return ctx.inapplicable("build.zig does not define a \"{s}\" step", .{name});
    const separator: []const []const u8 = if (r.args.len > 0) &.{"--"} else &.{};
    return eco.single(ctx, r, &tools.zig, &.{ try ctx.arena.dupe([]const u8, &.{ "build", name }), release, separator, r.args }, "a step defined in build.zig");
}

/// The string value of `.field = "..."` in a build.zig.zon file.
fn zonString(text: []const u8, field: []const u8, from: usize) ?struct { value: []const u8, end: usize } {
    var at = from;
    while (std.mem.indexOfPos(u8, text, at, field)) |i| {
        at = i + field.len;
        const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..i], '\n')) |n| n + 1 else 0;
        if (std.mem.indexOf(u8, text[line_start..i], "//") != null) continue;
        const rest = std.mem.trimStart(u8, text[at..], " \t=");
        if (rest.len == 0 or rest[0] != '"') continue;
        const end = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
        return .{ .value = rest[1..end], .end = at };
    }
    return null;
}

/// `zig fmt .` formats everything below, other projects included.
fn covers(_: *Context, _: []const u8, action: eco.Action) Error!bool {
    return action == .fmt;
}

fn needs(ctx: *Context, dir: []const u8) Error![]const eco.Need {
    var need: eco.Need = .{ .tool = &tools.zig, .source = "build.zig.zon" };
    if (try ctx.readIn(dir, "build.zig.zon")) |text| if (zonString(text, ".minimum_zig_version", 0)) |found| {
        need.requirement = try ctx.print(">={s}", .{found.value});
    };
    return ctx.arena.dupe(eco.Need, &.{need});
}

fn links(l: *eco.Links) Error!void {
    const text = try l.ctx.readIn(l.dir, "build.zig.zon") orelse return;
    var at: usize = 0;
    while (zonString(text, ".path", at)) |found| : (at = found.end) try l.path(found.value);
}

test zonString {
    const text = ".{ // .path = \"no\"\n .minimum_zig_version = \"0.17.1\",\n .path = \"../lib\" }";
    try std.testing.expectEqualStrings("0.17.1", zonString(text, ".minimum_zig_version", 0).?.value);
    try std.testing.expectEqualStrings("../lib", zonString(text, ".path", 0).?.value);
}
