const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const toml = @import("../toml.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Exit = @import("../context.zig").Exit;
const Plan = @import("../plan.zig").Plan;

pub const ecosystem: eco.Ecosystem = .{
    .id = "node",
    .name = "Node.js",
    .manifests = &.{"package.json"},
    .plan = plan,
    .needs = needs,
    .projectName = projectName,
    .links = links,
    .covers = covers,
};

const Manager = enum { npm, pnpm, yarn, bun };
const lockfiles = [_]struct { []const u8, Manager }{
    .{ "package-lock.json", .npm },
    .{ "npm-shrinkwrap.json", .npm },
    .{ "pnpm-lock.yaml", .pnpm },
    .{ "yarn.lock", .yarn },
    .{ "bun.lock", .bun },
    .{ "bun.lockb", .bun },
};

fn manifest(ctx: *Context, dir: []const u8) Error!std.json.Value {
    const text = try ctx.readIn(dir, "package.json") orelse return .null;
    return std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{}) catch
        ctx.fail(Exit.failure, "{s}{c}package.json is not valid JSON", .{ dir, std.fs.path.sep });
}

const Found = struct { manager: Manager, locked: bool, pinned: bool = false };

/// packageManager wins, then the lockfile. In a workspace both usually sit in a
/// parent directory.
fn packageManager(ctx: *Context, start: []const u8) Error!Found {
    var dir = start;
    while (true) {
        const doc = manifest(ctx, dir) catch .null;
        var lock: ?Manager = null;
        var lock_name: []const u8 = "";
        var conflict: ?[]const u8 = null;
        for (lockfiles) |entry| {
            if (!try ctx.existsIn(dir, entry[0])) continue;
            if (lock != null and lock.? != entry[1]) conflict = entry[0];
            if (lock == null) {
                lock = entry[1];
                lock_name = entry[0];
            }
        }
        if (toml.string(doc, &.{"packageManager"})) |text| {
            const name = text[0 .. std.mem.indexOfScalar(u8, text, '@') orelse text.len];
            if (std.meta.stringToEnum(Manager, name)) |m| return .{ .manager = m, .locked = lock != null, .pinned = true };
        }
        if (conflict) |other| return ctx.fail(
            Exit.usage,
            "{s} has both {s} and {s}, so the package manager is unclear.\n  Delete the stale one, or set \"packageManager\" in package.json.",
            .{ dir, lock_name, other },
        );
        if (lock) |m| return .{ .manager = m, .locked = true };
        if (try ctx.existsIn(dir, ".git")) break;
        dir = std.fs.path.dirname(dir) orelse break;
    }
    return .{ .manager = .npm, .locked = false };
}

fn specFor(manager: Manager) *const tools.Spec {
    return switch (manager) {
        .npm => &tools.npm,
        .pnpm => &tools.pnpm,
        .yarn => &tools.yarn,
        .bun => &tools.bun,
    };
}

fn script(doc: std.json.Value, name: []const u8) ?[]const u8 {
    const text = toml.string(doc, &.{ "scripts", name }) orelse return null;
    // What `npm init` writes; it always fails.
    if (std.mem.indexOf(u8, text, "no test specified") != null) return null;
    return text;
}

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    const doc = try manifest(ctx, r.dir);
    if (r.action == .deps) {
        const pm = try packageManager(ctx, r.dir);
        const install: []const []const u8 = switch (pm.manager) {
            .npm => if (pm.locked) &.{"ci"} else &.{"install"},
            .pnpm, .bun => if (pm.locked) &.{ "install", "--frozen-lockfile" } else &.{"install"},
            .yarn => &.{"install"},
        };
        return eco.single(ctx, r, specFor(pm.manager), &.{ install, r.args }, "package.json and its lockfile");
    }
    if (r.action == .fmt) return format(ctx, r, doc);
    if (r.action == .fix) return fix(ctx, r, doc);
    const choices: []const []const u8 = if (r.bin) |name| try ctx.arena.dupe([]const u8, &.{name}) else switch (r.action) {
        .build => &.{"build"},
        .run => &.{ "start", "dev" },
        .@"test" => &.{"test"},
        .lint => &.{"lint"},
        .clean => &.{"clean"},
        .deps, .fix, .fmt => unreachable,
    };
    for (choices) |name| {
        const text = script(doc, name) orelse continue;
        // Vue's "lint" is `eslint . --fix`, but looking for problems must not
        // change files. The linter itself is asked instead, below.
        if (r.action == .lint and changesFiles(text)) continue;
        return runScript(ctx, r, name);
    }
    if (r.action == .run and r.bin == null) if (toml.string(doc, &.{"main"})) |main| {
        if (try ctx.existsIn(r.dir, main)) return eco.single(ctx, r, &tools.node, &.{ &.{main}, r.args }, "\"main\" in package.json");
    };
    if (r.action == .lint) for (linters) |tool| if (dependsOn(doc, tool[0])) return local(ctx, r, tool[1], tool[2..], tool[0]);
    if (r.action == .lint and script(doc, "lint") != null) return ctx.inapplicable("the \"lint\" script in package.json changes files, and there is no other linter GRYNZ knows", .{});
    if (r.action == .clean) return ctx.inapplicable("package.json has no clean script. List what the build produces as  outputs  in grynz.toml to have it deleted", .{});
    return ctx.inapplicable("package.json has no {s} script", .{try std.mem.join(ctx.arena, " or ", choices)});
}

