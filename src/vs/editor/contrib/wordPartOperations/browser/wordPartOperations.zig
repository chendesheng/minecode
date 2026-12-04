// Port of the portable command logic from
// `src/vs/editor/contrib/wordPartOperations/browser/wordPartOperations.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;

const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;
const WordCharacterClassifier = @import("../../../common/core/wordCharacterClassifier.zig").WordCharacterClassifier;
const cursor_common = @import("../../../common/cursorCommon.zig");
const ICursorSimpleModel = cursor_common.ICursorSimpleModel;
const word_operations = @import("../../../common/cursor/cursorWordOperations.zig");
const WordPartOperations = word_operations.WordPartOperations;
const DeleteWordContext = word_operations.DeleteWordContext;
const word_operations_contrib = @import("../../wordOperations/browser/wordOperations.zig");
const WordMoveCommand = word_operations_contrib.WordMoveCommand;
const WordDirection = word_operations_contrib.WordDirection;
const WordNavigationType = word_operations.WordNavigationType;
const DeleteWordCommand = word_operations_contrib.DeleteWordCommand;

pub const WordPartLeftCommand = struct {
    in_selection_mode: bool,

    pub fn apply(self: WordPartLeftCommand, word_separators: *const WordCharacterClassifier, model: ICursorSimpleModel, selection: Selection, has_multicursor: bool) Selection {
        const from = Position.init(selection.positionLineNumber, selection.positionColumn);
        const to = WordPartOperations.moveWordPartLeft(word_separators, model, from, has_multicursor);
        if (self.in_selection_mode) {
            return Selection.init(selection.selectionStartLineNumber, selection.selectionStartColumn, to.lineNumber, to.column);
        }
        return Selection.init(to.lineNumber, to.column, to.lineNumber, to.column);
    }
};

pub const WordPartRightCommand = struct {
    in_selection_mode: bool,

    pub fn apply(self: WordPartRightCommand, word_separators: *const WordCharacterClassifier, model: ICursorSimpleModel, selection: Selection) Selection {
        const from = Position.init(selection.positionLineNumber, selection.positionColumn);
        const to = WordPartOperations.moveWordPartRight(word_separators, model, from);
        if (self.in_selection_mode) {
            return Selection.init(selection.selectionStartLineNumber, selection.selectionStartColumn, to.lineNumber, to.column);
        }
        return Selection.init(to.lineNumber, to.column, to.lineNumber, to.column);
    }
};

pub const cursor_word_part_left = WordPartLeftCommand{ .in_selection_mode = false };
pub const cursor_word_part_left_select = WordPartLeftCommand{ .in_selection_mode = true };
pub const cursor_word_part_right = WordPartRightCommand{ .in_selection_mode = false };
pub const cursor_word_part_right_select = WordPartRightCommand{ .in_selection_mode = true };

pub const DeleteWordPartLeft = struct {
    pub fn range(ctx: DeleteWordContext) Range {
        return WordPartOperations.deleteWordPartLeft(ctx);
    }
};

pub const DeleteWordPartRight = struct {
    pub fn range(ctx: DeleteWordContext) Range {
        return WordPartOperations.deleteWordPartRight(ctx);
    }
};

const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const EditorCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const actions = @import("../../../../platform/actions/common/actions.zig");
const codes = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const text_focus = keys.Expr{ .Defined = "textInputFocus" };

fn macBinding(comptime id: []const u8, comptime key: codes.KeyCode, comptime select: bool) []const bindings.IKeybindingRule {
    return &.{.{
        .id = id,
        .weight = @backingInt(bindings.KeybindingWeight.EditorContrib),
        .when = &text_focus,
        .bindings = .{ .mac = .{ .primary = codes.KeyMod.WinCtrl | codes.KeyMod.Alt | (if (select) codes.KeyMod.Shift else 0) | @backingInt(key) } },
    }};
}

fn moveAction(comptime id: []const u8, comptime title: []const u8, comptime left: bool, comptime select: bool) actions.Action2 {
    var action = EditorCommand.action(.{ .id = id, .title = title }, false, struct {
        fn run(editor: *Editor) !void {
            const selections = try editor.getSelections();
            defer editor.allocator.free(selections);
            for (selections) |*selection| {
                if (left) {
                    const command = WordPartLeftCommand{ .in_selection_mode = select };
                    selection.* = command.apply(&editor.word_separators, editor.model_adapter.interface(), selection.*, selections.len > 1);
                } else {
                    const command = WordPartRightCommand{ .in_selection_mode = select };
                    selection.* = command.apply(&editor.word_separators, editor.model_adapter.interface(), selection.*);
                }
            }
            editor.pushUndoStop();
            try editor.setSelections(selections);
        }
    }.run);
    action.f1 = false;
    action.keybindings = macBinding(id, if (left) .LeftArrow else .RightArrow, select);
    return action;
}

fn deleteAction(comptime id: []const u8, comptime title: []const u8, comptime operation: fn (DeleteWordContext) Range) actions.Action2 {
    const Delegate = struct {
        fn range(context: DeleteWordContext) ?Range {
            return operation(context);
        }
        fn run(editor: *Editor) !void {
            try word_operations_contrib.executeDelete(editor, range, true);
        }
    };
    var action = EditorCommand.action(.{ .id = id, .title = title, .precondition = &EditorCommand.writable }, true, Delegate.run);
    action.f1 = false;
    action.keybindings = macBinding(id, if (std.mem.eql(u8, id, "deleteWordPartLeft")) .Backspace else .Delete, false);
    return action;
}

pub const editor_actions = [_]actions.Action2{
    moveAction("cursorWordPartLeft", "Move Word Part Left", true, false),
    moveAction("cursorWordPartRight", "Move Word Part Right", false, false),
    moveAction("cursorWordPartLeftSelect", "Move Word Part Left Select", true, true),
    moveAction("cursorWordPartRightSelect", "Move Word Part Right Select", false, true),
    deleteAction("deleteWordPartLeft", "Delete Word Part Left", DeleteWordPartLeft.range),
    deleteAction("deleteWordPartRight", "Delete Word Part Right", DeleteWordPartRight.range),
};
