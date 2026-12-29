//! lint, fix, fmt, clean and --changed.

const std = @import("std");
const paths = @import("paths");
const Sandbox = @import("harness.zig").Sandbox;
const testing = std.testing;
const io = testing.io;

const all_tools = [_][]const u8{ "cargo", "go", "gofmt", "golangci-lint", "npm", "pnpm", "uv", "poetry", "python", "zig", "cmake", "mvn", "gradle", "mix", "rebar3", "java", "javac", "cxx", "node", "dotnet", "php", "composer", "ruby", "bundle", "gem", "make", "just" };

const Case = struct { files: []const [2][]const u8, argv: []const []const u8, want: []const u8, code: u8 = 0 };

const cases = [_]Case{
    .{ .files = &.{.{ "Cargo.toml", "" }}, .argv = &.{"fmt"}, .want = "fake: [fmt]\n" },
    .{ .files = &.{.{ "Cargo.toml", "" }}, .argv = &.{ "fmt", "--check" }, .want = "fake: [fmt] [--check]" },
    .{ .files = &.{.{ "Cargo.toml", "" }}, .argv = &.{ "lint", "--", "--fix" }, .want = "fake: [clippy] [--all-targets] [--fix]" },
    .{ .files = &.{.{ "Cargo.toml", "" }}, .argv = &.{"clean"}, .want = "fake: [clean]" },
    .{ .files = &.{.{ "go.mod", "module a\n" }}, .argv = &.{"lint"}, .want = "fake: [vet] [./...]" },
    .{ .files = &.{ .{ "go.mod", "module a\n" }, .{ ".golangci.yml", "" } }, .argv = &.{"lint"}, .want = "fake: [run]" },
    // The fake tool prints something, which for gofmt -l means a finding.
    .{ .files = &.{ .{ "go.mod", "module a\n" }, .{ "a.go", "" }, .{ "in/b.go", "" }, .{ "vendor/c.go", "" }, .{ "sub/go.mod", "" } }, .argv = &.{ "fmt", "--check" }, .want = "fake: [-l] [a.go] [in]\n", .code = 1 },
    .{ .files = &.{.{ "package.json", "{\"scripts\":{\"format\":\"prettier --check .\",\"format:fix\":\"prettier -w .\"}}" }}, .argv = &.{"fmt"}, .want = "[run] [format:fix]" },
    .{ .files = &.{.{ "package.json", "{\"scripts\":{\"format\":\"prettier --check .\",\"format:fix\":\"prettier -w .\"}}" }}, .argv = &.{ "fmt", "--check" }, .want = "[run] [format]" },
    // Only a writing script: --check must not run it.
    .{ .files = &.{.{ "package.json", "{\"scripts\":{\"format\":\"mine --write\"}}" }}, .argv = &.{ "fmt", "--check" }, .want = "changes files, and there is none that only checks", .code = 2 },
    .{ .files = &.{.{ "package.json", "{\"devDependencies\":{\"prettier\":\"3\"}}" }}, .argv = &.{"fmt"}, .want = "To install: grynz deps", .code = 127 },
    .{ .files = &.{.{ "package.json", "{\"scripts\":{\"lint\":\"x\"},\"devDependencies\":{\"eslint\":\"9\"}}" }}, .argv = &.{"lint"}, .want = "[run] [lint]" },
    .{ .files = &.{ .{ "pyproject.toml", "[tool.ruff]\n[tool.uv]\n" }, .{ "uv.lock", "name = \"ruff\"\n" } }, .argv = &.{"lint"}, .want = "fake: [run] [ruff] [check] [.]" },
    .{ .files = &.{ .{ "pyproject.toml", "[tool.ruff]\n[tool.uv]\n" }, .{ "uv.lock", "" } }, .argv = &.{ "fmt", "--check" }, .want = "fake: [tool] [run] [ruff] [format] [--check] [.]" },
    .{ .files = &.{ .{ "pyproject.toml", "[tool.ruff]\n[tool.black]\n" }, .{ "poetry.lock", "" } }, .argv = &.{"fmt"}, .want = "fake: [run] [black] [.]" },
    .{ .files = &.{.{ "pyproject.toml", "" }}, .argv = &.{"lint"}, .want = "sets up no linter", .code = 2 },
    .{ .files = &.{.{ "build.zig", "" }}, .argv = &.{ "fmt", "--check" }, .want = "fake: [fmt] [--check] [.]" },
    .{ .files = &.{.{ "build.zig", "" }}, .argv = &.{"clean"}, .want = "already clean" },
    .{ .files = &.{.{ "CMakeLists.txt", "" }}, .argv = &.{"lint"}, .want = "no linter", .code = 2 },
    .{ .files = &.{.{ "pom.xml", "spotless-maven-plugin" }}, .argv = &.{"fmt"}, .want = "fake: [spotless:apply]" },
    .{ .files = &.{.{ "build.gradle", "alias(libs.plugins.detekt)" }}, .argv = &.{"lint"}, .want = "fake: [detekt]" },
    .{ .files = &.{.{ "build.gradle", "spotless { kotlin { ktlint() } }" }}, .argv = &.{"lint"}, .want = "sets up a linter", .code = 2 },
    .{ .files = &.{.{ "package.json", "{\"scripts\":{\"lint\":\"eslint . --fix\"},\"devDependencies\":{\"eslint\":\"9\"}}" }}, .argv = &.{ "lint", "-n" }, .want = "eslint ." },
    .{ .files = &.{.{ "package.json", "{\"scripts\":{\"lint\":\"mine --fix\"}}" }}, .argv = &.{"lint"}, .want = "changes files", .code = 2 },
    .{ .files = &.{.{ "A.csproj", "" }}, .argv = &.{ "fmt", "--check" }, .want = "fake: [format] [--verify-no-changes]" },
    .{ .files = &.{ .{ "A.csproj", "" }, .{ ".config/dotnet-tools.json", "{\"tools\":{\"csharpier\":{\"version\":\"1.0.1\"}}}" } }, .argv = &.{ "fmt", "--check" }, .want = "fake: [csharpier] [check] [.]" },
    .{ .files = &.{ .{ "composer.json", "{\"require-dev\":{\"laravel/pint\":\"*\"}}" }, .{ "vendor/bin/pint", "" } }, .argv = &.{ "fmt", "--check" }, .want = "fake: [vendor/bin/pint] [--test]" },
    // Laravel's "lint" reformats, so PHPStan is asked instead.
    .{ .files = &.{ .{ "composer.json", "{\"scripts\":{\"lint\":\"pint\"}}" }, .{ "phpstan.neon", "" }, .{ "vendor/bin/phpstan", "" } }, .argv = &.{"lint"}, .want = "fake: [vendor/bin/phpstan] [analyse]" },
    .{ .files = &.{ .{ "Gemfile", "" }, .{ ".rubocop.yml", "" } }, .argv = &.{"lint"}, .want = "fake: [exec] [rubocop]\n" },
    .{ .files = &.{ .{ "Gemfile", "" }, .{ ".rubocop.yml", "" } }, .argv = &.{"fmt"}, .want = "fake: [exec] [rubocop] [--fix-layout]" },
    .{ .files = &.{.{ "Makefile", "format-check:\nfmt:\n" }}, .argv = &.{ "fmt", "--check" }, .want = "fake: [format-check]" },
    .{ .files = &.{.{ "mix.exs", "" }}, .argv = &.{ "fmt", "--check" }, .want = "fake: [format] [--check-formatted]" },
    .{ .files = &.{.{ "rebar.config", "{project_plugins, [erlfmt]}." }}, .argv = &.{"fmt"}, .want = "fake: [fmt] [--write]" },
    .{ .files = &.{.{ "Cargo.toml", "" }}, .argv = &.{"fix"}, .want = "fake: [clippy] [--fix] [--all-targets]\n" },
    .{ .files = &.{.{ "go.mod", "module a\n" }}, .argv = &.{"fix"}, .want = "fake: [fix] [./...]" },
    .{ .files = &.{ .{ "go.mod", "module a\n" }, .{ ".golangci.yml", "" } }, .argv = &.{"fix"}, .want = "fake: [run] [--fix]" },
    .{ .files = &.{.{ "package.json", "{\"scripts\":{\"lint\":\"x\",\"lint:fix\":\"y\"}}" }}, .argv = &.{"fix"}, .want = "[run] [lint:fix]" },
    // What `lint` passes over because it changes files is what `fix` is for.
    .{ .files = &.{.{ "package.json", "{\"scripts\":{\"lint\":\"mine --fix\"}}" }}, .argv = &.{"fix"}, .want = "[run] [lint]" },
    .{ .files = &.{.{ "package.json", "{\"scripts\":{\"lint\":\"eslint .\"},\"devDependencies\":{\"eslint\":\"9\"}}" }}, .argv = &.{ "fix", "-n" }, .want = "eslint --fix ." },
    .{ .files = &.{.{ "package.json", "{\"devDependencies\":{\"@biomejs/biome\":\"2\"}}" }}, .argv = &.{ "fix", "-n" }, .want = "biome lint --write" },
    .{ .files = &.{.{ "package.json", "{\"scripts\":{\"lint\":\"mine\"}}" }}, .argv = &.{"fix"}, .want = "nothing GRYNZ knows that can fix", .code = 2 },
    .{ .files = &.{ .{ "pyproject.toml", "[tool.ruff]\n[tool.uv]\n" }, .{ "uv.lock", "name = \"ruff\"\n" } }, .argv = &.{"fix"}, .want = "fake: [run] [ruff] [check] [--fix] [.]" },
    .{ .files = &.{ .{ "pyproject.toml", "" }, .{ ".flake8", "" } }, .argv = &.{"fix"}, .want = "no linter that can fix", .code = 2 },
    // A Makefile fills the gap here too.
    .{ .files = &.{ .{ "pyproject.toml", "" }, .{ "Makefile", "fix:\n" } }, .argv = &.{"fix"}, .want = "fake: [fix]" },
    .{ .files = &.{.{ "build.zig", "" }}, .argv = &.{"fix"}, .want = "nothing to fix problems with", .code = 2 },
    .{ .files = &.{.{ "build.gradle", "alias(libs.plugins.detekt)" }}, .argv = &.{"fix"}, .want = "fake: [detekt] [--auto-correct]" },
    .{ .files = &.{.{ "mix.exs", "{:credo, \"1\"}" }}, .argv = &.{"fix"}, .want = "only reports", .code = 2 },
    .{ .files = &.{.{ "A.csproj", "" }}, .argv = &.{"fix"}, .want = "fake: [format] [style]\nfake: [format] [analyzers]" },
    .{ .files = &.{.{ "composer.json", "{\"scripts\":{\"lint\":\"pint\"}}" }}, .argv = &.{"fix"}, .want = "fake: [run-script] [lint]" },
    .{ .files = &.{ .{ "composer.json", "{\"scripts\":{\"lint\":\"pint --test\"}}" }, .{ "phpcs.xml", "" }, .{ "vendor/bin/phpcbf", "" } }, .argv = &.{"fix"}, .want = "fake: [vendor/bin/phpcbf]" },
    .{ .files = &.{ .{ "Gemfile", "" }, .{ ".rubocop.yml", "" } }, .argv = &.{"fix"}, .want = "fake: [exec] [rubocop] [-a]" },
    .{ .files = &.{.{ "Cargo.toml", "" }}, .argv = &.{ "fix", "src/main.rs" }, .want = "works on projects", .code = 2 },
    .{ .files = &.{.{ "Cargo.toml", "" }}, .argv = &.{ "lint", "--check" }, .want = "--check does not apply", .code = 2 },
};

