//! Projects described by a manifest. Each ecosystem lives in its own file under
//! ecosystems/ and maps GRYNZ's verbs onto that ecosystem's own tool.

const std = @import("std");
const Context = @import("context.zig").Context;
const Target = @import("target.zig").Target;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;
const plans = @import("plan.zig");
const tools = @import("tools.zig");
const toml = @import("toml.zig");
const config = @import("config.zig");
const toolchain = @import("toolchain.zig");
const versions = @import("version.zig");
const Plan = plans.Plan;
const Step = plans.Step;

pub const Action = enum {
    build,
    run,
    @"test",
    deps,
    lint,
    fix,
    fmt,
    clean,

    /// Whether projects must be handled after the ones they depend on.
    pub fn ordered(action: Action) bool {
        return switch (action) {
            .build, .@"test", .deps, .run => true,
            .lint, .fix, .fmt, .clean => false,
        };
    }

    /// Whether a project has to wait for the ones it depends on. Fixers compile
    /// what they fix, and must not read a project that is just being rewritten.
    pub fn waits(action: Action) bool {
        return action.ordered() or action == .fix;
    }
};

pub const Request = struct {
    action: Action,
    dir: []const u8,
    args: []const []const u8 = &.{},
    release: bool = false,
    /// `build` only: the system to build for, when it is not this one.
    target: ?Target = null,
    /// Which program to run when a project has several.
    bin: ?[]const u8 = null,
    /// `fmt` only: report unformatted files instead of changing them.
    check: bool = false,
    /// Part of a run over the whole repository, see `combine`.
    everything: bool = false,
    /// Asked in place of a project type that cannot do this, see `Ecosystem.fallback`.
    secondary: bool = false,
};

/// A tool the project needs, and the version it asks for.
pub const Need = struct {
    tool: *const tools.Spec,
    requirement: ?[]const u8 = null,
    /// The file that states the requirement.
    source: []const u8 = "",
    /// Installed versions in this range download the required one themselves.
    fetches_itself: ?[]const u8 = null,

    /// Null when the requirement is written in a way GRYNZ does not understand.
    pub fn accepts(need: Need, v: versions.Version) ?bool {
        const requirement = need.requirement orelse return true;
        if (need.fetches_itself) |range| if (versions.satisfies(range, v) orelse false) return true;
        return versions.satisfies(requirement, v);
    }
};

/// What a project needs, including versions pinned outside its manifest.
pub fn needs(ctx: *Context, project: Project) Error![]const Need {
    const list = try ctx.arena.dupe(Need, try project.ecosystem.needs(ctx, project.dir));
    for (list) |*need| {
        const name = need.tool.toolchain orelse continue;
        if (need.tool.borrowed) continue;
        const pin = try pinned(ctx, project.dir, name) orelse continue;
        // grynz.toml has the last word; the other files only fill gaps.
        if (need.requirement != null and !pin.final) continue;
        need.* = .{
            .tool = need.tool,
            .requirement = pin.requirement,
            .source = pin.source,
            .fetches_itself = if (pin.final) null else need.fetches_itself,
        };
    }
    return list;
}

pub const Pin = struct { requirement: []const u8, source: []const u8, final: bool = false };

/// A toolchain version set in grynz.toml, .tool-versions or mise.toml.
pub fn pinned(ctx: *Context, dir: []const u8, name: []const u8) Error!?Pin {
    if (toml.string(ctx.config.raw, &.{ "toolchains", name })) |v| return .{ .requirement = v, .source = "grynz.toml", .final = true };
    if (try fileAbove(ctx, dir, ".tool-versions")) |text| {
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            var words = std.mem.tokenizeAny(u8, line, " \t");
            if (!isNamed(words.next() orelse continue, name)) continue;
            if (plainVersion(words.next() orelse continue)) |v| return .{ .requirement = v, .source = ".tool-versions" };
        }
    }
    for ([_][]const u8{ "mise.toml", ".mise.toml" }) |file| {
        const text = try fileAbove(ctx, dir, file) orelse continue;
        var diagnostic: toml.Diagnostic = .{};
        const doc = toml.parse(ctx.arena, text, &diagnostic) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidToml => continue,
        };
        const table = toml.get(doc, &.{"tools"}) orelse continue;
        if (table != .object) continue;
        for (table.object.keys(), table.object.values()) |key, value| {
            if (!isNamed(key, name)) continue;
            const v = if (value == .string) value.string else toml.string(value, &.{"version"}) orelse continue;
            if (plainVersion(v)) |plain| return .{ .requirement = plain, .source = file };
        }
    }
    return null;
}

