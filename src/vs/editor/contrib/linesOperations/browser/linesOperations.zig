// Port of the portable command-producing actions from
// `src/vs/editor/contrib/linesOperations/browser/linesOperations.ts`.
//
// The line move, copy, sort and duplicate actions resolve the focused or active
// code editor. The edit implementations use the shared command runner.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;

const range_mod = @import("../../../common/core/range.zig");
const Range = range_mod.Range;
const Position = @import("../../../common/core/position.zig").Position;
const Selection = @import("../../../common/core/selection.zig").Selection;

const editor_common = @import("../../../common/editorCommon.zig");
const ICommand = editor_common.ICommand;

const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const String = @import("../../../../base/common/strings.zig").String;
const command_runner = @import("../../../common/commands/commandRunner.zig");

const CopyLinesCommand = @import("./copyLinesCommand.zig").CopyLinesCommand;
const MoveLinesCommand = @import("./moveLinesCommand.zig").MoveLinesCommand;
const SortLinesCommand = @import("./sortLinesCommand.zig").SortLinesCommand;
const ReplaceCommandThatSelectsText = @import("../../../common/commands/replaceCommand.zig").ReplaceCommandThatSelectsText;
const TrimTrailingWhitespaceCommand = @import("../../../common/commands/trimTrailingWhitespaceCommand.zig").TrimTrailingWhitespaceCommand;

const actions = @import("../../../../platform/actions/common/actions.zig");
const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const codes = @import("../../../../base/common/keyCodes.zig");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const EditorCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const writable = keys.Expr{ .Not = "editorReadonly" };
const text_focus = keys.Expr{ .Defined = "editorTextFocus" };

fn directional(comptime operation: fn (*Editor, bool) anyerror!void, comptime direction: bool) fn (*Editor) anyerror!void {
    return struct {
        fn run(editor: *Editor) !void {
            try operation(editor, direction);
        }
    }.run;
}

fn lineAction(comptime id: []const u8, comptime title: []const u8, comptime operation: fn (*Editor) anyerror!void, comptime menu_order: ?f64, comptime key: ?bindings.IKeybindings) actions.Action2 {
    return .{
        .command = .{ .id = id, .title = title, .category = "Editor", .precondition = &writable },
        .f1 = true,
        .menus = if (menu_order) |order| &.{.{ .id = actions.menu_ids.MenubarSelectionMenu, .group = "2_line", .order = order }} else &.{},
        .keybindings = if (key) |value| &.{.{ .id = id, .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = value }} else &.{},
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: Accessor) !void {
                try EditorCommand.runEditorCommand(accessor, true, operation);
            }
        }.run,
    };
}

fn copyBinding(comptime arrow: codes.KeyCode) bindings.IKeybindings {
    const chord = codes.KeyMod.Alt | codes.KeyMod.Shift | @backingInt(arrow);
    return .{ .primary = chord, .linux = .{ .primary = codes.KeyMod.CtrlCmd | chord } };
}

pub const editor_actions = [_]actions.Action2{
    lineAction("editor.action.moveLinesUpAction", "Move Line Up", directional(Editor.moveLines, false), 3, .{ .primary = codes.KeyMod.Alt | @backingInt(codes.KeyCode.UpArrow) }),
    lineAction("editor.action.moveLinesDownAction", "Move Line Down", directional(Editor.moveLines, true), 4, .{ .primary = codes.KeyMod.Alt | @backingInt(codes.KeyCode.DownArrow) }),
    lineAction("editor.action.copyLinesUpAction", "Copy Line Up", directional(Editor.copyLines, false), 1, copyBinding(.UpArrow)),
    lineAction("editor.action.copyLinesDownAction", "Copy Line Down", directional(Editor.copyLines, true), 2, copyBinding(.DownArrow)),
    lineAction("editor.action.duplicateSelection", "Duplicate Selection", Editor.duplicateSelection, 5, null),
    lineAction("editor.action.sortLinesAscending", "Sort Lines Ascending", directional(Editor.sortLines, false), null, null),
    lineAction("editor.action.sortLinesDescending", "Sort Lines Descending", directional(Editor.sortLines, true), null, null),
    lineAction("editor.action.insertLineBefore", "Insert Line Above", Editor.insertLineBefore, null, .{ .primary = codes.KeyMod.CtrlCmd | codes.KeyMod.Shift | @backingInt(codes.KeyCode.Enter) }),
    lineAction("editor.action.insertLineAfter", "Insert Line Below", Editor.insertLineAfter, null, .{ .primary = codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.Enter) }),
    lineAction("editor.action.deleteLines", "Delete Line", deleteLines, null, .{ .primary = codes.KeyMod.CtrlCmd | codes.KeyMod.Shift | @backingInt(codes.KeyCode.KeyK) }),
};

