//! `grynz new`: starts a project. Where a language's own tool can do this, that
//! tool does. Elsewhere GRYNZ writes the least that builds and runs.

const std = @import("std");
const plans = @import("plan.zig");
const tools = @import("tools.zig");
const Context = @import("context.zig").Context;
const Exit = @import("context.zig").Exit;
const Error = @import("context.zig").Error;
const File = plans.File;
const Plan = plans.Plan;
const Step = plans.Step;

pub const Request = struct {
    /// As typed.
    path: []const u8,
    dir: []const u8,
    name: []const u8,
    /// Whether `dir` is there already, and empty.
    exists: bool,
    args: []const []const u8,
};

pub const Kind = struct {
    names: []const []const u8,
    about: []const u8,
    make: *const fn (*Context, Request) Error!Plan,
    /// The command worth trying first.
    next: []const u8 = "run",
};

pub const kinds = [_]Kind{
    .{ .names = &.{"c"}, .about = "C with CMake", .make = c },
    .{ .names = &.{ "cpp", "c++" }, .about = "C++ with CMake", .make = cpp },
    .{ .names = &.{ "csharp", "c#", "cs" }, .about = "C#, through dotnet new", .make = csharp },
    .{ .names = &.{ "elixir", "ex" }, .about = "Elixir, through mix new", .make = elixir, .next = "test" },
    .{ .names = &.{ "erlang", "erl" }, .about = "Erlang, through rebar3 new", .make = erlang },
    .{ .names = &.{ "fsharp", "f#", "fs" }, .about = "F#, through dotnet new", .make = fsharp },
    .{ .names = &.{ "go", "golang" }, .about = "Go, through go mod init", .make = go },
    .{ .names = &.{"java"}, .about = "Java with Maven", .make = java },
    .{ .names = &.{ "javascript", "js", "node" }, .about = "JavaScript for Node.js", .make = javascript },
    .{ .names = &.{ "kotlin", "kt" }, .about = "Kotlin, through gradle init", .make = kotlin },
    .{ .names = &.{"php"}, .about = "PHP with Composer", .make = php },
    .{ .names = &.{ "python", "py" }, .about = "Python, through uv init when uv is installed", .make = python },
    .{ .names = &.{ "ruby", "rb" }, .about = "Ruby with Bundler", .make = ruby },
    .{ .names = &.{ "rust", "rs" }, .about = "Rust, through cargo new", .make = rust },
    .{ .names = &.{ "typescript", "ts" }, .about = "TypeScript for Node.js", .make = typescript },
    .{ .names = &.{"zig"}, .about = "Zig, through zig init", .make = zig },
};

pub fn find(name: []const u8) ?*const Kind {
    for (&kinds) |*kind| for (kind.names) |n| if (std.ascii.eqlIgnoreCase(n, name)) return kind;
    return null;
}

pub fn list(ctx: *Context) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(ctx.arena);
    for (kinds) |kind| w.writer.print("  {s: <12}{s}\n", .{ kind.names[0], kind.about }) catch return error.OutOfMemory;
    return w.written();
}

pub fn plan(ctx: *Context, kind: *const Kind, path: []const u8, args: []const []const u8) Error!Plan {
    const dir = try ctx.absolute(path);
    const name = std.fs.path.basename(dir);
    const valid = name.len > 0 and std.ascii.isAlphabetic(name[0]) and for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') break false;
    } else true;
    if (!valid) return ctx.fail(Exit.usage, "'{s}' does not work as a project name everywhere. Use letters, digits, '-' and '_', and start with a letter.", .{name});
    if (ctx.exists(dir)) {
        const inside = try @import("ecosystem.zig").contents(ctx, dir);
        if (!ctx.isDir(dir)) return ctx.fail(Exit.usage, "{s} already exists and is a file", .{path});
        if (inside.files.len + inside.dirs.len > 0) return ctx.fail(Exit.usage, "{s} already exists and is not empty, so nothing was changed", .{path});
    }
    var made = try kind.make(ctx, .{ .path = path, .dir = dir, .name = name, .exists = ctx.exists(dir), .args = args });
    if (made.steps.len == 0 and args.len > 0) return ctx.fail(Exit.usage, "GRYNZ writes a new {s} project itself, so there is no tool to give arguments to", .{kind.names[0]});
    if (made.reason.len == 0) made.reason = kind.about;
    return made;
}

