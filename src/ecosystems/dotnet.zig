//! .NET projects in C#, F# or Visual Basic, and solutions that group them.

const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const toml = @import("../toml.zig");
const versions = @import("../version.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Exit = @import("../context.zig").Exit;
const Plan = @import("../plan.zig").Plan;
const Step = @import("../plan.zig").Step;

pub const ecosystem: eco.Ecosystem = .{
    .id = "dotnet",
    .name = ".NET",
    .manifests = &.{ "*.csproj", "*.slnx", "*.sln", "*.fsproj", "*.vbproj" },
    .release = true,
    .targets = true,
    .plan = plan,
    .needs = needs,
    .projectName = projectName,
    .links = links,
    .ownsNested = ownsNested,
};

const Files = struct { solutions: []const []const u8, projects: []const []const u8 };

fn isSolution(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".slnx") or std.ascii.endsWithIgnoreCase(name, ".sln");
}

fn isProject(name: []const u8) bool {
    for ([_][]const u8{ ".csproj", ".fsproj", ".vbproj" }) |ext| if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
    return false;
}

fn filesIn(ctx: *Context, dir: []const u8) !Files {
    var solutions: std.ArrayList([]const u8) = .empty;
    var projects: std.ArrayList([]const u8) = .empty;
    const names = try eco.filesIn(ctx, dir);
    next: for (names) |name| {
        if (isProject(name)) try projects.append(ctx.arena, name);
        if (!isSolution(name)) continue;
        // The same solution in the old and the new format.
        if (std.ascii.endsWithIgnoreCase(name, ".sln")) for (names) |other| {
            if (std.ascii.endsWithIgnoreCase(other, ".slnx") and std.mem.eql(u8, std.fs.path.stem(other), std.fs.path.stem(name))) continue :next;
        };
        try solutions.append(ctx.arena, name);
    }
    return .{ .solutions = solutions.items, .projects = projects.items };
}

/// The solution to use here, if there is any.
fn solution(ctx: *Context, dir: []const u8, files: Files) Error!?[]const u8 {
    if (try eco.projectSetting(ctx, dir, "solution")) |chosen| if (chosen.len > 0) {
        if (!try ctx.existsIn(dir, chosen[0])) return ctx.fail(Exit.usage, "grynz.toml: solution '{s}' does not exist in {s}", .{ chosen[0], dir });
        return chosen[0];
    };
    if (files.solutions.len == 0) return null;
    if (files.solutions.len == 1) return files.solutions[0];
    return ctx.fail(Exit.usage, "{s} has several solutions: {s}.\n  Name one, as in  grynz build -- {s},  or set  solution = \"...\"  under [project.\"{s}\"] in grynz.toml.", .{
        dir, try std.mem.join(ctx.arena, ", ", files.solutions), files.solutions[0], try eco.relative(ctx, ctx.config.root orelse dir, dir),
    });
}