fn runConcrete(
    comptime T: type,
    allocator: Allocator,
    model: *TextModel,
    selections: []const Selection,
    commands: []T,
) !?[]Selection {
    const interfaces = try allocator.alloc(?ICommand, commands.len);
    defer allocator.free(interfaces);
    for (commands, 0..) |*command, i| {
        interfaces[i] = command.interface();
    }
    return command_runner.executeCommands(allocator, model, interfaces, selections);
}

const CopyCandidate = struct {
    selection: Selection,
    index: usize,
    ignore: bool = false,
};

fn copyCandidateLessThan(_: void, a: CopyCandidate, b: CopyCandidate) bool {
    const a_range = Range.init(
        a.selection.startLineNumber,
        a.selection.startColumn,
        a.selection.endLineNumber,
        a.selection.endColumn,
    );
    const b_range = Range.init(
        b.selection.startLineNumber,
        b.selection.startColumn,
        b.selection.endLineNumber,
        b.selection.endColumn,
    );
    return range_mod.compareRangesUsingStarts(&a_range, &b_range) < 0;
}

/// Copy Line Up/Down. `down` selects the direction.
pub fn copyLines(
    allocator: Allocator,
    model: *TextModel,
    selections: []const Selection,
    down: bool,
) !?[]Selection {
    if (selections.len == 0) return null;

    const candidates = try allocator.alloc(CopyCandidate, selections.len);
    defer allocator.free(candidates);
    for (selections, 0..) |selection, index| {
        candidates[index] = .{ .selection = selection, .index = index };
    }
    std.mem.sort(CopyCandidate, candidates, {}, copyCandidateLessThan);

    var previous_index: usize = 0;
    var i: usize = 1;
    while (i < candidates.len) : (i += 1) {
        const previous = &candidates[previous_index];
        const current = &candidates[i];
        if (previous.selection.endLineNumber == current.selection.startLineNumber) {
            if (previous.index < current.index) {
                current.ignore = true;
            } else {
                previous.ignore = true;
                previous_index = i;
            }
        } else {
            previous_index = i;
        }
    }

    var commands = try allocator.alloc(CopyLinesCommand, selections.len);
    defer allocator.free(commands);
    for (selections, 0..) |selection, index| {
        var ignore = false;
        for (candidates) |candidate| {
            if (candidate.index == index) {
                ignore = candidate.ignore;
                break;
            }
        }
        commands[index] = CopyLinesCommand.init(allocator, selection, down, ignore);
    }

    return runConcrete(CopyLinesCommand, allocator, model, selections, commands);
}

/// Move Line Up/Down.
pub fn moveLines(
    allocator: Allocator,
    model: *TextModel,
    selections: []const Selection,
    down: bool,
) !?[]Selection {
    if (selections.len == 0) return null;

    const commands = try allocator.alloc(MoveLinesCommand, selections.len);
    defer allocator.free(commands);
    for (selections, 0..) |selection, index| {
        commands[index] = MoveLinesCommand.init(allocator, selection, down, .Advanced);
    }

    return runConcrete(MoveLinesCommand, allocator, model, selections, commands);
}

/// Sort Lines Ascending/Descending. A single-line selection applies to the
/// whole document, matching the upstream action.
pub fn sortLines(
    allocator: Allocator,
    model: *TextModel,
    selections: []const Selection,
    descending: bool,
) !?[]Selection {
    if (selections.len == 0) return null;

    var effective = try allocator.alloc(Selection, selections.len);
    defer allocator.free(effective);
    for (selections, 0..) |selection, index| {
        effective[index] = selection;
    }

    if (selections.len == 1 and selections[0].startLineNumber == selections[0].endLineNumber) {
        effective[0] = Selection.init(1, 1, model.getLineCount(), model.getLineMaxColumn(model.getLineCount()));
    }

    for (effective) |selection| {
        var probe = SortLinesCommand.init(allocator, selection, descending);
        if (!try probe.canRun(model)) return null;
    }

    const commands = try allocator.alloc(SortLinesCommand, effective.len);
    defer allocator.free(commands);
    for (effective, 0..) |selection, index| {
        commands[index] = SortLinesCommand.init(allocator, selection, descending);
    }

    return runConcrete(SortLinesCommand, allocator, model, effective, commands);
}

