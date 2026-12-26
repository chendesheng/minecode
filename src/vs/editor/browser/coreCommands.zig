// Port of the pointer CoreNavigationCommands in
// `src/vs/editor/browser/coreCommands.ts`. Browser command invocation is
// adapted to an explicit typed navigation sink for ViewController.
const std = @import("std");
const Editor = @import("widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const view_controller = @import("view/viewController.zig");
const Position = @import("../common/core/position.zig").Position;
const Selection = @import("../common/core/selection.zig").Selection;
const Range = @import("../common/core/range.zig").Range;
const cursor_common = @import("../common/cursorCommon.zig");
const CursorState = cursor_common.CursorState;
const PartialCursorState = cursor_common.PartialCursorState;
const CursorMoveCommands = @import("../common/cursor/cursorMoveCommands.zig").CursorMoveCommands;
const ColumnSelection = @import("../common/cursor/cursorColumnSelection.zig").ColumnSelection;

pub const NavigationCommands = struct {
    editor: *Editor,
    reveal_type: view_controller.NavigationCommandRevealType,

    const Command = enum {
        move_to,
        move_to_select,
        create_cursor,
        create_line_cursor,
        last_cursor_move_to_select,
        word_select,
        word_select_drag,
        last_cursor_word_select,
        line_select,
        line_select_drag,
        last_cursor_line_select,
        last_cursor_line_select_drag,
        select_all,
    };

    pub fn interface(self: *NavigationCommands) view_controller.INavigationCommands {
        return .{
            .context = self,
            .set_selection = setSelection,
            .move_to = commandCallback(.move_to),
            .move_to_select = commandCallback(.move_to_select),
            .column_select = columnSelect,
            .create_cursor = createCursor,
            .last_cursor_move_to_select = commandCallback(.last_cursor_move_to_select),
            .word_select = commandCallback(.word_select),
            .word_select_drag = commandCallback(.word_select_drag),
            .last_cursor_word_select = commandCallback(.last_cursor_word_select),
            .line_select = commandCallback(.line_select),
            .line_select_drag = commandCallback(.line_select_drag),
            .last_cursor_line_select = commandCallback(.last_cursor_line_select),
            .last_cursor_line_select_drag = commandCallback(.last_cursor_line_select_drag),
            .select_all = selectAll,
        };
    }

    fn fromContext(context: *anyopaque) *NavigationCommands {
        return @ptrCast(@alignCast(context));
    }

    fn report(self: *NavigationCommands, err: anyerror) void {
        self.editor.setMessage("mouse command failed: {s}", .{@errorName(err)});
    }

    fn commandCallback(comptime command: Command) *const fn (*anyopaque, Position) void {
        return struct {
            fn invoke(context: *anyopaque, position: Position) void {
                const self = fromContext(context);
                self.run(command, position) catch |err| self.report(err);
            }
        }.invoke;
    }

    fn setSelection(context: *anyopaque, selection: Selection) void {
        const self = fromContext(context);
        self.editor.setMouseCursorStates(&.{CursorState.fromModelSelection(selection)}, false, false) catch |err| self.report(err);
    }

    fn selectAll(context: *anyopaque) void {
        const self = fromContext(context);
        self.run(.select_all, Position.init(1, 1)) catch |err| self.report(err);
    }

    fn createCursor(context: *anyopaque, position: Position, whole_line: bool) void {
        const self = fromContext(context);
        self.run(if (whole_line) .create_line_cursor else .create_cursor, position) catch |err| self.report(err);
    }

    fn contains(selection: Selection, position: Position) bool {
        const range = Range.init(selection.startLineNumber, selection.startColumn, selection.endLineNumber, selection.endColumn);
        return range.containsPosition(&position);
    }

    fn run(self: *NavigationCommands, command: Command, view_position: Position) !void {
        const editor = self.editor;
        const allocator = editor.allocator;
        const converter = editor.converter.interface();
        const model_position = converter.convertViewPositionToModelPosition(converter.context, view_position);
        const states = try editor.getCursorStates(allocator);
        defer allocator.free(states);
        if (states.len == 0) return;
        const primary = states[0];
        const last_index = @min(states.len - 1, editor.getLastAddedCursorIndex());
        const model = editor.model;
        const model_adapter = editor.model_adapter.interface();
        const view_model = editor.view_lines.interface();
        const classifier = &editor.word_separators;
        const reveal = self.reveal_type != .none;
        const last = switch (command) {
            .last_cursor_move_to_select, .last_cursor_word_select, .last_cursor_line_select, .last_cursor_line_select_drag => true,
            else => false,
        };
        const cursor = if (last) states[last_index] else primary;
        const new_state = switch (command) {
            .move_to, .move_to_select, .last_cursor_move_to_select, .create_cursor => CursorMoveCommands.moveTo(model, model_adapter, view_model, classifier, converter, cursor, command == .move_to_select or command == .last_cursor_move_to_select, model_position, view_position),
            .word_select, .word_select_drag, .last_cursor_word_select => CursorMoveCommands.word(model, model_adapter, classifier, cursor, command == .word_select_drag, model_position),
            .line_select, .line_select_drag, .last_cursor_line_select, .last_cursor_line_select_drag, .create_line_cursor => CursorMoveCommands.selectLine(model, view_model, converter, cursor, command == .line_select_drag or command == .last_cursor_line_select_drag, model_position, view_position),
            .select_all => CursorMoveCommands.selectAll(model_adapter),
        };
        if (command == .create_cursor or command == .create_line_cursor or last) {
            var output: std.ArrayList(PartialCursorState) = .empty;
            defer output.deinit(allocator);
            try output.ensureTotalCapacity(allocator, states.len + 1);
            if (last) {
                for (states, 0..) |state, index| output.appendAssumeCapacity(if (last_index == index) new_state else .{ .modelState = state.modelState, .viewState = state.viewState });
            } else {
                var removed = false;
                for (states) |state| {
                    if (!removed and states.len > 1 and
                        (if (new_state.modelState) |value| contains(state.modelState.selection, value.position) else true) and
                        (if (new_state.viewState) |value| contains(state.viewState.selection, value.position) else true))
                    {
                        removed = true;
                        continue;
                    }
                    output.appendAssumeCapacity(.{ .modelState = state.modelState, .viewState = state.viewState });
                }
                if (!removed) output.appendAssumeCapacity(new_state);
            }
            try editor.setMouseCursorStates(output.items, false, false);
            return;
        }
        const horizontal = command != .line_select and command != .line_select_drag;
        try editor.setMouseCursorStates(&.{new_state}, reveal and command != .select_all, horizontal);
    }

    fn columnSelect(context: *anyopaque, position: Position, mouse_column: usize, do_column_select: bool) void {
        const self = fromContext(context);
        self.runColumnSelect(position, mouse_column, do_column_select) catch |err| self.report(err);
    }

    fn runColumnSelect(self: *NavigationCommands, position: Position, mouse_column: usize, extend: bool) !void {
        const editor = self.editor;
        const allocator = editor.allocator;
        const states = try editor.getCursorStates(allocator);
        defer allocator.free(states);
        const view_model = editor.view_lines.interface();
        const column = mouse_column -| 1;
        const previous = editor.cursor_column_select_data orelse cursor_common.IColumnSelectData{
            .isReal = false,
            .fromViewLineNumber = states[0].viewState.selectionStart.startLineNumber,
            .fromViewVisualColumn = editor.cursor_config.visibleColumnFromColumn(view_model, states[0].viewState.selectionStart.getStartPosition()),
            .toViewLineNumber = position.lineNumber,
            .toViewVisualColumn = column,
        };
        var result = try ColumnSelection.columnSelect(
            allocator,
            &editor.cursor_config,
            view_model,
            if (extend) previous.fromViewLineNumber else position.lineNumber,
            if (extend) previous.fromViewVisualColumn else column,
            position.lineNumber,
            column,
        );
        defer result.deinit(allocator);
        const partial = try allocator.alloc(PartialCursorState, result.viewStates.len);
        defer allocator.free(partial);
        for (result.viewStates, 0..) |state, index| partial[index] = CursorState.fromViewState(state);
        try editor.setMouseCursorStates(partial, true, true);
        editor.cursor_column_select_data = .{
            .isReal = true,
            .fromViewLineNumber = result.fromLineNumber,
            .fromViewVisualColumn = result.fromVisualColumn,
            .toViewLineNumber = result.toLineNumber,
            .toViewVisualColumn = result.toVisualColumn,
        };
    }
};

// Non-pointer core commands use the same focused code-editor service as
// contributions. Core navigation commands have no Command Palette entry.
const EditorCommand = @import("editorExtensions.zig").EditorCommand;
const actions = @import("../../platform/actions/common/actions.zig");
const keys = @import("../../base/common/keyCodes.zig");
const bindings = @import("../../platform/keybinding/common/keybindingsRegistry.zig");
const contextkey = @import("../../platform/contextkey/common/contextkey.zig");
const text_input_focus = contextkey.Expr{ .Defined = "textInputFocus" };

const ICodeEditor = @import("editorBrowser.zig").ICodeEditor;
fn movement(comptime operation: fn (ICodeEditor, bool) anyerror!void, comptime select: bool) fn (ICodeEditor) anyerror!void {
    return struct {
        fn run(editor: ICodeEditor) !void {
            try operation(editor, select);
        }
    }.run;
}

fn scroll(comptime direction: Editor.ScrollDirection, comptime unit: Editor.ScrollUnit) fn (ICodeEditor) anyerror!void {
    return struct {
        fn run(editor: ICodeEditor) !void {
            _ = editor.scrollEditor(direction, unit, 1, false, false);
        }
    }.run;
}

fn coreAction(comptime id: []const u8, comptime title: []const u8, comptime operation: fn (ICodeEditor) anyerror!void, comptime key: ?bindings.IKeybindings) actions.Action2 {
    var action = EditorCommand.action(.{ .id = id, .title = title }, false, operation);
    action.f1 = false;
    action.keybindings = if (key) |value| &.{.{
        .id = id,
        .weight = @backingInt(bindings.KeybindingWeight.EditorCore),
        .when = &text_input_focus,
        .bindings = value,
    }} else &.{};
    return action;
}

fn deleteLeftAction(editor: ICodeEditor) !void {
    const concrete = Editor.fromInterface(editor) orelse return error.UnsupportedEditor;
    try concrete.deleteLeft();
}

fn deleteRightAction(editor: ICodeEditor) !void {
    const concrete = Editor.fromInterface(editor) orelse return error.UnsupportedEditor;
    try concrete.deleteRight();
}

fn typeAction(comptime id: []const u8) actions.Action2 {
    return .{
        .command = .{ .id = id, .title = "Type" },
        .f1 = false,
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, _: Accessor) !void {}
        }.run,
        .run_with_argument_fn = struct {
            fn run(_: *anyopaque, accessor: Accessor, argument: CommandArgument) !void {
                const text: []const u8 = if (argument.as(@import("../../platform/commands/common/commands.zig").TypeCommandArgs)) |typed|
                    typed.text
                else blk: {
                    const args = argument.jsonArguments() orelse return error.InvalidCommandArgument;
                    if (args.len == 0 or args[0] != .object) return;
                    const value = args[0].object.get("text") orelse return;
                    if (value != .string) return;
                    break :blk value.string;
                };
                const service = try accessor.get(@import("services/codeEditorService.zig").code_editor_service_id);
                const control = service.getFocusedCodeEditor() orelse service.getActiveCodeEditor() orelse return;
                const editor = Editor.fromInterface(control) orelse return;
                try editor.typeText(text);
            }
        }.run,
    };
}

