//! Build caching for `--all`. A wrong cache hit is worse than no cache, so:
//!
//! - It is off until grynz.toml lists a project's `outputs`; GRYNZ never guesses
//!   what a build produces.
//! - The key covers every file in the project, the files beside each parent
//!   manifest, the exact commands, tool versions, configured environment,
//!   platform, and the keys of the projects it depends on.
//! - Inputs are hashed again after the build. If the build changed them, nothing
//!   is stored and the user is told which file to declare.
//! - Restored files are checked against their hash.

const std = @import("std");
const builtin = @import("builtin");
const eco = @import("ecosystem.zig");
const plans = @import("plan.zig");
const process = @import("process.zig");
const tools = @import("tools.zig");
const workspace = @import("workspace.zig");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;
const Hash = std.crypto.hash.Blake3;

pub const Key = [32]u8;
const format_version = "grynz-cache-1";

pub const Entry = struct {
    key: Key,
    enabled: bool,
    dir: []const u8,
    outputs: []const []const u8,
    /// Digest per input file, for the check after the build.
    inputs: Digests,
};

const Digests = std.array_hash_map.String(Key);

fn hex(key: Key) [64]u8 {
    return std.fmt.bytesToHex(key, .lower);
}

pub fn directory(ctx: *Context) ![]const u8 {
    return ctx.join(&.{ ctx.home, "cache" });
}

pub fn configured(ctx: *Context, dir: []const u8, action: eco.Action) Error!bool {
    const outputs = try eco.projectSetting(ctx, dir, "outputs");
    const actions = try eco.projectSetting(ctx, dir, "cache") orelse
        return outputs != null and action == .build;
    for (actions) |name| {
        const known = std.meta.stringToEnum(eco.Action, name);
        if (known == null or (known.? != .build and known.? != .@"test"))
            return ctx.fail(Exit.usage, "grynz.toml: cache accepts \"build\" and \"test\", not \"{s}\"", .{name});
        if (known.? == .build and outputs == null)
            return ctx.fail(Exit.usage, "grynz.toml: caching a build needs 'outputs' for that project", .{});
    }
    for (actions) |name| if (std.mem.eql(u8, name, @tagName(action))) return true;
    return false;
}

/// Computes the key for a task, or null when nothing in the workspace caches.
pub fn prepare(ctx: *Context, w: workspace.Workspace, node: workspace.Node, action: eco.Action, plan: plans.Plan, deps: []const Key) Error!?Entry {
    const any = for (w.nodes) |n| {
        if (try configured(ctx, n.dir, action)) break true;
    } else false;
    if (!any) return null;

    const outputs = try eco.projectSetting(ctx, node.dir, "outputs") orelse &.{};
    for (outputs) |path| {
        const full = try std.fs.path.resolve(ctx.arena, &.{ node.dir, path });
        const inside = full.len > node.dir.len and std.mem.startsWith(u8, full, node.dir) and std.fs.path.isSep(full[node.dir.len]);
        // Restoring deletes outputs first, so they must stay inside the project.
        if (!inside) return ctx.fail(Exit.usage, "grynz.toml: output '{s}' of {s} must be a path inside that project", .{ path, node.id });
    }

    const inputs = try hashInputs(ctx, w, node, outputs);
    var h: Hash = .init(.{});
    field(&h, format_version);
    field(&h, @tagName(builtin.os.tag) ++ "-" ++ @tagName(builtin.cpu.arch));
    field(&h, @tagName(action));
    field(&h, node.id);
    for (plan.steps) |step| {
        field(&h, step.tool.label);
        for (step.tool.argv[@min(1, step.tool.argv.len)..]) |arg| field(&h, arg);
        // Scratch paths are random and never affect the result.
        for (step.args) |arg| field(&h, if (plan.scratch != null and std.mem.startsWith(u8, arg, plan.scratch.?)) "<scratch>" else arg);
        for (step.env) |v| {
            field(&h, v.name);
            field(&h, v.value);
        }
        field(&h, "");
        try toolIdentity(ctx, &h, step.tool, node.dir);
    }
    for (node.projects) |project| for (try eco.needs(ctx, project)) |need| {
        const tool = try tools.resolve(ctx, need.tool);
        field(&h, need.tool.id);
        try toolIdentity(ctx, &h, tool, node.dir);
    };
    for (ctx.config.env) |v| {
        field(&h, v.name);
        field(&h, v.value);
    }
    for (try eco.projectSetting(ctx, node.dir, "env_keys") orelse &.{}) |name| {
        field(&h, name);
        field(&h, ctx.env.get(name) orelse "\x00unset");
    }
    for (outputs) |path| field(&h, path);
    for (inputs.keys(), inputs.values()) |path, digest| {
        field(&h, path);
        h.update(&digest);
    }
    field(&h, "deps");
    for (deps) |dep| h.update(&dep);
    var key: Key = undefined;
    h.final(&key);
    return .{ .key = key, .enabled = !node.loose and try configured(ctx, node.dir, action), .dir = node.dir, .outputs = outputs, .inputs = inputs };
}

