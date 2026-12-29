const std = @import("std");
const Sandbox = @import("harness.zig").Sandbox;
const testing = std.testing;

const all_tools = [_][]const u8{ "cargo", "go", "node", "npm", "pnpm", "yarn", "bun", "python", "uv", "poetry", "zig", "cmake", "ctest", "mvn", "gradle", "mix", "elixir", "rebar3", "erl", "java", "javac", "cxx", "dotnet", "php", "composer", "ruby", "bundle", "gem", "make", "just" };

const Case = struct { files: []const [2][]const u8, action: []const u8, args: []const []const u8 = &.{}, want: []const u8, code: u8 = 0 };

const cases = [_]Case{
    .{ .files = &.{ .{ "Cargo.toml", "[package]\nname='a'\n" }, .{ "src/main.rs", "" } }, .action = "build", .want = "fake: [build]" },
    .{ .files = &.{ .{ "Cargo.toml", "[package]\nname='a'\n" }, .{ "src/main.rs", "" } }, .action = "run", .args = &.{ "--", "x" }, .want = "fake: [run] [--] [x]" },
    .{ .files = &.{ .{ "Cargo.toml", "[package]\nname='a'\n" }, .{ "src/lib.rs", "" } }, .action = "run", .want = "is a library", .code = 2 },
    .{ .files = &.{.{ "Cargo.toml", "[package]\nname='a'\n" }}, .action = "test", .args = &.{"--release"}, .want = "fake: [test] [--release]" },
    .{ .files = &.{ .{ "go.mod", "module a\n" }, .{ "main.go", "package main\n" } }, .action = "build", .want = "fake: [build] [.]" },
    .{ .files = &.{ .{ "go.mod", "module a\n" }, .{ "a.go", "package a\n" } }, .action = "build", .want = "fake: [build] [./...]" },
    .{ .files = &.{ .{ "go.mod", "module a\n" }, .{ "cmd/x/main.go", "package main\n" }, .{ "cmd/y/main.go", "package main\n" } }, .action = "run", .want = "Pick one with --bin: x, y", .code = 2 },
    .{ .files = &.{.{ "go.mod", "module a\n" }}, .action = "test", .want = "fake: [test] [./...]" },
    .{ .files = &.{ .{ "package.json", "{\"scripts\":{\"build\":\"x\"}}" }, .{ "package-lock.json", "{}" } }, .action = "build", .args = &.{ "--", "-w" }, .want = "fake: [run] [build] [--] [-w]" },
    .{ .files = &.{ .{ "package.json", "{\"scripts\":{\"dev\":\"x\"}}" }, .{ "pnpm-lock.yaml", "" } }, .action = "run", .args = &.{ "--", "-w" }, .want = "fake: [run] [dev] [-w]" },
    .{ .files = &.{ .{ "package.json", "{}" }, .{ "yarn.lock", "" } }, .action = "deps", .want = "fake: [install]" },
    .{ .files = &.{ .{ "package.json", "{}" }, .{ "package-lock.json", "{}" } }, .action = "deps", .want = "fake: [ci]" },
    .{ .files = &.{.{ "package.json", "{\"scripts\":{\"test\":\"echo \\\"Error: no test specified\\\" && exit 1\"}}" }}, .action = "test", .want = "no test script", .code = 2 },
    .{ .files = &.{ .{ "package.json", "{\"scripts\":{\"build\":\"x\"}}" }, .{ "yarn.lock", "" }, .{ "package-lock.json", "" } }, .action = "build", .want = "has both package-lock.json and yarn.lock", .code = 2 },
    .{ .files = &.{ .{ "package.json", "{\"packageManager\":\"yarn@4\",\"scripts\":{\"build\":\"x\"}}" }, .{ "yarn.lock", "" }, .{ "package-lock.json", "" } }, .action = "build", .want = "fake: [run] [build]" },
    .{ .files = &.{ .{ "pyproject.toml", "[project]\nname='a'\n[project.scripts]\nserve='a:b'\n" }, .{ "uv.lock", "" } }, .action = "run", .want = "fake: [run] [serve]" },
    .{ .files = &.{.{ "pyproject.toml", "[project.scripts]\nserve='a:b'\n[build-system]\nbuild-backend='uv_build'\n" }}, .action = "run", .want = "fake: [run] [serve]" },
    .{ .files = &.{ .{ "pyproject.toml", "[tool.pytest.ini_options]\n" }, .{ "poetry.lock", "" } }, .action = "test", .want = "fake: [run] [python] [-m] [pytest]" },
    .{ .files = &.{ .{ "requirements.txt", "flask\n" }, .{ "app.py", "" } }, .action = "run", .want = "fake: [app.py]" },
    .{ .files = &.{ .{ "requirements.txt", "" }, .{ "tests/test_a.py", "" } }, .action = "test", .want = "fake: [-m] [unittest] [discover] [-s] [tests]" },
    .{ .files = &.{.{ "build.zig", "b.step(\"run\", \"\")" }}, .action = "run", .args = &.{ "--release", "--", "x" }, .want = "fake: [build] [run] [--release=safe] [--] [x]" },
    .{ .files = &.{.{ "build.zig", "" }}, .action = "test", .want = "does not define a \"test\" step", .code = 2 },
    .{ .files = &.{.{ "CMakeLists.txt", "" }}, .action = "test", .want = "fake: [--test-dir] [build] [-C] [Debug]" },
    .{ .files = &.{.{ "pom.xml", "spring-boot-maven-plugin" }}, .action = "run", .want = "fake: [spring-boot:run]" },
    .{ .files = &.{.{ "pom.xml", "exec-maven-plugin" }}, .action = "run", .args = &.{ "--", "a b", "c" }, .want = "fake: [--quiet] [compile] [exec:java] [-Dexec.args='a b' 'c']" },
    .{ .files = &.{.{ "build.gradle.kts", "plugins { application }" }}, .action = "run", .args = &.{ "--", "a b" }, .want = "fake: [run] [--args='a b']" },
    .{ .files = &.{.{ "build.gradle", "id 'application'" }}, .action = "run", .args = &.{ "--", "it's" }, .want = "fake: [run] [--args=\"it's\"]" },
    .{ .files = &.{.{ "mix.exs", "{:phoenix, \"~> 1.7\"}" }}, .action = "run", .want = "fake: [phx.server]" },
    .{ .files = &.{.{ "rebar.config", "" }}, .action = "test", .want = "fake: [eunit]" },
    .{ .files = &.{.{ "mix.exs", "" }}, .action = "build", .args = &.{"-r"}, .want = "fake: [compile]" },
    .{ .files = &.{.{ "A.csproj", "" }}, .action = "build", .args = &.{ "-r", "--", "-v:q" }, .want = "fake: [build] [--configuration] [Release] [-v:q]" },
    .{ .files = &.{.{ "A.csproj", "" }}, .action = "deps", .want = "fake: [restore]\n" },
    .{ .files = &.{.{ "A.csproj", "" }}, .action = "run", .want = "nothing to run", .code = 2 },
    .{ .files = &.{.{ "A.fsproj", "<OutputType>Exe</OutputType>" }}, .action = "run", .args = &.{ "--", "x" }, .want = "fake: [run] [--] [x]" },
    .{ .files = &.{ .{ "A.sln", "\"A\", \"src\\A\\A.csproj\", \"T\", \"T\\T.csproj\"" }, .{ "src/A/A.csproj", "<OutputType>Exe</OutputType>" }, .{ "T/T.csproj", "<OutputType>Exe</OutputType> Microsoft.NET.Test.Sdk" } }, .action = "run", .want = "fake: [run] [--project] [src/A/A.csproj]\n" },
    .{ .files = &.{ .{ "A.sln", "" }, .{ "A.slnx", "" } }, .action = "test", .want = "fake: [test] [A.slnx]" },
    .{ .files = &.{ .{ "A.sln", "" }, .{ "B.sln", "" } }, .action = "test", .want = "has several solutions: A.sln, B.sln", .code = 2 },
    .{ .files = &.{ .{ "A.sln", "" }, .{ "B.sln", "" } }, .action = "test", .args = &.{ "--", "B.sln" }, .want = "fake: [test] [B.sln]" },
    .{ .files = &.{.{ "composer.json", "{\"scripts\":{\"test\":[\"phpunit\"]}}" }}, .action = "test", .args = &.{ "--", "--filter" }, .want = "fake: [run-script] [test] [--] [--filter]" },
    .{ .files = &.{ .{ "composer.json", "{\"require-dev\":{\"phpunit/phpunit\":\"^11\"}}" }, .{ "vendor/bin/phpunit", "" } }, .action = "test", .want = "fake: [vendor/bin/phpunit]" },
    .{ .files = &.{.{ "composer.json", "{\"require-dev\":{\"phpunit/phpunit\":\"^11\"}}" }}, .action = "test", .want = "To install: grynz deps", .code = 127 },
    .{ .files = &.{ .{ "composer.json", "{}" }, .{ "artisan", "" } }, .action = "run", .want = "fake: [artisan] [serve]" },
    .{ .files = &.{.{ "composer.json", "{}" }}, .action = "build", .want = "PHP needs no building", .code = 2 },
    .{ .files = &.{ .{ "Gemfile", "gem 'rspec'" }, .{ "spec/a_spec.rb", "" } }, .action = "test", .want = "fake: [exec] [rspec]" },
    .{ .files = &.{ .{ "Gemfile", "" }, .{ "config/application.rb", "" } }, .action = "run", .want = "fake: [exec] [rails] [server]" },
    .{ .files = &.{ .{ "Gemfile", "" }, .{ "Rakefile", "Minitest::TestTask.create" } }, .action = "test", .want = "fake: [exec] [rake] [test]" },
    .{ .files = &.{ .{ "Gemfile", "" }, .{ "exe/a", "" }, .{ "exe/b", "" } }, .action = "run", .args = &.{ "--bin", "b" }, .want = "fake: [exec] [ruby] [exe/b]" },
    .{ .files = &.{ .{ "Gemfile", "" }, .{ "a.gemspec", "" } }, .action = "build", .want = "fake: [build] [a.gemspec]" },
    .{ .files = &.{.{ "Makefile", "x: y\nbuild test:\n" }}, .action = "build", .args = &.{ "--", "-j4" }, .want = "fake: [build] [-j4]" },
    .{ .files = &.{.{ "Makefile", "prog: a.o\n" }}, .action = "build", .want = "fake:\n" },
    .{ .files = &.{.{ "Makefile", "help:\nprog: a.o\n" }}, .action = "build", .want = "Makefile has no build or all", .code = 2 },
    .{ .files = &.{.{ "Makefile", "install:\n" }}, .action = "deps", .want = "no deps or dependencies", .code = 2 },
    .{ .files = &.{.{ "Makefile", "run:\n" }}, .action = "run", .args = &.{ "--", "x" }, .want = "only accepts variables", .code = 2 },
    .{ .files = &.{.{ "justfile", "test *args:\n" }}, .action = "test", .args = &.{ "--", "a" }, .want = "fake: [test] [a]" },
    // A Makefile beside a real project only fills gaps.
    .{ .files = &.{ .{ "go.mod", "module a\n" }, .{ "Makefile", "test:\n" } }, .action = "test", .want = "fake: [test] [./...]" },
    .{ .files = &.{ .{ "go.mod", "module a\n" }, .{ "Makefile", "test:\n" } }, .action = "test", .args = &.{ "--as", "make" }, .want = "fake: [test]\n" },
    .{ .files = &.{ .{ "pyproject.toml", "" }, .{ "Makefile", "clean:\n" } }, .action = "clean", .want = "fake: [clean]" },
    .{ .files = &.{ .{ "composer.json", "{}" }, .{ "Makefile", "first:\n" } }, .action = "build", .want = "PHP needs no building", .code = 2 },
    .{ .files = &.{.{ "go.mod", "module a\n" }}, .action = "build", .args = &.{"--release"}, .want = "no meaning for Go", .code = 2 },
};

