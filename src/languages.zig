//! Single-file builds and runs. Each language lives in its own file under
//! languages/ and turns a request into a plan; nothing here executes anything.

const std = @import("std");
const builtin = @import("builtin");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;
const Plan = @import("plan.zig").Plan;
const Step = @import("plan.zig").Step;
const Target = @import("target.zig").Target;
const tools = @import("tools.zig");

pub const Request = struct {
    file: []const u8,
    /// Output directory for builds; classpath root when running a .class file.
    out: ?[]const u8 = null,
    /// Extra compiler arguments for builds, program arguments for runs.
    args: []const []const u8 = &.{},
    /// Function to call; Erlang only.
    entry: ?[]const u8 = null,
    release: bool = false,
    /// The system to build for, when it is not this one.
    target: ?Target = null,
};

pub const Planner = *const fn (*Context, Request) Error!Plan;

pub const Language = struct {
    id: []const u8,
    name: []const u8,
    build_ext: []const []const u8 = &.{},
    run_ext: []const []const u8 = &.{},
    build: ?Planner = null,
    run: ?Planner = null,
    /// Whether --target means something here.
    targets: bool = false,
    /// Tools `grynz doctor` reports for this language.
    tools: []const *const tools.Spec,
};

pub const all = [_]Language{
    @import("languages/c.zig").language,
    @import("languages/cpp.zig").language,
    @import("languages/rust.zig").language,
    @import("languages/go.zig").language,
    @import("languages/zig.zig").language,
    @import("languages/java.zig").language,
    @import("languages/kotlin.zig").language,
    @import("languages/python.zig").language,
    @import("languages/javascript.zig").language,
    @import("languages/typescript.zig").language,
    @import("languages/erlang.zig").language,
    @import("languages/elixir.zig").language,
    @import("languages/csharp.zig").language,
    @import("languages/php.zig").language,
    @import("languages/ruby.zig").language,
};

fn has(list: []const []const u8, ext: []const u8) bool {
    for (list) |item| if (std.ascii.eqlIgnoreCase(item, ext)) return true;
    return false;
}

pub fn isSource(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for (all) |l| if (has(l.build_ext, ext) or has(l.run_ext, ext)) return true;
    return false;
}

pub fn build(ctx: *Context, request: Request) Error!Plan {
    const ext = std.fs.path.extension(request.file);
    try requireFile(ctx, request.file);
    for (all) |l| {
        if (has(l.build_ext, ext)) {
            if (request.target != null and !l.targets) return ctx.fail(Exit.usage, "--target has no meaning for {s} files", .{l.name});
            return l.build.?(ctx, request);
        }
        if (has(l.run_ext, ext)) return ctx.fail(
            Exit.usage,
            "{s} files do not need building. Run it directly:  grynz run {s}",
            .{ ext, request.file },
        );
    }
    return unsupported(ctx, request.file);
}

pub fn run(ctx: *Context, request: Request) Error!Plan {
    const ext = std.fs.path.extension(request.file);
    try requireFile(ctx, request.file);
    for (all) |l| if (has(l.run_ext, ext)) return l.run.?(ctx, request);
    return unsupported(ctx, request.file);
}

fn requireFile(ctx: *Context, file: []const u8) Error!void {
    if (!ctx.exists(try ctx.absolute(file))) return ctx.fail(Exit.failure, "no such file: {s}", .{file});
}

fn unsupported(ctx: *Context, file: []const u8) Error {
    var w: std.Io.Writer.Allocating = .init(ctx.arena);
    for (all) |l| for (l.run_ext) |ext| w.writer.print(" {s}", .{ext}) catch return error.OutOfMemory;
    return ctx.fail(Exit.usage, "GRYNZ does not know how to handle '{s}'. Supported:{s}", .{ file, w.written() });
}

// Helpers shared by the language files.

pub const exe_suffix = if (builtin.os.tag == .windows) ".exe" else "";

/// What programs are called on the system being built for.
pub fn suffix(request: Request) []const u8 {
    return if (request.target) |t| t.exeSuffix() else exe_suffix;
}

/// "src/main.c" -> "main"
pub fn stem(file: []const u8) []const u8 {
    return std.fs.path.stem(file);
}

/// Where a build writes "<stem><suffix>".
pub fn output(ctx: *Context, request: Request, ending: []const u8) ![]const u8 {
    const name = try std.mem.concat(ctx.arena, u8, &.{ stem(request.file), ending });
    return if (request.out) |dir| ctx.join(&.{ dir, name }) else name;
}

/// A directory no other GRYNZ process is using. `process.run` creates it before
/// the first step and deletes it after the last one.
pub fn scratchDir(ctx: *Context) ![]const u8 {
    var bytes: [8]u8 = undefined;
    ctx.io.random(&bytes);
    return ctx.join(&.{ ctx.home, "run", &std.fmt.bytesToHex(bytes, .lower) });
}

pub fn concat(ctx: *Context, parts: []const []const []const u8) ![]const []const u8 {
    return std.mem.concat(ctx.arena, []const u8, parts);
}

/// Compiles into a scratch directory, then runs the result.
pub fn compileAndRun(ctx: *Context, request: Request, compile: Planner) Error!Plan {
    const dir = try scratchDir(ctx);
    const compiled = try compile(ctx, .{ .file = request.file, .out = dir, .release = request.release });
    const exe = try ctx.join(&.{ dir, try ctx.print("{s}{s}", .{ stem(request.file), exe_suffix }) });
    const steps = try std.mem.concat(ctx.arena, Step, &.{
        compiled.steps,
        &.{.{ .tool = try tools.program(ctx, exe), .args = request.args }},
    });
    return .{ .steps = steps, .reason = "compiles to a temporary executable, runs it, then removes it", .scratch = dir };
}

test {
    std.testing.refAllDecls(@This());
}
