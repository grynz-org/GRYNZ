//! A plan is what GRYNZ intends to run. Language and project code only builds
//! plans; `process.zig` is the only place that executes them. That keeps every
//! decision inspectable through --dry-run and --json.

const std = @import("std");
const tools = @import("tools.zig");
const Context = @import("context.zig").Context;
const Error = @import("context.zig").Error;
const Managed = @import("context.zig").Managed;

pub const EnvVar = struct { name: []const u8, value: []const u8 };

pub const Step = struct {
    tool: tools.Resolved,
    args: []const []const u8 = &.{},
    /// Absolute directory to run in; null means the current directory.
    cwd: ?[]const u8 = null,
    env: []const EnvVar = &.{},
    /// For checkers that report problems but still exit with success, such as
    /// `gofmt -l`: any output counts as a failure.
    must_be_silent: bool = false,
    /// An exit status other than 0 that this tool uses for success.
    also_success: ?u32 = null,
    /// For programs whose path is only known once the steps before have run.
    locate: ?Locate = null,

    pub fn argv(step: Step, arena: std.mem.Allocator) ![]const []const u8 {
        return std.mem.concat(arena, []const u8, &.{ step.tool.argv, step.args });
    }
};

pub const Locate = struct {
    /// Returns the step with its real program.
    find: *const fn (*Context, Step, Locate) Error!Step,
    /// The program asked for, when there may be several.
    name: ?[]const u8 = null,
    mode: []const u8 = "",
};

/// A file to create before the first step. An existing one is left alone.
pub const File = struct {
    path: []const u8,
    data: []const u8 = "",
    /// Not worth mentioning, because no person will look at it.
    internal: bool = false,
};

pub const Plan = struct {
    steps: []const Step,
    /// One sentence saying why this is the right command.
    reason: []const u8 = "",
    /// Scratch directory removed once the plan finishes.
    scratch: ?[]const u8 = null,
    /// Installed toolchains the project uses; null keeps the current ones.
    managed: ?[]const Managed = null,
    /// Directory to create first.
    dir: ?[]const u8 = null,
    files: []const File = &.{},
    /// Absolute paths of build output to delete after the steps.
    remove: []const []const u8 = &.{},
    /// Run the remaining steps after one fails, to report everything at once.
    keep_going: bool = false,

    pub fn one(arena: std.mem.Allocator, step: Step, reason: []const u8) !Plan {
        const steps = try arena.alloc(Step, 1);
        steps[0] = step;
        return .{ .steps = steps, .reason = reason };
    }
};

/// Renders a step the way a person would type it.
pub fn display(arena: std.mem.Allocator, step: Step) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    for (step.env) |v| {
        w.writer.print("{s}=", .{v.name}) catch return error.OutOfMemory;
        writeWord(&w.writer, v.value) catch return error.OutOfMemory;
        w.writer.writeByte(' ') catch return error.OutOfMemory;
    }
    writeWord(&w.writer, step.tool.label) catch return error.OutOfMemory;
    const rest = [_][]const []const u8{ step.tool.argv[@min(1, step.tool.argv.len)..], step.args };
    for (rest) |words| for (words) |word| {
        w.writer.writeByte(' ') catch return error.OutOfMemory;
        writeWord(&w.writer, word) catch return error.OutOfMemory;
    };
    return w.written();
}

/// Every command and deletion of a plan as text.
pub fn describe(ctx: *Context, plan: Plan) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    for (plan.steps) |step| {
        const text = try display(ctx.arena, step);
        // The temporary directory has a random name nobody needs to see.
        try lines.append(ctx.arena, if (plan.scratch) |dir| try std.mem.replaceOwned(u8, ctx.arena, text, dir, "<temp>") else text);
    }
    for (plan.remove) |path| try lines.append(ctx.arena, try ctx.print("delete {s}", .{path}));
    return lines.items;
}

pub fn allFound(plan: Plan) bool {
    for (plan.steps) |step| if (!step.tool.found) return false;
    return true;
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
        try js.objectField("must_be_silent");
        try js.write(step.must_be_silent);
        try js.endObject();
    }
    try js.endArray();
    try js.objectField("create");
    try js.beginArray();
    for (plan.files) |file| if (!file.internal) try js.write(file.path);
    try js.endArray();
    try js.objectField("delete");
    try js.write(plan.remove);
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