test "every ecosystem maps to its native command" {
    for (cases) |case| {
        const s = try Sandbox.init();
        defer s.deinit();
        try s.fakeTools(&all_tools, "");
        for (case.files) |f| try s.write(f[0], f[1]);
        try s.expect(try std.mem.concat(s.arena.allocator(), []const u8, &.{ &.{case.action}, case.args }), case.code, case.want);
    }
}

test "commands work from subdirectories and run at the project root" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("app/go.mod", "module a\n");
    try s.write("app/deep/er/x.txt", "");
    const result = try s.runIn("app/deep/er", &.{ "test", "--json" });
    try testing.expectEqual(0, result.code);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, result.out, .{});
    defer parsed.deinit();
    const cwd = parsed.value.object.get("steps").?.array.items[0].object.get("cwd").?.string;
    try testing.expectEqualStrings("app", std.fs.path.basename(cwd));
    // Naming a directory without a project must not act on a parent project.
    try s.expect(&.{ "build", "app/deep" }, 2, "there is no project in app/deep");
}

test "several project types in one directory" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("Cargo.toml", "[package]\nname='a'\n");
    try s.write("package.json", "{\"scripts\":{\"build\":\"x\"}}");
    try s.expect(&.{"build"}, 2, "Choose one:");
    try s.expect(&.{ "build", "--as", "node" }, 0, "fake: [run] [build]");
    // Only Cargo can test here, so there is nothing to choose.
    try s.expect(&.{"test"}, 0, "fake: [test]");
    try s.fakeTools(&all_tools, "[project.\".\"]\necosystem = 'cargo'\n");
    try s.expect(&.{"build"}, 0, "fake: [build]");
}

