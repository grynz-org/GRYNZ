const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Exit = @import("../context.zig").Exit;
const Plan = @import("../plan.zig").Plan;

pub const ecosystem: eco.Ecosystem = .{
    .id = "maven",
    .name = "Maven",
    .manifests = &.{"pom.xml"},
    .plan = plan,
    .needs = needs,
    .ownsNested = ownsNested,
};

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    const goal: []const []const u8 = switch (r.action) {
        .build => &.{ "-DskipTests", "package" },
        .@"test" => &.{"test"},
        .deps => &.{"dependency:resolve"},
        .run => goal: {
            const pom = try ctx.readIn(r.dir, "pom.xml");
            if (eco.contains(pom, "spring-boot-maven-plugin")) break :goal &.{"spring-boot:run"};
            if (eco.contains(pom, "quarkus-maven-plugin")) break :goal &.{"quarkus:dev"};
            if (eco.contains(pom, "exec-maven-plugin")) break :goal &.{"exec:java"};
            return ctx.inapplicable("pom.xml has no plugin that runs the application (Spring Boot, Quarkus or exec-maven-plugin)", .{});
        },
    };
    if (r.action == .run and r.args.len > 0)
        return ctx.fail(Exit.usage, "Maven has no common way to pass program arguments. Use the plugin's own property, or [commands] in grynz.toml", .{});
    return .one(ctx.arena, .{
        .tool = try eco.wrapper(ctx, r.dir, "mvnw", &tools.maven),
        .args = try std.mem.concat(ctx.arena, []const u8, &.{ goal, r.args }),
        .cwd = r.dir,
    }, "pom.xml");
}

fn needs(ctx: *Context, dir: []const u8) Error![]const eco.Need {
    var list: std.ArrayList(eco.Need) = .empty;
    var java: eco.Need = .{ .tool = &tools.javac, .source = "pom.xml" };
    const pom = try ctx.readIn(dir, "pom.xml") orelse "";
    for ([_][]const u8{ "<maven.compiler.release>", "<java.version>", "<maven.compiler.source>" }) |tag| {
        const start = (std.mem.indexOf(u8, pom, tag) orelse continue) + tag.len;
        const end = std.mem.indexOfScalarPos(u8, pom, start, '<') orelse continue;
        const text = std.mem.trim(u8, pom[start..end], " \t\r\n");
        // Java 8 and older are written 1.8.
        const number = if (std.mem.startsWith(u8, text, "1.")) text[2..] else text;
        if (number.len > 0 and std.ascii.isDigit(number[0])) java.requirement = try ctx.print(">={s}", .{number});
        break;
    }
    try list.append(ctx.arena, java);
    if ((try eco.wrapper(ctx, dir, "mvnw", &tools.maven)).label[0] != '.') try list.append(ctx.arena, .{ .tool = &tools.maven });
    return list.items;
}

fn ownsNested(ctx: *Context, dir: []const u8) Error!bool {
    return eco.contains(try ctx.readIn(dir, "pom.xml"), "<modules>");
}
