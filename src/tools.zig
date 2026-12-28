//! Finds the compilers and runtimes GRYNZ drives.
//!
//! Lookup order: `[tools]` in grynz.toml, toolchains installed by GRYNZ, PATH,
//! then ~/.cargo/bin (rustup's default, often missing from PATH).

const std = @import("std");
const builtin = @import("builtin");
const Context = @import("context.zig").Context;

const windows = builtin.os.tag == .windows;

pub const Spec = struct {
    /// Key used in the `[tools]` table of grynz.toml.
    id: []const u8,
    name: []const u8,
    /// Commands that can fill this role, best first.
    candidates: []const []const []const u8,
    version_args: []const []const u8 = &.{"--version"},
    /// `version_args` lists several installed versions, one per line, and the
    /// tool picks the one a project asks for by itself.
    side_by_side: bool = false,
    /// Name accepted by `grynz toolchain install`, when there is one.
    toolchain: ?[]const u8 = null,
    /// Comes with that toolchain but has a version number of its own, like npm.
    borrowed: bool = false,
    hint: struct {
        windows: []const u8,
        macos: []const u8,
        linux: []const u8,
    },
};

pub const Resolved = struct {
    /// Short name shown to people.
    label: []const u8,
    /// Program followed by any fixed arguments, e.g. {"/usr/bin/zig", "cc"}.
    argv: []const []const u8,
    found: bool,
    spec: *const Spec,
};

