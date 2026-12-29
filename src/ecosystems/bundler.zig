//! Ruby projects.

const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Exit = @import("../context.zig").Exit;
const Plan = @import("../plan.zig").Plan;

pub const ecosystem: eco.Ecosystem = .{
    .id = "bundler",
    .name = "Ruby",
    .manifests = &.{ "Gemfile", "gems.rb" },
    .plan = plan,
    .needs = needs,
    .projectName = projectName,
    .links = links,
};

fn gemfile(ctx: *Context, dir: []const u8) ![]const u8 {
    return try ctx.readIn(dir, "Gemfile") orelse try ctx.readIn(dir, "gems.rb") orelse "";
}

/// The only gemspec here, if there is exactly one.
fn gemspec(ctx: *Context, dir: []const u8) !?[]const u8 {
    var found: ?[]const u8 = null;
    for (try eco.filesIn(ctx, dir)) |name| if (std.mem.endsWith(u8, name, ".gemspec")) {
        if (found != null) return null;
        found = name;
    };
    return found;
}

/// Whether the project's own files mention a gem.
fn uses(ctx: *Context, dir: []const u8, gem: []const u8) !bool {
    if (eco.contains(try gemfile(ctx, dir), gem) or eco.contains(try ctx.readIn(dir, "Gemfile.lock"), gem)) return true;
    return eco.contains(try ctx.readIn(dir, try gemspec(ctx, dir) orelse return false), gem);
}

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    const rakefile = try ctx.readIn(r.dir, "Rakefile");
    const rails = try ctx.existsIn(r.dir, "config/application.rb");
    switch (r.action) {
        .deps => return eco.single(ctx, r, &tools.bundle, &.{ &.{"install"}, r.args }, "Gemfile"),
        .build => {
            if (eco.contains(rakefile, "bundler/gem_tasks")) return exec(ctx, r, &.{ "rake", "build" }, "Bundler's gem tasks");
            if (try gemspec(ctx, r.dir)) |name| return eco.single(ctx, r, &tools.gem, &.{ try ctx.arena.dupe([]const u8, &.{ "build", name }), r.args }, name);
            return ctx.inapplicable("Ruby needs no building, and there is no gemspec to package", .{});
        },
        .@"test" => {
            if (try ctx.existsIn(r.dir, ".rspec") or (ctx.isDir(try ctx.join(&.{ r.dir, "spec" })) and try uses(ctx, r.dir, "rspec"))) return exec(ctx, r, &.{"rspec"}, "RSpec is set up");
            if (rails) return exec(ctx, r, &.{ "rails", "test" }, "a Rails project");
            for ([_][]const u8{ "TestTask", "task :test", "task test:", "task \"test\"" }) |mark| if (eco.contains(rakefile, mark)) return exec(ctx, r, &.{ "rake", "test" }, "the \"test\" task in the Rakefile");
            return ctx.inapplicable("cannot tell how to test this Ruby project: no RSpec and no \"test\" task in a Rakefile", .{});
        },
        .run => return run(ctx, r, rails),
        .lint, .fix, .fmt => {
            if (eco.contains(try gemfile(ctx, r.dir), "\"standard\"") or eco.contains(try gemfile(ctx, r.dir), "'standard'") or try ctx.existsIn(r.dir, ".standard.yml"))
                return exec(ctx, r, if (r.action != .lint and !r.check) &.{ "standardrb", "--fix" } else &.{"standardrb"}, "Standard is set up");
            if (try ctx.existsIn(r.dir, ".rubocop.yml") or try uses(ctx, r.dir, "rubocop"))
                return exec(ctx, r, if (r.action == .lint) &.{"rubocop"} else if (r.action == .fix) &.{ "rubocop", "-a" } else if (r.check) &.{ "rubocop", "--only", "Layout" } else &.{ "rubocop", "--fix-layout" }, "RuboCop is set up");
            return ctx.inapplicable("this Ruby project sets up no {s} GRYNZ knows (RuboCop or Standard)", .{if (r.action == .fmt) "formatter" else "linter"});
        },
        .clean => {
            if (eco.contains(rakefile, "bundler/gem_tasks")) return exec(ctx, r, &.{ "rake", "clobber" }, "Bundler's gem tasks");
            if (eco.contains(rakefile, "rake/clean")) return exec(ctx, r, &.{ "rake", "clean" }, "the \"clean\" task in the Rakefile");
            return ctx.inapplicable("the Rakefile has no clean task. List what the build produces as  outputs  in grynz.toml to have it deleted", .{});
        },
    }
}

/// Runs a program from the versions of gems that this project locks.
fn exec(ctx: *Context, r: eco.Request, words: []const []const u8, reason: []const u8) Error!Plan {
    return eco.single(ctx, r, &tools.bundle, &.{ &.{"exec"}, words, r.args }, reason);
}