test "mixed directories: dependencies of all, and everything with --all" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("Cargo.toml", "[package]\nname='a'\n");
    try s.write("package.json", "{\"scripts\":{\"build\":\"x\"}}");
    for ([_][]const []const u8{ &.{"deps"}, &.{ "build", "--all" } }, [_][2][]const u8{ .{ "[fetch]", "[install]" }, .{ "[build]", "[run] [build]" } }) |argv, wanted| {
        const result = try s.run(argv);
        try testing.expectEqual(0, result.code);
        for (wanted) |text| _ = try position(result.out, text);
    }
    try s.expect(&.{}, 0, "(--as cargo)");
    // Two builds of the same program are still a choice for the user.
    try s.write("sub/pom.xml", "");
    try s.write("sub/build.gradle", "");
    try s.expect(&.{ "build", "--all" }, 2, "grynz build --as gradle");
}

test "samples, loops and unusual files do not get in the way" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "[project.a]\noutputs = ['dist']\n[project.c]\noutputs = ['dist']\n");
    try s.write("a/go.mod", "module x/a\nrequire x/b v0.0.0\nreplace x/b => ../b\n");
    try s.write("b/go.mod", "module x/b\nrequire x/a v0.0.0\nreplace x/a => ../a\n");
    try s.write("c/package.json", "\xEF\xBB\xBF{\"name\":\"c\",\"scripts\":{\"build\":\"x\"}}");
    try s.write("d/package.json", "{ not json");
    try s.write("a/fixtures/broken/package.json", "{");
    const graph = try s.run(&.{"graph"});
    try testing.expectEqual(0, graph.code);
    _ = try position(graph.err, "ignoring the dependencies of d");
    try testing.expect(std.mem.indexOf(u8, graph.out, "fixtures") == null);
    try s.expect(&.{"doctor"}, 0, "skipping d:");
    // A loop makes the order arbitrary and caching unsafe, but it still builds.
    try s.env.put("FAKE_WRITE", "dist/x");
    for (0..2) |_| try s.expect(&.{ "build", "--all", "a" }, 0, "part of a dependency loop");
    try s.expect(&.{ "build", "--all", "c" }, 0, "1 ok");
    try s.expect(&.{ "build", "--all", "c" }, 0, "1 cached");
}

