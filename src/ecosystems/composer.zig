//! PHP projects.

const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const toml = @import("../toml.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Exit = @import("../context.zig").Exit;
const Plan = @import("../plan.zig").Plan;

pub const ecosystem: eco.Ecosystem = .{
    .id = "composer",
    .name = "PHP",
    .manifests = &.{"composer.json"},
    .plan = plan,
    .needs = needs,
    .projectName = projectName,
    .links = links,
};

fn manifest(ctx: *Context, dir: []const u8) Error!std.json.Value {
    const text = try ctx.readIn(dir, "composer.json") orelse return .null;
    return std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{}) catch
        ctx.fail(Exit.failure, "{s}{c}composer.json is not valid JSON", .{ dir, std.fs.path.sep });
}

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    const doc = try manifest(ctx, r.dir);
    if (r.bin) |name| {
        if (try scriptText(ctx, doc, name, 0) == null) return ctx.fail(Exit.usage, "composer.json has no script called '{s}'", .{name});
        return script(ctx, r, name);
    }
    const scripts: []const []const u8 = switch (r.action) {
        .deps => return eco.single(ctx, r, &tools.composer, &.{ &.{"install"}, r.args }, "composer.json"),
        .build => &.{"build"},
        .@"test" => &.{"test"},
        .run => &.{ "start", "serve", "dev" },
        .lint => &.{ "lint", "analyse", "analyze", "phpstan" },
        // A "lint" that changes files is a fixer by another name.
        .fix => &.{ "lint:fix", "lint-fix", "fix:lint", "fix-lint", "fix", "lint" },
        .fmt => if (r.check) &.{ "format:check", "check-format", "cs-check", "cs:check", "check-cs" } else &.{ "format", "fmt", "cs-fix", "cs:fix", "fix-cs" },
        .clean => &.{"clean"},
    };
    for (scripts) |name| {
        const text = try scriptText(ctx, doc, name, 0) orelse continue;
        // Names do not settle what a script does. Laravel's "lint" reformats.
        if (r.action == .lint and changesFiles(text)) continue;
        if (r.action == .fix and std.mem.eql(u8, name, "lint") and !changesFiles(text)) continue;
        if (r.action == .fmt and !r.check and onlyChecks(text)) continue;
        return script(ctx, r, name);
    }
    switch (r.action) {
        .@"test" => {
            if (dependsOn(doc, "pestphp/pest")) return installed(ctx, r, doc, "pest", &.{});
            if (dependsOn(doc, "phpunit/phpunit") or try ctx.existsIn(r.dir, "phpunit.xml") or try ctx.existsIn(r.dir, "phpunit.xml.dist"))
                return installed(ctx, r, doc, "phpunit", &.{});
        },
        .lint => {
            // Without a configuration these do not know what to look at.
            for ([_][]const u8{ "phpstan.neon", "phpstan.neon.dist", "phpstan.dist.neon" }) |name| if (try ctx.existsIn(r.dir, name)) return installed(ctx, r, doc, "phpstan", &.{"analyse"});
            for ([_][]const u8{ "psalm.xml", "psalm.xml.dist" }) |name| if (try ctx.existsIn(r.dir, name)) return installed(ctx, r, doc, "psalm", &.{});
            if (try usesCodeSniffer(ctx, r.dir)) return installed(ctx, r, doc, "phpcs", &.{});
            return ctx.inapplicable("this PHP project sets up no linter GRYNZ knows (PHPStan, Psalm or PHP_CodeSniffer)", .{});
        },
        .fix => {
            if (!try usesCodeSniffer(ctx, r.dir)) return ctx.inapplicable("this PHP project sets up nothing GRYNZ knows that can fix problems (a lint:fix script or PHP_CodeSniffer)", .{});
            var made = try installed(ctx, r, doc, "phpcbf", &.{});
            // Up to version 3, status 1 means that everything was fixed.
            const vendor = toml.string(doc, &.{ "config", "vendor-dir" }) orelse "vendor";
            if (eco.contains(try ctx.readIn(r.dir, try ctx.print("{s}/squizlabs/php_codesniffer/src/Config.php", .{vendor})), "VERSION = '3.")) {
                var s = made.steps[0];
                s.also_success = 1;
                made.steps = try ctx.arena.dupe(@import("../plan.zig").Step, &.{s});
            }
            return made;
        },
        .fmt => {
            if (dependsOn(doc, "laravel/pint")) return installed(ctx, r, doc, "pint", if (r.check) &.{"--test"} else &.{});
            for ([_][]const u8{ ".php-cs-fixer.php", ".php-cs-fixer.dist.php" }) |name| {
                if (try ctx.existsIn(r.dir, name)) return installed(ctx, r, doc, "php-cs-fixer", if (r.check) &.{ "fix", "--dry-run", "--diff" } else &.{"fix"});
            }
            return ctx.inapplicable("this PHP project sets up no formatter GRYNZ knows (Pint or PHP-CS-Fixer)", .{});
        },
        .run => {
            if (try ctx.existsIn(r.dir, "artisan")) return eco.single(ctx, r, &tools.php, &.{ &.{ "artisan", "serve" }, r.args }, "the file artisan means this is a Laravel project");
            if (try ctx.existsIn(r.dir, "public/index.php")) {
                if (r.args.len > 0) return ctx.fail(Exit.usage, "PHP's web server takes no arguments for the program", .{});
                return eco.single(ctx, r, &tools.php, &.{&.{ "-S", "localhost:8000", "-t", "public" }}, "PHP's own web server, for public/index.php");
            }
            if (try ctx.existsIn(r.dir, "main.php")) return eco.single(ctx, r, &tools.php, &.{ &.{"main.php"}, r.args }, "the conventional entry file");
        },
        .build => return ctx.inapplicable("PHP needs no building, and composer.json has no build script", .{}),
        .clean => return ctx.inapplicable("composer.json has no clean script. List what the build produces as  outputs  in grynz.toml to have it deleted", .{}),
        .deps => unreachable,
    }
    return ctx.inapplicable("cannot tell how to {t} this PHP project: composer.json has no {s} script", .{ r.action, try std.mem.join(ctx.arena, " or ", scripts) });
}