fn isNamed(word: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, word, name)) return true;
    return (std.mem.eql(u8, name, "node") and std.mem.eql(u8, word, "nodejs")) or
        (std.mem.eql(u8, name, "go") and std.mem.eql(u8, word, "golang"));
}

/// "temurin-21.0.1+12" becomes "21.0.1"; "latest" and paths become null.
fn plainVersion(text: []const u8) ?[]const u8 {
    if (std.mem.indexOfAny(u8, text, ":/\\") != null) return null;
    const start = std.mem.indexOfAny(u8, text, "0123456789") orelse return null;
    const end = std.mem.indexOfNonePos(u8, text, start, "0123456789.") orelse text.len;
    return std.mem.trimEnd(u8, text[start..end], ".");
}

/// The closest file called `name` in `dir` or above it, inside the repository.
pub fn fileAbove(ctx: *Context, start: []const u8, name: []const u8) !?[]const u8 {
    var dir = start;
    while (true) {
        if (try ctx.readIn(dir, name)) |text| return text;
        if (try ctx.existsIn(dir, ".git")) return null;
        dir = std.fs.path.dirname(dir) orelse return null;
    }
}

/// Like `versionFile`, but a file at the top of the repository counts too.
pub fn versionAbove(ctx: *Context, dir: []const u8, name: []const u8) !?[]const u8 {
    return firstLine(try fileAbove(ctx, dir, name) orelse return null);
}

fn firstLine(text: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len > 0 and trimmed[0] != '#') return trimmed;
    }
    return null;
}

/// Collects references from one project to others in the same repository.
pub const Links = struct {
    ctx: *Context,
    dir: []const u8,
    paths: std.ArrayList([]const u8) = .empty,
    names: std.ArrayList([]const u8) = .empty,

    pub fn path(links: *Links, target: []const u8) !void {
        try links.paths.append(links.ctx.arena, try std.fs.path.resolve(links.ctx.arena, &.{ links.dir, target }));
    }
    pub fn name(links: *Links, text: []const u8) !void {
        try links.names.append(links.ctx.arena, text);
    }
};

pub const Ecosystem = struct {
    id: []const u8,
    name: []const u8,
    /// File names, or "*.ext" for any file with that ending.
    manifests: []const []const u8,
    /// Whether --release means something here.
    release: bool = false,
    /// Whether --target does.
    targets: bool = false,
    /// Fails with an explanation when the project cannot do what was asked.
    plan: *const fn (*Context, Request) Error!Plan,
    needs: *const fn (*Context, []const u8) Error![]const Need,
    projectName: ?*const fn (*Context, []const u8) Error!?[]const u8 = null,
    links: ?*const fn (*Links) Error!void = null,
    /// True when this project's own tool already builds the projects below it.
    ownsNested: ?*const fn (*Context, []const u8) Error!bool = null,
    /// True when running `action` here also runs it in the projects below, as
    /// a root package.json script usually does for its workspaces.
    covers: ?*const fn (*Context, []const u8, Action) Error!bool = null,
    /// Set for tools that only count where no other project type can do what
    /// was asked. Tells whether the directory is worth listing as a project.
    fallback: ?*const fn (*Context, []const u8) Error!bool = null,
};

pub const all = [_]Ecosystem{
    @import("ecosystems/cargo.zig").ecosystem,
    @import("ecosystems/go.zig").ecosystem,
    @import("ecosystems/node.zig").ecosystem,
    @import("ecosystems/python.zig").ecosystem,
    @import("ecosystems/zig.zig").ecosystem,
    @import("ecosystems/cmake.zig").ecosystem,
    @import("ecosystems/maven.zig").ecosystem,
    @import("ecosystems/gradle.zig").ecosystem,
    @import("ecosystems/mix.zig").ecosystem,
    @import("ecosystems/rebar.zig").ecosystem,
    @import("ecosystems/dotnet.zig").ecosystem,
    @import("ecosystems/composer.zig").ecosystem,
    @import("ecosystems/bundler.zig").ecosystem,
    @import("ecosystems/make.zig").makefile,
    @import("ecosystems/make.zig").justfile,
};

