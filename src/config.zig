//! grynz.toml. Everything in it is optional; GRYNZ works without the file.
//!
//!     [tools]                     # which program fills a role
//!     python = "C:/Python313/python.exe"
//!     cc = ["zig", "cc"]
//!
//!     [toolchains]                # which version, over what manifests say
//!     node = "22"
//!
//!     [env]                       # set for every command
//!     RUST_BACKTRACE = "1"
//!
//!     [flags]                     # extra compiler flags for single files
//!     c = ["-Wall"]
//!
//!     [commands]                  # replace what GRYNZ would run here
//!     build = "make all"
//!
//!     [profile.ci.env]            # merged in by --profile ci
//!     CI = "1"
//!
//!     [workspace]                 # which directories --all looks at
//!     ignore = ["examples"]
//!     include = ["third_party/x"] # a nested repository, skipped by default
//!
//!     [watch]
//!     ignore = ["src/version.txt"] # rewritten by the build itself
//!
//!     [project."services/api"]    # path relative to this file
//!     ecosystem = "node"          # when a directory has several manifests
//!     depends = ["libs/core"]     # edges the manifests do not show
//!     outputs = ["dist"]          # turns on build caching, see cache.zig

const std = @import("std");
const toml = @import("toml.zig");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;
const EnvVar = @import("plan.zig").EnvVar;

pub const file_name = "grynz.toml";

pub const Config = struct {
    /// Directory holding grynz.toml, or null when there is none.
    root: ?[]const u8 = null,
    raw: std.json.Value = .null,
    env: []const EnvVar = &.{},
    profile: ?[]const u8 = null,

    pub fn tool(config: Config, arena: std.mem.Allocator, id: []const u8) !?[]const []const u8 {
        const items = try config.list(arena, &.{ "tools", id });
        return if (items.len > 0) items else null;
    }

    pub fn flags(config: Config, arena: std.mem.Allocator, language: []const u8) ![]const []const u8 {
        const base = try config.list(arena, &.{ "flags", language });
        const name = config.profile orelse return base;
        return std.mem.concat(arena, []const u8, &.{ base, try config.list(arena, &.{ "profile", name, "flags", language }) });
    }

    /// Reads a string or an array of strings; missing keys give an empty list.
    pub fn list(config: Config, arena: std.mem.Allocator, path: []const []const u8) ![]const []const u8 {
        return strings(arena, toml.get(config.raw, path) orelse return &.{});
    }
};

fn strings(arena: std.mem.Allocator, value: std.json.Value) ![]const []const u8 {
    switch (value) {
        .string => |s| return arena.dupe([]const u8, &.{s}),
        .array => |items| {
            const out = try arena.alloc([]const u8, items.items.len);
            for (items.items, out) |item, *o| o.* = if (item == .string) item.string else "";
            return out;
        },
        else => return &.{},
    }
}

/// Finds and reads grynz.toml in the first of `starts` or its closest parent
/// that has one, then the same for the next.
pub fn load(ctx: *Context, starts: []const []const u8, profile: ?[]const u8) Error!void {
    for (starts) |start| {
        var dir = start;
        while (true) {
            if (try ctx.readIn(dir, file_name)) |text| return apply(ctx, dir, text, profile);
            // A repository is the widest scope a config file can have.
            if (try ctx.existsIn(dir, ".git")) break;
            dir = std.fs.path.dirname(dir) orelse break;
        }
    }
    if (profile) |name| return ctx.fail(Exit.usage, "--profile {s} needs a grynz.toml with a [profile.{s}] table", .{ name, name });
}

const Kind = enum { tables, text, words };
const sections = [_]struct { name: []const u8, kind: Kind }{
    .{ .name = "tools", .kind = .words },
    .{ .name = "toolchains", .kind = .text },
    .{ .name = "env", .kind = .text },
    .{ .name = "flags", .kind = .words },
    .{ .name = "commands", .kind = .words },
    .{ .name = "profile", .kind = .tables },
    .{ .name = "project", .kind = .tables },
    .{ .name = "workspace", .kind = .words },
    .{ .name = "watch", .kind = .words },
};
const project_keys = [_][]const u8{ "ecosystem", "depends", "cache", "outputs", "inputs", "env_keys", "solution" };
const workspace_keys = [_][]const u8{ "ignore", "include" };

