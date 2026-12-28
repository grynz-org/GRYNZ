//! Command-line parsing. For `run`, everything after the target belongs to the
//! program; for other commands, everything after `--` belongs to the tool.

const std = @import("std");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;

pub const Command = enum { build, run, help, version };

pub const Options = struct {
    command: Command = .help,
    /// Positional arguments: the file for build and run.
    targets: []const []const u8 = &.{},
    /// Arguments handed over untouched.
    args: []const []const u8 = &.{},
    out: ?[]const u8 = null,
    entry: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    release: bool = false,
    dry_run: bool = false,
    json: bool = false,
    quiet: bool = false,

    pub fn target(options: Options) ?[]const u8 {
        return if (options.targets.len > 0) options.targets[0] else null;
    }
};

const Flag = struct {
    long: []const u8,
    short: ?[]const u8 = null,
    field: []const u8,
    commands: []const Command = &.{ .build, .run },
};

const flags = [_]Flag{
    .{ .long = "--out", .short = "-o", .field = "out" },
    .{ .long = "--entry", .field = "entry", .commands = &.{.run} },
    .{ .long = "--profile", .short = "-p", .field = "profile" },
    .{ .long = "--release", .short = "-r", .field = "release" },
    .{ .long = "--dry-run", .short = "-n", .field = "dry_run" },
    .{ .long = "--json", .field = "json" },
    .{ .long = "--quiet", .short = "-q", .field = "quiet" },
};

pub fn parse(ctx: *Context, argv: []const []const u8) Error!Options {
    var options: Options = .{};
    if (argv.len == 0) return options;
    const word = argv[0];
    if (eql(word, "--version") or eql(word, "-V")) return .{ .command = .version };
    if (eql(word, "--help") or eql(word, "-h")) return .{ .command = .help };
    options.command = std.meta.stringToEnum(Command, word) orelse {
        if (@import("languages.zig").isSource(word))
            return ctx.fail(Exit.usage, "unknown command '{s}'. To run a file:  grynz run {s}", .{ word, word });
        return ctx.fail(Exit.usage, "unknown command '{s}'. Run 'grynz help' to see what is available.", .{word});
    };

    var targets: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (eql(arg, "--")) {
            options.args = argv[i + 1 ..];
            break;
        }
        if (arg.len > 1 and arg[0] == '-') {
            if (eql(arg, "--help") or eql(arg, "-h")) return .{ .command = .help };
            try parseFlag(ctx, &options, argv, &i);
            continue;
        }
        try targets.append(ctx.arena, arg);
        if (options.command == .run) {
            const rest = argv[i + 1 ..];
            options.args = if (rest.len > 0 and eql(rest[0], "--")) rest[1..] else rest;
            break;
        }
    }
    options.targets = targets.items;
    return options;
}

fn parseFlag(ctx: *Context, options: *Options, argv: []const []const u8, i: *usize) Error!void {
    const arg = argv[i.*];
    const equals = std.mem.indexOfScalar(u8, arg, '=');
    const name = if (equals) |e| arg[0..e] else arg;
    inline for (flags) |flag| {
        if (eql(name, flag.long) or (flag.short != null and eql(name, flag.short.?))) {
            const allowed = for (flag.commands) |c| {
                if (c == options.command) break true;
            } else false;
            if (!allowed) return ctx.fail(Exit.usage, "{s} does not apply to 'grynz {t}'", .{ flag.long, options.command });
            const field = &@field(options, flag.field);
            if (@TypeOf(field.*) == bool) {
                if (equals != null) return ctx.fail(Exit.usage, "{s} does not take a value", .{flag.long});
                field.* = true;
            } else if (equals) |e| {
                field.* = arg[e + 1 ..];
            } else {
                i.* += 1;
                if (i.* >= argv.len) return ctx.fail(Exit.usage, "{s} needs a value", .{flag.long});
                field.* = argv[i.*];
            }
            return;
        }
    }
    return ctx.fail(Exit.usage, "unknown option '{s}'. To pass it to the underlying tool, put it after '--'.", .{arg});
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const help =
    \\Usage: grynz <command> [options] [target] [-- arguments]
    \\
    \\Commands:
    \\  build <file>          Compile a source file
    \\  run <file> [args]     Run a source file; everything after the file goes to it
    \\  help                  Show this text
    \\
    \\Options (before the file when using run):
    \\  -o, --out <dir>       Where to put build output
    \\  -r, --release         Build with optimizations
    \\  -p, --profile <name>  Apply [profile.<name>] from grynz.toml
    \\  -n, --dry-run         Show the commands without running them
    \\      --json            Print the plan as JSON without running it
    \\  -q, --quiet           Do not print the command being run
    \\      --entry <name>    Erlang function to call (default: main)
    \\  -V, --version         Print the version
    \\
    \\Exit status is the status of the tool or program that ran. GRYNZ's own
    \\errors are 1, 2 for wrong usage, and 127 when a tool is not installed.
    \\
;
