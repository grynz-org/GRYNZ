const std = @import("std");
const paths = @import("paths");
const testing = std.testing;
const io = testing.io;

pub const Result = struct {
    code: u8,
    out: []const u8,
    err: []const u8,
};

/// A throwaway directory with a grynz.toml that maps tools to the fake one.
pub const Sandbox = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8 = "",
    /// The programs under test. The build may name them relative to its own
    /// directory, but tests run them from other places.
    grynz: []const u8 = "",
    fake: []const u8 = "",
    env: std.process.Environ.Map,

    pub fn init() !*Sandbox {
        const s = try testing.allocator.create(Sandbox);
        s.* = .{
            .tmp = testing.tmpDir(.{}),
            .arena = .init(testing.allocator),
            .env = try testing.environ.createMap(testing.allocator),
        };
        const a = s.arena.allocator();
        s.root = try s.tmp.dir.realPathFileAlloc(io, ".", a);
        s.grynz = try std.Io.Dir.cwd().realPathFileAlloc(io, paths.grynz, a);
        s.fake = try std.Io.Dir.cwd().realPathFileAlloc(io, paths.fake, a);
        try s.env.put("GRYNZ_HOME", try std.fs.path.join(a, &.{ s.root, ".home" }));
        try s.env.put("NO_COLOR", "1");
        // Marks the edge of the "repository" so the search for manifests and
        // grynz.toml never reaches GRYNZ's own checkout.
        try s.write(".git/HEAD", "ref: refs/heads/main\n");
        // With these it is an empty repository to git as well.
        for ([_][]const u8{ ".git/objects", ".git/refs" }) |dir| try s.tmp.dir.createDirPath(io, dir);
        return s;
    }

    pub fn deinit(s: *Sandbox) void {
        s.env.deinit();
        s.arena.deinit();
        s.tmp.cleanup();
        testing.allocator.destroy(s);
    }

    pub fn write(s: *Sandbox, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| try s.tmp.dir.createDirPath(io, dir);
        try s.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    pub fn exists(s: *Sandbox, path: []const u8) bool {
        s.tmp.dir.access(io, path, .{}) catch return false;
        return true;
    }

    pub fn read(s: *Sandbox, path: []const u8) ![]const u8 {
        return s.tmp.dir.readFileAlloc(io, path, s.arena.allocator(), .limited(1 << 20));
    }

    /// Points the named tools at the fake tool. `extra` is appended verbatim.
    pub fn fakeTools(s: *Sandbox, names: []const []const u8, extra: []const u8) !void {
        var w: std.Io.Writer.Allocating = .init(s.arena.allocator());
        try w.writer.writeAll("[tools]\n");
        for (names) |name| try w.writer.print("{s} = '{s}'\n", .{ name, s.fake });
        try w.writer.writeAll(extra);
        try s.write("grynz.toml", w.written());
    }

    pub fn run(s: *Sandbox, argv: []const []const u8) !Result {
        return s.runIn(".", argv);
    }

    pub fn runIn(s: *Sandbox, dir: []const u8, argv: []const []const u8) !Result {
        const a = s.arena.allocator();
        const result = try std.process.run(a, io, .{
            .argv = try std.mem.concat(a, []const u8, &.{ &.{s.grynz}, argv }),
            .cwd = .{ .path = try std.fs.path.join(a, &.{ s.root, dir }) },
            .environ_map = &s.env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
        });
        return .{ .code = result.term.exited, .out = result.stdout, .err = result.stderr };
    }

    pub fn expect(s: *Sandbox, argv: []const []const u8, code: u8, needle: []const u8) !void {
        const result = try s.run(argv);
        errdefer std.debug.print("grynz {f}\nexit {d}, wanted {d}\nwanted text: {s}\nstdout: {s}\nstderr: {s}\n", .{
            std.json.fmt(argv, .{}), result.code, code, needle, result.out, result.err,
        });
        try testing.expectEqual(code, result.code);
        if (std.mem.indexOf(u8, result.out, needle) == null and std.mem.indexOf(u8, result.err, needle) == null) {
            return error.TextNotFound;
        }
    }
};
