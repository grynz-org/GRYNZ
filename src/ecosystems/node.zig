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
    const choices: []const []const u8 = if (r.bin) |name| try ctx.arena.dupe([]const u8, &.{name}) else switch (r.action) {
        .build => &.{"build"},
        .run => &.{ "start", "dev" },
        .@"test" => &.{"test"},
        .deps => unreachable,
    };
    for (choices) |name| {
        if (script(doc, name) == null) continue;
        const pm = try packageManager(ctx, r.dir);
        // Only npm needs a separator before script arguments.
        const separator: []const []const u8 = if (pm.manager == .npm and r.args.len > 0) &.{"--"} else &.{};
        return eco.single(ctx, r, specFor(pm.manager), &.{
            &.{ "run", name }, separator, r.args,
        }, try ctx.print("the \"{s}\" script in package.json", .{name}));
    }
    if (r.action == .run and r.bin == null) if (toml.string(doc, &.{"main"})) |main| {
        if (try ctx.existsIn(r.dir, main)) return eco.single(ctx, r, &tools.node, &.{ &.{main}, r.args }, "\"main\" in package.json");
    };
    return ctx.inapplicable("package.json has no {s} script", .{try std.mem.join(ctx.arena, " or ", choices)});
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