/// Length-prefixed, so ("ab","c") and ("a","bc") differ.
fn field(h: *Hash, text: []const u8) void {
    var len: [8]u8 = undefined;
    std.mem.writeInt(u64, &len, text.len, .little);
    h.update(&len);
    h.update(text);
}

/// The version a tool reports, asked in the project's directory because
/// launchers such as rustup pick a version by location.
fn toolIdentity(ctx: *Context, h: *Hash, tool: tools.Resolved, dir: []const u8) !void {
    if (!tool.found or tool.spec == &tools.local) return field(h, "");
    // `zig cc --version` and friends need their fixed arguments too.
    const argv = try std.mem.concat(ctx.arena, []const u8, &.{ tool.argv, tool.spec.version_args });
    field(h, process.capture(ctx, argv, dir) orelse "unknown");
}

/// Never sources: recreated from files that are hashed.
const never_inputs = [_][]const u8{ ".git", "node_modules", "__pycache__", ".venv", ".zig-cache", "zig-cache", ".gradle", ".pytest_cache", ".mypy_cache", ".ruff_cache" };

fn hashInputs(ctx: *Context, w: workspace.Workspace, node: workspace.Node, outputs: []const []const u8) Error!Digests {
    var digests: Digests = .empty;
    try hashDir(ctx, w, node, node.dir, outputs, &digests);
    // Lockfiles, shared compiler settings and the like sit in parent directories.
    var dir = node.dir;
    while (!std.mem.eql(u8, dir, w.root)) {
        dir = std.fs.path.dirname(dir) orelse break;
        for (try eco.entries(ctx, dir, .file)) |name| try hashFile(ctx, w.root, try ctx.join(&.{ dir, name }), &digests);
    }
    for (try eco.projectSetting(ctx, node.dir, "inputs") orelse &.{}) |path| {
        const full = try std.fs.path.resolve(ctx.arena, &.{ w.root, path });
        if (ctx.isDir(full)) {
            try hashDir(ctx, w, null, full, &.{}, &digests);
        } else if (ctx.exists(full)) {
            try hashFile(ctx, w.root, full, &digests);
        } else return ctx.fail(Exit.usage, "grynz.toml: input '{s}' of {s} does not exist", .{ path, node.id });
    }
    return digests;
}

fn hashDir(ctx: *Context, w: workspace.Workspace, node: ?workspace.Node, dir: []const u8, outputs: []const []const u8, digests: *Digests) Error!void {
    for (try eco.entries(ctx, dir, .file)) |name| {
        const path = try ctx.join(&.{ dir, name });
        if (!try isOutput(ctx, node, path, outputs)) try hashFile(ctx, w.root, path, digests);
    }
    for (try eco.entries(ctx, dir, .sym_link)) |name| {
        const path = try ctx.join(&.{ dir, name });
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = std.Io.Dir.cwd().readLink(ctx.io, path, &buffer) catch 0;
        var digest: Key = undefined;
        Hash.hash(buffer[0..len], &digest, .{});
        try digests.put(ctx.arena, try eco.relative(ctx, w.root, path), digest);
    }
    next: for (try eco.subdirs(ctx, dir)) |name| {
        for (never_inputs) |skip| if (std.mem.eql(u8, skip, name)) continue :next;
        const path = try ctx.join(&.{ dir, name });
        if (try isOutput(ctx, node, path, outputs)) continue;
        // Tools such as Cargo mark directories that are safe to ignore.
        if (try ctx.existsIn(path, "CACHEDIR.TAG")) continue;
        // Other projects have keys of their own.
        if (node != null) for (w.nodes) |other| if (std.mem.eql(u8, other.dir, path)) continue :next;
        try hashDir(ctx, w, node, path, outputs, digests);
    }
}

