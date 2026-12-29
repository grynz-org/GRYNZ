//! Installs toolchains under GRYNZ's own directory, from each project's
//! official downloads. Nothing outside that directory changes, and every
//! archive must match its published checksum before it is unpacked.
//!
//! Layout: <home>/toolchains/<name>/<version>/..., with the default version in
//! <home>/toolchains/<name>/current. A project that asks for another installed
//! version gets that one instead.

const std = @import("std");
const builtin = @import("builtin");
const eco = @import("ecosystem.zig");
const process = @import("process.zig");
const toml = @import("toml.zig");
const tools = @import("tools.zig");
const versions = @import("version.zig");
const Context = @import("context.zig").Context;
const Managed = @import("context.zig").Managed;
const Installed = @import("context.zig").Installed;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;
const Value = std.json.Value;

const os = builtin.os.tag;
const arch = builtin.cpu.arch;

pub const Kind = enum { zip, tar_gz, tar_xz };

pub const Download = struct {
    version: []const u8,
    url: []const u8,
    /// SHA-256 or SHA-512, in hexadecimal.
    checksum: []const u8,
    kind: Kind,
};

const Source = struct {
    name: []const u8,
    about: []const u8,
    /// The program whose version is the toolchain's version.
    tool: *const tools.Spec,
    /// Finds the newest download matching `wanted`, or the usual choice.
    find: ?*const fn (*Context, wanted: ?[]const u8) Error!Download = null,
    /// For tools published as plain GitHub releases, instead of `find`.
    github: ?Github = null,
    /// Directory holding the executables, inside the unpacked toolchain.
    bin: []const u8 = "",
    /// Whether the download for Linux only runs on systems with glibc.
    glibc: bool = false,
};

/// "{v}" in `file` stands for the version.
const Github = struct { repository: []const u8, tag_prefix: []const u8, file: []const u8 };

pub const archive_ext = if (os == .windows) ".zip" else ".tar.gz";

const sources = [_]Source{
    .{ .name = "zig", .about = "Zig, which also compiles C and C++", .tool = &tools.zig, .find = findZig },
    .{ .name = "go", .about = "Go", .tool = &tools.go, .find = findGo, .bin = "bin" },
    .{ .name = "node", .about = "Node.js and npm; runs JavaScript and TypeScript", .tool = &tools.node, .find = findNode, .glibc = true, .bin = if (os == .windows) "" else "bin" },
    .{ .name = "python", .about = "Python (python-build-standalone)", .tool = &tools.python, .find = findPython, .glibc = true, .bin = if (os == .windows) "" else "bin" },
    .{ .name = "java", .about = "Java JDK (Eclipse Temurin)", .tool = &tools.java, .find = findJava, .glibc = true, .bin = if (os == .macos) "Contents/Home/bin" else "bin" },
    .{ .name = "kotlin", .about = "Kotlin compiler; needs java", .tool = &tools.kotlinc, .find = findKotlin, .bin = "bin" },
    .{ .name = "bun", .about = "Bun", .tool = &tools.bun, .glibc = true, .github = .{
        .repository = "oven-sh/bun",
        .tag_prefix = "bun-v",
        .file = "bun-" ++ pick("windows", "darwin", "linux") ++ "-" ++ cpu("x64", "aarch64") ++ ".zip",
    } },
    .{ .name = "pnpm", .about = "pnpm; needs node to run scripts", .tool = &tools.pnpm, .glibc = true, .github = .{
        .repository = "pnpm/pnpm",
        .tag_prefix = "v",
        .file = "pnpm-" ++ pick("win32", "darwin", "linux") ++ "-" ++ cpu("x64", "arm64") ++ archive_ext,
    } },
    .{ .name = "uv", .about = "uv, for Python projects", .tool = &tools.uv, .glibc = true, .github = .{
        .repository = "astral-sh/uv",
        .tag_prefix = "",
        .file = "uv-" ++ cpu("x86_64", "aarch64") ++ "-" ++ pick("pc-windows-msvc", "apple-darwin", "unknown-linux-gnu") ++ archive_ext,
    } },
    .{ .name = "cmake", .about = "CMake and CTest", .tool = &tools.cmake, .glibc = true, .github = .{
        .repository = "Kitware/CMake",
        .tag_prefix = "v",
        .file = "cmake-{v}-" ++ (if (os == .macos) "macos-universal" else pick("windows", "", "linux") ++ "-" ++ (if (os == .windows) cpu("x86_64", "arm64") else cpu("x86_64", "aarch64"))) ++ archive_ext,
    }, .bin = if (os == .macos) "CMake.app/Contents/bin" else "bin" },
    .{ .name = "dotnet", .about = ".NET SDK, for C#, F# and Visual Basic", .tool = &tools.dotnet, .find = findDotnet, .glibc = true },
    .{ .name = "just", .about = "just, for justfiles", .tool = &tools.just, .github = .{
        .repository = "casey/just",
        .tag_prefix = "",
        .file = "just-{v}-" ++ cpu("x86_64", "aarch64") ++ "-" ++ pick("pc-windows-msvc", "apple-darwin", "unknown-linux-musl") ++ archive_ext,
    } },
};

pub fn names(ctx: *Context) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(ctx.arena);
    for (sources) |s| w.writer.print("  {s: <8} {s}\n", .{ s.name, s.about }) catch return error.OutOfMemory;
    w.writer.writeAll("  rust     Rust and Cargo, through rustup\n") catch return error.OutOfMemory;
    return w.written();
}

