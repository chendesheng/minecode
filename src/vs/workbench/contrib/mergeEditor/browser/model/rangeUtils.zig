// Port of `src/vs/workbench/contrib/mergeEditor/browser/model/rangeUtils.ts`.
const std = @import("std");
const Position = @import("../../../../../editor/common/core/position.zig").Position;
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const TextLength = @import("../../../../../editor/common/core/text/textLength.zig").TextLength;

pub fn rangeContainsPosition(range: Range, position: Position) bool {
    if (position.lineNumber < range.startLineNumber or position.lineNumber > range.endLineNumber) {
        return false;
    }
    if (position.lineNumber == range.startLineNumber and position.column < range.startColumn) {
        return false;
    }
    if (position.lineNumber == range.endLineNumber and position.column >= range.endColumn) {
        return false;
    }
    return true;
}

pub fn lengthOfRange(range: Range) TextLength {
    if (range.startLineNumber == range.endLineNumber) {
        return .{ .lineCount = 0, .columnCount = range.endColumn - range.startColumn };
    }
    return .{ .lineCount = range.endLineNumber - range.startLineNumber, .columnCount = range.endColumn - 1 };
}

pub fn lengthBetweenPositions(position1: Position, position2: Position) TextLength {
    if (position1.lineNumber == position2.lineNumber) {
        return .{ .lineCount = 0, .columnCount = position2.column - position1.column };
    }
    return .{ .lineCount = position2.lineNumber - position1.lineNumber, .columnCount = position2.column - 1 };
}

pub fn addLength(position: Position, length: TextLength) Position {
    if (length.lineCount == 0) {
        return Position.init(position.lineNumber, position.column + length.columnCount);
    }
    return Position.init(position.lineNumber + length.lineCount, length.columnCount + 1);
}

pub fn rangeIsBeforeOrTouching(range: Range, other: Range) bool {
    return range.endLineNumber < other.startLineNumber or
        (range.endLineNumber == other.startLineNumber and range.endColumn <= other.startColumn);
}

test "rangeUtils: contains, lengths and positions" {
    const range_value = Range.init(2, 3, 4, 5);
    try std.testing.expect(!rangeContainsPosition(range_value, Position.init(1, 1)));
    try std.testing.expect(!rangeContainsPosition(range_value, Position.init(2, 2)));
    try std.testing.expect(rangeContainsPosition(range_value, Position.init(2, 3)));
    try std.testing.expect(rangeContainsPosition(range_value, Position.init(3, 1)));
    try std.testing.expect(!rangeContainsPosition(range_value, Position.init(4, 5)));

    try std.testing.expectEqual(
        TextLength{ .lineCount = 0, .columnCount = 2 },
        lengthOfRange(Range.init(2, 3, 2, 5)),
    );
    try std.testing.expectEqual(
        TextLength{ .lineCount = 2, .columnCount = 4 },
        lengthOfRange(Range.init(2, 3, 4, 5)),
    );
    try std.testing.expectEqual(
        TextLength{ .lineCount = 2, .columnCount = 4 },
        lengthBetweenPositions(Position.init(2, 3), Position.init(4, 5)),
    );
    try std.testing.expectEqual(
        Position.init(4, 5),
        addLength(Position.init(2, 3), TextLength{ .lineCount = 2, .columnCount = 4 }),
    );
    try std.testing.expect(rangeIsBeforeOrTouching(Range.init(1, 1, 2, 4), Range.init(2, 4, 3, 1)));
    try std.testing.expect(!rangeIsBeforeOrTouching(Range.init(1, 1, 2, 5), Range.init(2, 4, 3, 1)));
}