test "[commands] replaces detection" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "[commands]\nbuild = \"go 'a b' c\"\nrun = ['missing-tool-x']\n");
    try s.expect(&.{ "build", "-n", "--", "d" }, 0, "go \"a b\" c d");
    try s.expect(&.{"run"}, 127, "'missing-tool-x' (from [commands] in grynz.toml) not found");
}

test "doctor compares versions" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("package.json", "{\"engines\":{\"node\":\">=1.2 <2\"}}");
    try s.expect(&.{"doctor"}, 0, "Everything these projects need is installed");
    try s.write("package.json", "{\"engines\":{\"node\":\"^20\"}}");
    try s.expect(&.{"doctor"}, 1, "installs node ^20");
    try s.expect(&.{ "doctor", "--json" }, 1, "\"verdict\": \"wrong_version\"");
}

fn monorepo(s: *Sandbox, extra: []const u8) !void {
    try s.fakeTools(&all_tools, extra);
    try s.write("libs/core/package.json", "{\"name\":\"core\",\"scripts\":{\"build\":\"x\"}}");
    try s.write("libs/core/index.js", "1");
    try s.write("libs/ui/package.json", "{\"name\":\"ui\",\"dependencies\":{\"core\":\"*\"},\"scripts\":{\"build\":\"x\"}}");
    try s.write("apps/web/package.json", "{\"name\":\"web\",\"dependencies\":{\"ui\":\"*\"},\"scripts\":{\"build\":\"x\"}}");
    try s.write("services/api/go.mod", "module api\n");
    try s.write("node_modules/junk/package.json", "{\"name\":\"junk\",\"scripts\":{\"build\":\"x\"}}");
}

fn position(text: []const u8, needle: []const u8) !usize {
    return std.mem.indexOf(u8, text, needle) orelse {
        std.debug.print("missing '{s}' in:\n{s}\n", .{ needle, text });
        return error.TextNotFound;
    };
}

