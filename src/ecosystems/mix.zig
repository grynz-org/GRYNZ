const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const ecosystem: eco.Ecosystem = .{
    .id = "mix",
    .name = "Mix",
    .manifests = &.{"mix.exs"},
    .release = true,
    .plan = plan,
    .needs = needs,
    .links = links,
    .ownsNested = ownsNested,
};

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    const task: []const u8 = switch (r.action) {
        .build => "compile",
        .@"test" => "test",
        .deps => "deps.get",
        .run => if (eco.contains(try ctx.readIn(r.dir, "mix.exs"), "{:phoenix,")) "phx.server" else "run",
    };
    var s = try eco.step(ctx, r, &tools.mix, &.{ try ctx.arena.dupe([]const u8, &.{task}), r.args });
    if (r.release) s.env = &.{.{ .name = "MIX_ENV", .value = "prod" }};
    return .one(ctx.arena, s, "mix.exs");
}

/// Every string following `marker` in mix.exs.
const Strings = struct {
    text: []const u8,
    marker: []const u8,
    at: usize = 0,

    fn next(s: *Strings) ?[]const u8 {
        const i = std.mem.indexOfPos(u8, s.text, s.at, s.marker) orelse return null;
        const start = (std.mem.indexOfScalarPos(u8, s.text, i, '"') orelse return null) + 1;
        const end = std.mem.indexOfScalarPos(u8, s.text, start, '"') orelse return null;
        s.at = end + 1;
        return s.text[start..end];
    }
};

fn needs(ctx: *Context, dir: []const u8) Error![]const eco.Need {
    var it: Strings = .{ .text = try ctx.readIn(dir, "mix.exs") orelse "", .marker = "elixir:" };
    return ctx.arena.dupe(eco.Need, &.{.{ .tool = &tools.elixir, .requirement = it.next(), .source = "mix.exs" }});
}

fn links(l: *eco.Links) Error!void {
    var it: Strings = .{ .text = try l.ctx.readIn(l.dir, "mix.exs") orelse return, .marker = "path:" };
    while (it.next()) |path| try l.path(path);
}

fn ownsNested(ctx: *Context, dir: []const u8) Error!bool {
    return eco.contains(try ctx.readIn(dir, "mix.exs"), "apps_path:");
}
