const std = @import("std");
const builtin = @import("builtin");
const app = @import("app.zig");
const process = @import("process.zig");
const toolchain = @import("toolchain.zig");
const Context = @import("context.zig").Context;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    var err = std.Io.File.stderr().writerStreaming(io, &err_buffer);

    var argv: std.ArrayList([]const u8) = .empty;
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, arena);
    _ = it.next();
    while (it.next()) |arg| try argv.append(arena, arg);

    var ctx: Context = .{
        .arena = arena,
        .io = io,
        .env = init.environ_map,
        .cwd = try std.process.currentPathAlloc(io, arena),
        .home = try homeDir(arena, init.environ_map),
        .out = &out.interface,
        .err = &err.interface,
        .color = wantsColor(io, init.environ_map),
    };

    try toolchain.load(&ctx);
    process.interrupts.install();
    process.job.install();
    const status = app.main(&ctx, argv.items) catch |e| status: {
        if (e == error.OutOfMemory) ctx.failure = .{ .code = 1, .message = "out of memory" };
        const failure = ctx.failure orelse return e;
        ctx.out.flush() catch {};
        ctx.err.print("{s} {s}\n", .{ ctx.style(.red, "error:"), failure.message }) catch {};
        break :status process.Status{ .code = failure.code };
    };
    ctx.out.flush() catch {};
    ctx.err.flush() catch {};
    process.job.release();
    status.exit();
}

/// GRYNZ_HOME, or the platform's usual place for per-user application data.
fn homeDir(arena: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("GRYNZ_HOME")) |dir| if (std.fs.path.isAbsolute(dir)) return std.fs.path.resolve(arena, &.{dir});
    if (builtin.os.tag == .windows) {
        if (env.get("LOCALAPPDATA")) |dir| return std.fs.path.join(arena, &.{ dir, "grynz" });
    } else {
        if (env.get("XDG_DATA_HOME")) |dir| if (std.fs.path.isAbsolute(dir)) return std.fs.path.join(arena, &.{ dir, "grynz" });
        if (env.get("HOME")) |dir| return std.fs.path.join(arena, &.{ dir, ".local", "share", "grynz" });
    }
    return error.NoHomeDirectory;
}

fn wantsColor(io: std.Io, env: *const std.process.Environ.Map) bool {
    if (env.get("NO_COLOR")) |v| if (v.len > 0) return false;
    if (env.get("CLICOLOR_FORCE")) |v| if (!std.mem.eql(u8, v, "0")) return true;
    // Escape codes go to both streams, so both must be terminals.
    for ([_]std.Io.File{ .stderr(), .stdout() }) |file| {
        if (!(file.supportsAnsiEscapeCodes(io) catch false)) {
            file.enableAnsiEscapeCodes(io) catch return false;
        }
    }
    return true;
}

test {
    _ = app;
    _ = @import("target.zig");
    _ = @import("upgrade.zig");
    _ = @import("completions.zig");
    _ = @import("toml.zig");
    _ = @import("version.zig");
    _ = @import("plan.zig");
    _ = toolchain;
    _ = @import("languages/java.zig");
    _ = @import("ecosystems/go.zig");
    _ = @import("ecosystems/mix.zig");
    _ = @import("ecosystems/maven.zig");
    _ = @import("ecosystems/node.zig");
    _ = @import("changes.zig");
    _ = @import("ecosystems/gradle.zig");
    _ = @import("ecosystems/zig.zig");
    _ = @import("ecosystems/dotnet.zig");
    _ = @import("ecosystems/composer.zig");
    _ = @import("ecosystems/bundler.zig");
    _ = @import("ecosystems/make.zig");
}
