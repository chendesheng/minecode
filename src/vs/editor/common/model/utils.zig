// Port of `src/vs/editor/common/model/utils.ts`.
const std = @import("std");

/// Whitespace-only lines have no indentation level.
pub fn computeIndentLevel(line: []const u8, tabSize: usize) ?usize {
    var indent: usize = 0;
    var i: usize = 0;
    const len = line.len;

    while (i < len) {
        const ch = line[i];
        if (ch == ' ') {
            indent += 1;
        } else if (ch == '\t') {
            indent = indent - @mod(indent, tabSize) + tabSize;
        } else {
            break;
        }
        i += 1;
    }

    if (i == len) {
        return null;
    }

    return indent;
}

test "modelUtils: computeIndentLevel" {
    try std.testing.expectEqual(@as(?usize, 0), computeIndentLevel("abc", 4));
    try std.testing.expectEqual(@as(?usize, 2), computeIndentLevel("  abc", 4));
    try std.testing.expectEqual(@as(?usize, 4), computeIndentLevel("\tabc", 4));
    try std.testing.expectEqual(@as(?usize, 8), computeIndentLevel("\t\tabc", 4));
    try std.testing.expectEqual(@as(?usize, 4), computeIndentLevel("  \tabc", 4));
    try std.testing.expectEqual(@as(?usize, 6), computeIndentLevel("\t  abc", 4));
    try std.testing.expectEqual(null, computeIndentLevel("", 4));
    try std.testing.expectEqual(null, computeIndentLevel(" \t ", 4));
}
