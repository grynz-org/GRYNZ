//! Per-project toolchain versions and `grynz setup`, without the network.

const std = @import("std");
const builtin = @import("builtin");
const paths = @import("paths");
const Sandbox = @import("harness.zig").Sandbox;
const testing = std.testing;
const io = testing.io;

const exe = if (builtin.os.tag == .windows) ".exe" else "";

/// A copy of the fake tool that reports its own version.
fn program(s: *Sandbox, dir: []const u8, name: []const u8, version: []const u8) !void {
    const a = s.arena.allocator();
    const path = try std.fmt.allocPrint(a, "{s}/{s}{s}", .{ dir, name, exe });
    try s.tmp.dir.createDirPath(io, dir);
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), paths.fake, s.tmp.dir, path, io, .{});
    try s.write(try std.fmt.allocPrint(a, "{s}.version", .{path}), version);
}

fn installed(s: *Sandbox, version: []const u8) !void {
    const inner = if (builtin.os.tag == .windows) "" else "/bin";
    const dir = try std.fmt.allocPrint(s.arena.allocator(), ".home/toolchains/node/{s}{s}", .{ version, inner });
    try program(s, dir, "node", version);
}

/// Node 24 is the system's own; GRYNZ installed 20 and 22.
fn machine(s: *Sandbox) !void {
    try program(s, "system", "node", "24.1.0");
    try s.env.put("PATH", try std.fs.path.join(s.arena.allocator(), &.{ s.root, "system" }));
    try installed(s, "20.5.0");
    try installed(s, "22.3.0");
}

fn project(s: *Sandbox, dir: []const u8, engines: []const u8) !void {
    const a = s.arena.allocator();
    try s.write(try std.fmt.allocPrint(a, "{s}/package.json", .{dir}), try std.fmt.allocPrint(a,
        \\{{"name":"{s}","main":"main.js","engines":{{"node":"{s}"}},"scripts":{{"x":"y"}}}}
    , .{ dir, engines }));
    try s.write(try std.fmt.allocPrint(a, "{s}/main.js", .{dir}), "");
}

fn uses(s: *Sandbox, target: []const u8, version: []const u8) !void {
    try s.expect(&.{ "run", target }, 0, try std.fmt.allocPrint(s.arena.allocator(), "@{s}", .{version}));
}

test "each project gets the version it asks for" {
    const s = try Sandbox.init();
    defer s.deinit();
    try machine(s);
    try project(s, "a", "^20");
    try project(s, "b", "22.x");
    try project(s, "c", ">=18");
    try project(s, "d", "^18");
    try uses(s, "a", "20.5.0");
    try uses(s, "b", "22.3.0");
    // The system's version fits, so installing others changed nothing here.
    try uses(s, "c", "24.1.0");
    try uses(s, "d", "24.1.0");
    // A single file inside a project counts as part of it.
    try uses(s, "a/main.js", "20.5.0");
    // The default comes first when it fits, and is ignored when it does not.
    try s.write(".home/toolchains/node/current", "22.3.0");
    try uses(s, "c", "22.3.0");
    try uses(s, "a", "20.5.0");
    // Nothing fits "^18", so the default is as good as any.
    try uses(s, "d", "22.3.0");
}

test "version files" {
    const s = try Sandbox.init();
    defer s.deinit();
    try machine(s);
    try s.write("web/package.json", "{\"main\":\"main.js\"}");
    try s.write("web/main.js", "");
    try uses(s, "web", "24.1.0");
    try s.write("mise.toml", "[tools]\nnode = \"22\"\n");
    try uses(s, "web", "22.3.0");
    try s.write(".tool-versions", "# comment\npython 3.12.1\nnodejs 20.5.0\n");
    try uses(s, "web", "20.5.0");
    // At the top of the repository, and by release name.
    try s.write(".nvmrc", "lts/jod\n");
    try uses(s, "web", "22.3.0");
    try s.write(".nvmrc", "lts/*\n");
    try s.write(".tool-versions", "nodejs latest\n");
    try s.write("mise.toml", "");
    try uses(s, "web", "24.1.0");
    try s.write("grynz.toml", "[toolchains]\nnode = \"20\"\n");
    try s.write(".nvmrc", "22\n");
    try uses(s, "web", "20.5.0");
    try s.write("grynz.toml", "[toolchains]\nnoed = \"20\"\n");
    try s.expect(&.{"doctor"}, 2, "unknown name 'noed'");
}

