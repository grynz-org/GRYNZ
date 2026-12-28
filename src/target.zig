//! `--target`: the system a program is built for, and what each compiler calls it.

const std = @import("std");
const builtin = @import("builtin");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;
const EnvVar = @import("plan.zig").EnvVar;

pub const Os = enum { linux, macos, windows };
pub const Arch = enum { x86_64, aarch64 };

pub const Target = struct {
    os: Os,
    arch: Arch,

    /// The computer GRYNZ is running on, unless it is something else entirely.
    pub const host: ?Target = host: {
        const os = std.meta.stringToEnum(Os, @tagName(builtin.os.tag)) orelse break :host null;
        const arch = std.meta.stringToEnum(Arch, @tagName(builtin.cpu.arch)) orelse break :host null;
        break :host .{ .os = os, .arch = arch };
    };

    pub fn isHost(t: Target) bool {
        return std.meta.eql(host, @as(?Target, t));
    }

    pub fn exeSuffix(t: Target) []const u8 {
        return if (t.os == .windows) ".exe" else "";
    }

    /// The way GRYNZ writes it, for directories.
    pub fn name(t: Target) []const u8 {
        return switch (t.os) {
            inline else => |os| if (t.arch == .x86_64) @tagName(os) ++ "-x64" else @tagName(os) ++ "-arm64",
        };
    }

    /// Linux programs are linked statically with musl, so that they start on
    /// every distribution.
    pub fn zig(t: Target) []const u8 {
        return switch (t.arch) {
            inline else => |arch| switch (t.os) {
                .linux => @tagName(arch) ++ "-linux-musl",
                .macos => @tagName(arch) ++ "-macos",
                .windows => @tagName(arch) ++ "-windows-gnu",
            },
        };
    }

    pub fn goEnv(t: Target, ctx: *Context) ![]const EnvVar {
        return ctx.arena.dupe(EnvVar, &.{
            .{ .name = "GOOS", .value = if (t.os == .macos) "darwin" else @tagName(t.os) },
            .{ .name = "GOARCH", .value = if (t.arch == .x86_64) "amd64" else "arm64" },
        });
    }

    pub fn dotnet(t: Target) []const u8 {
        return switch (t.os) {
            .linux => if (t.arch == .x86_64) "linux-x64" else "linux-arm64",
            .macos => if (t.arch == .x86_64) "osx-x64" else "osx-arm64",
            .windows => if (t.arch == .x86_64) "win-x64" else "win-arm64",
        };
    }

    /// Null when Rust builds for this system without being told.
    pub fn rust(t: Target, ctx: *Context) Error!?[]const u8 {
        if (t.os != .linux and t.isHost()) return null;
        if (t.os == .macos and builtin.os.tag != .macos)
            return ctx.fail(Exit.usage, "Rust needs Apple's own tools to build for macOS, so that only works on a Mac", .{});
        return switch (t.arch) {
            inline else => |arch| switch (t.os) {
                .linux => @tagName(arch) ++ "-unknown-linux-musl",
                .macos => @tagName(arch) ++ "-apple-darwin",
                .windows => @tagName(arch) ++ if (builtin.os.tag == .windows) "-pc-windows-msvc" else if (arch == .x86_64) "-pc-windows-gnu" else "-pc-windows-gnullvm",
            },
        };
    }

    /// Rust would look for a Linux linker here. The one it ships with will do.
    pub fn rustLinker(t: Target) ?[]const u8 {
        return if (t.os == .linux and (builtin.os.tag != .linux or !t.isHost())) "rust-lld" else null;
    }
};

const Word = union(enum) { os: Os, arch: Arch };

const names = std.StaticStringMap(Word).initComptime([_]struct { []const u8, Word }{
    .{ "linux", .{ .os = .linux } },
    .{ "macos", .{ .os = .macos } },
    .{ "darwin", .{ .os = .macos } },
    .{ "osx", .{ .os = .macos } },
    .{ "windows", .{ .os = .windows } },
    .{ "win", .{ .os = .windows } },
    .{ "x86_64", .{ .arch = .x86_64 } },
    .{ "x64", .{ .arch = .x86_64 } },
    .{ "amd64", .{ .arch = .x86_64 } },
    .{ "aarch64", .{ .arch = .aarch64 } },
    .{ "arm64", .{ .arch = .aarch64 } },
});

/// "linux", "linux-arm64", "aarch64-macos", "windows/amd64". Whatever is left
/// out is the same as on this computer.
pub fn parse(text: []const u8) ?Target {
    var os: ?Os = null;
    var arch: ?Arch = null;
    var lower: [32]u8 = undefined;
    if (text.len > lower.len) return null;
    var words = std.mem.splitAny(u8, std.ascii.lowerString(&lower, text), "-/");
    while (words.next()) |word| switch (names.get(word) orelse return null) {
        .os => |o| if (os == null) {
            os = o;
        } else return null,
        .arch => |a| if (arch == null) {
            arch = a;
        } else return null,
    };
    return .{
        .os = os orelse (Target.host orelse return null).os,
        .arch = arch orelse if (Target.host) |h| h.arch else .x86_64,
    };
}

pub fn fromOption(ctx: *Context, option: ?[]const u8) Error!?Target {
    const text = option orelse return null;
    return parse(text) orelse ctx.fail(Exit.usage, "unknown target '{s}'. Use linux, macos or windows, and add -x64 or -arm64 for a processor other than this computer's", .{text});
}

test parse {
    const expect = std.testing.expectEqual;
    try expect(Target{ .os = .linux, .arch = .aarch64 }, parse("linux-arm64").?);
    try expect(Target{ .os = .macos, .arch = .x86_64 }, parse("x86_64-Darwin").?);
    try expect(Target{ .os = .windows, .arch = .x86_64 }, parse("windows/amd64").?);
    try expect(.linux, parse("linux").?.os);
    for ([_][]const u8{ "", "beos", "linux-", "linux-macos", "x64-arm64", "riscv64gc-unknown-linux-gnu-and-more-text" }) |bad| try expect(null, parse(bad));
}