test "graph finds projects and edges, and skips node_modules" {
    const s = try Sandbox.init();
    defer s.deinit();
    try monorepo(s, "");
    const result = try s.run(&.{"graph"});
    try testing.expectEqual(0, result.code);
    _ = try position(result.out, "apps/web Node.js\n  needs libs/ui\n");
    _ = try position(result.out, "libs/ui Node.js\n  needs libs/core\n");
    _ = try position(result.out, "services/api Go\n");
    try testing.expect(std.mem.indexOf(u8, result.out, "junk") == null);
}

test "bare grynz lists the projects of a repository" {
    const s = try Sandbox.init();
    defer s.deinit();
    try monorepo(s, "");
    try s.expect(&.{}, 0, "apps/web Node.js\n  needs libs/ui\n");
    try s.expect(&.{}, 0, "grynz build --all");
}

test "--all runs dependencies first" {
    const s = try Sandbox.init();
    defer s.deinit();
    try monorepo(s, "");
    const result = try s.run(&.{ "build", "--all", "-j", "4" });
    try testing.expectEqual(0, result.code);
    try testing.expect(try position(result.out, "ok libs/core") < try position(result.out, "ok libs/ui"));
    try testing.expect(try position(result.out, "ok libs/ui") < try position(result.out, "ok apps/web"));
    _ = try position(result.out, "build: 4 ok, 0 cached, 0 failed, 0 skipped");
    const part = try s.run(&.{ "build", "--all", "libs/ui" });
    _ = try position(part.out, "build: 2 ok");
}

test "--all keeps stdout and stderr in order" {
    const s = try Sandbox.init();
    defer s.deinit();
    try monorepo(s, "");
    try s.env.put("FAKE_INTERLEAVE", "1");
    const result = try s.run(&.{ "build", "--all" });
    const a = s.arena.allocator();
    var expected: std.ArrayList(u8) = .empty;
    for (0..20) |i| try expected.appendSlice(a, try std.fmt.allocPrint(a, "  line {d}\n", .{i}));
    try testing.expectEqual(4, std.mem.count(u8, result.out, expected.items));
}

test "--all stops dependents after a failure" {
    const s = try Sandbox.init();
    defer s.deinit();
    try monorepo(s, "");
    try s.env.put("FAKE_EXIT", "5");
    const result = try s.run(&.{ "build", "--all", "-j", "1", "--keep-going" });
    try testing.expectEqual(5, result.code);
    _ = try position(result.out, "skipped libs/ui apps/web");
    _ = try position(result.out, "2 failed, 2 skipped");
}

test "graph problems are reported" {
    const s = try Sandbox.init();
    defer s.deinit();
    try monorepo(s, "[project.'libs/core']\ndepends = ['apps/web']\n");
    try s.expect(&.{"graph"}, 1, "depend on each other");
    try monorepo(s, "[project.'libs/core']\ndepends = ['nope']\n");
    try s.expect(&.{"graph"}, 2, "'nope', which is not a project here");
    try monorepo(s, "[project.'libs/typo']\ndepends = []\n");
    try s.expect(&.{"graph"}, 2, "no project in that directory");
}

const caching =
    \\[project."libs/core"]
    \\outputs = ["dist"]
    \\env_keys = ["MODE"]
    \\[project."libs/ui"]
    \\outputs = ["dist"]
    \\
;

test "cache: hits, restores, and invalidates" {
    const s = try Sandbox.init();
    defer s.deinit();
    try monorepo(s, caching);
    try s.env.put("FAKE_WRITE", "dist/out.txt");
    const build = [_][]const u8{ "build", "--all", "libs/ui" };
    try s.expect(&build, 0, "2 ok, 0 cached");
    try s.expect(&build, 0, "0 ok, 2 cached");

    // Deleted and altered outputs come back exactly; stale files go away.
    try s.tmp.dir.deleteTree(testing.io, "libs/core/dist");
    try s.write("libs/ui/dist/out.txt", "tampered");
    try s.write("libs/ui/dist/stale.txt", "x");
    try s.expect(&build, 0, "0 ok, 2 cached");
    try testing.expectEqualStrings("output", try s.read("libs/core/dist/out.txt"));
    try testing.expectEqualStrings("output", try s.read("libs/ui/dist/out.txt"));
    try testing.expect(!s.exists("libs/ui/dist/stale.txt"));

    // A dependency's source change rebuilds its dependents too.
    try s.write("libs/core/index.js", "2");
    try s.expect(&build, 0, "2 ok, 0 cached");
    // Going back to an earlier state is a hit again.
    try s.write("libs/core/index.js", "1");
    try s.expect(&build, 0, "0 ok, 2 cached");

    // Declared environment, tool version and command line are all inputs.
    try s.env.put("MODE", "x");
    try s.expect(&build, 0, "2 ok, 0 cached");
    try s.env.put("FAKE_VERSION", "9.9.9");
    try s.expect(&build, 0, "2 ok, 0 cached");
    try s.expect(&.{ "build", "--all", "libs/ui", "--", "--flag" }, 0, "2 ok, 0 cached");
    try s.expect(&.{ "build", "--all", "libs/ui", "--no-cache" }, 0, "2 ok, 0 cached");
}

