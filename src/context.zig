//! Shared state for one GRYNZ invocation, plus the way failures are reported.

const std = @import("std");
const Config = @import("config.zig").Config;
const Version = @import("version.zig").Version;

pub const Exit = struct {
    pub const failure: u8 = 1;
    pub const usage: u8 = 2;
    pub const cannot_execute: u8 = 126;
    pub const tool_missing: u8 = 127;
};

/// `Reported` means `Context.failure` holds a message meant for the user.
pub const Error = error{ Reported, OutOfMemory };

pub const Failure = struct {
    code: u8,
    message: []const u8,
    /// The request makes no sense here, such as running a library. Commands
    /// that cover many projects skip these instead of stopping.
    inapplicable: bool = false,
};

/// One version of a toolchain that GRYNZ installed.
pub const Managed = struct { name: []const u8, version: []const u8, bin: []const u8 };

pub const Installed = struct {
    name: []const u8,
    /// Newest first.
    versions: []const Managed,
    /// Chosen with `grynz toolchain install`. Null when versions were only
    /// installed for the projects that ask for them.
    default: ?Managed = null,
};

pub const Context = struct {
    /// Lives as long as the process. Safe to use from several threads.
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    /// Absolute path of the directory GRYNZ was started in.
    cwd: []const u8,
    /// Where GRYNZ keeps toolchains, caches and scratch files.
    home: []const u8,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    color: bool = false,
    config: Config = .{},
    installed: []const Installed = &.{},
    /// The installed toolchains in use right now, searched before PATH. Which
    /// ones depends on the project, see toolchain.forDir.
    managed: []const Managed = &.{},
    /// Versions already asked for, by program path.
    known_versions: std.array_hash_map.String([]const Version) = .empty,
    failure: ?Failure = null,

    pub fn fail(ctx: *Context, code: u8, comptime format: []const u8, args: anytype) Error {
        const message = std.fmt.allocPrint(ctx.arena, format, args) catch return error.OutOfMemory;
        ctx.failure = .{ .code = code, .message = message };
        return error.Reported;
    }

    pub fn inapplicable(ctx: *Context, comptime format: []const u8, args: anytype) Error {
        const err = ctx.fail(Exit.usage, format, args);
        if (err == error.Reported) ctx.failure.?.inapplicable = true;
        return err;
    }

    pub fn print(ctx: *Context, comptime format: []const u8, args: anytype) std.mem.Allocator.Error![]const u8 {
        return std.fmt.allocPrint(ctx.arena, format, args);
    }

    pub fn join(ctx: *Context, parts: []const []const u8) std.mem.Allocator.Error![]const u8 {
        return std.fs.path.join(ctx.arena, parts);
    }

    /// Resolves `path` against the directory GRYNZ was started in.
    pub fn absolute(ctx: *Context, path: []const u8) std.mem.Allocator.Error![]const u8 {
        return std.fs.path.resolve(ctx.arena, &.{ ctx.cwd, path });
    }

    pub fn exists(ctx: *Context, path: []const u8) bool {
        std.Io.Dir.cwd().access(ctx.io, path, .{}) catch return false;
        return true;
    }

    pub fn isDir(ctx: *Context, path: []const u8) bool {
        const stat = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return false;
        return stat.kind == .directory;
    }

    /// Reads a text file without its byte order mark, if it has one. Returns
    /// null when the file does not exist or cannot be read.
    pub fn read(ctx: *Context, path: []const u8) std.mem.Allocator.Error!?[]const u8 {
        const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(16 << 20)) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
        return if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text[3..] else text;
    }

    pub fn readIn(ctx: *Context, dir: []const u8, name: []const u8) std.mem.Allocator.Error!?[]const u8 {
        return ctx.read(try ctx.join(&.{ dir, name }));
    }

    pub fn existsIn(ctx: *Context, dir: []const u8, name: []const u8) std.mem.Allocator.Error!bool {
        return ctx.exists(try ctx.join(&.{ dir, name }));
    }

    pub const Style = enum { bold, dim, red, green, yellow, cyan };

    /// Wraps `text` in a terminal style when color is enabled.
    pub fn style(ctx: *Context, s: Style, text: []const u8) []const u8 {
        if (!ctx.color) return text;
        const code = switch (s) {
            .bold => "1",
            .dim => "2",
            .red => "31",
            .green => "32",
            .yellow => "33",
            .cyan => "36",
        };
        return std.fmt.allocPrint(ctx.arena, "\x1b[{s}m{s}\x1b[0m", .{ code, text }) catch text;
    }

    pub fn note(ctx: *Context, comptime format: []const u8, args: anytype) void {
        ctx.err.print("{s} " ++ format ++ "\n", .{ctx.style(.dim, "grynz:")} ++ args) catch {};
        ctx.err.flush() catch {};
    }
};