test "lint, fix, fmt and clean use the project's own tools" {
    for (cases) |case| {
        const s = try Sandbox.init();
        defer s.deinit();
        try s.fakeTools(&all_tools, "");
        for (case.files) |f| try s.write(f[0], f[1]);
        try s.expect(case.argv, case.code, case.want);
    }
}

test "custom fmt commands need their own check" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.write("Cargo.toml", "");
    try s.fakeTools(&all_tools, "[commands]\nfmt = 'go mine'\n");
    try s.expect(&.{ "fmt", "-n" }, 0, "go mine");
    try s.expect(&.{ "fmt", "--check" }, 2, "fmt-check");
    try s.fakeTools(&all_tools, "[commands]\nfmt = 'go mine'\nfmt-check = 'go look'\n");
    try s.expect(&.{ "fmt", "--check", "-n" }, 0, "go look");
}

test "mixed directories: every linter reports" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("Cargo.toml", "");
    try s.write("package.json", "{\"scripts\":{\"lint\":\"x\"}}");
    try s.env.put("FAKE_EXIT", "4");
    const result = try s.run(&.{"lint"});
    try testing.expectEqual(4, result.code);
    try has(result.out, "[clippy]");
    try has(result.out, "[run] [lint]");
}

fn has(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) != null) return;
    std.debug.print("missing '{s}' in:\n{s}\n", .{ needle, text });
    return error.TextNotFound;
}

