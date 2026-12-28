const std = @import("std");
const lang = @import("../languages.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const language: lang.Language = .{
    .id = "go",
    .name = "Go",
    .build_ext = &.{".go"},
    .run_ext = &.{".go"},
    .build = build,
    .run = run,
    .targets = true,
    .tools = &.{&tools.go},
};

fn build(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.go),
        .args = try lang.concat(ctx, &.{
            &.{ "build", "-o", try lang.output(ctx, request, lang.suffix(request)) },
            try ctx.config.flags(ctx.arena, "go"),
            request.args,
            &.{request.file},
        }),
        .env = if (request.target) |t| try t.goEnv(ctx) else &.{},
    }, "compiles one file to a native executable");
}

/// Not `go run`, which reports every failing program as exit status 1.
fn run(ctx: *Context, request: lang.Request) Error!Plan {
    return lang.compileAndRun(ctx, request, build);
}