/// Duplicate the current selection. Empty selections duplicate the line; a
/// non-empty selection is inserted again at its end and selected.
pub fn duplicateSelection(
    allocator: Allocator,
    model: *TextModel,
    selections: []const Selection,
) !?[]Selection {
    if (selections.len == 0) return null;

    var copies = ArrayList(CopyLinesCommand).init(allocator);
    defer copies.deinit();
    try copies.ensureTotalCapacity(selections.len);
    var replacements = ArrayList(ReplaceCommandThatSelectsText).init(allocator);
    defer replacements.deinit();
    try replacements.ensureTotalCapacity(selections.len);
    var texts = ArrayList(String).init(allocator);
    defer {
        for (texts.items) |text| text.deinit();
        texts.deinit();
    }

    const interfaces = try allocator.alloc(?ICommand, selections.len);
    defer allocator.free(interfaces);

    for (selections, 0..) |selection, index| {
        if (selection.isEmpty()) {
            try copies.append(CopyLinesCommand.init(allocator, selection, true, false));
            interfaces[index] = copies.items[copies.items.len - 1].interface();
        } else {
            const value = try model.getValueInRange(Range.init(selection.startLineNumber, selection.startColumn, selection.endLineNumber, selection.endColumn), null);
            errdefer value.deinit();
            try texts.append(value);
            try replacements.append(ReplaceCommandThatSelectsText.init(
                Range.init(selection.endLineNumber, selection.endColumn, selection.endLineNumber, selection.endColumn),
                value.items,
            ));
            interfaces[index] = replacements.items[replacements.items.len - 1].interface();
        }
    }

    return command_runner.executeCommands(allocator, model, interfaces, selections);
}

/// Trim trailing whitespace on all lines except the lines the cursors sit on.
pub fn trimTrailingWhitespace(
    allocator: Allocator,
    model: *TextModel,
    selections: []const Selection,
) !?[]Selection {
    if (selections.len == 0) return null;

    const commands = try allocator.alloc(TrimTrailingWhitespaceCommand, selections.len);
    defer allocator.free(commands);

    const positions = try allocator.alloc(Position, selections.len);
    defer allocator.free(positions);
    for (selections, 0..) |selection, index| {
        positions[index] = selection.getPosition();
    }

    for (selections, 0..) |selection, index| {
        commands[index] = TrimTrailingWhitespaceCommand.init(allocator, selection, positions, false);
    }

    return runConcrete(TrimTrailingWhitespaceCommand, allocator, model, selections, commands);
}

pub const indent_actions = [_]actions.Action2{
    EditorCommand.action(.{ .id = "editor.action.indentLines", .title = "Indent Lines", .category = "Editor", .precondition = &EditorCommand.writable }, true, Editor.indentLines),
    EditorCommand.action(.{ .id = "editor.action.outdentLines", .title = "Outdent Lines", .category = "Editor", .precondition = &EditorCommand.writable }, true, Editor.outdentLines),
};

const DeleteLinesOperation = struct {
    startLineNumber: usize,
    endLineNumber: usize,
    positionColumn: usize,

    fn lessThan(_: void, a: DeleteLinesOperation, b: DeleteLinesOperation) bool {
        return a.startLineNumber < b.startLineNumber or (a.startLineNumber == b.startLineNumber and a.endLineNumber < b.endLineNumber);
    }
};

/// Port of DeleteLinesAction._getLinesToRemove and run. Merge the adjacent
/// selected line ranges before producing edits in original model coordinates.
fn deleteLines(editor: *Editor) !void {
    const allocator = editor.allocator;
    const model = editor.getModel() orelse return;
    if (model.getLineCount() == 1 and model.getLineMaxColumn(1) == 1) return;
    const selections = try editor.getSelections();
    defer allocator.free(selections);
    if (selections.len == 0) return;
    const operations = try allocator.alloc(DeleteLinesOperation, selections.len);
    defer allocator.free(operations);
    for (selections, operations) |s, *op| op.* = .{
        .startLineNumber = s.startLineNumber,
        .endLineNumber = if (s.startLineNumber < s.endLineNumber and s.endColumn == 1) s.endLineNumber - 1 else s.endLineNumber,
        .positionColumn = s.positionColumn,
    };
    std.mem.sort(DeleteLinesOperation, operations, {}, DeleteLinesOperation.lessThan);
    var count: usize = 1;
    for (operations[1..]) |op| {
        const previous = &operations[count - 1];
        if (previous.endLineNumber + 1 >= op.startLineNumber) {
            previous.endLineNumber = @max(previous.endLineNumber, op.endLineNumber);
        } else {
            operations[count] = op;
            count += 1;
        }
    }
    const edits = try allocator.alloc(@import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").TextEdit, count);
    defer allocator.free(edits);
    const cursors = try allocator.alloc(Position, count);
    defer allocator.free(cursors);
    var lines_deleted: usize = 0;
    for (operations[0..count], edits, cursors) |op, *edit, *cursor| {
        var start = op.startLineNumber;
        var end = op.endLineNumber;
        var start_column: usize = 1;
        var end_column = model.getLineMaxColumn(end);
        if (end < model.getLineCount()) {
            end += 1;
            end_column = 1;
        } else if (start > 1) {
            start -= 1;
            start_column = model.getLineMaxColumn(start);
        }
        edit.* = .{ .range = Range.init(start, start_column, end, end_column), .text = "" };
        cursor.* = Position.init(@max(1, start -| lines_deleted), op.positionColumn);
        lines_deleted += op.endLineNumber - op.startLineNumber + 1;
    }
    editor.pushUndoStop();
    try editor.applyTextEdits(edits, cursors);
    editor.pushUndoStop();
}
