//! Finds every project in a repository, works out which depend on which, and
//! runs an action across all of them in dependency order.

const std = @import("std");
const cache = @import("cache.zig");
const eco = @import("ecosystem.zig");
const plans = @import("plan.zig");
const process = @import("process.zig");
const Context = @import("context.zig").Context;
const Target = @import("target.zig").Target;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;
const Status = process.Status;

pub const Node = struct {
    /// Path relative to the workspace root, "/"-separated.
    id: []const u8,
    dir: []const u8,
    /// Usually one; more when a directory holds several manifests.
    projects: []const eco.Project,
    /// Indexes of the nodes that must finish first.
    deps: []const usize = &.{},
    /// The ones among `deps` that grynz.toml declares.
    declared: []const usize = &.{},
    /// Some dependency is missing from `deps`, here or further down, because it
    /// would close a loop. Such a project cannot be cached safely.
    loose: bool = false,
    /// The dependencies left out that way.
    dropped: []const usize = &.{},
};

pub const Workspace = struct {
    root: []const u8,
    nodes: []Node,
    /// Directories whose Makefile was left out, see `dropCallers`.
    callers: []const []const u8 = &.{},

    pub fn find(w: Workspace, id: []const u8) ?usize {
        const wanted = std.mem.trimEnd(u8, if (std.mem.startsWith(u8, id, "./")) id[2..] else id, "/");
        for (w.nodes, 0..) |node, i| if (std.mem.eql(u8, node.id, wanted)) return i;
        return null;
    }
};

/// The directory of grynz.toml, else the repository root, else `ctx.cwd`.
pub fn rootDir(ctx: *Context) ![]const u8 {
    if (ctx.config.root) |root| return root;
    var dir: []const u8 = ctx.cwd;
    while (true) {
        if (try ctx.existsIn(dir, ".git")) return dir;
        dir = std.fs.path.dirname(dir) orelse return ctx.cwd;
    }
}

/// Dependencies and build output, never projects of their own.
const skipped = [_][]const u8{
    "node_modules", "target",   "vendor", "third_party", "dist", "build", "out", "zig-out",
    "zig-cache",    "zig-pkg",  "venv",   "_build",      "deps", "bin",   "obj", "__pycache__",
    "coverage",     "testdata",
};

