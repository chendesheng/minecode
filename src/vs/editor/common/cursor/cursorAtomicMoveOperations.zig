const std = @import("std");
const CursorColumns = @import("../core/cursorColumns.zig").CursorColumns;

pub const Direction = enum {
    Left,
    Right,
    Nearest,
};

pub const WhitespaceColumn = struct {
    previous_stop: ?struct { position: usize, column: usize } = null,
    visible_column: usize,
};

pub const AtomicTabMoveOperations = struct {
    /// Returns the 0-based visible column within leading whitespace, including its end.
    pub fn whitespaceVisibleColumn(lineContent: []const u8, position: usize, tabSize: usize) ?WhitespaceColumn {
        if (position > lineContent.len) return null;
        var result = WhitespaceColumn{ .visible_column = 0 };
        for (lineContent[0..position], 0..) |ch, i| {
            if (result.visible_column % tabSize == 0) {
                result.previous_stop = .{ .position = i, .column = result.visible_column };
            }
            switch (ch) {
                ' ' => result.visible_column += 1,
                '\t' => result.visible_column = CursorColumns.nextRenderTabStop(result.visible_column, tabSize),
                else => return null,
            }
        }
        return result;
    }

    /// Returns the 0-based target when atomic soft tabs apply.
    pub fn atomicPosition(lineContent: []const u8, position: usize, tabSize: usize, direction: Direction) ?usize {
        const lineLength = lineContent.len;
        const column = whitespaceVisibleColumn(lineContent, position, tabSize) orelse return null;

        const left = switch (direction) {
            .Left => true,
            .Right => false,
            .Nearest => blk: {
                if (column.visible_column % tabSize == 0) return position;
                break :blk (column.visible_column % tabSize) <= (tabSize / 2);
            },
        };

        if (left) {
            const stop = column.previous_stop orelse return null;
            var currentVisibleColumn = stop.column;
            var i = stop.position;
            while (i < lineLength) : (i += 1) {
                if (currentVisibleColumn == stop.column + tabSize) return stop.position;
                switch (lineContent[i]) {
                    ' ' => currentVisibleColumn += 1,
                    '\t' => currentVisibleColumn = CursorColumns.nextRenderTabStop(currentVisibleColumn, tabSize),
                    else => return null,
                }
            }
            if (currentVisibleColumn == stop.column + tabSize) return stop.position;
            return null;
        }

        const targetVisibleColumn = CursorColumns.nextRenderTabStop(column.visible_column, tabSize);
        var currentVisibleColumn: usize = column.visible_column;
        var i = position;
        while (i < lineLength) : (i += 1) {
            if (currentVisibleColumn == targetVisibleColumn) return i;
            switch (lineContent[i]) {
                ' ' => currentVisibleColumn += 1,
                '\t' => currentVisibleColumn = CursorColumns.nextRenderTabStop(currentVisibleColumn, tabSize),
                else => return null,
            }
        }
        if (currentVisibleColumn == targetVisibleColumn) return lineLength;
        return null;
    }
};

fn expectWhitespace(line: []const u8, tabSize: usize, expected: []const ?WhitespaceColumn) !void {
    for (expected, 0..) |expected_column, position| {
        try std.testing.expectEqualDeep(expected_column, AtomicTabMoveOperations.whitespaceVisibleColumn(line, position, tabSize));
    }
}

test "cursor atomic move: whitespaceVisibleColumn" {
    try expectWhitespace("        ", 4, &.{
        .{ .visible_column = 0 },
        .{ .previous_stop = .{ .position = 0, .column = 0 }, .visible_column = 1 },
        .{ .previous_stop = .{ .position = 0, .column = 0 }, .visible_column = 2 },
        .{ .previous_stop = .{ .position = 0, .column = 0 }, .visible_column = 3 },
        .{ .previous_stop = .{ .position = 0, .column = 0 }, .visible_column = 4 },
        .{ .previous_stop = .{ .position = 4, .column = 4 }, .visible_column = 5 },
        .{ .previous_stop = .{ .position = 4, .column = 4 }, .visible_column = 6 },
        .{ .previous_stop = .{ .position = 4, .column = 4 }, .visible_column = 7 },
        .{ .previous_stop = .{ .position = 4, .column = 4 }, .visible_column = 8 },
        null,
    });
    try expectWhitespace("\t", 4, &.{
        .{ .visible_column = 0 },
        .{ .previous_stop = .{ .position = 0, .column = 0 }, .visible_column = 4 },
        null,
    });
    try expectWhitespace(" \tA", 4, &.{
        .{ .visible_column = 0 },
        .{ .previous_stop = .{ .position = 0, .column = 0 }, .visible_column = 1 },
        .{ .previous_stop = .{ .position = 0, .column = 0 }, .visible_column = 4 },
        null,
        null,
    });
}

test "cursor atomic move: atomicPosition" {
    const line = "        ";
    const left = [_]?usize{ null, 0, 0, 0, 0, 4, 4, 4, 4, null };
    const right = [_]?usize{ 4, 4, 4, 4, 8, 8, 8, 8, null, null };
    const nearest = [_]?usize{ 0, 0, 0, 4, 4, 4, 4, 8, 8, null };
    for (left, 0..) |expected, position| {
        try std.testing.expectEqual(expected, AtomicTabMoveOperations.atomicPosition(line, position, 4, .Left));
    }
    for (right, 0..) |expected, position| {
        try std.testing.expectEqual(expected, AtomicTabMoveOperations.atomicPosition(line, position, 4, .Right));
    }
    for (nearest, 0..) |expected, position| {
        try std.testing.expectEqual(expected, AtomicTabMoveOperations.atomicPosition(line, position, 4, .Nearest));
    }

    const partial = "      foo";
    try std.testing.expectEqual(@as(?usize, 0), AtomicTabMoveOperations.atomicPosition(partial, 4, 4, .Left));
    try std.testing.expectEqual(@as(?usize, 4), AtomicTabMoveOperations.atomicPosition(partial, 0, 4, .Right));
    try std.testing.expectEqual(@as(?usize, 4), AtomicTabMoveOperations.atomicPosition(partial, 3, 4, .Nearest));
}
