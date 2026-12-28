const std = @import("std");
const lang = @import("../languages.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const language: lang.Language = .{
    .id = "cpp",
    .name = "C++",
    .build_ext = &.{ ".cpp", ".cc", ".cxx", ".c++" },
    .run_ext = &.{ ".cpp", ".cc", ".cxx", ".c++" },
    .build = build,
    .run = run,
    .targets = true,
    .tools = &.{&tools.cxx},
};

fn build(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = if (request.target != null) try tools.insideZig(ctx, "c++") else try tools.resolve(ctx, &tools.cxx),
        .args = try lang.concat(ctx, &.{
            &.{ request.file, "-o", try lang.output(ctx, request, lang.suffix(request)) },
            if (request.target) |t| &.{ "-target", t.zig() } else &.{},
            if (request.release) &.{"-O2"} else &.{},
            try ctx.config.flags(ctx.arena, "cpp"),
            request.args,
        }),
    }, "compiles one file to a native executable");
}

fn run(ctx: *Context, request: lang.Request) Error!Plan {
    return lang.compileAndRun(ctx, request, build);
}