const ColumnOperation = enum { left, right, up, down, page_up, page_down };

const column_selection_mode = contextkey.Expr{ .Defined = "config.editor.columnSelection" };
const column_selection_focus = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &text_input_focus, &column_selection_mode }) };

fn columnAction(comptime id: []const u8, comptime title: []const u8, comptime operation: ColumnOperation, comptime key: keys.KeyCode) actions.Action2 {
    var action = coreAction(id, title, struct {
        fn run(editor: ICodeEditor) !void {
            if (editor.getModel() == null) return;
            const old = editor.getCursorColumnSelectData();
            const model = editor.cursorViewModel();
            editor.pushUndoStop();
            var result = try switch (operation) {
                .left => ColumnSelection.columnSelectLeft(editor.allocator, editor.cursorConfiguration(), model, old),
                .right => ColumnSelection.columnSelectRight(editor.allocator, editor.cursorConfiguration(), model, old),
                .up, .page_up => ColumnSelection.columnSelectUp(editor.allocator, editor.cursorConfiguration(), model, old, operation == .page_up),
                .down, .page_down => ColumnSelection.columnSelectDown(editor.allocator, editor.cursorConfiguration(), model, old, operation == .page_down),
            };
            defer result.deinit(editor.allocator);
            try editor.applyColumnSelection(result);
        }
    }.run, .{ .primary = keys.KeyMod.CtrlCmd | keys.KeyMod.Shift | keys.KeyMod.Alt | @backingInt(key), .linux = .{ .primary = 0 } });
    const rules = struct {
        const values = [_]bindings.IKeybindingRule{
            .{ .id = id, .weight = @backingInt(bindings.KeybindingWeight.EditorCore), .when = &text_input_focus, .bindings = .{ .primary = keys.KeyMod.CtrlCmd | keys.KeyMod.Shift | keys.KeyMod.Alt | @backingInt(key), .linux = .{ .primary = 0 } } },
            .{ .id = id, .weight = @backingInt(bindings.KeybindingWeight.EditorCore) + 1, .when = &column_selection_focus, .bindings = .{ .primary = keys.KeyMod.Shift | @backingInt(key) } },
        };
    };
    action.keybindings = &rules.values;
    return action;
}