fn runScript(ctx: *Context, r: eco.Request, name: []const u8) Error!Plan {
    const pm = try packageManager(ctx, r.dir);
    // Only npm needs a separator before script arguments.
    const separator: []const []const u8 = if (pm.manager == .npm and r.args.len > 0) &.{"--"} else &.{};
    return eco.single(ctx, r, specFor(pm.manager), &.{ &.{ "run", name }, separator, r.args }, try ctx.print("the \"{s}\" script in package.json", .{name}));
}

/// Package, program, arguments.
const linters = [_][]const []const u8{
    &.{ "eslint", "eslint", "." },
    &.{ "@biomejs/biome", "biome", "lint" },
    &.{ "oxlint", "oxlint" },
};
const fixers = [_][]const []const u8{
    &.{ "eslint", "eslint", "--fix", "." },
    &.{ "@biomejs/biome", "biome", "lint", "--write" },
    &.{ "oxlint", "oxlint", "--fix" },
};
/// Package, arguments to write and arguments to check.
const formatters = [_]struct { []const u8, []const u8, []const []const u8, []const []const u8 }{
    .{ "prettier", "prettier", &.{ "--write", "." }, &.{ "--check", "." } },
    .{ "@biomejs/biome", "biome", &.{ "format", "--write" }, &.{"format"} },
    .{ "oxfmt", "oxfmt", &.{}, &.{"--check"} },
};

fn fix(ctx: *Context, r: eco.Request, doc: std.json.Value) Error!Plan {
    if (fixScript(doc)) |name| return runScript(ctx, r, name);
    for (fixers) |tool| if (dependsOn(doc, tool[0])) return local(ctx, r, tool[1], tool[2..], tool[0]);
    return ctx.inapplicable("package.json sets up nothing GRYNZ knows that can fix problems (a lint:fix script, ESLint, Biome or oxlint)", .{});
}

fn fixScript(doc: std.json.Value) ?[]const u8 {
    for ([_][]const u8{ "lint:fix", "lint-fix", "fix:lint", "fix-lint", "eslint:fix", "fix" }) |name| if (script(doc, name) != null) return name;
    // A "lint" that changes files is a fixer by another name.
    return if (changesFiles(script(doc, "lint") orelse return null)) "lint" else null;
}

/// The repository's own script knows which files to format, so it comes first.
/// Names do not settle what a script does: "format" often only checks, next to
/// a "format:fix" that writes.
fn format(ctx: *Context, r: eco.Request, doc: std.json.Value) Error!Plan {
    const writing = [_][]const u8{ "format:fix", "format:write", "fmt:fix", "fmt:write", "prettier:write", "format", "fmt", "prettier" };
    const checking = [_][]const u8{ "format:check", "format:ci", "fmt:check", "check:format", "prettier:check", "format", "fmt", "prettier" };
    for (if (r.check) checking else writing) |name| {
        const text = script(doc, name) orelse continue;
        if (only(text) == !r.check) continue;
        return runScript(ctx, r, name);
    }
    for (formatters) |f| if (dependsOn(doc, f[0])) return local(ctx, r, f[1], if (r.check) f[3] else f[2], f[0]);
    for (if (r.check) writing else checking) |name| if (script(doc, name) != null)
        return ctx.inapplicable("the \"{s}\" script in package.json {s}", .{ name, if (r.check) "changes files, and there is none that only checks" else "only checks, and there is none that changes files" });
    return ctx.inapplicable("package.json sets up no formatter GRYNZ knows (a format script, Prettier, Biome or oxfmt)", .{});
}

/// Whether a formatting script only checks.
fn only(text: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, text, " \t");
    while (words.next()) |word| {
        for ([_][]const u8{ "--check", "-c", "--list-different", "-l", "ci" }) |flag| if (std.mem.eql(u8, word, flag)) return true;
        // `turbo run format:check` and the like.
        if (std.mem.endsWith(u8, word, ":check") or std.mem.endsWith(u8, word, ":ci")) return true;
    }
    return false;
}

fn changesFiles(text: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, text, " \t");
    while (words.next()) |word| if (std.mem.eql(u8, word, "--fix") or std.mem.eql(u8, word, "--write")) return true;
    return false;
}

fn dependsOn(doc: std.json.Value, name: []const u8) bool {
    for ([_][]const u8{ "devDependencies", "dependencies" }) |table| if (toml.get(doc, &.{ table, name }) != null) return true;
    return false;
}