fn root(ctx: *Context, name: []const u8) ![]const u8 {
    return ctx.join(&.{ ctx.home, "toolchains", name });
}

pub fn isKnown(name: []const u8) bool {
    for (sources) |s| if (std.mem.eql(u8, s.name, name)) return true;
    return false;
}

/// Reads what is installed. Called at startup and after an installation.
pub fn load(ctx: *Context) Error!void {
    var list: std.ArrayList(Installed) = .empty;
    if (ctx.exists(try ctx.join(&.{ ctx.home, "toolchains" }))) for (sources) |s| {
        const dir = try root(ctx, s.name);
        var found: std.ArrayList(Managed) = .empty;
        for (try eco.subdirs(ctx, dir)) |version| {
            if (version[0] == '.' or versions.parse(version) == null) continue;
            const home = try ctx.join(&.{ dir, version });
            try found.append(ctx.arena, .{
                .name = s.name,
                .version = version,
                .bin = if (s.bin.len == 0) home else try ctx.join(&.{ home, s.bin }),
            });
        }
        if (found.items.len == 0) continue;
        std.mem.sort(Managed, found.items, {}, newerFirst);
        const chosen = try eco.versionFile(ctx, dir, "current") orelse "";
        try list.append(ctx.arena, .{
            .name = s.name,
            .versions = found.items,
            .default = for (found.items) |m| {
                if (std.mem.eql(u8, m.version, chosen)) break m;
            } else null,
        });
    };
    ctx.installed = list.items;
    ctx.managed = try forDir(ctx, ctx.cwd, &.{});
}

fn newerFirst(_: void, a: Managed, b: Managed) bool {
    return versions.parse(a.version).?.version.order(versions.parse(b.version).?.version) == .gt;
}

/// The installed toolchains to use in `dir`. For each one that a project asks
/// for in some version, the first of these that fits: the chosen default, the
/// system's own, then the newest installed one.
pub fn forDir(ctx: *Context, dir: []const u8, projects: []const eco.Project) Error![]const Managed {
    var list: std.ArrayList(Managed) = .empty;
    for (ctx.installed) |entry| {
        if (try choose(ctx, entry, try needFor(ctx, dir, projects, entry.name))) |m| try list.append(ctx.arena, m);
    }
    return list.items;
}

/// What `projects` say about toolchain `name`.
fn needFor(ctx: *Context, dir: []const u8, projects: []const eco.Project, name: []const u8) Error!eco.Need {
    const failure = ctx.failure;
    for (projects) |project| {
        const needs = eco.needs(ctx, project) catch |err| {
            // A broken manifest is reported by whoever needs its contents.
            if (err != error.Reported) return err;
            ctx.failure = failure;
            continue;
        };
        for (needs) |need| {
            if (need.tool.borrowed or need.requirement == null) continue;
            if (std.mem.eql(u8, need.tool.toolchain orelse continue, name)) return need;
        }
    }
    const spec = primary(name);
    const pin = try eco.pinned(ctx, dir, name) orelse return .{ .tool = spec };
    return .{ .tool = spec, .requirement = pin.requirement, .source = pin.source };
}

fn primary(name: []const u8) *const tools.Spec {
    for (sources) |s| if (std.mem.eql(u8, s.name, name)) return s.tool;
    unreachable;
}

fn choose(ctx: *Context, entry: Installed, need: eco.Need) Error!?Managed {
    // [tools] names a program outright, so versions no longer matter.
    if (try ctx.config.tool(ctx.arena, need.tool.id) != null) return entry.default;
    const system = try systemTool(ctx, need.tool);
    const fallback = entry.default orelse if (system.found) null else entry.versions[0];
    if (need.requirement == null) return fallback;
    if (entry.default) |m| if (need.accepts(versions.parse(m.version).?.version) orelse return fallback) return m;
    if (system.found) if (try versionOf(ctx, system, need)) |v| if (need.accepts(v) orelse return fallback) return null;
    for (entry.versions) |m| if (need.accepts(versions.parse(m.version).?.version) orelse return fallback) return m;
    return fallback;
}

/// Finds a tool as if GRYNZ had installed nothing.
fn systemTool(ctx: *Context, spec: *const tools.Spec) !tools.Resolved {
    const before = ctx.managed;
    defer ctx.managed = before;
    ctx.managed = &.{};
    return tools.resolve(ctx, spec);
}

/// The version of an installed tool. When several are installed side by side,
/// the newest that `need` accepts, else the newest.
pub fn versionOf(ctx: *Context, tool: tools.Resolved, need: eco.Need) Error!?versions.Version {
    return fitting(try versionsOf(ctx, tool), need);
}

pub fn fitting(list: []const versions.Version, need: eco.Need) ?versions.Version {
    for (list) |v| if (need.accepts(v) orelse false) return v;
    return if (list.len > 0) list[0] else null;
}

/// Asks a program for its version, once. It runs in a neutral directory, where
/// nothing from the repository can influence it. Newest first.
pub fn versionsOf(ctx: *Context, tool: tools.Resolved) Error![]const versions.Version {
    const key = try std.mem.join(ctx.arena, " ", tool.argv);
    if (ctx.known_versions.get(key)) |list| return list;
    std.Io.Dir.cwd().createDirPath(ctx.io, ctx.home) catch {};
    const argv = try std.mem.concat(ctx.arena, []const u8, &.{ tool.argv, tool.spec.version_args });
    const list = try readVersions(ctx.arena, tool.spec, process.capture(ctx, argv, ctx.home) orelse "");
    try ctx.known_versions.put(ctx.arena, key, list);
    return list;
}

