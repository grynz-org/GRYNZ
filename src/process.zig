//! Runs plans. The rule here is that GRYNZ must be invisible: the child gets
//! our terminal, our exit status is its exit status, and Ctrl-C reaches it.

const std = @import("std");
const builtin = @import("builtin");
const tools = @import("tools.zig");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;
const Plan = @import("plan.zig").Plan;
const Step = @import("plan.zig").Step;

const windows = builtin.os.tag == .windows;

/// How a child ended. Windows exit codes are 32 bits wide and std truncates
/// them to 8, which would turn a code such as 256 into success.
pub const Status = union(enum) {
    code: u32,
    signal: if (windows) noreturn else std.posix.SIG,

    pub const ok: Status = .{ .code = 0 };

    pub fn success(status: Status) bool {
        return switch (status) {
            .code => |code| code == 0,
            .signal => false,
        };
    }

    pub fn shellCode(status: Status) u32 {
        return switch (status) {
            .code => |code| code,
            .signal => |sig| 128 + @as(u32, @intCast(@backingInt(sig))),
        };
    }

    /// Ends GRYNZ the same way the child ended.
    pub fn exit(status: Status) noreturn {
        switch (status) {
            .code => |code| {
                if (windows) std.os.windows.ntdll.RtlExitUserProcess(code);
                std.process.exit(@truncate(code));
            },
            .signal => |sig| {
                if (windows) unreachable;
                // Die by the same signal so the calling shell sees it.
                std.posix.sigaction(sig, &.{
                    .handler = .{ .handler = std.posix.SIG.DFL },
                    .mask = std.posix.sigemptyset(),
                    .flags = 0,
                }, null);
                std.posix.kill(std.posix.system.getpid(), sig) catch {};
                std.process.exit(@truncate(status.shellCode()));
            },
        }
    }
};

/// Fails before anything runs if any step's tool is missing.
pub fn check(ctx: *Context, plan: Plan) Error!void {
    for (plan.steps) |step| {
        if (!step.tool.found) return ctx.fail(Exit.tool_missing, "{s}", .{try tools.missingMessage(ctx, step.tool)});
    }
}

/// Everything a plan needs before its first step.
pub fn prepare(ctx: *Context, plan: Plan) Error!void {
    if (plan.managed) |list| ctx.managed = list;
    const cwd = std.Io.Dir.cwd();
    for ([_]?[]const u8{ plan.scratch, plan.dir }) |maybe| if (maybe) |dir| cwd.createDirPath(ctx.io, dir) catch |err|
        return ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ dir, err });
    for (plan.files) |file| {
        if (std.fs.path.dirname(file.path)) |dir| cwd.createDirPath(ctx.io, dir) catch |err|
            return ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ dir, err });
        cwd.writeFile(ctx.io, .{ .sub_path = file.path, .data = file.data, .flags = .{ .exclusive = true } }) catch |err| {
            if (err != error.PathAlreadyExists) return ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ file.path, err });
        };
    }
}

/// The step with its real program, which may not have existed until now.
pub fn ready(ctx: *Context, step: Step) Error!Step {
    const locate = step.locate orelse return step;
    return locate.find(ctx, step, locate);
}

fn accepts(step: Step, status: Status) bool {
    if (status.success()) return true;
    const other = step.also_success orelse return false;
    return switch (status) {
        .code => |code| code == other,
        .signal => false,
    };
}

/// Runs each step in order and stops at the first one that fails.
pub fn run(ctx: *Context, plan: Plan) Error!Status {
    try check(ctx, plan);
    defer if (plan.scratch) |dir| std.Io.Dir.cwd().deleteTree(ctx.io, dir) catch {};
    try prepare(ctx, plan);
    var result: Status = .ok;
    for (plan.steps) |planned| {
        const step = try ready(ctx, planned);
        const status = if (step.must_be_silent) try runSilent(ctx, step, .stdout()) else status: {
            var child = try spawn(ctx, step, .{});
            break :status try wait(ctx, &child);
        };
        if (accepts(step, status)) continue;
        if (result.success()) result = status;
        if (!plan.keep_going) return result;
    }
    if (result.success()) try removeOutputs(ctx, plan, .stdout());
    return result;
}