pub const cc: Spec = .{
    .id = "cc",
    .name = "C compiler",
    .candidates = &.{ &.{"gcc"}, &.{"clang"}, &.{"cc"}, &.{ "zig", "cc" } },
    .toolchain = "zig",
    .borrowed = true,
    .hint = .{ .windows = "winget install BrechtSanders.WinLibs.POSIX.UCRT", .macos = "xcode-select --install", .linux = "install gcc or clang with your package manager" },
};
pub const cxx: Spec = .{
    .id = "cxx",
    .name = "C++ compiler",
    .candidates = &.{ &.{"g++"}, &.{"clang++"}, &.{"c++"}, &.{ "zig", "c++" } },
    .toolchain = "zig",
    .borrowed = true,
    .hint = .{ .windows = "winget install BrechtSanders.WinLibs.POSIX.UCRT", .macos = "xcode-select --install", .linux = "install g++ or clang with your package manager" },
};
pub const rustc: Spec = .{
    .id = "rustc",
    .name = "Rust compiler",
    .candidates = &.{&.{"rustc"}},
    .toolchain = "rust",
    .hint = .{ .windows = "winget install Rustlang.Rustup", .macos = "see https://rustup.rs", .linux = "see https://rustup.rs" },
};
pub const cargo: Spec = .{
    .id = "cargo",
    .name = "Cargo",
    .candidates = &.{&.{"cargo"}},
    .toolchain = "rust",
    .hint = rustc.hint,
};
pub const go: Spec = .{
    .id = "go",
    .name = "Go",
    .candidates = &.{&.{"go"}},
    .version_args = &.{"version"},
    .toolchain = "go",
    .hint = .{ .windows = "winget install GoLang.Go", .macos = "brew install go", .linux = "see https://go.dev/doc/install" },
};
pub const gofmt: Spec = .{ .id = "gofmt", .name = "gofmt", .candidates = &.{&.{"gofmt"}}, .toolchain = "go", .borrowed = true, .hint = go.hint };
pub const golangci: Spec = .{
    .id = "golangci-lint",
    .name = "golangci-lint",
    .candidates = &.{&.{"golangci-lint"}},
    .hint = .{ .windows = "winget install GolangCI.golangci-lint", .macos = "brew install golangci-lint", .linux = "see https://golangci-lint.run/docs/welcome/install" },
};
pub const zig: Spec = .{
    .id = "zig",
    .name = "Zig",
    .candidates = &.{&.{"zig"}},
    .version_args = &.{"version"},
    .toolchain = "zig",
    .hint = .{ .windows = "winget install zig.zig", .macos = "brew install zig", .linux = "see https://ziglang.org/download" },
};
pub const java: Spec = .{
    .id = "java",
    .name = "Java runtime",
    .candidates = &.{&.{"java"}},
    .toolchain = "java",
    .hint = .{ .windows = "winget install EclipseAdoptium.Temurin.21.JDK", .macos = "brew install --cask temurin", .linux = "install a JDK (e.g. openjdk) with your package manager" },
};
pub const javac: Spec = .{
    .id = "javac",
    .name = "Java compiler",
    .candidates = &.{&.{"javac"}},
    .toolchain = "java",
    .hint = java.hint,
};
pub const kotlinc: Spec = .{
    .id = "kotlinc",
    .name = "Kotlin compiler",
    .candidates = &.{&.{"kotlinc"}},
    .version_args = &.{"-version"},
    .toolchain = "kotlin",
    .hint = .{ .windows = "scoop install kotlin", .macos = "brew install kotlin", .linux = "sdk install kotlin (https://sdkman.io)" },
};
pub const python: Spec = .{
    .id = "python",
    .name = "Python",
    .candidates = if (windows) &.{ &.{"python"}, &.{"py"}, &.{"python3"} } else &.{ &.{"python3"}, &.{"python"} },
    .toolchain = "python",
    .hint = .{ .windows = "winget install Python.Python.3.13", .macos = "brew install python", .linux = "install python3 with your package manager" },
};
pub const node: Spec = .{
    .id = "node",
    .name = "Node.js",
    .candidates = &.{&.{"node"}},
    .toolchain = "node",
    .hint = .{ .windows = "winget install OpenJS.NodeJS.LTS", .macos = "brew install node", .linux = "see https://nodejs.org/en/download" },
};
pub const npm: Spec = .{ .id = "npm", .name = "npm", .candidates = &.{&.{"npm"}}, .toolchain = "node", .borrowed = true, .hint = node.hint };
pub const pnpm: Spec = .{
    .id = "pnpm",
    .name = "pnpm",
    .candidates = &.{ &.{"pnpm"}, &.{ "corepack", "pnpm" } },
    .toolchain = "pnpm",
    .hint = .{ .windows = "npm install -g pnpm", .macos = "npm install -g pnpm", .linux = "npm install -g pnpm" },
};
pub const yarn: Spec = .{
    .id = "yarn",
    .name = "Yarn",
    .candidates = &.{ &.{"yarn"}, &.{ "corepack", "yarn" } },
    .hint = .{ .windows = "npm install -g corepack", .macos = "npm install -g corepack", .linux = "npm install -g corepack" },
};
pub const bun: Spec = .{
    .id = "bun",
    .name = "Bun",
    .candidates = &.{&.{"bun"}},
    .toolchain = "bun",
    .hint = .{ .windows = "winget install Oven-sh.Bun", .macos = "brew install oven-sh/bun/bun", .linux = "see https://bun.sh" },
};
pub const typescript: Spec = .{
    .id = "typescript",
    .name = "TypeScript runtime",
    .candidates = &.{ &.{"tsx"}, &.{"bun"}, &.{ "deno", "run", "-A" } },
    .toolchain = "node",
    .borrowed = true,
    .hint = .{ .windows = "install Node.js 22.18 or newer, which runs TypeScript directly", .macos = "install Node.js 22.18 or newer, which runs TypeScript directly", .linux = "install Node.js 22.18 or newer, which runs TypeScript directly" },
};
pub const tsc: Spec = .{
    .id = "tsc",
    .name = "TypeScript compiler",
    .candidates = &.{&.{"tsc"}},
    .hint = .{ .windows = "npm install -g typescript", .macos = "npm install -g typescript", .linux = "npm install -g typescript" },
};
pub const erlc: Spec = .{
    .id = "erlc",
    .name = "Erlang compiler",
    .candidates = &.{&.{"erlc"}},
    .hint = .{ .windows = "winget install Erlang.ErlangOTP", .macos = "brew install erlang", .linux = "install erlang with your package manager" },
};
pub const erl: Spec = .{
    .id = "erl",
    .name = "Erlang runtime",
    .candidates = &.{&.{"erl"}},
    .version_args = &.{ "-noshell", "-eval", "io:format(\"OTP ~s~n\", [erlang:system_info(otp_release)]), halt()." },
    .hint = erlc.hint,
};
pub const elixir: Spec = .{
    .id = "elixir",
    .name = "Elixir",
    .candidates = &.{&.{"elixir"}},
    .hint = .{ .windows = "winget install ElixirLang.Elixir", .macos = "brew install elixir", .linux = "see https://elixir-lang.org/install.html" },
};
pub const elixirc: Spec = .{ .id = "elixirc", .name = "Elixir compiler", .candidates = &.{&.{"elixirc"}}, .hint = elixir.hint };
pub const mix: Spec = .{ .id = "mix", .name = "Mix", .candidates = &.{&.{"mix"}}, .hint = elixir.hint };
pub const rebar3: Spec = .{
    .id = "rebar3",
    .name = "Rebar3",
    .candidates = &.{&.{"rebar3"}},
    .hint = .{ .windows = "see https://rebar3.org", .macos = "brew install rebar3", .linux = "see https://rebar3.org" },
};
pub const uv: Spec = .{
    .id = "uv",
    .name = "uv",
    .candidates = &.{&.{"uv"}},
    .toolchain = "uv",
    .hint = .{ .windows = "winget install astral-sh.uv", .macos = "brew install uv", .linux = "see https://docs.astral.sh/uv" },
};
pub const poetry: Spec = .{
    .id = "poetry",
    .name = "Poetry",
    .candidates = &.{&.{"poetry"}},
    .hint = .{ .windows = "pipx install poetry", .macos = "pipx install poetry", .linux = "pipx install poetry" },
};
pub const cmake: Spec = .{
    .id = "cmake",
    .name = "CMake",
    .candidates = &.{&.{"cmake"}},
    .toolchain = "cmake",
    .hint = .{ .windows = "winget install Kitware.CMake", .macos = "brew install cmake", .linux = "install cmake with your package manager" },
};
pub const ctest: Spec = .{ .id = "ctest", .name = "CTest", .candidates = &.{&.{"ctest"}}, .toolchain = "cmake", .hint = cmake.hint };
pub const maven: Spec = .{
    .id = "mvn",
    .name = "Maven",
    .candidates = &.{&.{"mvn"}},
    .hint = .{ .windows = "scoop install maven", .macos = "brew install maven", .linux = "install maven with your package manager" },
};
pub const gradle: Spec = .{
    .id = "gradle",
    .name = "Gradle",
    .candidates = &.{&.{"gradle"}},
    .hint = .{ .windows = "scoop install gradle", .macos = "brew install gradle", .linux = "sdk install gradle (https://sdkman.io)" },
};
pub const dotnet: Spec = .{
    .id = "dotnet",
    .name = ".NET SDK",
    .candidates = &.{&.{"dotnet"}},
    .version_args = &.{"--list-sdks"},
    .side_by_side = true,
    .toolchain = "dotnet",
    .hint = .{ .windows = "winget install Microsoft.DotNet.SDK.10", .macos = "brew install --cask dotnet-sdk", .linux = "see https://learn.microsoft.com/dotnet/core/install/linux" },
};
pub const php: Spec = .{
    .id = "php",
    .name = "PHP",
    .candidates = &.{&.{"php"}},
    .hint = .{ .windows = "scoop install php", .macos = "brew install php", .linux = "install php with your package manager" },
};
pub const composer: Spec = .{
    .id = "composer",
    .name = "Composer",
    .candidates = &.{&.{"composer"}},
    .hint = .{ .windows = "scoop install composer", .macos = "brew install composer", .linux = "see https://getcomposer.org/download" },
};
pub const ruby: Spec = .{
    .id = "ruby",
    .name = "Ruby",
    .candidates = &.{&.{"ruby"}},
    .hint = .{ .windows = "winget install RubyInstallerTeam.RubyWithDevKit.3.4", .macos = "brew install ruby", .linux = "install ruby with your package manager" },
};
pub const bundle: Spec = .{
    .id = "bundle",
    .name = "Bundler",
    .candidates = &.{&.{"bundle"}},
    // Part of Ruby, though some Linux distributions package it separately.
    .hint = .{ .windows = ruby.hint.windows, .macos = ruby.hint.macos, .linux = "install bundler (or ruby-bundler) with your package manager" },
};
pub const gem: Spec = .{ .id = "gem", .name = "RubyGems", .candidates = &.{&.{"gem"}}, .hint = ruby.hint };
pub const make: Spec = .{
    .id = "make",
    .name = "Make",
    .candidates = &.{ &.{"make"}, &.{"gmake"}, &.{"mingw32-make"} },
    .hint = .{ .windows = "scoop install make", .macos = "xcode-select --install", .linux = "install make with your package manager" },
};
pub const just: Spec = .{
    .id = "just",
    .name = "just",
    .candidates = &.{&.{"just"}},
    .toolchain = "just",
    .hint = .{ .windows = "winget install Casey.Just", .macos = "brew install just", .linux = "see https://just.systems" },
};