pub fn readVersions(arena: std.mem.Allocator, spec: *const tools.Spec, text: []const u8) ![]const versions.Version {
    var list: std.ArrayList(versions.Version) = .empty;
    if (spec.side_by_side) {
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| if (versions.find(line)) |v| try list.append(arena, v);
        std.mem.sort(versions.Version, list.items, {}, struct {
            fn newer(_: void, a: versions.Version, b: versions.Version) bool {
                return a.order(b) == .gt;
            }
        }.newer);
    } else if (versions.find(text)) |v| try list.append(arena, v);
    return list.items;
}

/// `request` is "name" or "name@version". Makes that version the default.
pub fn install(ctx: *Context, request: []const u8) Error!void {
    const at = std.mem.indexOfScalar(u8, request, '@');
    const name = request[0 .. at orelse request.len];
    const wanted: ?[]const u8 = if (at) |i| request[i + 1 ..] else null;
    if (wanted) |w| if (versions.parse(w) == null)
        return ctx.fail(Exit.usage, "'{s}' is not a version. Examples: {s}@1, {s}@1.2, {s}@1.2.3", .{ w, name, name, name });
    const version = try installMatching(ctx, name, wanted) orelse return;
    try select(ctx, try root(ctx, name), version);
    ctx.out.print("{s} {s} is now the default\n", .{ name, version }) catch {};
}

/// Installs the newest version that meets `wanted`, a requirement in any syntax
/// version.zig knows, without making it the default. Returns the version, or
/// null for Rust, where rustup is in charge.
pub fn installMatching(ctx: *Context, name: []const u8, wanted: ?[]const u8) Error!?[]const u8 {
    if (std.mem.eql(u8, name, "rust")) {
        try installRust(ctx, wanted);
        return null;
    }
    const source = for (sources) |s| {
        if (std.mem.eql(u8, s.name, name)) break s;
    } else return ctx.fail(Exit.usage, "GRYNZ cannot install '{s}'. Available:\n{s}", .{ name, try names(ctx) });

    if (os == .linux and source.glibc and usesMusl(ctx))
        return ctx.fail(Exit.failure, "the {s} that GRYNZ would download needs glibc, but this system uses musl.\n  Install {s} with the system's package manager instead, such as apk.", .{ name, name });

    const download = if (source.github) |g| try findGithub(ctx, source.name, g, wanted) else try source.find.?(ctx, wanted);
    const dir = try root(ctx, name);
    const target = try ctx.join(&.{ dir, download.version });
    if (ctx.isDir(target)) {
        ctx.out.print("{s} {s} is already installed\n", .{ name, download.version }) catch {};
        return download.version;
    }
    const cwd = std.Io.Dir.cwd();
    try removeAbandoned(ctx, dir);
    var bytes: [6]u8 = undefined;
    ctx.io.random(&bytes);
    const work = try ctx.join(&.{ dir, try ctx.print(".partial-{s}", .{&std.fmt.bytesToHex(bytes, .lower)}) });
    defer cwd.deleteTree(ctx.io, work) catch {};
    const from = try obtain(ctx, name, download, work);
    // std's zip reader drops Unix permissions, so launchers lose their x bit.
    if (os != .windows and download.kind == .zip) {
        const bin = try ctx.join(&.{ from, source.bin });
        for (try eco.entries(ctx, bin, .file)) |file| {
            cwd.setFilePermissions(ctx.io, try ctx.join(&.{ bin, file }), .executable_file, .{}) catch |err|
                return ctx.fail(Exit.failure, "cannot make {s} executable: {t}", .{ file, err });
        }
    }
    cwd.rename(from, cwd, target, ctx.io) catch |err| return ctx.fail(Exit.failure, "cannot move the toolchain to {s}: {t}", .{ target, err });
    ctx.out.print("installed {s} {s} in {s}\n", .{ name, download.version, target }) catch {};
    return download.version;
}

/// Downloads, verifies and unpacks into `work`, which the caller deletes.
/// Returns the directory with the contents.
pub fn obtain(ctx: *Context, name: []const u8, download: Download, work: []const u8) Error![]const u8 {
    if (download.checksum.len != 64 and download.checksum.len != 128) return ctx.fail(Exit.failure, "no usable checksum was published for {s}, so it was not installed", .{download.url});

    const cwd = std.Io.Dir.cwd();
    const unpacked = try ctx.join(&.{ work, "files" });
    cwd.createDirPath(ctx.io, unpacked) catch |err| return ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ unpacked, err });

    ctx.note("downloading {s} {s} from {s}", .{ name, download.version, download.url });
    const archive = try ctx.join(&.{ work, "archive" });
    try fetchFile(ctx, download.url, archive);
    const actual = (if (download.checksum.len == 128) hash(ctx, std.crypto.hash.sha2.Sha512, archive) else hash(ctx, std.crypto.hash.sha2.Sha256, archive)) catch |err|
        return ctx.fail(Exit.failure, "cannot read the download: {t}", .{err});
    if (!std.ascii.eqlIgnoreCase(actual, download.checksum))
        return ctx.fail(Exit.failure, "the download does not match its published checksum, so it was discarded.\n  expected {s}\n  received {s}", .{ download.checksum, actual });

    ctx.note("checksum ok, unpacking", .{});
    unpack(ctx, archive, unpacked, download.kind) catch |err| return ctx.fail(Exit.failure, "cannot unpack {s}: {t}", .{ download.url, err });
    // Most archives hold just one top-level directory; keep its contents.
    const inside = try eco.subdirs(ctx, unpacked);
    const alone = inside.len == 1 and (try eco.entries(ctx, unpacked, .file)).len == 0;
    return if (alone) try ctx.join(&.{ unpacked, inside[0] }) else unpacked;
}