fn hasNot(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) == null) return;
    std.debug.print("unexpected '{s}' in:\n{s}\n", .{ needle, text });
    return error.TextFound;
}

/// A real repository, independent of the settings of whoever runs the tests.
fn git(s: *Sandbox, args: []const []const u8) !void {
    const a = s.arena.allocator();
    const result = try std.process.run(a, io, .{
        .argv = try std.mem.concat(a, []const u8, &.{ &.{ "git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false" }, args }),
        .cwd = .{ .path = s.root },
        .environ_map = &s.env,
    });
    if (!result.term.success()) {
        std.debug.print("git {s}: {s}\n", .{ args[0], result.stderr });
        return error.GitFailed;
    }
}

fn start(s: *Sandbox) !void {
    try s.env.put("GIT_CONFIG_GLOBAL", if (@import("builtin").os.tag == .windows) "NUL" else "/dev/null");
    try s.env.put("GIT_CONFIG_NOSYSTEM", "1");
    // The harness only fakes .git.
    try s.tmp.dir.deleteTree(io, ".git");
    try git(s, &.{ "init", "-q", "-b", "main" });
    try s.write(".gitignore", ".home\ndist\nzig-out\n");
}

fn commit(s: *Sandbox) !void {
    try git(s, &.{ "add", "-A" });
    try git(s, &.{ "commit", "-q", "-m", "x" });
}

