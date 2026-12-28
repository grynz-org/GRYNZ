//! `grynz upgrade`, against a server inside the test.

const std = @import("std");
const builtin = @import("builtin");
const paths = @import("paths");
const Sandbox = @import("harness.zig").Sandbox;
const testing = std.testing;
const io = testing.io;

const windows = builtin.os.tag == .windows;
const exe = if (windows) ".exe" else "";
const ending = if (windows) ".zip" else ".tar.gz";

/// Answers "/list" with `list`, and anything else with `file`.
const Server = struct {
    listener: std.Io.net.Server,
    list: []const u8 = "",
    file: []const u8 = "",

    fn serve(server: *Server) void {
        while (true) {
            var stream = server.listener.accept(io) catch return;
            defer stream.close(io);
            server.answer(stream) catch {};
        }
    }

    fn answer(server: *Server, stream: std.Io.net.Stream) !void {
        var in: [4096]u8 = undefined;
        var out: [4096]u8 = undefined;
        var reader = stream.reader(io, &in);
        var writer = stream.writer(io, &out);
        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        const body = if (std.mem.eql(u8, request.head.target, "/list")) server.list else server.file;
        try request.respond(body, .{ .keep_alive = false });
    }
};

/// A release archive whose grynz is the fake tool, packed by the system's tar.
fn archive(s: *Sandbox, name: []const u8) ![]const u8 {
    const a = s.arena.allocator();
    try s.tmp.dir.createDirPath(io, name);
    const program = try std.fmt.allocPrint(a, "{s}/grynz{s}", .{ name, exe });
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), paths.fake, s.tmp.dir, program, io, .{});
    const file = try std.fmt.allocPrint(a, "{s}{s}", .{ name, ending });
    // Only the tar that comes with Windows can write zip files.
    const tar = if (windows) try std.fs.path.join(a, &.{ s.env.get("SystemRoot").?, "System32", "tar.exe" }) else "tar";
    const result = try std.process.run(a, io, .{
        .argv = &.{ tar, if (windows) "-acf" else "-czf", file, name },
        .cwd = .{ .path = s.root },
        .environ_map = &s.env,
    });
    try testing.expectEqualStrings("", result.stderr);
    return s.tmp.dir.readFileAlloc(io, file, a, .limited(64 << 20));
}

fn listing(s: *Sandbox, port: u16, name: []const u8, checksum: []const u8) ![]const u8 {
    return std.fmt.allocPrint(s.arena.allocator(),
        \\[{{"tag_name":"v0.1.0","assets":[]}},
        \\ {{"tag_name":"v99.1.0","draft":true,"assets":[]}},
        \\ {{"tag_name":"v99.0.0","draft":false,"assets":[
        \\   {{"name":"{s}{s}","digest":"sha256:{s}","browser_download_url":"http://127.0.0.1:{d}/file"}}]}},
        \\ {{"tag_name":"v98.0.0","assets":[]}}]
    , .{ name, ending, checksum, port });
}

test "upgrade replaces the program, but only with one that is right" {
    const s = try Sandbox.init();
    defer s.deinit();
    const a = s.arena.allocator();
    const own = try std.fmt.allocPrint(a, "bin/grynz{s}", .{exe});
    try s.tmp.dir.createDirPath(io, "bin");
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), paths.grynz, s.tmp.dir, own, io, .{});
    const original = try s.tmp.dir.readFileAlloc(io, own, a, .limited(256 << 20));

    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    // Lives until the process ends, like the thread that uses it.
    const server = try std.heap.page_allocator.create(Server);
    server.* = .{ .listener = try address.listen(io, .{}) };
    const port = server.listener.socket.address.getPort();
    const name = try std.fmt.allocPrint(a, "grynz-99.0.0-{t}-{t}", .{ builtin.cpu.arch, builtin.os.tag });
    server.file = try std.heap.page_allocator.dupe(u8, try archive(s, name));
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(server.file, &sum, .{});
    const good = try std.heap.page_allocator.dupe(u8, try listing(s, port, name, &std.fmt.bytesToHex(sum, .lower)));
    const bad = try std.heap.page_allocator.dupe(u8, try listing(s, port, name, &@as([64]u8, @splat('0'))));
    server.list = bad;
    (try std.Thread.spawn(.{}, Server.serve, .{server})).detach();

    try s.env.put("GRYNZ_RELEASES", "http://example.com/list");
    try upgrade(s, own, &.{}, 2, "must be an https:// address");
    try s.env.put("GRYNZ_RELEASES", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/list", .{port}));
    try upgrade(s, own, &.{"--check"}, 0, "grynz 99.0.0 is available");
    try upgrade(s, own, &.{}, 1, "does not match its published checksum");
    server.list = good;
    // The fake tool now claims to be some other version.
    try s.env.put("FAKE_VERSION", "1.0.0");
    try upgrade(s, own, &.{}, 1, "does not run on this computer");
    try testing.expectEqualSlices(u8, original, try s.tmp.dir.readFileAlloc(io, own, a, .limited(256 << 20)));

    try s.env.put("FAKE_VERSION", "99.0.0");
    try upgrade(s, own, &.{}, 0, "grynz 99.0.0 is now installed");
    try upgrade(s, own, &.{"hello"}, 0, "fake: [upgrade] [hello]");
    try testing.expect(!s.exists(try std.fmt.allocPrint(a, "{s}.new", .{own})));
}

fn upgrade(s: *Sandbox, program: []const u8, args: []const []const u8, code: u8, needle: []const u8) !void {
    const a = s.arena.allocator();
    const result = try std.process.run(a, io, .{
        .argv = try std.mem.concat(a, []const u8, &.{ &.{ try std.fs.path.join(a, &.{ s.root, program }), "upgrade" }, args }),
        .cwd = .{ .path = s.root },
        .environ_map = &s.env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
    });
    errdefer std.debug.print("upgrade {f}: {any}\nstdout: {s}\nstderr: {s}\n", .{ std.json.fmt(args, .{}), result.term, result.stdout, result.stderr });
    try testing.expectEqual(std.process.Child.Term{ .exited = code }, result.term);
    try testing.expect(std.mem.indexOf(u8, result.stdout, needle) != null or std.mem.indexOf(u8, result.stderr, needle) != null);
}