pub fn isSkipped(name: []const u8) bool {
    if (name.len > 0 and name[0] == '.') return true;
    for (skipped) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

/// Sample projects that exist to be read by tests or copied by generators.
/// [workspace] include brings one back.
const samples = [_][]const u8{ "fixtures", "__fixtures__", "fixture", "test_data", "test-data", "templates", "template" };

fn isSample(name: []const u8) bool {
    for (samples) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

pub fn discover(ctx: *Context) Error!Workspace {
    const root = try rootDir(ctx);
    var nodes: std.ArrayList(Node) = .empty;
    try walk(ctx, root, root, &nodes, &.{}, 0);
    for (try ctx.config.list(ctx.arena, &.{ "workspace", "include" })) |path| {
        const dir = try std.fs.path.resolve(ctx.arena, &.{ root, path });
        if (!ctx.isDir(dir)) return ctx.fail(Exit.usage, "grynz.toml: [workspace] include: no directory {s}", .{dir});
        try walk(ctx, root, dir, &nodes, &.{}, 0);
    }
    const callers = try dropCallers(ctx, &nodes);
    const w: Workspace = .{ .root = root, .nodes = nodes.items, .callers = callers };
    try connect(ctx, w);
    return w;
}

/// A Makefile above other projects usually just calls them, so running both
/// would do everything twice, at the same time. One inside another project is
/// usually a helper, such as for regenerating test data, that nobody wants to
/// run along. One that grynz.toml mentions stays. Makefiles below a Makefile
/// are left to that one.
fn dropCallers(ctx: *Context, nodes: *std.ArrayList(Node)) Error![]const []const u8 {
    var callers: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < nodes.items.len) {
        const node = nodes.items[i];
        if (!isFallback(node) or mentioned(ctx, node.id)) {
            i += 1;
            continue;
        }
        var calls = false;
        var helps = false;
        for (nodes.items) |other| if (!isFallback(other)) {
            calls = calls or isInside(other.dir, node.dir);
            helps = helps or isInside(node.dir, other.dir);
        };
        if (!calls and !helps) {
            i += 1;
            continue;
        }
        if (!helps) try callers.append(ctx.arena, node.id);
        _ = nodes.orderedRemove(i);
    }
    i = 0;
    while (i < nodes.items.len) {
        const node = nodes.items[i];
        const called = isFallback(node) and !mentioned(ctx, node.id) and for (nodes.items) |other| {
            if (isFallback(other) and isInside(node.dir, other.dir)) break true;
        } else false;
        if (called) _ = nodes.orderedRemove(i) else i += 1;
    }
    return callers.items;
}

fn isFallback(node: Node) bool {
    return node.projects[0].ecosystem.fallback != null;
}

fn mentioned(ctx: *Context, id: []const u8) bool {
    return @import("toml.zig").get(ctx.config.raw, &.{ "project", id }) != null;
}

fn walk(ctx: *Context, root: []const u8, dir: []const u8, nodes: *std.ArrayList(Node), owners: []const *const eco.Ecosystem, depth: usize) Error!void {
    if (depth > 12) return;
    const id = try eco.relative(ctx, root, dir);
    for (nodes.items) |node| if (std.mem.eql(u8, node.id, id)) return;

    var mine: std.ArrayList(eco.Project) = .empty;
    var below: std.ArrayList(*const eco.Ecosystem) = .empty;
    try below.appendSlice(ctx.arena, owners);
    const inside = try eco.contents(ctx, dir);
    for (try eco.detectAmong(ctx, dir, inside.files)) |project| {
        const owned = for (owners) |o| {
            if (o == project.ecosystem) break true;
        } else false;
        if (owned) continue;
        if (project.ecosystem.fallback) |worthwhile| if (!mentioned(ctx, id) and !try worthwhile(ctx, dir)) continue;
        try mine.append(ctx.arena, project);
        if (project.ecosystem.ownsNested) |owns| if (try owns(ctx, dir)) try below.append(ctx.arena, project.ecosystem);
    }
    if (mine.items.len > 0) try nodes.append(ctx.arena, .{ .id = id, .dir = dir, .projects = mine.items });

    const ignored = try ctx.config.list(ctx.arena, &.{ "workspace", "ignore" });
    next: for (inside.dirs) |name| {
        if (isSkipped(name) or isSample(name)) continue;
        const child = try ctx.join(&.{ dir, name });
        const child_id = try eco.relative(ctx, root, child);
        for (ignored) |path| if (std.mem.eql(u8, std.mem.trimEnd(u8, path, "/"), child_id)) continue :next;
        // A nested repository, such as a submodule, manages itself.
        if (try ctx.existsIn(child, ".git")) continue;
        try walk(ctx, root, child, nodes, below.items, depth + 1);
    }
}

fn connect(ctx: *Context, w: Workspace) Error!void {
    for (w.nodes, 0..) |*node, i| {
        var deps: std.ArrayList(usize) = .empty;
        var declared: std.ArrayList(usize) = .empty;
        for (node.projects) |project| {
            const collect = project.ecosystem.links orelse continue;
            var links: eco.Links = .{ .ctx = ctx, .dir = node.dir };
            collect(&links) catch |err| {
                if (err != error.Reported) return err;
                // One unreadable manifest must not hide the other projects.
                ctx.note("ignoring the dependencies of {s}: {s}", .{ node.id, ctx.failure.?.message });
                ctx.failure = null;
                continue;
            };
            for (links.paths.items) |path| if (containing(w, path)) |j| try add(ctx, &deps, i, j);
            for (links.names.items) |name| for (w.nodes, 0..) |other, j| for (other.projects) |p| {
                if (p.ecosystem == project.ecosystem and std.mem.eql(u8, p.name, name)) try add(ctx, &deps, i, j);
            };
        }
        for (try eco.projectSetting(ctx, node.dir, "depends") orelse &.{}) |id| {
            const j = w.find(id) orelse return ctx.fail(Exit.usage, "grynz.toml: [project.\"{s}\"] depends on '{s}', which is not a project here.\n  See 'grynz graph' for the names.", .{ node.id, id });
            try add(ctx, &deps, i, j);
            try add(ctx, &declared, i, j);
        }
        node.deps = deps.items;
        node.declared = declared.items;
    }
    if (ctx.config.raw == .object) if (ctx.config.raw.object.get("project")) |table| for (table.object.keys()) |id| {
        if (w.find(id) == null) return ctx.fail(Exit.usage, "grynz.toml configures [project.\"{s}\"], but there is no project in that directory", .{id});
    };
    try breakLoops(ctx, w);
}

/// The node at `path`, or the closest one above it that builds it.
fn containing(w: Workspace, path: []const u8) ?usize {
    var best: ?usize = null;
    for (w.nodes, 0..) |node, i| {
        const inside = std.mem.eql(u8, path, node.dir) or
            (std.mem.startsWith(u8, path, node.dir) and path.len > node.dir.len and std.fs.path.isSep(path[node.dir.len]));
        if (!inside) continue;
        if (best == null or node.dir.len > w.nodes[best.?].dir.len) best = i;
    }
    return best;
}

fn add(ctx: *Context, deps: *std.ArrayList(usize), from: usize, to: usize) !void {
    if (from == to or std.mem.indexOfScalar(usize, deps.items, to) != null) return;
    try deps.append(ctx.arena, to);
}

/// Go modules and npm packages may depend on each other in a loop, because
/// their tools do not need one built before the other. Such a loop is opened by
/// dropping its last edge. A loop that grynz.toml takes part in is a mistake.
fn breakLoops(ctx: *Context, w: Workspace) Error!void {
    const state = try ctx.arena.alloc(State, w.nodes.len);
    @memset(state, .new);
    var path: std.ArrayList(usize) = .empty;
    for (0..w.nodes.len) |i| try visit(ctx, w, state, &path, i);
    var changed = true;
    while (changed) {
        changed = false;
        for (w.nodes) |*node| {
            if (node.loose) continue;
            node.loose = for (node.deps) |j| {
                if (w.nodes[j].loose) break true;
            } else false;
            changed = changed or node.loose;
        }
    }
}

const State = enum { new, active, done };

fn visit(ctx: *Context, w: Workspace, state: []State, path: *std.ArrayList(usize), i: usize) Error!void {
    state[i] = .active;
    try path.append(ctx.arena, i);
    var kept: std.ArrayList(usize) = .empty;
    var dropped: std.ArrayList(usize) = .empty;
    for (w.nodes[i].deps) |j| {
        if (state[j] == .active) {
            try rejectDeclared(ctx, w, path.items[std.mem.indexOfScalar(usize, path.items, j).?..]);
            w.nodes[i].loose = true;
            try dropped.append(ctx.arena, j);
            continue;
        }
        if (state[j] == .new) try visit(ctx, w, state, path, j);
        try kept.append(ctx.arena, j);
    }
    w.nodes[i].deps = kept.items;
    w.nodes[i].dropped = dropped.items;
    _ = path.pop();
    state[i] = .done;
}

fn rejectDeclared(ctx: *Context, w: Workspace, loop: []const usize) Error!void {
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    var declared = false;
    for (loop, 0..) |i, k| {
        const next = loop[(k + 1) % loop.len];
        if (std.mem.indexOfScalar(usize, w.nodes[i].declared, next) != null) declared = true;
        out.writer.print("{s} -> ", .{w.nodes[i].id}) catch return error.OutOfMemory;
    }
    if (declared) return ctx.fail(Exit.failure, "these projects depend on each other: {s}{s}.\n  Remove one of the 'depends' entries in grynz.toml.", .{ out.written(), w.nodes[loop[0]].id });
}

pub const RunOptions = struct {
    action: eco.Action,
    release: bool = false,
    target: ?Target = null,
    args: []const []const u8 = &.{},
    /// Project paths to limit the run to.
    only: []const []const u8 = &.{},
    /// Limits the run to projects marked here, see changes.zig.
    affected: ?[]const bool = null,
    check: bool = false,
    jobs: ?usize = null,
    keep_going: bool = false,
    use_cache: bool = true,
};

pub const Task = struct {
    node: usize,
    plan: plans.Plan,
    /// Indexes into the task list.
    deps: []const usize = &.{},
    state: enum { waiting, running, ok, cached, failed, skipped } = .waiting,
    status: Status = .ok,
    key: ?cache.Key = null,
};

/// Marks the projects to handle: the ones asked for, plus the ones that have to
/// be done first.
pub fn selection(ctx: *Context, w: Workspace, options: RunOptions) Error![]const bool {
    const wanted = try ctx.arena.alloc(bool, w.nodes.len);
    @memset(wanted, options.only.len == 0);
    for (options.only) |name| {
        const id = try eco.relative(ctx, w.root, try ctx.absolute(name));
        const i = w.find(id) orelse w.find(name) orelse return ctx.fail(Exit.usage, "'{s}' is not a project in this repository. See 'grynz graph'.", .{name});
        wanted[i] = true;
    }
    if (options.affected) |affected| for (wanted, affected) |*a, b| {
        a.* = a.* and b;
    };
    // Testing what changed does not mean testing everything below it again.
    if (options.action.ordered() and (options.affected == null or options.action != .@"test")) {
        const asked = try ctx.arena.dupe(bool, wanted);
        for (asked, 0..) |yes, i| if (yes) for (w.nodes[i].deps) |j| mark(w, wanted, j);
    }
    // One install at a workspace root serves its members, and two at the same
    // time would get in each other's way.
    if (options.action == .deps) for (0..w.nodes.len) |i| if (wanted[i]) {
        if (try coveredBy(ctx, w, i, .deps, null)) |j| wanted[j] = true;
    };
    return wanted;
}

/// Plans every task before anything starts, in an order where dependencies come
/// first. Projects that cannot do the action are left out.
pub fn schedule(ctx: *Context, w: Workspace, options: RunOptions) Error![]Task {
    const wanted = try selection(ctx, w, options);

    var order: std.ArrayList(usize) = .empty;
    const seen = try ctx.arena.alloc(bool, w.nodes.len);
    @memset(seen, false);
    for (0..w.nodes.len) |i| if (wanted[i]) try visitInOrder(ctx, w, seen, &order, i);

    const task_of = try ctx.arena.alloc(?usize, w.nodes.len);
    @memset(task_of, null);
    var tasks: std.ArrayList(Task) = .empty;
    for (order.items) |i| {
        const node = w.nodes[i];
        // Visiting in order also passes through unwanted dependencies.
        if (!wanted[i]) continue;
        if (try coveredBy(ctx, w, i, options.action, wanted) != null) continue;
        const choice = eco.choose(ctx, node.dir, .{
            .action = options.action,
            .dir = node.dir,
            .args = options.args,
            .release = options.release and releases(node),
            .target = if (compiles(node)) options.target else null,
            .everything = true,
            .check = options.check,
        }, null) catch |err| {
            if (err == error.Reported and ctx.failure.?.inapplicable) {
                ctx.failure = null;
                continue;
            }
            return err;
        };
        task_of[i] = tasks.items.len;
        try tasks.append(ctx.arena, .{ .node = i, .plan = choice.plan });
    }
    // A project left out still passes its own dependencies on.
    if (options.action.waits()) for (tasks.items) |*task| {
        var deps: std.ArrayList(usize) = .empty;
        @memset(seen, false);
        try collectDeps(ctx, w, task_of, seen, &deps, task.node);
        task.deps = deps.items;
    };
    return tasks.items;
}

fn releases(node: Node) bool {
    for (node.projects) |p| if (p.ecosystem.release) return true;
    return false;
}

/// Projects that run anywhere are simply built as always.
fn compiles(node: Node) bool {
    for (node.projects) |p| if (p.ecosystem.targets) return true;
    return false;
}

fn mark(w: Workspace, wanted: []bool, i: usize) void {
    if (wanted[i]) return;
    wanted[i] = true;
    for (w.nodes[i].deps) |j| mark(w, wanted, j);
}

fn visitInOrder(ctx: *Context, w: Workspace, seen: []bool, order: *std.ArrayList(usize), i: usize) !void {
    if (seen[i]) return;
    seen[i] = true;
    for (w.nodes[i].deps) |j| try visitInOrder(ctx, w, seen, order, j);
    try order.append(ctx.arena, i);
}

fn collectDeps(ctx: *Context, w: Workspace, task_of: []const ?usize, seen: []bool, out: *std.ArrayList(usize), i: usize) !void {
    for (w.nodes[i].deps) |j| {
        if (seen[j]) continue;
        seen[j] = true;
        if (task_of[j]) |t| try out.append(ctx.arena, t) else try collectDeps(ctx, w, task_of, seen, out, j);
    }
}

/// A project above whose own command already includes project `i`. With
/// `wanted`, only projects marked there count.
fn coveredBy(ctx: *Context, w: Workspace, i: usize, action: eco.Action, wanted: ?[]const bool) Error!?usize {
    const node = w.nodes[i];
    for (w.nodes, 0..) |other, j| {
        if (i == j or !isInside(node.dir, other.dir)) continue;
        if (wanted) |marks| if (!marks[j]) continue;
        for (other.projects) |p| {
            const covers = p.ecosystem.covers orelse continue;
            if (node.projects.len == 1 and node.projects[0].ecosystem == p.ecosystem and try covers(ctx, other.dir, action)) return j;
        }
    }
    return null;
}

pub fn isInside(path: []const u8, dir: []const u8) bool {
    return path.len > dir.len and std.mem.startsWith(u8, path, dir) and std.fs.path.isSep(path[dir.len]);
}

const Runner = struct {
    ctx: *Context,
    w: Workspace,
    tasks: []Task,
    options: RunOptions,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    failed: bool = false,
    finished: usize = 0,

    fn next(r: *Runner) ?usize {
        for (r.tasks, 0..) |*task, i| {
            if (task.state != .waiting) continue;
            var ready = true;
            for (task.deps) |d| switch (r.tasks[d].state) {
                .ok, .cached => {},
                .failed, .skipped => if (r.options.action.ordered()) {
                    r.skip(task);
                    ready = false;
                    break;
                },
                .waiting, .running => ready = false,
            };
            if (task.state != .waiting) continue;
            // Findings of a linter are worth seeing for every project.
            const patient = r.options.keep_going or r.options.action == .lint or r.options.action == .fix or r.options.action == .fmt;
            const stopping = (r.failed and !patient) or process.interrupts.requested.load(.monotonic);
            if (stopping) {
                r.skip(task);
                continue;
            }
            if (ready) return i;
        }
        return null;
    }

    fn skip(r: *Runner, task: *Task) void {
        task.state = .skipped;
        r.finished += 1;
        r.changed.broadcast(r.ctx.io);
    }

    fn worker(r: *Runner) void {
        const io = r.ctx.io;
        // Workers must not share the writers or the failure slot.
        var ctx = r.ctx.*;
        var nothing: std.Io.Writer.Discarding = .init(&.{});
        ctx.out = &nothing.writer;
        ctx.err = &nothing.writer;
        while (true) {
            r.mutex.lockUncancelable(io);
            const i = while (true) {
                if (r.next()) |found| break found;
                if (r.finished == r.tasks.len) {
                    r.mutex.unlock(io);
                    return;
                }
                r.changed.waitUncancelable(io, &r.mutex);
            };
            r.tasks[i].state = .running;
            r.mutex.unlock(io);

            const outcome = perform(r, &ctx, &r.tasks[i]);

            r.mutex.lockUncancelable(io);
            r.tasks[i].state = outcome.state;
            r.tasks[i].status = outcome.status;
            if (outcome.state == .failed) r.failed = true;
            r.finished += 1;
            r.report(r.tasks[i], outcome);
            r.changed.broadcast(io);
            r.mutex.unlock(io);
        }
    }

    const Outcome = struct {
        state: @FieldType(Task, "state"),
        status: Status = .ok,
        output: []const u8 = "",
        note: ?[]const u8 = null,
        millis: i64 = 0,
    };

    fn perform(r: *Runner, ctx: *Context, task: *Task) Outcome {
        const start = std.Io.Timestamp.now(ctx.io, .awake);
        var outcome = attempt(r, ctx, task) catch |err| Outcome{
            .state = .failed,
            .status = .{ .code = if (ctx.failure) |f| f.code else 1 },
            .output = if (ctx.failure) |f| f.message else @errorName(err),
        };
        outcome.millis = start.untilNow(ctx.io, .awake).toMilliseconds();
        return outcome;
    }

    fn attempt(r: *Runner, ctx: *Context, task: *Task) Error!Outcome {
        const node = r.w.nodes[task.node];
        if (task.plan.managed) |list| ctx.managed = list;
        const entry = if (r.options.use_cache) try cache.prepare(ctx, r.w, node, r.options.action, task.plan, try r.depKeys(ctx, task)) else null;
        if (entry) |e| {
            task.key = e.key;
            if (e.enabled) if (try cache.restore(ctx, e)) |log| return .{ .state = .cached, .output = log };
        }

        // Both streams go to one file, which keeps their order.
        const dir = try ctx.join(&.{ ctx.home, "run" });
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(ctx.io, dir) catch |err| return ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ dir, err });
        const log_path = try ctx.print("{s}.log", .{try @import("languages.zig").scratchDir(ctx)});
        const log = try process.createLog(ctx, log_path);
        defer cwd.deleteFile(ctx.io, log_path) catch {};
        const status = status: {
            defer log.close(ctx.io);
            break :status try process.runLogged(ctx, task.plan, log);
        };
        const output = try ctx.read(log_path) orelse "";
        var outcome: Outcome = .{ .state = if (status.success()) .ok else .failed, .status = status, .output = output };
        if (entry) |e| if (e.enabled and status.success()) {
            outcome.note = try cache.store(ctx, r.w, node, e, output);
        };
        if (entry != null and node.loose and try cache.configured(ctx, node.dir, r.options.action))
            outcome.note = "not cached: this project is part of a dependency loop";
        return outcome;
    }

    fn depKeys(r: *Runner, ctx: *Context, task: *Task) ![]const cache.Key {
        var keys: std.ArrayList(cache.Key) = .empty;
        for (task.deps) |d| if (r.tasks[d].key) |key| try keys.append(ctx.arena, key);
        return keys.items;
    }

    fn report(r: *Runner, task: Task, outcome: Outcome) void {
        const ctx = r.ctx;
        const id = r.w.nodes[task.node].id;
        const mark_text = switch (outcome.state) {
            .ok => ctx.style(.green, "ok"),
            .cached => ctx.style(.cyan, "cached"),
            else => ctx.style(.red, "failed"),
        };
        ctx.out.print("{s} {s} {s}\n", .{ mark_text, ctx.style(.bold, id), ctx.style(.dim, duration(ctx, outcome.millis)) }) catch {};
        // A cached success has been seen before; do not repeat its output.
        if (outcome.state != .cached and outcome.output.len > 0) {
            var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, outcome.output, "\r\n"), '\n');
            while (lines.next()) |line| ctx.out.print("  {s}\n", .{std.mem.trimEnd(u8, line, "\r")}) catch {};
        }
        if (outcome.note) |text| ctx.out.print("  {s}\n", .{ctx.style(.yellow, text)}) catch {};
        ctx.out.flush() catch {};
    }
};