test "cache: failures and undeclared outputs are never stored" {
    const s = try Sandbox.init();
    defer s.deinit();
    try monorepo(s, caching);
    const build = [_][]const u8{ "build", "--all", "libs/core" };
    try s.env.put("FAKE_EXIT", "3");
    try s.expect(&build, 3, "1 failed");
    try s.expect(&build, 3, "1 failed");
    _ = s.env.swapRemove("FAKE_EXIT");
    try s.expect(&build, 0, "did not produce 'dist'");
    try s.env.put("FAKE_WRITE", "dist/a.txt");
    try s.expect(&build, 0, "1 ok, 0 cached");
    try s.expect(&build, 0, "0 ok, 1 cached");

    try s.env.put("FAKE_WRITE", "generated.txt");
    try s.write("libs/core/index.js", "3");
    try s.expect(&build, 0, "libs/core/generated.txt changed during the build");
}

test "cache: damaged entries are rebuilt" {
    const s = try Sandbox.init();
    defer s.deinit();
    try monorepo(s, caching);
    try s.env.put("FAKE_WRITE", "dist/out.txt");
    const build = [_][]const u8{ "build", "--all", "libs/core" };
    try s.expect(&build, 0, "1 ok");
    var blobs = try s.tmp.dir.openDir(testing.io, ".home/cache/blobs", .{ .iterate = true });
    defer blobs.close(testing.io);
    var walker = try blobs.walk(testing.allocator);
    defer walker.deinit();
    while (try walker.next(testing.io)) |entry| {
        if (entry.kind == .file) try entry.dir.writeFile(testing.io, .{ .sub_path = entry.basename, .data = "damaged" });
    }
    try s.expect(&build, 0, "1 ok, 0 cached");
    try s.expect(&build, 0, "0 ok, 1 cached");
    try testing.expectEqualStrings("output", try s.read("libs/core/dist/out.txt"));
}

test "cache: outputs outside the project are refused" {
    const s = try Sandbox.init();
    defer s.deinit();
    for ([_][]const u8{ "..", ".", "../ui", "/" }) |path| {
        try monorepo(s, try std.fmt.allocPrint(s.arena.allocator(), "[project.'libs/core']\noutputs = ['{s}']\n", .{path}));
        try s.expect(&.{ "build", "--all", "libs/core" }, 2, "must be a path inside that project");
        try testing.expect(s.exists("libs/ui/package.json"));
    }
}

test "help, completions, cache and toolchain housekeeping" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.expect(&.{"help"}, 0, "--keep-going");
    try s.expect(&.{}, 0, "Usage: grynz");
    for ([_][]const u8{ "bash", "zsh", "fish", "powershell" }) |shell| try s.expect(&.{ "completions", shell }, 0, "toolchain");
    try s.expect(&.{ "completions", "tcsh" }, 2, "which shell?");
    try s.expect(&.{ "cache", "clear" }, 0, "cache cleared");
    try s.expect(&.{"cache"}, 0, "0 files");
    try s.expect(&.{ "toolchain", "install", "cobol" }, 2, "GRYNZ cannot install 'cobol'");
    try s.expect(&.{ "toolchain", "remove", "go" }, 2, "not installed by GRYNZ");
}

test "Makefiles in a repository with several projects" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("Makefile", "build: \n\tmake -C native\n");
    try s.write("api/go.mod", "module api\n");
    try s.write("api/Makefile", "build:\n");
    try s.write("api/certificates/Makefile", "all:\n");
    try s.write("docs/Makefile", "html:\n");
    try s.write("native/Makefile", "all:\n");
    try s.write("native/sub/Makefile", "all:\n");
    // The top one calls the others, docs has nothing to offer, the certificates
    // are an internal matter of api, and sub belongs to native.
    const result = try s.run(&.{"graph"});
    try testing.expectEqual(0, result.code);
    try testing.expectEqualStrings("api Go\nnative Make\n", result.out);
    _ = try position(result.err, "left out the Makefile or justfile in .");
    try s.expect(&.{ "build", "--all" }, 0, "build: 2 ok");
    try s.expect(&.{}, 0, "api Go\n");
    try s.fakeTools(&all_tools, "[project.\"api/certificates\"]\necosystem = 'make'\n");
    try s.expect(&.{ "build", "--all" }, 0, "ok api/certificates");
    try s.fakeTools(&all_tools, "[project.\".\"]\necosystem = 'make'\n");
    // Asked for by name, it also takes care of the Makefiles below it.
    const all = try s.run(&.{ "build", "--all" });
    _ = try position(all.out, "ok . ");
    _ = try position(all.out, "build: 2 ok");
}