/// A program GRYNZ itself produced or found inside a project, given by path.
pub const local: Spec = .{
    .id = "",
    .name = "program",
    .candidates = &.{},
    .hint = .{ .windows = "", .macos = "", .linux = "" },
};

pub fn program(ctx: *Context, path: []const u8) !Resolved {
    const argv = try ctx.arena.alloc([]const u8, 1);
    argv[0] = path;
    return .{ .label = path, .argv = argv, .found = true, .spec = &local };
}

/// One of the compilers inside Zig, "cc" or "c++". Unlike the usual ones, they
/// come with what building for other systems takes.
pub fn insideZig(ctx: *Context, part: []const u8) !Resolved {
    var tool = try resolve(ctx, &zig);
    tool.argv = try std.mem.concat(ctx.arena, []const u8, &.{ tool.argv, &.{part} });
    return tool;
}

/// Always returns something printable; check `found` before running it.
pub fn resolve(ctx: *Context, spec: *const Spec) !Resolved {
    if (try ctx.config.tool(ctx.arena, spec.id)) |override| {
        const path = try find(ctx, override[0]);
        const argv = try ctx.arena.dupe([]const u8, override);
        if (path) |p| argv[0] = p;
        return .{ .label = override[0], .argv = argv, .found = path != null, .spec = spec };
    }
    for (spec.candidates) |candidate| {
        const path = try find(ctx, candidate[0]) orelse continue;
        const argv = try ctx.arena.dupe([]const u8, candidate);
        argv[0] = path;
        return .{ .label = candidate[0], .argv = argv, .found = true, .spec = spec };
    }
    return .{ .label = spec.candidates[0][0], .argv = spec.candidates[0], .found = false, .spec = spec };
}

