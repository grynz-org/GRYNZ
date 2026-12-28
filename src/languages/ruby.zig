const lang = @import("../languages.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const language: lang.Language = .{
    .id = "ruby",
    .name = "Ruby",
    .run_ext = &.{".rb"},
    .run = run,
    .tools = &.{&tools.ruby},
};

fn run(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.ruby),
        .args = try lang.concat(ctx, &.{ try ctx.config.flags(ctx.arena, "ruby"), &.{request.file}, request.args }),
    }, "runs the script");
}
