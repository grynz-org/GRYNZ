//! Connects the command line to the planners and the executor.

const std = @import("std");
const cache = @import("cache.zig");
const changes = @import("changes.zig");
const cli = @import("cli.zig");
const completions = @import("completions.zig");
const config = @import("config.zig");
const doctor = @import("doctor.zig");
const eco = @import("ecosystem.zig");
const languages = @import("languages.zig");
const plans = @import("plan.zig");
const process = @import("process.zig");
const scaffold = @import("scaffold.zig");
const setup = @import("setup.zig");
const targets = @import("target.zig");
const toolchain = @import("toolchain.zig");
const watch = @import("watch.zig");
const workspace = @import("workspace.zig");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;
const Plan = plans.Plan;
const Status = process.Status;

/// Set once, in build.zig.zon.
pub const version = @import("build_info").version;

pub fn main(ctx: *Context, argv: []const []const u8) Error!Status {
    const options = try cli.parse(ctx, argv);
    switch (options.command) {
        .help => cli.writeHelp(ctx.out) catch {},
        .version => write(ctx, "grynz {s}\n", .{version}),
        .completions => return printCompletions(ctx, options),
        .toolchain => return toolchains(ctx, options),
        .cache => return caches(ctx, options),
        .upgrade => {
            if (options.targets.len > 0) return ctx.fail(Exit.usage, "'grynz upgrade' takes no arguments; it always installs the newest release", .{});
            try @import("upgrade.zig").run(ctx, options.check);
        },
        else => {
            try config.load(ctx, try configFrom(ctx, options), options.profile);
            return switch (options.command) {
                .info => info(ctx, options),
                .doctor => diagnose(ctx, options),
                .setup => prepare(ctx, options),
                .new => create(ctx, options),
                .graph => graph(ctx, options),
                else => work(ctx, options),
            };
        },
    }
    return .ok;
}

/// 'grynz build api' means the same as 'grynz build' inside api.
fn configFrom(ctx: *Context, options: cli.Options) Error![]const []const u8 {
    const target = options.target() orelse return ctx.arena.dupe([]const u8, &.{ctx.cwd});
    if (options.all or options.command == .new) return ctx.arena.dupe([]const u8, &.{ctx.cwd});
    const path = try ctx.absolute(target);
    return ctx.arena.dupe([]const u8, &.{ if (ctx.isDir(path)) path else std.fs.path.dirname(path) orelse ctx.cwd, ctx.cwd });
}

/// build, run, test and deps.
fn work(ctx: *Context, options: cli.Options) Error!Status {
    if (options.all) return everything(ctx, options);
    if (options.targets.len > 1)
        return ctx.fail(Exit.usage, "expected one target but got {d}. Put extra arguments after '--'.", .{options.targets.len});
    const job: Job = .{ .options = options, .dir = try targetDir(ctx, options), .file = try targetFile(ctx, options) };

    if (options.watch) return watch.loop(ctx, job.dir, job);
    const plan = try job.plan(ctx);
    // The compilers do not create the output directory themselves.
    if (options.command == .build and !options.dry_run and !options.json) if (options.out) |dir| {
        std.Io.Dir.cwd().createDirPath(ctx.io, dir) catch |err|
            return ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ dir, err });
    };
    // Running one file stays silent so a script behaves as if started directly.
    const status = try execute(ctx, plan, options, job.file == null or options.command == .build);
    if (!status.success()) try suggestProject(ctx, job);
    return status;
}

const Job = struct {
    options: cli.Options,
    dir: []const u8,
    file: ?[]const u8,

    pub fn plan(job: Job, ctx: *Context) Error!Plan {
        const o = job.options;
        const file = job.file orelse {
            if (o.out != null) return ctx.fail(Exit.usage, "--out only applies to single files; projects choose their own output directory", .{});
            if (o.entry != null) return ctx.fail(Exit.usage, "--entry only applies to Erlang files", .{});
            const choice = try eco.choose(ctx, job.dir, .{
                .action = std.meta.stringToEnum(eco.Action, @tagName(o.command)).?,
                .dir = job.dir,
                .args = o.args,
                .release = o.release,
                .target = try targets.fromOption(ctx, o.platform),
                .bin = o.bin,
                .check = o.check,
            }, o.as);
            return choice.plan;
        };
        if (o.bin != null or o.as != null) return ctx.fail(Exit.usage, "--bin and --as only apply to projects", .{});
        ctx.managed = try toolchain.forDir(ctx, job.dir, try eco.locate(ctx, job.dir));
        const request: languages.Request = .{ .file = file, .out = o.out, .args = o.args, .entry = o.entry, .release = o.release, .target = try targets.fromOption(ctx, o.platform) };
        return switch (o.command) {
            .build => languages.build(ctx, request),
            .run => languages.run(ctx, request),
            else => ctx.fail(Exit.usage, "'grynz {t}' works on projects, not single files", .{o.command}),
        };
    }
};

