const std = @import("std");
const Position = @import("../core/position.zig").Position;
const Range = @import("../core/range.zig").Range;
const PositionAffinity = @import("../model.zig").PositionAffinity;
const CursorColumns = @import("../core/cursorColumns.zig").CursorColumns;
const strings = @import("../../../base/common/strings.zig");
const AtomicTabMoveOperations = @import("./cursorAtomicMoveOperations.zig").AtomicTabMoveOperations;
const Direction = @import("./cursorAtomicMoveOperations.zig").Direction;
const cursorCommon = @import("../cursorCommon.zig");
const CursorConfiguration = cursorCommon.CursorConfiguration;
const ICursorSimpleModel = cursorCommon.ICursorSimpleModel;
const SingleCursorState = cursorCommon.SingleCursorState;
const SelectionStartKind = cursorCommon.SelectionStartKind;

const MAX_SAFE_SMALL_INTEGER: isize = 1 << 30;

pub const CursorPosition = struct {
    lineNumber: usize,
    column: usize,
    leftoverVisibleColumns: isize,
};

pub const MoveOperations = struct {
    pub fn leftPosition(model: ICursorSimpleModel, position: Position) Position {
        if (position.column > model.getLineMinColumn(model.context, position.lineNumber)) {
            const line = model.getLineContent(model.context, position.lineNumber);
            return Position.init(position.lineNumber, position.column - strings.prevCharLength(line, position.column - 1));
        } else if (position.lineNumber > 1) {
            const newLineNumber = position.lineNumber - 1;
            return Position.init(newLineNumber, model.getLineMaxColumn(model.context, newLineNumber));
        }
        return position;
    }

    fn leftPositionAtomicSoftTabs(model: ICursorSimpleModel, position: Position, tabSize: usize) Position {
        if (position.column <= model.getLineIndentColumn(model.context, position.lineNumber)) {
            const minColumn = model.getLineMinColumn(model.context, position.lineNumber);
            const lineContent = model.getLineContent(model.context, position.lineNumber);
            if (AtomicTabMoveOperations.atomicPosition(lineContent, position.column - 1, tabSize, .Left)) |target| {
                if (target + 1 >= minColumn) return Position.init(position.lineNumber, target + 1);
            }
        }
        return leftPosition(model, position);
    }

    fn left(config: *const CursorConfiguration, model: ICursorSimpleModel, position: Position) CursorPosition {
        const pos = if (config.stickyTabStops)
            leftPositionAtomicSoftTabs(model, position, config.tabSize)
        else
            leftPosition(model, position);
        return .{ .lineNumber = pos.lineNumber, .column = pos.column, .leftoverVisibleColumns = 0 };
    }

    pub fn moveLeft(
        config: *const CursorConfiguration,
        model: ICursorSimpleModel,
        cursor: SingleCursorState,
        inSelectionMode: bool,
        noOfColumns: usize,
    ) SingleCursorState {
        var lineNumber: usize = undefined;
        var column: usize = undefined;

        if (cursor.hasSelection() and !inSelectionMode) {
            lineNumber = cursor.selection.startLineNumber;
            column = cursor.selection.startColumn;
        } else {
            const offset = noOfColumns -| 1;
            const pos = cursor.position.with(null, cursor.position.column -| offset);
            const normalizedPos = model.normalizePosition(model.context, clipPositionColumn(model, pos), .Left);
            const p = left(config, model, normalizedPos);
            lineNumber = p.lineNumber;
            column = p.column;
        }

        return cursor.move(inSelectionMode, lineNumber, column, 0);
    }

    fn clipPositionColumn(model: ICursorSimpleModel, position: Position) Position {
        return Position.init(
            position.lineNumber,
            clipRange(position.column, model.getLineMinColumn(model.context, position.lineNumber), model.getLineMaxColumn(model.context, position.lineNumber)),
        );
    }

    fn clipRange(value: usize, min: usize, max: usize) usize {
        if (value < min) return min;
        if (value > max) return max;
        return value;
    }

    pub fn rightPosition(model: ICursorSimpleModel, lineNumber: usize, column: usize) Position {
        var newLineNumber = lineNumber;
        var newColumn = column;
        if (newColumn < model.getLineMaxColumn(model.context, newLineNumber)) {
            const line = model.getLineContent(model.context, newLineNumber);
            newColumn += strings.nextCharLength(line, newColumn - 1);
        } else if (newLineNumber < model.getLineCount(model.context)) {
            newLineNumber += 1;
            newColumn = model.getLineMinColumn(model.context, newLineNumber);
        }
        return model.normalizePosition(model.context, Position.init(newLineNumber, newColumn), .Right);
    }

    pub fn rightPositionAtomicSoftTabs(model: ICursorSimpleModel, lineNumber: usize, column: usize, tabSize: usize) Position {
        if (column < model.getLineIndentColumn(model.context, lineNumber)) {
            const lineContent = model.getLineContent(model.context, lineNumber);
            if (AtomicTabMoveOperations.atomicPosition(lineContent, column - 1, tabSize, .Right)) |target| return Position.init(lineNumber, target + 1);
        }
        return rightPosition(model, lineNumber, column);
    }

    fn right(config: *const CursorConfiguration, model: ICursorSimpleModel, position: Position) CursorPosition {
        const pos = if (config.stickyTabStops)
            rightPositionAtomicSoftTabs(model, position.lineNumber, position.column, config.tabSize)
        else
            rightPosition(model, position.lineNumber, position.column);
        return .{ .lineNumber = pos.lineNumber, .column = pos.column, .leftoverVisibleColumns = 0 };
    }

    pub fn moveRight(
        config: *const CursorConfiguration,
        model: ICursorSimpleModel,
        cursor: SingleCursorState,
        inSelectionMode: bool,
        noOfColumns: usize,
    ) SingleCursorState {
        var lineNumber: usize = undefined;
        var column: usize = undefined;
        if (cursor.hasSelection() and !inSelectionMode) {
            lineNumber = cursor.selection.endLineNumber;
            column = cursor.selection.endColumn;
        } else {
            const offset = noOfColumns -| 1;
            const pos = cursor.position.with(null, cursor.position.column +| offset);
            const normalizedPos = model.normalizePosition(model.context, clipPositionColumn(model, pos), .Right);
            const r = right(config, model, normalizedPos);
            lineNumber = r.lineNumber;
            column = r.column;
        }
        return cursor.move(inSelectionMode, lineNumber, column, 0);
    }

    pub fn vertical(
        config: *const CursorConfiguration,
        model: ICursorSimpleModel,
        lineNumber: usize,
        column: usize,
        leftoverVisibleColumns: isize,
        newLineNumber: usize,
        allowMoveOnEdgeLine: bool,
        normalizationAffinity: ?PositionAffinity,
    ) CursorPosition {
        // `leftoverVisibleColumns` is the difference between the desired
        // visible column and the one the caret could actually reach. It is
        // negative when the desired column falls inside a tab and the caret
        // snapped forward to the tab stop.
        const currentVisibleColumn: isize = @as(isize, @intCast(CursorColumns.visibleColumnFromColumn(
            model.getLineContent(model.context, lineNumber),
            column,
            config.tabSize,
        ))) + leftoverVisibleColumns;
        const lineCount = model.getLineCount(model.context);
        const wasOnFirstPosition = lineNumber == 1 and column == 1;
        const wasOnLastPosition = lineNumber == lineCount and column == model.getLineMaxColumn(model.context, lineNumber);
        const wasAtEdgePosition = if (newLineNumber < lineNumber) wasOnFirstPosition else wasOnLastPosition;

        var new_line = newLineNumber;
        var new_column = column;
        if (new_line < 1) {
            new_line = 1;
            new_column = if (allowMoveOnEdgeLine)
                model.getLineMinColumn(model.context, 1)
            else
                @min(model.getLineMaxColumn(model.context, 1), column);
        } else if (new_line > lineCount) {
            new_line = lineCount;
            new_column = if (allowMoveOnEdgeLine)
                model.getLineMaxColumn(model.context, lineCount)
            else
                @min(model.getLineMaxColumn(model.context, lineCount), column);
        } else {
            new_column = if (currentVisibleColumn <= 0)
                1
            else
                config.columnFromVisibleColumn(model, new_line, @intCast(currentVisibleColumn));
        }

        var new_leftover: isize = 0;
        if (!wasAtEdgePosition) {
            const newVisible = CursorColumns.visibleColumnFromColumn(
                model.getLineContent(model.context, new_line),
                new_column,
                config.tabSize,
            );
            new_leftover = currentVisibleColumn - @as(isize, @intCast(newVisible));
        }

        if (normalizationAffinity) |affinity| {
            const normalized = model.normalizePosition(model.context, Position.init(new_line, new_column), affinity);
            new_leftover += @as(isize, @intCast(new_column)) - @as(isize, @intCast(normalized.column));
            new_line = normalized.lineNumber;
            new_column = normalized.column;
        }

        return .{ .lineNumber = new_line, .column = new_column, .leftoverVisibleColumns = new_leftover };
    }

    pub fn down(config: *const CursorConfiguration, model: ICursorSimpleModel, lineNumber: usize, column: usize, leftoverVisibleColumns: isize, count: usize, allowMoveOnLastLine: bool) CursorPosition {
        return vertical(config, model, lineNumber, column, leftoverVisibleColumns, lineNumber +| count, allowMoveOnLastLine, .RightOfInjectedText);
    }

    pub fn moveDown(config: *const CursorConfiguration, model: ICursorSimpleModel, cursor: SingleCursorState, inSelectionMode: bool, linesCount: usize) SingleCursorState {
        var lineNumber = cursor.position.lineNumber;
        var column = cursor.position.column;
        if (cursor.hasSelection() and !inSelectionMode) {
            lineNumber = cursor.selection.endLineNumber;
            column = cursor.selection.endColumn;
        }

        var result: CursorPosition = undefined;
        var i: usize = 0;
        while (true) {
            result = down(config, model, lineNumber + i, column, cursor.leftoverVisibleColumns, linesCount, true);
            const np = model.normalizePosition(model.context, Position.init(result.lineNumber, result.column), .None);
            if (np.lineNumber > lineNumber) break;
            i += 1;
            if (!(i < 10 and lineNumber + i < model.getLineCount(model.context))) break;
        }
        return cursor.move(inSelectionMode, result.lineNumber, result.column, result.leftoverVisibleColumns);
    }

    /// Port extension for the native modal engines (`j`/`k`): `moveDown`, but
    /// a move past the last line keeps the caret in place instead of landing
    /// on the last column. The arrow-key command keeps the upstream edge
    /// behavior, so the two variants share `down`'s `allowMoveOnLastLine`.
    pub fn moveDownClamped(config: *const CursorConfiguration, model: ICursorSimpleModel, cursor: SingleCursorState, inSelectionMode: bool, linesCount: usize) SingleCursorState {
        var lineNumber = cursor.position.lineNumber;
        var column = cursor.position.column;
        if (cursor.hasSelection() and !inSelectionMode) {
            lineNumber = cursor.selection.endLineNumber;
            column = cursor.selection.endColumn;
        }

        var result: CursorPosition = undefined;
        var i: usize = 0;
        while (true) {
            result = down(config, model, lineNumber + i, column, cursor.leftoverVisibleColumns, linesCount, false);
            const np = model.normalizePosition(model.context, Position.init(result.lineNumber, result.column), .None);
            if (np.lineNumber > lineNumber) break;
            i += 1;
            if (!(i < 10 and lineNumber + i < model.getLineCount(model.context))) break;
        }
        return cursor.move(inSelectionMode, result.lineNumber, result.column, result.leftoverVisibleColumns);
    }

    pub fn translateDown(config: *const CursorConfiguration, model: ICursorSimpleModel, cursor: SingleCursorState) SingleCursorState {
        const selection = cursor.selection;
        const selectionStart = down(config, model, selection.selectionStartLineNumber, selection.selectionStartColumn, cursor.selectionStartLeftoverVisibleColumns, 1, false);
        const position = down(config, model, selection.positionLineNumber, selection.positionColumn, cursor.leftoverVisibleColumns, 1, false);
        return SingleCursorState.init(
            Range.init(selectionStart.lineNumber, selectionStart.column, selectionStart.lineNumber, selectionStart.column),
            .Simple,
            selectionStart.leftoverVisibleColumns,
            Position.init(position.lineNumber, position.column),
            position.leftoverVisibleColumns,
        );
    }

    pub fn up(config: *const CursorConfiguration, model: ICursorSimpleModel, lineNumber: usize, column: usize, leftoverVisibleColumns: isize, count: usize, allowMoveOnFirstLine: bool) CursorPosition {
        return vertical(config, model, lineNumber, column, leftoverVisibleColumns, lineNumber -| count, allowMoveOnFirstLine, .LeftOfInjectedText);
    }

    pub fn moveUp(config: *const CursorConfiguration, model: ICursorSimpleModel, cursor: SingleCursorState, inSelectionMode: bool, linesCount: usize) SingleCursorState {
        var lineNumber = cursor.position.lineNumber;
        var column = cursor.position.column;
        if (cursor.hasSelection() and !inSelectionMode) {
            lineNumber = cursor.selection.startLineNumber;
            column = cursor.selection.startColumn;
        }
        const result = up(config, model, lineNumber, column, cursor.leftoverVisibleColumns, linesCount, true);
        return cursor.move(inSelectionMode, result.lineNumber, result.column, result.leftoverVisibleColumns);
    }

    /// Port extension for the native modal engines (`j`/`k`): `moveUp`, but a
    /// move past the first line keeps the caret in place instead of landing
    /// on the first column.
    pub fn moveUpClamped(config: *const CursorConfiguration, model: ICursorSimpleModel, cursor: SingleCursorState, inSelectionMode: bool, linesCount: usize) SingleCursorState {
        var lineNumber = cursor.position.lineNumber;
        var column = cursor.position.column;
        if (cursor.hasSelection() and !inSelectionMode) {
            lineNumber = cursor.selection.startLineNumber;
            column = cursor.selection.startColumn;
        }
        const result = up(config, model, lineNumber, column, cursor.leftoverVisibleColumns, linesCount, false);
        return cursor.move(inSelectionMode, result.lineNumber, result.column, result.leftoverVisibleColumns);
    }

    pub fn translateUp(config: *const CursorConfiguration, model: ICursorSimpleModel, cursor: SingleCursorState) SingleCursorState {
        const selection = cursor.selection;
        const selectionStart = up(config, model, selection.selectionStartLineNumber, selection.selectionStartColumn, cursor.selectionStartLeftoverVisibleColumns, 1, false);
        const position = up(config, model, selection.positionLineNumber, selection.positionColumn, cursor.leftoverVisibleColumns, 1, false);
        return SingleCursorState.init(
            Range.init(selectionStart.lineNumber, selectionStart.column, selectionStart.lineNumber, selectionStart.column),
            .Simple,
            selectionStart.leftoverVisibleColumns,
            Position.init(position.lineNumber, position.column),
            position.leftoverVisibleColumns,
        );
    }

    fn isBlankLine(model: ICursorSimpleModel, lineNumber: usize) bool {
        return model.getLineFirstNonWhitespaceColumn(model.context, lineNumber) == 0;
    }

    pub fn moveToPrevBlankLine(_: *const CursorConfiguration, model: ICursorSimpleModel, cursor: SingleCursorState, inSelectionMode: bool) SingleCursorState {
        var lineNumber = cursor.position.lineNumber;
        while (lineNumber > 1 and isBlankLine(model, lineNumber)) lineNumber -= 1;
        while (lineNumber > 1 and !isBlankLine(model, lineNumber)) lineNumber -= 1;
        return cursor.move(inSelectionMode, lineNumber, model.getLineMinColumn(model.context, lineNumber), 0);
    }

    pub fn moveToNextBlankLine(_: *const CursorConfiguration, model: ICursorSimpleModel, cursor: SingleCursorState, inSelectionMode: bool) SingleCursorState {
        const lineCount = model.getLineCount(model.context);
        var lineNumber = cursor.position.lineNumber;
        while (lineNumber < lineCount and isBlankLine(model, lineNumber)) lineNumber += 1;
        while (lineNumber < lineCount and !isBlankLine(model, lineNumber)) lineNumber += 1;
        return cursor.move(inSelectionMode, lineNumber, model.getLineMinColumn(model.context, lineNumber), 0);
    }

    pub fn moveToBeginningOfLine(_: *const CursorConfiguration, model: ICursorSimpleModel, cursor: SingleCursorState, inSelectionMode: bool) SingleCursorState {
        const lineNumber = cursor.position.lineNumber;
        const minColumn = model.getLineMinColumn(model.context, lineNumber);
        const firstNonBlankColumn = model.getLineFirstNonWhitespaceColumn(model.context, lineNumber);
        const effectiveFirst = if (firstNonBlankColumn == 0) minColumn else firstNonBlankColumn;
        const column = if (cursor.position.column == effectiveFirst) minColumn else effectiveFirst;
        return cursor.move(inSelectionMode, lineNumber, column, 0);
    }

    pub fn moveToEndOfLine(_: *const CursorConfiguration, model: ICursorSimpleModel, cursor: SingleCursorState, inSelectionMode: bool, sticky: bool) SingleCursorState {
        const maxColumn = model.getLineMaxColumn(model.context, cursor.position.lineNumber);
        return cursor.move(inSelectionMode, cursor.position.lineNumber, maxColumn, if (sticky) MAX_SAFE_SMALL_INTEGER - @as(isize, @intCast(maxColumn)) else 0);
    }

    pub fn moveToBeginningOfBuffer(_: *const CursorConfiguration, _: ICursorSimpleModel, cursor: SingleCursorState, inSelectionMode: bool) SingleCursorState {
        return cursor.move(inSelectionMode, 1, 1, 0);
    }

    pub fn moveToEndOfBuffer(_: *const CursorConfiguration, model: ICursorSimpleModel, cursor: SingleCursorState, inSelectionMode: bool) SingleCursorState {
        const lastLineNumber = model.getLineCount(model.context);
        return cursor.move(inSelectionMode, lastLineNumber, model.getLineMaxColumn(model.context, lastLineNumber), 0);
    }
};

