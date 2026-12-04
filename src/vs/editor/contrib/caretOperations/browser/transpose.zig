// Port of src/vs/editor/contrib/caretOperations/browser/transpose.ts.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const EditorCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const ReplaceCommand = @import("../../../common/commands/replaceCommand.zig").ReplaceCommand;
const ICommand = @import("../../../common/editorCommon.zig").ICommand;
const MoveOperations = @import("../../../common/cursor/cursorMoveOperations.zig").MoveOperations;
const Range = @import("../../../common/core/range.zig").Range;
const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const codes = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const focus = keys.Expr{ .Defined = "textInputFocus" };

pub const action = blk: {
    var value = EditorCommand.action(.{ .id = "editor.action.transposeLetters", .title = "Transpose Letters", .precondition = &EditorCommand.writable }, true, run);
    value.keybindings = &.{.{
        .id = value.command.id,
        .weight = @backingInt(bindings.KeybindingWeight.EditorContrib),
        .when = &focus,
        .bindings = .{ .mac = .{ .primary = codes.KeyMod.WinCtrl | @backingInt(codes.KeyCode.KeyT) } },
    }};
    break :blk value;
};

fn run(editor: *Editor) !void {
    const model = editor.getModel() orelse return;
    const allocator = editor.allocator;
    const selections = try editor.getSelections();
    defer allocator.free(selections);
    const commands = try allocator.alloc(ReplaceCommand, selections.len);
    defer allocator.free(commands);
    const interfaces = try allocator.alloc(?ICommand, selections.len);
    defer allocator.free(interfaces);
    @memset(interfaces, null);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const cursor_model = editor.model_adapter.interface();
    for (selections, commands, interfaces) |sel, *command, *iface| {
        if (!sel.isEmpty()) continue;
        const line = sel.startLineNumber;
        const column = sel.startColumn;
        const last = model.getLineMaxColumn(line);
        if (line == 1 and (column == 1 or (column == last and last == 2))) continue;
        const end = if (column == last) sel.getPosition() else MoveOperations.rightPosition(cursor_model, line, column);
        const middle = MoveOperations.leftPosition(cursor_model, end);
        const begin = MoveOperations.leftPosition(cursor_model, middle);
        if (begin.equals(middle) or middle.equals(end)) continue;
        const left = try model.getValueInRange(Range.fromPositions(begin, middle), null);
        defer left.deinit();
        const right = try model.getValueInRange(Range.fromPositions(middle, end), null);
        defer right.deinit();
        command.* = ReplaceCommand.init(Range.fromPositions(begin, end), try std.mem.concat(arena.allocator(), u8, &.{ right.items, left.items }), false);
        iface.* = command.interface();
    }
    try editor.executeEditorCommands(interfaces);
}