/// Deletes downloads that were interrupted more than a day ago. Newer ones may
/// belong to another GRYNZ that is still working.
fn removeAbandoned(ctx: *Context, dir: []const u8) Error!void {
    const now = std.Io.Timestamp.now(ctx.io, .real);
    for (try eco.subdirs(ctx, dir)) |name| {
        if (!std.mem.startsWith(u8, name, ".partial-")) continue;
        const path = try ctx.join(&.{ dir, name });
        const stat = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch continue;
        if (stat.mtime.durationTo(now).toSeconds() > 24 * 60 * 60) std.Io.Dir.cwd().deleteTree(ctx.io, path) catch {};
    }
}

fn select(ctx: *Context, dir: []const u8, version: []const u8) Error!void {
    const path = try ctx.join(&.{ dir, "current" });
    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = version }) catch |err|
        return ctx.fail(Exit.failure, "cannot write {s}: {t}", .{ path, err });
}

fn installedVersions(ctx: *Context, name: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (try eco.subdirs(ctx, try root(ctx, name))) |dir| if (dir[0] != '.') try list.append(ctx.arena, dir);
    return list.items;
}

/// `request` is "name" (all versions) or "name@version".
pub fn remove(ctx: *Context, request: []const u8) Error!void {
    const at = std.mem.indexOfScalar(u8, request, '@');
    const name = request[0 .. at orelse request.len];
    for (sources) |s| {
        if (std.mem.eql(u8, s.name, name)) break;
    } else return ctx.fail(Exit.usage, "GRYNZ did not install '{s}'", .{name});
    const installed = try installedVersions(ctx, name);
    const dir = try root(ctx, name);
    const current = try eco.versionFile(ctx, dir, "current") orelse "";
    var remaining: ?[]const u8 = null;
    var removed: usize = 0;
    for (installed) |version| {
        // Only names read from the directory are ever deleted.
        if (at != null and !std.mem.eql(u8, version, request[at.? + 1 ..])) {
            remaining = version;
            continue;
        }
        std.Io.Dir.cwd().deleteTree(ctx.io, try ctx.join(&.{ dir, version })) catch |err|
            return ctx.fail(Exit.failure, "cannot remove {s} {s}: {t}. Is it running?", .{ name, version, err });
        ctx.out.print("removed {s} {s}\n", .{ name, version }) catch {};
        removed += 1;
    }
    if (removed == 0) return ctx.fail(Exit.usage, "{s} is not installed by GRYNZ. See 'grynz toolchain list'.", .{request});
    if (remaining) |version| {
        if (!ctx.isDir(try ctx.join(&.{ dir, current }))) {
            try select(ctx, dir, version);
            ctx.out.print("now using {s} {s}\n", .{ name, version }) catch {};
        }
    } else std.Io.Dir.cwd().deleteTree(ctx.io, dir) catch {};
}

// Networking and archives.

fn client(ctx: *Context) std.http.Client {
    var c: std.http.Client = .{ .allocator = ctx.arena, .io = ctx.io };
    c.initDefaultProxies(ctx.arena, ctx.env) catch {};
    return c;
}

fn fetch(ctx: *Context, url: []const u8, writer: *std.Io.Writer) Error!void {
    var c = client(ctx);
    defer c.deinit();
    const result = c.fetch(.{
        .location = .{ .url = url },
        .response_writer = writer,
        .headers = .{ .user_agent = .{ .override = "grynz" } },
    }) catch |err| return ctx.fail(Exit.failure, "cannot download {s}: {t}", .{ url, err });
    if (result.status != .ok) return ctx.fail(Exit.failure, "cannot download {s}: the server answered {d}", .{ url, @backingInt(result.status) });
}

fn fetchText(ctx: *Context, url: []const u8) Error![]const u8 {
    var w: std.Io.Writer.Allocating = .init(ctx.arena);
    try fetch(ctx, url, &w.writer);
    return w.written();
}

pub fn fetchJson(ctx: *Context, url: []const u8) Error!Value {
    return std.json.parseFromSliceLeaky(Value, ctx.arena, try fetchText(ctx, url), .{}) catch
        ctx.fail(Exit.failure, "{s} did not return valid JSON", .{url});
}

fn fetchFile(ctx: *Context, url: []const u8, path: []const u8) Error!void {
    const file = std.Io.Dir.cwd().createFile(ctx.io, path, .{}) catch |err| return ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ path, err });
    defer file.close(ctx.io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writerStreaming(ctx.io, &buffer);
    var progress: std.Io.Group = .init;
    if (ctx.color) progress.concurrent(ctx.io, showProgress, .{ ctx, file }) catch {};
    defer progress.cancel(ctx.io);
    try fetch(ctx, url, &writer.interface);
    writer.interface.flush() catch |err| return ctx.fail(Exit.failure, "cannot write {s}: {t}", .{ path, err });
}