const MoveTestModel = struct {
    lines: []const []const u8,

    fn getLineCount(context: *anyopaque) usize {
        const self: *MoveTestModel = @ptrCast(@alignCast(context));
        return self.lines.len;
    }
    fn getLineContent(context: *anyopaque, lineNumber: usize) []const u8 {
        const self: *MoveTestModel = @ptrCast(@alignCast(context));
        return self.lines[lineNumber - 1];
    }
    fn getLineMinColumn(_: *anyopaque, _: usize) usize {
        return 1;
    }
    fn getLineMaxColumn(context: *anyopaque, lineNumber: usize) usize {
        return getLineContent(context, lineNumber).len + 1;
    }
    fn getLineFirstNonWhitespaceColumn(context: *anyopaque, lineNumber: usize) usize {
        const line = getLineContent(context, lineNumber);
        for (line, 0..) |ch, i| {
            if (ch != ' ' and ch != '\t' and ch != '\r') return i + 1;
        }
        return 0;
    }
    fn getLineLastNonWhitespaceColumn(context: *anyopaque, lineNumber: usize) usize {
        const line = getLineContent(context, lineNumber);
        var i = line.len;
        while (i > 0) : (i -= 1) {
            const ch = line[i - 1];
            if (ch != ' ' and ch != '\t' and ch != '\r') return i;
        }
        return 0;
    }
    fn normalizePosition(context: *anyopaque, position: Position, _: PositionAffinity) Position {
        const lineCount = getLineCount(context);
        const line = @min(@max(position.lineNumber, 1), lineCount);
        const maxColumn = getLineMaxColumn(context, line);
        return Position.init(line, @min(@max(position.column, 1), maxColumn));
    }
    fn getLineIndentColumn(context: *anyopaque, lineNumber: usize) usize {
        const first = getLineFirstNonWhitespaceColumn(context, lineNumber);
        return if (first == 0) getLineMaxColumn(context, lineNumber) else first;
    }

    fn interface(self: *MoveTestModel) ICursorSimpleModel {
        return .{
            .context = self,
            .getLineCount = getLineCount,
            .getLineContent = getLineContent,
            .getLineMinColumn = getLineMinColumn,
            .getLineMaxColumn = getLineMaxColumn,
            .getLineFirstNonWhitespaceColumn = getLineFirstNonWhitespaceColumn,
            .getLineLastNonWhitespaceColumn = getLineLastNonWhitespaceColumn,
            .normalizePosition = normalizePosition,
            .getLineIndentColumn = getLineIndentColumn,
        };
    }
};

