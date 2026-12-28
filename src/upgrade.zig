//! `grynz upgrade`: replaces this program with the newest release.

const std = @import("std");
const builtin = @import("builtin");
const app = @import("app.zig");
const process = @import("process.zig");
const targets = @import("target.zig");
const toml = @import("toml.zig");
const toolchain = @import("toolchain.zig");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;
const Semver = std.SemanticVersion;

const releases = "https://api.github.com/repos/grynz-org/GRYNZ/releases?per_page=30";
const page = "https://github.com/grynz-org/GRYNZ/releases";

const Release = struct { version: []const u8, download: ?toolchain.Download };

pub fn run(ctx: *Context, check_only: bool) Error!void {
    const current = Semver.parse(app.version) catch unreachable;
    const newest = try findNewest(ctx, current) orelse {
        ctx.out.print("there is nothing newer than grynz {s}\n", .{app.version}) catch {};
        return;
    };
    if (check_only) {
        ctx.out.print("grynz {s} is available; this is {s}\n", .{ newest.version, app.version }) catch {};
        return;
    }

    const path = std.process.executablePathAlloc(ctx.io, ctx.arena) catch |err| return ctx.fail(Exit.failure, "cannot tell where grynz is installed: {t}", .{err});
    // A package manager would undo the change, or refuse to update later.
    const real = std.Io.Dir.cwd().realPathFileAlloc(ctx.io, path, ctx.arena) catch path;
    if (manager(real)) |command| return ctx.fail(Exit.usage, "grynz {s} is available. This copy belongs to a package manager, so update it there:  {s}", .{ newest.version, command });
    const download = newest.download orelse
        return ctx.fail(Exit.failure, "grynz {s} is available, but not for this platform. See {s}", .{ newest.version, page });

    // Find out before downloading whether the file can be replaced at all.
    const cwd = std.Io.Dir.cwd();
    const fresh = try ctx.print("{s}.new", .{real});
    if (cwd.createFile(ctx.io, fresh, .{})) |file| file.close(ctx.io) else |err| return ctx.fail(Exit.cannot_execute, "cannot write to {s}: {t}.\n  Run this again with the rights to change it, or download grynz from {s}", .{
        std.fs.path.dirname(real) orelse ".", err, page,
    });
    defer cwd.deleteFile(ctx.io, fresh) catch {};

    const work = try @import("languages.zig").scratchDir(ctx);
    defer cwd.deleteTree(ctx.io, work) catch {};
    const inside = try toolchain.obtain(ctx, "grynz", download, work);
    const program = try ctx.join(&.{ inside, "grynz" ++ @import("languages.zig").exe_suffix });
    std.Io.Dir.copyFile(cwd, program, cwd, fresh, ctx.io, .{ .permissions = .executable_file }) catch |err|
        return ctx.fail(Exit.failure, "cannot copy {s} to {s}: {t}", .{ program, fresh, err });
    // A program that does not start here must not take this one's place.
    const answer = process.capture(ctx, &.{ program, "--version" }, inside) orelse "";
    if (std.mem.indexOf(u8, answer, newest.version) == null)
        return ctx.fail(Exit.failure, "the downloaded grynz {s} does not run on this computer, so nothing was changed", .{newest.version});

    replace(ctx, real, fresh) catch |err| return ctx.fail(Exit.failure, "cannot replace {s}: {t}", .{ real, err });
    ctx.out.print("grynz {s} is now installed, instead of {s}\n", .{ newest.version, app.version }) catch {};
}

/// Windows lets a running program be renamed, but not deleted or overwritten.
fn replace(ctx: *Context, path: []const u8, fresh: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (builtin.os.tag != .windows) return cwd.rename(fresh, cwd, path, ctx.io);
    const old = try ctx.print("{s}.old", .{path});
    // Left behind by the upgrade before this one.
    cwd.deleteFile(ctx.io, old) catch {};
    try move(ctx, path, old);
    move(ctx, fresh, path) catch |err| {
        move(ctx, old, path) catch {};
        return err;
    };
}

/// std's rename also asks to write to the file, which Windows refuses while
/// the program is running.
fn move(ctx: *Context, from: []const u8, to: []const u8) !void {
    const wide_from = try std.unicode.wtf8ToWtf16LeAllocZ(ctx.arena, from);
    const wide_to = try std.unicode.wtf8ToWtf16LeAllocZ(ctx.arena, to);
    if (win.MoveFileExW(wide_from, wide_to, 0) == 0) return error.AccessDenied;
}

const win = struct {
    extern "kernel32" fn MoveFileExW([*:0]const u16, [*:0]const u16, u32) callconv(.winapi) c_int;
};

/// The newest release after `current`. Previews only count for people who
/// already use one.
fn findNewest(ctx: *Context, current: Semver) Error!?Release {
    const list = try toolchain.fetchJson(ctx, try source(ctx));
    if (list != .array) return ctx.fail(Exit.failure, "the list of releases has an unexpected format", .{});
    var best = current;
    var found: ?Release = null;
    for (list.array.items) |release| {
        const draft = toml.get(release, &.{"draft"}) orelse .null;
        if (draft == .bool and draft.bool) continue;
        const tag = toml.string(release, &.{"tag_name"}) orelse continue;
        const text = if (std.mem.startsWith(u8, tag, "v")) tag[1..] else tag;
        const version = Semver.parse(text) catch continue;
        if (version.pre != null and current.pre == null) continue;
        if (version.order(best) != .gt) continue;
        best = version;
        found = .{ .version = text, .download = try downloadFor(ctx, release, text) };
    }
    return found;
}

fn downloadFor(ctx: *Context, release: std.json.Value, version: []const u8) Error!?toolchain.Download {
    const host = targets.Target.host orelse return null;
    const file = try ctx.print("grynz-{s}-{t}-{t}{s}", .{ version, host.arch, host.os, toolchain.archive_ext });
    const assets = toml.get(release, &.{"assets"}) orelse return null;
    if (assets != .array) return null;
    for (assets.array.items) |asset| {
        if (!std.mem.eql(u8, toml.string(asset, &.{"name"}) orelse "", file)) continue;
        return .{
            .version = version,
            .url = toml.string(asset, &.{"browser_download_url"}) orelse return null,
            .checksum = toolchain.digest(asset),
            .kind = if (builtin.os.tag == .windows) .zip else .tar_gz,
        };
    }
    return null;
}

/// GRYNZ_RELEASES names another place with the same format, such as a mirror.
fn source(ctx: *Context) Error![]const u8 {
    const url = ctx.env.get("GRYNZ_RELEASES") orelse return releases;
    if (std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://127.0.0.1:")) return url;
    return ctx.fail(Exit.usage, "GRYNZ_RELEASES must be an https:// address", .{});
}

fn manager(path: []const u8) ?[]const u8 {
    const known = [_][2][]const u8{
        .{ "scoop", "scoop update grynz" },
        .{ "winget", "winget upgrade grynz" },
        .{ "cellar", "brew upgrade grynz" },
        .{ "nix", "nix profile upgrade grynz" },
    };
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| for (known) |k| if (std.ascii.eqlIgnoreCase(part, k[0])) return k[1];
    return null;
}

test manager {
    try std.testing.expectEqualStrings("scoop update grynz", manager("C:\\Users\\a\\scoop\\apps\\grynz\\current\\grynz.exe").?);
    try std.testing.expectEqualStrings("brew upgrade grynz", manager("/opt/homebrew/Cellar/grynz/0.8.0/bin/grynz").?);
    try std.testing.expect(manager("/usr/local/bin/grynz") == null);
}