/// Runs a step whose output, if there is any, means it failed.
fn runSilent(ctx: *Context, step: Step, out: std.Io.File) Error!Status {
    ctx.out.flush() catch {};
    const result = std.process.run(ctx.arena, ctx.io, .{
        .argv = try step.argv(ctx.arena),
        .cwd = if (step.cwd) |dir| .{ .path = dir } else .inherit,
        .environ_map = try environment(ctx, step.env, &.{}),
        .stdout_limit = .limited(64 << 20),
        .stderr_limit = .limited(64 << 20),
    }) catch |err| return ctx.fail(Exit.cannot_execute, "could not run '{s}': {t}", .{ step.tool.label, err });
    out.writeStreamingAll(ctx.io, result.stdout) catch {};
    out.writeStreamingAll(ctx.io, result.stderr) catch {};
    if (!result.term.success()) return .{ .code = switch (result.term) {
        .exited => |code| code,
        else => 1,
    } };
    return .{ .code = if (result.stdout.len + result.stderr.len > 0) 1 else 0 };
}

/// Deletes `plan.remove`. Files that git tracks are somebody's work, whatever
/// the configuration says, so those are never deleted.
fn removeOutputs(ctx: *Context, plan: Plan, out: std.Io.File) Error!void {
    for (plan.remove) |path| {
        if (try @import("changes.zig").isTracked(ctx, path))
            return ctx.fail(Exit.failure, "{s} contains files tracked by git, so it was not deleted", .{path});
    }
    for (plan.remove) |path| {
        std.Io.Dir.cwd().deleteTree(ctx.io, path) catch |err|
            return ctx.fail(Exit.failure, "cannot delete {s}: {t}. Is something in it still running?", .{ path, err });
        out.writeStreamingAll(ctx.io, try ctx.print("deleted {s}\n", .{path})) catch {};
    }
}

