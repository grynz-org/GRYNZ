//! Installs toolchains under GRYNZ's own directory, from each project's
//! official downloads. Nothing outside that directory changes, and every
//! archive must match its published SHA-256 before it is unpacked.
//!
//! Layout: <home>/toolchains/<name>/<version>/..., with the selected version in
//! <home>/toolchains/<name>/current.

const std = @import("std");
const builtin = @import("builtin");
const eco = @import("ecosystem.zig");
const process = @import("process.zig");
const toml = @import("toml.zig");
const tools = @import("tools.zig");
const versions = @import("version.zig");
const Context = @import("context.zig").Context;
const Managed = @import("context.zig").Managed;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;
const Value = std.json.Value;

const os = builtin.os.tag;
const arch = builtin.cpu.arch;

const Kind = enum { zip, tar_gz, tar_xz };

const Download = struct { version: []const u8, url: []const u8, sha256: []const u8, kind: Kind };

const Source = struct {
    name: []const u8,
    about: []const u8,
    /// Finds the newest download matching `wanted`, or the default version.
    find: *const fn (*Context, wanted: ?[]const u8) Error!Download,
    /// Directory holding the executables, inside the unpacked toolchain.
    bin: []const u8,
};

const sources = [_]Source{
    .{ .name = "zig", .about = "Zig, which also compiles C and C++", .find = findZig, .bin = "" },
    .{ .name = "go", .about = "Go", .find = findGo, .bin = "bin" },
    .{ .name = "node", .about = "Node.js and npm; runs JavaScript and TypeScript", .find = findNode, .bin = if (os == .windows) "" else "bin" },
    .{ .name = "python", .about = "Python (python-build-standalone)", .find = findPython, .bin = if (os == .windows) "" else "bin" },
    .{ .name = "java", .about = "Java JDK (Eclipse Temurin)", .find = findJava, .bin = if (os == .macos) "Contents/Home/bin" else "bin" },
    .{ .name = "kotlin", .about = "Kotlin compiler; needs java", .find = findKotlin, .bin = "bin" },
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

/// Reads which toolchains are selected. Called once at startup.
pub fn selected(ctx: *Context) ![]const Managed {
    var list: std.ArrayList(Managed) = .empty;
    if (!ctx.exists(try ctx.join(&.{ ctx.home, "toolchains" }))) return list.items;
    for (sources) |s| {
        const dir = try root(ctx, s.name);
        const version = try eco.versionFile(ctx, dir, "current") orelse continue;
        const home = try ctx.join(&.{ dir, version });
        if (!ctx.isDir(home)) continue;
        try list.append(ctx.arena, .{
            .name = s.name,
            .version = version,
            .bin = if (s.bin.len == 0) home else try ctx.join(&.{ home, s.bin }),
        });
    }
    return list.items;
}

pub fn installedVersions(ctx: *Context, name: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (try eco.subdirs(ctx, try root(ctx, name))) |dir| if (dir[0] != '.') try list.append(ctx.arena, dir);
    return list.items;
}

/// `request` is "name" or "name@version".
pub fn install(ctx: *Context, request: []const u8) Error!void {
    const at = std.mem.indexOfScalar(u8, request, '@');
    const name = request[0 .. at orelse request.len];
    const wanted: ?[]const u8 = if (at) |i| request[i + 1 ..] else null;
    if (wanted) |w| if (versions.parse(w) == null)
        return ctx.fail(Exit.usage, "'{s}' is not a version. Examples: {s}@1, {s}@1.2, {s}@1.2.3", .{ w, name, name, name });
    if (std.mem.eql(u8, name, "rust")) return installRust(ctx, wanted);
    const source = for (sources) |s| {
        if (std.mem.eql(u8, s.name, name)) break s;
    } else return ctx.fail(Exit.usage, "GRYNZ cannot install '{s}'. Available:\n{s}", .{ name, try names(ctx) });

    const download = try source.find(ctx, wanted);
    const dir = try root(ctx, name);
    const target = try ctx.join(&.{ dir, download.version });
    if (ctx.isDir(target)) {
        try select(ctx, dir, download.version);
        ctx.out.print("{s} {s} is already installed and is now selected\n", .{ name, download.version }) catch {};
        return;
    }
    if (download.sha256.len != 64) return ctx.fail(Exit.failure, "no usable checksum was published for {s}, so it was not installed", .{download.url});

    const cwd = std.Io.Dir.cwd();
    try removeAbandoned(ctx, dir);
    var bytes: [6]u8 = undefined;
    ctx.io.random(&bytes);
    const work = try ctx.join(&.{ dir, try ctx.print(".partial-{s}", .{&std.fmt.bytesToHex(bytes, .lower)}) });
    defer cwd.deleteTree(ctx.io, work) catch {};
    const unpacked = try ctx.join(&.{ work, "files" });
    cwd.createDirPath(ctx.io, unpacked) catch |err| return ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ unpacked, err });

    ctx.note("downloading {s} {s} from {s}", .{ name, download.version, download.url });
    const archive = try ctx.join(&.{ work, "archive" });
    try fetchFile(ctx, download.url, archive);
    const actual = sha256(ctx, archive) catch |err| return ctx.fail(Exit.failure, "cannot read the download: {t}", .{err});
    if (!std.ascii.eqlIgnoreCase(&actual, download.sha256))
        return ctx.fail(Exit.failure, "the download does not match its published checksum, so it was discarded.\n  expected {s}\n  received {s}", .{ download.sha256, actual });

    ctx.note("checksum ok, unpacking", .{});
    unpack(ctx, archive, unpacked, download.kind) catch |err| return ctx.fail(Exit.failure, "cannot unpack {s}: {t}", .{ download.url, err });
    // These archives hold one top-level directory; keep its contents.
    const inside = try eco.subdirs(ctx, unpacked);
    const from = if (inside.len == 1) try ctx.join(&.{ unpacked, inside[0] }) else unpacked;
    // std's zip reader drops Unix permissions, so launchers lose their x bit.
    if (os != .windows and download.kind == .zip) {
        const bin = try ctx.join(&.{ from, source.bin });
        for (try eco.entries(ctx, bin, .file)) |file| {
            cwd.setFilePermissions(ctx.io, try ctx.join(&.{ bin, file }), .executable_file, .{}) catch |err|
                return ctx.fail(Exit.failure, "cannot make {s} executable: {t}", .{ file, err });
        }
    }
    cwd.rename(from, cwd, target, ctx.io) catch |err| return ctx.fail(Exit.failure, "cannot move the toolchain to {s}: {t}", .{ target, err });
    try select(ctx, dir, download.version);
    ctx.out.print("installed {s} {s} in {s}\n", .{ name, download.version, target }) catch {};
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