/// Redraws the downloaded size until it is canceled.
fn showProgress(ctx: *Context, file: std.Io.File) std.Io.Cancelable!void {
    defer {
        ctx.err.writeAll("\r\x1b[K") catch {};
        ctx.err.flush() catch {};
    }
    while (true) {
        try std.Io.sleep(ctx.io, .fromMilliseconds(500), .awake);
        const size = file.length(ctx.io) catch continue;
        ctx.err.print("\r\x1b[K  {Bi:.1}", .{size}) catch {};
        ctx.err.flush() catch {};
    }
}

fn hash(ctx: *Context, comptime Hash: type, path: []const u8) ![]const u8 {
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
    return ctx.arena.dupe(u8, &std.fmt.bytesToHex(h.finalResult(), .lower));
}

fn unpack(ctx: *Context, archive: []const u8, into: []const u8, kind: Kind) !void {
    const file = try std.Io.Dir.cwd().openFile(ctx.io, archive, .{});
    defer file.close(ctx.io);
    var dir = try std.Io.Dir.cwd().openDir(ctx.io, into, .{});
    defer dir.close(ctx.io);
    const buffer = try ctx.arena.alloc(u8, 256 * 1024);
    var reader = file.reader(ctx.io, buffer);
    switch (kind) {
        // The archive's checksum has already been checked; std cannot verify the
        // per-file checksums yet and panics when asked to.
        .zip => try std.zip.extract(dir, &reader, .{}),
        .tar_gz => {
            const window = try ctx.arena.alloc(u8, std.compress.flate.max_window_len);
            var gz: std.compress.flate.Decompress = .init(&reader.interface, .gzip, window);
            std.tar.extract(ctx.io, dir, &gz.reader, .{}) catch |err| {
                // std does not know hard links, which pnpm's archive has.
                if (err != error.TarUnsupportedHeader or !try unpackWithTar(ctx, archive, into)) return err;
            };
        },
        .tar_xz => {
            var xz: std.compress.xz.Decompress = try .init(&reader.interface, ctx.arena, &.{});
            try std.tar.extract(ctx.io, dir, &xz.reader, .{});
        },
    }
}

/// Unpacks with the system's own tar. The path is relative because some versions
/// take a drive letter for the name of another computer.
fn unpackWithTar(ctx: *Context, archive: []const u8, into: []const u8) !bool {
    const tar = try tools.find(ctx, "tar") orelse return false;
    const path = try std.fs.path.relativeAlloc(ctx.arena, ctx.cwd, null, into, archive);
    return process.capture(ctx, &.{ tar, "-x", "-o", "-f", path }, into) != null;
}

// One function per official index.

fn matches(wanted: ?[]const u8, text: []const u8) bool {
    const p = versions.parse(text) orelse return false;
    if (p.prerelease) return false;
    return versions.satisfies(wanted orelse return true, p.version) orelse false;
}

fn noMatch(ctx: *Context, name: []const u8, wanted: ?[]const u8) Error {
    return ctx.fail(Exit.failure, "found no {s} {s} for this platform ({t} {t})", .{ name, wanted orelse "release", os, arch });
}

/// Picks one of three spellings for the current platform.
inline fn pick(comptime a: []const u8, comptime b: []const u8, comptime c: []const u8) []const u8 {
    return switch (os) {
        .windows => a,
        .macos => b,
        else => c,
    };
}

inline fn cpu(comptime x64: []const u8, comptime arm64: []const u8) []const u8 {
    return if (arch == .aarch64) arm64 else x64;
}

fn string(value: Value, path: []const []const u8) []const u8 {
    return toml.string(value, path) orelse "";
}

const Best = struct {
    version: ?versions.Version = null,
    fn better(best: *Best, text: []const u8) bool {
        const v = (versions.parse(text) orelse return false).version;
        if (best.version) |old| if (v.order(old) != .gt) return false;
        best.version = v;
        return true;
    }
};

fn findZig(ctx: *Context, wanted: ?[]const u8) Error!Download {
    const index = try fetchJson(ctx, "https://ziglang.org/download/index.json");
    const platform = try ctx.print("{s}-{s}", .{ cpu("x86_64", "aarch64"), pick("windows", "macos", "linux") });
    var best: Best = .{};
    var found: ?Download = null;
    if (index != .object) return noMatch(ctx, "Zig", wanted);
    for (index.object.keys(), index.object.values()) |version, release| {
        const url = string(release, &.{ platform, "tarball" });
        if (url.len == 0 or !matches(wanted, version) or !best.better(version)) continue;
        found = .{ .version = version, .url = url, .checksum = string(release, &.{ platform, "shasum" }), .kind = if (os == .windows) .zip else .tar_xz };
    }
    return found orelse noMatch(ctx, "Zig", wanted);
}

