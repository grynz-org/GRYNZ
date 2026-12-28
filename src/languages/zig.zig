const std = @import("std");
const lang = @import("../languages.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const language: lang.Language = .{
    .id = "zig",
    .name = "Zig",
    .build_ext = &.{".zig"},
    .run_ext = &.{".zig"},
    .build = build,
    .run = run,
    .targets = true,
    .tools = &.{&tools.zig},
};

fn build(ctx: *Context, request: lang.Request) Error!Plan {
    const out = try lang.output(ctx, request, lang.suffix(request));
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.zig),
        .args = try lang.concat(ctx, &.{
            &.{ "build-exe", request.file, try ctx.print("-femit-bin={s}", .{out}) },
            if (request.target) |t| &.{ "-target", t.zig() } else &.{},
            if (request.release) &.{"-OReleaseSafe"} else &.{},
            try ctx.config.flags(ctx.arena, "zig"),
            request.args,
        }),
    }, "compiles one file to a native executable");
}

fn run(ctx: *Context, request: lang.Request) Error!Plan {
    return lang.compileAndRun(ctx, request, build);
}
