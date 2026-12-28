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
        .clean => &.{"clean"},
        .fmt => task: {
            if (try anyScript(ctx, r.dir, mentions("spotless"))) break :task if (r.check) &.{"spotlessCheck"} else &.{"spotlessApply"};
            if (try anyScript(ctx, r.dir, hasKtlint)) break :task if (r.check) &.{"ktlintCheck"} else &.{"ktlintFormat"};
            return ctx.inapplicable("no Gradle build script here sets up a formatter (Spotless or ktlint)", .{});
        },
        .lint => task: {
            if (try anyScript(ctx, r.dir, mentions("detekt"))) break :task &.{"detekt"};
            if (try anyScript(ctx, r.dir, hasKtlint)) break :task &.{"ktlintCheck"};
            return ctx.inapplicable("no Gradle build script here sets up a linter (detekt or ktlint)", .{});
        },
        .run => task: {
            if (try anyScript(ctx, r.dir, isSpringBoot)) break :task &.{"bootRun"};
            if (try anyScript(ctx, r.dir, isApplication)) break :task &.{"run"};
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
fn anyScript(ctx: *Context, dir: []const u8, matches: *const fn ([]const u8) bool) !bool {
    for (scripts) |name| if (try ctx.readIn(dir, name)) |text| if (matches(text)) return true;
    for (try eco.subdirs(ctx, dir)) |sub| for (scripts) |name| {
        if (try ctx.readIn(try ctx.join(&.{ dir, sub }), name)) |text| if (matches(text)) return true;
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

/// The plugin, not ktlint used by Spotless, which brings no tasks of its own.
fn hasKtlint(text: []const u8) bool {
    return eco.contains(text, "org.jlleitschuh.gradle.ktlint") or eco.contains(text, "plugins.ktlint");
}

fn mentions(comptime word: []const u8) *const fn ([]const u8) bool {
    return struct {
        fn matches(text: []const u8) bool {
            return eco.contains(text, word);
        }
    }.matches;
}

fn isSpringBoot(text: []const u8) bool {
    return eco.contains(text, "org.springframework.boot");
}

/// Whether the script applies Gradle's own application plugin. The word alone
/// also appears in Android's "com.android.application" and in comments.
fn isApplication(text: []const u8) bool {
    const forms = [_][]const u8{ "id 'application'", "id \"application\"", "id(\"application\")", "id('application')", "apply plugin: 'application'", "apply plugin: \"application\"", "`application`", "application {" };
    var lines = std.mem.tokenizeAny(u8, text, "\r\n;");
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.eql(u8, trimmed, "application")) return true;
        for (forms) |form| if (std.mem.startsWith(u8, trimmed, form)) return true;
    }
    // Everything on one line: plugins { application }
    const start = std.mem.indexOf(u8, text, "plugins {") orelse return false;
    const end = std.mem.indexOfScalarPos(u8, text, start, '}') orelse return false;
    var words = std.mem.tokenizeAny(u8, text[start + "plugins {".len .. end], " \t\r\n;");
    while (words.next()) |word| if (std.mem.eql(u8, word, "application")) return true;
    return false;
}

test isApplication {
    try std.testing.expect(isApplication("plugins { application }"));
    try std.testing.expect(isApplication("plugins {\n    id 'application'\n}"));
    try std.testing.expect(!isApplication("plugins {\n    id(\"com.android.application\")\n}\n// an application"));
}