/// One command, run in the current directory or in the new one.
fn command(ctx: *Context, r: Request, spec: *const tools.Spec, inside: bool, words: []const []const u8) !Step {
    return .{
        .tool = try tools.resolve(ctx, spec),
        .args = try std.mem.concat(ctx.arena, []const u8, &.{ words, r.args }),
        .cwd = if (inside) r.dir else ctx.cwd,
    };
}

fn steps(ctx: *Context, one: Step) ![]const Step {
    return ctx.arena.dupe(Step, &.{one});
}

/// Fills in "%name%" and "%lower%", which is what npm and Composer insist on.
fn files(ctx: *Context, r: Request, comptime templates: []const struct { []const u8, []const u8 }) ![]const File {
    const out = try ctx.arena.alloc(File, templates.len);
    const lower = try std.ascii.allocLowerString(ctx.arena, r.name);
    for (templates, out) |t, *file| {
        const text = try std.mem.replaceOwned(u8, ctx.arena, t[1], "%name%", r.name);
        file.* = .{
            .path = try std.fs.path.resolve(ctx.arena, &.{ r.dir, t[0] }),
            .data = try std.mem.replaceOwned(u8, ctx.arena, text, "%lower%", lower),
        };
    }
    return out;
}

fn rust(ctx: *Context, r: Request) Error!Plan {
    return .{ .steps = try steps(ctx, try command(ctx, r, &tools.cargo, false, &.{ if (r.exists) "init" else "new", r.path })) };
}

fn csharp(ctx: *Context, r: Request) Error!Plan {
    return dotnet(ctx, r, &.{ "new", "console", "--output", r.path });
}

fn fsharp(ctx: *Context, r: Request) Error!Plan {
    return dotnet(ctx, r, &.{ "new", "console", "--language", "F#", "--output", r.path });
}

fn dotnet(ctx: *Context, r: Request, words: []const []const u8) Error!Plan {
    var plain = r;
    plain.args = &.{};
    return .{ .steps = try ctx.arena.dupe(Step, &.{
        try command(ctx, r, &tools.dotnet, false, words),
        try command(ctx, plain, &tools.dotnet, false, &.{ "new", "gitignore", "--output", r.path }),
    }) };
}

/// Erlang and Elixir name applications with atoms, which have no dashes.
fn atom(ctx: *Context, r: Request) ![]const u8 {
    const text = try std.ascii.allocLowerString(ctx.arena, r.name);
    std.mem.replaceScalar(u8, text, '-', '_');
    return text;
}

fn elixir(ctx: *Context, r: Request) Error!Plan {
    // Mix asks before using an existing directory, unless it is started there.
    return .{ .steps = try steps(ctx, try command(ctx, r, &tools.mix, r.exists, &.{ "new", if (r.exists) "." else r.path, "--app", try atom(ctx, r) })) };
}

fn erlang(ctx: *Context, r: Request) Error!Plan {
    // rebar3 names the directory after the application.
    const name = try atom(ctx, r);
    if (!std.mem.eql(u8, name, r.name)) return ctx.fail(Exit.usage, "an Erlang application needs a name like '{s}'", .{name});
    var one = try command(ctx, r, &tools.rebar3, false, &.{ "new", "app", name });
    one.cwd = std.fs.path.dirname(r.dir) orelse r.dir;
    return .{ .steps = try steps(ctx, one), .dir = one.cwd };
}

fn kotlin(ctx: *Context, r: Request) Error!Plan {
    return .{ .dir = r.dir, .steps = try steps(ctx, try command(ctx, r, &tools.gradle, true, &.{
        "init", "--use-defaults", "--type", "kotlin-application", "--dsl", "kotlin", "--project-name", r.name, "--package", "app",
    })) };
}

fn zig(ctx: *Context, r: Request) Error!Plan {
    return .{
        .files = try files(ctx, r, &.{.{ ".gitignore", ".zig-cache/\nzig-out/\n" }}),
        .steps = try steps(ctx, try command(ctx, r, &tools.zig, true, &.{"init"})),
    };
}

