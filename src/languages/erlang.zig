const std = @import("std");
const lang = @import("../languages.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;
const Step = @import("../plan.zig").Step;

pub const language: lang.Language = .{
    .id = "erlang",
    .name = "Erlang",
    .build_ext = &.{".erl"},
    .run_ext = &.{ ".erl", ".beam" },
    .build = build,
    .run = run,
    .tools = &.{ &tools.erlc, &tools.erl },
};

fn build(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.erlc),
        .args = try lang.concat(ctx, &.{
            if (request.out) |dir| &.{ "-o", dir } else &.{},
            try ctx.config.flags(ctx.arena, "erlang"),
            request.args,
            &.{request.file},
        }),
    }, "compiles to BEAM bytecode");
}

fn run(ctx: *Context, request: lang.Request) Error!Plan {
    if (std.ascii.endsWithIgnoreCase(request.file, ".beam")) {
        return .one(ctx.arena, try start(ctx, request, std.fs.path.dirname(request.file) orelse "."), "calls the entry function of a compiled module");
    }
    const dir = try lang.scratchDir(ctx);
    const compiled = try build(ctx, .{ .file = request.file, .out = dir });
    return .{
        .steps = try std.mem.concat(ctx.arena, Step, &.{ compiled.steps, &.{try start(ctx, request, dir)} }),
        .reason = "compiles to a temporary directory and calls the entry function",
        .scratch = dir,
    };
}

/// The entry function is `main` unless --entry says otherwise. Program
/// arguments are available through init:get_plain_arguments().
fn start(ctx: *Context, request: lang.Request, code_dir: []const u8) !Step {
    return .{
        .tool = try tools.resolve(ctx, &tools.erl),
        .args = try lang.concat(ctx, &.{
            &.{ "-noshell", "-pa", code_dir, "-s", lang.stem(request.file), request.entry orelse "main", "-s", "init", "stop" },
            if (request.args.len > 0) &.{"-extra"} else &.{},
            request.args,
        }),
    };
}