pub const Project = struct {
    dir: []const u8,
    ecosystem: *const Ecosystem,
    name: []const u8,
};

pub fn byId(id: []const u8) ?*const Ecosystem {
    for (&all) |*e| if (std.mem.eql(u8, e.id, id)) return e;
    return null;
}

pub fn manifestIn(e: *const Ecosystem, files: []const []const u8) ?[]const u8 {
    for (e.manifests) |name| for (files) |file| {
        if (if (name[0] == '*') std.ascii.endsWithIgnoreCase(file, name[1..]) else sameName(file, name)) return file;
    };
    return null;
}

/// Windows does not tell file names apart by case, and neither does macOS.
fn sameName(a: []const u8, b: []const u8) bool {
    return switch (@import("builtin").os.tag) {
        .windows, .macos => std.ascii.eqlIgnoreCase(a, b),
        else => std.mem.eql(u8, a, b),
    };
}

/// Every ecosystem with a manifest directly in `dir`, honouring a choice made
/// under [project."<dir>"] in grynz.toml.
pub fn detect(ctx: *Context, dir: []const u8) Error![]const Project {
    return detectAmong(ctx, dir, (try contents(ctx, dir)).files);
}

pub fn detectAmong(ctx: *Context, dir: []const u8, files: []const []const u8) Error![]const Project {
    var found: std.ArrayList(Project) = .empty;
    if (try projectSetting(ctx, dir, "ecosystem")) |chosen| if (chosen.len > 0) {
        const e = byId(chosen[0]) orelse return ctx.fail(Exit.usage, "grynz.toml names an unknown ecosystem '{s}'. Known: {s}", .{ chosen[0], try knownIds(ctx) });
        try found.append(ctx.arena, try describe(ctx, e, dir));
        return found.items;
    };
    for ([_]bool{ false, true }) |fallback| {
        if (fallback and found.items.len > 0) break;
        for (&all) |*e| {
            if ((e.fallback != null) != fallback) continue;
            if (manifestIn(e, files) != null) try found.append(ctx.arena, try describe(ctx, e, dir));
        }
    }
    return found.items;
}

pub fn knownIds(ctx: *Context) ![]const u8 {
    var ids: [all.len][]const u8 = undefined;
    for (&all, &ids) |*e, *id| id.* = e.id;
    return std.mem.join(ctx.arena, ", ", &ids);
}

fn describe(ctx: *Context, e: *const Ecosystem, dir: []const u8) Error!Project {
    const named = if (e.projectName) |f| try f(ctx, dir) else null;
    return .{ .dir = dir, .ecosystem = e, .name = named orelse std.fs.path.basename(dir) };
}

/// Reads [project."<path relative to grynz.toml>"].<key>.
pub fn projectSetting(ctx: *Context, dir: []const u8, key: []const u8) !?[]const []const u8 {
    const root = ctx.config.root orelse return null;
    const id = try relative(ctx, root, dir);
    if (toml.get(ctx.config.raw, &.{ "project", id, key }) == null) return null;
    return try ctx.config.list(ctx.arena, &.{ "project", id, key });
}

/// `dir` relative to `root` with forward slashes; "." for the root itself.
pub fn relative(ctx: *Context, root: []const u8, dir: []const u8) ![]const u8 {
    const text = try std.fs.path.relativeAlloc(ctx.arena, ctx.cwd, null, root, dir);
    if (text.len == 0) return ".";
    std.mem.replaceScalar(u8, text, '\\', '/');
    return text;
}

/// The closest directory at or above `start` that holds a manifest.
pub fn locate(ctx: *Context, start: []const u8) Error![]const Project {
    var dir = start;
    while (true) {
        const found = try detect(ctx, dir);
        if (found.len > 0) return found;
        if (try ctx.existsIn(dir, ".git")) return &.{};
        dir = std.fs.path.dirname(dir) orelse return &.{};
    }
}

pub const Choice = struct { project: ?Project, plan: Plan };