test "fix: PHP_CodeSniffer 3 says 1 when it fixed everything" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try s.write("composer.json", "{}");
    try s.write("phpcs.xml", "");
    try s.write("vendor/bin/phpcbf", "");
    const version = "vendor/squizlabs/php_codesniffer/src/Config.php";
    try s.env.put("FAKE_EXIT", "1");
    try s.write(version, "const VERSION = '3.10.1';");
    try s.expect(&.{"fix"}, 0, "[vendor/bin/phpcbf]");
    try s.expect(&.{ "fix", "--all" }, 0, "1 ok");
    try s.write(version, "const VERSION = '4.0.0';");
    try s.expect(&.{"fix"}, 1, "[vendor/bin/phpcbf]");
    try s.write(version, "const VERSION = '3.10.1';");
    try s.env.put("FAKE_EXIT", "2");
    try s.expect(&.{"fix"}, 2, "[vendor/bin/phpcbf]");
}

test "fix --all: uncommitted work stays protected" {
    const s = try Sandbox.init();
    defer s.deinit();
    try start(s);
    try s.fakeTools(&all_tools, "");
    try s.write("a/Cargo.toml", "[package]\nname = 'a'\n");
    try s.write("b/Cargo.toml", "[package]\nname = 'b'\n[dependencies]\na = { path = '../a' }\n");
    try s.write("web/package.json", "{\"scripts\":{\"lint:fix\":\"x\"}}");
    const allow = "--allow-dirty";
    try hasNot((try s.run(&.{ "fix", "--all", "-n" })).out, allow);
    try commit(s);
    const committed = (try s.run(&.{ "fix", "--all", "-n" })).out;
    try testing.expectEqual(2, std.mem.count(u8, committed, allow));
    try has(committed, "lint:fix");
    // Naming one project must not change the ones it depends on.
    try hasNot((try s.run(&.{ "fix", "--all", "-n", "b" })).out, "a\n  cargo");
    // Alone there is nothing to get in the way, so Cargo decides by itself.
    try hasNot((try s.runIn("a", &.{ "fix", "-n" })).out, allow);
    try testing.expectEqual(2, std.mem.count(u8, (try s.run(&.{ "fix", "--all", "-n", "a", "b", "--", allow })).out, allow));
    // b waits for a, but problems left in a are no reason to skip it.
    try has((try s.run(&.{ "fix", "--all", "--json", "a", "b" })).out, "\"after\": [\n      \"a\"");
    try s.env.put("FAKE_EXIT", "1");
    try s.expect(&.{ "fix", "--all" }, 1, "0 ok, 0 cached, 3 failed, 0 skipped");
}

