//! What git knows about the files here. Changes nothing.

const std = @import("std");
const process = @import("process.zig");
const tools = @import("tools.zig");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;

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
