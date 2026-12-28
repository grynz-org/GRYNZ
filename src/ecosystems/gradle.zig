const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Exit = @import("../context.zig").Exit;
const Plan = @import("../plan.zig").Plan;

const scripts = [_][]const u8{ "build.gradle", "build.gradle.kts" };

pub const ecosystem: eco.Ecosystem = .{
    .id = "gradle",
    .name = "Gradle",
    .manifests = &.{ "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts" },
    .plan = plan,
    .needs = needs,
    .ownsNested = ownsNested,
};

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    const task: []const []const u8 = switch (r.action) {
        .build => &.{"assemble"},
        .@"test" => &.{"test"},
        .deps => return ctx.inapplicable("Gradle downloads dependencies when it builds", .{}),
        .run => task: {
            if (try anyScript(ctx, r.dir, "org.springframework.boot")) break :task &.{"bootRun"};
            if (try anyScript(ctx, r.dir, "application")) break :task &.{"run"};
            return ctx.inapplicable("no Gradle build script here applies the application or Spring Boot plugin", .{});
        },
    };
    const arguments: []const []const u8 = if (r.action == .run and r.args.len > 0) args: {
        // Gradle splits --args itself, so quote each argument.
        var w: std.Io.Writer.Allocating = .init(ctx.arena);
        for (r.args, 0..) |arg, i| {
            const quote: u8 = if (!eco.contains(arg, "'")) '\'' else '"';
            if (quote == '"' and eco.contains(arg, "\"")) return ctx.fail(Exit.usage, "Gradle cannot pass an argument that has both kinds of quotes: {s}", .{arg});
            w.writer.print("{s}{c}{s}{c}", .{ if (i > 0) " " else "", quote, arg, quote }) catch return error.OutOfMemory;
        }
        break :args try ctx.arena.dupe([]const u8, &.{try ctx.print("--args={s}", .{w.written()})});
    } else r.args;
    return .one(ctx.arena, .{
        .tool = try eco.wrapper(ctx, r.dir, "gradlew", &tools.gradle),
        .args = try std.mem.concat(ctx.arena, []const u8, &.{ task, arguments }),
        .cwd = r.dir,
    }, "Gradle build script");
}

/// Looks in this directory's build script and those one level down.
fn anyScript(ctx: *Context, dir: []const u8, needle: []const u8) !bool {
    for (scripts) |name| if (eco.contains(try ctx.readIn(dir, name), needle)) return true;
    for (try eco.subdirs(ctx, dir)) |sub| for (scripts) |name| {
        if (eco.contains(try ctx.readIn(try ctx.join(&.{ dir, sub }), name), needle)) return true;
    };
    return false;
}

fn needs(ctx: *Context, dir: []const u8) Error![]const eco.Need {
    var list: std.ArrayList(eco.Need) = .empty;
    try list.append(ctx.arena, .{ .tool = &tools.java });
    if ((try eco.wrapper(ctx, dir, "gradlew", &tools.gradle)).label[0] != '.') try list.append(ctx.arena, .{ .tool = &tools.gradle });
    return list.items;
}

fn ownsNested(ctx: *Context, dir: []const u8) Error!bool {
    return try ctx.existsIn(dir, "settings.gradle") or try ctx.existsIn(dir, "settings.gradle.kts");
}
