// Port of `node-jsonc-parser/src/test/string-intern.test.ts`.

const std = @import("std");
const intern = @import("../stringIntern.zig");

test "jsonc-parser string-intern: spaces intern" {
    const allocator = std.testing.allocator;
    for (0..intern.cached_spaces.len) |i| {
        const expected = try allocator.alloc(u8, i);
        defer allocator.free(expected);
        @memset(expected, ' ');
        try std.testing.expectEqualStrings(expected, intern.cached_spaces[i]);
    }
}

test "jsonc-parser string-intern: break lines with spaces intern" {
    const allocator = std.testing.allocator;
    const indent_types = [_]intern.IndentType{ .space, .tab };
    const eols = [_]intern.SupportedEOL{ .lf, .cr, .crlf };
    for (indent_types) |indent_type| {
        for (eols) |eol| {
            for (0..intern.max_cached_values) |i| {
                const eol_str = eol.slice();
                const expected = try allocator.alloc(u8, eol_str.len + i);
                defer allocator.free(expected);
                @memcpy(expected[0..eol_str.len], eol_str);
                @memset(expected[eol_str.len..], indent_type.char());
                const actual = intern.cached_break_lines_with_spaces.get(indent_type, eol, i).?;
                try std.testing.expectEqualStrings(expected, actual);
            }
            try std.testing.expect(intern.cached_break_lines_with_spaces.get(indent_type, eol, intern.max_cached_values) == null);
        }
    }
}