fn fetchJson(ctx: *Context, url: []const u8) Error!Value {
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

fn sha256(ctx: *Context, path: []const u8) ![64]u8 {
    const file = try std.Io.Dir.cwd().openFile(ctx.io, path, .{});
    defer file.close(ctx.io);
    var buffer: [64 * 1024]u8 = undefined;
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    while (true) {
        const n = file.readStreaming(ctx.io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        h.update(buffer[0..n]);
    }
    return std.fmt.bytesToHex(h.finalResult(), .lower);
}

fn unpack(ctx: *Context, archive: []const u8, into: []const u8, kind: Kind) !void {
    const file = try std.Io.Dir.cwd().openFile(ctx.io, archive, .{});
    defer file.close(ctx.io);
    var dir = try std.Io.Dir.cwd().openDir(ctx.io, into, .{});
    defer dir.close(ctx.io);
    const buffer = try ctx.arena.alloc(u8, 256 * 1024);
    var reader = file.reader(ctx.io, buffer);
    switch (kind) {
        // The archive's SHA-256 has already been checked; std cannot verify the
        // per-file checksums yet and panics when asked to.
        .zip => try std.zip.extract(dir, &reader, .{}),
        .tar_gz => {
            const window = try ctx.arena.alloc(u8, std.compress.flate.max_window_len);
            var gz: std.compress.flate.Decompress = .init(&reader.interface, .gzip, window);
            try std.tar.extract(ctx.io, dir, &gz.reader, .{});
        },
        .tar_xz => {
            var xz: std.compress.xz.Decompress = try .init(&reader.interface, ctx.arena, &.{});
            try std.tar.extract(ctx.io, dir, &xz.reader, .{});
        },
    }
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
fn pick(a: []const u8, b: []const u8, c: []const u8) []const u8 {
    return switch (os) {
        .windows => a,
        .macos => b,
        else => c,
    };
}

fn cpu(x64: []const u8, arm64: []const u8) []const u8 {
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
        found = .{ .version = version, .url = url, .sha256 = string(release, &.{ platform, "shasum" }), .kind = if (os == .windows) .zip else .tar_xz };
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
                .sha256 = string(file, &.{"sha256"}),
                .kind = if (os == .windows) .zip else .tar_gz,
            };
        }
    }
    return found orelse noMatch(ctx, "Go", wanted);
}

/// The newest LTS release unless a version is given.
fn findNode(ctx: *Context, wanted: ?[]const u8) Error!Download {
    const index = try fetchJson(ctx, "https://nodejs.org/dist/index.json");
    var best: Best = .{};
    var version: ?[]const u8 = null;
    if (index != .array) return noMatch(ctx, "Node.js", wanted);
    for (index.array.items) |release| {
        const text = string(release, &.{"version"});
        const lts = toml.get(release, &.{"lts"}) orelse continue;
        if (wanted == null and lts != .string) continue;
        if (matches(wanted, text) and best.better(text)) version = text;
    }
    const v = version orelse return noMatch(ctx, "Node.js", wanted);
    const file = try ctx.print("node-{s}-{s}-{s}.{s}", .{ v, pick("win", "darwin", "linux"), cpu("x64", "arm64"), pick("zip", "tar.gz", "tar.gz") });
    const sums = try fetchText(ctx, try ctx.print("https://nodejs.org/dist/{s}/SHASUMS256.txt", .{v}));
    var lines = std.mem.tokenizeScalar(u8, sums, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const sum = words.next() orelse continue;
        if (!std.mem.eql(u8, words.next() orelse "", file)) continue;
        return .{ .version = v[1..], .url = try ctx.print("https://nodejs.org/dist/{s}/{s}", .{ v, file }), .sha256 = sum, .kind = if (os == .windows) .zip else .tar_gz };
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
        found = .{ .version = version, .url = string(asset, &.{"browser_download_url"}), .sha256 = digest(asset), .kind = .tar_gz };
    }
    return found orelse noMatch(ctx, "Python", wanted);
}

