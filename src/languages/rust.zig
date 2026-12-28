const std = @import("std");
const lang = @import("../languages.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const language: lang.Language = .{
    .id = "rust",
    .name = "Rust",
    .build_ext = &.{".rs"},
    .run_ext = &.{".rs"},
    .build = build,
    .run = run,
    .targets = true,
    .tools = &.{ &tools.rustc, &tools.cargo },
};

fn build(ctx: *Context, request: lang.Request) Error!Plan {
    const flags = try lang.concat(ctx, &.{ try ctx.config.flags(ctx.arena, "rust"), request.args });
    const triple = if (request.target) |t| try t.rust(ctx) else null;
    const linker = if (request.target) |t| t.rustLinker() else null;
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.rustc),
        .args = try lang.concat(ctx, &.{
            &.{ request.file, "-o", try lang.output(ctx, request, lang.suffix(request)) },
            // rustc on its own still defaults to the 2015 edition, and rejects
            // the option when it is given twice.
            if (hasEdition(flags)) &.{} else &.{"--edition=2021"},
            if (triple) |name| &.{ "--target", name } else &.{},
            if (linker) |name| &.{ "-C", try ctx.print("linker={s}", .{name}) } else &.{},
            if (request.release) &.{"-O"} else &.{},
            flags,
        }),
    }, "compiles one file to a native executable");
}

fn hasEdition(flags: []const []const u8) bool {
    for (flags) |flag| if (std.mem.startsWith(u8, flag, "--edition")) return true;
    return false;
}

fn run(ctx: *Context, request: lang.Request) Error!Plan {
    return lang.compileAndRun(ctx, request, build);
}
