//! Command-line parsing. For `run`, everything after the target belongs to the
//! program; for other commands, everything after `--` belongs to the tool.

const std = @import("std");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;

pub const Command = enum { info, new, setup, build, run, @"test", lint, fix, fmt, clean, deps, doctor, graph, toolchain, cache, upgrade, completions, help, version };

pub const Options = struct {
    command: Command = .info,
    /// `grynz watch <command>`
    watch: bool = false,
    targets: []const []const u8 = &.{},
    /// Arguments handed over untouched.
    args: []const []const u8 = &.{},
    out: ?[]const u8 = null,
    entry: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    as: ?[]const u8 = null,
    bin: ?[]const u8 = null,
    jobs: ?[]const u8 = null,
    all: bool = false,
    keep_going: bool = false,
    changed: bool = false,
    since: ?[]const u8 = null,
    check: bool = false,
    no_cache: bool = false,
    release: bool = false,
    /// --target; `target` below is a file or directory.
    platform: ?[]const u8 = null,
    dry_run: bool = false,
    json: bool = false,
    quiet: bool = false,
    languages: bool = false,

    pub fn target(options: Options) ?[]const u8 {
        return if (options.targets.len > 0) options.targets[0] else null;
    }
};

const work = [_]Command{ .build, .run, .@"test", .lint, .fix, .fmt, .clean, .deps };
const many = [_]Command{ .build, .@"test", .lint, .fix, .fmt, .clean, .deps };
const many_or_setup = many ++ [_]Command{.setup};
const work_or_setup = work ++ [_]Command{.setup};

pub const Flag = struct {
    long: []const u8,
    short: ?[]const u8 = null,
    field: []const u8,
    commands: []const Command = &work,
    help: []const u8,
};

pub const flags = [_]Flag{
    .{ .long = "--all", .short = "-a", .field = "all", .commands = &many, .help = "every project in the repository, in dependency order" },
    .{ .long = "--changed", .short = "-c", .field = "changed", .commands = &many, .help = "like --all, but only what your changes affect" },
    .{ .long = "--since", .field = "since", .commands = &many, .help = "like --changed, compared with this branch or commit" },
    .{ .long = "--check", .field = "check", .commands = &.{ .fmt, .upgrade }, .help = "only report: unformatted files, or a newer grynz" },
    .{ .long = "--jobs", .short = "-j", .field = "jobs", .commands = &many_or_setup, .help = "projects to run at once with --all" },
    .{ .long = "--keep-going", .short = "-k", .field = "keep_going", .commands = &many_or_setup, .help = "with --all, continue after a failure" },
    .{ .long = "--no-cache", .field = "no_cache", .commands = &many, .help = "with --all, neither read nor write the cache" },
    .{ .long = "--release", .short = "-r", .field = "release", .commands = &.{ .build, .run, .@"test" }, .help = "build with optimizations" },
    .{ .long = "--target", .short = "-t", .field = "platform", .commands = &.{.build}, .help = "build for another system: linux, macos or windows, with -x64 or -arm64" },
    .{ .long = "--bin", .short = "-b", .field = "bin", .commands = &.{ .build, .run }, .help = "which program or script to use" },
    .{ .long = "--as", .field = "as", .help = "which ecosystem, when a directory has several" },
    .{ .long = "--out", .short = "-o", .field = "out", .commands = &.{ .build, .run }, .help = "output directory for a single file" },
    .{ .long = "--entry", .field = "entry", .commands = &.{.run}, .help = "Erlang function to call (default: main)" },
    .{ .long = "--profile", .short = "-p", .field = "profile", .commands = &work_or_setup, .help = "apply [profile.<name>] from grynz.toml" },
    .{ .long = "--dry-run", .short = "-n", .field = "dry_run", .commands = &(work_or_setup ++ [_]Command{.new}), .help = "show the commands without running them" },
    .{ .long = "--json", .field = "json", .commands = &.{ .info, .build, .run, .@"test", .lint, .fix, .fmt, .clean, .deps, .doctor, .graph }, .help = "machine-readable output; runs nothing" },
    .{ .long = "--languages", .field = "languages", .commands = &.{.doctor}, .help = "check every supported language" },
    .{ .long = "--quiet", .short = "-q", .field = "quiet", .commands = &(work ++ [_]Command{.new}), .help = "do not print the command being run" },
};

