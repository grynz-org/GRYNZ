//! `grynz new`.

const std = @import("std");
const Sandbox = @import("harness.zig").Sandbox;
const testing = std.testing;

const all_tools = [_][]const u8{ "cargo", "go", "npm", "uv", "zig", "gradle", "mix", "rebar3", "dotnet", "node", "java", "mvn" };

test "each language uses its own generator" {
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "rust", "app", "--", "--lib" }, "fake: [new] [app] [--lib]\n" },
        .{ &.{ "c#", "app" }, "fake: [new] [console] [--output] [app]\nfake: [new] [gitignore] [--output] [app]\n" },
        .{ &.{ "elixir", "My-App" }, "fake: [new] [My-App] [--app] [my_app]\n" },
        .{ &.{ "erlang", "app" }, "fake: [new] [app] [app]\n" },
        .{ &.{ "zig", "app" }, "fake: [init]\n" },
        .{ &.{ "go", "app" }, "fake: [mod] [init] [app]\n" },
        .{ &.{ "python", "app" }, "fake: [init] [app]\n" },
        .{ &.{ "kotlin", "app" }, "[--type] [kotlin-application]" },
        .{ &.{ "ts", "App" }, "fake: [install] [--save-dev] [typescript] [@types/node]\n" },
    };
    for (cases) |case| {
        const s = try Sandbox.init();
        defer s.deinit();
        try s.fakeTools(&all_tools, "");
        try s.expect(try std.mem.concat(s.arena.allocator(), []const u8, &.{ &.{"new"}, case[0] }), 0, case[1]);
    }
}

test "a new project can be run, and nothing is overwritten" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.expect(&.{ "new", "js", "sub/App", "-n" }, 0, "package.json");
    try testing.expect(!s.exists("sub"));
    try s.expect(&.{ "new", "js", "sub/App" }, 0, "cd sub/App");
    try testing.expect(std.mem.indexOf(u8, try s.read("sub/App/package.json"), "\"name\": \"app\"") != null);
    try testing.expect(std.mem.indexOf(u8, try s.read("sub/App/src/index.js"), "greet(\"App\")") != null);
    try testing.expect(std.mem.indexOf(u8, try s.read("sub/App/src/greet.js"), "${name}") != null);
    try s.expect(&.{ "run", "sub/App" }, 0, "fake: [run] [start]");
    try s.expect(&.{ "new", "rust", "sub" }, 2, "is not empty, so nothing was changed");
    try s.expect(&.{ "new", "java", "j" }, 0, "Created j.");
    try s.expect(&.{ "run", "j" }, 0, "fake: [--quiet] [compile] [exec:java]");
    // Generators differ in what they accept as an empty directory.
    for ([_][]const u8{ "e1", "e2", "a b" }) |dir| try s.tmp.dir.createDirPath(testing.io, dir);
    try s.expect(&.{ "new", "rust", "e1" }, 0, "fake: [init] [e1]\n");
    try s.expect(&.{ "new", "elixir", "e2" }, 0, "fake: [new] [.] [--app] [e2]\n");
    try s.expect(&.{ "new", "c", "a b/x" }, 0, "Created x.  Next:  cd \"a b/x\"  and  grynz run");
    const here = try s.runIn("a b", &.{ "new", "c", "../e1" });
    try testing.expectEqual(0, here.code);
    // A failing generator must not be reported as a success.
    try s.env.put("FAKE_EXIT", "3");
    const result = try s.run(&.{ "new", "rust", "x" });
    try testing.expectEqual(3, result.code);
    try testing.expect(std.mem.indexOf(u8, result.out, "Created") == null);
}

test "mistakes with new" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.expect(&.{"new"}, 0, "typescript");
    try s.expect(&.{ "new", "cobol", "x" }, 2, "cannot start a 'cobol' project");
    try s.expect(&.{ "new", "rust" }, 2, "grynz new rust hello");
    try s.expect(&.{ "new", "rust", "1 x" }, 2, "does not work as a project name");
    try s.expect(&.{ "new", "erlang", "a-b" }, 2, "a name like 'a_b'");
    try s.expect(&.{ "new", "c", "x", "--", "y" }, 2, "no tool to give arguments to");
}
