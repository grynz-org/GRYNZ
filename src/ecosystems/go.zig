const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Exit = @import("../context.zig").Exit;
const Plan = @import("../plan.zig").Plan;
const Step = @import("../plan.zig").Step;

const lang = @import("../languages.zig");

pub const ecosystem: eco.Ecosystem = .{
    .id = "go",
    .name = "Go",
    .manifests = &.{"go.mod"},
    .targets = true,
    .plan = plan,
    .needs = needs,
    .projectName = projectName,
    .links = links,
};

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    switch (r.action) {
        .build => {
            const program = try isProgram(ctx, r.dir);
            var s = try eco.step(ctx, r, &tools.go, &.{ &.{"build"}, r.args, if (program) &.{"."} else &.{"./..."} });
            if (r.target) |t| s.env = try t.goEnv(ctx);
            return .one(ctx.arena, s, if (program) "go.mod, and this directory is a program" else "go.mod; compiles every package");
        },
        .@"test" => return eco.single(ctx, r, &tools.go, &.{ &.{"test"}, r.args, &.{"./..."} }, "go.mod"),
        .deps => return eco.single(ctx, r, &tools.go, &.{ &.{ "mod", "download" }, r.args }, "go.mod"),
        .fmt => {
            if (!r.check) return eco.single(ctx, r, &tools.go, &.{ &.{"fmt"}, r.args, &.{"./..."} }, "go.mod");
            var s = try eco.step(ctx, r, &tools.gofmt, &.{ &.{"-l"}, r.args, try sources(ctx, r.dir) });
            s.must_be_silent = true;
            return .one(ctx.arena, s, "lists files that 'go fmt' would change");
        },
        .lint => {
            if (try linterConfig(ctx, r.dir)) |name| return eco.single(ctx, r, &tools.golangci, &.{ &.{"run"}, r.args }, name);
            return eco.single(ctx, r, &tools.go, &.{ &.{"vet"}, r.args, &.{"./..."} }, "go.mod");
        },
        .fix => {
            if (try linterConfig(ctx, r.dir)) |name| return eco.single(ctx, r, &tools.golangci, &.{ &.{ "run", "--fix" }, r.args }, name);
            return eco.single(ctx, r, &tools.go, &.{ &.{"fix"}, r.args, &.{"./..."} }, "go.mod");
        },
        .clean => return eco.single(ctx, r, &tools.go, &.{ &.{"clean"}, r.args }, "removes programs built in this directory"),
        .run => {
            const package = try choosePackage(ctx, r);
            // `go run` turns every failure into exit status 1, so build and run
            // the program separately to keep its real status.
            const dir = try lang.scratchDir(ctx);
            const exe = try ctx.join(&.{ dir, try ctx.print("program{s}", .{lang.exe_suffix}) });
            const steps = try ctx.arena.dupe(Step, &.{
                try eco.step(ctx, r, &tools.go, &.{&.{ "build", "-o", exe, package }}),
                .{ .tool = try tools.program(ctx, exe), .args = r.args, .cwd = r.dir },
            });
            return .{ .steps = steps, .reason = "go.mod; built separately because 'go run' hides the exit status", .scratch = dir };
        },
    }
}

/// The settings of golangci-lint, if the project uses it.
fn linterConfig(ctx: *Context, dir: []const u8) !?[]const u8 {
    for ([_][]const u8{ ".golangci.yml", ".golangci.yaml", ".golangci.toml", ".golangci.json" }) |name| {
        if (try eco.fileAbove(ctx, dir, name) != null) return name;
    }
    return null;
}

fn choosePackage(ctx: *Context, r: eco.Request) Error![]const u8 {
    var programs: std.ArrayList([]const u8) = .empty;
    if (r.bin == null and try isProgram(ctx, r.dir)) return ".";
    for (try eco.subdirs(ctx, try ctx.join(&.{ r.dir, "cmd" }))) |name| {
        if (!try isProgram(ctx, try ctx.join(&.{ r.dir, "cmd", name }))) continue;
        if (r.bin) |bin| if (std.mem.eql(u8, bin, name)) return ctx.print("./cmd/{s}", .{name});
        try programs.append(ctx.arena, name);
    }
    if (r.bin) |bin| return ctx.fail(Exit.usage, "there is no program ./cmd/{s} in this Go module", .{bin});
    if (programs.items.len == 1) return ctx.print("./cmd/{s}", .{programs.items[0]});
    if (programs.items.len == 0) return ctx.inapplicable("this Go module has no main package at its root or under cmd/", .{});
    return ctx.fail(Exit.usage, "this Go module has several programs. Pick one with --bin: {s}", .{try std.mem.join(ctx.arena, ", ", programs.items)});
}