pub const editor_actions = [_]actions.Action2{
    columnAction("cursorColumnSelectLeft", "Column Select Left", .left, .LeftArrow),
    columnAction("cursorColumnSelectRight", "Column Select Right", .right, .RightArrow),
    columnAction("cursorColumnSelectUp", "Column Select Up", .up, .UpArrow),
    columnAction("cursorColumnSelectDown", "Column Select Down", .down, .DownArrow),
    columnAction("cursorColumnSelectPageUp", "Column Select Page Up", .page_up, .PageUp),
    columnAction("cursorColumnSelectPageDown", "Column Select Page Down", .page_down, .PageDown),
    EditorCommand.action(.{ .id = "undo", .title = "Undo" }, true, ICodeEditor.undo),
    EditorCommand.action(.{ .id = "redo", .title = "Redo" }, true, ICodeEditor.redo),
    EditorCommand.action(.{ .id = "editor.action.selectAll", .title = "Select All" }, false, ICodeEditor.selectAll),
    coreAction("deleteLeft", "Delete Left", deleteLeftAction, null),
    coreAction("deleteRight", "Delete Right", deleteRightAction, null),
    typeAction("default:type"),
    typeAction("type"),
    coreAction("cursorHome", "Go to Home", movement(ICodeEditor.moveLineStart, false), null),
    coreAction("cursorHomeSelect", "Select to Home", movement(ICodeEditor.moveLineStart, true), null),
    coreAction("cursorEnd", "Go to End", movement(ICodeEditor.moveLineEnd, false), null),
    coreAction("cursorEndSelect", "Select to End", movement(ICodeEditor.moveLineEnd, true), null),
    coreAction("cancelSelection", "Cancel Selection", ICodeEditor.cancelSelection, null),
    coreAction("removeSecondaryCursors", "Remove Secondary Cursors", ICodeEditor.removeSecondaryCursors, null),
    coreAction("scrollLineUp", "Scroll Line Up", scroll(.up, .wrapped_line), .{
        .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.UpArrow),
        .mac = .{ .primary = keys.KeyMod.WinCtrl | @backingInt(keys.KeyCode.PageUp) },
    }),
    coreAction("scrollLineDown", "Scroll Line Down", scroll(.down, .wrapped_line), .{
        .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.DownArrow),
        .mac = .{ .primary = keys.KeyMod.WinCtrl | @backingInt(keys.KeyCode.PageDown) },
    }),
    coreAction("scrollPageUp", "Scroll Page Up", scroll(.up, .page), .{
        .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.PageUp),
        .win = .{ .primary = keys.KeyMod.Alt | @backingInt(keys.KeyCode.PageUp) },
        .linux = .{ .primary = keys.KeyMod.Alt | @backingInt(keys.KeyCode.PageUp) },
    }),
    coreAction("scrollPageDown", "Scroll Page Down", scroll(.down, .page), .{
        .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.PageDown),
        .win = .{ .primary = keys.KeyMod.Alt | @backingInt(keys.KeyCode.PageDown) },
        .linux = .{ .primary = keys.KeyMod.Alt | @backingInt(keys.KeyCode.PageDown) },
    }),
    coreAction("scrollEditorTop", "Scroll Editor Top", scroll(.up, .editor), null),
    coreAction("scrollEditorBottom", "Scroll Editor Bottom", scroll(.down, .editor), null),
    argumentAction("editorScroll", "Scroll Editor", applyEditorScroll),
    argumentAction("revealLine", "Reveal Line", applyRevealLine),
    argumentAction("cursorMove", "Move Cursor", applyCursorMove),
};

