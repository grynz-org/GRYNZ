const std = @import("std");
const eco = @import("../ecosystem.zig");
const tools = @import("../tools.zig");
const toml = @import("../toml.zig");
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Exit = @import("../context.zig").Exit;
const Plan = @import("../plan.zig").Plan;
const Step = @import("../plan.zig").Step;

pub const ecosystem: eco.Ecosystem = .{
    .id = "python",
    .name = "Python",
    .manifests = &.{ "pyproject.toml", "setup.py", "requirements.txt", "Pipfile" },
    .plan = plan,
    .needs = needs,
    .covers = covers,
    .projectName = projectName,
    .links = links,
};

const Manager = enum { uv, poetry, plain };

fn managerFor(ctx: *Context, dir: []const u8, doc: std.json.Value) Error!Manager {
    if (try ctx.existsIn(dir, "uv.lock") or toml.get(doc, &.{ "tool", "uv" }) != null) return .uv;
    // What `uv init` writes; uv adds its lockfile later.
    if (std.mem.eql(u8, toml.string(doc, &.{ "build-system", "build-backend" }) orelse "", "uv_build")) return .uv;
    if (try ctx.existsIn(dir, "poetry.lock") or toml.get(doc, &.{ "tool", "poetry" }) != null) return .poetry;
    return .plain;
}

/// The project's own virtual environment when it has one.
fn interpreter(ctx: *Context, dir: []const u8) Error!tools.Resolved {
    if (try ctx.config.tool(ctx.arena, "python") == null) for ([_][]const u8{ ".venv", "venv" }) |venv| {
        if (try venvProgram(ctx, dir, venv, "python")) |tool| return tool;
    };
    return tools.resolve(ctx, &tools.python);
}

fn venvProgram(ctx: *Context, dir: []const u8, venv: []const u8, name: []const u8) Error!?tools.Resolved {
    const bin = if (@import("builtin").os.tag == .windows) "Scripts" else "bin";
    const path = try tools.find(ctx, try ctx.join(&.{ dir, venv, bin, name })) orelse return null;
    return .{
        .label = try ctx.print("{s}/{s}/{s}", .{ venv, bin, name }),
        .argv = try ctx.arena.dupe([]const u8, &.{path}),
        .found = true,
        .spec = &tools.python,
    };
}

/// Runs `python <args>` inside whatever environment the project uses.
fn inEnvironment(ctx: *Context, r: eco.Request, manager: Manager, args: []const []const u8, reason: []const u8) Error!Plan {
    switch (manager) {
        .uv => return eco.single(ctx, r, &tools.uv, &.{ &.{ "run", "python" }, args, r.args }, reason),
        .poetry => return eco.single(ctx, r, &tools.poetry, &.{ &.{ "run", "python" }, args, r.args }, reason),
        .plain => return .one(ctx.arena, .{
            .tool = try interpreter(ctx, r.dir),
            .args = try std.mem.concat(ctx.arena, []const u8, &.{ args, r.args }),
            .cwd = r.dir,
        }, reason),
    }
}

