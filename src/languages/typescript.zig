const std = @import("std");
const lang = @import("../languages.zig");
const tools = @import("../tools.zig");
const process = @import("../process.zig");
const version = @import("../version.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const language: lang.Language = .{
    .id = "typescript",
    .name = "TypeScript",
    .build_ext = &.{ ".ts", ".mts", ".cts" },
    .run_ext = &.{ ".ts", ".mts", ".cts" },
    .build = build,
    .run = run,
    .tools = &.{ &tools.node, &tools.tsc },
};

fn build(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.tsc),
        .args = try lang.concat(ctx, &.{
            &.{request.file},
            if (request.out) |dir| &.{ "--outDir", dir } else &.{},
            try ctx.config.flags(ctx.arena, "typescript"),
            request.args,
        }),
    }, "type-checks and compiles to JavaScript");
}

fn run(ctx: *Context, request: lang.Request) Error!Plan {
    const args = try lang.concat(ctx, &.{ &.{request.file}, request.args });
    const overridden = try ctx.config.tool(ctx.arena, tools.typescript.id) != null;
    if (!overridden) {
        const node = try tools.resolve(ctx, &tools.node);
        if (node.found and runsTypeScript(ctx, node)) return .one(ctx.arena, .{
            .tool = node,
            .args = args,
        }, "this Node.js version runs TypeScript directly (types are stripped, not checked)");
    }
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.typescript),
        .args = args,
    }, "runs through a TypeScript runtime (types are not checked)");
}

/// Type stripping is on by default from Node.js 22.18 and 23.6.
fn runsTypeScript(ctx: *Context, node: tools.Resolved) bool {
    const text = process.capture(ctx, &.{ node.argv[0], "--version" }, null) orelse return false;
    const v = version.find(text) orelse return false;
    return version.satisfies("^22.18 || >=23.6", v) orelse false;
}