fn go(ctx: *Context, r: Request) Error!Plan {
    return .{
        .files = try files(ctx, r, &.{
            .{ "main.go", "package main\n\nimport \"fmt\"\n\nfunc main() {\n\tfmt.Println(\"Hello from %name%!\")\n}\n" },
        }),
        .steps = try steps(ctx, try command(ctx, r, &tools.go, true, &.{ "mod", "init", r.name })),
    };
}

fn python(ctx: *Context, r: Request) Error!Plan {
    const uv = try tools.resolve(ctx, &tools.uv);
    if (uv.found) return .{ .steps = try steps(ctx, try command(ctx, r, &tools.uv, false, &.{ "init", r.path })) };
    return .{ .steps = &.{}, .files = try files(ctx, r, &.{
        .{ ".gitignore", "__pycache__/\n.venv/\n" },
        .{
            "pyproject.toml",
            \\[project]
            \\name = "%name%"
            \\version = "0.1.0"
            \\requires-python = ">=3.10"
            \\dependencies = []
            \\
        },
        .{
            "main.py",
            \\def main():
            \\    print("Hello from %name%!")
            \\
            \\
            \\if __name__ == "__main__":
            \\    main()
            \\
        },
    }) };
}

fn javascript(ctx: *Context, r: Request) Error!Plan {
    return .{ .steps = &.{}, .files = try files(ctx, r, &.{
        .{ ".gitignore", "node_modules/\n" },
        .{
            "package.json",
            \\{
            \\  "name": "%lower%",
            \\  "version": "0.1.0",
            \\  "private": true,
            \\  "type": "module",
            \\  "scripts": {
            \\    "start": "node src/index.js",
            \\    "test": "node --test"
            \\  }
            \\}
            \\
        },
        .{
            "src/greet.js",
            \\export function greet(name) {
            \\  return `Hello from ${name}!`;
            \\}
            \\
        },
        .{
            "src/index.js",
            \\import { greet } from "./greet.js";
            \\
            \\console.log(greet("%name%"));
            \\
        },
        .{
            "test/greet.test.js",
            \\import assert from "node:assert/strict";
            \\import { test } from "node:test";
            \\import { greet } from "../src/greet.js";
            \\
            \\test("greets by name", () => {
            \\  assert.equal(greet("you"), "Hello from you!");
            \\});
            \\
        },
    }) };
}

fn typescript(ctx: *Context, r: Request) Error!Plan {
    return .{
        // npm picks the current versions, which a template could not.
        .steps = try steps(ctx, try command(ctx, r, &tools.npm, true, &.{ "install", "--save-dev", "typescript", "@types/node" })),
        .files = try files(ctx, r, &.{
            .{ ".gitignore", "node_modules/\ndist/\n" },
            .{
                "package.json",
                \\{
                \\  "name": "%lower%",
                \\  "version": "0.1.0",
                \\  "private": true,
                \\  "type": "module",
                \\  "engines": {
                \\    "node": ">=22.18"
                \\  },
                \\  "scripts": {
                \\    "build": "tsc",
                \\    "start": "node src/index.ts",
                \\    "test": "node --test"
                \\  }
                \\}
                \\
            },
            .{
                "tsconfig.json",
                \\{
                \\  "compilerOptions": {
                \\    "target": "es2023",
                \\    "module": "nodenext",
                \\    "types": ["node"],
                \\    "strict": true,
                \\    "erasableSyntaxOnly": true,
                \\    "rewriteRelativeImportExtensions": true,
                \\    "rootDir": "src",
                \\    "outDir": "dist"
                \\  },
                \\  "include": ["src"]
                \\}
                \\
            },
            .{
                "src/greet.ts",
                \\export function greet(name: string): string {
                \\  return `Hello from ${name}!`;
                \\}
                \\
            },
            .{
                "src/index.ts",
                \\import { greet } from "./greet.ts";
                \\
                \\console.log(greet("%name%"));
                \\
            },
            .{
                "test/greet.test.ts",
                \\import assert from "node:assert/strict";
                \\import { test } from "node:test";
                \\import { greet } from "../src/greet.ts";
                \\
                \\test("greets by name", () => {
                \\  assert.equal(greet("you"), "Hello from you!");
                \\});
                \\
            },
        }),
    };
}

