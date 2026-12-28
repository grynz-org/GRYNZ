//! A TOML reader that produces `std.json.Value`, so manifests in either format
//! are read through the same accessors. Dates are kept as strings.

const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidToml, OutOfMemory };

pub const Diagnostic = struct { line: usize = 0 };

/// All memory comes from `arena`; the result may point into `text`.
pub fn parse(arena: Allocator, text: []const u8, diagnostic: ?*Diagnostic) Error!Value {
    var p: Parser = .{ .arena = arena, .text = text };
    if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) p.pos = 3;
    return p.document() catch |err| {
        if (diagnostic) |d| d.line = 1 + std.mem.count(u8, text[0..@min(p.pos, text.len)], "\n");
        return err;
    };
}

/// Walks nested tables; returns null if any key is missing.
pub fn get(value: Value, path: []const []const u8) ?Value {
    var current = value;
    for (path) |key| {
        if (current != .object) return null;
        current = current.object.get(key) orelse return null;
    }
    return current;
}

pub fn string(value: Value, path: []const []const u8) ?[]const u8 {
    const found = get(value, path) orelse return null;
    return if (found == .string) found.string else null;
}

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    pos: usize = 0,
    depth: usize = 0,

    fn document(p: *Parser) Error!Value {
        var root: Value = .{ .object = .empty };
        var table: *Value = &root;
        while (true) {
            p.skipBlank();
            const c = p.peek() orelse break;
            if (c == '[') {
                p.pos += 1;
                const is_array = p.eat('[');
                const path = try p.key();
                try p.expect(']');
                if (is_array) try p.expect(']');
                table = try p.openTable(&root, path, is_array);
            } else {
                try p.pair(table);
            }
            try p.endOfLine();
        }
        return root;
    }

    fn openTable(p: *Parser, root: *Value, path: []const []const u8, is_array: bool) Error!*Value {
        var current = root;
        for (path, 0..) |name, i| {
            const last = i + 1 == path.len;
            const entry = try current.object.getOrPut(p.arena, name);
            if (last and is_array) {
                if (!entry.found_existing) entry.value_ptr.* = .{ .array = .init(p.arena) };
                if (entry.value_ptr.* != .array) return error.InvalidToml;
                try entry.value_ptr.array.append(.{ .object = .empty });
            } else if (!entry.found_existing) {
                entry.value_ptr.* = .{ .object = .empty };
            }
            current = switch (entry.value_ptr.*) {
                .object => entry.value_ptr,
                // [a.b] after [[a]] refers to the newest element of a.
                .array => |*items| if (items.items.len > 0) &items.items[items.items.len - 1] else return error.InvalidToml,
                else => return error.InvalidToml,
            };
            if (current.* != .object) return error.InvalidToml;
        }
        return current;
    }

    fn pair(p: *Parser, table: *Value) Error!void {
        const path = try p.key();
        try p.expect('=');
        p.skipSpaces();
        const parsed = try p.value();
        var current = table;
        for (path[0 .. path.len - 1]) |name| {
            const entry = try current.object.getOrPut(p.arena, name);
            if (!entry.found_existing) entry.value_ptr.* = .{ .object = .empty };
            if (entry.value_ptr.* != .object) return error.InvalidToml;
            current = entry.value_ptr;
        }
        const entry = try current.object.getOrPut(p.arena, path[path.len - 1]);
        if (entry.found_existing) return error.InvalidToml;
        entry.value_ptr.* = parsed;
    }

    fn key(p: *Parser) Error![]const []const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        while (true) {
            p.skipSpaces();
            const c = p.peek() orelse return error.InvalidToml;
            if (c == '"') {
                try parts.append(p.arena, try p.basicString());
            } else if (c == '\'') {
                try parts.append(p.arena, try p.literalString());
            } else {
                const start = p.pos;
                while (p.peek()) |k| : (p.pos += 1) {
                    if (!std.ascii.isAlphanumeric(k) and k != '_' and k != '-') break;
                }
                if (p.pos == start) return error.InvalidToml;
                try parts.append(p.arena, p.text[start..p.pos]);
            }
            p.skipSpaces();
            if (!p.eat('.')) return parts.items;
        }
    }

    fn value(p: *Parser) Error!Value {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > 64) return error.InvalidToml;
        const c = p.peek() orelse return error.InvalidToml;
        switch (c) {
            '"' => return .{ .string = if (p.startsWith("\"\"\"")) try p.multiline('"') else try p.basicString() },
            '\'' => return .{ .string = if (p.startsWith("'''")) try p.multiline('\'') else try p.literalString() },
            '[' => {
                p.pos += 1;
                var items: std.json.Array = .init(p.arena);
                while (true) {
                    p.skipBlank();
                    if (p.eat(']')) break;
                    try items.append(try p.value());
                    p.skipBlank();
                    if (p.eat(',')) continue;
                    p.skipBlank();
                    try p.expect(']');
                    break;
                }
                return .{ .array = items };
            },
            '{' => {
                p.pos += 1;
                var table: Value = .{ .object = .empty };
                while (true) {
                    p.skipBlank();
                    if (p.eat('}')) break;
                    try p.pair(&table);
                    p.skipBlank();
                    if (p.eat(',')) continue;
                    try p.expect('}');
                    break;
                }
                return table;
            },
            else => return p.scalar(),
        }
    }

    fn scalar(p: *Parser) Error!Value {
        const start = p.pos;
        while (p.peek()) |c| : (p.pos += 1) {
            if (std.mem.indexOfScalar(u8, ",]}#\r\n", c) != null) break;
        }
        const raw = std.mem.trimEnd(u8, p.text[start..p.pos], " \t");
        if (raw.len == 0) return error.InvalidToml;
        if (std.mem.eql(u8, raw, "true")) return .{ .bool = true };
        if (std.mem.eql(u8, raw, "false")) return .{ .bool = false };
        if (std.fmt.parseInt(i64, raw, 0)) |n| return .{ .integer = n } else |_| {}
        if (std.fmt.parseFloat(f64, raw)) |n| return .{ .float = n } else |_| {}
        const date_like = std.ascii.isDigit(raw[0]) and std.mem.indexOfAny(u8, raw, "-:") != null and
            std.mem.indexOfNone(u8, raw, "0123456789-:.+TtZz ") == null;
        return if (date_like) .{ .string = raw } else error.InvalidToml;
    }

    fn literalString(p: *Parser) Error![]const u8 {
        p.pos += 1;
        const start = p.pos;
        while (p.peek()) |c| : (p.pos += 1) {
            if (c == '\n') return error.InvalidToml;
            if (c == '\'') {
                defer p.pos += 1;
                return p.text[start..p.pos];
            }
        }
        return error.InvalidToml;
    }

    fn basicString(p: *Parser) Error![]const u8 {
        p.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        while (p.peek()) |c| {
            switch (c) {
                '\n' => return error.InvalidToml,
                '"' => {
                    p.pos += 1;
                    return out.items;
                },
                '\\' => try p.escape(&out),
                else => {
                    p.pos += 1;
                    try out.append(p.arena, c);
                },
            }
        }
        return error.InvalidToml;
    }

    fn multiline(p: *Parser, quote: u8) Error![]const u8 {
        p.pos += 3;
        _ = p.eat('\r');
        _ = p.eat('\n');
        var out: std.ArrayList(u8) = .empty;
        while (p.peek()) |c| {
            if (c == quote and p.startsWith(&.{ quote, quote, quote })) {
                p.pos += 3;
                // Up to two quotes may sit directly before the closing ones.
                while (p.eat(quote)) try out.append(p.arena, quote);
                return out.items;
            }
            if (c == '\\' and quote == '"') {
                const rest = std.mem.trimStart(u8, p.text[p.pos + 1 ..], " \t\r");
                if (rest.len > 0 and rest[0] == '\n') {
                    p.pos += 1;
                    while (p.peek()) |w| : (p.pos += 1) if (!std.ascii.isWhitespace(w)) break;
                    continue;
                }
                try p.escape(&out);
                continue;
            }
            p.pos += 1;
            try out.append(p.arena, c);
        }
        return error.InvalidToml;
    }

    fn escape(p: *Parser, out: *std.ArrayList(u8)) Error!void {
        p.pos += 1;
        const c = p.peek() orelse return error.InvalidToml;
        p.pos += 1;
        const digits: usize = switch (c) {
            'x' => 2,
            'u' => 4,
            'U' => 8,
            else => return out.append(p.arena, switch (c) {
                'b' => 8,
                't' => '\t',
                'n' => '\n',
                'f' => 12,
                'r' => '\r',
                'e' => 27,
                '"', '\\' => c,
                else => return error.InvalidToml,
            }),
        };
        if (p.pos + digits > p.text.len) return error.InvalidToml;
        const code = std.fmt.parseInt(u21, p.text[p.pos..][0..digits], 16) catch return error.InvalidToml;
        p.pos += digits;
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(code, &buffer) catch return error.InvalidToml;
        try out.appendSlice(p.arena, buffer[0..len]);
    }

    fn peek(p: *Parser) ?u8 {
        return if (p.pos < p.text.len) p.text[p.pos] else null;
    }
    fn eat(p: *Parser, c: u8) bool {
        if (p.peek() != c) return false;
        p.pos += 1;
        return true;
    }
    fn startsWith(p: *Parser, prefix: []const u8) bool {
        return std.mem.startsWith(u8, p.text[p.pos..], prefix);
    }
    fn expect(p: *Parser, c: u8) Error!void {
        p.skipSpaces();
        if (!p.eat(c)) return error.InvalidToml;
    }
    fn skipSpaces(p: *Parser) void {
        while (p.peek()) |c| : (p.pos += 1) if (c != ' ' and c != '\t') return;
    }
    fn skipComment(p: *Parser) void {
        if (p.peek() != '#') return;
        while (p.peek()) |c| : (p.pos += 1) if (c == '\n') return;
    }
    fn skipBlank(p: *Parser) void {
        while (p.peek()) |c| {
            if (c == '#') p.skipComment() else if (std.ascii.isWhitespace(c)) p.pos += 1 else return;
        }
    }
    fn endOfLine(p: *Parser) Error!void {
        p.skipSpaces();
        p.skipComment();
        _ = p.eat('\r');
        if (p.peek() != null and !p.eat('\n')) return error.InvalidToml;
    }
};