pub fn duration(ctx: *Context, millis: i64) []const u8 {
    const seconds = @as(f64, @floatFromInt(millis)) / 1000;
    return (if (millis < 1000) ctx.print("{d}ms", .{millis}) else ctx.print("{d:.1}s", .{seconds})) catch "";
}

pub fn runAll(ctx: *Context, w: Workspace, tasks: []Task, options: RunOptions) Error!Status {
    const start = std.Io.Timestamp.now(ctx.io, .awake);
    var runner: Runner = .{ .ctx = ctx, .w = w, .tasks = tasks, .options = options };
    // The caller may have ruled some out already.
    for (tasks) |task| if (task.state == .skipped) {
        runner.finished += 1;
    };
    // Most build tools are parallel themselves, so stay well below the CPU count.
    const cpus = std.Thread.getCpuCount() catch 4;
    const jobs = @min(tasks.len, @min(options.jobs orelse @max(2, cpus / 4), 64));
    var group: std.Io.Group = .init;
    var started: usize = 0;
    while (started < jobs) : (started += 1) group.concurrent(ctx.io, Runner.worker, .{&runner}) catch break;
    if (started == 0) runner.worker();
    group.await(ctx.io) catch {};

    var counts = std.enums.EnumArray(@FieldType(Task, "state"), usize).initFill(0);
    var status: Status = .ok;
    for (tasks) |task| {
        counts.getPtr(task.state).* += 1;
        if (task.state == .failed and status.success()) status = task.status;
    }
    if (counts.get(.skipped) > 0) {
        ctx.out.writeAll(ctx.style(.yellow, "skipped")) catch {};
        for (tasks) |task| if (task.state == .skipped) ctx.out.print(" {s}", .{w.nodes[task.node].id}) catch {};
        ctx.out.writeAll("\n") catch {};
    }
    ctx.out.print("\n{t}: {d} ok, {d} cached, {d} failed, {d} skipped in {s}\n", .{
        options.action,      counts.get(.ok),      counts.get(.cached),
        counts.get(.failed), counts.get(.skipped), duration(ctx, start.untilNow(ctx.io, .awake).toMilliseconds()),
    }) catch {};
    // Interrupted before anything failed: still not a success.
    if (status.success() and counts.get(.skipped) > 0) return .{ .code = 130 };
    return status;
}
