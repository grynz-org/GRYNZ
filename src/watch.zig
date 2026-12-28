//! Runs a plan again whenever files change.
//!
//! Changes are found by comparing sizes and modification times on a timer. It
//! works the same on every platform and file system, including network mounts
//! and containers where native notifications are unreliable.

const std = @import("std");
const eco = @import("ecosystem.zig");
const plans = @import("plan.zig");
const process = @import("process.zig");
const workspace = @import("workspace.zig");
const Context = @import("context.zig").Context;
const Error = @import("context.zig").Error;
const Exit = @import("context.zig").Exit;

const Stamp = struct { size: u64, mtime: i96 };
const Snapshot = std.array_hash_map.String(Stamp);

const poll_ms = 250;
const settle_ms = 120;

/// Written by compilers; watching them would trigger endless rebuilds.
const generated = [_][]const u8{
    ".exe",   ".o",     ".obj", ".pdb",  ".ilk", ".lib", ".a",   ".so",  ".dll",
    ".dylib", ".class", ".jar", ".beam", ".pyc", ".log", ".tmp", ".swp", ".swx",
};

/// `replan` is called before every run, since a change may edit a manifest.
pub fn loop(ctx: *Context, dir: []const u8, caller: anytype) Error!process.Status {
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    var previous: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer previous.deinit();

    var contents: Contents = .empty;
    const ignored = try ignoredPaths(ctx);
    var before = try snapshot(ctx, previous.allocator(), dir);
    while (true) {
        ctx.err.print("{s}\n", .{ctx.style(.dim, "--- running ---")}) catch {};
        ctx.err.flush() catch {};
        var running: ?process.Tree = null;
        var step: usize = 0;
        const plan: ?plans.Plan = caller.plan(ctx) catch |err| plan: {
            if (err != error.Reported) return err;
            ctx.err.print("{s} {s}\n", .{ ctx.style(.red, "error:"), ctx.failure.?.message }) catch {};
            break :plan null;
        };
        defer if (plan) |p| cleanup(ctx, p);
        if (plan) |p| {
            try process.check(ctx, p);
            if (p.managed) |list| ctx.managed = list;
            if (p.scratch) |s| std.Io.Dir.cwd().createDirPath(ctx.io, s) catch |err|
                return ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ s, err });
            running = try process.Tree.spawn(ctx, p.steps[0]);
        }
        var active = running != null;
        while (true) {
            if (process.interrupts.requested.load(.monotonic)) {
                if (active) running.?.stop(ctx);
                return .{ .code = 130 };
            }
            if (active) if (running.?.finished(ctx)) |status| {
                step += 1;
                if (status.success() and step < plan.?.steps.len) {
                    running = try process.Tree.spawn(ctx, plan.?.steps[step]);
                } else {
                    active = false;
                    const text = if (status.success()) ctx.style(.green, "ok") else ctx.style(.red, try ctx.print("failed ({d})", .{status.shellCode()}));
                    ctx.err.print("{s} {s}\n", .{ text, ctx.style(.dim, "- watching for changes, Ctrl-C to stop") }) catch {};
                    ctx.err.flush() catch {};
                }
            };
            const started = std.Io.Timestamp.now(ctx.io, .awake);
            _ = scratch.reset(.retain_capacity);
            var now = try snapshot(ctx, scratch.allocator(), dir);
            const cost = started.untilNow(ctx.io, .awake).toMilliseconds();
            if (try difference(ctx, &before, now, &contents, ignored)) |path| {
                // Editors and git write in bursts; wait until things are quiet.
                const changed = try eco.relative(ctx, dir, path);
                var print = fingerprint(now);
                while (true) {
                    pause(ctx, settle_ms);
                    _ = scratch.reset(.retain_capacity);
                    now = try snapshot(ctx, scratch.allocator(), dir);
                    const later = fingerprint(now);
                    if (later == print) break;
                    print = later;
                }
                ctx.err.print("{s}\n", .{ctx.style(.cyan, try ctx.print("changed: {s}", .{changed}))}) catch {};
                if (active) running.?.stop(ctx);
                std.mem.swap(std.heap.ArenaAllocator, &scratch, &previous);
                before = now;
                break;
            }
            // Scanning a large tree must not keep a CPU busy.
            pause(ctx, @max(poll_ms, cost * 5));
        }
    }
}

