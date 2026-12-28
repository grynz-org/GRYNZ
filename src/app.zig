//! Connects the command line to the planners and the executor.

const std = @import("std");
const cli = @import("cli.zig");
const config = @import("config.zig");
const languages = @import("languages.zig");
const plans = @import("plan.zig");
const process = @import("process.zig");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;
const Plan = plans.Plan;
const Status = process.Status;

pub const version = "0.7.0-alpha";

pub fn main(ctx: *Context, argv: []const []const u8) Error!Status {
    const options = try cli.parse(ctx, argv);
    switch (options.command) {
        .help => {
            write(ctx, "{s}", .{cli.help});
            return .ok;
        },
        .version => {
            write(ctx, "grynz {s}\n", .{version});
            return .ok;
        },
        .build, .run => {},
    }
    try config.load(ctx, options.profile);
    return file(ctx, options);
}

fn file(ctx: *Context, options: cli.Options) Error!Status {
    const target = options.target() orelse
        return ctx.fail(Exit.usage, "which file? For example:  grynz {t} main.c", .{options.command});
    if (options.targets.len > 1)
        return ctx.fail(Exit.usage, "expected one file but got {d}. Put compiler arguments after '--'.", .{options.targets.len});
    const request: languages.Request = .{
        .file = target,
        .out = options.out,
        .args = options.args,
        .entry = options.entry,
        .release = options.release,
    };
    const plan = if (options.command == .build) try languages.build(ctx, request) else try languages.run(ctx, request);
    // The compilers do not create the output directory themselves.
    if (options.command == .build and !options.dry_run and !options.json) if (options.out) |dir| {
        std.Io.Dir.cwd().createDirPath(ctx.io, dir) catch |err|
            return ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ dir, err });
    };
    // `run` stays silent so a script behaves exactly as if started directly.
    return execute(ctx, plan, options, options.command == .build);
}

/// Prints or runs a plan, depending on --dry-run and --json.
pub fn execute(ctx: *Context, plan: Plan, options: cli.Options, announce: bool) Error!Status {
    if (options.json) {
        var js: std.json.Stringify = .{ .writer = ctx.out, .options = .{ .whitespace = .indent_2 } };
        plans.writeJson(ctx, &js, plan) catch return error.OutOfMemory;
        write(ctx, "\n", .{});
        return .ok;
    }
    if (options.dry_run) {
        if (plan.reason.len > 0) write(ctx, "{s}\n", .{ctx.style(.dim, try ctx.print("# {s}", .{plan.reason}))});
        for (plan.steps) |step| {
            write(ctx, "{s}\n", .{try plans.display(ctx.arena, step)});
            if (!step.tool.found) write(ctx, "{s}\n", .{ctx.style(.yellow, try ctx.print("# not installed: {s}", .{step.tool.spec.name}))});
        }
        return .ok;
    }
    try process.check(ctx, plan);
    if (announce and !options.quiet) for (plan.steps) |step| {
        ctx.err.print("{s}\n", .{ctx.style(.dim, try ctx.print("$ {s}", .{try plans.display(ctx.arena, step)}))}) catch {};
    };
    return process.run(ctx, plan);
}

/// Output errors, such as a closed pipe, are not worth failing over.
pub fn write(ctx: *Context, comptime format: []const u8, args: anytype) void {
    ctx.out.print(format, args) catch {};
}

test {
    _ = languages;
    _ = config;
}
