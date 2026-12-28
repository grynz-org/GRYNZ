const std = @import("std");
const lang = @import("../languages.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Exit = @import("../context.zig").Exit;
const Plan = @import("../plan.zig").Plan;

pub const language: lang.Language = .{
    .id = "java",
    .name = "Java",
    .build_ext = &.{".java"},
    .run_ext = &.{ ".java", ".class", ".jar" },
    .build = build,
    .run = run,
    .tools = &.{ &tools.javac, &tools.java },
};

fn build(ctx: *Context, request: lang.Request) Error!Plan {
    return .one(ctx.arena, .{
        .tool = try tools.resolve(ctx, &tools.javac),
        .args = try lang.concat(ctx, &.{
            if (request.out) |dir| &.{ "-d", dir } else &.{},
            try ctx.config.flags(ctx.arena, "java"),
            request.args,
            &.{request.file},
        }),
    }, "compiles to JVM bytecode");
}

fn run(ctx: *Context, request: lang.Request) Error!Plan {
    const java = try tools.resolve(ctx, &tools.java);
    const ext = std.fs.path.extension(request.file);
    if (std.ascii.eqlIgnoreCase(ext, ".java")) return .one(ctx.arena, .{
        .tool = java,
        .args = try lang.concat(ctx, &.{ &.{request.file}, request.args }),
    }, "Java 11 and newer run a source file directly");
    if (std.ascii.eqlIgnoreCase(ext, ".jar")) return .one(ctx.arena, .{
        .tool = java,
        .args = try lang.concat(ctx, &.{ &.{ "-jar", request.file }, request.args }),
    }, "runs the jar's main class");

    const class = try classFor(ctx, request);
    return .one(ctx.arena, .{
        .tool = java,
        .args = try lang.concat(ctx, &.{ &.{ "-cp", class.root, class.name }, request.args }),
    }, "runs a compiled class");
}

/// Finds the classpath root and full class name. A class in package a.b lives
/// in a/b/ below its root, and the class file itself records that name.
fn classFor(ctx: *Context, request: lang.Request) Error!struct { root: []const u8, name: []const u8 } {
    const path = try ctx.absolute(request.file);
    const bytes = try ctx.read(path) orelse return ctx.fail(Exit.failure, "cannot read {s}", .{request.file});
    const internal = className(ctx.arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail(Exit.failure, "{s} is not a valid class file", .{request.file}),
    };
    var root: []const u8 = std.fs.path.dirname(path) orelse ".";
    var packages = std.mem.count(u8, internal, "/");
    while (packages > 0) : (packages -= 1) root = std.fs.path.dirname(root) orelse root;
    const name = try ctx.arena.dupe(u8, internal);
    std.mem.replaceScalar(u8, name, '/', '.');
    return .{ .root = request.out orelse root, .name = name };
}

/// Reads this_class from a class file (JVM specification, chapter 4).
fn className(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var r: std.Io.Reader = .fixed(bytes);
    if (try r.takeInt(u32, .big) != 0xCAFEBABE) return error.NotAClass;
    try r.discardAll(4);
    const count = try r.takeInt(u16, .big);
    const texts = try arena.alloc([]const u8, count);
    const classes = try arena.alloc(u16, count);
    @memset(texts, "");
    @memset(classes, 0);
    var i: usize = 1;
    while (i < count) : (i += 1) switch (try r.takeByte()) {
        1 => texts[i] = try r.take(try r.takeInt(u16, .big)),
        7 => classes[i] = try r.takeInt(u16, .big),
        8, 16, 19, 20 => try r.discardAll(2),
        15 => try r.discardAll(3),
        3, 4, 9, 10, 11, 12, 17, 18 => try r.discardAll(4),
        // long and double take two slots
        5, 6 => {
            try r.discardAll(8);
            i += 1;
        },
        else => return error.NotAClass,
    };
    try r.discardAll(2);
    const this = try r.takeInt(u16, .big);
    if (this >= count or classes[this] >= count or texts[classes[this]].len == 0) return error.NotAClass;
    return texts[classes[this]];
}

test className {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const file = "\xCA\xFE\xBA\xBE\x00\x00\x00\x41" ++ "\x00\x03" ++ "\x01\x00\x05a/b/C" ++ "\x07\x00\x01" ++ "\x00\x21" ++ "\x00\x02";
    try std.testing.expectEqualStrings("a/b/C", try className(arena.allocator(), file));
    try std.testing.expectError(error.NotAClass, className(arena.allocator(), "MZ\x90\x00aaaa"));
}