fn findGo(ctx: *Context, wanted: ?[]const u8) Error!Download {
    const index = try fetchJson(ctx, "https://go.dev/dl/?mode=json&include=all");
    var best: Best = .{};
    var found: ?Download = null;
    if (index != .array) return noMatch(ctx, "Go", wanted);
    for (index.array.items) |release| {
        if (toml.get(release, &.{"stable"})) |stable| if (stable != .bool or !stable.bool) continue;
        const version = string(release, &.{"version"});
        const files = toml.get(release, &.{"files"}) orelse continue;
        if (files != .array or !matches(wanted, version)) continue;
        for (files.array.items) |file| {
            if (!std.mem.eql(u8, string(file, &.{"kind"}), "archive")) continue;
            if (!std.mem.eql(u8, string(file, &.{"os"}), pick("windows", "darwin", "linux"))) continue;
            if (!std.mem.eql(u8, string(file, &.{"arch"}), cpu("amd64", "arm64"))) continue;
            if (!best.better(version)) continue;
            found = .{
                .version = version[2..],
                .url = try ctx.print("https://go.dev/dl/{s}", .{string(file, &.{"filename"})}),
                .checksum = string(file, &.{"sha256"}),
                .kind = if (os == .windows) .zip else .tar_gz,
            };
        }
    }
    return found orelse noMatch(ctx, "Go", wanted);
}

/// The newest LTS release that fits, else the newest release that does.
fn findNode(ctx: *Context, wanted: ?[]const u8) Error!Download {
    const index = try fetchJson(ctx, "https://nodejs.org/dist/index.json");
    var version: ?[]const u8 = null;
    if (index != .array) return noMatch(ctx, "Node.js", wanted);
    for ([_]bool{ true, false }) |only_lts| {
        var best: Best = .{};
        for (index.array.items) |release| {
            const text = string(release, &.{"version"});
            const lts = toml.get(release, &.{"lts"}) orelse continue;
            if (only_lts and lts != .string) continue;
            if (matches(wanted, text) and best.better(text)) version = text;
        }
        if (version != null) break;
    }
    const v = version orelse return noMatch(ctx, "Node.js", wanted);
    const file = try ctx.print("node-{s}-{s}-{s}.{s}", .{ v, pick("win", "darwin", "linux"), cpu("x64", "arm64"), pick("zip", "tar.gz", "tar.gz") });
    const sums = try fetchText(ctx, try ctx.print("https://nodejs.org/dist/{s}/SHASUMS256.txt", .{v}));
    var lines = std.mem.tokenizeScalar(u8, sums, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const sum = words.next() orelse continue;
        if (!std.mem.eql(u8, words.next() orelse "", file)) continue;
        return .{ .version = v[1..], .url = try ctx.print("https://nodejs.org/dist/{s}/{s}", .{ v, file }), .checksum = sum, .kind = if (os == .windows) .zip else .tar_gz };
    }
    return noMatch(ctx, "Node.js", wanted);
}

fn findPython(ctx: *Context, wanted: ?[]const u8) Error!Download {
    const release = try fetchJson(ctx, "https://api.github.com/repos/astral-sh/python-build-standalone/releases/latest");
    const suffix = try ctx.print("-{s}-{s}-install_only.tar.gz", .{ cpu("x86_64", "aarch64"), pick("pc-windows-msvc", "apple-darwin", "unknown-linux-gnu") });
    var best: Best = .{};
    var found: ?Download = null;
    const assets = toml.get(release, &.{"assets"}) orelse return noMatch(ctx, "Python", wanted);
    if (assets != .array) return noMatch(ctx, "Python", wanted);
    for (assets.array.items) |asset| {
        const name = string(asset, &.{"name"});
        if (!std.mem.startsWith(u8, name, "cpython-") or !std.mem.endsWith(u8, name, suffix)) continue;
        const version = name["cpython-".len .. std.mem.indexOfScalar(u8, name, '+') orelse continue];
        // Pre-releases are written 3.15.0a2, without a dash.
        if (std.mem.indexOfNone(u8, version, "0123456789.") != null) continue;
        if (!matches(wanted, version) or !best.better(version)) continue;
        found = .{ .version = version, .url = string(asset, &.{"browser_download_url"}), .checksum = digest(asset), .kind = .tar_gz };
    }
    return found orelse noMatch(ctx, "Python", wanted);
}

pub fn digest(asset: Value) []const u8 {
    const text = string(asset, &.{"digest"});
    return if (std.mem.startsWith(u8, text, "sha256:")) text["sha256:".len..] else "";
}

/// Adoptium serves the newest build of a major version. For a range such as
/// ">=17" this takes the major it names: old projects rarely run on every newer
/// Java, whatever their manifest says.
fn findJava(ctx: *Context, wanted: ?[]const u8) Error!Download {
    const stated = std.mem.trimStart(u8, wanted orelse "", "<>=^~ ");
    const major = if (versions.parse(stated)) |p| p.version.major else major: {
        const info = try fetchJson(ctx, "https://api.adoptium.net/v3/info/available_releases");
        const lts = toml.get(info, &.{"most_recent_lts"}) orelse return noMatch(ctx, "Java", wanted);
        break :major if (lts == .integer) @as(u32, @intCast(lts.integer)) else return noMatch(ctx, "Java", wanted);
    };
    const list = try fetchJson(ctx, try ctx.print(
        "https://api.adoptium.net/v3/assets/latest/{d}/hotspot?architecture={s}&image_type=jdk&os={s}",
        .{ major, cpu("x64", "aarch64"), pick("windows", "mac", "linux") },
    ));
    if (list != .array or list.array.items.len == 0) return noMatch(ctx, "Java", wanted);
    const item = list.array.items[0];
    const v = versions.find(string(item, &.{ "version", "openjdk_version" })) orelse return noMatch(ctx, "Java", wanted);
    if (wanted) |w| if (!(versions.satisfies(w, v) orelse false))
        return ctx.fail(Exit.failure, "Adoptium only offers the newest build of Java {d}, which is {f}", .{ major, v });
    return .{
        .version = try ctx.print("{f}", .{v}),
        .url = string(item, &.{ "binary", "package", "link" }),
        .checksum = string(item, &.{ "binary", "package", "checksum" }),
        .kind = if (os == .windows) .zip else .tar_gz,
    };
}