fn targetFile(ctx: *Context, options: cli.Options) Error!?[]const u8 {
    const target = options.target() orelse return null;
    return if (ctx.isDir(try ctx.absolute(target))) null else target;
}

fn targetDir(ctx: *Context, options: cli.Options) Error![]const u8 {
    const target = options.target() orelse return ctx.cwd;
    const path = try ctx.absolute(target);
    if (!ctx.isDir(path)) return std.fs.path.dirname(path) orelse ctx.cwd;
    // Naming a directory must not silently act on a project above it.
    if ((try eco.detect(ctx, path)).len == 0) return ctx.fail(Exit.usage, "there is no project in {s}", .{target});
    return path;
}

/// A file that fails on its own often just belongs to a project.
fn suggestProject(ctx: *Context, job: Job) Error!void {
    if (job.file == null or job.options.quiet) return;
    // A program that ran and failed needs no advice.
    if (job.options.command != .build) return;
    const found = try eco.locate(ctx, job.dir);
    if (found.len == 0) return;
    ctx.note("{s} is part of a {s} project. To build all of it:  grynz build", .{ job.file.?, found[0].ecosystem.name });
}

fn everything(ctx: *Context, options: cli.Options) Error!Status {
    if (options.bin != null or options.as != null or options.out != null)
        return ctx.fail(Exit.usage, "--bin, --as and --out cannot be combined with --all", .{});
    const w = try workspace.discover(ctx);
    noteCallers(ctx, w);
    var affected: ?[]const bool = null;
    if (options.changed or options.since != null) {
        const found = try changes.affected(ctx, w, options.since);
        affected = found.marks;
        ctx.note("{d} of {d} projects are affected by changes since {s}", .{ std.mem.count(bool, found.marks, &.{true}), w.nodes.len, found.base });
    }
    const run: workspace.RunOptions = .{
        .action = std.meta.stringToEnum(eco.Action, @tagName(options.command)).?,
        .release = options.release,
        .target = try targets.fromOption(ctx, options.platform),
        .args = options.args,
        .only = options.targets,
        .affected = affected,
        .check = options.check,
        .keep_going = options.keep_going,
        .use_cache = !options.no_cache,
        .jobs = try jobCount(ctx, options),
    };
    const tasks = try workspace.schedule(ctx, w, run);
    // Nothing changed is a success, and scripts want JSON either way.
    if (tasks.len == 0 and affected != null) {
        write(ctx, "{s}\n", .{if (options.json) "[]" else "nothing to do"});
        return .ok;
    }
    if (tasks.len == 0) return ctx.fail(Exit.usage, "no project here can '{t}'", .{options.command});
    if (options.json) {
        writeTasks(ctx, w, tasks) catch return error.OutOfMemory;
        return .ok;
    }
    if (options.dry_run) {
        for (tasks) |task| {
            write(ctx, "{s}\n", .{ctx.style(.bold, w.nodes[task.node].id)});
            for (try plans.describe(ctx, task.plan)) |line| write(ctx, "  {s}\n", .{line});
        }
        return .ok;
    }
    for (tasks) |task| try process.check(ctx, task.plan);
    return workspace.runAll(ctx, w, tasks, run);
}

fn create(ctx: *Context, options: cli.Options) Error!Status {
    if (options.targets.len == 0) {
        write(ctx, "Usage: grynz new <language> <name>\n\n{s}", .{try scaffold.list(ctx)});
        return .ok;
    }
    const kind = scaffold.find(options.targets[0]) orelse
        return ctx.fail(Exit.usage, "GRYNZ cannot start a '{s}' project. It knows:\n{s}", .{ options.targets[0], try scaffold.list(ctx) });
    if (options.targets.len != 2) return ctx.fail(Exit.usage, "give the project one name, as in  grynz new {s} hello", .{options.targets[0]});
    const path = options.targets[1];
    const plan = try scaffold.plan(ctx, kind, path, options.args);
    const status = try execute(ctx, plan, options, true);
    if (!status.success() or options.dry_run or options.quiet) return status;
    const dir = try ctx.absolute(path);
    const quote: []const u8 = if (std.mem.indexOfScalar(u8, path, ' ') != null) "\"" else "";
    const enter = if (std.mem.eql(u8, dir, ctx.cwd)) "" else try ctx.print("cd {s}{s}{s}  and  ", .{ quote, path, quote });
    write(ctx, "{s}  Next:  {s}grynz {s}\n", .{ ctx.style(.green, try ctx.print("Created {s}.", .{std.fs.path.basename(dir)})), enter, kind.next });
    return .ok;
}