/// Picks the command for an action. When several ecosystems share a directory
/// and more than one could do it, this refuses rather than guesses.
pub fn choose(ctx: *Context, start: []const u8, request: Request, as: ?[]const u8) Error!Choice {
    const verb = @tagName(request.action);
    // Plans are made with the versions this project asks for.
    const before = ctx.managed;
    defer ctx.managed = before;
    if (as == null) if (ctx.config.root) |root| {
        const key = if (request.check) "fmt-check" else verb;
        const words = try commandWords(ctx, try ctx.config.list(ctx.arena, &.{ "commands", key }));
        const inside = std.mem.startsWith(u8, start, root);
        const nearest = if (words.len > 0 and inside) try locate(ctx, start) else &.{};
        // A nested project keeps its own commands.
        if (words.len > 0 and inside and (nearest.len == 0 or std.mem.eql(u8, nearest[0].dir, root))) {
            // Quietly building for the wrong system would be worse.
            if (request.target != null) return ctx.fail(Exit.usage, "grynz.toml replaces 'build', so --target cannot reach the compiler", .{});
            ctx.managed = try toolchain.forDir(ctx, root, nearest);
            var plan = try custom(ctx, root, words, request.args);
            plan.managed = ctx.managed;
            return .{ .project = if (nearest.len == 1) nearest[0] else null, .plan = plan };
        }
    };

    var found = try locate(ctx, start);
    if (found.len == 0) return ctx.fail(Exit.usage, "no project found in {s} or above it.\n  GRYNZ looks for: {s}", .{ start, try manifestNames(ctx) });
    if (as) |id| {
        found = for (found, 0..) |p, i| {
            if (std.mem.eql(u8, p.ecosystem.id, id)) break found[i .. i + 1];
        } else if (try fallbackIn(ctx, found[0].dir, id)) |p| try ctx.arena.dupe(Project, &.{p}) else return ctx.fail(Exit.usage, "{s} is not a '{s}' project. Known ecosystems: {s}", .{ found[0].dir, id, try knownIds(ctx) });
    }

    ctx.managed = try toolchain.forDir(ctx, found[0].dir, found);
    var usable: std.ArrayList(Choice) = .empty;
    var explanations: std.ArrayList([]const u8) = .empty;
    var inapplicable = true;
    if (request.check and ctx.config.root != null and toml.get(ctx.config.raw, &.{ "commands", "fmt" }) != null and as == null)
        return ctx.fail(Exit.usage, "grynz.toml replaces 'fmt', so --check needs its own command:  fmt-check = \"...\"  under [commands]", .{});
    for (found) |project| {
        var r = request;
        r.dir = project.dir;
        if (planWithOutputs(ctx, project, r)) |made| {
            var plan = made;
            plan.managed = ctx.managed;
            try usable.append(ctx.arena, .{ .project = project, .plan = plan });
        } else |err| {
            if (err != error.Reported) return err;
            // "Pick one of these" matters more than "nothing to run here".
            if (!ctx.failure.?.inapplicable and inapplicable) {
                inapplicable = false;
                explanations.clearRetainingCapacity();
            }
            if (ctx.failure.?.inapplicable == inapplicable) try explanations.append(ctx.arena, ctx.failure.?.message);
        }
    }
    if (usable.items.len == 1) {
        const only = usable.items[0];
        if (request.release and !only.project.?.ecosystem.release)
            return ctx.fail(Exit.usage, "--release has no meaning for {s} projects", .{only.project.?.ecosystem.name});
        if (request.target != null and !only.project.?.ecosystem.targets)
            return ctx.fail(Exit.usage, "--target has no meaning for {s} projects", .{only.project.?.ecosystem.name});
        return only;
    }
    // The people who wrote a "clean" target for their Python project meant it.
    if (usable.items.len == 0 and inapplicable and as == null and found[0].ecosystem.fallback == null) for (&all) |*e| {
        if (e.fallback == null or manifestIn(e, (try contents(ctx, found[0].dir)).files) == null) continue;
        const failure = ctx.failure;
        var r = request;
        r.dir = found[0].dir;
        r.secondary = true;
        var plan = e.plan(ctx, r) catch |err| {
            if (err != error.Reported) return err;
            ctx.failure = failure;
            continue;
        };
        if (request.release or request.target != null)
            return ctx.fail(Exit.usage, "{s} has no meaning for {s}", .{ if (request.release) "--release" else "--target", e.name });
        plan.managed = ctx.managed;
        return .{ .project = try describe(ctx, e, r.dir), .plan = plan };
    };
    if (usable.items.len == 0) {
        const message = try std.mem.join(ctx.arena, "\n  ", explanations.items);
        if (inapplicable) return ctx.inapplicable("{s}", .{message});
        return ctx.fail(ctx.failure.?.code, "{s}", .{message});
    }

    if (try combine(ctx, request, usable.items)) |plan| return .{ .project = null, .plan = plan };

    var w: std.Io.Writer.Allocating = .init(ctx.arena);
    for (usable.items) |c| w.writer.print("\n  grynz {s} --as {s: <8} {s}", .{
        verb, c.project.?.ecosystem.id, try std.mem.join(ctx.arena, " && ", try plans.describe(ctx, c.plan)),
    }) catch return error.OutOfMemory;
    return ctx.fail(Exit.usage, "{s} has more than one project type. Choose one:{s}\n  To make it permanent, set  ecosystem = \"...\"  under [project.\"{s}\"] in grynz.toml.", .{
        found[0].dir, w.written(), try relative(ctx, ctx.config.root orelse found[0].dir, found[0].dir),
    });
}