test "clean deletes build output and nothing that git tracks" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "[project.web]\noutputs = ['dist', 'kept']\n");
    try start(s);
    try s.write("tool/build.zig", "");
    try s.write("tool/zig-out/bin/x", "");
    try s.write("tool/src/main.zig", "");
    try s.write("web/package.json", "{}");
    try s.write("web/dist/a.js", "");
    try s.write("web/kept/precious.txt", "");
    try commit(s);

    try s.expect(&.{ "clean", "tool", "-n" }, 0, "delete ");
    try testing.expect(s.exists("tool/zig-out/bin/x"));
    try s.expect(&.{ "clean", "tool" }, 0, "deleted ");
    try testing.expect(!s.exists("tool/zig-out"));
    try testing.expect(s.exists("tool/src/main.zig"));

    // One tracked output stops the whole deletion before it starts.
    try s.expect(&.{ "clean", "web" }, 1, "tracked by git");
    try testing.expect(s.exists("web/kept/precious.txt"));
    try testing.expect(s.exists("web/dist/a.js"));

    try s.fakeTools(&all_tools, "[project.web]\noutputs = ['dist']\n");
    try s.expect(&.{ "clean", "--all" }, 0, "deleted ");
    try testing.expect(!s.exists("web/dist"));
    try testing.expect(s.exists("web/kept/precious.txt"));

    try s.fakeTools(&all_tools, "[project.web]\noutputs = ['../tool']\n");
    try s.expect(&.{ "clean", "web" }, 2, "must be a path inside that project");
    try testing.expect(s.exists("tool/src/main.zig"));
}

test "clean stays inside the project when links lead out of it" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "[project.web]\noutputs = ['link/sub']\n");
    try start(s);
    try s.write("web/package.json", "{}");
    try s.write("outside/sub/precious.txt", "");
    try s.write("tool/build.zig", "");
    // Creating links needs special rights on Windows; junctions do not.
    for ([_][]const u8{ "web/link", "tool/zig-out" }) |name| {
        if (@import("builtin").os.tag == .windows) {
            const a = s.arena.allocator();
            const link = try std.mem.replaceOwned(u8, a, name, "/", "\\");
            const made = try std.process.run(a, io, .{ .argv = &.{ "cmd.exe", "/c", "mklink", "/J", link, "outside" }, .cwd = .{ .path = s.root } });
            try testing.expect(made.term.success());
        } else try s.tmp.dir.symLink(io, "../outside", name, .{});
    }
    try s.expect(&.{ "clean", "web" }, 2, "leads outside that project");
    try s.expect(&.{ "clean", "tool" }, 0, "deleted ");
    try testing.expect(!s.exists("tool/zig-out"));
    try testing.expect(s.exists("outside/sub/precious.txt"));
}

