const std = @import("std");
const lang = @import("../languages.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const language: lang.Language = .{
    .id = "python",
    .name = "Python",
    .run_ext = &.{ ".py", ".pyw" },
    .run = run,
    .tools = &.{&tools.python},
};

fn run(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.python),
        .args = try lang.concat(ctx, &.{ try ctx.config.flags(ctx.arena, "python"), &.{request.file}, request.args }),
    }, "runs the script");
}