test "tables, arrays, inline tables and dotted keys" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(),
        \\# comment
        \\title = "a \"quoted\" \u00e9" # trailing
        \\[workspace]
        \\members = [
        \\  "crates/*", # one
        \\  'tools/x',
        \\]
        \\[dependencies]
        \\core = { path = "../core", version = "1.0" }
        \\serde.version = "1"
        \\[dependencies.util]
        \\path = '..\util'
        \\[[bin]]
        \\name = "first"
        \\[[bin]]
        \\name = "second"
        \\n = 1_000
        \\date = 2026-01-02T03:04:05Z
    , null);
    try std.testing.expectEqualStrings("a \"quoted\" é", string(doc, &.{"title"}).?);
    try std.testing.expectEqual(2, get(doc, &.{ "workspace", "members" }).?.array.items.len);
    try std.testing.expectEqualStrings("../core", string(doc, &.{ "dependencies", "core", "path" }).?);
    try std.testing.expectEqualStrings("1", string(doc, &.{ "dependencies", "serde", "version" }).?);
    try std.testing.expectEqualStrings("..\\util", string(doc, &.{ "dependencies", "util", "path" }).?);
    const bins = get(doc, &.{"bin"}).?.array.items;
    try std.testing.expectEqualStrings("second", string(bins[1], &.{"name"}).?);
    try std.testing.expectEqual(1000, get(bins[1], &.{"n"}).?.integer);
}

test "multi-line strings and CRLF" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "a = \"\"\"\r\none \\\r\n   two\"\"\"\r\nb = 'x'\r\n", null);
    try std.testing.expectEqualStrings("one two", string(doc, &.{"a"}).?);
    try std.testing.expectEqualStrings("x", string(doc, &.{"b"}).?);
}

test "errors carry a line number" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "a = 1\nb = \n", "a = 1\nb = 1 2\n", "a = 1\na = 2\n", "a = 1\n[x\n" }) |bad| {
        var diagnostic: Diagnostic = .{};
        try std.testing.expectError(error.InvalidToml, parse(arena.allocator(), bad, &diagnostic));
        try std.testing.expect(diagnostic.line >= 2);
    }
}
