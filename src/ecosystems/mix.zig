const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const ecosystem: eco.Ecosystem = .{
    .id = "mix",
    .name = "Mix",
    .manifests = &.{"mix.exs"},
    .release = true,
    .plan = plan,
    .needs = needs,
    .links = links,
    .ownsNested = ownsNested,
};

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    const task: []const u8 = switch (r.action) {
        .build => "compile",
        .@"test" => "test",
        .deps => "deps.get",
        .clean => "clean",
        .fmt => "format",
        .lint => if (eco.contains(try ctx.readIn(r.dir, "mix.exs"), "{:credo,")) "credo" else return ctx.inapplicable("mix.exs does not depend on a linter (Credo)", .{}),
        .fix => return ctx.inapplicable("Credo, the linter for Elixir, only reports", .{}),
        .run => if (eco.contains(try ctx.readIn(r.dir, "mix.exs"), "{:phoenix,")) "phx.server" else "run",
    };
    var s = try eco.step(ctx, r, &tools.mix, &.{ try ctx.arena.dupe([]const u8, &.{task}), if (r.check) &.{"--check-formatted"} else &.{}, r.args });
    if (r.release) s.env = &.{.{ .name = "MIX_ENV", .value = "prod" }};
    return .one(ctx.arena, s, "mix.exs");
}

/// Every string following `marker` in mix.exs.
const Strings = struct {
    text: []const u8,
    marker: []const u8,
    at: usize = 0,

    fn next(s: *Strings) ?[]const u8 {
        const i = std.mem.indexOfPos(u8, s.text, s.at, s.marker) orelse return null;
        const start = (std.mem.indexOfScalarPos(u8, s.text, i, '"') orelse return null) + 1;
        const end = std.mem.indexOfScalarPos(u8, s.text, start, '"') orelse return null;
        s.at = end + 1;
        return s.text[start..end];
    }
};

fn needs(ctx: *Context, dir: []const u8) Error![]const eco.Need {
    const text = try ctx.readIn(dir, "mix.exs") orelse "";
    return ctx.arena.dupe(eco.Need, &.{.{ .tool = &tools.elixir, .requirement = elixirVersion(text), .source = "mix.exs" }});
}

fn links(l: *eco.Links) Error!void {
    var it: Strings = .{ .text = try l.ctx.readIn(l.dir, "mix.exs") orelse return, .marker = "path:" };
    while (it.next()) |path| try l.path(path);
}

fn ownsNested(ctx: *Context, dir: []const u8) Error!bool {
    return eco.contains(try ctx.readIn(dir, "mix.exs"), "apps_path:");
}

/// Understands `elixir: "~> 1.15"` and `elixir: @elixir_requirement`.
fn elixirVersion(text: []const u8) ?[]const u8 {
    const marker = "elixir:";
    const i = (std.mem.indexOf(u8, text, marker) orelse return null) + marker.len;
    const rest = std.mem.trimStart(u8, text[i..], " ");
    if (quoted(rest)) |v| return v;
    if (!std.mem.startsWith(u8, rest, "@")) return null;
    const name = rest[0 .. std.mem.indexOfAny(u8, rest, " ,\r\n") orelse rest.len];
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, name)) |found| {
        at = found + name.len;
        if (quoted(std.mem.trimStart(u8, text[at..], " "))) |v| return v;
    }
    return null;
}

fn quoted(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, "\"")) return null;
    return text[1 .. std.mem.indexOfScalarPos(u8, text, 1, '"') orelse return null];
}

test elixirVersion {
    try std.testing.expectEqualStrings("~> 1.15", elixirVersion("elixir: \"~> 1.15\",").?);
    try std.testing.expectEqualStrings("~> 1.18", elixirVersion("@elixir_req \"~> 1.18\"\n elixir: @elixir_req,\n maintainers: [\"A\"]").?);
    try std.testing.expectEqual(null, elixirVersion("elixir: version(),\n maintainers: [\"A\"]"));
}