/// A program from node_modules, there or in a workspace root above.
fn local(ctx: *Context, r: eco.Request, name: []const u8, args: []const []const u8, reason: []const u8) Error!Plan {
    var dir = r.dir;
    const path = while (true) {
        if (try tools.find(ctx, try ctx.join(&.{ dir, "node_modules", ".bin", name }))) |found| break found;
        if (try ctx.existsIn(dir, ".git")) break null;
        dir = std.fs.path.dirname(dir) orelse break null;
    };
    return .one(ctx.arena, .{
        .tool = try eco.projectTool(ctx, name, path),
        .args = try std.mem.concat(ctx.arena, []const u8, &.{ args, r.args }),
        .cwd = r.dir,
    }, try ctx.print("{s} is a dependency in package.json", .{reason}));
}

test only {
    try std.testing.expect(only("vp fmt --check \"src/**\""));
    try std.testing.expect(only("turbo run format:check"));
    try std.testing.expect(!only("prettier --write ."));
    try std.testing.expect(!only("oxfmt"));
}

/// A workspace root with a script for the action is the repository's own way of
/// running it everywhere, so its members must not run a second time.
fn covers(ctx: *Context, dir: []const u8, action: eco.Action) Error!bool {
    const doc = try manifest(ctx, dir);
    if (toml.get(doc, &.{"workspaces"}) == null and !try ctx.existsIn(dir, "pnpm-workspace.yaml")) return false;
    return switch (action) {
        .build => script(doc, "build") != null,
        .@"test" => script(doc, "test") != null,
        .run => false,
        .lint => script(doc, "lint") != null or for (linters) |tool| {
            if (dependsOn(doc, tool[0])) break true;
        } else false,
        .fix => fixScript(doc) != null or for (fixers) |tool| {
            if (dependsOn(doc, tool[0])) break true;
        } else false,
        .fmt => script(doc, "format") != null or script(doc, "fmt") != null or for (formatters) |f| {
            if (dependsOn(doc, f[0])) break true;
        } else false,
        .clean => script(doc, "clean") != null,
        // One install at the root serves every member.
        .deps => true,
    };
}

fn needs(ctx: *Context, dir: []const u8) Error![]const eco.Need {
    var list: std.ArrayList(eco.Need) = .empty;
    const doc = try manifest(ctx, dir);
    var node: eco.Need = .{ .tool = &tools.node };
    if (toml.string(doc, &.{ "engines", "node" })) |v| node = .{ .tool = &tools.node, .requirement = v, .source = "package.json engines" };
    for ([_][]const u8{ ".nvmrc", ".node-version" }) |name| {
        if (try eco.versionAbove(ctx, dir, name)) |v| node = .{ .tool = &tools.node, .requirement = release(v), .source = name };
    }
    try list.append(ctx.arena, node);
    const pm = try packageManager(ctx, dir);
    var manager: eco.Need = .{ .tool = specFor(pm.manager) };
    if (toml.string(doc, &.{ "engines", @tagName(pm.manager) })) |v| {
        manager.requirement = v;
        manager.source = "package.json engines";
    }
    // Corepack, and pnpm and Yarn themselves, switch to the version named there.
    if (pm.pinned and pm.manager != .npm) manager.fetches_itself = "*";
    try list.append(ctx.arena, manager);
    return list.items;
}

/// Version files may name a release line instead of a number.
fn release(text: []const u8) ?[]const u8 {
    const lines = [_][2][]const u8{
        .{ "argon", "4" },    .{ "boron", "6" },     .{ "carbon", "8" }, .{ "dubnium", "10" }, .{ "erbium", "12" },  .{ "fermium", "14" },
        .{ "gallium", "16" }, .{ "hydrogen", "18" }, .{ "iron", "20" },  .{ "jod", "22" },     .{ "krypton", "24" }, .{ "lithium", "26" },
    };
    const name = if (std.mem.startsWith(u8, text, "lts/")) text[4..] else text;
    for (lines) |line| if (std.ascii.eqlIgnoreCase(name, line[0])) return line[1];
    // "lts/*", "node" and "stable" accept whatever is current.
    return if (std.mem.indexOfAny(u8, name, "0123456789") != null) name else null;
}

fn projectName(ctx: *Context, dir: []const u8) Error!?[]const u8 {
    return toml.string(manifest(ctx, dir) catch return null, &.{"name"});
}

fn links(l: *eco.Links) Error!void {
    const doc = try manifest(l.ctx, l.dir);
    for ([_][]const u8{ "dependencies", "devDependencies", "optionalDependencies" }) |table| {
        const deps = toml.get(doc, &.{table}) orelse continue;
        if (deps != .object) continue;
        var it = deps.object.iterator();
        while (it.next()) |dep| {
            if (dep.value_ptr.* != .string) continue;
            const spec = dep.value_ptr.string;
            for ([_][]const u8{ "file:", "link:", "portal:" }) |prefix| {
                if (std.mem.startsWith(u8, spec, prefix)) try l.path(spec[prefix.len..]);
            }
            try l.name(dep.key_ptr.*);
        }
    }
}