fn java(ctx: *Context, r: Request) Error!Plan {
    return .{ .steps = &.{}, .files = try files(ctx, r, &.{
        .{ ".gitignore", "target/\n" },
        .{
            "pom.xml",
            \\<project xmlns="http://maven.apache.org/POM/4.0.0"
            \\         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
            \\         xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 http://maven.apache.org/xsd/maven-4.0.0.xsd">
            \\  <modelVersion>4.0.0</modelVersion>
            \\  <groupId>app</groupId>
            \\  <artifactId>%name%</artifactId>
            \\  <version>0.1.0</version>
            \\  <properties>
            \\    <maven.compiler.release>17</maven.compiler.release>
            \\    <project.build.sourceEncoding>UTF-8</project.build.sourceEncoding>
            \\    <exec.mainClass>app.Main</exec.mainClass>
            \\  </properties>
            \\</project>
            \\
        },
        .{
            "src/main/java/app/Main.java",
            \\package app;
            \\
            \\public class Main {
            \\    public static void main(String[] args) {
            \\        System.out.println("Hello from %name%!");
            \\    }
            \\}
            \\
        },
    }) };
}

const cmake_lists =
    \\cmake_minimum_required(VERSION 3.16)
    \\project(%name% <language>)
    \\
    \\add_executable(%name% src/main.<ext>)
    \\
    \\enable_testing()
    \\add_test(NAME runs COMMAND %name%)
    \\
;

fn cmakeLists(comptime language: []const u8, comptime ext: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(20000);
        var out: []const u8 = "";
        var rest: []const u8 = cmake_lists;
        while (std.mem.indexOfScalar(u8, rest, '<')) |i| {
            const end = std.mem.indexOfScalar(u8, rest, '>').?;
            out = out ++ rest[0..i] ++ (if (std.mem.eql(u8, rest[i .. end + 1], "<ext>")) ext else language);
            rest = rest[end + 1 ..];
        }
        return out ++ rest;
    }
}

fn c(ctx: *Context, r: Request) Error!Plan {
    return .{ .steps = &.{}, .files = try files(ctx, r, &.{
        .{ ".gitignore", "build/\n" },
        .{ "CMakeLists.txt", cmakeLists("C", "c") },
        .{
            "src/main.c",
            \\#include <stdio.h>
            \\
            \\int main(void) {
            \\    puts("Hello from %name%!");
            \\    return 0;
            \\}
            \\
        },
    }) };
}

fn cpp(ctx: *Context, r: Request) Error!Plan {
    return .{ .steps = &.{}, .files = try files(ctx, r, &.{
        .{ ".gitignore", "build/\n" },
        .{ "CMakeLists.txt", cmakeLists("CXX", "cpp") },
        .{
            "src/main.cpp",
            \\#include <iostream>
            \\
            \\int main() {
            \\    std::cout << "Hello from %name%!\n";
            \\}
            \\
        },
    }) };
}

fn php(ctx: *Context, r: Request) Error!Plan {
    return .{ .steps = &.{}, .files = try files(ctx, r, &.{
        .{ ".gitignore", "vendor/\n" },
        .{
            "composer.json",
            \\{
            \\    "name": "app/%lower%",
            \\    "type": "project",
            \\    "require": {
            \\        "php": ">=8.1"
            \\    }
            \\}
            \\
        },
        .{
            "main.php",
            \\<?php
            \\
            \\declare(strict_types=1);
            \\
            \\echo "Hello from %name%!\n";
            \\
        },
    }) };
}

fn ruby(ctx: *Context, r: Request) Error!Plan {
    return .{ .steps = &.{}, .files = try files(ctx, r, &.{
        .{ ".gitignore", ".bundle/\nvendor/bundle/\n" },
        .{ "Gemfile", "source \"https://rubygems.org\"\n" },
        .{ "main.rb", "puts \"Hello from %name%!\"\n" },
    }) };
}

test cmakeLists {
    try std.testing.expect(std.mem.indexOf(u8, comptime cmakeLists("CXX", "cpp"), "project(%name% CXX)\n\nadd_executable(%name% src/main.cpp)") != null);
}
