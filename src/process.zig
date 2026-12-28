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

/// Runs each step in order and stops at the first one that fails.
pub fn run(ctx: *Context, plan: Plan) Error!Status {
    try check(ctx, plan);
    defer if (plan.scratch) |dir| std.Io.Dir.cwd().deleteTree(ctx.io, dir) catch {};
    if (plan.scratch) |dir| {
        std.Io.Dir.cwd().createDirPath(ctx.io, dir) catch |err|
            return ctx.fail(Exit.failure, "cannot create {s}: {t}", .{ dir, err });
    }
    for (plan.steps) |step| {
        var child = try spawn(ctx, step, .{});
        const status = try wait(ctx, &child);
        if (!status.success()) return status;
    }
    return .ok;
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
    defer interrupts.unwatch();
    if (windows) {
        const handle = child.id.?;
        _ = win.WaitForSingleObject(handle, win.infinite);
        var code: u32 = 1;
        if (win.GetExitCodeProcess(handle, &code) == 0) code = 1;
        _ = child.wait(ctx.io) catch {};
        return .{ .code = code };
    }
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
    if (ctx.managed_bins.len > 0) {
        const delimiter = [1]u8{std.fs.path.delimiter};
        const managed = try std.mem.join(ctx.arena, &delimiter, ctx.managed_bins);
        const old = map.get("PATH") orelse "";
        try map.put("PATH", try std.mem.join(ctx.arena, &delimiter, &.{ managed, old }));
        for (ctx.managed_bins) |bin| {
            if (std.mem.indexOf(u8, bin, "java") != null) try map.put("JAVA_HOME", std.fs.path.dirname(bin).?);
        }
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
    var child_pid: std.atomic.Value(i32) = .init(0);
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
        if (!windows) child_pid.store(@intCast(child.id.?), .monotonic);
    }

    fn unwatch() void {
        child_pid.store(0, .monotonic);
    }

    fn onSignal(sig: std.posix.SIG) callconv(.c) void {
        requested.store(true, .monotonic);
        const pid = child_pid.load(.monotonic);
        if (pid == 0) {
            // Nothing is running on the terminal, so end now.
            std.process.exit(@truncate(128 + @as(u32, @intCast(@backingInt(sig)))));
        }
        // The terminal already sends INT and QUIT to the child's group.
        if (sig == .TERM or sig == .HUP) std.posix.kill(pid, sig) catch {};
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
        var raw: if (builtin.link_libc) c_int else u32 = 0;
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

    extern "kernel32" fn WaitForSingleObject(HANDLE, u32) callconv(.winapi) u32;
    extern "kernel32" fn GetExitCodeProcess(HANDLE, *u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleCtrlHandler(*const fn (u32) callconv(.winapi) c_int, c_int) callconv(.winapi) c_int;
    extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetInformationJobObject(HANDLE, c_int, *const anyopaque, u32) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(HANDLE, HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateJobObject(HANDLE, u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
};