fn usesCodeSniffer(ctx: *Context, dir: []const u8) !bool {
    for ([_][]const u8{ "phpcs.xml", "phpcs.xml.dist", ".phpcs.xml", ".phpcs.xml.dist" }) |name| if (try ctx.existsIn(dir, name)) return true;
    return false;
}

fn script(ctx: *Context, r: eco.Request, name: []const u8) Error!Plan {
    return eco.single(ctx, r, &tools.composer, &.{
        &.{"run-script"},
        // Composer stops scripts after five minutes, which a server outlives.
        if (r.action == .run) &.{"--timeout=0"} else &.{},
        try ctx.arena.dupe([]const u8, &.{name}),
        if (r.args.len > 0) &.{"--"} else &.{},
        r.args,
    }, try ctx.print("the \"{s}\" script in composer.json", .{name}));
}

/// A tool that Composer put into the project. Going through `php` works on
/// every system and uses the PHP that GRYNZ picked.
fn installed(ctx: *Context, r: eco.Request, doc: std.json.Value, name: []const u8, args: []const []const u8) Error!Plan {
    const dir = toml.string(doc, &.{ "config", "bin-dir" }) orelse
        try ctx.print("{s}/bin", .{toml.string(doc, &.{ "config", "vendor-dir" }) orelse "vendor"});
    const path = try ctx.print("{s}/{s}", .{ dir, name });
    if (!try ctx.existsIn(r.dir, path)) return .one(ctx.arena, .{
        .tool = try eco.projectTool(ctx, path, null),
        .args = try std.mem.concat(ctx.arena, []const u8, &.{ args, r.args }),
        .cwd = r.dir,
    }, "set up in this project");
    return eco.single(ctx, r, &tools.php, &.{ try ctx.arena.dupe([]const u8, &.{path}), args, r.args }, "set up in this project");
}

