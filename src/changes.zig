//! Which projects do the current changes affect? Used by --changed and --since,
//! and by `clean` to leave tracked files alone. Asks git, and changes nothing.
//!
//! Missing an affected project is worse than one too many: a file next to other
//! projects, such as a shared lockfile or tsconfig.base.json, affects them all.

const std = @import("std");
const process = @import("process.zig");
const tools = @import("tools.zig");
const workspace = @import("workspace.zig");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;

pub const Affected = struct {
    marks: []const bool,
    /// What the working tree was compared with, for people.
    base: []const u8,
};

pub fn affected(ctx: *Context, w: workspace.Workspace, since: ?[]const u8) Error!Affected {
    const top = try repository(ctx, w.root) orelse
        return ctx.fail(Exit.usage, "{s} is not in a git repository, so there is no telling what changed", .{w.root});
    if (try tools.find(ctx, "git") == null) return ctx.fail(Exit.tool_missing, "git is needed to find out what changed, but it is not installed", .{});

    // Before the first commit everything is new.
    if (since == null and try git(ctx, top, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) == null) {
        const all = try ctx.arena.alloc(bool, w.nodes.len);
        @memset(all, true);
        return .{ .marks = all, .base = "the beginning (no commits yet)" };
    }
    const reference = since orelse try defaultBase(ctx, top);
    if (std.mem.startsWith(u8, reference, "-")) return ctx.fail(Exit.usage, "'{s}' is not a branch or commit", .{reference});
    if (try git(ctx, top, &.{ "rev-parse", "--verify", "--quiet", try ctx.print("{s}^{{commit}}", .{reference}) }) == null)
        return ctx.fail(Exit.usage, "git knows no branch or commit called '{s}'", .{reference});
    // Work that others added to that branch meanwhile is not a change of ours.
    const base = try git(ctx, top, &.{ "merge-base", reference, "HEAD" }) orelse
        return ctx.fail(Exit.failure, "'{s}' and the current commit have no common history here.\n  In CI, check out the full history instead of a shallow copy.", .{reference});
    const commit = std.mem.trim(u8, base, "\r\n ");

    const edited = try git(ctx, top, &.{ "diff", "--name-only", "--no-renames", "--no-ext-diff", "-z", commit, "--" });
    const added = try git(ctx, top, &.{ "ls-files", "--others", "--exclude-standard", "-z" });
    if (edited == null or added == null) return ctx.fail(Exit.failure, "git could not list the changes in {s}", .{top});

    const marks = try ctx.arena.alloc(bool, w.nodes.len);
    @memset(marks, false);
    for ([_][]const u8{ edited.?, added.? }) |list| {
        var paths = std.mem.tokenizeScalar(u8, list, 0);
        while (paths.next()) |path| markPath(w, marks, try std.fs.path.resolve(ctx.arena, &.{ top, path }));
    }
    markDependents(w, marks);
    return .{ .marks = marks, .base = try ctx.print("{s} ({s})", .{ reference, commit[0..@min(8, commit.len)] }) };
}

/// The branch people merge into, as far as it can be told.
fn defaultBase(ctx: *Context, top: []const u8) Error![]const u8 {
    for ([_][]const u8{ "origin/HEAD", "origin/main", "origin/master", "main", "master" }) |name| {
        if (try git(ctx, top, &.{ "rev-parse", "--verify", "--quiet", try ctx.print("{s}^{{commit}}", .{name}) }) != null) return name;
    }
    return "HEAD";
}

fn markPath(w: workspace.Workspace, marks: []bool, path: []const u8) void {
    var closest: ?usize = null;
    for (w.nodes, 0..) |node, i| {
        if (!workspace.isInside(path, node.dir) and !std.mem.eql(u8, path, node.dir)) continue;
        if (closest == null or node.dir.len > w.nodes[closest.?].dir.len) closest = i;
    }
    if (closest) |i| marks[i] = true;
    const directory = std.fs.path.dirname(path) orelse return;
    if (isProse(std.fs.path.basename(path))) return;
    for (w.nodes, marks) |node, *mark| {
        if (workspace.isInside(node.dir, directory)) mark.* = true;
    }
}

