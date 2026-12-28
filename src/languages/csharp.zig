const std = @import("std");
const lang = @import("../languages.zig");
const toolchain = @import("../toolchain.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Exit = @import("../context.zig").Exit;
const Plan = @import("../plan.zig").Plan;

pub const language: lang.Language = .{
    .id = "csharp",
    .name = "C#",
    .build_ext = &.{".cs"},
    .run_ext = &.{".cs"},
    .build = build,
    .run = run,
    .targets = true,
    .tools = &.{&tools.dotnet},
};

fn build(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = try dotnet(ctx),
        .args = try lang.concat(ctx, &.{
            &.{ "build", request.file, "--output", request.out orelse "." },
            if (request.target) |t| &.{ "--runtime", t.dotnet() } else &.{},
            if (request.release) &.{ "--configuration", "Release" } else &.{},
            try ctx.config.flags(ctx.arena, "csharp"),
            request.args,
        }),
    }, "compiles to a .NET program");
}

fn run(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = try dotnet(ctx),
        // Without --file, a project in the same directory would run instead.
        .args = try lang.concat(ctx, &.{
            &.{ "run", "--file", request.file },
            if (request.release) &.{ "--configuration", "Release" } else &.{},
            &.{"--"},
            request.args,
        }),
    }, ".NET 10 and newer run a source file directly");
}

fn dotnet(ctx: *Context) Error!tools.Resolved {
    const tool = try tools.resolve(ctx, &tools.dotnet);
    if (!tool.found) return tool;
    const installed = try toolchain.versionsOf(ctx, tool);
    if (installed.len > 0 and installed[0].major < 10)
        return ctx.fail(Exit.failure, "a single C# file needs the .NET 10 SDK or newer, and the newest here is {f}.\n  Install it with GRYNZ:  grynz toolchain install dotnet@10", .{installed[0]});
    return tool;
}
