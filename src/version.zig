//! Versions and the requirement syntaxes used by the manifests GRYNZ reads:
//! npm ranges, Python specifiers, Elixir requirements and plain versions.

const std = @import("std");

pub const Version = struct {
    major: u32 = 0,
    minor: u32 = 0,
    patch: u32 = 0,

    pub fn order(a: Version, b: Version) std.math.Order {
        if (a.major != b.major) return std.math.order(a.major, b.major);
        if (a.minor != b.minor) return std.math.order(a.minor, b.minor);
        return std.math.order(a.patch, b.patch);
    }

    pub fn format(v: Version, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}.{d}.{d}", .{ v.major, v.minor, v.patch });
    }
};

/// A version as written: "1", "1.2" and "1.2.3" mean different things in ranges.
pub const Partial = struct {
    version: Version,
    parts: u2,
    wildcard: bool = false,
    prerelease: bool = false,
};

/// Parses the start of `text`. Accepts a leading v, go, x or * wildcards.
pub fn parse(text: []const u8) ?Partial {
    var rest = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, rest, "go")) rest = rest[2..];
    if (std.mem.startsWith(u8, rest, "v")) rest = rest[1..];
    var numbers = [3]u32{ 0, 0, 0 };
    var parts: u2 = 0;
    while (parts < 3) {
        if (rest.len > 0 and (rest[0] == '*' or rest[0] == 'x' or rest[0] == 'X')) {
            return .{ .version = make(numbers), .parts = parts, .wildcard = true };
        }
        const end = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
        if (end == 0) break;
        numbers[parts] = std.fmt.parseInt(u32, rest[0..end], 10) catch return null;
        parts += 1;
        rest = rest[end..];
        if (rest.len < 2 or rest[0] != '.' or parts == 3) break;
        rest = rest[1..];
    }
    if (parts == 0) return null;
    return .{ .version = make(numbers), .parts = parts, .prerelease = rest.len > 0 and rest[0] == '-' };
}

fn make(n: [3]u32) Version {
    return .{ .major = n[0], .minor = n[1], .patch = n[2] };
}

/// Pulls the first dotted version out of a tool's --version output.
pub fn find(text: []const u8) ?Version {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (!std.ascii.isDigit(text[i])) continue;
        const end = std.mem.indexOfNonePos(u8, text, i, "0123456789.") orelse text.len;
        if (std.mem.indexOfScalar(u8, text[i..end], '.') != null) {
            if (parse(text[i..end])) |p| return p.version;
        }
        i = end;
    }
    // "OTP 27" and similar have no dot.
    const start = std.mem.indexOfAny(u8, text, "0123456789") orelse return null;
    return (parse(text[start..]) orelse return null).version;
}

/// Returns null when the requirement uses syntax this does not understand, so
/// callers can say "unknown" instead of guessing.
pub fn satisfies(requirement: []const u8, v: Version) ?bool {
    var alternatives = std.mem.splitSequence(u8, requirement, "||");
    var any = false;
    while (alternatives.next()) |alternative| {
        if (satisfiesAll(alternative, v) orelse return null) any = true;
    }
    return any;
}

fn satisfiesAll(text: []const u8, v: Version) ?bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.indexOf(u8, trimmed, " - ")) |i| {
        const low = parse(trimmed[0..i]) orelse return null;
        const high = parse(trimmed[i + 3 ..]) orelse return null;
        return v.order(low.version) != .lt and v.order(upper(high, high.parts)) == .lt;
    }
    if (trimmed.len == 0) return true;
    var ok = true;
    var i: usize = 0;
    while (i < trimmed.len) {
        const start = std.mem.indexOfNonePos(u8, trimmed, i, " \t,") orelse break;
        if (std.mem.startsWith(u8, trimmed[start..], "and ")) {
            i = start + 4;
            continue;
        }
        const number = std.mem.indexOfNonePos(u8, trimmed, start, "<>=!~^ ") orelse return null;
        const end = std.mem.indexOfAnyPos(u8, trimmed, number, " \t,") orelse trimmed.len;
        const operator = std.mem.trim(u8, trimmed[start..number], " ");
        const p = parse(trimmed[number..end]) orelse return null;
        ok = (compare(operator, p, v) orelse return null) and ok;
        i = end;
    }
    return ok;
}