/// Finds an executable by name or path. Returns an absolute path.
pub fn find(ctx: *Context, name: []const u8) !?[]const u8 {
    if (std.mem.indexOfAny(u8, name, if (windows) "/\\" else "/") != null) {
        return executableAt(ctx, try ctx.absolute(name));
    }
    for (ctx.managed) |m| {
        if (try executableAt(ctx, try ctx.join(&.{ m.bin, name }))) |found| return found;
    }
    return findOnSystem(ctx, name);
}

/// Searching PATH means hundreds of file lookups, and a large repository asks
/// for the same few tools again and again. Only hits are kept, so a tool that
/// gets installed meanwhile is found.
var remembered: struct {
    mutex: std.Io.Mutex = .init,
    paths: std.array_hash_map.String([]const u8) = .empty,
} = .{};

fn findOnSystem(ctx: *Context, name: []const u8) !?[]const u8 {
    {
        remembered.mutex.lockUncancelable(ctx.io);
        defer remembered.mutex.unlock(ctx.io);
        if (remembered.paths.get(name)) |path| return path;
    }
    const path = try search(ctx, name) orelse return null;
    remembered.mutex.lockUncancelable(ctx.io);
    defer remembered.mutex.unlock(ctx.io);
    try remembered.paths.put(ctx.arena, name, path);
    return path;
}