/// A Makefile or the like beside another project, when asked for by name.
fn fallbackIn(ctx: *Context, dir: []const u8, id: []const u8) Error!?Project {
    const e = byId(id) orelse return null;
    if (e.fallback == null or manifestIn(e, (try contents(ctx, dir)).files) == null) return null;
    return try describe(ctx, e, dir);
}

/// Cleaning also covers whatever grynz.toml lists as the project's outputs.
fn planWithOutputs(ctx: *Context, project: Project, r: Request) Error!Plan {
    if (r.action != .clean) return project.ecosystem.plan(ctx, r);
    const outputs = try projectSetting(ctx, r.dir, "outputs") orelse &.{};
    var plan = project.ecosystem.plan(ctx, r) catch |err| plan: {
        if (err != error.Reported or !ctx.failure.?.inapplicable or outputs.len == 0) return err;
        break :plan Plan{ .steps = &.{}, .reason = "outputs listed in grynz.toml" };
    };
    var remove: std.ArrayList([]const u8) = .empty;
    try remove.appendSlice(ctx.arena, plan.remove);
    for (outputs) |name| {
        const path = try outputPath(ctx, r.dir, name);
        if (ctx.exists(path)) try remove.append(ctx.arena, path);
    }
    plan.remove = remove.items;
    return plan;
}

/// An entry of `outputs` as an absolute path. Outputs get deleted, so they have
/// to stay inside the project.
pub fn outputPath(ctx: *Context, dir: []const u8, name: []const u8) Error![]const u8 {
    const full = try std.fs.path.resolve(ctx.arena, &.{ dir, name });
    const inside = full.len > dir.len and std.mem.startsWith(u8, full, dir) and std.fs.path.isSep(full[dir.len]);
    if (!inside) return ctx.fail(Exit.usage, "grynz.toml: output '{s}' of {s} must be a path inside that project", .{ name, dir });
    // A link on the way there can lead out of the project again. The output
    // itself may be a link: deleting that leaves its target alone.
    var parent = std.fs.path.dirname(full).?;
    while (parent.len > dir.len and !ctx.exists(parent)) parent = std.fs.path.dirname(parent).?;
    const cwd = std.Io.Dir.cwd();
    const real_parent = cwd.realPathFileAlloc(ctx.io, parent, ctx.arena) catch |err| return ctx.fail(Exit.failure, "cannot follow {s}: {t}", .{ parent, err });
    const real_dir = cwd.realPathFileAlloc(ctx.io, dir, ctx.arena) catch |err| return ctx.fail(Exit.failure, "cannot follow {s}: {t}", .{ dir, err });
    if (!std.mem.eql(u8, real_parent, real_dir) and !@import("workspace.zig").isInside(real_parent, real_dir))
        return ctx.fail(Exit.usage, "grynz.toml: output '{s}' of {s} leads outside that project, to {s}", .{ name, dir, real_parent });
    return full;
}

/// The ones among `names` that exist in `dir`, as absolute paths.
pub fn existing(ctx: *Context, dir: []const u8, names: []const []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (names) |name| if (try ctx.existsIn(dir, name)) try list.append(ctx.arena, try ctx.join(&.{ dir, name }));
    return list.items;
}

/// Two ways of building the same thing, so doing both would be wrong.
const rivals = [_][2][]const u8{ .{ "maven", "gradle" }, .{ "zig", "cmake" } };

