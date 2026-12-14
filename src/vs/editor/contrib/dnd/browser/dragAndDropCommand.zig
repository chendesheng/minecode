// Port of src/vs/editor/contrib/dnd/browser/dragAndDropCommand.ts.
const common = @import("../../../common/editorCommon.zig");
const Selection = @import("../../../common/core/selection.zig").Selection;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;

pub const DragAndDropCommand = struct {
    selection: Selection,
    target_position: Position,
    copy: bool,
    target_selection: ?Selection = null,
    pub fn interface(self: *@This()) common.ICommand {
        return common.commandOf(@This()).of(self);
    }
    pub fn getEditOperations(self: *@This(), model: *TextModel, builder: common.IEditOperationBuilder) !void {
        const s = self.selection;
        const p = self.target_position;
        const range = Range.init(s.startLineNumber, s.startColumn, s.endLineNumber, s.endColumn);
        const text = try model.getValueInRange(range, null);
        defer text.deinit();
        if (!self.copy) try builder.addEditOperation(range, null, false);
        try builder.addEditOperation(Range.init(p.lineNumber, p.column, p.lineNumber, p.column), text.items, false);
        if (range.containsPosition(&p) and !(self.copy and (p.equals(s.getStartPosition()) or p.equals(s.getEndPosition())))) {
            self.target_selection = s;
            return;
        }
        var start = p;
        const lines = s.endLineNumber - s.startLineNumber;
        if (!self.copy and (p.lineNumber > s.endLineNumber or (p.lineNumber == s.endLineNumber and p.column >= s.endColumn))) {
            start.lineNumber -= lines;
            if (p.lineNumber == s.endLineNumber) start.column = p.column - s.endColumn + s.startColumn;
        }
        self.target_selection = Selection.init(start.lineNumber, start.column, start.lineNumber + lines, if (lines == 0) start.column + s.endColumn - s.startColumn else s.endColumn);
    }
    pub fn computeCursorState(self: *@This(), _: *TextModel, _: common.ICursorStateComputerData) !Selection {
        return self.target_selection.?;
    }
};
