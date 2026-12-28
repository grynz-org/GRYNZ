const lang = @import("../languages.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const language: lang.Language = .{
    .id = "php",
    .name = "PHP",
    .run_ext = &.{".php"},
    .run = run,
    .tools = &.{&tools.php},
};

fn run(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.php),
        .args = try lang.concat(ctx, &.{ try ctx.config.flags(ctx.arena, "php"), &.{request.file}, request.args }),
    }, "runs the script");
}
