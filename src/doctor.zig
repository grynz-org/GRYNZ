//! Compares the tools a repository asks for with the ones installed. It never
//! runs project code: version commands run in a neutral directory, where no
//! wrapper script or toolchain file from the repository can take effect.

const std = @import("std");
const eco = @import("ecosystem.zig");
const languages = @import("languages.zig");
const process = @import("process.zig");
const setup = @import("setup.zig");
const toolchain = @import("toolchain.zig");
const tools = @import("tools.zig");
const versions = @import("version.zig");
const workspace = @import("workspace.zig");
const Context = @import("context.zig").Context;
const Error = @import("context.zig").Error;

const Probe = struct {
    tool: tools.Resolved,
    versions: []const versions.Version = &.{},
};

pub const Verdict = enum { ok, missing, wrong_version, unknown };

const Row = struct {
    probe: usize,
    need: eco.Need,
    verdict: Verdict = .ok,
};

const Section = struct { title: []const u8, ecosystem: []const u8, rows: []Row };

/// Returns true when everything the repository needs is in place.
pub fn repository(ctx: *Context, w: workspace.Workspace, json: bool) Error!bool {
    var probes: std.ArrayList(Probe) = .empty;
    var sections: std.ArrayList(Section) = .empty;
    const before = ctx.managed;
    defer ctx.managed = before;
    for (w.nodes) |node| for (node.projects) |project| {
        ctx.managed = try toolchain.forDir(ctx, node.dir, node.projects);
        const needs = eco.needs(ctx, project) catch |err| {
            if (err != error.Reported) return err;
            ctx.note("skipping {s}: {s}", .{ node.id, ctx.failure.?.message });
            ctx.failure = null;
            continue;
        };
        const rows = try ctx.arena.alloc(Row, needs.len);
        for (needs, rows) |need, *row| row.* = .{ .need = need, .probe = try probeFor(ctx, &probes, need.tool) };
        try sections.append(ctx.arena, .{ .title = node.id, .ecosystem = project.ecosystem.name, .rows = rows });
    };
    try runProbes(ctx, probes.items);

    var healthy = true;
    for (sections.items) |section| for (section.rows) |*row| {
        row.verdict = judge(row.need, probes.items[row.probe]);
        if (row.verdict == .missing or row.verdict == .wrong_version) healthy = false;
    };
    if (json) {
        writeJson(ctx, sections.items, probes.items, healthy) catch return error.OutOfMemory;
        return healthy;
    }
    // In a large repository the interesting part is what is wrong.
    const brief = sections.items.len > 12;
    var fine: usize = 0;
    for (sections.items) |section| {
        const good = for (section.rows) |row| {
            if (row.verdict != .ok) break false;
        } else true;
        if (brief and good) {
            fine += 1;
            continue;
        }
        const title = if (std.mem.eql(u8, section.title, ".")) std.fs.path.basename(w.root) else section.title;
        ctx.out.print("{s} {s}\n", .{ ctx.style(.bold, title), ctx.style(.dim, section.ecosystem) }) catch {};
        for (section.rows) |row| print(ctx, row, probes.items[row.probe]);
    }
    if (fine > 0) ctx.out.print("{d} {s} of {d} have what they need\n", .{ fine, if (fine == 1) "project" else "projects", sections.items.len }) catch {};
    if (healthy) {
        ctx.out.print("\n{s}\n", .{ctx.style(.green, "Everything these projects need is installed.")}) catch {};
    } else try advise(ctx, sections.items);
    return healthy;
}

/// Lists all supported languages and whether their tools are installed.
pub fn allLanguages(ctx: *Context) Error!void {
    var probes: std.ArrayList(Probe) = .empty;
    for (languages.all) |l| for (l.tools) |spec| {
        _ = try probeFor(ctx, &probes, spec);
    };
    try runProbes(ctx, probes.items);
    for (languages.all) |l| for (l.tools, 0..) |spec, i| {
        const probe = probes.items[try probeFor(ctx, &probes, spec)];
        ctx.out.print("{s: <12}", .{if (i == 0) l.name else ""}) catch {};
        print(ctx, .{ .probe = 0, .need = .{ .tool = spec }, .verdict = if (probe.tool.found) .ok else .missing }, probe);
    };
}

fn probeFor(ctx: *Context, probes: *std.ArrayList(Probe), spec: *const tools.Spec) !usize {
    // Projects may use different versions of the same tool.
    const tool = try tools.resolve(ctx, spec);
    for (probes.items, 0..) |p, i| if (p.tool.spec == spec and std.mem.eql(u8, p.tool.argv[0], tool.argv[0])) return i;
    try probes.append(ctx.arena, .{ .tool = tool });
    return probes.items.len - 1;
}

