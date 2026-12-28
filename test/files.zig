const std = @import("std");
const builtin = @import("builtin");
const Sandbox = @import("harness.zig").Sandbox;
const testing = std.testing;

const all_tools = [_][]const u8{ "cc", "cxx", "rustc", "go", "zig", "java", "javac", "kotlinc", "python", "node", "typescript", "tsc", "erl", "erlc", "elixir", "elixirc", "dotnet", "php", "composer", "ruby", "bundle", "gem", "make", "just" };
const exe = if (builtin.os.tag == .windows) ".exe" else "";

test "the tool's exit status becomes ours" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("a.py", "");
    try s.write("a.c", "");
    try s.expect(&.{ "run", "a.py" }, 0, "fake: [a.py]");
    try s.env.put("FAKE_EXIT", "7");
    try s.expect(&.{ "run", "a.py" }, 7, "fake: [a.py]");
    try s.expect(&.{ "build", "a.c" }, 7, "fake: [a.c]");
    // A failed compile must stop before the program would run.
    try s.expect(&.{ "run", "a.c" }, 7, "fake: [a.c]");
}

test "program arguments arrive untouched" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("a.py", "");
    try s.expect(&.{ "run", "a.py", "x y", "--out", "-n", "", "\"q\"" }, 0, "[a.py] [x y] [--out] [-n] [] [\"q\"]");
    try s.expect(&.{ "run", "a.py", "--", "--help" }, 0, "[a.py] [--help]");
}

test "build commands for every language" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.env.put("FAKE_VERSION", "10.0.100");
    try s.fakeTools(&all_tools, "");
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "a.c", "fake: [a.c] [-o] [a" ++ exe ++ "] [-X]" },
        .{ "a.cpp", "fake: [a.cpp] [-o] [a" ++ exe ++ "] [-X]" },
        .{ "a.rs", "fake: [a.rs] [-o] [a" ++ exe ++ "] [--edition=2021] [-X]" },
        .{ "a.go", "fake: [build] [-o] [a" ++ exe ++ "] [-X] [a.go]" },
        .{ "a.zig", "fake: [build-exe] [a.zig] [-femit-bin=a" ++ exe ++ "] [-X]" },
        .{ "a.java", "fake: [-X] [a.java]" },
        .{ "a.kt", "fake: [a.kt] [-include-runtime] [-d] [a.jar] [-X]" },
        .{ "a.ts", "fake: [a.ts] [-X]" },
        .{ "a.erl", "fake: [-X] [a.erl]" },
        .{ "a.ex", "fake: [-X] [a.ex]" },
        .{ "a.cs", "fake: [build] [a.cs] [--output] [.] [-X]" },
    };
    for (cases) |case| {
        try s.write(case[0], "");
        try s.expect(&.{ "build", case[0], "--", "-X" }, 0, case[1]);
    }
    for ([_][]const u8{ "a.py", "a.js", "a.exs" }) |script| {
        try s.write(script, "");
        try s.expect(&.{ "build", script }, 2, "do not need building");
    }
}

test "--out creates nested directories" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("a.c", "");
    try s.expect(&.{ "build", "a.c", "--out", "x/y/z" }, 0, "[-o]");
    try testing.expect(s.exists("x/y/z"));
    try s.expect(&.{ "build", "a.c", "--out=w", "-n" }, 0, "a.c");
    try testing.expect(!s.exists("w"));
}

test "mistakes are reported with a usage status" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.write("a.c", "");
    try s.write("a.lua", "");
    try s.expect(&.{"frob"}, 2, "unknown command 'frob'");
    try s.expect(&.{"a.c"}, 2, "grynz run a.c");
    try s.expect(&.{"build"}, 2, "no project found");
    try s.expect(&.{ "build", "a.c", "--frob" }, 2, "unknown option '--frob'");
    try s.expect(&.{ "build", "a.c", "--out" }, 2, "--out needs a value");
    try s.expect(&.{ "build", "a.c", "--entry", "x" }, 2, "does not apply");
    try s.expect(&.{ "run", "a.lua" }, 2, "Supported:");
    try s.expect(&.{ "run", "gone.py" }, 1, "no such file: gone.py");
}