fn prepare(ctx: *Context, options: cli.Options) Error!Status {
    return setup.run(ctx, try workspace.discover(ctx), .{
        .action = .deps,
        .only = options.targets,
        .keep_going = options.keep_going,
        .jobs = try jobCount(ctx, options),
    }, options.dry_run);
}

fn jobCount(ctx: *Context, options: cli.Options) Error!?usize {
    const text = options.jobs orelse return null;
    const n = std.fmt.parseInt(usize, text, 10) catch 0;
    if (n == 0) return ctx.fail(Exit.usage, "--jobs needs a number of at least 1, not '{s}'", .{text});
    return n;
}

fn writeTasks(ctx: *Context, w: workspace.Workspace, tasks: []const workspace.Task) !void {
    var js: std.json.Stringify = .{ .writer = ctx.out, .options = .{ .whitespace = .indent_2 } };
    try js.beginArray();
    for (tasks) |task| {
        try js.beginObject();
        try js.objectField("project");
        try js.write(w.nodes[task.node].id);
        try js.objectField("after");
        try js.beginArray();
        for (task.deps) |d| try js.write(w.nodes[tasks[d].node].id);
        try js.endArray();
        try js.objectField("plan");
        try plans.writeJson(ctx, &js, task.plan);
        try js.endObject();
    }
    try js.endArray();
    try ctx.out.writeAll("\n");
}

/// Prints or runs a plan, depending on --dry-run and --json.
fn execute(ctx: *Context, plan: Plan, options: cli.Options, announce: bool) Error!Status {
    if (options.json) {
        var js: std.json.Stringify = .{ .writer = ctx.out, .options = .{ .whitespace = .indent_2 } };
        plans.writeJson(ctx, &js, plan) catch return error.OutOfMemory;
        write(ctx, "\n", .{});
        return .ok;
    }
    if (options.dry_run) {
        if (plan.reason.len > 0) write(ctx, "{s}\n", .{ctx.style(.dim, try ctx.print("# {s}", .{plan.reason}))});
        for (plan.files) |file| if (!file.internal) write(ctx, "create {s}\n", .{file.path});
        for (plan.steps) |step| {
            if (options.command == .new) if (step.cwd) |dir| if (!std.mem.eql(u8, dir, ctx.cwd)) write(ctx, "# in {s}\n", .{dir});
            write(ctx, "{s}\n", .{try plans.display(ctx.arena, step)});
            if (!step.tool.found) write(ctx, "{s}\n", .{ctx.style(.yellow, try ctx.print("# not installed: {s}", .{step.tool.spec.name}))});
        }
        for (plan.remove) |path| write(ctx, "delete {s}\n", .{path});
        return .ok;
    }
    try process.check(ctx, plan);
    if (plan.steps.len == 0 and plan.remove.len == 0 and plan.files.len == 0) {
        write(ctx, "already clean\n", .{});
        return .ok;
    }
    if (announce and !options.quiet) for ((try plans.describe(ctx, plan))[0..plan.steps.len]) |line| {
        ctx.err.print("{s}\n", .{ctx.style(.dim, try ctx.print("$ {s}", .{line}))}) catch {};
    };
    return process.run(ctx, plan);
}

const verbs = [_]eco.Action{ .build, .run, .@"test", .deps };
/// Shown only where they mean something.
const extras = [_]eco.Action{ .lint, .fix, .fmt, .clean };

fn writeVerb(ctx: *Context, verb: []const u8, plan: Plan, suffix: []const u8) !void {
    const lines = try plans.describe(ctx, plan);
    for (lines, 0..) |line, i| {
        write(ctx, "  {s}{s}", .{ ctx.style(.bold, try ctx.print("{s: <7}", .{if (i == 0) verb else ""})), line });
        if (i + 1 == lines.len) write(ctx, "{s}", .{ctx.style(.dim, suffix)});
        if (i < plan.steps.len and !plan.steps[i].tool.found) write(ctx, "  {s}", .{ctx.style(.yellow, "(not installed)")});
        write(ctx, "\n", .{});
    }
}