pub fn commandObject(args: []const std.json.Value) ?std.json.ObjectMap {
    if (args.len == 0 or args[0] != .object) return null;
    return args[0].object;
}

pub fn objectString(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn objectBool(object: std.json.ObjectMap, name: []const u8) bool {
    const value = object.get(name) orelse return false;
    return value == .bool and value.bool;
}

pub fn objectUsize(object: std.json.ObjectMap, name: []const u8) ?usize {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .integer => |number| if (number >= 0) @intCast(number) else null,
        .float => |number| if (number >= 0 and number < @as(f64, @floatFromInt(std.math.maxInt(usize)))) @intFromFloat(@floor(number)) else null,
        else => null,
    };
}

pub fn applyEditorScroll(editor: ICodeEditor, args: []const std.json.Value) bool {
    const object = commandObject(args) orelse return false;
    const to = objectString(object, "to") orelse return false;
    const direction: Editor.ScrollDirection = if (std.mem.eql(u8, to, "up"))
        .up
    else if (std.mem.eql(u8, to, "down"))
        .down
    else
        return false;
    const by = objectString(object, "by") orelse "wrappedLine";
    const unit: Editor.ScrollUnit = if (std.mem.eql(u8, by, "line"))
        .line
    else if (std.mem.eql(u8, by, "page"))
        .page
    else if (std.mem.eql(u8, by, "halfPage"))
        .half_page
    else if (std.mem.eql(u8, by, "editor"))
        .editor
    else
        .wrapped_line;
    const value = objectUsize(object, "value") orelse 1;
    return editor.scrollEditor(
        direction,
        unit,
        value,
        objectBool(object, "revealCursor"),
        objectBool(object, "select"),
    );
}

