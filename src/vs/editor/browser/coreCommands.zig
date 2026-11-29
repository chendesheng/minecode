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