/// A directory with, say, Cargo.toml and package.json needs the dependencies of
/// both, and "everything" means both too. Null when only the user can decide.
fn combine(ctx: *Context, request: Request, choices: []const Choice) !?Plan {
    if (request.action == .run or request.args.len > 0) return null;
    // Building and testing one directory in two ways is rarely what was meant.
    const either = request.action == .build or request.action == .@"test";
    if (either and !request.everything) return null;
    var remove: std.ArrayList([]const u8) = .empty;
    var steps: std.ArrayList(Step) = .empty;
    var reasons: std.ArrayList([]const u8) = .empty;
    for (choices) |c| {
        if (either) for (choices) |other| for (rivals) |pair| {
            if (std.mem.eql(u8, c.project.?.ecosystem.id, pair[0]) and std.mem.eql(u8, other.project.?.ecosystem.id, pair[1])) return null;
        };
        if (c.plan.scratch != null) return null;
        try steps.appendSlice(ctx.arena, c.plan.steps);
        for (c.plan.remove) |path| {
            for (remove.items) |old| {
                if (std.mem.eql(u8, old, path)) break;
            } else try remove.append(ctx.arena, path);
        }
        try reasons.append(ctx.arena, c.plan.reason);
    }
    return .{
        .steps = steps.items,
        .reason = try std.mem.join(ctx.arena, "; ", reasons.items),
        .managed = ctx.managed,
        .remove = remove.items,
        .keep_going = request.action == .lint or request.action == .fix or request.check,
    };
}

fn manifestNames(ctx: *Context) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (all) |e| try names.append(ctx.arena, e.manifests[0]);
    return std.mem.join(ctx.arena, ", ", names.items);
}

/// "make all" and ["make", "all"] mean the same thing. No shell is involved.
fn commandWords(ctx: *Context, items: []const []const u8) ![]const []const u8 {
    if (items.len != 1) return items;
    var words: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var quote: ?u8 = null;
    var started = false;
    for (items[0]) |c| {
        if (quote) |q| {
            if (c == q) quote = null else try word.append(ctx.arena, c);
        } else if (c == '"' or c == '\'') {
            quote = c;
            started = true;
        } else if (c == ' ' or c == '\t') {
            if (started) try words.append(ctx.arena, try word.toOwnedSlice(ctx.arena));
            started = false;
        } else {
            try word.append(ctx.arena, c);
            started = true;
        }
    }
    if (started) try words.append(ctx.arena, word.items);
    return words.items;
}

fn custom(ctx: *Context, dir: []const u8, words: []const []const u8, args: []const []const u8) !Plan {
    // A path such as ./build.sh is relative to grynz.toml, not to the caller.
    const is_path = std.mem.indexOfAny(u8, words[0], "/\\") != null;
    const path = try tools.find(ctx, if (is_path) try std.fs.path.resolve(ctx.arena, &.{ dir, words[0] }) else words[0]);
    const spec = try ctx.arena.create(tools.Spec);
    spec.* = tools.local;
    spec.name = try ctx.print("'{s}' (from [commands] in grynz.toml)", .{words[0]});
    spec.candidates = try ctx.arena.dupe([]const []const u8, &.{try ctx.arena.dupe([]const u8, words[0..1])});
    return .one(ctx.arena, .{
        .tool = .{
            .label = words[0],
            .argv = try ctx.arena.dupe([]const u8, &.{path orelse words[0]}),
            .found = path != null,
            .spec = spec,
        },
        .args = try std.mem.concat(ctx.arena, []const u8, &.{ words[1..], args }),
        .cwd = dir,
    }, "set under [commands] in grynz.toml");
}

// Helpers shared by the ecosystem files.

pub fn step(ctx: *Context, request: Request, spec: *const tools.Spec, parts: []const []const []const u8) !Step {
    return .{
        .tool = try tools.resolve(ctx, spec),
        .args = try std.mem.concat(ctx.arena, []const u8, parts),
        .cwd = request.dir,
    };
}

pub fn single(ctx: *Context, request: Request, spec: *const tools.Spec, parts: []const []const []const u8, reason: []const u8) Error!Plan {
    return .one(ctx.arena, try step(ctx, request, spec, parts), reason);
}