/// Bare `grynz`: what is this, and what would each command do?
fn info(ctx: *Context, options: cli.Options) Error!Status {
    const found = try eco.locate(ctx, ctx.cwd);
    var js: std.json.Stringify = .{ .writer = ctx.out, .options = .{ .whitespace = .indent_2 } };
    if (options.json) {
        writeInfo(ctx, &js, found) catch return error.OutOfMemory;
        return .ok;
    }
    if (found.len == 0) {
        // Only look below a directory known to be a repository; scanning a
        // home directory would take minutes.
        const known = ctx.config.root != null or try ctx.existsIn(try workspace.rootDir(ctx), ".git");
        const w: workspace.Workspace = if (known) try workspace.discover(ctx) else .{ .root = ctx.cwd, .nodes = &.{} };
        if (w.nodes.len == 0) {
            cli.writeHelp(ctx.out) catch {};
            return .ok;
        }
        write(ctx, "{s}\n\n", .{ctx.style(.dim, w.root)});
        writeNodes(ctx, w);
        write(ctx, "\nWork on all of them with 'grynz build --all', or go into one and run 'grynz'.\n", .{});
        return .ok;
    }
    for (found) |p| write(ctx, "{s} {s}\n{s}\n", .{
        ctx.style(.bold, p.name),
        ctx.style(.dim, try ctx.print("{s} project", .{p.ecosystem.name})),
        ctx.style(.dim, p.dir),
    });
    write(ctx, "\n", .{});
    for (verbs) |action| {
        const verb = @tagName(action);
        if (eco.choose(ctx, ctx.cwd, .{ .action = action, .dir = ctx.cwd }, null)) |choice| {
            try writeVerb(ctx, verb, choice.plan, "");
            continue;
        } else |err| if (err != error.Reported) return err;
        const text = ctx.failure.?.message;
        if (found.len > 1) {
            // Several kinds of project: show what each would do.
            var first = true;
            for (found) |p| {
                const choice = eco.choose(ctx, ctx.cwd, .{ .action = action, .dir = ctx.cwd }, p.ecosystem.id) catch |err| {
                    if (err != error.Reported) return err;
                    continue;
                };
                try writeVerb(ctx, if (first) verb else "", choice.plan, try ctx.print("  (--as {s})", .{p.ecosystem.id}));
                first = false;
            }
            if (!first) continue;
        }
        const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        write(ctx, "  {s}{s}\n", .{ ctx.style(.bold, try ctx.print("{s: <7}", .{verb})), ctx.style(.dim, line) });
    }
    for (extras) |action| {
        const choice = eco.choose(ctx, ctx.cwd, .{ .action = action, .dir = ctx.cwd }, null) catch |err| {
            if (err != error.Reported) return err;
            continue;
        };
        try writeVerb(ctx, @tagName(action), choice.plan, "");
    }
    ctx.failure = null;
    // A Makefile at the top says little about the projects below it.
    if (found[0].ecosystem.fallback != null) {
        const w = try workspace.discover(ctx);
        const others = for (w.nodes) |node| {
            if (workspace.isInside(node.dir, found[0].dir)) break true;
        } else false;
        if (others) {
            write(ctx, "\nProjects in {s}:\n\n", .{w.root});
            writeNodes(ctx, w);
        }
    }
    return .ok;
}

fn writeInfo(ctx: *Context, js: *std.json.Stringify, found: []const eco.Project) !void {
    try js.beginObject();
    try js.objectField("projects");
    try js.beginArray();
    for (found) |p| try js.write(.{ .name = p.name, .ecosystem = p.ecosystem.id, .dir = p.dir });
    try js.endArray();
    try js.objectField("commands");
    try js.beginObject();
    if (found.len > 0) for (verbs ++ extras) |action| {
        try js.objectField(@tagName(action));
        if (eco.choose(ctx, ctx.cwd, .{ .action = action, .dir = ctx.cwd }, null)) |choice| {
            try plans.writeJson(ctx, js, choice.plan);
        } else |err| {
            if (err != error.Reported) return err;
            try js.write(.{ .unavailable = ctx.failure.?.message });
        }
    };
    try js.endObject();
    try js.endObject();
    try ctx.out.writeAll("\n");
}

fn diagnose(ctx: *Context, options: cli.Options) Error!Status {
    const w = if (options.languages) workspace.Workspace{ .root = ctx.cwd, .nodes = &.{} } else try workspace.discover(ctx);
    if (w.nodes.len == 0 and !options.json) {
        try doctor.allLanguages(ctx);
        return .ok;
    }
    return if (try doctor.repository(ctx, w, options.json)) .ok else .{ .code = Exit.failure };
}

fn graph(ctx: *Context, options: cli.Options) Error!Status {
    const w = try workspace.discover(ctx);
    if (options.json) {
        writeGraph(ctx, w) catch return error.OutOfMemory;
        return .ok;
    }
    if (w.nodes.len == 0) return ctx.fail(Exit.usage, "found no projects in {s}", .{w.root});
    writeNodes(ctx, w);
    return .ok;
}

