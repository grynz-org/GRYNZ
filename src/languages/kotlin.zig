const std = @import("std");
const lang = @import("../languages.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;
const Step = @import("../plan.zig").Step;

pub const language: lang.Language = .{
    .id = "kotlin",
    .name = "Kotlin",
    .build_ext = &.{".kt"},
    .run_ext = &.{ ".kt", ".kts" },
    .build = build,
    .run = run,
    .tools = &.{ &tools.kotlinc, &tools.java },
};

fn build(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.kotlinc),
        // Without the runtime inside, `java -jar` cannot start the result.
        .args = try lang.concat(ctx, &.{
            &.{ request.file, "-include-runtime", "-d", try lang.output(ctx, request, ".jar") },
            try ctx.config.flags(ctx.arena, "kotlin"),
            request.args,
        }),
    }, "compiles to a runnable jar");
}

fn run(ctx: *Context, request: lang.Request) Error!Plan {
    if (std.ascii.endsWithIgnoreCase(request.file, ".kts")) return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.kotlinc),
        .args = try lang.concat(ctx, &.{ &.{ "-script", request.file, "--" }, request.args }),
    }, "runs a Kotlin script");

    const dir = try lang.scratchDir(ctx);
    const compiled = try build(ctx, .{ .file = request.file, .out = dir });
    const jar = try ctx.join(&.{ dir, try ctx.print("{s}.jar", .{lang.stem(request.file)}) });
    return .{
        .steps = try std.mem.concat(ctx.arena, Step, &.{ compiled.steps, &.{.{
            .tool = try tools.resolve(ctx, &tools.java),
            .args = try lang.concat(ctx, &.{ &.{ "-jar", jar }, request.args }),
        }} }),
        .reason = "compiles to a temporary jar, runs it, then removes it",
        .scratch = dir,
    };
}
