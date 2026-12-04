// Port of `src/vs/editor/contrib/caretOperations/browser/moveCaretCommand.ts`.
const std = @import("std");

const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;
const editor_common = @import("../../../common/editorCommon.zig");
const ICommand = editor_common.ICommand;
const ICursorStateComputerData = editor_common.ICursorStateComputerData;
const IEditOperationBuilder = editor_common.IEditOperationBuilder;
const commandOf = editor_common.commandOf;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;

pub const MoveCaretCommand = struct {
    selection: Selection,
    is_moving_left: bool,
    moved_bytes: usize = 1,

    pub fn init(selection: Selection, is_moving_left: bool) MoveCaretCommand {
        return .{ .selection = selection, .is_moving_left = is_moving_left };
    }

    pub fn interface(self: *MoveCaretCommand) ICommand {
        return commandOf(MoveCaretCommand).of(self);
    }

    pub fn getEditOperations(self: *MoveCaretCommand, model: *TextModel, builder: IEditOperationBuilder) !void {
        self.moved_bytes = 0;
        if (self.selection.startLineNumber != self.selection.endLineNumber or self.selection.isEmpty()) return;

        const line_number = self.selection.startLineNumber;
        const start_column = self.selection.startColumn;
        const end_column = self.selection.endColumn;
        if (self.is_moving_left and start_column == 1) return;
        if (!self.is_moving_left and end_column == model.getLineMaxColumn(line_number)) return;

        const content = try model.getLineContent(line_number);
        defer content.deinit();
        if (self.is_moving_left) {
            var previous = start_column - 2;
            while (previous > 0 and content.items[previous] & 0xc0 == 0x80) previous -= 1;
            self.moved_bytes = start_column - 1 - previous;
            const range_before = Range.init(line_number, previous + 1, line_number, start_column);
            const char_before = try model.getValueInRange(range_before, null);
            defer char_before.deinit();
            try builder.addEditOperation(range_before, null, false);
            try builder.addEditOperation(Range.init(line_number, end_column, line_number, end_column), char_before.items, false);
        } else {
            self.moved_bytes = std.unicode.utf8ByteSequenceLength(content.items[end_column - 1]) catch 1;
            const range_after = Range.init(line_number, end_column, line_number, end_column + self.moved_bytes);
            const char_after = try model.getValueInRange(range_after, null);
            defer char_after.deinit();
            try builder.addEditOperation(range_after, null, false);
            try builder.addEditOperation(Range.init(line_number, start_column, line_number, start_column), char_after.items, false);
        }
    }

    pub fn computeCursorState(self: *const MoveCaretCommand, model: *TextModel, helper: ICursorStateComputerData) !Selection {
        _ = model;
        _ = helper;
        const delta: isize = if (self.is_moving_left) -@as(isize, @intCast(self.moved_bytes)) else @intCast(self.moved_bytes);
        return Selection.init(
            self.selection.selectionStartLineNumber,
            @intCast(@as(isize, @intCast(self.selection.selectionStartColumn)) + delta),
            self.selection.positionLineNumber,
            @intCast(@as(isize, @intCast(self.selection.positionColumn)) + delta),
        );
    }
};

test "moveCaretCommand: shifts one column" {
    try std.testing.expectEqual(@as(usize, 2), blk: {
        const cmd = MoveCaretCommand.init(Selection.init(1, 3, 1, 5), true);
        const state = try cmd.computeCursorState(undefined, undefined);
        break :blk state.startColumn;
    });
}
