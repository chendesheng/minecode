//! Shared string, regex, key-chord, color, and path utilities for the E2E DSL.
const std = @import("std");
const re = @import("pcre2");
const ast = @import("ast.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;
pub const Str = ast.Str;

pub fn eq(x: Str, y: Str) bool {
    return mem.eql(u8, x, y);
}

pub fn starts(x: Str, y: Str) bool {
    return mem.startsWith(u8, x, y);
}

pub fn trim(s: Str) Str {
    return mem.trim(u8, s, " \t\r\n");
}

pub fn matches(pattern: Str, text: Str) !bool {
    var err: c_int = 0;
    var off: usize = 0;
    const code = re.pcre2_compile_8(pattern.ptr, pattern.len, re.PCRE2_UTF, &err, &off, null) orelse return error.InvalidPattern;
    defer re.pcre2_code_free_8(code);
    const data = re.pcre2_match_data_create_from_pattern_8(code, null) orelse return error.OutOfMemory;
    defer re.pcre2_match_data_free_8(data);
    const n = re.pcre2_match_8(code, text.ptr, text.len, 0, 0, data, null);
    if (n == re.PCRE2_ERROR_NOMATCH) return false;
    if (n < 0) return error.MatchFailed;
    return true;
}

pub fn keyBytes(a: Allocator, name: Str) !Str {
    const key = try std.ascii.allocLowerString(a, name);
    const named = std.StaticStringMap(Str).initComptime(.{
        .{ "enter", "\r" },
        .{ "escape", "\x1b" },
        .{ "esc", "\x1b" },
        .{ "tab", "\t" },
        .{ "backspace", "\x7f" },
        .{ "space", " " },
        .{ "ctrl+space", "\x00" },
        .{ "shift+tab", "\x1b[Z" },
    });
    if (named.get(key)) |v| return v;
    if (key.len == 6 and starts(key, "ctrl+") and std.ascii.isAlphabetic(key[5])) {
        return a.dupe(u8, &.{key[5] - 96});
    }
    if (key.len == 5 and starts(key, "alt+") and std.ascii.isAlphanumeric(key[4])) {
        return a.dupe(u8, &.{ 27, key[4] });
    }
    var parts = mem.splitScalar(u8, key, '+');
    var mods: u8 = 0;
    var base = parts.first();
    while (parts.next()) |part| {
        const bit: u8 = if (eq(base, "shift")) 1 else if (eq(base, "alt")) 2 else if (eq(base, "ctrl")) 4 else return error.UnknownKey;
        if (mods & bit != 0) return error.UnknownKey;
        mods |= bit;
        base = part;
    }
    const suffix = if (mods == 0) "" else try std.fmt.allocPrint(a, ";{d}", .{1 + mods});
    for ([_]Str{ "up", "down", "right", "left", "home", "end" }, "ABCDHF") |k, c| {
        if (eq(base, k)) return std.fmt.allocPrint(a, "\x1b[{s}{s}{c}", .{ if (mods == 0) @as(Str, "") else "1", suffix, c });
    }
    for (
        [_]Str{ "insert", "delete", "pageup", "pagedown", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12" },
        [_]u8{ 2, 3, 5, 6, 11, 12, 13, 14, 15, 17, 18, 19, 20, 21, 23, 24 },
    ) |k, n| {
        if (eq(base, k)) return std.fmt.allocPrint(a, "\x1b[{d}{s}~", .{ n, suffix });
    }
    return error.UnknownKey;
}

/// Validates a relative path that must stay strictly inside the fixture root.
pub fn pathName(name: Str) !void {
    if (name.len == 0 or name[0] == '/' or name[0] == '\\' or mem.findAny(u8, name, "\x00:") != null) {
        return error.InvalidFixturePath;
    }
    var parts = mem.tokenizeAny(u8, name, "/\\");
    var ok = false;
    while (parts.next()) |part| {
        if (eq(part, "..")) return error.InvalidFixturePath;
        if (!eq(part, ".")) ok = true;
    }
    if (!ok) return error.InvalidFixturePath;
}

/// Validates a relative file reference for reading (may use `../` relative to the script).
pub fn fileReference(name: Str) !void {
    if (name.len == 0 or name[0] == '/' or name[0] == '\\' or mem.findAny(u8, name, "\x00:") != null) {
        return error.InvalidFileReference;
    }
}

pub fn parseHexColor(v: Str) !u32 {
    if (v.len != 7 or v[0] != '#') return error.InvalidColor;
    for (v[1..]) |c| if (!std.ascii.isHex(c)) return error.InvalidColor;
    return std.fmt.parseInt(u32, v[1..], 16) catch return error.InvalidColor;
}

pub fn normalizeLf(a: Allocator, text: Str) !Str {
    if (mem.findScalar(u8, text, '\r') == null) return text;
    return mem.replaceOwned(u8, a, text, "\r\n", "\n");
}

pub fn exprToJson(a: Allocator, expr: ast.Expr) !std.json.Value {
    return switch (expr) {
        .literal => |lit| switch (lit.value) {
            .string => |s| .{ .string = s },
            .int => |n| .{ .integer = n },
            .float => |f| .{ .float = f },
            .bool => |b| .{ .bool = b },
            .null => .null,
            .list => |items| blk: {
                var arr = std.json.Array.init(a);
                for (items) |item| try arr.append(try exprToJson(a, item));
                break :blk .{ .array = arr };
            },
            .map => |entries| blk: {
                var obj: std.json.ObjectMap = .empty;
                for (entries) |entry| {
                    try obj.put(a, entry.key, try exprToJson(a, entry.value));
                }
                break :blk .{ .object = obj };
            },
            else => error.InvalidJsonValue,
        },
        else => error.InvalidJsonValue,
    };
}
