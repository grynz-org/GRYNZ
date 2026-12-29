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
        .clean => &.{"clean"},
        .fmt => goal: {
            if (!eco.contains(try ctx.readIn(r.dir, "pom.xml"), "spotless-maven-plugin")) return ctx.inapplicable("pom.xml does not set up a formatter (Spotless)", .{});
            break :goal if (r.check) &.{"spotless:check"} else &.{"spotless:apply"};
        },
        .lint => goal: {
            const goal = checkstyle(try ctx.readIn(r.dir, "pom.xml") orelse "") orelse return ctx.inapplicable("pom.xml does not set up a linter (Checkstyle)", .{});
            break :goal try ctx.arena.dupe([]const u8, &.{if (goal.len == 0) "checkstyle:check" else try ctx.print("checkstyle:check@{s}", .{goal})});
        },
        .fix => return ctx.inapplicable("GRYNZ knows no linter for Maven that can fix what it finds. Spotless runs with 'grynz fmt'", .{}),
        .run => goal: {
            const pom = try ctx.readIn(r.dir, "pom.xml");
            if (eco.contains(pom, "spring-boot-maven-plugin")) break :goal &.{"spring-boot:run"};
            if (eco.contains(pom, "quarkus-maven-plugin")) break :goal &.{"quarkus:dev"};
            if (eco.contains(pom, "exec-maven-plugin") or eco.contains(pom, "<exec.mainClass>")) break :goal &.{ "--quiet", "compile", "exec:java" };
            return ctx.inapplicable("pom.xml does not say how to run the application (Spring Boot, Quarkus, exec-maven-plugin or an exec.mainClass property)", .{});
        },
    };
    var arguments = r.args;
    if (r.action == .run and r.args.len > 0) {
        const property = if (std.mem.eql(u8, goal[0], "spring-boot:run"))
            "spring-boot.run.arguments"
        else if (std.mem.eql(u8, goal[0], "quarkus:dev"))
            "quarkus.args"
        else
            "exec.args";
        arguments = try ctx.arena.dupe([]const u8, &.{try ctx.print("-D{s}={s}", .{ property, try eco.quoteAll(ctx, r.args, "Maven") })});
    }
    return .one(ctx.arena, .{
        .tool = try eco.wrapper(ctx, r.dir, "mvnw", &tools.maven),
        .args = try std.mem.concat(ctx.arena, []const u8, &.{ goal, arguments }),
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

/// The execution that checks, or "" when it has no name; null without the
/// plugin. Rules set for one execution only apply when it is named.
fn checkstyle(pom: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, pom, "<artifactId>maven-checkstyle-plugin</artifactId>") orelse return null;
    const end = std.mem.indexOfPos(u8, pom, start, "</plugin>") orelse return "";
    var executions = std.mem.splitSequence(u8, pom[start..end], "<execution>");
    _ = executions.next();
    while (executions.next()) |execution| {
        if (std.mem.indexOf(u8, execution, "<goal>check</goal>") == null) continue;
        const id = std.mem.indexOf(u8, execution, "<id>") orelse return "";
        const close = std.mem.indexOfPos(u8, execution, id, "</id>") orelse return "";
        return std.mem.trim(u8, execution[id + 4 .. close], " \t\r\n");
    }
    return "";
}

test checkstyle {
    const plugin = "<plugin><artifactId>maven-checkstyle-plugin</artifactId>";
    try std.testing.expectEqual(null, checkstyle("<project/>"));
    try std.testing.expectEqualStrings("", checkstyle(plugin ++ "</plugin>").?);
    try std.testing.expectEqualStrings("b", checkstyle(plugin ++ "<execution><id>a</id><goal>checkstyle</goal></execution><execution><id>b</id><goal>check</goal></execution></plugin>").?);
}