/// All commands of a script, including the scripts it refers to as "@name".
fn scriptText(ctx: *Context, doc: std.json.Value, name: []const u8, depth: usize) !?[]const u8 {
    const entry = toml.get(doc, &.{ "scripts", name }) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    const items: []const std.json.Value = if (entry == .array) entry.array.items else &.{entry};
    for (items) |item| {
        if (item != .string) continue;
        const text = item.string;
        if (depth < 4 and text.len > 1 and text[0] == '@') {
            const end = std.mem.indexOfScalar(u8, text, ' ') orelse text.len;
            if (try scriptText(ctx, doc, text[1..end], depth + 1)) |inner| try out.appendSlice(ctx.arena, inner);
        }
        try out.appendSlice(ctx.arena, text);
        try out.append(ctx.arena, '\n');
    }
    return out.items;
}

/// Whether any command of a script rewrites source files.
fn changesFiles(text: []const u8) bool {
    var lines = std.mem.tokenizeAny(u8, text, "\n&;");
    while (lines.next()) |line| {
        if (onlyChecks(line)) continue;
        for ([_][]const u8{ "pint", "php-cs-fixer", "phpcbf", "rector", "--fix", "--write" }) |mark| if (eco.contains(line, mark)) return true;
    }
    return false;
}

fn onlyChecks(text: []const u8) bool {
    for ([_][]const u8{ "--test", "--dry-run", "--check", "php-cs-fixer check" }) |mark| if (eco.contains(text, mark)) return true;
    return false;
}

fn dependsOn(doc: std.json.Value, name: []const u8) bool {
    for ([_][]const u8{ "require-dev", "require" }) |table| if (toml.get(doc, &.{ table, name }) != null) return true;
    return false;
}

fn projectName(ctx: *Context, dir: []const u8) Error!?[]const u8 {
    return toml.string(manifest(ctx, dir) catch |err| {
        if (err != error.Reported) return err;
        ctx.failure = null;
        return null;
    }, &.{"name"});
}

fn needs(ctx: *Context, dir: []const u8) Error![]const eco.Need {
    const text = toml.string(try manifest(ctx, dir), &.{ "require", "php" });
    return ctx.arena.dupe(eco.Need, &.{
        .{ .tool = &tools.php, .requirement = if (text) |t| try range(ctx.arena, t) else null, .source = "composer.json" },
        .{ .tool = &tools.composer },
    });
}

/// Composer's syntax in the form version.zig reads: "|" means "||", and "~8.1"
/// allows 8.4, as Ruby's and Elixir's "~>" do.
fn range(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const joined = try std.mem.replaceOwned(u8, arena, text, "||", "|");
    const either = try std.mem.replaceOwned(u8, arena, joined, "|", " || ");
    return std.mem.replaceOwned(u8, arena, either, "~", "~>");
}

fn links(l: *eco.Links) Error!void {
    const doc = try manifest(l.ctx, l.dir);
    for ([_][]const u8{ "require", "require-dev" }) |table| {
        const found = toml.get(doc, &.{table}) orelse continue;
        if (found == .object) for (found.object.keys()) |name| try l.name(name);
    }
}

test range {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const satisfies = @import("../version.zig").satisfies;
    const cases = [_]struct { []const u8, u32, u32, bool }{
        .{ "^7.4|^8.0", 8, 3, true },
        .{ "^7.4 || ^8.0", 8, 3, true },
        .{ "~8.1", 8, 4, true },
        .{ "~8.1.0 || ~8.2.0", 8, 3, false },
        .{ ">=8.1 <8.5", 8, 5, false },
        .{ "8.2.*", 8, 2, true },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c[0]});
        try std.testing.expectEqual(c[3], satisfies(try range(arena.allocator(), c[0]), .{ .major = c[1], .minor = c[2] }).?);
    }
}

test changesFiles {
    try std.testing.expect(changesFiles("pint"));
    try std.testing.expect(changesFiles("phpstan analyse\nphp-cs-fixer fix"));
    try std.testing.expect(!changesFiles("pint --test\nphpstan analyse"));
}
