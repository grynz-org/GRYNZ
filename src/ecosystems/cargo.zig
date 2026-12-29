const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const toml = @import("../toml.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Plan = @import("../plan.zig").Plan;

pub const ecosystem: eco.Ecosystem = .{
    .id = "cargo",
    .name = "Cargo",
    .manifests = &.{"Cargo.toml"},
    .release = true,
    .targets = true,
    .plan = plan,
    .needs = needs,
    .projectName = projectName,
    .links = links,
    .ownsNested = ownsNested,
};

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    const release: []const []const u8 = if (r.release) &.{"--release"} else &.{};
    const bin: []const []const u8 = if (r.bin) |name| try ctx.arena.dupe([]const u8, &.{ "--bin", name }) else &.{};
    switch (r.action) {
        .build => {
            const triple = if (r.target) |t| try t.rust(ctx) else null;
            var s = try eco.step(ctx, r, &tools.cargo, &.{ &.{"build"}, release, if (triple) |name| try ctx.arena.dupe([]const u8, &.{ "--target", name }) else &.{}, bin, r.args });
            if (triple) |name| if (r.target.?.rustLinker()) |linker| {
                const key = try std.ascii.allocUpperString(ctx.arena, try ctx.print("CARGO_TARGET_{s}_LINKER", .{name}));
                std.mem.replaceScalar(u8, key, '-', '_');
                // A linker the project or the user has chosen comes first.
                if (ctx.env.get(key) == null and !try choosesLinker(ctx, r.dir, name))
                    s.env = try ctx.arena.dupe(@import("../plan.zig").EnvVar, &.{.{ .name = key, .value = linker }});
            };
            return .one(ctx.arena, s, "Cargo.toml");
        },
        .@"test" => return eco.single(ctx, r, &tools.cargo, &.{ &.{"test"}, release, r.args }, "Cargo.toml"),
        .deps => return eco.single(ctx, r, &tools.cargo, &.{ &.{"fetch"}, r.args }, "Cargo.toml"),
        .fmt => return eco.single(ctx, r, &tools.cargo, &.{ &.{"fmt"}, if (r.check) &.{"--check"} else &.{}, r.args }, "rustfmt"),
        .lint => return eco.single(ctx, r, &tools.cargo, &.{ &.{ "clippy", "--all-targets" }, r.args }, "Clippy"),
        .fix => {
            // Cargo refuses to touch uncommitted work. With --all that would
            // include what was fixed a moment ago in other projects.
            const allow = "--allow-dirty";
            const given = for (r.args) |arg| {
                if (std.mem.eql(u8, arg, allow)) break true;
            } else false;
            const allowed = r.everything and !given and try @import("../changes.zig").isCommitted(ctx, r.dir);
            return eco.single(ctx, r, &tools.cargo, &.{ &.{ "clippy", "--fix", "--all-targets" }, if (allowed) &.{allow} else &.{}, r.args }, "Clippy");
        },
        .clean => return eco.single(ctx, r, &tools.cargo, &.{ &.{"clean"}, r.args }, "Cargo.toml"),
        .run => {
            const doc = try eco.readToml(ctx, r.dir, "Cargo.toml") orelse .null;
            const runnable = toml.get(doc, &.{"workspace"}) != null or toml.get(doc, &.{"bin"}) != null or
                try ctx.existsIn(r.dir, "src/main.rs") or try ctx.existsIn(r.dir, "src/bin");
            if (!runnable) return ctx.inapplicable("this Cargo package is a library, so there is nothing to run", .{});
            const separator: []const []const u8 = if (r.args.len > 0) &.{"--"} else &.{};
            return eco.single(ctx, r, &tools.cargo, &.{ &.{"run"}, release, bin, separator, r.args }, "Cargo.toml");
        },
    }
}

fn choosesLinker(ctx: *Context, dir: []const u8, triple: []const u8) !bool {
    for ([_][]const u8{ ".cargo/config.toml", ".cargo/config" }) |name| {
        if (eco.contains(try eco.fileAbove(ctx, dir, name), triple)) return true;
    }
    return false;
}

fn needs(ctx: *Context, dir: []const u8) Error![]const eco.Need {
    var list: std.ArrayList(eco.Need) = .empty;
    const doc = try eco.readToml(ctx, dir, "Cargo.toml") orelse .null;
    // rustup reads this file and installs the toolchain it names.
    const pinned = try ctx.existsIn(dir, "rust-toolchain.toml") or try ctx.existsIn(dir, "rust-toolchain");
    if (pinned and try tools.find(ctx, "rustup") != null) return ctx.arena.dupe(eco.Need, &.{.{ .tool = &tools.cargo }});
    const minimum = toml.string(doc, &.{ "package", "rust-version" }) orelse toml.string(doc, &.{ "workspace", "package", "rust-version" });
    try list.append(ctx.arena, .{
        .tool = &tools.cargo,
        .requirement = if (minimum) |v| try ctx.print(">={s}", .{v}) else null,
        .source = "Cargo.toml",
    });
    return list.items;
}

fn projectName(ctx: *Context, dir: []const u8) Error!?[]const u8 {
    return toml.string(try eco.readToml(ctx, dir, "Cargo.toml") orelse return null, &.{ "package", "name" });
}

fn links(l: *eco.Links) Error!void {
    const doc = try eco.readToml(l.ctx, l.dir, "Cargo.toml") orelse return;
    for ([_][]const u8{ "dependencies", "dev-dependencies", "build-dependencies" }) |table| {
        const deps = toml.get(doc, &.{table}) orelse continue;
        if (deps != .object) continue;
        for (deps.object.values()) |dep| if (toml.string(dep, &.{"path"})) |path| try l.path(path);
    }
}

fn ownsNested(ctx: *Context, dir: []const u8) Error!bool {
    const doc = try eco.readToml(ctx, dir, "Cargo.toml") orelse return false;
    return toml.get(doc, &.{"workspace"}) != null;
}