fn findKotlin(ctx: *Context, wanted: ?[]const u8) Error!Download {
    const list = try fetchJson(ctx, "https://api.github.com/repos/JetBrains/kotlin/releases?per_page=100");
    var best: Best = .{};
    var found: ?Download = null;
    if (list != .array) return noMatch(ctx, "Kotlin", wanted);
    for (list.array.items) |release| {
        const tag = string(release, &.{"tag_name"});
        const assets = toml.get(release, &.{"assets"}) orelse continue;
        if (tag.len < 2 or assets != .array or !matches(wanted, tag)) continue;
        const file = try ctx.print("kotlin-compiler-{s}.zip", .{tag[1..]});
        for (assets.array.items) |asset| {
            if (!std.mem.eql(u8, string(asset, &.{"name"}), file) or !best.better(tag)) continue;
            found = .{ .version = tag[1..], .url = string(asset, &.{"browser_download_url"}), .checksum = digest(asset), .kind = .zip };
        }
    }
    return found orelse noMatch(ctx, "Kotlin", wanted);
}

fn findGithub(ctx: *Context, name: []const u8, source: Github, wanted: ?[]const u8) Error!Download {
    const list = try fetchJson(ctx, try ctx.print("https://api.github.com/repos/{s}/releases?per_page=60", .{source.repository}));
    var best: Best = .{};
    var found: ?Download = null;
    if (list != .array) return noMatch(ctx, name, wanted);
    for (list.array.items) |release| {
        const tag = string(release, &.{"tag_name"});
        const assets = toml.get(release, &.{"assets"}) orelse continue;
        if (assets != .array or !std.mem.startsWith(u8, tag, source.tag_prefix)) continue;
        const version = tag[source.tag_prefix.len..];
        if (std.mem.indexOfNone(u8, version, "0123456789.") != null or !matches(wanted, version)) continue;
        const file = try std.mem.replaceOwned(u8, ctx.arena, source.file, "{v}", version);
        for (assets.array.items) |asset| {
            if (!std.mem.eql(u8, string(asset, &.{"name"}), file) or !best.better(version)) continue;
            found = .{
                .version = version,
                .url = string(asset, &.{"browser_download_url"}),
                .checksum = digest(asset),
                .kind = if (std.mem.endsWith(u8, file, ".zip")) .zip else .tar_gz,
            };
        }
    }
    return found orelse noMatch(ctx, name, wanted);
}

/// Microsoft keeps one index per release line. For an open range such as ">=8.0"
/// this takes the line it names: programs for .NET 8 do not start with only a
/// newer runtime installed.
fn findDotnet(ctx: *Context, wanted: ?[]const u8) Error!Download {
    const base = "https://builds.dotnet.microsoft.com/dotnet/release-metadata/";
    const line = if (versions.parse(std.mem.trimStart(u8, wanted orelse "", "<>=^~ "))) |p|
        try ctx.print("{d}.{d}", .{ p.version.major, p.version.minor })
    else line: {
        const index = toml.get(try fetchJson(ctx, base ++ "releases-index.json"), &.{"releases-index"}) orelse return noMatch(ctx, ".NET", wanted);
        if (index != .array) return noMatch(ctx, ".NET", wanted);
        var best: Best = .{};
        var found: ?[]const u8 = null;
        for (index.array.items) |entry| {
            const version = string(entry, &.{"channel-version"});
            if (!std.mem.eql(u8, string(entry, &.{"support-phase"}), "active") or !std.mem.eql(u8, string(entry, &.{"release-type"}), "lts")) continue;
            if (best.better(version)) found = version;
        }
        break :line found orelse return noMatch(ctx, ".NET", wanted);
    };
    const releases = toml.get(try fetchJson(ctx, try ctx.print(base ++ "{s}/releases.json", .{line})), &.{"releases"}) orelse return noMatch(ctx, ".NET", wanted);
    const file_name = try ctx.print("dotnet-sdk-{s}-{s}{s}", .{ pick("win", "osx", "linux"), cpu("x64", "arm64"), archive_ext });
    var best: Best = .{};
    var found: ?Download = null;
    if (releases != .array) return noMatch(ctx, ".NET", wanted);
    for (releases.array.items) |release| {
        const sdks = toml.get(release, &.{"sdks"}) orelse continue;
        if (sdks == .array) for (sdks.array.items) |sdk| {
            const version = string(sdk, &.{"version"});
            const files = toml.get(sdk, &.{"files"}) orelse continue;
            if (files != .array or !matches(wanted, version)) continue;
            for (files.array.items) |file| {
                if (!std.mem.eql(u8, string(file, &.{"name"}), file_name) or !best.better(version)) continue;
                found = .{ .version = version, .url = string(file, &.{"url"}), .checksum = string(file, &.{"hash"}), .kind = if (os == .windows) .zip else .tar_gz };
            }
        };
    }
    return found orelse noMatch(ctx, ".NET", wanted);
}