fn isOutput(ctx: *Context, node: ?workspace.Node, path: []const u8, outputs: []const []const u8) !bool {
    const n = node orelse return false;
    for (outputs) |out| if (std.mem.eql(u8, try std.fs.path.resolve(ctx.arena, &.{ n.dir, out }), path)) return true;
    return false;
}

fn hashFile(ctx: *Context, root: []const u8, path: []const u8, digests: *Digests) Error!void {
    const digest = digestOf(ctx, path) catch |err| return ctx.fail(Exit.failure, "cannot read {s}: {t}", .{ path, err });
    try digests.put(ctx.arena, try eco.relative(ctx, root, path), digest);
}

fn digestOf(ctx: *Context, path: []const u8) !Key {
    const file = try std.Io.Dir.cwd().openFile(ctx.io, path, .{});
    defer file.close(ctx.io);
    var buffer: [64 * 1024]u8 = undefined;
    var h: Hash = .init(.{});
    while (true) {
        const n = file.readStreaming(ctx.io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        h.update(buffer[0..n]);
    }
    var digest: Key = undefined;
    h.final(&digest);
    return digest;
}

const Record = struct {
    log: []const u8,
    files: []const File,
    const File = struct { path: []const u8, digest: []const u8, executable: bool };
};

fn recordPath(ctx: *Context, key: Key) ![]const u8 {
    return ctx.join(&.{ try directory(ctx), "actions", try ctx.print("{s}.json", .{&hex(key)}) });
}

fn blobPath(ctx: *Context, digest: []const u8) ![]const u8 {
    return ctx.join(&.{ try directory(ctx), "blobs", digest[0..2], digest });
}

/// Puts the outputs back and returns the original log, or null on a miss.
pub fn restore(ctx: *Context, entry: Entry) Error!?[]const u8 {
    const text = try ctx.read(try recordPath(ctx, entry.key)) orelse return null;
    const record = std.json.parseFromSliceLeaky(Record, ctx.arena, text, .{}) catch return null;
    // Check every stored file before touching the project.
    for (record.files) |f| {
        if (f.digest.len != 64) return null;
        const actual = digestOf(ctx, try blobPath(ctx, f.digest)) catch return null;
        if (!std.mem.eql(u8, &hex(actual), f.digest)) return null;
    }
    if (try alreadyInPlace(ctx, entry, record)) return record.log;
    const cwd = std.Io.Dir.cwd();
    for (entry.outputs) |out| cwd.deleteTree(ctx.io, try ctx.join(&.{ entry.dir, out })) catch |err|
        return ctx.fail(Exit.failure, "cannot replace {s}: {t}", .{ out, err });
    for (record.files) |f| {
        cwd.copyFile(try blobPath(ctx, f.digest), cwd, try ctx.join(&.{ entry.dir, f.path }), ctx.io, .{
            .make_path = true,
            .permissions = if (f.executable) .executable_file else .default_file,
        }) catch |err| return ctx.fail(Exit.failure, "cannot restore {s}: {t}", .{ f.path, err });
    }
    return record.log;
}

fn alreadyInPlace(ctx: *Context, entry: Entry, record: Record) Error!bool {
    var current: std.ArrayList(Record.File) = .empty;
    for (entry.outputs) |out| collectOutput(ctx, entry.dir, out, &current) catch return false;
    if (current.items.len != record.files.len) return false;
    for (current.items, record.files) |a, b| {
        if (!std.mem.eql(u8, a.path, b.path) or !std.mem.eql(u8, a.digest, b.digest)) return false;
    }
    return true;
}

fn collectOutput(ctx: *Context, dir: []const u8, path: []const u8, files: *std.ArrayList(Record.File)) !void {
    const full = try ctx.join(&.{ dir, path });
    const stat = try std.Io.Dir.cwd().statFile(ctx.io, full, .{ .follow_symlinks = false });
    switch (stat.kind) {
        .file => try files.append(ctx.arena, .{
            .path = path,
            .digest = try ctx.arena.dupe(u8, &hex(try digestOf(ctx, full))),
            .executable = if (builtin.os.tag == .windows) false else stat.permissions.toMode() & 0o100 != 0,
        }),
        .directory => {
            if ((try eco.entries(ctx, full, .sym_link)).len > 0) return error.SymlinkInOutput;
            for (try eco.entries(ctx, full, .file)) |name| try collectOutput(ctx, dir, try ctx.print("{s}/{s}", .{ path, name }), files);
            for (try eco.subdirs(ctx, full)) |name| try collectOutput(ctx, dir, try ctx.print("{s}/{s}", .{ path, name }), files);
        },
        else => return error.SymlinkInOutput,
    }
}

/// Saves a finished task. Returns a sentence when it could not be cached.
pub fn store(ctx: *Context, w: workspace.Workspace, node: workspace.Node, entry: Entry, log: []const u8) Error!?[]const u8 {
    const after = try hashInputs(ctx, w, node, entry.outputs);
    for (after.keys(), after.values()) |path, digest| {
        const before = entry.inputs.get(path);
        if (before == null or !std.mem.eql(u8, &before.?, &digest))
            return try ctx.print("not cached: {s} changed during the build. If the build writes it, add it to 'outputs' in grynz.toml.", .{path});
    }
    if (after.count() != entry.inputs.count()) return "not cached: the build deleted some of its own inputs";

    var files: std.ArrayList(Record.File) = .empty;
    for (entry.outputs) |out| collectOutput(ctx, entry.dir, out, &files) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return try ctx.print("not cached: the build did not produce '{s}', which grynz.toml lists as an output", .{out}),
        error.SymlinkInOutput => return try ctx.print("not cached: '{s}' contains symbolic links", .{out}),
        else => return try ctx.print("not cached: cannot read '{s}': {t}", .{ out, err }),
    };
    save(ctx, entry, files.items, log) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return try ctx.print("not cached: {t}", .{err});
    };
    return null;
}

