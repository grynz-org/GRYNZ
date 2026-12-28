const std = @import("std");
const lang = @import("../languages.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const language: lang.Language = .{
    .id = "javascript",
    .name = "JavaScript",
    .run_ext = &.{ ".js", ".mjs", ".cjs" },
    .run = run,
    .tools = &.{&tools.node},
};

fn run(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.node),
        .args = try lang.concat(ctx, &.{ try ctx.config.flags(ctx.arena, "javascript"), &.{request.file}, request.args }),
    }, "runs the script");
}