fn compare(operator: []const u8, p: Partial, v: Version) ?bool {
    const eq = std.mem.eql;
    const order = v.order(p.version);
    const within = order != .lt and v.order(upper(p, p.parts)) == .lt;
    if (eq(u8, operator, ">=")) return order != .lt;
    if (eq(u8, operator, "<")) return order == .lt;
    if (eq(u8, operator, ">")) return v.order(upper(p, p.parts)) != .lt;
    if (eq(u8, operator, "<=")) return v.order(upper(p, p.parts)) == .lt;
    if (eq(u8, operator, "!=")) return !within;
    if (eq(u8, operator, "") or eq(u8, operator, "=") or eq(u8, operator, "==") or eq(u8, operator, "===")) return within;
    if (eq(u8, operator, "^")) {
        const fixed: u2 = if (p.version.major > 0 or p.parts < 2) 1 else if (p.version.minor > 0 or p.parts < 3) 2 else 3;
        return order != .lt and v.order(upper(p, fixed)) == .lt;
    }
    if (eq(u8, operator, "~")) return order != .lt and v.order(upper(p, @min(p.parts, 2))) == .lt;
    // Python ~=1.4.2 and Elixir ~> 1.4.2: the last given part may grow.
    if (eq(u8, operator, "~=") or eq(u8, operator, "~>")) {
        return order != .lt and v.order(upper(p, @max(1, p.parts -| 1))) == .lt;
    }
    return null;
}

/// The first version past the ones that share `p`'s leading `parts` numbers.
fn upper(p: Partial, parts: u2) Version {
    return switch (parts) {
        0 => .{ .major = std.math.maxInt(u32) },
        1 => .{ .major = p.version.major + 1 },
        2 => .{ .major = p.version.major, .minor = p.version.minor + 1 },
        3 => .{ .major = p.version.major, .minor = p.version.minor, .patch = p.version.patch + 1 },
    };
}

test find {
    const cases = .{
        .{ "v24.11.1\n", "24.11.1" },
        .{ "go version go1.27.3 windows/amd64", "1.27.3" },
        .{ "rustc 1.98.1 (48a229cea 2026-09-01)", "1.98.1" },
        .{ "java version \"25.0.1\" 2025-10-21 LTS", "25.0.1" },
        .{ "gcc.exe (MinGW-W64 x86_64-ucrt, built by r3) 14.2.0", "14.2.0" },
        .{ "Python 3.13", "3.13.0" },
        .{ "OTP 27", "27.0.0" },
    };
    inline for (cases) |case| try std.testing.expectFmt(case[1], "{f}", .{find(case[0]).?});
}

test satisfies {
    const Case = struct { []const u8, []const u8, ?bool };
    const cases = [_]Case{
        .{ ">=18", "24.11.1", true },
        .{ ">=18 <21", "24.11.1", false },
        .{ "^20 || ^22 || >=24", "24.0.0", true },
        .{ "^20 || ^22", "21.0.0", false },
        .{ "^0.3.1", "0.3.9", true },
        .{ "^0.3.1", "0.4.0", false },
        .{ "~1.2.3", "1.2.9", true },
        .{ "~1.2.3", "1.3.0", false },
        .{ "20.x", "20.9.0", true },
        .{ "*", "1.0.0", true },
        .{ "22", "22.5.0", true },
        .{ "22", "23.0.0", false },
        .{ ">=3.9,<4", "3.13.1", true },
        .{ ">=3.9, <3.12", "3.12.0", false },
        .{ "~=3.10", "3.13.0", true },
        .{ "~=3.10.2", "3.11.0", false },
        .{ "==3.11.*", "3.11.4", true },
        .{ "!=3.11.*", "3.11.4", false },
        .{ "~> 1.15", "1.18.0", true },
        .{ "~> 1.15", "2.0.0", false },
        .{ ">= 1.14.0 and < 2.0.0", "1.18.0", true },
        .{ ">1.2", "1.2.5", false },
        .{ "<=1.2", "1.2.5", true },
        .{ "1.2 - 2.3", "2.3.9", true },
        .{ "lts/iron", "20.0.0", null },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s} against {s}\n", .{ case[0], case[1] });
        try std.testing.expectEqual(case[2], satisfies(case[0], parse(case[1]).?.version));
    }
}
