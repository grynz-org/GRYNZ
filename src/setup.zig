//! `grynz setup`: gets a freshly cloned repository ready to build. It installs
//! the toolchains the projects ask for, then the projects' own dependencies.

const std = @import("std");
const eco = @import("ecosystem.zig");
const plans = @import("plan.zig");
const process = @import("process.zig");
const toolchain = @import("toolchain.zig");
const tools = @import("tools.zig");
const versions = @import("version.zig");
const workspace = @import("workspace.zig");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;

/// A toolchain to install and the version it has to be.
pub const Want = struct { name: []const u8, requirement: ?[]const u8 = null, source: []const u8 = "" };

pub const Remedy = union(enum) {
    install: Want,
    /// A command or sentence for the user.
    by_hand: []const u8,
};

/// What fixes a tool that is `missing`, or else too old or too new.
pub fn remedy(need: eco.Need, missing: bool) Remedy {
    const spec = need.tool;
    const name = spec.toolchain orelse return .{ .by_hand = tools.hint(spec) };
    if (missing) return .{ .install = if (spec.borrowed) .{ .name = name } else .{ .name = name, .requirement = need.requirement, .source = need.source } };
    if (spec == &tools.npm) return .{ .by_hand = "npm install --global npm" };
    // Changing the toolchain rustup uses everywhere is not GRYNZ's decision.
    if (std.mem.eql(u8, name, "rust")) return .{ .by_hand = "rustup update stable" };
    return .{ .install = .{ .name = name, .requirement = need.requirement, .source = need.source } };
}

const Problem = struct { node: usize, need: eco.Need, missing: bool, version: ?versions.Version };

fn problems(ctx: *Context, w: workspace.Workspace, wanted: []const bool) Error![]const Problem {
    var list: std.ArrayList(Problem) = .empty;
    const before = ctx.managed;
    defer ctx.managed = before;
    for (w.nodes, wanted, 0..) |node, include, i| {
        if (!include) continue;
        ctx.managed = try toolchain.forDir(ctx, node.dir, node.projects);
        for (node.projects) |project| for (try eco.needs(ctx, project)) |need| {
            const tool = try tools.resolve(ctx, need.tool);
            if (!tool.found) {
                try list.append(ctx.arena, .{ .node = i, .need = need, .missing = true, .version = null });
                continue;
            }
            if (need.requirement == null) continue;
            const v = try toolchain.versionOf(ctx, tool) orelse continue;
            if (need.accepts(v) orelse true) continue;
            try list.append(ctx.arena, .{ .node = i, .need = need, .missing = false, .version = v });
        };
    }
    return list.items;
}

/// The installations that solve `list`, most demanding first: a version picked
/// for "^20" usually also serves a project that says ">=18".
fn wants(ctx: *Context, list: []const Problem) ![]const Want {
    var out: std.ArrayList(Want) = .empty;
    next: for (list) |problem| {
        const want = switch (remedy(problem.need, problem.missing)) {
            .install => |want| want,
            .by_hand => continue,
        };
        for (out.items) |*old| {
            if (!std.mem.eql(u8, old.name, want.name)) continue;
            if (want.requirement == null) continue :next;
            if (old.requirement == null) {
                old.* = want;
                continue :next;
            }
            if (std.mem.eql(u8, old.requirement.?, want.requirement.?)) continue :next;
        }
        try out.append(ctx.arena, want);
    }
    std.mem.sort(Want, out.items, {}, struct {
        fn less(_: void, a: Want, b: Want) bool {
            return !isOpen(a) and isOpen(b);
        }
        fn isOpen(want: Want) bool {
            const r = want.requirement orelse return true;
            return std.mem.startsWith(u8, r, ">") and std.mem.indexOfScalar(u8, r, '<') == null;
        }
    }.less);
    return out.items;
}

pub fn run(ctx: *Context, w: workspace.Workspace, options: workspace.RunOptions, dry_run: bool) Error!process.Status {
    if (w.nodes.len == 0) return ctx.fail(Exit.usage, "found no projects in {s}", .{w.root});
    const wanted = try workspace.selection(ctx, w, options.only);
    const before = try problems(ctx, w, wanted);
    for (try wants(ctx, before)) |want| {
        const text = if (want.requirement) |r| try ctx.print("{s} {s} {s}", .{ want.name, r, ctx.style(.dim, try ctx.print("({s})", .{want.source})) }) else want.name;
        if (dry_run) {
            ctx.out.print("install {s}\n", .{text}) catch {};
            continue;
        }
        if (alreadyHas(ctx, want)) continue;
        ctx.note("installing {s}", .{text});
        _ = try toolchain.installMatching(ctx, want.name, want.requirement);
        ctx.out.flush() catch {};
        try toolchain.load(ctx);
    }

    // What is left needs a person.
    var missing = false;
    var told: std.ArrayList([]const u8) = .empty;
    for (if (dry_run) before else try problems(ctx, w, wanted)) |problem| {
        const how = switch (remedy(problem.need, problem.missing)) {
            .install => |want| if (dry_run) continue else try ctx.print("grynz toolchain install {s}", .{want.name}),
            .by_hand => |text| text,
        };
        const line = if (problem.missing)
            try ctx.print("{s} is not installed.  {s}", .{ problem.need.tool.name, how })
        else
            try ctx.print("{s} is {f}, but {s} asks for {s}.  {s}", .{ problem.need.tool.name, problem.version.?, problem.need.source, problem.need.requirement.?, how });
        if (problem.missing) missing = true;
        for (told.items) |old| {
            if (std.mem.eql(u8, old, line)) break;
        } else {
            try told.append(ctx.arena, line);
            ctx.out.print("{s} {s}: {s}\n", .{ ctx.style(.yellow, "by hand"), w.nodes[problem.node].id, line }) catch {};
        }
    }
    const tasks = try workspace.schedule(ctx, w, options);
    if (dry_run) {
        for (tasks) |task| for (task.plan.steps) |step| {
            ctx.out.print("{s}: {s}\n", .{ w.nodes[task.node].id, try plans.display(ctx.arena, step) }) catch {};
        };
        return .ok;
    }
    // One missing tool, say for a mobile app in a corner of the repository, is
    // no reason to leave everything else undone.
    var ready: usize = 0;
    for (tasks) |*task| {
        const complete = for (task.plan.steps) |step| {
            if (!step.tool.found) break false;
        } else true;
        if (complete) ready += 1 else task.state = .skipped;
    }
    const status = if (ready > 0) try workspace.runAll(ctx, w, tasks, options) else process.Status.ok;
    if (missing) return ctx.fail(Exit.tool_missing, "some tools are missing. Install the ones listed above, then run 'grynz setup' again", .{});
    if (status.success()) ctx.out.print("{s}\n", .{ctx.style(.green, "Ready. 'grynz' shows what you can run.")}) catch {};
    return status;
}

/// An earlier installation in this run may have settled a later one.
fn alreadyHas(ctx: *Context, want: Want) bool {
    for (ctx.installed) |entry| {
        if (!std.mem.eql(u8, entry.name, want.name)) continue;
        const requirement = want.requirement orelse return true;
        for (entry.versions) |m| {
            if (versions.satisfies(requirement, versions.parse(m.version).?.version) orelse false) return true;
        }
    }
    return false;
}