fn cleanup(ctx: *Context, plan: plans.Plan) void {
    if (plan.scratch) |dir| std.Io.Dir.cwd().deleteTree(ctx.io, dir) catch {};
}

fn pause(ctx: *Context, millis: i64) void {
    std.Io.sleep(ctx.io, .fromMilliseconds(millis), .awake) catch {};
}

/// Content hashes of files that changed at least once.
const Contents = std.array_hash_map.String(u64);

/// [watch] ignore in grynz.toml, as absolute paths.
fn ignoredPaths(ctx: *Context) ![]const []const u8 {
    const root = ctx.config.root orelse return &.{};
    const list = try ctx.config.list(ctx.arena, &.{ "watch", "ignore" });
    const out = try ctx.arena.alloc([]const u8, list.len);
    for (list, out) |item, *o| o.* = try std.fs.path.resolve(ctx.arena, &.{ root, item });
    return out;
}

fn isIgnored(list: []const []const u8, path: []const u8) bool {
    for (list) |item| {
        if (!std.mem.startsWith(u8, path, item)) continue;
        if (path.len == item.len or std.fs.path.isSep(path[item.len])) return true;
    }
    return false;
}

/// The first path that really changed. A file rewritten with the same content,
/// which code generators do on every run, does not count.
fn difference(ctx: *Context, old: *Snapshot, new: Snapshot, contents: *Contents, ignored: []const []const u8) !?[]const u8 {
    for (new.keys(), new.values()) |path, stamp| {
        const was = old.getPtr(path);
        if (was != null and std.meta.eql(was.?.*, stamp)) continue;
        if (isIgnored(ignored, path)) continue;
        const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, std.heap.page_allocator, .limited(64 << 20)) catch null;
        defer if (text) |t| std.heap.page_allocator.free(t);
        // Unreadable or huge: go by the time stamp alone.
        const hash = if (text) |t| std.hash.Wyhash.hash(0, t) else @as(u64, @truncate(@as(u96, @bitCast(stamp.mtime))));
        const entry = try contents.getOrPut(ctx.arena, path);
        if (entry.found_existing and entry.value_ptr.* == hash and was != null) {
            was.?.* = stamp;
            continue;
        }
        if (!entry.found_existing) entry.key_ptr.* = try ctx.arena.dupe(u8, path);
        entry.value_ptr.* = hash;
        return path;
    }
    for (old.keys()) |path| if (!new.contains(path) and !isIgnored(ignored, path)) return path;
    return null;
}

fn fingerprint(files: Snapshot) u64 {
    var sum: u64 = files.count();
    for (files.keys(), files.values()) |path, stamp| {
        var h: std.hash.Wyhash = .init(stamp.size);
        h.update(path);
        h.update(std.mem.asBytes(&@as(i128, stamp.mtime)));
        sum +%= h.final();
    }
    return sum;
}

fn snapshot(ctx: *Context, arena: std.mem.Allocator, dir: []const u8) !Snapshot {
    var files: Snapshot = .empty;
    var root = std.Io.Dir.cwd().openDir(ctx.io, dir, .{ .iterate = true }) catch return files;
    defer root.close(ctx.io);
    var walker = try root.walkSelectively(arena);
    defer walker.deinit();
    while (walker.next(ctx.io) catch null) |entry| switch (entry.kind) {
        .directory => if (!workspace.isSkipped(entry.basename)) walker.enter(ctx.io, entry) catch {},
        .file => {
            const ext = std.fs.path.extension(entry.basename);
            const skip = for (generated) |g| {
                if (std.ascii.eqlIgnoreCase(g, ext)) break true;
            } else std.mem.endsWith(u8, entry.basename, "~");
            if (skip) continue;
            const stat = entry.dir.statFile(ctx.io, entry.basename, .{}) catch continue;
            try files.put(arena, try std.fs.path.join(arena, &.{ dir, entry.path }), .{ .size = stat.size, .mtime = stat.mtime.nanoseconds });
        },
        else => {},
    };
    return files;
}