/// Files that no build of a neighbouring project reads.
fn isProse(name: []const u8) bool {
    for ([_][]const u8{ ".md", ".markdown", ".rst", ".adoc" }) |ext| if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
    for ([_][]const u8{ "LICENSE", "LICENCE", "COPYING", "NOTICE", ".gitignore", ".gitattributes", "CODEOWNERS" }) |n| if (std.mem.startsWith(u8, name, n)) return true;
    return false;
}

fn markDependents(w: workspace.Workspace, marks: []bool) void {
    var again = true;
    while (again) {
        again = false;
        for (w.nodes, marks) |node, *mark| {
            if (mark.*) continue;
            for ([_][]const usize{ node.deps, node.dropped }) |list| for (list) |j| if (marks[j]) {
                mark.* = true;
                again = true;
            };
        }
    }
}

/// True when git tracks `path` or anything inside it.
pub fn isTracked(ctx: *Context, path: []const u8) Error!bool {
    const parent = std.fs.path.dirname(path) orelse return true;
    const top = try repository(ctx, parent) orelse return false;
    const list = try git(ctx, top, &.{ "ls-files", "-z", "--", try ctx.print(":(top,literal){s}", .{try slashed(ctx, top, path)}) }) orelse
        return ctx.fail(Exit.failure, "could not ask git whether {s} is tracked, so it was not deleted", .{path});
    return list.len > 0;
}

fn slashed(ctx: *Context, top: []const u8, path: []const u8) ![]const u8 {
    return @import("ecosystem.zig").relative(ctx, top, path);
}

/// Whether everything in the repository around `dir` is committed.
pub fn isCommitted(ctx: *Context, dir: []const u8) Error!bool {
    const top = try repository(ctx, dir) orelse return false;
    return (try git(ctx, top, &.{ "status", "--porcelain" }) orelse return false).len == 0;
}

/// The directory at or above `start` that holds .git.
fn repository(ctx: *Context, start: []const u8) !?[]const u8 {
    var dir = start;
    while (true) {
        if (try ctx.existsIn(dir, ".git")) return dir;
        dir = std.fs.path.dirname(dir) orelse return null;
    }
}

/// Null when git is missing or the command fails.
fn git(ctx: *Context, dir: []const u8, args: []const []const u8) Error!?[]const u8 {
    const program = try tools.find(ctx, "git") orelse return null;
    const result = std.process.run(ctx.arena, ctx.io, .{
        .argv = try std.mem.concat(ctx.arena, []const u8, &.{ &.{ program, "-C", dir }, args }),
        .environ_map = try process.environment(ctx, &.{}, &.{.{ .name = "GIT_OPTIONAL_LOCKS", .value = "0" }}),
        .stdout_limit = .limited(64 << 20),
        .stderr_limit = .limited(1 << 20),
    }) catch return null;
    return if (result.term.success()) result.stdout else null;
}

test markPath {
    const sep = std.fs.path.sep_str;
    const root = if (@import("builtin").os.tag == .windows) "C:\\r" else "/r";
    var nodes = [_]workspace.Node{
        .{ .id = "a", .dir = root ++ sep ++ "a", .projects = &.{} },
        .{ .id = "a/in", .dir = root ++ sep ++ "a" ++ sep ++ "in", .projects = &.{} },
        .{ .id = "ab", .dir = root ++ sep ++ "ab", .projects = &.{}, .deps = &.{1} },
    };
    const w: workspace.Workspace = .{ .root = root, .nodes = &nodes };
    const cases = [_]struct { []const u8, [3]bool }{
        .{ "a" ++ sep ++ "src" ++ sep ++ "x", .{ true, false, false } },
        .{ "a" ++ sep ++ "lock.json", .{ true, true, true } },
        .{ "a" ++ sep ++ "README.md", .{ true, false, false } },
        .{ "a" ++ sep ++ "in" ++ sep ++ "x", .{ false, true, true } },
        .{ "shared.json", .{ true, true, true } },
        .{ "README.md", .{ false, false, false } },
        .{ ".github" ++ sep ++ "ci.yml", .{ false, false, false } },
    };
    inline for (cases) |case| {
        var marks: [3]bool = @splat(false);
        markPath(w, &marks, root ++ sep ++ case[0]);
        markDependents(w, &marks);
        errdefer std.debug.print("case: {s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], marks);
    }
}
