const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const ecosystem: eco.Ecosystem = .{
    .id = "rebar",
    .name = "Rebar3",
    .manifests = &.{"rebar.config"},
    .plan = plan,
    .needs = needs,
    .ownsNested = ownsNested,
};

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    const task: []const []const u8 = switch (r.action) {
        .build => &.{"compile"},
        .@"test" => &.{"eunit"},
        .deps => &.{"get-deps"},
        .run => &.{"shell"},
    };
    return eco.single(ctx, r, &tools.rebar3, &.{ task, r.args }, "rebar.config");
}

fn needs(ctx: *Context, _: []const u8) Error![]const eco.Need {
    return ctx.arena.dupe(eco.Need, &.{ .{ .tool = &tools.erl }, .{ .tool = &tools.rebar3 } });
}

fn ownsNested(_: *Context, _: []const u8) Error!bool {
    return true;
}