fn run(ctx: *Context, r: eco.Request, rails: bool) Error!Plan {
    const exe = if (r.bin == null and rails) &.{} else try eco.filesIn(ctx, try ctx.join(&.{ r.dir, "exe" }));
    if (r.bin) |name| {
        for (exe) |file| if (std.mem.eql(u8, file, name)) break else continue else return ctx.fail(Exit.usage, "this project has no program called '{s}' in exe/", .{name});
        return exec(ctx, r, try ctx.arena.dupe([]const u8, &.{ "ruby", try ctx.print("exe/{s}", .{name}) }), "a program of this gem");
    }
    if (rails) return exec(ctx, r, &.{ "rails", "server" }, "a Rails project");
    if (try ctx.existsIn(r.dir, "config.ru")) return exec(ctx, r, if (try uses(ctx, r.dir, "puma")) &.{"puma"} else &.{"rackup"}, "config.ru describes a web application");
    for ([_][]const u8{ "main.rb", "app.rb" }) |name| if (try ctx.existsIn(r.dir, name)) return exec(ctx, r, try ctx.arena.dupe([]const u8, &.{ "ruby", name }), "the conventional entry file");
    if (exe.len == 1) return exec(ctx, r, try ctx.arena.dupe([]const u8, &.{ "ruby", try ctx.print("exe/{s}", .{exe[0]}) }), "the program of this gem");
    if (exe.len > 1) return ctx.fail(Exit.usage, "this gem has several programs. Pick one with --bin: {s}", .{try std.mem.join(ctx.arena, ", ", exe)});
    return ctx.inapplicable("cannot tell how to run this Ruby project: it is no Rails or Rack application, and has no main.rb, app.rb or exe/", .{});
}

fn projectName(ctx: *Context, dir: []const u8) Error!?[]const u8 {
    return std.fs.path.stem(try gemspec(ctx, dir) orelse return null);
}

fn needs(ctx: *Context, dir: []const u8) Error![]const eco.Need {
    var need: eco.Need = .{ .tool = &tools.ruby };
    if (try requirement(ctx.arena, try gemfile(ctx, dir), "ruby")) |v| {
        need.requirement = v;
        need.source = "Gemfile";
    } else if (try eco.versionAbove(ctx, dir, ".ruby-version")) |text| {
        // JRuby and the like count differently.
        const v = if (std.mem.startsWith(u8, text, "ruby-")) text["ruby-".len..] else text;
        if (v.len > 0 and std.ascii.isDigit(v[0])) {
            need.requirement = v;
            need.source = ".ruby-version";
        }
    } else if (try gemspec(ctx, dir)) |name| if (try requirement(ctx.arena, try ctx.readIn(dir, name) orelse "", "required_ruby_version")) |v| {
        need.requirement = v;
        need.source = name;
    };
    return ctx.arena.dupe(eco.Need, &.{ need, .{ .tool = &tools.bundle } });
}

/// The strings after `word` on a line that starts with it, joined by commas:
/// `ruby ">= 3.1", "< 4"` or `spec.required_ruby_version = ">= 3.1"`.
fn requirement(arena: std.mem.Allocator, text: []const u8, word: []const u8) !?[]const u8 {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        const i = std.mem.indexOf(u8, line, word) orelse continue;
        if (line[0] == '#' or (i > 0 and line[i - 1] != '.')) continue;
        const rest = line[i + word.len ..];
        if (rest.len == 0 or std.mem.indexOfScalar(u8, " (=\"'", rest[0]) == null) continue;
        // `ruby file: ".ruby-version"` and other options.
        if (eco.contains(rest, "file:") or eco.contains(rest, "engine:")) return null;
        var out: std.ArrayList(u8) = .empty;
        var at: usize = 0;
        while (std.mem.indexOfAnyPos(u8, rest, at, "\"'")) |start| {
            const end = std.mem.indexOfScalarPos(u8, rest, start + 1, rest[start]) orelse break;
            if (out.items.len > 0) try out.appendSlice(arena, ", ");
            try out.appendSlice(arena, rest[start + 1 .. end]);
            at = end + 1;
        }
        if (out.items.len > 0) return out.items;
    }
    return null;
}

fn links(l: *eco.Links) Error!void {
    const text = try gemfile(l.ctx, l.dir);
    for ([_][]const u8{ "path:", ":path =>" }) |mark| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, text, at, mark)) |i| {
            at = i + mark.len;
            const rest = std.mem.trimStart(u8, text[at..], " ");
            if (rest.len == 0 or (rest[0] != '"' and rest[0] != '\'')) continue;
            const end = std.mem.indexOfScalarPos(u8, rest, 1, rest[0]) orelse break;
            try l.path(rest[1..end]);
        }
    }
}

test requirement {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(">= 3.1, < 4", (try requirement(a, "source 'x'\n# ruby '1'\nruby '>= 3.1', '< 4'\n", "ruby")).?);
    try std.testing.expectEqualStrings(">= 3.0", (try requirement(a, "  spec.required_ruby_version = \">= 3.0\"", "required_ruby_version")).?);
    try std.testing.expectEqual(null, try requirement(a, "ruby file: \".ruby-version\"\ngem \"ruby-lsp\"", "ruby"));
}