fn plan(ctx: *Context, r: eco.Request) Error!Plan {
    const doc = try eco.readToml(ctx, r.dir, "pyproject.toml") orelse .null;
    const manager = try managerFor(ctx, r.dir, doc);
    switch (r.action) {
        .build => {
            const packaged = toml.get(doc, &.{"build-system"}) != null or try ctx.existsIn(r.dir, "setup.py");
            if (!packaged) return ctx.inapplicable("this Python project has no [build-system], so there is nothing to build", .{});
            return switch (manager) {
                .uv => eco.single(ctx, r, &tools.uv, &.{ &.{"build"}, r.args }, "pyproject.toml, managed by uv"),
                .poetry => eco.single(ctx, r, &tools.poetry, &.{ &.{"build"}, r.args }, "pyproject.toml, managed by Poetry"),
                .plain => inEnvironment(ctx, r, manager, &.{ "-m", "build" }, "builds a wheel and sdist with the 'build' package"),
            };
        },
        .@"test" => {
            if (try usesPytest(ctx, r.dir)) return inEnvironment(ctx, r, manager, &.{ "-m", "pytest" }, "the project uses pytest");
            for ([_][]const u8{ "tests", "test" }) |name| {
                if (ctx.isDir(try ctx.join(&.{ r.dir, name })))
                    return inEnvironment(ctx, r, manager, &.{ "-m", "unittest", "discover", "-s", name }, "a test directory and no sign of pytest");
            }
            return ctx.inapplicable("found no tests in this Python project", .{});
        },
        .deps => {
            if (manager == .uv) return eco.single(ctx, r, &tools.uv, &.{ &.{"sync"}, r.args }, "managed by uv");
            if (manager == .poetry) return eco.single(ctx, r, &tools.poetry, &.{ &.{"install"}, r.args }, "managed by Poetry");
            const what: []const []const u8 = if (try ctx.existsIn(r.dir, "requirements.txt")) &.{ "-r", "requirements.txt" } else &.{ "-e", "." };
            const python = try interpreter(ctx, r.dir);
            const has_venv = !std.mem.eql(u8, python.label, "python") and std.mem.indexOfScalar(u8, python.label, '/') != null;
            const install = [_][]const []const u8{ &.{ "-m", "pip", "install" }, what, r.args };
            if (has_venv) return .one(ctx.arena, .{
                .tool = python,
                .args = try std.mem.concat(ctx.arena, []const u8, &install),
                .cwd = r.dir,
            }, "installs into the project's virtual environment");
            // Never install into the system Python.
            const bin = if (@import("builtin").os.tag == .windows) ".venv/Scripts/python.exe" else ".venv/bin/python";
            return .{ .reason = "creates .venv so nothing lands in the system Python", .steps = try ctx.arena.dupe(Step, &.{
                .{ .tool = python, .args = &.{ "-m", "venv", ".venv" }, .cwd = r.dir },
                .{
                    .tool = .{ .label = bin, .argv = try ctx.arena.dupe([]const u8, &.{try ctx.join(&.{ r.dir, bin })}), .found = true, .spec = &tools.python },
                    .args = try std.mem.concat(ctx.arena, []const u8, &install),
                    .cwd = r.dir,
                },
            }) };
        },
        .fmt, .lint, .fix => {
            const tool = try checker(ctx, r.dir, doc, r.action) orelse return if (r.action == .fix)
                ctx.inapplicable("this Python project sets up no linter that can fix what it finds (Ruff)", .{})
            else if (r.action == .fmt)
                ctx.inapplicable("this Python project sets up no formatter GRYNZ knows (Ruff or Black)", .{})
            else
                ctx.inapplicable("this Python project sets up no linter GRYNZ knows (Ruff or Flake8)", .{});
            const args: []const []const u8 = switch (tool) {
                .ruff => if (r.action == .lint) &.{ "check", "." } else if (r.action == .fix) &.{ "check", "--fix", "." } else if (r.check) &.{ "format", "--check", "." } else &.{ "format", "." },
                .black => if (r.check) &.{ "--check", "." } else &.{"."},
                .flake8 => &.{},
            };
            return runTool(ctx, r, manager, @tagName(tool), args);
        },
        .clean => return ctx.inapplicable("Python has no standard way to clean a project. List what the build produces as  outputs  in grynz.toml to have it deleted", .{}),
        .run => return runPlan(ctx, r, manager, doc),
    }
}

const Checker = enum { ruff, black, flake8 };

fn checker(ctx: *Context, dir: []const u8, doc: std.json.Value, action: eco.Action) Error!?Checker {
    if (action == .fmt and toml.get(doc, &.{ "tool", "black" }) != null) return .black;
    if (toml.get(doc, &.{ "tool", "ruff" }) != null or try ctx.existsIn(dir, "ruff.toml") or try ctx.existsIn(dir, ".ruff.toml")) return .ruff;
    if (action == .lint and (try ctx.existsIn(dir, ".flake8") or
        eco.contains(try ctx.readIn(dir, "setup.cfg"), "[flake8]") or eco.contains(try ctx.readIn(dir, "tox.ini"), "[flake8]"))) return .flake8;
    return null;
}

/// Projects often configure these tools without depending on them, because an
/// editor or pre-commit supplies them.
fn runTool(ctx: *Context, r: eco.Request, manager: Manager, name: []const u8, args: []const []const u8) Error!Plan {
    const reason = "configured in this project";
    switch (manager) {
        .uv => {
            const listed = eco.contains(try eco.fileAbove(ctx, r.dir, "uv.lock"), try ctx.print("name = \"{s}\"", .{name}));
            const via: []const []const u8 = if (listed) &.{"run"} else &.{ "tool", "run" };
            return eco.single(ctx, r, &tools.uv, &.{ via, try ctx.arena.dupe([]const u8, &.{name}), args, r.args }, reason);
        },
        .poetry => return eco.single(ctx, r, &tools.poetry, &.{ try ctx.arena.dupe([]const u8, &.{ "run", name }), args, r.args }, reason),
        .plain => {},
    }
    var tool: ?tools.Resolved = null;
    for ([_][]const u8{ ".venv", "venv" }) |venv| if (tool == null) {
        tool = try venvProgram(ctx, r.dir, venv, name);
    };
    return .one(ctx.arena, .{
        .tool = tool orelse try eco.projectTool(ctx, name, try tools.find(ctx, name)),
        .args = try std.mem.concat(ctx.arena, []const u8, &.{ args, r.args }),
        .cwd = r.dir,
    }, reason);
}

/// These tools work on everything below the directory they start in.
fn covers(ctx: *Context, dir: []const u8, action: eco.Action) Error!bool {
    if (action != .fmt and action != .lint and action != .fix) return false;
    return try checker(ctx, dir, try eco.readToml(ctx, dir, "pyproject.toml") orelse .null, action) != null;
}