test "projects with different versions run side by side" {
    const s = try Sandbox.init();
    defer s.deinit();
    try machine(s);
    try s.write("grynz.toml", try std.fmt.allocPrint(s.arena.allocator(), "[tools]\nnpm = '{s}'\n", .{paths.fake}));
    for ([_][2][]const u8{ .{ "a", "^20" }, .{ "b", "^22" }, .{ "c", "*" } }) |p| {
        try s.write(try std.fmt.allocPrint(s.arena.allocator(), "{s}/package.json", .{p[0]}), try std.fmt.allocPrint(s.arena.allocator(),
            \\{{"engines":{{"node":"{s}"}},"scripts":{{"build":"x"}}}}
        , .{p[1]}));
    }
    // The child's PATH has to lead to the right Node.js too.
    try s.env.put("FAKE_ENV", "PATH");
    const result = try s.run(&.{ "build", "--all" });
    try testing.expectEqual(0, result.code);
    for ([_][]const u8{ "20.5.0", "22.3.0" }) |v| try testing.expectEqual(1, std.mem.count(u8, result.out, v));
}

test "doctor and setup agree on what is wrong" {
    const s = try Sandbox.init();
    defer s.deinit();
    try machine(s);
    try project(s, "a", "^20");
    try project(s, "old", "^16");
    try s.write("ex/mix.exs", "elixir: \"~> 1.15\"");
    try s.write("grynz.toml", try std.fmt.allocPrint(s.arena.allocator(), "[tools]\nnpm = '{s}'\n", .{paths.fake}));
    const report = try s.run(&.{"doctor"});
    try testing.expectEqual(1, report.code);
    try testing.expect(std.mem.indexOf(u8, report.out, "node 20.5.0, wants ^20") != null);
    try testing.expect(std.mem.indexOf(u8, report.out, "installs node ^16\n") != null);

    const plan = try s.run(&.{ "setup", "--dry-run" });
    try testing.expectEqual(0, plan.code);
    try testing.expect(std.mem.indexOf(u8, plan.out, "install node ^16 (package.json engines)") != null);
    try testing.expect(std.mem.indexOf(u8, plan.out, "by hand ex: Elixir") != null);
    try testing.expect(std.mem.indexOf(u8, plan.out, "\na: ") != null);
    // Limited to one healthy project, there is nothing to install.
    try s.expect(&.{ "setup", "a" }, 0, "deps: 1 ok");
    try s.expect(&.{ "setup", "ex" }, 127, "some tools are missing");
    // What can be done is done, even though Elixir is missing.
    const partial = try s.run(&.{ "setup", "a", "ex" });
    try testing.expectEqual(127, partial.code);
    try testing.expect(std.mem.indexOf(u8, partial.out, "ok a ") != null);
    try testing.expect(std.mem.indexOf(u8, partial.out, "skipped ex") != null);
}

test "toolchain list and remove" {
    const s = try Sandbox.init();
    defer s.deinit();
    try machine(s);
    try s.expect(&.{ "toolchain", "list" }, 0, "node 22.3.0 20.5.0\n");
    try s.write(".home/toolchains/node/current", "20.5.0");
    try s.expect(&.{ "toolchain", "list" }, 0, "node 22.3.0 20.5.0*\n");
    try s.expect(&.{ "toolchain", "remove", "node@20.5.0" }, 0, "now using node 22.3.0");
    try s.expect(&.{ "toolchain", "remove", "node" }, 0, "removed node 22.3.0");
    try testing.expect(!s.exists(".home/toolchains/node"));
}