fn apply(ctx: *Context, dir: []const u8, text: []const u8, profile: ?[]const u8) Error!void {
    const path = try ctx.join(&.{ dir, file_name });
    var diagnostic: toml.Diagnostic = .{};
    const raw = toml.parse(ctx.arena, text, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidToml => return ctx.fail(Exit.usage, "{s}:{d}: this line is not valid TOML", .{ path, diagnostic.line }),
    };
    // A misspelled key that is silently ignored is worse than an error.
    var it = raw.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const section = for (sections) |s| {
            if (std.mem.eql(u8, s.name, name)) break s;
        } else return ctx.fail(Exit.usage, "{s}: unknown table [{s}]", .{ path, name });
        if (entry.value_ptr.* != .object) return ctx.fail(Exit.usage, "{s}: '{s}' must be a table", .{ path, name });
        try validate(ctx, path, name, section.kind, entry.value_ptr.*);
    }

    var env: std.ArrayList(EnvVar) = .empty;
    try collectEnv(ctx, &env, toml.get(raw, &.{"env"}));
    if (profile) |name| {
        const table = toml.get(raw, &.{ "profile", name }) orelse
            return ctx.fail(Exit.usage, "{s} has no [profile.{s}] table", .{ path, name });
        try collectEnv(ctx, &env, toml.get(table, &.{"env"}));
    }
    ctx.config = .{ .root = dir, .raw = raw, .env = env.items, .profile = profile };
}

fn validate(ctx: *Context, path: []const u8, table: []const u8, kind: Kind, value: std.json.Value) Error!void {
    var it = value.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const item = entry.value_ptr.*;
        const valid = switch (kind) {
            .text => item == .string,
            .words => isWords(item),
            .tables => item == .object,
        };
        if (std.mem.eql(u8, table, "toolchains") and !@import("toolchain.zig").isKnown(key))
            return ctx.fail(Exit.usage, "{s}: [toolchains] has an unknown name '{s}'. Known:\n{s}", .{ path, key, try @import("toolchain.zig").names(ctx) });
        if (std.mem.eql(u8, table, "workspace") and !oneOf(&workspace_keys, key))
            return ctx.fail(Exit.usage, "{s}: [workspace] has an unknown key '{s}'", .{ path, key });
        if (std.mem.eql(u8, table, "watch") and !std.mem.eql(u8, key, "ignore"))
            return ctx.fail(Exit.usage, "{s}: [watch] has an unknown key '{s}'", .{ path, key });
        if (!valid) return ctx.fail(Exit.usage, "{s}: [{s}] '{s}' must be {s}", .{
            path, table, key,
            switch (kind) {
                .text => "a string",
                .words => "a string or an array of strings",
                .tables => "a table",
            },
        });
        if (kind != .tables) continue;
        var inner = item.object.iterator();
        while (inner.next()) |sub| {
            const name = sub.key_ptr.*;
            if (std.mem.eql(u8, table, "project")) {
                if (!oneOf(&project_keys, name) or !isWords(sub.value_ptr.*))
                    return ctx.fail(Exit.usage, "{s}: [project.\"{s}\"] has an unknown or invalid key '{s}'", .{ path, key, name });
            } else if (std.mem.eql(u8, name, "env") and sub.value_ptr.* == .object) {
                try validate(ctx, path, "profile.env", .text, sub.value_ptr.*);
            } else if (std.mem.eql(u8, name, "flags") and sub.value_ptr.* == .object) {
                try validate(ctx, path, "profile.flags", .words, sub.value_ptr.*);
            } else return ctx.fail(Exit.usage, "{s}: [profile.{s}] may only contain 'env' and 'flags' tables", .{ path, key });
        }
    }
}

fn oneOf(list: []const []const u8, text: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, text)) return true;
    return false;
}

fn isWords(value: std.json.Value) bool {
    if (value == .string) return true;
    if (value != .array) return false;
    for (value.array.items) |item| if (item != .string) return false;
    return true;
}

fn collectEnv(ctx: *Context, out: *std.ArrayList(EnvVar), table: ?std.json.Value) !void {
    var it = (table orelse return).object.iterator();
    while (it.next()) |entry| try out.append(ctx.arena, .{ .name = entry.key_ptr.*, .value = entry.value_ptr.string });
}