fn isProgram(ctx: *Context, dir: []const u8) !bool {
    for (try eco.entries(ctx, dir, .file)) |name| {
        if (!std.mem.endsWith(u8, name, ".go") or std.mem.endsWith(u8, name, "_test.go")) continue;
        const text = try ctx.readIn(dir, name) orelse continue;
        // Helper scripts marked `//go:build ignore` are not part of the package.
        if (eco.contains(text, "//go:build ignore")) continue;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "package ")) continue;
            var words = std.mem.tokenizeAny(u8, line[8..], " \t/;");
            if (std.mem.eql(u8, words.next() orelse "", "main")) return true;
            break;
        }
    }
    return false;
}

/// The rest of the first line that starts with `word`.
fn directive(text: []const u8, word: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const comment = std.mem.indexOf(u8, line, "//") orelse line.len;
        const trimmed = std.mem.trim(u8, line[0..comment], " \t");
        if (std.mem.startsWith(u8, trimmed, word) and trimmed.len > word.len and trimmed[word.len] == ' ')
            return std.mem.trim(u8, trimmed[word.len..], " ");
    }
    return null;
}

/// What `go fmt ./...` looks at. gofmt itself would also enter vendored code,
/// test data and other modules.
fn sources(ctx: *Context, dir: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (try eco.entries(ctx, dir, .file)) |name| if (std.mem.endsWith(u8, name, ".go")) try list.append(ctx.arena, name);
    for (try eco.subdirs(ctx, dir)) |name| {
        if (name[0] == '.' or name[0] == '_' or std.mem.eql(u8, name, "vendor") or std.mem.eql(u8, name, "testdata") or std.mem.eql(u8, name, "node_modules")) continue;
        if (!try ctx.existsIn(try ctx.join(&.{ dir, name }), "go.mod")) try list.append(ctx.arena, name);
    }
    // Without any argument gofmt would wait for source code on its input.
    if (list.items.len == 0) try list.append(ctx.arena, ".");
    return list.items;
}

fn needs(ctx: *Context, dir: []const u8) Error![]const eco.Need {
    const text = try ctx.readIn(dir, "go.mod") orelse "";
    const wanted = directive(text, "go");
    return ctx.arena.dupe(eco.Need, &.{.{
        .tool = &tools.go,
        .requirement = if (wanted) |v| try ctx.print(">={s}", .{v}) else null,
        .source = "go.mod",
        .fetches_itself = ">=1.21",
    }});
}

fn projectName(ctx: *Context, dir: []const u8) Error!?[]const u8 {
    return directive(try ctx.readIn(dir, "go.mod") orelse return null, "module");
}

fn links(l: *eco.Links) Error!void {
    const text = try l.ctx.readIn(l.dir, "go.mod") orelse return;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const arrow = std.mem.indexOf(u8, line, "=>") orelse {
            // With go.work, a plain requirement can point at a sibling module.
            var words = std.mem.tokenizeAny(u8, line, " \t");
            var first = words.next() orelse continue;
            if (std.mem.eql(u8, first, "require")) first = words.next() orelse continue;
            if (std.mem.indexOfScalar(u8, first, '/') != null) try l.name(first);
            continue;
        };
        const target = std.mem.trim(u8, line[arrow + 2 ..], " \t");
        if (std.mem.startsWith(u8, target, ".")) try l.path(target);
    }
}

test directive {
    const text = "module example.com/a // note\n\ngo 1.22.3\ntoolchain go1.23.0\n";
    try std.testing.expectEqualStrings("example.com/a", directive(text, "module").?);
    try std.testing.expectEqualStrings("1.22.3", directive(text, "go").?);
}