test "cursor move: left and right positions" {
    const lines = [_][]const u8{ "abc", "defg", "" };
    var test_model = MoveTestModel{ .lines = &lines };
    const model = test_model.interface();

    const left_from_start = MoveOperations.leftPosition(model, Position.init(2, 1));
    try std.testing.expectEqual(@as(usize, 1), left_from_start.lineNumber);
    try std.testing.expectEqual(@as(usize, 4), left_from_start.column);

    const left = MoveOperations.leftPosition(model, Position.init(2, 3));
    try std.testing.expectEqual(@as(usize, 2), left.column);

    const right_wrap = MoveOperations.rightPosition(model, 2, 5);
    try std.testing.expectEqual(@as(usize, 3), right_wrap.lineNumber);
    try std.testing.expectEqual(@as(usize, 1), right_wrap.column);

    const right = MoveOperations.rightPosition(model, 2, 1);
    try std.testing.expectEqual(@as(usize, 2), right.column);
}

test "cursor move: horizontal movement skips whole grapheme clusters" {
    // Port columns are UTF-8 byte columns (VS Code uses UTF-16 code units).
    // "e" + U+0301 is one 3-byte cluster, then "x".
    const lines = [_][]const u8{ "e\u{0301}x", "\u{1F1EF}\u{1F1F5}", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}" };
    var test_model = MoveTestModel{ .lines = &lines };
    const model = test_model.interface();

    try std.testing.expectEqual(@as(usize, 4), MoveOperations.rightPosition(model, 1, 1).column);
    try std.testing.expectEqual(@as(usize, 5), MoveOperations.rightPosition(model, 1, 4).column);
    try std.testing.expectEqual(@as(usize, 1), MoveOperations.leftPosition(model, Position.init(1, 4)).column);
    try std.testing.expectEqual(@as(usize, 4), MoveOperations.leftPosition(model, Position.init(1, 5)).column);

    // Two regional indicators form one 8-byte flag cluster.
    try std.testing.expectEqual(@as(usize, 9), MoveOperations.rightPosition(model, 2, 1).column);
    try std.testing.expectEqual(@as(usize, 1), MoveOperations.leftPosition(model, Position.init(2, 9)).column);

    // The ZWJ family is one 18-byte cluster.
    try std.testing.expectEqual(@as(usize, 19), MoveOperations.rightPosition(model, 3, 1).column);
    try std.testing.expectEqual(@as(usize, 1), MoveOperations.leftPosition(model, Position.init(3, 19)).column);
}