/// What to put on the command line: nothing when dotnet can tell by itself.
fn target(ctx: *Context, r: eco.Request, files: Files) Error![]const []const u8 {
    if (r.args.len > 0 and (isSolution(r.args[0]) or isProject(r.args[0]))) return &.{};
    if (try solution(ctx, r.dir, files)) |name| {
        // Any second candidate, whatever its format, makes dotnet give up.
        var candidates: usize = files.projects.len;
        for (try eco.filesIn(ctx, r.dir)) |file| if (isSolution(file)) {
            candidates += 1;
        };
        return if (candidates == 1) &.{} else ctx.arena.dupe([]const u8, &.{name});
    }
    if (files.projects.len <= 1) return &.{};
    return ctx.fail(Exit.usage, "{s} has several projects. Name one, as in  grynz {t} -- {s}.  There are: {s}", .{
        r.dir, r.action, files.projects[0], try std.mem.join(ctx.arena, ", ", files.projects),
    });
}

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    const release: []const []const u8 = if (r.release) &.{ "--configuration", "Release" } else &.{};
    const files = try filesIn(ctx, r.dir);
    const reason = if (files.solutions.len > 0) "a .NET solution" else "a .NET project";
    const verb: []const u8 = switch (r.action) {
        .run => return run(ctx, r, files, release),
        .lint => return ctx.inapplicable(".NET has no separate linter; its analyzers report while building", .{}),
        .fix => {
            // Not `dotnet format` on its own: that also changes the layout,
            // which is up to `fmt` and maybe another tool.
            var steps: [2]Step = undefined;
            for ([_][]const u8{ "style", "analyzers" }, &steps) |part, *s|
                s.* = try eco.step(ctx, r, &tools.dotnet, &.{ try ctx.arena.dupe([]const u8, &.{ "format", part }), try target(ctx, r, files), r.args });
            return .{ .steps = try ctx.arena.dupe(Step, &steps), .reason = "what the analyzers of this project report as warnings" };
        },
        .build => "build",
        .@"test" => "test",
        .clean => "clean",
        .deps => "restore",
        .fmt => {
            if (try csharpier(ctx, r.dir)) |major| {
                const how: []const []const u8 = if (major >= 1) (if (r.check) &.{ "csharpier", "check" } else &.{ "csharpier", "format" }) else (if (r.check) &.{ "csharpier", "--check" } else &.{"csharpier"});
                return eco.single(ctx, r, &tools.dotnet, &.{ how, r.args, &.{"."} }, "CSharpier is one of the project's .NET tools");
            }
            return eco.single(ctx, r, &tools.dotnet, &.{ &.{"format"}, try target(ctx, r, files), if (r.check) &.{"--verify-no-changes"} else &.{}, r.args }, reason);
        },
    };
    if (r.target != null and files.solutions.len > 0 and (r.args.len == 0 or !isProject(r.args[0])))
        return ctx.fail(Exit.usage, "dotnet cannot build a whole solution for another system. Name one project, as in  grynz build --target linux -- src/App/App.csproj", .{});
    const runtime: []const []const u8 = if (r.target) |t| try ctx.arena.dupe([]const u8, &.{ "--runtime", t.dotnet() }) else &.{};
    const main = try eco.step(ctx, r, &tools.dotnet, &.{ try ctx.arena.dupe([]const u8, &.{verb}), try target(ctx, r, files), if (r.action == .deps) &.{} else release, runtime, r.args });
    if (r.action == .deps and try toolManifest(ctx, r.dir) != null) {
        const local = try eco.step(ctx, r, &tools.dotnet, &.{&.{ "tool", "restore" }});
        return .{ .steps = try ctx.arena.dupe(Step, &.{ main, local }), .reason = "a .NET project with tools of its own" };
    }
    return .one(ctx.arena, main, reason);
}

fn run(ctx: *Context, r: eco.Request, files: Files, release: []const []const u8) Error!Plan {
    // With several solutions, naming a program settles the matter as well.
    var all: std.ArrayList([]const u8) = .empty;
    const chosen = if (r.bin == null) try solution(ctx, r.dir, files) else null;
    if (chosen) |name| {
        try all.appendSlice(ctx.arena, try members(ctx, r.dir, name));
    } else for (files.solutions) |name| for (try members(ctx, r.dir, name)) |path| {
        for (all.items) |old| {
            if (std.mem.eql(u8, old, path)) break;
        } else try all.append(ctx.arena, path);
    };
    if (files.solutions.len == 0) try all.appendSlice(ctx.arena, files.projects);

    var programs: std.ArrayList([]const u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    for (all.items) |path| {
        const name = std.fs.path.stem(path);
        if (r.bin) |wanted| if (!std.ascii.eqlIgnoreCase(wanted, name)) continue;
        if (r.bin == null and !try isProgram(ctx, r.dir, path)) continue;
        try programs.append(ctx.arena, path);
        try names.append(ctx.arena, name);
    }
    if (programs.items.len == 0) {
        if (r.bin) |name| return ctx.fail(Exit.usage, "there is no .NET project called '{s}' here", .{name});
        return ctx.inapplicable("no .NET project here builds a program, so there is nothing to run", .{});
    }
    if (programs.items.len > 1) return ctx.fail(Exit.usage, "several .NET projects here can run. Pick one with --bin: {s}", .{try std.mem.join(ctx.arena, ", ", names.items)});
    const only = files.solutions.len == 0 and files.projects.len == 1;
    return eco.single(ctx, r, &tools.dotnet, &.{
        &.{"run"},
        if (only) &.{} else try ctx.arena.dupe([]const u8, &.{ "--project", programs.items[0] }),
        release,
        if (r.args.len > 0) &.{"--"} else &.{},
        r.args,
    }, if (only) "a .NET project" else "the .NET project that builds a program");
}

/// The projects a solution lists, relative to `dir`. Both formats quote them.
fn members(ctx: *Context, dir: []const u8, name: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, try ctx.readIn(dir, name) orelse return &.{}, '"');
    while (parts.next()) |part| if (isProject(part)) try list.append(ctx.arena, try slashes(ctx, part));
    return list.items;
}