/// Silently skipping a Makefile that does build something would be worse.
fn noteCallers(ctx: *Context, w: workspace.Workspace) void {
    for (w.callers) |id| ctx.note("left out the Makefile or justfile in {s}, which has other projects below it. To include it, add  [project.\"{s}\"]  to grynz.toml", .{ id, id });
}

fn writeNodes(ctx: *Context, w: workspace.Workspace) void {
    for (w.nodes) |node| {
        write(ctx, "{s}", .{ctx.style(.bold, node.id)});
        for (node.projects) |p| write(ctx, " {s}", .{ctx.style(.dim, p.ecosystem.name)});
        write(ctx, "\n", .{});
        for (node.deps) |d| write(ctx, "  needs {s}\n", .{w.nodes[d].id});
    }
    noteCallers(ctx, w);
}

fn writeGraph(ctx: *Context, w: workspace.Workspace) !void {
    var js: std.json.Stringify = .{ .writer = ctx.out, .options = .{ .whitespace = .indent_2 } };
    try js.beginObject();
    try js.objectField("root");
    try js.write(w.root);
    try js.objectField("projects");
    try js.beginArray();
    for (w.nodes) |node| {
        try js.beginObject();
        try js.objectField("path");
        try js.write(node.id);
        try js.objectField("ecosystems");
        try js.beginArray();
        for (node.projects) |p| try js.write(p.ecosystem.id);
        try js.endArray();
        try js.objectField("needs");
        try js.beginArray();
        for (node.deps) |d| try js.write(w.nodes[d].id);
        try js.endArray();
        try js.endObject();
    }
    try js.endArray();
    try js.endObject();
    try ctx.out.writeAll("\n");
}

fn toolchains(ctx: *Context, options: cli.Options) Error!Status {
    const action = options.target() orelse "list";
    const rest = options.targets[@min(1, options.targets.len)..];
    if (std.mem.eql(u8, action, "list")) {
        for (ctx.installed) |entry| {
            write(ctx, "{s}", .{ctx.style(.bold, entry.name)});
            for (entry.versions) |m| {
                const is_default = entry.default != null and std.mem.eql(u8, entry.default.?.version, m.version);
                write(ctx, " {s}", .{if (is_default) ctx.style(.green, try ctx.print("{s}*", .{m.version})) else m.version});
            }
            write(ctx, "\n", .{});
        }
        write(ctx, "{s}\n", .{if (ctx.installed.len == 0) "GRYNZ has not installed any toolchains." else "* is the default; projects that ask for another installed version get that one."});
        write(ctx, "\nAvailable to 'grynz toolchain install <name>[@version]':\n{s}", .{try toolchain.names(ctx)});
        return .ok;
    }
    const installing = std.mem.eql(u8, action, "install");
    if (!installing and !std.mem.eql(u8, action, "remove"))
        return ctx.fail(Exit.usage, "unknown toolchain action '{s}'. Use list, install or remove.", .{action});
    if (rest.len == 0) return ctx.fail(Exit.usage, "{s} what? Available:\n{s}", .{ action, try toolchain.names(ctx) });
    for (rest) |name| if (installing) try toolchain.install(ctx, name) else try toolchain.remove(ctx, name);
    return .ok;
}

fn caches(ctx: *Context, options: cli.Options) Error!Status {
    if (options.target()) |action| {
        if (!std.mem.eql(u8, action, "clear")) return ctx.fail(Exit.usage, "unknown cache action '{s}'. Use 'grynz cache clear'.", .{action});
        try cache.clear(ctx);
        write(ctx, "cache cleared\n", .{});
        return .ok;
    }
    const used = try cache.usage(ctx);
    write(ctx, "{s}\n{d} files, {Bi:.1}\n", .{ try cache.directory(ctx), used.files, used.bytes });
    return .ok;
}

fn printCompletions(ctx: *Context, options: cli.Options) Error!Status {
    const shell = std.meta.stringToEnum(completions.Shell, options.target() orelse "") orelse
        return ctx.fail(Exit.usage, "which shell? bash, zsh, fish or powershell", .{});
    completions.write(ctx.out, shell) catch {};
    return .ok;
}

/// Output errors, such as a closed pipe, are not worth failing over.
fn write(ctx: *Context, comptime format: []const u8, args: anytype) void {
    ctx.out.print(format, args) catch {};
}

test {
    _ = languages;
    _ = eco;
    _ = workspace;
}