pub fn applyRevealLine(editor: ICodeEditor, args: []const std.json.Value) bool {
    const object = commandObject(args) orelse return false;
    const line_value = object.get("lineNumber") orelse return false;
    const zero_based: i64 = switch (line_value) {
        .integer => |value| value,
        .float => |value| if (value >= @as(f64, @floatFromInt(std.math.minInt(i64))) and value < @as(f64, @floatFromInt(std.math.maxInt(i64)))) @intFromFloat(@floor(value)) else return false,
        .string => |value| std.fmt.parseInt(i64, std.mem.trim(u8, value, " \t"), 10) catch return false,
        else => return false,
    };
    const line = @min(@max(@as(usize, @intCast(@max(zero_based, 0))) + 1, 1), (editor.getModel() orelse return false).getLineCount());
    const at = objectString(object, "at") orelse "";
    const reveal_type: view_events.VerticalRevealType = if (std.mem.eql(u8, at, "top"))
        .Top
    else if (std.mem.eql(u8, at, "center"))
        .Center
    else if (std.mem.eql(u8, at, "bottom"))
        .Bottom
    else
        .Simple;
    return editor.revealLine(line, reveal_type);
}

pub fn applyCursorMove(editor: ICodeEditor, args: []const std.json.Value) !bool {
    const object = commandObject(args) orelse return false;
    const to = objectString(object, "to") orelse return false;
    const by = objectString(object, "by");
    const select = objectBool(object, "select");
    const value = objectUsize(object, "value");
    const no_history = objectBool(object, "noHistory");
    const parsed = CursorMoveCommands.parse(to, by, select, value, no_history) orelse return false;
    return editor.cursorMove(parsed);
}

const view_events = @import("../common/viewEvents.zig");
const Accessor = @import("../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const CommandArgument = @import("../../platform/commands/common/commands.zig").CommandArgument;

fn argumentAction(comptime id: []const u8, comptime title: []const u8, comptime operation: anytype) actions.Action2 {
    return .{
        .command = .{ .id = id, .title = title },
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, _: Accessor) !void {}
        }.run,
        .run_with_argument_fn = struct {
            fn run(_: *anyopaque, accessor: Accessor, argument: CommandArgument) !void {
                const args = argument.jsonArguments() orelse return error.InvalidCommandArgument;
                const service = try accessor.get(@import("services/codeEditorService.zig").code_editor_service_id);
                const editor = (service.getFocusedCodeEditor() orelse service.getActiveCodeEditor()) orelse return;
                if (@typeInfo(@typeInfo(@TypeOf(operation)).@"fn".return_type.?) == .error_union) {
                    _ = try operation(editor, args);
                } else {
                    _ = operation(editor, args);
                }
            }
        }.run,
    };
}