pub fn parse(ctx: *Context, argv: []const []const u8) Error!Options {
    var options: Options = .{};
    if (argv.len == 0) return options;
    var i: usize = 1;
    const word = argv[0];
    if (eql(word, "--version") or eql(word, "-V")) return .{ .command = .version };
    if (eql(word, "--help") or eql(word, "-h")) return .{ .command = .help };
    if (eql(word, "watch")) {
        options.watch = true;
        options.command = .run;
        if (argv.len > 1) if (std.meta.stringToEnum(Command, argv[1])) |c| {
            if (std.mem.indexOfScalar(Command, &.{ .build, .run, .@"test" }, c) == null)
                return ctx.fail(Exit.usage, "watch works with build, run and test, not '{t}'", .{c});
            options.command = c;
            i = 2;
        };
    } else if (word.len > 0 and word[0] == '-') {
        i = 0;
    } else options.command = std.meta.stringToEnum(Command, word) orelse {
        if (@import("languages.zig").isSource(word))
            return ctx.fail(Exit.usage, "unknown command '{s}'. To run a file:  grynz run {s}", .{ word, word });
        return ctx.fail(Exit.usage, "unknown command '{s}'. Run 'grynz help' to see what is available.", .{word});
    };

    var targets: std.ArrayList([]const u8) = .empty;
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
    // Setting up always looks at the whole repository, or the named parts.
    if (options.command == .setup or options.changed or options.since != null) options.all = true;
    if (options.watch and (options.all or options.json or options.dry_run))
        return ctx.fail(Exit.usage, "watch cannot be combined with --all, --changed, --since, --json or --dry-run", .{});
    if (!options.all) for ([_]struct { bool, []const u8 }{
        .{ options.jobs != null, "--jobs" }, .{ options.keep_going, "--keep-going" }, .{ options.no_cache, "--no-cache" },
    }) |only| if (only[0]) return ctx.fail(Exit.usage, "{s} only applies together with --all", .{only[1]});
    return options;
}

fn parseFlag(ctx: *Context, options: *Options, argv: []const []const u8, i: *usize) Error!void {
    const arg = argv[i.*];
    const equals = std.mem.indexOfScalar(u8, arg, '=');
    const name = if (equals) |e| arg[0..e] else arg;
    inline for (flags) |flag| {
        if (eql(name, flag.long) or (flag.short != null and eql(name, flag.short.?))) {
            if (std.mem.indexOfScalar(Command, flag.commands, options.command) == null)
                return ctx.fail(Exit.usage, "{s} does not apply to 'grynz {t}'", .{ flag.long, options.command });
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

pub const command_help = [_]struct { []const u8, []const u8, []const u8 }{
    .{ "new", "<language> <name>", "start a project; without arguments, list the languages" },
    .{ "setup", "[dir...]", "install the toolchains and dependencies a repository needs" },
    .{ "build", "[file|dir]", "compile a source file, or build the project" },
    .{ "run", "[file|dir] [args]", "run a source file or the project" },
    .{ "test", "[dir]", "run the project's tests" },
    .{ "lint", "[dir]", "look for problems with the project's linter" },
    .{ "fix", "[dir]", "let the project's linter repair what it can" },
    .{ "fmt", "[dir]", "format the code with the project's formatter" },
    .{ "clean", "[dir]", "delete what builds have produced" },
    .{ "deps", "[dir]", "install the project's dependencies" },
    .{ "watch", "[build|run|test] ...", "do it again whenever files change" },
    .{ "doctor", "", "compare required tools with installed ones" },
    .{ "graph", "", "list the repository's projects and their dependencies" },
    .{ "toolchain", "list|install|remove", "manage toolchains installed by GRYNZ" },
    .{ "cache", "[clear]", "show or delete the build cache" },
    .{ "upgrade", "", "replace grynz itself with the newest release" },
    .{ "completions", "<shell>", "print completions for bash, zsh, fish or powershell" },
    .{ "help", "", "show this text" },
};

pub fn writeHelp(w: *std.Io.Writer) !void {
    try w.writeAll("Usage: grynz <command> [options] [target] [-- arguments]\n" ++
        "       grynz                  show what this project is and what would run\n\nCommands:\n");
    for (command_help) |c| try w.print("  {s: <12}{s: <24}{s}\n", .{ c[0], c[1], c[2] });
    try w.writeAll("\nOptions:\n");
    inline for (flags) |flag| {
        const takes_value = @FieldType(Options, flag.field) != bool;
        const spelled = comptime (if (flag.short) |s| s ++ ", " else "    ") ++ flag.long ++ (if (takes_value) " <value>" else "");
        try w.print("  {s: <26}{s}\n", .{ spelled, flag.help });
    }
    try w.writeAll(
        \\
        \\With 'run', options go before the file or directory; everything after it is
        \\passed to the program. The exit status is that of the program or tool that
        \\ran. GRYNZ's own errors are 1, 2 for wrong usage and 127 for a missing tool.
        \\
    );
}