fn runPlan(ctx: *Context, r: eco.Request, manager: Manager, doc: std.json.Value) Error!Plan {
    const scripts = toml.get(doc, &.{ "project", "scripts" }) orelse toml.get(doc, &.{ "tool", "poetry", "scripts" });
    const names: []const []const u8 = if (scripts != null and scripts.? == .object) scripts.?.object.keys() else &.{};
    const chosen = r.bin orelse if (names.len == 1) names[0] else null;
    if (chosen) |name| switch (manager) {
        .uv => return eco.single(ctx, r, &tools.uv, &.{ &.{ "run", name }, r.args }, "a script declared in pyproject.toml"),
        .poetry => return eco.single(ctx, r, &tools.poetry, &.{ &.{ "run", name }, r.args }, "a script declared in pyproject.toml"),
        .plain => for ([_][]const u8{ ".venv", "venv" }) |venv| {
            if (try venvProgram(ctx, r.dir, venv, name)) |tool|
                return .one(ctx.arena, .{ .tool = tool, .args = r.args, .cwd = r.dir }, "a script installed in the virtual environment");
        } else if (r.bin != null) return ctx.fail(Exit.usage, "'{s}' is not installed in this project's virtual environment. Try:  grynz deps", .{name}),
    };
    if (names.len > 1) return ctx.fail(Exit.usage, "this project declares several scripts. Pick one with --bin: {s}", .{try std.mem.join(ctx.arena, ", ", names)});
    if (try ctx.existsIn(r.dir, "manage.py")) return inEnvironment(ctx, r, manager, &.{ "manage.py", "runserver" }, "manage.py means this is a Django project");
    for ([_][]const u8{ "main.py", "app.py", "__main__.py", "src/main.py" }) |name| {
        if (try ctx.existsIn(r.dir, name)) return inEnvironment(ctx, r, manager, try ctx.arena.dupe([]const u8, &.{name}), "the conventional entry file");
    }
    if (names.len == 1) return ctx.inapplicable("'{s}' is not installed in this project's virtual environment. Try:  grynz deps", .{names[0]});
    return ctx.inapplicable("cannot tell how to run this Python project: no [project.scripts], main.py or app.py", .{});
}

fn usesPytest(ctx: *Context, dir: []const u8) !bool {
    for ([_][]const u8{ "pytest.ini", "conftest.py", "tests/conftest.py" }) |name| if (try ctx.existsIn(dir, name)) return true;
    for ([_][]const u8{ "pyproject.toml", "requirements.txt", "requirements-dev.txt", "dev-requirements.txt", "setup.cfg", "tox.ini", "Pipfile" }) |name| {
        if (eco.contains(try ctx.readIn(dir, name), "pytest")) return true;
    }
    return false;
}

fn needs(ctx: *Context, dir: []const u8) Error![]const eco.Need {
    var list: std.ArrayList(eco.Need) = .empty;
    const doc = try eco.readToml(ctx, dir, "pyproject.toml") orelse .null;
    var python: eco.Need = .{ .tool = &tools.python };
    if (toml.string(doc, &.{ "project", "requires-python" })) |v| {
        python = .{ .tool = &tools.python, .requirement = v, .source = "pyproject.toml" };
    } else if (try eco.versionAbove(ctx, dir, ".python-version")) |v| {
        python = .{ .tool = &tools.python, .requirement = v, .source = ".python-version" };
    }
    switch (try managerFor(ctx, dir, doc)) {
        // uv downloads the Python version a project asks for.
        .uv => return ctx.arena.dupe(eco.Need, &.{.{ .tool = &tools.uv }}),
        .poetry => try list.append(ctx.arena, .{ .tool = &tools.poetry }),
        .plain => {},
    }
    try list.append(ctx.arena, python);
    return list.items;
}

fn projectName(ctx: *Context, dir: []const u8) Error!?[]const u8 {
    const doc = try eco.readToml(ctx, dir, "pyproject.toml") orelse return null;
    return toml.string(doc, &.{ "project", "name" }) orelse toml.string(doc, &.{ "tool", "poetry", "name" });
}

fn links(l: *eco.Links) Error!void {
    const doc = try eco.readToml(l.ctx, l.dir, "pyproject.toml") orelse return;
    for ([_][]const []const u8{ &.{ "tool", "uv", "sources" }, &.{ "tool", "poetry", "dependencies" } }) |where| {
        const table = toml.get(doc, where) orelse continue;
        if (table != .object) continue;
        var it = table.object.iterator();
        while (it.next()) |entry| {
            if (toml.string(entry.value_ptr.*, &.{"path"})) |path| try l.path(path);
            if (toml.get(entry.value_ptr.*, &.{"workspace"}) != null) try l.name(entry.key_ptr.*);
        }
    }
}