/// Creates a file for `spawnLogged`. On Windows it is append-only, so writers
/// that track their own position cannot overwrite each other.
pub fn createLog(ctx: *Context, path: []const u8) Error!std.Io.File {
    if (!windows) return std.Io.Dir.cwd().createFile(ctx.io, path, .{}) catch |err|
        ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ path, err });
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(ctx.arena, path) catch return error.OutOfMemory;
    const append_and_synchronize = 0x0010_0004;
    const share_all = 7;
    const create_always = 2;
    const inheritable: std.os.windows.SECURITY_ATTRIBUTES = .{
        .nLength = @sizeOf(std.os.windows.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = .TRUE,
    };
    const handle = win.CreateFileW(wide, append_and_synchronize, share_all, &inheritable, create_always, 0x80, null);
    if (handle == std.os.windows.INVALID_HANDLE_VALUE) return ctx.fail(Exit.failure, "cannot create {s}", .{path});
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

var std_handles: std.Io.Mutex = .init;

/// Starts a step with both output streams going to `log` in order.
fn spawnLogged(ctx: *Context, step: Step, log: std.Io.File, extra_env: []const @import("plan.zig").EnvVar) Error!std.process.Child {
    if (!windows) return spawn(ctx, step, .{
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .{ .file = log },
        .extra_env = extra_env,
    });
    // std reopens a file once per stream on Windows, giving each stream its own
    // position, so they overwrite one another. Lend the child our own standard
    // handles instead. GRYNZ's writers hold the original handles directly.
    std_handles.lockUncancelable(ctx.io);
    defer std_handles.unlock(ctx.io);
    const out = win.GetStdHandle(win.std_output);
    const err = win.GetStdHandle(win.std_error);
    _ = win.SetStdHandle(win.std_output, log.handle);
    _ = win.SetStdHandle(win.std_error, log.handle);
    defer {
        _ = win.SetStdHandle(win.std_output, out);
        _ = win.SetStdHandle(win.std_error, err);
    }
    return spawn(ctx, step, .{ .stdin = .ignore, .extra_env = extra_env });
}

/// Like `run`, but sends both output streams to `log` and closes stdin, because
/// several plans may be running at once.
pub fn runLogged(ctx: *Context, plan: Plan, log: std.Io.File) Error!Status {
    defer if (plan.scratch) |dir| std.Io.Dir.cwd().deleteTree(ctx.io, dir) catch {};
    try prepare(ctx, plan);
    // Tools turn colors off when they do not see a terminal.
    const color: []const @import("plan.zig").EnvVar = if (ctx.color) &.{
        .{ .name = "CLICOLOR_FORCE", .value = "1" },
        .{ .name = "FORCE_COLOR", .value = "1" },
        .{ .name = "CARGO_TERM_COLOR", .value = "always" },
    } else &.{};
    var result: Status = .ok;
    for (plan.steps) |planned| {
        const step = try ready(ctx, planned);
        const status = if (step.must_be_silent) try runSilent(ctx, step, log) else status: {
            var child = try spawnLogged(ctx, step, log, color);
            break :status try wait(ctx, &child);
        };
        if (accepts(step, status)) continue;
        if (result.success()) result = status;
        if (!plan.keep_going) return result;
    }
    if (result.success()) try removeOutputs(ctx, plan, log);
    return result;
}

pub const SpawnOptions = struct {
    stdin: std.process.SpawnOptions.StdIo = .inherit,
    stdout: std.process.SpawnOptions.StdIo = .inherit,
    stderr: std.process.SpawnOptions.StdIo = .inherit,
    /// Give the child its own process group so `killTree` can stop all of it.
    own_group: bool = false,
    extra_env: []const @import("plan.zig").EnvVar = &.{},
};

pub fn spawn(ctx: *Context, step: Step, options: SpawnOptions) Error!std.process.Child {
    ctx.out.flush() catch {};
    ctx.err.flush() catch {};
    const env = try environment(ctx, step.env, options.extra_env);
    var child = std.process.spawn(ctx.io, .{
        .argv = try step.argv(ctx.arena),
        .cwd = if (step.cwd) |dir| .{ .path = dir } else .inherit,
        .environ_map = env,
        .stdin = options.stdin,
        .stdout = options.stdout,
        .stderr = options.stderr,
        .pgid = if (!windows and options.own_group) 0 else null,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => ctx.fail(Exit.tool_missing, "could not start '{s}': file not found", .{step.tool.label}),
        else => ctx.fail(Exit.cannot_execute, "could not start '{s}': {t}", .{ step.tool.label, err }),
    };
    if (!options.own_group) interrupts.watch(&child);
    return child;
}

pub fn wait(ctx: *Context, child: *std.process.Child) Error!Status {
    if (windows) {
        const handle = child.id.?;
        _ = win.WaitForSingleObject(handle, win.infinite);
        var code: u32 = 1;
        if (win.GetExitCodeProcess(handle, &code) == 0) code = 1;
        _ = child.wait(ctx.io) catch {};
        return .{ .code = code };
    }
    const pid: i32 = @intCast(child.id.?);
    defer interrupts.unwatch(pid);
    const term = child.wait(ctx.io) catch |err| return ctx.fail(Exit.failure, "lost track of the child process: {t}", .{err});
    return switch (term) {
        .exited => |code| .{ .code = code },
        .signal, .stopped => |sig| .{ .signal = sig },
        .unknown => |code| .{ .code = if (code == 0) 1 else code },
    };
}

/// The child's environment: ours, plus `[env]` from grynz.toml, plus the step's
/// own variables, with GRYNZ-installed toolchains first on PATH.
pub fn environment(
    ctx: *Context,
    step_env: []const @import("plan.zig").EnvVar,
    extra: []const @import("plan.zig").EnvVar,
) !*std.process.Environ.Map {
    const map = try ctx.arena.create(std.process.Environ.Map);
    map.* = try ctx.env.clone(ctx.arena);
    for (ctx.managed) |m| {
        const old = map.get("PATH") orelse "";
        try map.put("PATH", try std.mem.join(ctx.arena, &.{std.fs.path.delimiter}, &.{ m.bin, old }));
        if (std.mem.eql(u8, m.name, "java")) try map.put("JAVA_HOME", std.fs.path.dirname(m.bin).?);
        // Programs built with it look here for their runtime.
        if (std.mem.eql(u8, m.name, "dotnet")) try map.put("DOTNET_ROOT", m.bin);
    }
    for (ctx.config.env) |v| try map.put(v.name, v.value);
    for (step_env) |v| try map.put(v.name, v.value);
    for (extra) |v| try map.put(v.name, v.value);
    return map;
}

/// Runs a tool quietly and returns what it printed, or null if it failed.
pub fn capture(ctx: *Context, argv: []const []const u8, cwd: ?[]const u8) ?[]const u8 {
    const env = environment(ctx, &.{}, &.{}) catch return null;
    const result = std.process.run(ctx.arena, ctx.io, .{
        .argv = argv,
        .cwd = if (cwd) |dir| .{ .path = dir } else .inherit,
        .environ_map = env,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
    }) catch return null;
    if (!result.term.success()) return null;
    // Some tools (java, kotlinc) print their version on stderr.
    return if (std.mem.trim(u8, result.stdout, " \r\n").len > 0) result.stdout else result.stderr;
}

/// Keeps GRYNZ alive while the child decides what to do about Ctrl-C.
pub const interrupts = struct {
    /// Children sharing our terminal; more than one during --all.
    var pids: [64]std.atomic.Value(i32) = @splat(.init(0));

    /// Set when the user interrupts, so schedulers stop starting work.
    pub var requested: std.atomic.Value(bool) = .init(false);

    pub fn install() void {
        if (windows) {
            _ = win.SetConsoleCtrlHandler(&onConsoleEvent, 1);
            return;
        }
        for ([_]std.posix.SIG{ .INT, .QUIT, .TERM, .HUP }) |sig| {
            std.posix.sigaction(sig, &.{
                .handler = .{ .handler = &onSignal },
                .mask = std.posix.sigemptyset(),
                .flags = std.posix.SA.RESTART,
            }, null);
        }
    }

    fn watch(child: *const std.process.Child) void {
        if (windows) return;
        const pid: i32 = @intCast(child.id.?);
        for (&pids) |*slot| if (slot.cmpxchgStrong(0, pid, .monotonic, .monotonic) == null) return;
    }

    fn unwatch(pid: i32) void {
        for (&pids) |*slot| _ = slot.cmpxchgStrong(pid, 0, .monotonic, .monotonic);
    }

    fn onSignal(sig: std.posix.SIG) callconv(.c) void {
        requested.store(true, .monotonic);
        var any = false;
        for (&pids) |*slot| {
            const pid = slot.load(.monotonic);
            if (pid == 0) continue;
            any = true;
            // The terminal already sends INT and QUIT to the child's group.
            if (sig == .TERM or sig == .HUP) std.posix.kill(pid, sig) catch {};
        }
        // Nothing is running on the terminal, so end now.
        if (!any) std.process.exit(@truncate(128 + @as(u32, @intCast(@backingInt(sig)))));
    }

    fn onConsoleEvent(event: u32) callconv(.winapi) c_int {
        requested.store(true, .monotonic);
        // Ctrl-C and Ctrl-Break: the child received it too; wait for it to end.
        return if (event <= 1) 1 else 0;
    }
};

/// On Windows, ties children to GRYNZ so killing GRYNZ does not orphan them.
pub const job = struct {
    var handle: ?std.os.windows.HANDLE = null;

    pub fn install() void {
        if (!windows) return;
        const h = win.CreateJobObjectW(null, null) orelse return;
        setKillOnClose(h, true);
        if (win.AssignProcessToJobObject(h, win.GetCurrentProcess()) == 0) return;
        handle = h;
    }

    /// Called on a normal exit so background daemons that build tools start on
    /// purpose, such as Gradle's, keep running.
    pub fn release() void {
        if (!windows) return;
        if (handle) |h| setKillOnClose(h, false);
    }

    fn setKillOnClose(h: std.os.windows.HANDLE, on: bool) void {
        var info: win.ExtendedLimits = std.mem.zeroes(win.ExtendedLimits);
        if (on) info.basic.limit_flags = win.kill_on_job_close;
        _ = win.SetInformationJobObject(h, win.extended_limit_information, &info, @sizeOf(win.ExtendedLimits));
    }
};

/// A child and everything it starts, stoppable as a unit. Used by watch mode.
pub const Tree = struct {
    child: std.process.Child,
    job_handle: if (windows) ?std.os.windows.HANDLE else void,

    pub fn spawn(ctx: *Context, step: Step) Error!Tree {
        // A background process group may not read the terminal, so no stdin.
        const child = try @import("process.zig").spawn(ctx, step, .{ .stdin = .ignore, .own_group = true });
        if (!windows) return .{ .child = child, .job_handle = {} };
        const h = win.CreateJobObjectW(null, null);
        if (h) |j| _ = win.AssignProcessToJobObject(j, child.id.?);
        return .{ .child = child, .job_handle = h };
    }

    pub fn finished(tree: *Tree, ctx: *Context) ?Status {
        if (windows) {
            if (win.WaitForSingleObject(tree.child.id.?, 0) != 0) return null;
            const status = wait(ctx, &tree.child) catch return .{ .code = 1 };
            tree.closeJob();
            return status;
        }
        const pid = tree.child.id orelse return .ok;
        var raw: if (builtin.link_libc) c_int else i32 = 0;
        const rc = std.posix.system.waitpid(pid, &raw, std.posix.W.NOHANG);
        if (std.posix.errno(rc) != .SUCCESS) return .{ .code = 1 };
        if (rc == 0) return null;
        tree.child.id = null;
        const bits: u32 = @bitCast(raw);
        if (std.posix.W.IFEXITED(bits)) return .{ .code = std.posix.W.EXITSTATUS(bits) };
        return .{ .signal = std.posix.W.TERMSIG(bits) };
    }

    pub fn stop(tree: *Tree, ctx: *Context) void {
        if (windows) {
            if (tree.job_handle) |h| _ = win.TerminateJobObject(h, 1);
            tree.child.kill(ctx.io);
            tree.closeJob();
            return;
        }
        const pid = tree.child.id orelse return;
        std.posix.kill(-pid, .TERM) catch {};
        var waited: usize = 0;
        while (waited < 40) : (waited += 1) {
            if (tree.finished(ctx) != null) return;
            std.Io.sleep(ctx.io, .fromMilliseconds(50), .awake) catch break;
        }
        std.posix.kill(-pid, .KILL) catch {};
        _ = tree.child.wait(ctx.io) catch {};
    }

    fn closeJob(tree: *Tree) void {
        if (!windows) return;
        if (tree.job_handle) |h| std.os.windows.CloseHandle(h);
        tree.job_handle = null;
    }
};

const win = struct {
    const HANDLE = std.os.windows.HANDLE;
    const infinite: u32 = 0xffff_ffff;
    const extended_limit_information: c_int = 9;
    const kill_on_job_close: u32 = 0x2000;

    const ExtendedLimits = extern struct {
        basic: extern struct {
            per_process_user_time: i64,
            per_job_user_time: i64,
            limit_flags: u32,
            min_working_set: usize,
            max_working_set: usize,
            active_process_limit: u32,
            affinity: usize,
            priority_class: u32,
            scheduling_class: u32,
        },
        io_counters: [6]u64,
        process_memory_limit: usize,
        job_memory_limit: usize,
        peak_process_memory: usize,
        peak_job_memory: usize,
    };

    const std_output: u32 = @bitCast(@as(i32, -11));
    const std_error: u32 = @bitCast(@as(i32, -12));

    extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetStdHandle(u32, ?HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*const std.os.windows.SECURITY_ATTRIBUTES, u32, u32, ?HANDLE) callconv(.winapi) HANDLE;
    extern "kernel32" fn WaitForSingleObject(HANDLE, u32) callconv(.winapi) u32;
    extern "kernel32" fn GetExitCodeProcess(HANDLE, *u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleCtrlHandler(*const fn (u32) callconv(.winapi) c_int, c_int) callconv(.winapi) c_int;
    extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetInformationJobObject(HANDLE, c_int, *const anyopaque, u32) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(HANDLE, HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateJobObject(HANDLE, u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
};