/// A wrapper script checked into the project (mvnw, gradlew), else the tool.
pub fn wrapper(ctx: *Context, dir: []const u8, script: []const u8, spec: *const tools.Spec) !tools.Resolved {
    const path = try tools.find(ctx, try ctx.join(&.{ dir, script })) orelse return tools.resolve(ctx, spec);
    const argv = try ctx.arena.dupe([]const u8, &.{path});
    return .{ .label = try ctx.print("./{s}", .{script}), .argv = argv, .found = true, .spec = spec };
}

pub fn contains(text: ?[]const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text orelse return false, needle) != null;
}

/// The first line of a small version file such as .nvmrc.
pub fn versionFile(ctx: *Context, dir: []const u8, name: []const u8) !?[]const u8 {
    return firstLine(try ctx.readIn(dir, name) orelse return null);
}

/// Reads a manifest that must be valid.
pub fn readToml(ctx: *Context, dir: []const u8, name: []const u8) Error!?std.json.Value {
    const text = try ctx.readIn(dir, name) orelse return null;
    var diagnostic: toml.Diagnostic = .{};
    return toml.parse(ctx.arena, text, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidToml => ctx.fail(Exit.failure, "{s}{c}{s}:{d}: this line is not valid TOML", .{ dir, std.fs.path.sep, name, diagnostic.line }),
    };
}

pub const Contents = struct { files: []const []const u8, dirs: []const []const u8 };

/// Sorted names of everything directly inside `dir`. Links count as files.
pub fn contents(ctx: *Context, dir: []const u8) !Contents {
    var files: std.ArrayList([]const u8) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    var handle = std.Io.Dir.cwd().openDir(ctx.io, dir, .{ .iterate = true }) catch return .{ .files = &.{}, .dirs = &.{} };
    defer handle.close(ctx.io);
    var it = handle.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        try (if (entry.kind == .directory) &dirs else &files).append(ctx.arena, try ctx.arena.dupe(u8, entry.name));
    }
    for ([_][][]const u8{ files.items, dirs.items }) |names| std.mem.sort([]const u8, names, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return .{ .files = files.items, .dirs = dirs.items };
}

/// Names of the directories directly inside `dir`.
pub fn subdirs(ctx: *Context, dir: []const u8) ![]const []const u8 {
    return (try contents(ctx, dir)).dirs;
}

pub fn filesIn(ctx: *Context, dir: []const u8) ![]const []const u8 {
    return (try contents(ctx, dir)).files;
}

/// Names of one kind only, for callers that must not mistake a link for a file.
pub fn entries(ctx: *Context, dir: []const u8, kind: std.Io.File.Kind) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var handle = std.Io.Dir.cwd().openDir(ctx.io, dir, .{ .iterate = true }) catch return names.items;
    defer handle.close(ctx.io);
    var it = handle.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        if (entry.kind == kind) try names.append(ctx.arena, try ctx.arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return names.items;
}

/// A tool the project itself installs, so GRYNZ cannot offer to.
pub fn projectTool(ctx: *Context, name: []const u8, path: ?[]const u8) !tools.Resolved {
    const spec = try ctx.arena.create(tools.Spec);
    spec.* = tools.local;
    spec.name = name;
    spec.candidates = try ctx.arena.dupe([]const []const u8, &.{try ctx.arena.dupe([]const u8, &.{name})});
    spec.hint = .{ .windows = "grynz deps", .macos = "grynz deps", .linux = "grynz deps" };
    return .{ .label = name, .argv = try ctx.arena.dupe([]const u8, &.{path orelse name}), .found = path != null, .spec = spec };
}

/// One text holding all arguments, for tools that split it again themselves.
pub fn quoteAll(ctx: *Context, args: []const []const u8, tool: []const u8) Error![]const u8 {
    var w: std.Io.Writer.Allocating = .init(ctx.arena);
    for (args, 0..) |arg, i| {
        const quote: u8 = if (!contains(arg, "'")) '\'' else '"';
        if (quote == '"' and contains(arg, "\"")) return ctx.fail(Exit.usage, "{s} cannot pass an argument that has both kinds of quotes: {s}", .{ tool, arg });
        w.writer.print("{s}{c}{s}{c}", .{ if (i > 0) " " else "", quote, arg, quote }) catch return error.OutOfMemory;
    }
    return w.written();
}
