//! Makefiles and justfiles. They can hold anything and often sit beside a real
//! project, so they only count where nothing else can do what was asked.

const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Exit = @import("../context.zig").Exit;
const Plan = @import("../plan.zig").Plan;

pub const makefile: eco.Ecosystem = .{
    .id = "make",
    .name = "Make",
    // The order in which GNU Make looks for them.
    .manifests = &.{ "Makefile", "GNUmakefile", "makefile" },
    .fallback = isWorthwhile(&tools.make),
    .plan = planner(&tools.make),
    .needs = needsOf(&tools.make),
};

pub const justfile: eco.Ecosystem = .{
    .id = "just",
    .name = "just",
    .manifests = &.{ "justfile", "Justfile", ".justfile" },
    .fallback = isWorthwhile(&tools.just),
    .plan = planner(&tools.just),
    .needs = needsOf(&tools.just),
};

fn wanted(r: eco.Request) []const []const u8 {
    return switch (r.action) {
        .build => &.{ "build", "all" },
        .run => &.{ "run", "serve", "start", "dev" },
        .@"test" => &.{ "test", "tests", "check" },
        // Not "install", which copies files into the system.
        .deps => &.{ "deps", "dependencies" },
        .lint => &.{"lint"},
        .fix => &.{ "fix", "lint-fix", "fix-lint" },
        .fmt => if (r.check) &.{ "fmt-check", "format-check", "check-fmt", "check-format" } else &.{ "fmt", "format" },
        .clean => &.{"clean"},
    };
}

fn planner(comptime spec: *const tools.Spec) *const fn (*Context, eco.Request) Error!Plan {
    return struct {
        fn plan(ctx: *Context, r: eco.Request) Error!Plan {
            const is_make = spec == &tools.make;
            const file = try read(ctx, r.dir, is_make);
            const targets = try list(ctx.arena, file.text, is_make);
            const name = if (r.bin) |name| name else for (wanted(r)) |name| {
                if (has(targets, name)) break name;
            } else {
                // Plain `make` builds the first target, whatever its name.
                // Beside another project type that would be a guess.
                const plain = is_make and r.action == .build and !r.secondary;
                if (plain and targets.len > 0 and !std.mem.eql(u8, targets[0], "help"))
                    return eco.single(ctx, r, spec, &.{r.args}, try ctx.print("{s}; its first target is \"{s}\"", .{ file.name, targets[0] }));
                return ctx.inapplicable("{s} has no {s}", .{ file.name, try std.mem.join(ctx.arena, " or ", wanted(r)) });
            };
            if (r.bin != null and !has(targets, name)) return ctx.fail(Exit.usage, "{s} has no '{s}'", .{ file.name, name });
            if (is_make and r.action == .run) for (r.args) |arg| if (!eco.contains(arg, "="))
                return ctx.fail(Exit.usage, "make cannot pass '{s}' on to a program. It only accepts variables, such as  ARGS=...", .{arg});
            return eco.single(ctx, r, spec, &.{ try ctx.arena.dupe([]const u8, &.{name}), r.args }, try ctx.print("\"{s}\" in the {s}", .{ name, file.name }));
        }
    }.plan;
}

fn isWorthwhile(comptime spec: *const tools.Spec) *const fn (*Context, []const u8) Error!bool {
    return struct {
        fn check(ctx: *Context, dir: []const u8) Error!bool {
            const is_make = spec == &tools.make;
            const targets = try list(ctx.arena, (try read(ctx, dir, is_make)).text, is_make);
            for ([_][]const u8{ "build", "all", "test", "tests", "check" }) |name| if (has(targets, name)) return true;
            return false;
        }
    }.check;
}

fn needsOf(comptime spec: *const tools.Spec) *const fn (*Context, []const u8) Error![]const eco.Need {
    return struct {
        fn needs(_: *Context, _: []const u8) Error![]const eco.Need {
            return &.{.{ .tool = spec }};
        }
    }.needs;
}

fn read(ctx: *Context, dir: []const u8, is_make: bool) !struct { name: []const u8, text: []const u8 } {
    const names: []const []const u8 = if (is_make) &.{ "GNUmakefile", "makefile", "Makefile" } else justfile.manifests;
    const files = try eco.filesIn(ctx, dir);
    for (names) |name| if (has(files, name)) return .{ .name = name, .text = try ctx.readIn(dir, name) orelse "" };
    return .{ .name = names[names.len - 1], .text = "" };
}

fn has(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The names of all targets or recipes, in order.
fn list(arena: std.mem.Allocator, text: []const u8, is_make: bool) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var continued = false;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        const skip = continued;
        continued = std.mem.endsWith(u8, line, "\\");
        if (skip or line.len == 0 or std.mem.indexOfScalar(u8, " \t#[", line[0]) != null) continue;
        if (!is_make and std.mem.startsWith(u8, line, "alias ")) {
            var words = std.mem.tokenizeAny(u8, line["alias ".len..], " :=");
            if (words.next()) |name| try names.append(arena, name);
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const before = line[0..colon];
        // Assignments: `A := b`, `A ::= b`, `A = http://x`.
        const after = std.mem.trimStart(u8, line[colon..], ":");
        if (std.mem.startsWith(u8, after, "=")) continue;
        if (is_make) {
            if (eco.contains(before, "=")) continue;
            var words = std.mem.tokenizeAny(u8, before, " \t");
            while (words.next()) |name| {
                // .PHONY and friends, pattern rules, and names made of variables.
                if (name[0] == '.' or std.mem.indexOfAny(u8, name, "%$") != null) continue;
                try names.append(arena, name);
            }
        } else {
            var words = std.mem.tokenizeAny(u8, before, " \t@");
            if (words.next()) |name| try names.append(arena, name);
        }
    }
    return names.items;
}

test list {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const make =
        \\CC := gcc
        \\URL = http://example.com
        \\.PHONY: all test
        \\SRC = a.c \
        \\  hidden: b.c
        \\all lib: main.o # comment: x
        \\<tab>echo no: thing
        \\%.o: %.c
        \\$(OUT): x
        \\test:: all
        \\clean: CFLAGS = x
    ;
    try expectNames(&.{ "all", "lib", "test", "clean" }, try list(a, try std.mem.replaceOwned(u8, a, make, "<tab>", "\t"), true));
    const just =
        \\set shell := ["sh"]
        \\version := "1:2"
        \\alias t := test
        \\[private]
        \\@build target='x:y': deps
        \\  cargo build: no
        \\test *args:
    ;
    try expectNames(&.{ "t", "build", "test" }, try list(a, just, false));
}

fn expectNames(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, x| try std.testing.expectEqualStrings(e, x);
}
