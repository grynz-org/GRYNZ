const std = @import("std");
const paths = @import("paths");
const Sandbox = @import("harness.zig").Sandbox;
const testing = std.testing;
const io = testing.io;

fn waitFor(s: *Sandbox, count: usize) ![]const u8 {
    var tries: usize = 0;
    while (true) : (tries += 1) {
        const text = try s.read(".home/log.txt");
        if (std.mem.count(u8, text, "fake:") >= count) return text;
        if (tries > 150) {
            std.debug.print("expected {d} runs, log:\n{s}\n", .{ count, text });
            return error.Timeout;
        }
        try std.Io.sleep(io, .fromMilliseconds(100), .awake);
    }
}

test "watch reruns on changes, and only then" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&.{"cargo"}, "");
    try s.write("Cargo.toml", "[package]\nname='a'\n");
    try s.write("src/lib.rs", "1");
    // Written by the command itself; it must not cause an endless loop.
    try s.env.put("FAKE_WRITE", "generated.txt");
    try s.write(".home/log.txt", "");
    const log = try s.tmp.dir.createFile(io, ".home/log.txt", .{});
    defer log.close(io);
    var child = try std.process.spawn(io, .{
        .argv = &.{ paths.grynz, "watch", "build" },
        .cwd = .{ .path = s.root },
        .environ_map = &s.env,
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .ignore,
    });
    defer child.kill(io);
    _ = try waitFor(s, 1);
    try std.Io.sleep(io, .fromMilliseconds(3000), .awake);
    const settled = std.mem.count(u8, try s.read(".home/log.txt"), "fake:");
    try testing.expect(settled == 2);
    // Repeated edits of one file must each count.
    for ([_][]const u8{ "22", "33", "44" }, 1..) |text, i| {
        try s.write("src/lib.rs", text);
        _ = try waitFor(s, settled + i);
        try std.Io.sleep(io, .fromMilliseconds(400), .awake);
    }
    // Same content, or a build directory: nothing to do.
    try s.write("src/lib.rs", "44");
    try s.write("target/debug/x", "ignored");
    try std.Io.sleep(io, .fromMilliseconds(1500), .awake);
    try testing.expectEqual(settled + 3, std.mem.count(u8, try s.read(".home/log.txt"), "fake:"));
}