test "cursor move: moveLeft, moveRight, vertical, and line boundaries" {
    const lines = [_][]const u8{ "abc", "defg", "" };
    var test_model = MoveTestModel{ .lines = &lines };
    const model = test_model.interface();
    const config = CursorConfiguration{ .tabSize = 4, .indentSize = 4, .insertSpaces = true, .pageSize = 1 };

    const cursor = SingleCursorState.init(Range.init(2, 3, 2, 3), .Simple, 0, Position.init(2, 3), 0);

    const left = MoveOperations.moveLeft(&config, model, cursor, false, 1);
    try std.testing.expectEqual(@as(usize, 2), left.position.column);

    const right = MoveOperations.moveRight(&config, model, cursor, false, 1);
    try std.testing.expectEqual(@as(usize, 4), right.position.column);
    try std.testing.expectEqual(left.position, MoveOperations.moveLeft(&config, model, cursor, false, 0).position);
    try std.testing.expectEqual(right.position, MoveOperations.moveRight(&config, model, cursor, false, 0).position);
    const longest = std.math.maxInt(usize);
    try std.testing.expectEqual(Position.init(1, 4), MoveOperations.moveLeft(&config, model, cursor, false, longest).position);
    try std.testing.expectEqual(Position.init(3, 1), MoveOperations.moveRight(&config, model, cursor, false, longest).position);

    const vertical = MoveOperations.vertical(&config, model, 1, 2, 0, 2, false, null);
    try std.testing.expectEqual(@as(usize, 2), vertical.lineNumber);
    try std.testing.expectEqual(@as(usize, 2), vertical.column);
    try std.testing.expectEqual(@as(isize, 0), vertical.leftoverVisibleColumns);

    const down = MoveOperations.moveDown(&config, model, cursor, false, 1);
    try std.testing.expectEqual(@as(usize, 3), down.position.lineNumber);

    const up = MoveOperations.moveUp(&config, model, cursor, false, 1);
    try std.testing.expectEqual(@as(usize, 1), up.position.lineNumber);

    const end = MoveOperations.moveToEndOfLine(&config, model, cursor, false, true);
    try std.testing.expectEqual(@as(usize, 5), end.position.column);
    try std.testing.expect(end.leftoverVisibleColumns > 0);
}

