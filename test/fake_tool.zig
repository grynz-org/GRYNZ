//! Stands in for every compiler in the integration tests. It reports how it was
//! called and exits with the status the test asked for.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var buffer: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, arena);
    const self = it.next().?;
    const env = init.environ_map;
    // Tests that need several versions put one in a file beside the program.
    const own = std.Io.Dir.cwd().readFileAlloc(init.io, try std.fmt.allocPrint(arena, "{s}.version", .{self}), arena, .limited(64)) catch null;
    try out.interface.writeAll("fake:");
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "--list-sdks")) {
            try out.interface.print(" version {s}\n", .{own orelse env.get("FAKE_VERSION") orelse "1.2.3"});
            return out.interface.flush();
        }
        try out.interface.print(" [{s}]", .{arg});
    }
    if (own) |v| try out.interface.print(" @{s}", .{v});
    if (env.get("FAKE_ENV")) |name| try out.interface.print(" {s}={s}", .{ name, env.get(name) orelse "(unset)" });
    try out.interface.writeAll("\n");
    // Lets cache tests see whether the tool really ran and what it produced.
    if (env.get("FAKE_WRITE")) |path| {
        if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(init.io, dir);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = env.get("FAKE_DATA") orelse "output" });
    }
    try out.interface.flush();
    if (env.get("FAKE_INTERLEAVE") != null) for (0..20) |i| {
        var line: [16]u8 = undefined;
        const file: std.Io.File = if (i % 2 == 0) .stdout() else .stderr();
        try file.writeStreamingAll(init.io, try std.fmt.bufPrint(&line, "line {d}\n", .{i}));
    };
    if (@import("builtin").os.tag != .windows and env.get("FAKE_KILLED") != null) {
        try std.posix.kill(std.posix.system.getpid(), .TERM);
    }
    if (env.get("FAKE_EXIT")) |code| std.process.exit(try std.fmt.parseInt(u8, code, 10));
}
