const std = @import("std");
const lang = @import("../languages.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const language: lang.Language = .{
    .id = "elixir",
    .name = "Elixir",
    .build_ext = &.{".ex"},
    .run_ext = &.{ ".ex", ".exs" },
    .build = build,
    .run = run,
    .tools = &.{&tools.elixir},
};

fn build(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.elixirc),
        .args = try lang.concat(ctx, &.{
            if (request.out) |dir| &.{ "-o", dir } else &.{},
            try ctx.config.flags(ctx.arena, "elixir"),
            request.args,
            &.{request.file},
        }),
    }, "compiles to BEAM bytecode");
}

fn run(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.elixir),
        .args = try lang.concat(ctx, &.{ &.{request.file}, request.args }),
    }, "runs the script");
}