fn runProbes(ctx: *Context, probes: []Probe) Error!void {
    std.Io.Dir.cwd().createDirPath(ctx.io, ctx.home) catch {};
    var group: std.Io.Group = .init;
    for (probes) |*probe| if (probe.tool.found) group.async(ctx.io, ask, .{ ctx, probe });
    group.await(ctx.io) catch {};
}

fn ask(ctx: *Context, probe: *Probe) void {
    const argv = std.mem.concat(ctx.arena, []const u8, &.{ probe.tool.argv, probe.tool.spec.version_args }) catch return;
    probe.versions = toolchain.readVersions(ctx.arena, probe.tool.spec, process.capture(ctx, argv, ctx.home) orelse return) catch return;
}

fn judge(need: eco.Need, probe: Probe) Verdict {
    if (!probe.tool.found) return .missing;
    if (need.requirement == null) return .ok;
    const accepted = need.accepts(toolchain.fitting(probe.versions, need) orelse return .unknown) orelse return .unknown;
    return if (accepted) .ok else .wrong_version;
}

fn print(ctx: *Context, row: Row, probe: Probe) void {
    const mark = switch (row.verdict) {
        .ok => ctx.style(.green, "ok     "),
        .missing => ctx.style(.red, "missing"),
        .wrong_version => ctx.style(.red, "version"),
        .unknown => ctx.style(.yellow, "check  "),
    };
    ctx.out.print("  {s} {s}", .{ mark, probe.tool.label }) catch {};
    // "zig c++" and "corepack pnpm" are more telling than their first word.
    for (probe.tool.argv[@min(1, probe.tool.argv.len)..]) |arg| ctx.out.print(" {s}", .{arg}) catch {};
    if (toolchain.fitting(probe.versions, row.need)) |v| ctx.out.print(" {f}", .{v}) catch {};
    if (row.need.requirement) |r| ctx.out.print(", wants {s} ({s})", .{ r, row.need.source }) catch {};
    if (probe.tool.found) ctx.out.print("  {s}", .{ctx.style(.dim, probe.tool.argv[0])}) catch {};
    ctx.out.writeAll("\n") catch {};
}

fn advise(ctx: *Context, sections: []const Section) !void {
    var install: std.ArrayList([]const u8) = .empty;
    var by_hand: std.ArrayList([]const u8) = .empty;
    for (sections) |section| for (section.rows) |row| {
        if (row.verdict != .missing and row.verdict != .wrong_version) continue;
        switch (setup.remedy(row.need, row.verdict == .missing)) {
            .install => |want| try add(ctx, &install, if (want.requirement) |r| try ctx.print("{s} {s}", .{ want.name, r }) else want.name),
            .by_hand => |text| try add(ctx, &by_hand, text),
        }
    };
    ctx.out.writeAll("\nTo fix:\n") catch {};
    if (install.items.len > 0) ctx.out.print("  grynz setup   {s}\n", .{
        ctx.style(.dim, try ctx.print("installs {s}", .{try std.mem.join(ctx.arena, ", ", install.items)})),
    }) catch {};
    for (by_hand.items) |line| ctx.out.print("  {s}\n", .{line}) catch {};
}

fn add(ctx: *Context, list: *std.ArrayList([]const u8), text: []const u8) !void {
    for (list.items) |old| if (std.mem.eql(u8, old, text)) return;
    try list.append(ctx.arena, text);
}

fn writeJson(ctx: *Context, sections: []const Section, probes: []const Probe, healthy: bool) !void {
    var js: std.json.Stringify = .{ .writer = ctx.out, .options = .{ .whitespace = .indent_2 } };
    try js.beginObject();
    try js.objectField("healthy");
    try js.write(healthy);
    try js.objectField("projects");
    try js.beginArray();
    for (sections) |section| {
        try js.beginObject();
        try js.objectField("path");
        try js.write(section.title);
        try js.objectField("ecosystem");
        try js.write(section.ecosystem);
        try js.objectField("tools");
        try js.beginArray();
        for (section.rows) |row| {
            const probe = probes[row.probe];
            try js.write(.{
                .tool = probe.tool.label,
                .verdict = row.verdict,
                .path = if (probe.tool.found) probe.tool.argv[0] else null,
                .version = if (toolchain.fitting(probe.versions, row.need)) |v| try ctx.print("{f}", .{v}) else null,
                .requirement = row.need.requirement,
                .source = if (row.need.requirement != null) row.need.source else null,
            });
        }
        try js.endArray();
        try js.endObject();
    }
    try js.endArray();
    try js.endObject();
    try ctx.out.writeAll("\n");
}
