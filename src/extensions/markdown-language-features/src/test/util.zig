// Port of the test helpers in
// `extensions/markdown-language-features/src/test/util.ts`.
//
// `joinLines` joins with `\n` instead of the host line ending so the native
// tests exercise the same document on every platform; the parser handles both.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn joinLines(allocator: Allocator, parts: []const []const u8) ![]const u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();
    for (parts, 0..) |part, index| {
        if (index > 0) try out.append('\n');
        try out.appendSlice(part);
    }
    return out.toOwnedSlice();
}
