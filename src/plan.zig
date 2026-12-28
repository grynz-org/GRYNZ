//! A plan is what GRYNZ intends to run. Language and project code only builds
//! plans; `process.zig` is the only place that executes them. That keeps every
//! decision inspectable through --dry-run and --json.

const std = @import("std");
const tools = @import("tools.zig");
const Context = @import("context.zig").Context;
const Managed = @import("context.zig").Managed;

pub const EnvVar = struct { name: []const u8, value: []const u8 };

pub const Step = struct {
    tool: tools.Resolved,
    args: []const []const u8 = &.{},
    /// Absolute directory to run in; null means the current directory.
    cwd: ?[]const u8 = null,
    env: []const EnvVar = &.{},

    pub fn argv(step: Step, arena: std.mem.Allocator) ![]const []const u8 {
        return std.mem.concat(arena, []const u8, &.{ step.tool.argv, step.args });
    }
};

pub const Plan = struct {
    steps: []const Step,
    /// One sentence saying why this is the right command.
    reason: []const u8 = "",
    /// Scratch directory removed once the plan finishes.
    scratch: ?[]const u8 = null,
    /// Installed toolchains the project uses; null keeps the current ones.
    managed: ?[]const Managed = null,

    pub fn one(arena: std.mem.Allocator, step: Step, reason: []const u8) !Plan {
        const steps = try arena.alloc(Step, 1);
        steps[0] = step;
        return .{ .steps = steps, .reason = reason };
    }
};

/// Renders a step the way a person would type it.
pub fn display(arena: std.mem.Allocator, step: Step) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    writeWord(&w.writer, step.tool.label) catch return error.OutOfMemory;
    const rest = [_][]const []const u8{ step.tool.argv[@min(1, step.tool.argv.len)..], step.args };
    for (rest) |words| for (words) |word| {
        w.writer.writeByte(' ') catch return error.OutOfMemory;
        writeWord(&w.writer, word) catch return error.OutOfMemory;
    };
    return w.written();
}

fn writeWord(w: *std.Io.Writer, word: []const u8) !void {
    const plain = word.len > 0 and std.mem.indexOfAny(u8, word, " \t\"'$&|<>()*?;") == null;
    if (plain) return w.writeAll(word);
    try w.writeByte('"');
    for (word) |c| {
        if (c == '"') try w.writeByte('\\');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

pub fn writeJson(ctx: *Context, js: *std.json.Stringify, plan: Plan) !void {
    try js.beginObject();
    try js.objectField("reason");
    try js.write(plan.reason);
    try js.objectField("steps");
    try js.beginArray();
    for (plan.steps) |step| {
        try js.beginObject();
        try js.objectField("argv");
        try js.write(try step.argv(ctx.arena));
        try js.objectField("cwd");
        try js.write(step.cwd orelse ctx.cwd);
        try js.objectField("env");
        try js.beginObject();
        for (step.env) |v| {
            try js.objectField(v.name);
            try js.write(v.value);
        }
        try js.endObject();
        try js.objectField("tool_found");
        try js.write(step.tool.found);
        try js.endObject();
    }
    try js.endArray();
    try js.endObject();
}

test display {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const step: Step = .{
        .tool = .{ .label = "gcc", .argv = &.{"/usr/bin/gcc"}, .found = true, .spec = &tools.cc },
        .args = &.{ "my file.c", "-o", "out" },
    };
    try std.testing.expectEqualStrings("gcc \"my file.c\" -o out", try display(arena_state.allocator(), step));
}
