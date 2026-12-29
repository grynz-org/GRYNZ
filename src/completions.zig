//! Shell completions, generated from the same tables the parser uses.

const std = @import("std");
const cli = @import("cli.zig");

pub const Shell = enum { bash, zsh, fish, powershell };

const commands = blk: {
    var text: []const u8 = "";
    for (cli.command_help, 0..) |c, i| text = text ++ (if (i > 0) " " else "") ++ c[0];
    break :blk text;
};
const kinds = blk: {
    var text: []const u8 = "";
    for (@import("scaffold.zig").kinds, 0..) |k, i| text = text ++ (if (i > 0) " " else "") ++ k.names[0];
    break :blk text;
};
const options = blk: {
    var text: []const u8 = "";
    for (cli.flags, 0..) |f, i| text = text ++ (if (i > 0) " " else "") ++ f.long;
    break :blk text;
};

/// Text between single quotes, in a way that both Zsh and Fish understand.
const Quoted = struct {
    text: []const u8,

    pub fn format(self: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.text) |c| if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    }
};

pub fn write(w: *std.Io.Writer, shell: Shell) !void {
    switch (shell) {
        .bash => try w.writeAll("_grynz() {\n" ++
            "  local cur=\"${COMP_WORDS[COMP_CWORD]}\" prev=\"${COMP_WORDS[COMP_CWORD-1]}\"\n" ++
            "  if [[ $COMP_CWORD -eq 1 ]]; then COMPREPLY=($(compgen -W \"" ++ commands ++ "\" -- \"$cur\")); return; fi\n" ++
            "  case \"$prev\" in\n" ++
            "    watch) COMPREPLY=($(compgen -W \"build run test\" -f -- \"$cur\")); return;;\n" ++
            "    new) COMPREPLY=($(compgen -W \"" ++ kinds ++ "\" -- \"$cur\")); return;;\n" ++
            "    toolchain) COMPREPLY=($(compgen -W \"list install remove\" -- \"$cur\")); return;;\n" ++
            "    cache) COMPREPLY=($(compgen -W \"clear\" -- \"$cur\")); return;;\n" ++
            "    completions) COMPREPLY=($(compgen -W \"bash zsh fish powershell\" -- \"$cur\")); return;;\n" ++
            "  esac\n" ++
            "  if [[ \"$cur\" == -* ]]; then COMPREPLY=($(compgen -W \"" ++ options ++ "\" -- \"$cur\")); else COMPREPLY=($(compgen -f -- \"$cur\")); fi\n" ++
            "}\ncomplete -o filenames -F _grynz grynz\n"),
        .zsh => {
            try w.writeAll("#compdef grynz\n_grynz() {\n  local -a commands options\n  commands=(\n");
            for (cli.command_help) |c| try w.print("    '{s}:{f}'\n", .{ c[0], Quoted{ .text = c[2] } });
            try w.writeAll("  )\n  options=(" ++ options ++ ")\n" ++
                "  if (( CURRENT == 2 )); then _describe command commands; return; fi\n" ++
                "  case \"${words[2]}\" in\n" ++
                "    watch) (( CURRENT == 3 )) && compadd build run test; _files;;\n" ++
                "    new) (( CURRENT == 3 )) && compadd " ++ kinds ++ ";;\n" ++
                "    toolchain) (( CURRENT == 3 )) && compadd list install remove;;\n" ++
                "    cache) compadd clear;;\n" ++
                "    completions) compadd bash zsh fish powershell;;\n" ++
                "    *) [[ \"${words[CURRENT]}\" == -* ]] && compadd -a options || _files;;\n" ++
                "  esac\n}\ncompdef _grynz grynz\n");
        },
        .fish => {
            for (cli.command_help) |c| try w.print("complete -c grynz -n __fish_use_subcommand -f -a {s} -d '{f}'\n", .{ c[0], Quoted{ .text = c[2] } });
            for (cli.flags) |f| {
                try w.print("complete -c grynz -l {s}", .{f.long[2..]});
                if (f.short) |s| try w.print(" -s {s}", .{s[1..]});
                try w.print(" -d '{f}'\n", .{Quoted{ .text = f.help }});
            }
            try w.writeAll("complete -c grynz -n '__fish_seen_subcommand_from new' -f -a '" ++ kinds ++ "'\n" ++
                "complete -c grynz -n '__fish_seen_subcommand_from toolchain' -f -a 'list install remove'\n" ++
                "complete -c grynz -n '__fish_seen_subcommand_from completions' -f -a 'bash zsh fish powershell'\n");
        },
        .powershell => try w.writeAll("Register-ArgumentCompleter -Native -CommandName grynz -ScriptBlock {\n" ++
            "  param($word, $ast, $cursor)\n" ++
            "  $words = @($ast.CommandElements | ForEach-Object { $_.ToString() })\n" ++
            "  $position = if ($word) { $words.Count - 1 } else { $words.Count }\n" ++
            "  $choices = if ($position -le 1) { '" ++ commands ++ "' -split ' ' }\n" ++
            "    elseif ($word -like '-*') { '" ++ options ++ "' -split ' ' }\n" ++
            "    elseif ($position -eq 2 -and $words[1] -eq 'new') { '" ++ kinds ++ "' -split ' ' }\n" ++
            "    elseif ($position -eq 2 -and $words[1] -eq 'toolchain') { 'list', 'install', 'remove' }\n" ++
            "    elseif ($position -eq 2 -and $words[1] -eq 'watch') { 'build', 'run', 'test' }\n" ++
            "    elseif ($position -eq 2 -and $words[1] -eq 'completions') { 'bash', 'zsh', 'fish', 'powershell' }\n" ++
            "  $choices | Where-Object { $_ -like \"$word*\" } | ForEach-Object {\n" ++
            "    [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)\n  }\n}\n"),
    }
}

test "an apostrophe in a description does not end the quotes" {
    for ([_]Shell{ .zsh, .fish }) |shell| {
        var buffer: [16 * 1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try write(&w, shell);
        try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "run the project'\\''s tests") != null);
        try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "project's") == null);
    }
}