test ".NET, PHP and Ruby projects know their dependencies and versions" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("cs/App/App.csproj", "<TargetFramework>net9.0</TargetFramework><ProjectReference Include=\"..\\Lib\\Lib.csproj\" />");
    try s.write("cs/Lib/Lib.csproj", "<TargetFramework>net8.0</TargetFramework>");
    try s.write("php/app/composer.json", "{\"name\":\"x/app\",\"require\":{\"php\":\"^7.4|^8.2\",\"x/lib\":\"*\"}}");
    try s.write("php/lib/composer.json", "{\"name\":\"x/lib\"}");
    try s.write("rb/app/Gemfile", "ruby '~> 3.2'\ngem 'lib', path: '../lib'\n");
    try s.write("rb/lib/Gemfile", "gemspec\n");
    const graph = try s.run(&.{"graph"});
    for ([_][]const u8{ "cs/App .NET\n  needs cs/Lib\n", "php/app PHP\n  needs php/lib\n", "rb/app Ruby\n  needs rb/lib\n" }) |text| _ = try position(graph.out, text);
    const doctor = try s.run(&.{"doctor"});
    try testing.expectEqual(1, doctor.code);
    for ([_][]const u8{ "wants >=9.0 (App.csproj)", "wants ^7.4 || ^8.2 (composer.json)", "wants ~> 3.2 (Gemfile)", "grynz setup   installs dotnet >=9.0" }) |text| _ = try position(doctor.out, text);
    // global.json decides, and any of the installed SDKs may fit.
    try s.write("cs/global.json", "{\"sdk\":{\"version\":\"8.0.204\"}}");
    try s.env.put("FAKE_VERSION", "8.0.210\n10.0.100");
    const again = try s.run(&.{"doctor"});
    _ = try position(again.out, "8.0.210, wants >=8.0.204 <8.0.300 (global.json)");
}

test "building for another system" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&(all_tools ++ [_][]const u8{"rustc"}), "");
    const a = s.arena.allocator();
    for ([_][]const u8{ "a.c", "a.cpp", "a.rs", "a.go", "a.zig", "a.java", "a.py" }) |name| try s.write(name, "");
    const files = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "a.c", "linux-arm64", "[a.c] [-o] [a] [-target] [aarch64-linux-musl]" },
        .{ "a.cpp", "windows-x64", "[a.cpp] [-o] [a.exe] [-target] [x86_64-windows-gnu]" },
        .{ "a.zig", "macos-arm64", "[a.zig] [-femit-bin=a] [-target] [aarch64-macos]" },
        .{ "a.rs", "linux-arm64", "[--target] [aarch64-unknown-linux-musl]" },
        .{ "a.go", "macos-x64", "GOOS=darwin GOARCH=amd64" },
    };
    for (files) |f| {
        const result = try s.run(&.{ "build", f[0], "--target", f[1] });
        errdefer std.debug.print("{s} for {s}:\n{s}{s}\n", .{ f[0], f[1], result.out, result.err });
        try testing.expectEqual(0, result.code);
        const text = try std.mem.concat(a, u8, &.{ result.out, result.err });
        try testing.expect(std.mem.indexOf(u8, text, f[2]) != null);
    }
    try s.expect(&.{ "build", "a.java", "-t", "linux" }, 2, "--target has no meaning for Java files");
    try s.expect(&.{ "build", "a.c", "-t", "beos" }, 2, "unknown target 'beos'");
    try s.expect(&.{ "run", "-t", "linux", "a.c" }, 2, "--target");

    try s.write("rs/Cargo.toml", "[package]\nname='a'\n");
    try s.write("zig/build.zig", "");
    try s.write("zig2/build.zig", "b.standardTargetOptions(.{})");
    try s.write("cc/CMakeLists.txt", "");
    try s.write("cs/a.csproj", "<Project/>");
    try s.write("js/package.json", "{\"scripts\":{\"build\":\"x\"}}");
    try s.expect(&.{ "build", "rs", "-t", "linux-arm64" }, 0, "fake: [build] [--target] [aarch64-unknown-linux-musl]");
    try s.expect(&.{ "build", "zig", "-t", "linux" }, 2, "does not offer a choice of target");
    try s.expect(&.{ "build", "zig2", "-t", "linux-x64" }, 0, "fake: [build] [-Dtarget=x86_64-linux-musl]");
    try s.expect(&.{ "build", "cs", "-t", "windows-arm64" }, 0, "[--runtime] [win-arm64]");
    try s.expect(&.{ "build", "js", "-t", "linux" }, 2, "--target has no meaning for Node.js projects");
    try s.expect(&.{ "build", "cc", "-t", "macos-arm64" }, 0, "[-B] [build/macos-arm64]");
    // Projects for one computer and for another are cleaned alike.
    try s.write("cc/build/macos-arm64/CMakeCache.txt", "");
    try s.expect(&.{ "clean", "cc" }, 0, "");
    try testing.expect(!s.exists("cc/build"));
    try s.expect(&.{ "build", "--all", "-n", "-t", "linux" }, 0, " run build\n");

    try s.write("rs/.cargo/config.toml", "[target.aarch64-unknown-linux-musl]\nlinker = 'mine'\n");
    const own = try s.run(&.{ "build", "rs", "-n", "-t", "linux-arm64" });
    try testing.expect(std.mem.indexOf(u8, own.out, "LINKER") == null);
    try s.write("own/grynz.toml", "[commands]\nbuild = \"cargo x\"\n");
    try s.write("own/Cargo.toml", "");
    try s.expect(&.{ "build", "own", "-t", "linux" }, 2, "--target cannot reach the compiler");
}