/// Project files use backslashes on every system.
fn slashes(ctx: *Context, path: []const u8) ![]const u8 {
    const text = try ctx.arena.dupe(u8, path);
    std.mem.replaceScalar(u8, text, '\\', '/');
    return text;
}

fn isProgram(ctx: *Context, dir: []const u8, path: []const u8) !bool {
    const text = try ctx.readIn(dir, path) orelse return false;
    for ([_][]const u8{ "Microsoft.NET.Test.Sdk", "<IsTestProject>true", "MSTest.Sdk", "xunit.v3", "TUnit" }) |mark| if (eco.contains(text, mark)) return false;
    for ([_][]const u8{ "Microsoft.NET.Sdk.Web\"", "Microsoft.NET.Sdk.Worker\"", "Microsoft.NET.Sdk.BlazorWebAssembly\"" }) |sdk| {
        if (eco.contains(text, sdk) and !eco.contains(text, "<OutputType>Library")) return true;
    }
    if (value(text, "OutputType")) |kind| return isExecutable(kind);
    const full = try std.fs.path.resolve(ctx.arena, &.{ dir, path });
    const shared = try eco.fileAbove(ctx, std.fs.path.dirname(full) orelse dir, "Directory.Build.props") orelse return false;
    return isExecutable(value(shared, "OutputType") orelse return false);
}

fn isExecutable(kind: []const u8) bool {
    return std.ascii.eqlIgnoreCase(kind, "Exe") or std.ascii.eqlIgnoreCase(kind, "WinExe");
}

/// The text of the first <name>...</name>. Attributes are allowed.
fn value(text: []const u8, comptime name: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, "<" ++ name)) |i| {
        at = i + name.len + 1;
        if (at >= text.len or (text[at] != '>' and text[at] != ' ')) continue;
        const start = (std.mem.indexOfScalarPos(u8, text, at, '>') orelse return null) + 1;
        const end = std.mem.indexOfScalarPos(u8, text, start, '<') orelse return null;
        return std.mem.trim(u8, text[start..end], " \t\r\n");
    }
    return null;
}

fn toolManifest(ctx: *Context, dir: []const u8) !?[]const u8 {
    return try eco.fileAbove(ctx, dir, ".config/dotnet-tools.json") orelse eco.fileAbove(ctx, dir, "dotnet-tools.json");
}

/// The major version of the project's own CSharpier; its commands changed in 1.0.
fn csharpier(ctx: *Context, dir: []const u8) !?u32 {
    const doc = parseJson(ctx, try toolManifest(ctx, dir) orelse return null) orelse return null;
    const text = toml.string(doc, &.{ "tools", "csharpier", "version" }) orelse return null;
    return (versions.parse(text) orelse return null).version.major;
}

/// Microsoft's tools accept comments in these files; GRYNZ then reads nothing.
fn parseJson(ctx: *Context, text: []const u8) ?std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{}) catch null;
}

fn projectName(ctx: *Context, dir: []const u8) Error!?[]const u8 {
    const files = try filesIn(ctx, dir);
    if (files.solutions.len == 1) return std.fs.path.stem(files.solutions[0]);
    if (files.solutions.len == 0 and files.projects.len == 1) return std.fs.path.stem(files.projects[0]);
    return null;
}

/// global.json names the SDK. Otherwise the target frameworks tell the oldest
/// SDK that can build the project.
fn needs(ctx: *Context, dir: []const u8) Error![]const eco.Need {
    var need: eco.Need = .{ .tool = &tools.dotnet };
    if (try eco.fileAbove(ctx, dir, "global.json")) |text| if (parseJson(ctx, text)) |doc| {
        if (toml.string(doc, &.{ "sdk", "version" })) |v| if (try sdkRange(ctx.arena, v, toml.string(doc, &.{ "sdk", "rollForward" }) orelse "latestPatch")) |range| {
            need.requirement = range;
            need.source = "global.json";
        };
    };
    if (need.requirement == null) {
        const files = try filesIn(ctx, dir);
        var newest: ?versions.Version = null;
        for (files.projects) |path| try frameworks(try ctx.readIn(dir, path), path, &newest, &need.source);
        for (files.solutions) |name| for (try members(ctx, dir, name)) |path| try frameworks(try ctx.readIn(dir, path), path, &newest, &need.source);
        if (newest == null) try frameworks(try eco.fileAbove(ctx, dir, "Directory.Build.props"), "Directory.Build.props", &newest, &need.source);
        if (newest) |v| need.requirement = try ctx.print(">={d}.{d}", .{ v.major, v.minor });
    }
    return ctx.arena.dupe(eco.Need, &.{need});
}