fn digest(asset: Value) []const u8 {
    const text = string(asset, &.{"digest"});
    return if (std.mem.startsWith(u8, text, "sha256:")) text["sha256:".len..] else "";
}

/// Adoptium serves the newest build of a major version.
fn findJava(ctx: *Context, wanted: ?[]const u8) Error!Download {
    const major = if (wanted) |w| versions.parse(w).?.version.major else major: {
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
        .sha256 = string(item, &.{ "binary", "package", "checksum" }),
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
            found = .{ .version = tag[1..], .url = string(asset, &.{"browser_download_url"}), .sha256 = digest(asset), .kind = .zip };
        }
    }
    return found orelse noMatch(ctx, "Kotlin", wanted);
}

/// Rust is managed by rustup everywhere, and a second copy would only confuse
/// it. So this installs or drives rustup itself.
fn installRust(ctx: *Context, wanted: ?[]const u8) Error!void {
    if (try tools.find(ctx, "rustup")) |rustup| {
        ctx.note("rustup is already installed, using it", .{});
        return runStep(ctx, try tools.program(ctx, rustup), &.{ "toolchain", "install", wanted orelse "stable" });
    }
    const triple = try ctx.print("{s}-{s}", .{ cpu("x86_64", "aarch64"), pick("pc-windows-msvc", "apple-darwin", "unknown-linux-musl") });
    const url = try ctx.print("https://static.rust-lang.org/rustup/dist/{s}/rustup-init{s}", .{ triple, if (os == .windows) ".exe" else "" });
    const sums = try fetchText(ctx, try ctx.print("{s}.sha256", .{url}));
    const dir = try @import("languages.zig").scratchDir(ctx);
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(ctx.io, dir) catch |err| return ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ dir, err });
    defer cwd.deleteTree(ctx.io, dir) catch {};
    const path = try ctx.join(&.{ dir, if (os == .windows) "rustup-init.exe" else "rustup-init" });
    ctx.note("downloading {s}", .{url});
    try fetchFile(ctx, url, path);
    const actual = sha256(ctx, path) catch |err| return ctx.fail(Exit.failure, "cannot read the download: {t}", .{err});
    if (sums.len < 64 or !std.ascii.eqlIgnoreCase(&actual, sums[0..64]))
        return ctx.fail(Exit.failure, "rustup-init does not match its published checksum, so it was discarded", .{});
    if (os != .windows) cwd.setFilePermissions(ctx.io, path, .executable_file, .{}) catch |err|
        return ctx.fail(Exit.failure, "cannot make rustup-init executable: {t}", .{err});
    ctx.note("rustup installs into ~/.cargo and ~/.rustup; GRYNZ finds it there without a PATH change", .{});
    return runStep(ctx, try tools.program(ctx, path), &.{ "-y", "--no-modify-path", "--profile", "minimal", "--default-toolchain", wanted orelse "stable" });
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

test "unpack tar.xz" {
    // One file, top/bin/tool, containing "hello".
    const encoded = "/Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4Cf/AGNdADobymMnVqOWpTb8YtJBjX5WrHFiBFtTGnG8DsJ0XUPxqxlMgA0McM4IdkVDPRxCtlYLnBuWAaS/ENJ6521ohoCOLq9apjRDTw05oRi4kchw+dsm2+wez6xdGl6/4Xc2P5wAAAAAAucNDNC8DeoAAX+AUAAAAPnUykOxxGf7AgAAAAAEWVo=";
    var bytes: [std.base64.standard.Decoder.calcSizeForSlice(encoded) catch unreachable]u8 = undefined;
    try std.base64.standard.Decoder.decode(&bytes, encoded);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(arena.allocator());
    var nothing: std.Io.Writer.Discarding = .init(&.{});
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    var ctx: Context = .{ .arena = arena.allocator(), .io = io, .env = &env, .cwd = dir, .home = dir, .out = &nothing.writer, .err = &nothing.writer };
    try tmp.dir.writeFile(io, .{ .sub_path = "a.tar.xz", .data = &bytes });
    try tmp.dir.createDirPath(io, "out");
    try unpack(&ctx, try ctx.join(&.{ dir, "a.tar.xz" }), try ctx.join(&.{ dir, "out" }), .tar_xz);
    try std.testing.expectEqualStrings("hello", (try ctx.readIn(dir, "out/top/bin/tool")).?);
}