fn search(ctx: *Context, name: []const u8) !?[]const u8 {
    // Windows puts Microsoft Store placeholders for python in WindowsApps. They
    // only open the Store, so prefer any other match.
    var placeholder: ?[]const u8 = null;
    var dirs = std.mem.tokenizeScalar(u8, ctx.env.get("PATH") orelse "", std.fs.path.delimiter);
    while (dirs.next()) |raw| {
        const dir = std.mem.trim(u8, raw, "\"");
        // Relative PATH entries would let a cloned repository supply the tool.
        if (!std.fs.path.isAbsolute(dir)) continue;
        const found = try executableAt(ctx, try ctx.join(&.{ dir, name })) orelse continue;
        if (windows and std.ascii.endsWithIgnoreCase(std.mem.trimEnd(u8, dir, "\\"), "\\WindowsApps")) {
            if (placeholder == null) placeholder = found;
            continue;
        }
        return found;
    }
    if (placeholder) |p| return p;
    if (ctx.env.get(if (windows) "USERPROFILE" else "HOME")) |user| {
        return executableAt(ctx, try ctx.join(&.{ user, ".cargo", "bin", name }));
    }
    return null;
}

const extensions = [_][]const u8{ ".exe", ".cmd", ".bat", ".com" };

fn executableAt(ctx: *Context, base: []const u8) !?[]const u8 {
    if (!windows) {
        if (ctx.isDir(base)) return null;
        std.Io.Dir.cwd().access(ctx.io, base, .{ .execute = true }) catch return null;
        return base;
    }
    for (extensions) |ext| {
        if (std.ascii.endsWithIgnoreCase(base, ext)) return if (ctx.exists(base)) base else null;
    }
    for (extensions) |ext| {
        const path = try std.mem.concat(ctx.arena, u8, &.{ base, ext });
        if (ctx.exists(path)) return path;
    }
    return null;
}

pub fn hint(spec: *const Spec) []const u8 {
    return switch (builtin.os.tag) {
        .windows => spec.hint.windows,
        .macos => spec.hint.macos,
        else => spec.hint.linux,
    };
}

/// The message shown when a plan needs a tool that is not installed.
pub fn missingMessage(ctx: *Context, tool: Resolved) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(ctx.arena);
    render(ctx, &w.writer, tool) catch return error.OutOfMemory;
    return w.written();
}

fn render(ctx: *Context, w: *std.Io.Writer, tool: Resolved) !void {
    const spec = tool.spec;
    if (try ctx.config.tool(ctx.arena, spec.id) != null) {
        return w.print("'{s}' was not found. It is set for '{s}' under [tools] in grynz.toml.", .{ tool.label, spec.id });
    }
    try w.print("{s} not found. Looked for: ", .{spec.name});
    for (spec.candidates, 0..) |candidate, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(candidate[0]);
    }
    if (spec.toolchain) |name| try w.print("\n  Install it with GRYNZ:  grynz toolchain install {s}", .{name});
    const text = hint(spec);
    if (text.len > 0) try w.print("\n  {s} {s}", .{ if (spec.toolchain != null) "Or for the whole system:" else "To install:", text });
}