test "--changed follows dependencies, commits and untracked files" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try start(s);
    try s.write("api/go.mod", "module api\n");
    try s.expect(&.{ "test", "--changed" }, 0, "no commits yet");
    const scripts = "\"scripts\":{\"build\":\"x\",\"test\":\"x\"}";
    try s.write("core/package.json", "{\"name\":\"core\"," ++ scripts ++ "}");
    try s.write("ui/package.json", "{\"name\":\"ui\",\"dependencies\":{\"core\":\"*\"}," ++ scripts ++ "}");
    try s.write("web/package.json", "{\"name\":\"web\",\"dependencies\":{\"ui\":\"*\"}," ++ scripts ++ "}");
    try s.write("api/go.mod", "module api\n");
    try commit(s);
    try s.expect(&.{ "test", "--changed" }, 0, "nothing to do");
    try s.expect(&.{ "test", "--changed", "--json" }, 0, "[]");

    try s.write("ui/new.js", "1");
    var result = try s.run(&.{ "test", "--changed" });
    try testing.expectEqual(0, result.code);
    try has(result.err, "2 of 4 projects are affected by changes since main");
    try has(result.out, "ok ui");
    try has(result.out, "ok web");
    try hasNot(result.out, "core");
    try hasNot(result.out, "api");
    // A build also needs what the affected projects are built from.
    result = try s.run(&.{ "build", "--changed" });
    try has(result.out, "ok core");
    try hasNot(result.out, "api");

    // On a branch, committed work counts as well.
    try git(s, &.{ "checkout", "-q", "-b", "work" });
    try commit(s);
    try s.expect(&.{ "test", "--changed" }, 0, "2 of 4");
    try s.expect(&.{ "test", "--since", "HEAD" }, 0, "0 of 4");
    // A deletion is a change too, and combines with named projects.
    try s.tmp.dir.deleteFile(io, "ui/new.js");
    try s.expect(&.{ "test", "--since", "HEAD" }, 0, "2 of 4");
    result = try s.run(&.{ "test", "--since", "HEAD", "web" });
    try has(result.out, "test: 1 ok");

    // A file beside the projects may matter to all of them; prose does not.
    try git(s, &.{ "checkout", "-q", "." });
    try s.write("README.md", "x");
    try s.expect(&.{ "test", "--since", "HEAD" }, 0, "0 of 4");
    try s.write("tsconfig.base.json", "{}");
    try s.expect(&.{ "test", "--since", "HEAD" }, 0, "4 of 4");

    try s.expect(&.{ "test", "--since", "nope" }, 2, "no branch or commit called 'nope'");
    try s.expect(&.{ "test", "--since", "--output=x" }, 2, "not a branch or commit");
}

test "projects under a workspace root run on their own when the root does not" {
    const s = try Sandbox.init();
    defer s.deinit();
    try s.fakeTools(&all_tools, "");
    try start(s);
    try s.write("package.json", "{\"name\":\"root\",\"workspaces\":[\"p/*\"],\"scripts\":{\"build\":\"all\"}}");
    for ([_][]const u8{ "a", "b" }) |name| {
        try s.write(try std.fmt.allocPrint(s.arena.allocator(), "p/{s}/package.json", .{name}), "{\"scripts\":{\"build\":\"x\"}}");
    }
    try commit(s);
    try s.expect(&.{ "build", "--all" }, 0, "build: 1 ok");
    try s.write("p/a/x.js", "");
    try s.expect(&.{ "build", "--changed" }, 0, "ok p/a");
    try s.expect(&.{ "build", "--all", "p/b" }, 0, "ok p/b");
    // Members share one install, at the root.
    const result = try s.run(&.{ "deps", "--all", "p/a", "p/b" });
    try has(result.out, "ok . ");
    try has(result.out, "deps: 1 ok");
}