test "CMake programs are found through its file API" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("CMakeLists.txt", "");
    try s.expect(&.{"run"}, 1, "CMake did not report what it built");
    try testing.expect(s.exists("build/.cmake/api/v1/query/codemodel-v2"));

    const reply = "build/.cmake/api/v1/reply/";
    const a = s.arena.allocator();
    try s.write(reply ++ "index-1.json", "{\"reply\":{\"codemodel-v2\":{\"jsonFile\":\"old.json\"}}}");
    try s.write(reply ++ "index-2.json", "{\"reply\":{\"codemodel-v2\":{\"jsonFile\":\"m.json\"}}}");
    // Visual Studio describes every configuration, single ones just their own.
    try s.write(reply ++ "m.json", "{\"configurations\":[{\"name\":\"Release\",\"targets\":[{\"jsonFile\":\"none.json\"}]},{\"name\":\"Debug\",\"targets\":[{\"jsonFile\":\"lib.json\"},{\"jsonFile\":\"app.json\"},{\"jsonFile\":\"dep.json\"}]}]}");
    try s.write(reply ++ "lib.json", "{\"name\":\"lib\",\"type\":\"STATIC_LIBRARY\"}");
    const target = "{{\"name\":\"{s}\",\"type\":\"EXECUTABLE\",\"paths\":{{\"source\":\"{s}\"}},\"artifacts\":[{{\"path\":{f}}}]}}";
    const fake = std.json.fmt(s.fake, .{});
    try s.write(reply ++ "app.json", try std.fmt.allocPrint(a, target, .{ "app", ".", fake }));
    try s.write(reply ++ "dep.json", try std.fmt.allocPrint(a, target, .{ "protoc", "build/_deps/protobuf", fake }));
    try s.expect(&.{ "run", "--", "x y" }, 0, "fake: [x y]\n");
    try s.expect(&.{ "run", "--bin", "protoc" }, 0, "[--target] [protoc]\nfake:\n");
    try s.expect(&.{ "run", "--bin", "nope" }, 2, "builds no program called 'nope'");
    try s.write(reply ++ "dep.json", try std.fmt.allocPrint(a, target, .{ "tool", "tools", fake }));
    try s.expect(&.{"run"}, 2, "Pick one with --bin: app, tool");
}

test "a tool stopped by a signal" {
    // Windows has none.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("Cargo.toml", "");
    try s.env.put("FAKE_KILLED", "1");
    for ([_][]const []const u8{ &.{ s.grynz, "build" }, &.{ s.grynz, "build", "--all" } }) |argv| {
        const result = try std.process.run(s.arena.allocator(), std.testing.io, .{ .argv = argv, .cwd = .{ .path = s.root }, .environ_map = &s.env });
        errdefer std.debug.print("{any}\n{s}{s}\n", .{ result.term, result.stdout, result.stderr });
        // Whoever called GRYNZ sees the same end.
        try std.testing.expectEqual(std.posix.SIG.TERM, result.term.signal);
    }
}