test "cursor move: vertical keeps the visible column across tab indentation" {
    // The two lines from the down-arrow report: one tab vs two tabs. The
    // caret sits before the `h` of `length` on line 1 (column 27, visible
    // column 29 with tabSize 4), so down must land before `]` on line 2
    // (column 24, visible column 29), not before `;`.
    const lines = [_][]const u8{
        "\twhile (pos < source.length && depth > 0) {",
        "\t\tconst ch = source[pos];",
    };
    var test_model = MoveTestModel{ .lines = &lines };
    const model = test_model.interface();
    const config = CursorConfiguration{ .tabSize = 4, .indentSize = 4, .insertSpaces = false, .pageSize = 1 };

    const start_visible = CursorColumns.visibleColumnFromColumn(lines[0], 27, config.tabSize);
    try std.testing.expectEqual(@as(usize, 29), start_visible);
    try std.testing.expectEqual(@as(usize, 30), CursorColumns.toStatusbarColumn(lines[0], 27, config.tabSize));

    const down = MoveOperations.down(&config, model, 1, 27, 0, 1, true);
    try std.testing.expectEqual(@as(usize, 2), down.lineNumber);
    try std.testing.expectEqual(@as(usize, 24), down.column);
    try std.testing.expectEqual(@as(isize, 0), down.leftoverVisibleColumns);
    try std.testing.expectEqual(start_visible, CursorColumns.visibleColumnFromColumn(lines[1], down.column, config.tabSize));
    try std.testing.expectEqual(@as(usize, 30), CursorColumns.toStatusbarColumn(lines[1], down.column, config.tabSize));
}

test "cursor move: vertical keeps a negative leftover column" {
    // Desired visible column 3 lies inside the tab on line 2, so the caret
    // snaps to the tab's right edge and records -1. Down again must still aim
    // at visible column 3, not at the tab edge (4), as upstream does.
    const lines = [_][]const u8{ "   x", "\tx", "   x" };
    var test_model = MoveTestModel{ .lines = &lines };
    const model = test_model.interface();
    const config = CursorConfiguration{ .tabSize = 4, .indentSize = 4, .insertSpaces = true, .pageSize = 1 };

    const first = MoveOperations.down(&config, model, 1, 4, 0, 1, true);
    try std.testing.expectEqual(@as(usize, 2), first.lineNumber);
    try std.testing.expectEqual(@as(usize, 2), first.column);
    try std.testing.expectEqual(@as(isize, -1), first.leftoverVisibleColumns);

    const second = MoveOperations.down(&config, model, 2, first.column, first.leftoverVisibleColumns, 1, true);
    try std.testing.expectEqual(@as(usize, 3), second.lineNumber);
    try std.testing.expectEqual(@as(usize, 4), second.column);
    try std.testing.expectEqual(@as(isize, 0), second.leftoverVisibleColumns);
}
