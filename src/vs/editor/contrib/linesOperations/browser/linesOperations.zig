// Port of the portable command-producing actions from
// `src/vs/editor/contrib/linesOperations/browser/linesOperations.ts`.
//
// The line move, copy, sort and duplicate actions resolve the focused or active
// code editor. The edit implementations use the shared command runner.
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;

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
const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const EditorCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const writable = keys.Expr{ .Not = "editorReadonly" };
const text_focus = keys.Expr{ .Defined = "editorTextFocus" };

fn directional(comptime operation: fn (ICodeEditor, bool) anyerror!void, comptime direction: bool) fn (ICodeEditor) anyerror!void {
    return struct {
        fn run(editor: ICodeEditor) !void {
            try operation(editor, direction);
        }
    }.run;
}

fn lineAction(comptime id: []const u8, comptime title: []const u8, comptime operation: fn (ICodeEditor) anyerror!void, comptime menu_order: ?f64, comptime key: ?bindings.IKeybindings) actions.Action2 {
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
    lineAction("editor.action.moveLinesUpAction", "Move Line Up", directional(moveLinesInEditor, false), 3, .{ .primary = codes.KeyMod.Alt | @backingInt(codes.KeyCode.UpArrow) }),
    lineAction("editor.action.moveLinesDownAction", "Move Line Down", directional(moveLinesInEditor, true), 4, .{ .primary = codes.KeyMod.Alt | @backingInt(codes.KeyCode.DownArrow) }),
    lineAction("editor.action.copyLinesUpAction", "Copy Line Up", directional(copyLinesInEditor, false), 1, copyBinding(.UpArrow)),
    lineAction("editor.action.copyLinesDownAction", "Copy Line Down", directional(copyLinesInEditor, true), 2, copyBinding(.DownArrow)),
    lineAction("editor.action.duplicateSelection", "Duplicate Selection", duplicateSelectionInEditor, 5, null),
    lineAction("editor.action.sortLinesAscending", "Sort Lines Ascending", directional(sortLinesInEditor, false), null, null),
    lineAction("editor.action.sortLinesDescending", "Sort Lines Descending", directional(sortLinesInEditor, true), null, null),
    lineAction("editor.action.insertLineBefore", "Insert Line Above", ICodeEditor.insertLineBefore, null, .{ .primary = codes.KeyMod.CtrlCmd | codes.KeyMod.Shift | @backingInt(codes.KeyCode.Enter) }),
    lineAction("editor.action.insertLineAfter", "Insert Line Below", ICodeEditor.insertLineAfter, null, .{ .primary = codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.Enter) }),
    lineAction("editor.action.deleteLines", "Delete Line", deleteLines, null, .{ .primary = codes.KeyMod.CtrlCmd | codes.KeyMod.Shift | @backingInt(codes.KeyCode.KeyK) }),
    trimAction(),
    lineAction("editor.action.removeDuplicateLines", "Delete Duplicate Lines", directional(reorderLines, false), null, null),
    lineAction("editor.action.reverseLines", "Reverse lines", directional(reorderLines, true), null, null),
    lineAction("deleteAllLeft", "Delete All Left", directional(deleteToBoundary, false), null, .{ .mac = .{ .primary = codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.Backspace) } }),
    lineAction("deleteAllRight", "Delete All Right", directional(deleteToBoundary, true), null, .{ .mac = .{ .primary = codes.KeyMod.WinCtrl | @backingInt(codes.KeyCode.KeyK), .secondary = &.{codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.Delete)} } }),
    lineAction("editor.action.transpose", "Transpose Characters around the Cursor", transpose, null, null),
    lineAction("editor.action.joinLines", "Join Lines", joinLines, null, .{ .mac = .{ .primary = codes.KeyMod.WinCtrl | @backingInt(codes.KeyCode.KeyJ) } }),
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
    support_sort.stable(CopyCandidate, candidates, {}, copyCandidateLessThan);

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

    var copies: ArrayList(CopyLinesCommand) = .empty;
    defer copies.deinit(allocator);
    try copies.ensureTotalCapacity(allocator, selections.len);
    var replacements: ArrayList(ReplaceCommandThatSelectsText) = .empty;
    defer replacements.deinit(allocator);
    try replacements.ensureTotalCapacity(allocator, selections.len);
    var texts: ArrayList(String) = .empty;
    defer {
        for (texts.items) |text| text.deinit();
        texts.deinit(allocator);
    }

    const interfaces = try allocator.alloc(?ICommand, selections.len);
    defer allocator.free(interfaces);

    for (selections, 0..) |selection, index| {
        if (selection.isEmpty()) {
            try copies.append(allocator, CopyLinesCommand.init(allocator, selection, true, false));
            interfaces[index] = copies.items[copies.items.len - 1].interface();
        } else {
            const value = try model.getValueInRange(Range.init(selection.startLineNumber, selection.startColumn, selection.endLineNumber, selection.endColumn), null);
            errdefer value.deinit();
            try texts.append(allocator, value);
            try replacements.append(allocator, ReplaceCommandThatSelectsText.init(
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
    EditorCommand.action(.{ .id = "editor.action.indentLines", .title = "Indent Lines", .category = "Editor", .precondition = &EditorCommand.writable }, true, ICodeEditor.indentLines),
    EditorCommand.action(.{ .id = "editor.action.outdentLines", .title = "Outdent Lines", .category = "Editor", .precondition = &EditorCommand.writable }, true, ICodeEditor.outdentLines),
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
fn deleteLines(editor: ICodeEditor) !void {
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
    support_sort.stable(DeleteLinesOperation, operations, {}, DeleteLinesOperation.lessThan);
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

const TextEdit = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").TextEdit;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const CommandArgument = @import("../../../../platform/commands/common/commands.zig").CommandArgument;

fn trimAction() actions.Action2 {
    return .{
        .command = .{ .id = "editor.action.trimTrailingWhitespace", .title = "Trim Trailing Whitespace", .category = "Editor", .precondition = &writable },
        .f1 = true,
        .keybindings = &.{.{ .id = "editor.action.trimTrailingWhitespace", .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = codes.KeyChord(codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.KeyK), codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.KeyX)) } }},
        .context = @constCast(&{}),
        .run_fn = trimManual,
        .run_with_argument_fn = trimWithArgument,
    };
}

fn trimManual(_: *anyopaque, accessor: Accessor) !void {
    try trim(accessor, false);
}

fn trimWithArgument(_: *anyopaque, accessor: Accessor, argument: CommandArgument) !void {
    const args = argument.jsonArguments() orelse return error.InvalidCommandArgument;
    var auto_save = false;
    if (args.len > 0 and args[0] == .object) {
        if (args[0].object.get("reason")) |reason| {
            auto_save = reason == .string and std.mem.eql(u8, reason.string, "auto-save");
        }
    }
    try trim(accessor, auto_save);
}

fn trim(accessor: Accessor, auto_save: bool) !void {
    const service = try accessor.get(@import("../../../browser/services/codeEditorService.zig").code_editor_service_id);
    const editor = (service.getFocusedCodeEditor() orelse service.getActiveCodeEditor()) orelse return;
    const model = editor.getModel() orelse return;
    const cfg = try accessor.get(configuration.configuration_service_id);
    const value = cfg.getValueWithOverrides("files.trimTrailingWhitespaceInRegexAndStrings", .{ .resource = (editor.getDocument() orelse return).path, .override_identifier = model.getLanguageId() });
    const trim_strings = if (value) |v| v.* != .bool or v.bool else true;
    const selections = try editor.getSelections();
    defer editor.allocator.free(selections);
    if (selections.len == 0) return;
    const cursors = try editor.allocator.alloc(Position, if (auto_save) selections.len else 0);
    defer editor.allocator.free(cursors);
    for (cursors, selections[0..cursors.len]) |*cursor, selection| cursor.* = selection.getPosition();
    var command = TrimTrailingWhitespaceCommand.init(editor.allocator, selections[0], cursors, trim_strings);
    editor.pushUndoStop();
    try editor.executeCommand(command.interface());
    editor.pushUndoStop();
}

fn selectionRange(selection: Selection) Range {
    return Range.init(selection.startLineNumber, selection.startColumn, selection.endLineNumber, selection.endColumn);
}

fn selectionLessThan(_: void, a: Selection, b: Selection) bool {
    return range_mod.compareRangesUsingStarts(&selectionRange(a), &selectionRange(b)) < 0;
}

fn rangeLessThan(_: void, a: Range, b: Range) bool {
    return range_mod.compareRangesUsingStarts(&a, &b) < 0;
}

fn applySelections(editor: ICodeEditor, edits: []const TextEdit, selections: []const Selection) !void {
    editor.pushUndoStop();
    const applied = try editor.applyTextEditsWithPositions(edits);
    defer editor.allocator.free(applied);
    if (selections.len != 0) try editor.setSelections(selections);
    editor.pushUndoStop();
}

/// Reverse and duplicate removal operate on whole selected lines. With one
/// single-line selection the entire document is the input, as upstream.
fn reorderLines(editor: ICodeEditor, reverse: bool) !void {
    const model = editor.getModel() orelse return;
    const allocator = editor.allocator;
    const original = try editor.getSelections();
    defer allocator.free(original);
    if (original.len == 0 or (model.getLineCount() == 1 and model.getLineMaxColumn(1) == 1)) return;
    const whole = original.len == 1 and original[0].startLineNumber == original[0].endLineNumber;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var edits: std.ArrayList(TextEdit) = .empty;
    var result: std.ArrayList(Selection) = .empty;
    var deleted: usize = 0;
    const eol = @import("../../../common/core/misc/eolCounter.zig").eolToString(model.getEOL());
    for (original) |selection| {
        const sel = if (whole) Selection.init(1, 1, model.getLineCount(), model.getLineMaxColumn(model.getLineCount())) else selection;
        const start = sel.startLineNumber;
        var end = sel.endLineNumber;
        if (reverse and end > start and sel.endColumn == 1) end -= 1;
        if (reverse and end > start and end == model.getLineCount() and model.getLineMaxColumn(end) == 1) end -= 1;
        var lines: std.ArrayList([]const u8) = .empty;
        var unique: std.StringHashMapUnmanaged(void) = .empty;
        for (start..end + 1) |ln| {
            const line = try model.getLineContent(ln);
            defer line.deinit();
            const text = try a.dupe(u8, line.items);
            if (!reverse) {
                const entry = try unique.getOrPut(a, text);
                if (entry.found_existing) continue;
            }
            try lines.append(a, text);
        }
        if (reverse) std.mem.reverse([]const u8, lines.items);
        try edits.append(a, .{ .range = Range.init(start, 1, end, model.getLineMaxColumn(end)), .text = try std.mem.join(a, eol, lines.items) });
        if (reverse) {
            const anchor = selection.selectionStartLineNumber;
            const cursor = selection.positionLineNumber;
            try result.append(a, Selection.init(if (anchor <= end) end - anchor + start else anchor, selection.selectionStartColumn, if (cursor <= end) end - cursor + start else cursor, selection.positionColumn));
        } else if (!whole) {
            const adjusted = start -| deleted;
            try result.append(a, Selection.init(adjusted, 1, adjusted + lines.items.len - 1, lines.items[lines.items.len - 1].len + 1));
        }
        deleted += end - start + 1 - lines.items.len;
    }
    try applySelections(editor, edits.items, result.items);
}

fn deleteToBoundary(editor: ICodeEditor, right: bool) !void {
    const model = editor.getModel() orelse return;
    const allocator = editor.allocator;
    const selections = try editor.getSelections();
    defer allocator.free(selections);
    if (selections.len == 0) return;
    const primary = selectionRange(selections[0]);
    const ranges = try allocator.alloc(Range, selections.len);
    defer allocator.free(ranges);
    for (selections, ranges) |s, *r| {
        if (right) {
            r.* = selectionRange(s);
            if (s.isEmpty()) {
                const max = model.getLineMaxColumn(s.startLineNumber);
                r.* = if (s.startColumn == max and s.startLineNumber < model.getLineCount())
                    Range.init(s.startLineNumber, max, s.startLineNumber + 1, 1)
                else
                    Range.init(s.startLineNumber, s.startColumn, s.startLineNumber, max);
            }
        } else if (s.isEmpty() and s.startColumn == 1 and s.startLineNumber > 1) {
            r.* = Range.init(s.startLineNumber - 1, model.getLineMaxColumn(s.startLineNumber - 1), s.startLineNumber, 1);
        } else {
            r.* = Range.init(s.startLineNumber, 1, s.endLineNumber, s.endColumn);
        }
    }
    support_sort.unstable(Range, ranges, {}, rangeLessThan);
    var count: usize = 1;
    for (ranges[1..]) |r| {
        if (Range.intersectRanges(&ranges[count - 1], &r) != null) {
            ranges[count - 1] = Range.plusRange(&ranges[count - 1], &r);
        } else {
            ranges[count] = r;
            count += 1;
        }
    }
    const edits = try allocator.alloc(TextEdit, count);
    defer allocator.free(edits);
    const result = try allocator.alloc(Selection, count);
    defer allocator.free(result);
    var deleted: usize = 0;
    var primary_index: usize = 0;
    for (ranges[0..count], edits, result, 0..) |r, *edit, *sel, i| {
        const line = if (!right and r.endColumn == 1) @max(1, r.startLineNumber -| deleted) else r.startLineNumber;
        sel.* = Selection.init(line, r.startColumn, line, r.startColumn);
        edit.* = .{ .range = r, .text = "" };
        deleted += r.endLineNumber - r.startLineNumber;
        if (Range.intersectRanges(&r, &primary) != null) primary_index = i;
    }
    const first = result[primary_index];
    std.mem.copyBackwards(Selection, result[1 .. primary_index + 1], result[0..primary_index]);
    result[0] = first;
    try applySelections(editor, edits, result);
}

/// Join selections and adjacent empty cursors before producing the line edits.
fn joinLines(editor: ICodeEditor) !void {
    const model = editor.getModel() orelse return;
    const allocator = editor.allocator;
    const selections = try editor.getSelections();
    defer allocator.free(selections);
    if (selections.len == 0) return;
    var primary = selections[0];
    support_sort.stable(Selection, selections, {}, selectionLessThan);
    var count: usize = 1;
    for (selections[1..]) |s| {
        const previous = &selections[count - 1];
        if (previous.isEmpty() and previous.endLineNumber == s.startLineNumber) {
            if (primary.equalsSelection(previous)) primary = s;
            previous.* = s;
        } else if (s.startLineNumber <= previous.endLineNumber + @intFromBool(previous.isEmpty())) {
            previous.* = Selection.init(previous.startLineNumber, previous.startColumn, s.endLineNumber, s.endColumn);
        } else {
            selections[count] = s;
            count += 1;
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var edits: std.ArrayList(TextEdit) = .empty;
    var result: std.ArrayList(Selection) = .empty;
    var offset: usize = 0;
    var end_primary = primary;
    for (selections[0..count]) |sel| {
        const start = sel.startLineNumber;
        const end = if (sel.startLineNumber == sel.endLineNumber) @min(start + 1, model.getLineCount()) else sel.endLineNumber;
        const first = try model.getLineContent(start);
        defer first.deinit();
        var joined: std.ArrayList(u8) = .empty;
        try joined.appendSlice(a, first.items);
        var last_delta: usize = 0;
        for (start + 1..end + 1) |ln| {
            const line = try model.getLineContent(ln);
            defer line.deinit();
            const column = try model.getLineFirstNonWhitespaceColumn(ln);
            last_delta = 0;
            if (column == 0) continue;
            var space = joined.items.len > 0;
            if (space and (joined.items[joined.items.len - 1] == ' ' or joined.items[joined.items.len - 1] == '\t')) {
                space = false;
                const trimmed = std.mem.trimEnd(u8, joined.items, " \t\r\n");
                joined.shrinkRetainingCapacity(trimmed.len);
                try joined.append(a, ' ');
            }
            if (space) try joined.append(a, ' ');
            try joined.appendSlice(a, line.items[column - 1 ..]);
            last_delta = line.items.len - (column - 1) + @intFromBool(space);
        }
        const range = Range.init(start, 1, end, model.getLineMaxColumn(end));
        if (!range.isEmpty()) {
            try edits.append(a, .{ .range = range, .text = joined.items });
            const ln = start - offset;
            const selection = if (sel.isEmpty()) Selection.init(ln, joined.items.len - last_delta + 1, ln, joined.items.len - last_delta + 1) else if (sel.startLineNumber == sel.endLineNumber) Selection.init(ln, sel.startColumn, ln, sel.endColumn) else Selection.init(ln, sel.startColumn, ln, @max(1, joined.items.len + sel.endColumn -| model.getLineLength(sel.endLineNumber)));
            if (Range.intersectRanges(&range, &selectionRange(primary)) != null) end_primary = selection else try result.append(a, selection);
        }
        offset += end - start;
    }
    try result.insert(a, 0, end_primary);
    try applySelections(editor, edits.items, result.items);
}

/// Unlike Transpose Letters, this command swaps across the following EOL at
/// the end of a line. MoveOperations adapts the character boundaries to UTF-8.
fn transpose(editor: ICodeEditor) !void {
    const model = editor.getModel() orelse return;
    const allocator = editor.allocator;
    const selections = try editor.getSelections();
    defer allocator.free(selections);
    const ReplaceCommand = @import("../../../common/commands/replaceCommand.zig").ReplaceCommand;
    const MoveOperations = @import("../../../common/cursor/cursorMoveOperations.zig").MoveOperations;
    const commands = try allocator.alloc(ReplaceCommand, selections.len);
    defer allocator.free(commands);
    const interfaces = try allocator.alloc(?ICommand, selections.len);
    defer allocator.free(interfaces);
    @memset(interfaces, null);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const cursor_model = editor.cursorModel();
    for (selections, commands, interfaces) |sel, *command, *iface| {
        if (!sel.isEmpty()) continue;
        const middle = sel.getPosition();
        if (middle.lineNumber == model.getLineCount() and middle.column == model.getLineMaxColumn(middle.lineNumber)) continue;
        const begin = if (middle.column == 1) middle else MoveOperations.leftPosition(cursor_model, middle);
        const end = MoveOperations.rightPosition(cursor_model, middle.lineNumber, middle.column);
        const left = try model.getValueInRange(Range.fromPositions(begin, middle), null);
        defer left.deinit();
        const right = try model.getValueInRange(Range.fromPositions(middle, end), null);
        defer right.deinit();
        command.* = ReplaceCommand.init(Range.fromPositions(begin, end), try std.mem.concat(arena.allocator(), u8, &.{ right.items, left.items }), false);
        iface.* = command.interface();
    }
    try editor.executeEditorCommands(interfaces);
}

pub fn moveLinesInEditor(self: ICodeEditor, down: bool) !void {
    if (self.isReadOnly()) return error.ReadOnly;
    self.closeTypingGroup();
    const selections = try self.getSelections();
    defer self.allocator.free(selections);
    const after = try moveLines(self.allocator, self.getModel() orelse return, selections, down);
    try self.applyCommandResult(after);
}

pub fn copyLinesInEditor(self: ICodeEditor, down: bool) !void {
    if (self.isReadOnly()) return error.ReadOnly;
    self.closeTypingGroup();
    const selections = try self.getSelections();
    defer self.allocator.free(selections);
    const after = try copyLines(self.allocator, self.getModel() orelse return, selections, down);
    try self.applyCommandResult(after);
}

pub fn sortLinesInEditor(self: ICodeEditor, descending: bool) !void {
    if (self.isReadOnly()) return error.ReadOnly;
    self.closeTypingGroup();
    const selections = try self.getSelections();
    defer self.allocator.free(selections);
    const after = try sortLines(self.allocator, self.getModel() orelse return, selections, descending);
    try self.applyCommandResult(after);
}

pub fn duplicateSelectionInEditor(self: ICodeEditor) !void {
    if (self.isReadOnly()) return error.ReadOnly;
    self.closeTypingGroup();
    const selections = try self.getSelections();
    defer self.allocator.free(selections);
    const after = try duplicateSelection(self.allocator, self.getModel() orelse return, selections);
    try self.applyCommandResult(after);
}

const ShortcutAction = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor.ShortcutAction;
pub const shortcuts = [_]ShortcutAction{
    ShortcutAction.initWithKeybindings("editor.action.moveLinesUp", directional(moveLinesInEditor, false), &.{
        .{ .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = codes.KeyMod.Alt | @backingInt(codes.KeyCode.UpArrow) } },
    }),
    ShortcutAction.initWithKeybindings("editor.action.moveLinesDown", directional(moveLinesInEditor, true), &.{
        .{ .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = codes.KeyMod.Alt | @backingInt(codes.KeyCode.DownArrow) } },
    }),
    ShortcutAction.initWithKeybindings("editor.action.copyLinesUp", directional(copyLinesInEditor, false), &.{
        .{ .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = codes.KeyMod.Alt | codes.KeyMod.Shift | @backingInt(codes.KeyCode.UpArrow) } },
    }),
    ShortcutAction.initWithKeybindings("editor.action.copyLinesDown", directional(copyLinesInEditor, true), &.{
        .{ .weight = @backingInt(bindings.KeybindingWeight.EditorContrib), .when = &text_focus, .bindings = .{ .primary = codes.KeyMod.Alt | codes.KeyMod.Shift | @backingInt(codes.KeyCode.DownArrow) } },
    }),
};