test "a missing tool names the tool and exits 127" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.write("a.kt", "");
    try s.env.put("PATH", s.root);
    try s.expect(&.{ "run", "a.kt" }, 127, "Kotlin compiler not found");
    try s.write("grynz.toml", "[tools]\nkotlinc = 'nope'\n");
    try s.expect(&.{ "run", "a.kt" }, 127, "set for 'kotlinc' under [tools]");
}

test "configuration: flags, env and profiles" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools,
        \\[env]
        \\MODE = "base"
        \\[flags]
        \\c = ["-Wall"]
        \\[profile.ci.env]
        \\MODE = "ci"
        \\[profile.ci.flags]
        \\c = "-Werror"
    );
    try s.write("sub/a.c", "");
    try s.env.put("FAKE_ENV", "MODE");
    const plain = try s.runIn("sub", &.{ "build", "a.c" });
    try testing.expect(std.mem.indexOf(u8, plain.out, "[-Wall] MODE=base") != null);
    const ci = try s.runIn("sub", &.{ "build", "a.c", "-p", "ci" });
    try testing.expect(std.mem.indexOf(u8, ci.out, "[-Wall] [-Werror] MODE=ci") != null);
    try s.expect(&.{ "build", "sub/a.c", "-p", "nope" }, 2, "no [profile.nope]");
}

test "configuration mistakes are not ignored" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.write("a.c", "");
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "[tool]\ncc = 'x'\n", "unknown table [tool]" },
        .{ "[tools]\ncc = 3\n", "must be a string or an array" },
        .{ "[env]\nA = 1\n", "must be a string" },
        .{ "[tools]\ncc = \n", "grynz.toml:2:" },
        .{ "[project.x]\ndepend = []\n", "unknown or invalid key 'depend'" },
    };
    for (cases) |case| {
        try s.write("grynz.toml", case[0]);
        try s.expect(&.{ "build", "a.c" }, 2, case[1]);
    }
}

test "--dry-run and --json run nothing" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("a.c", "");
    const dry = try s.run(&.{ "run", "-n", "a.c", "arg" });
    try testing.expectEqual(0, dry.code);
    try testing.expect(std.mem.indexOf(u8, dry.out, "fake:") == null);
    const json = try s.run(&.{ "build", "a.c", "--json" });
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json.out, .{});
    defer parsed.deinit();
    const step = parsed.value.object.get("steps").?.array.items[0].object;
    try testing.expectEqualStrings("a.c", step.get("argv").?.array.items[1].string);
    try testing.expect(step.get("tool_found").?.bool);
}

test "C#, PHP and Ruby files" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    for ([_][]const u8{ "a.cs", "a.php", "a.rb" }) |name| try s.write(name, "");
    try s.env.put("FAKE_VERSION", "10.0.100");
    try s.expect(&.{ "run", "a.cs", "-x", "y z" }, 0, "fake: [run] [--file] [a.cs] [--] [-x] [y z]");
    try s.expect(&.{ "run", "--release", "a.cs" }, 0, "[a.cs] [--configuration] [Release] [--]");
    try s.expect(&.{ "run", "a.php", "x" }, 0, "fake: [a.php] [x]");
    try s.expect(&.{ "run", "a.rb", "x" }, 0, "fake: [a.rb] [x]");
    try s.expect(&.{ "build", "a.rb" }, 2, "do not need building");
    try s.env.put("FAKE_VERSION", "8.0.400");
    try s.expect(&.{ "run", "a.cs" }, 1, "needs the .NET 10 SDK or newer, and the newest here is 8.0.400");
}