fn save(ctx: *Context, entry: Entry, files: []const Record.File, log: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    for (files) |f| {
        const blob = try blobPath(ctx, f.digest);
        if (ctx.exists(blob)) {
            // Replace a damaged blob instead of trusting it.
            const existing = digestOf(ctx, blob) catch null;
            if (existing != null and std.mem.eql(u8, &hex(existing.?), f.digest)) continue;
        }
        const temporary = try unique(ctx, blob);
        try cwd.copyFile(try ctx.join(&.{ entry.dir, f.path }), cwd, temporary, ctx.io, .{ .make_path = true });
        try cwd.rename(temporary, cwd, blob, ctx.io);
    }
    // Written last: a record only exists once all its files do.
    const path = try recordPath(ctx, entry.key);
    try cwd.createDirPath(ctx.io, std.fs.path.dirname(path).?);
    const temporary = try unique(ctx, path);
    const record: Record = .{ .log = if (std.unicode.utf8ValidateSlice(log)) log else "", .files = files };
    try cwd.writeFile(ctx.io, .{ .sub_path = temporary, .data = try std.json.Stringify.valueAlloc(ctx.arena, record, .{}) });
    try cwd.rename(temporary, cwd, path, ctx.io);
}

fn unique(ctx: *Context, path: []const u8) ![]const u8 {
    var bytes: [6]u8 = undefined;
    ctx.io.random(&bytes);
    return ctx.print("{s}.{s}.tmp", .{ path, &std.fmt.bytesToHex(bytes, .lower) });
}

pub const Usage = struct { files: usize = 0, bytes: u64 = 0 };

pub fn usage(ctx: *Context) Error!Usage {
    var total: Usage = .{};
    try measure(ctx, try directory(ctx), &total);
    return total;
}

fn measure(ctx: *Context, dir: []const u8, total: *Usage) Error!void {
    for (try eco.entries(ctx, dir, .file)) |name| {
        const stat = std.Io.Dir.cwd().statFile(ctx.io, try ctx.join(&.{ dir, name }), .{}) catch continue;
        total.files += 1;
        total.bytes += stat.size;
    }
    for (try eco.subdirs(ctx, dir)) |name| try measure(ctx, try ctx.join(&.{ dir, name }), total);
}

pub fn clear(ctx: *Context) Error!void {
    const dir = try directory(ctx);
    std.Io.Dir.cwd().deleteTree(ctx.io, dir) catch |err| return ctx.fail(Exit.failure, "cannot delete {s}: {t}", .{ dir, err });
}