/// Raises `newest` to the highest netX.Y in a project file. "net48" and
/// "netstandard2.0" say nothing about the SDK.
fn frameworks(text: ?[]const u8, name: []const u8, newest: *?versions.Version, source: *[]const u8) !void {
    const list = value(text orelse return, "TargetFrameworks") orelse value(text.?, "TargetFramework") orelse return;
    var it = std.mem.tokenizeAny(u8, list, "; ");
    while (it.next()) |framework| {
        if (!std.mem.startsWith(u8, framework, "net")) continue;
        const p = versions.parse(framework[3..]) orelse continue;
        if (p.parts < 2 or p.version.major < 5) continue;
        if (newest.*) |old| if (p.version.order(old) != .gt) continue;
        newest.* = p.version;
        source.* = name;
    }
}

/// Which SDKs satisfy global.json. The hundreds of the patch number are the
/// "feature band": 8.0.204 is patch 4 of band 2.
fn sdkRange(arena: std.mem.Allocator, text: []const u8, policy: []const u8) !?[]const u8 {
    const p = versions.parse(text) orelse return null;
    if (p.parts < 3) return null;
    const v = p.version;
    const is = std.ascii.eqlIgnoreCase;
    if (is(policy, "disable")) return try std.fmt.allocPrint(arena, "{f}", .{v});
    if (is(policy, "patch") or is(policy, "latestPatch")) return try std.fmt.allocPrint(arena, ">={f} <{d}.{d}.{d}", .{ v, v.major, v.minor, (v.patch / 100 + 1) * 100 });
    if (is(policy, "feature") or is(policy, "latestFeature")) return try std.fmt.allocPrint(arena, ">={f} <{d}.{d}.0", .{ v, v.major, v.minor + 1 });
    if (is(policy, "minor") or is(policy, "latestMinor")) return try std.fmt.allocPrint(arena, ">={f} <{d}.0.0", .{ v, v.major + 1 });
    if (is(policy, "major") or is(policy, "latestMajor")) return try std.fmt.allocPrint(arena, ">={f}", .{v});
    return null;
}

fn links(l: *eco.Links) Error!void {
    for ((try filesIn(l.ctx, l.dir)).projects) |name| {
        const text = try l.ctx.readIn(l.dir, name) orelse continue;
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, text, at, "<ProjectReference")) |i| {
            at = i + 1;
            const end = std.mem.indexOfScalarPos(u8, text, i, '>') orelse break;
            var parts = std.mem.splitScalar(u8, text[i..end], '"');
            while (parts.next()) |part| if (isProject(part)) {
                try l.path(std.fs.path.dirname(try slashes(l.ctx, part)) orelse ".");
            };
        }
    }
}

fn ownsNested(ctx: *Context, dir: []const u8) Error!bool {
    return (try filesIn(ctx, dir)).solutions.len > 0;
}

test sdkRange {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(">=8.0.204 <8.0.300", (try sdkRange(a, "8.0.204", "latestPatch")).?);
    try std.testing.expectEqualStrings(">=8.0.204 <8.1.0", (try sdkRange(a, "8.0.204", "latestFeature")).?);
    try std.testing.expectEqualStrings("8.0.204", (try sdkRange(a, "8.0.204", "disable")).?);
    try std.testing.expectEqual(null, try sdkRange(a, "8.0", "latestPatch"));
}

test frameworks {
    var newest: ?versions.Version = null;
    var source: []const u8 = "";
    try frameworks("<TargetFrameworks Condition=\"x\">net48;netstandard2.0;net8.0-windows;net10.0;net9.0</TargetFrameworks>", "a", &newest, &source);
    try std.testing.expectEqual(10, newest.?.major);
    newest = null;
    try frameworks("<TargetFramework>net472</TargetFramework>", "a", &newest, &source);
    try std.testing.expectEqual(null, newest);
}