/// Rust is managed by rustup everywhere, and a second copy would only confuse
/// it. So this installs or drives rustup itself.
fn installRust(ctx: *Context, wanted: ?[]const u8) Error!void {
    if (try tools.find(ctx, "rustup")) |rustup| {
        ctx.note("rustup is already installed, using it", .{});
        return runStep(ctx, try tools.program(ctx, rustup), &.{ "toolchain", "install", wanted orelse "stable" });
    }
    const triple = try ctx.print("{s}-{s}", .{ cpu("x86_64", "aarch64"), if (os == .linux and !usesMusl(ctx)) "unknown-linux-gnu" else pick("pc-windows-msvc", "apple-darwin", "unknown-linux-musl") });
    const url = try ctx.print("https://static.rust-lang.org/rustup/dist/{s}/rustup-init{s}", .{ triple, if (os == .windows) ".exe" else "" });
    const sums = try fetchText(ctx, try ctx.print("{s}.sha256", .{url}));
    const dir = try @import("languages.zig").scratchDir(ctx);
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(ctx.io, dir) catch |err| return ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ dir, err });
    defer cwd.deleteTree(ctx.io, dir) catch {};
    const path = try ctx.join(&.{ dir, if (os == .windows) "rustup-init.exe" else "rustup-init" });
    ctx.note("downloading {s}", .{url});
    try fetchFile(ctx, url, path);
    const actual = hash(ctx, std.crypto.hash.sha2.Sha256, path) catch |err| return ctx.fail(Exit.failure, "cannot read the download: {t}", .{err});
    if (sums.len < 64 or !std.ascii.eqlIgnoreCase(actual, sums[0..64]))
        return ctx.fail(Exit.failure, "rustup-init does not match its published checksum, so it was discarded", .{});
    if (os != .windows) cwd.setFilePermissions(ctx.io, path, .executable_file, .{}) catch |err|
        return ctx.fail(Exit.failure, "cannot make rustup-init executable: {t}", .{err});
    ctx.note("rustup installs into ~/.cargo and ~/.rustup; GRYNZ finds it there without a PATH change", .{});
    return runStep(ctx, try tools.program(ctx, path), &.{ "-y", "--no-modify-path", "--profile", "minimal", "-c", "rustfmt", "-c", "clippy", "--default-toolchain", wanted orelse "stable" });
}

/// Whether this Linux system, like Alpine, is built on musl instead of glibc.
/// Its shell names the loader it needs within the first bytes of the file.
fn usesMusl(ctx: *Context) bool {
    const file = std.Io.Dir.cwd().openFile(ctx.io, "/bin/sh", .{}) catch return false;
    defer file.close(ctx.io);
    var bytes: [4096]u8 = undefined;
    const n = file.readPositionalAll(ctx.io, &bytes, 0) catch return false;
    return std.mem.indexOf(u8, bytes[0..n], "/ld-musl-") != null;
}

fn runStep(ctx: *Context, tool: tools.Resolved, args: []const []const u8) Error!void {
    const status = try process.run(ctx, .{ .steps = &.{.{ .tool = tool, .args = args }} });
    if (!status.success()) return ctx.fail(Exit.failure, "rustup failed with status {d}", .{status.shellCode()});
}

test matches {
    try std.testing.expect(matches(null, "0.17.1"));
    try std.testing.expect(!matches(null, "0.18.0-dev.2032+ce820ab09"));
    try std.testing.expect(!matches(null, "master"));
    try std.testing.expect(matches("1.22", "go1.22.9"));
    try std.testing.expect(!matches("1.22", "go1.23.0"));
}

test unpack {
    const cases = [_]struct { Kind, []const u8, []const u8 }{
        // One file, top/bin/tool, containing "hello".
        .{ .tar_xz, "top/bin/tool", "/Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4Cf/AGNdADobymMnVqOWpTb8YtJBjX5WrHFiBFtTGnG8DsJ0XUPxqxlMgA0McM4IdkVDPRxCtlYLnBuWAaS/ENJ6521ohoCOLq9apjRDTw05oRi4kchw+dsm2+wez6xdGl6/4Xc2P5wAAAAAAucNDNC8DeoAAX+AUAAAAPnUykOxxGf7AgAAAAAEWVo=" },
        // The same in top/a, and top/b as a hard link to it.
        .{ .tar_gz, "top/b", "H4sIAAAAAAAC/yvJL9BPZKAtMAACMxMTMA0E6DQQmCKxQeJm5kAhBQMGOoDS4pLEIqCVDCMTZKTm5OQzjIKRCkqA+T9pwPM/OtvczASY/w1L6FA4jfD8PwpGwSgYBaNgZAIAcQv74AAMAAA=" },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const io = std.testing.io;
        const bytes = try a.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(case[2]));
        try std.base64.standard.Decoder.decode(bytes, case[2]);
        var env = try std.testing.environ.createMap(a);
        var nothing: std.Io.Writer.Discarding = .init(&.{});
        const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
        var ctx: Context = .{ .arena = a, .io = io, .env = &env, .cwd = dir, .home = dir, .out = &nothing.writer, .err = &nothing.writer };
        try tmp.dir.writeFile(io, .{ .sub_path = "archive", .data = bytes });
        try tmp.dir.createDirPath(io, "out");
        try unpack(&ctx, try ctx.join(&.{ dir, "archive" }), try ctx.join(&.{ dir, "out" }), case[0]);
        try std.testing.expectEqualStrings("hello", (try ctx.readIn(dir, try ctx.join(&.{ "out", case[1] }))).?);
    }
}
