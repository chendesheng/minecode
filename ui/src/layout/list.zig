//! List numbering and outside marker text for boxes and virtualized rows.
//! Following TermDOM and WebKit, each list owns its counter. Terminal lists
//! reserve the widest marker plus one space, keeping nested lists compact.

const std = @import("std");

/// HTML integer attributes accept leading whitespace, a sign and digits.
pub fn integer(attribute: ?[]const u8) ?i32 {
    const value = std.mem.trimStart(u8, attribute orelse return null, " \t\n\r\x0c");
    if (value.len == 0) return null;
    var end: usize = @intFromBool(value[0] == '-' or value[0] == '+');
    while (end < value.len and std.ascii.isDigit(value[end])) end += 1;
    return std.fmt.parseInt(i32, value[0..end], 10) catch null;
}

pub const Ordinal = struct {
    number: ?i32,
    depth: usize,
    gutter: usize,
};

pub const Counter = struct {
    current: i32,
    reversed: bool,

    pub fn init(start: ?i32, reversed: bool, count: usize) Counter {
        return .{
            .current = start orelse if (reversed) std.math.cast(i32, count) orelse std.math.maxInt(i32) else 1,
            .reversed = reversed,
        };
    }

    pub fn next(self: *Counter, value: ?i32) i32 {
        const ordinal = value orelse self.current;
        self.current = if (self.reversed) ordinal -| 1 else ordinal +| 1;
        return ordinal;
    }
};

pub fn marker(allocator: std.mem.Allocator, ordinal: ?i32, depth: usize) ![]const u8 {
    if (ordinal) |number| return std.fmt.allocPrint(allocator, "{d}. ", .{number});
    return switch (depth) {
        0 => "• ",
        1 => "◦ ",
        else => "▪ ",
    };
}

pub fn alignMarker(allocator: std.mem.Allocator, text: []const u8, cells: usize, gutter: usize) ![]const u8 {
    const padding = gutter -| cells;
    if (padding == 0) return text;
    const aligned = try allocator.alloc(u8, padding + text.len);
    @memset(aligned[0..padding], ' ');
    @memcpy(aligned[padding..], text);
    return aligned;
}
