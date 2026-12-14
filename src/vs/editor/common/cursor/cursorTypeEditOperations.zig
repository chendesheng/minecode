// Port of `src/vs/editor/common/cursor/cursorTypeEditOperations.ts`. Typed
// ReplaceCommands carry cursor offsets in UTF-8 bytes. A follow-up captures
// the pending edit by value instead of closing over the typing operation.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Selection = @import("../core/selection.zig").Selection;
const Range = @import("../core/range.zig").Range;
const CursorColumns = @import("../core/cursorColumns.zig").CursorColumns;
const strings = @import("../../../base/common/strings.zig");
const eol_counter = @import("../core/misc/eolCounter.zig");
const cursorCommon = @import("../cursorCommon.zig");
const CursorConfiguration = cursorCommon.CursorConfiguration;
const EditOperationResult = cursorCommon.EditOperationResult;
const EditOperationType = cursorCommon.EditOperationType;
const ReplaceCommand = cursorCommon.ReplaceCommand;
const text_model = @import("../model/textModel.zig");
const TextModel = text_model.TextModel;
const enter_action = @import("../languages/enterAction.zig");
const auto_indent = @import("../languages/autoIndent.zig");
const auto_closing = @import("autoClosing.zig");
const IIndentConverter = auto_indent.IIndentConverter;
const language_configuration_registry = @import("../languages/languageConfigurationRegistry.zig");
const shift_command = @import("../commands/shiftCommand.zig");
const EditorAutoIndentStrategy = @import("../config/editorOptions.zig").EditorAutoIndentStrategy;

pub fn getTypingOperation(typedText: []const u8, previousTypingOperation: EditOperationType) EditOperationType {
    if (std.mem.eql(u8, typedText, " ")) {
        return if (previousTypingOperation == .TypingFirstSpace or previousTypingOperation == .TypingConsecutiveSpace)
            .TypingConsecutiveSpace
        else
            .TypingFirstSpace;
    }
    return .TypingOther;
}

pub fn shouldPushStackElementBetween(previousTypingOperation: EditOperationType, typingOperation: EditOperationType) bool {
    if (isTypingOperation(previousTypingOperation) and !isTypingOperation(typingOperation)) return true;
    if (previousTypingOperation == .TypingFirstSpace) return false;
    return normalizeOperationType(previousTypingOperation) != normalizeOperationType(typingOperation);
}

fn normalizeOperationType(operation: EditOperationType) EditOperationType {
    return if (operation == .TypingConsecutiveSpace or operation == .TypingFirstSpace) .TypingOther else operation;
}

fn isTypingOperation(operation: EditOperationType) bool {
    return operation == .TypingOther or operation == .TypingFirstSpace or operation == .TypingConsecutiveSpace;
}

pub const TypeWithoutInterceptorsOperation = struct {
    pub fn getEdits(allocator: Allocator, prevEditOperationType: EditOperationType, selections: []const Selection, str: []const u8) !EditOperationResult {
        const commands = try allocator.alloc(?ReplaceCommand, selections.len);
        errdefer allocator.free(commands);
        for (selections, 0..) |selection, i| {
            commands[i] = ReplaceCommand.init(rangeFromSelection(selection), str);
        }
        const op_type = getTypingOperation(str, prevEditOperationType);
        return .{
            .type = op_type,
            .commands = commands,
            .shouldPushStackElementBefore = shouldPushStackElementBetween(prevEditOperationType, op_type),
            .shouldPushStackElementAfter = false,
        };
    }
};

pub const SimpleCharacterTypeOperation = struct {
    pub fn getEdits(
        allocator: Allocator,
        config: *const CursorConfiguration,
        prevEditOperationType: EditOperationType,
        selections: []const Selection,
        ch: []const u8,
        isDoingComposition: bool,
    ) !EditOperationResult {
        _ = config;
        _ = isDoingComposition;
        // Overtype replacement is not wired yet; both paths use ReplaceCommand here.
        const commands = try allocator.alloc(?ReplaceCommand, selections.len);
        errdefer allocator.free(commands);
        for (selections, 0..) |selection, i| {
            commands[i] = ReplaceCommand.init(rangeFromSelection(selection), ch);
        }
        const op_type = getTypingOperation(ch, prevEditOperationType);
        return .{
            .type = op_type,
            .commands = commands,
            .shouldPushStackElementBefore = shouldPushStackElementBetween(prevEditOperationType, op_type),
            .shouldPushStackElementAfter = false,
        };
    }
};

pub const IndentConverter = struct {
    config: *const CursorConfiguration,

    fn shift(context: *anyopaque, allocator: Allocator, indentation: []const u8) anyerror![]u8 {
        const self: *IndentConverter = @ptrCast(@alignCast(context));
        return shift_command.shiftIndent(
            allocator,
            indentation,
            indentation.len + 1,
            self.config.tabSize,
            self.config.indentSize,
            self.config.insertSpaces,
        );
    }

    fn unshift(context: *anyopaque, allocator: Allocator, indentation: []const u8) anyerror![]u8 {
        const self: *IndentConverter = @ptrCast(@alignCast(context));
        return shift_command.unshiftIndent(
            allocator,
            indentation,
            indentation.len + 1,
            self.config.tabSize,
            self.config.indentSize,
            self.config.insertSpaces,
        );
    }

    pub fn interface(self: *IndentConverter) IIndentConverter {
        return .{
            .context = self,
            .shiftIndentFn = shift,
            .unshiftIndentFn = unshift,
        };
    }
};

fn leadingWhitespaceUpTo(line: []const u8, column: usize) []const u8 {
    const leading = strings.getLeadingWhitespace(line);
    return leading[0..@min(leading.len, column -| 1)];
}

fn lineCommand(allocator: Allocator, range: Range, eol: []const u8, indentation: []const u8) !ReplaceCommand {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    try text.appendSlice(allocator, eol);
    try text.appendSlice(allocator, indentation);
    return ReplaceCommand.initOwned(range, try text.toOwnedSlice(allocator));
}

fn normalizedLineCommand(
    allocator: Allocator,
    config: *const CursorConfiguration,
    range: Range,
    eol: []const u8,
    indentation: []const u8,
) !ReplaceCommand {
    const normalized = try config.normalizeIndentation(allocator, indentation);
    defer allocator.free(normalized);
    return lineCommand(allocator, range, eol, normalized);
}

fn combinedIndentation(allocator: Allocator, indentation: []const u8, append_text: []const u8) ![]u8 {
    var combined: std.ArrayList(u8) = .empty;
    errdefer combined.deinit(allocator);
    try combined.appendSlice(allocator, indentation);
    try combined.appendSlice(allocator, append_text);
    return combined.toOwnedSlice(allocator);
}

pub const AutoClosingOpenCharTypeOperation = struct {
    pub fn getEdits(
        allocator: Allocator,
        config: *const CursorConfiguration,
        model: *TextModel,
        selections: []const Selection,
        ch: []const u8,
        ch_is_already_typed: bool,
        is_doing_composition: bool,
    ) !?EditOperationResult {
        if (is_doing_composition) return null;
        const pair = try auto_closing.findAutoClosingPair(config, model, selections, ch, ch_is_already_typed) orelse return null;
        if (!ch_is_already_typed and pair.open.len > ch.len) {
            const commands = try allocator.alloc(?ReplaceCommand, selections.len);
            for (selections, commands) |selection, *command| {
                command.* = ReplaceCommand.init(rangeFromSelection(selection), ch);
            }
            return typeAndAutoCloseWithUndoStop(model, commands, ch, pair.close);
        }
        return try autoClosingEdits(allocator, selections, if (ch_is_already_typed) "" else ch, pair.close, true);
    }

    fn typeAndAutoCloseWithUndoStop(model: *TextModel, commands: []const ?ReplaceCommand, ch: []const u8, close: []const u8) EditOperationResult {
        return .{
            .type = .TypingOther,
            .commands = commands,
            .shouldPushStackElementBefore = true,
            .shouldPushStackElementAfter = true,
            .followUp = .{ .expected_version_id = model.getVersionId() + 1, .count = commands.len, .ch = ch, .close = close },
        };
    }

    pub const FollowUp = struct {
        expected_version_id: u32,
        count: usize,
        ch: []const u8,
        close: []const u8,

        // Content listeners can edit the model or move the cursors during
        // the first edit. Never close an opener at a stale position.
        pub fn getEdits(self: FollowUp, allocator: Allocator, model: *TextModel, selections: []const Selection) !?EditOperationResult {
            if (self.close.len == 0 or model.getVersionId() != self.expected_version_id or selections.len != self.count) return null;
            for (selections) |selection| {
                const pos = selection.getPosition();
                if (!selection.isEmpty() or pos.column <= self.ch.len) return null;
                const typed = try model.getValueInRange(Range.init(pos.lineNumber, pos.column - self.ch.len, pos.lineNumber, pos.column), null);
                defer typed.deinit();
                if (!std.mem.eql(u8, typed.items, self.ch)) return null;
            }
            return try autoClosingEdits(allocator, selections, "", self.close, false);
        }
    };

    // TypeWithAutoClosingCommand is a ReplaceCommandWithOffsetCursorState.
    // Only the character just typed is inserted alongside the close.
    fn autoClosingEdits(allocator: Allocator, selections: []const Selection, ch: []const u8, close: []const u8, push_before: bool) !EditOperationResult {
        const commands = try allocator.alloc(?ReplaceCommand, selections.len);
        @memset(commands, null);
        var result = EditOperationResult{
            .type = .TypingOther,
            .commands = commands,
            .shouldPushStackElementBefore = push_before,
            .shouldPushStackElementAfter = false,
        };
        errdefer result.deinit(allocator);
        for (selections, commands) |selection, *command| {
            const range = rangeFromSelection(selection);
            command.* = if (ch.len == 0)
                ReplaceCommand.init(range, close)
            else
                ReplaceCommand.initOwned(range, try std.mem.concat(allocator, u8, &.{ ch, close }));
            command.*.?.cursor_column_offset = -@as(isize, @intCast(close.len));
        }
        return result;
    }
};

pub const AutoIndentOperation = struct {
    pub fn getEdits(
        allocator: Allocator,
        config: *const CursorConfiguration,
        model: *TextModel,
        selections: []const Selection,
        ch: []const u8,
        is_doing_composition: bool,
    ) !?EditOperationResult {
        if (is_doing_composition or !isAutoIndentType(config, model, selections)) return null;

        const indents = try allocator.alloc(?[]u8, selections.len);
        defer {
            for (indents) |*indentation| {
                if (indentation.*) |value| allocator.free(value);
            }
            allocator.free(indents);
        }
        @memset(indents, null);
        for (selections, 0..) |selection, i| {
            indents[i] = try findActualIndentationForSelection(allocator, config, model, selection, ch) orelse return null;
        }

        const pair = try auto_closing.findAutoClosingPair(config, model, selections, ch, false);
        const separate_close = if (pair) |p| p.open.len > ch.len else false;
        const close = if (pair != null and !separate_close) pair.?.close else "";
        const commands = try allocator.alloc(?ReplaceCommand, selections.len);
        errdefer allocator.free(commands);
        var initialized: usize = 0;
        errdefer {
            for (commands[0..initialized]) |*command| {
                if (command.*) |*value| value.deinit(allocator);
            }
        }
        for (selections, 0..) |selection, i| {
            commands[i] = try editFromIndentationAndSelection(
                allocator,
                config,
                model,
                indents[i].?,
                selection,
                ch,
                close,
            );
            initialized += 1;
        }

        if (separate_close) return AutoClosingOpenCharTypeOperation.typeAndAutoCloseWithUndoStop(model, commands, ch, pair.?.close);
        return .{
            .type = .TypingOther,
            .commands = commands,
            .shouldPushStackElementBefore = true,
            .shouldPushStackElementAfter = false,
        };
    }

    fn isAutoIndentType(config: *const CursorConfiguration, model: *TextModel, selections: []const Selection) bool {
        if (@backingInt(config.autoIndent) < @backingInt(EditorAutoIndentStrategy.Full)) return false;
        for (selections) |selection| {
            const position = selection.getEndPosition();
            if (!model.tokenization().isCheapToTokenize(position.lineNumber)) return false;
        }
        return true;
    }

    fn findActualIndentationForSelection(
        allocator: Allocator,
        config: *const CursorConfiguration,
        model: *TextModel,
        selection: Selection,
        ch: []const u8,
    ) !?[]u8 {
        const service = config.languageConfigurationService orelse return null;
        var converter = IndentConverter{ .config = config };
        const actual = try auto_indent.getIndentActionForType(
            allocator,
            config,
            model.interface(),
            rangeFromSelection(selection),
            ch,
            converter.interface(),
            service,
        ) orelse return null;
        errdefer allocator.free(actual);

        const current = try language_configuration_registry.getIndentationAtPosition(
            allocator,
            model.interface(),
            selection.startLineNumber,
            selection.startColumn,
        );
        defer allocator.free(current);
        const normalized = try config.normalizeIndentation(allocator, current);
        defer allocator.free(normalized);

        if (std.mem.eql(u8, actual, normalized)) {
            allocator.free(actual);
            return null;
        }
        return actual;
    }

    fn editFromIndentationAndSelection(
        allocator: Allocator,
        config: *const CursorConfiguration,
        model: *TextModel,
        indentation: []const u8,
        selection: Selection,
        ch: []const u8,
        close: []const u8,
    ) !ReplaceCommand {
        const start_line_number = selection.startLineNumber;
        const first_non_whitespace_column = model.getLineFirstNonWhitespaceColumn(start_line_number) catch 0;

        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(allocator);

        const normalized = try config.normalizeIndentation(allocator, indentation);
        defer allocator.free(normalized);
        try text.appendSlice(allocator, normalized);

        if (first_non_whitespace_column != 0) {
            const line = try model.getLineContent(start_line_number);
            defer line.deinit();
            const start = @min(first_non_whitespace_column - 1, line.items.len);
            const end = @min(selection.startColumn - 1, line.items.len);
            if (end > start) try text.appendSlice(allocator, line.items[start..end]);
        }

        try text.appendSlice(allocator, ch);
        try text.appendSlice(allocator, close);

        var command = ReplaceCommand.initOwned(
            Range.init(start_line_number, 1, selection.endLineNumber, selection.endColumn),
            try text.toOwnedSlice(allocator),
        );
        command.cursor_column_offset = -@as(isize, @intCast(close.len));
        return command;
    }
};

/// Port of `EnterOperation` from
/// `src/vs/editor/common/cursor/cursorTypeEditOperations.ts`.
///
/// The TUI applies the returned replace commands directly; cursor offsets are
/// the terminal equivalent of `ReplaceCommandWithOffsetCursorState`.
pub const EnterOperation = struct {
    pub fn getEdits(
        allocator: Allocator,
        config: *const CursorConfiguration,
        model: *TextModel,
        selections: []const Selection,
        ch: []const u8,
        is_doing_composition: bool,
    ) !?EditOperationResult {
        if (is_doing_composition or !std.mem.eql(u8, ch, "\n")) return null;

        const commands = try allocator.alloc(?ReplaceCommand, selections.len);
        errdefer allocator.free(commands);
        var initialized: usize = 0;
        errdefer {
            for (commands[0..initialized]) |*command| {
                if (command.*) |*value| value.deinit(allocator);
            }
        }
        for (selections, 0..) |selection, i| {
            commands[i] = try enter(allocator, config, model, false, rangeFromSelection(selection));
            initialized += 1;
        }

        return .{
            .type = .TypingOther,
            .commands = commands,
            .shouldPushStackElementBefore = true,
            .shouldPushStackElementAfter = false,
        };
    }

    /// Upstream lineInsertBefore/lineInsertAfter: operate on the active end
    /// of each selection, using the preceding line's Enter rules for Above.
    pub fn lineInsert(allocator: Allocator, config: *const CursorConfiguration, model: *TextModel, selections: []const Selection, before: bool) !EditOperationResult {
        const commands = try allocator.alloc(?ReplaceCommand, selections.len);
        errdefer allocator.free(commands);
        var initialized: usize = 0;
        errdefer for (commands[0..initialized]) |*command| {
            if (command.*) |*value| value.deinit(allocator);
        };
        for (selections, 0..) |selection, index| {
            const line = selection.positionLineNumber;
            if (before and line == 1) {
                var command = ReplaceCommand.init(Range.init(1, 1, 1, 1), eol_counter.eolToString(model.getEOL()));
                command.cursor_line_offset = -1;
                commands[index] = command;
            } else {
                const target = if (before) line - 1 else line;
                const column = model.getLineMaxColumn(target);
                commands[index] = try enter(allocator, config, model, false, Range.init(target, column, target, column));
            }
            initialized += 1;
        }
        return .{ .type = .TypingOther, .commands = commands, .shouldPushStackElementBefore = true, .shouldPushStackElementAfter = false };
    }

    fn enter(
        allocator: Allocator,
        config: *const CursorConfiguration,
        model: *TextModel,
        keep_position: bool,
        range: Range,
    ) !ReplaceCommand {
        const eol = eol_counter.eolToString(model.getEOL());
        if (config.autoIndent == .None) return lineCommand(allocator, range, eol, "");

        const service = config.languageConfigurationService orelse {
            const line = try model.getLineContent(range.startLineNumber);
            defer line.deinit();
            return normalizedLineCommand(allocator, config, range, eol, leadingWhitespaceUpTo(line.items, range.startColumn));
        };

        if (!model.tokenization().isCheapToTokenize(range.startLineNumber) or config.autoIndent == .Keep) {
            const line = try model.getLineContent(range.startLineNumber);
            defer line.deinit();
            return normalizedLineCommand(allocator, config, range, eol, leadingWhitespaceUpTo(line.items, range.startColumn));
        }

        var action = try enter_action.getEnterAction(allocator, config.autoIndent, model.interface(), range, service);
        if (action) |*enter_action_value| {
            defer enter_action_value.deinit(allocator);
            switch (enter_action_value.indentAction) {
                .None, .Indent => {
                    const combined = try combinedIndentation(
                        allocator,
                        enter_action_value.indentation,
                        enter_action_value.appendText,
                    );
                    defer allocator.free(combined);
                    const normalized = try config.normalizeIndentation(allocator, combined);
                    defer allocator.free(normalized);
                    return lineCommand(allocator, range, eol, normalized);
                },
                .IndentOutdent => {
                    const normal_indent = try config.normalizeIndentation(allocator, enter_action_value.indentation);
                    defer allocator.free(normal_indent);
                    const combined = try combinedIndentation(
                        allocator,
                        enter_action_value.indentation,
                        enter_action_value.appendText,
                    );
                    defer allocator.free(combined);
                    const increased_indent = try config.normalizeIndentation(allocator, combined);
                    defer allocator.free(increased_indent);

                    var text: std.ArrayList(u8) = .empty;
                    errdefer text.deinit(allocator);
                    try text.appendSlice(allocator, eol);
                    try text.appendSlice(allocator, increased_indent);
                    try text.appendSlice(allocator, eol);
                    try text.appendSlice(allocator, normal_indent);

                    var command = ReplaceCommand.initOwned(range, try text.toOwnedSlice(allocator));
                    if (!keep_position) {
                        command.cursor_line_offset = -1;
                        command.cursor_column_offset =
                            @as(isize, @intCast(increased_indent.len)) - @as(isize, @intCast(normal_indent.len));
                    }
                    return command;
                },
                .Outdent => {
                    const actual_indentation = try shift_command.unshiftIndent(
                        allocator,
                        enter_action_value.indentation,
                        enter_action_value.indentation.len + 1,
                        config.tabSize,
                        config.indentSize,
                        config.insertSpaces,
                    );
                    defer allocator.free(actual_indentation);
                    const combined = try combinedIndentation(
                        allocator,
                        actual_indentation,
                        enter_action_value.appendText,
                    );
                    defer allocator.free(combined);
                    const normalized = try config.normalizeIndentation(allocator, combined);
                    defer allocator.free(normalized);
                    return lineCommand(allocator, range, eol, normalized);
                },
            }
        }

        const line = try model.getLineContent(range.startLineNumber);
        defer line.deinit();
        const indentation = leadingWhitespaceUpTo(line.items, range.startColumn);

        if (@backingInt(config.autoIndent) >= @backingInt(EditorAutoIndentStrategy.Full)) {
            var converter = IndentConverter{ .config = config };
            var indent_result = try auto_indent.getIndentForEnter(
                allocator,
                config.autoIndent,
                model.interface(),
                range,
                converter.interface(),
                service,
            );
            if (indent_result) |*result| {
                defer result.deinit(allocator);

                var adjusted_range = range;
                var first_non_whitespace: ?usize = null;
                if (!keep_position) {
                    const end_line = try model.getLineContent(range.endLineNumber);
                    defer end_line.deinit();
                    first_non_whitespace = strings.firstNonWhitespaceIndex(end_line.items);
                    const end_column = if (first_non_whitespace) |index|
                        @max(range.endColumn, index + 1)
                    else
                        model.getLineMaxColumn(range.endLineNumber);
                    var range_copy = range;
                    adjusted_range = range_copy.setEndPosition(range.endLineNumber, end_column);
                }

                const normalized = try config.normalizeIndentation(allocator, result.afterEnter);
                defer allocator.free(normalized);
                var command = try lineCommand(allocator, adjusted_range, eol, normalized);

                if (!keep_position) {
                    if (first_non_whitespace) |index| {
                        if (range.endColumn <= index + 1) {
                            const end_line = try model.getLineContent(range.endLineNumber);
                            defer end_line.deinit();
                            var old_end_view_column = CursorColumns.visibleColumnFromColumn(
                                end_line.items,
                                range.endColumn,
                                config.tabSize,
                            );
                            if (!config.insertSpaces) {
                                old_end_view_column = (old_end_view_column + config.indentSize - 1) / config.indentSize;
                            }
                            command.cursor_column_offset = @min(
                                @as(isize, @intCast(old_end_view_column + 1)) -
                                    @as(isize, @intCast(normalized.len)) - 1,
                                0,
                            );
                        }
                    }
                }
                return command;
            }
        }

        return normalizedLineCommand(allocator, config, range, eol, indentation);
    }
};

fn rangeFromSelection(selection: Selection) Range {
    return Range.init(
        selection.startLineNumber,
        selection.startColumn,
        selection.endLineNumber,
        selection.endColumn,
    );
}

test "cursor type edit: typing operation grouping" {
    try std.testing.expectEqual(EditOperationType.TypingFirstSpace, getTypingOperation(" ", .Other));
    try std.testing.expectEqual(EditOperationType.TypingConsecutiveSpace, getTypingOperation(" ", .TypingFirstSpace));
    try std.testing.expectEqual(EditOperationType.TypingOther, getTypingOperation("a", .Other));
    try std.testing.expect(!shouldPushStackElementBetween(.TypingFirstSpace, .TypingConsecutiveSpace));
    try std.testing.expect(shouldPushStackElementBetween(.TypingConsecutiveSpace, .DeletingLeft));
}

test "cursor type edit: type without interceptors" {
    const allocator = std.testing.allocator;
    const selections = [_]Selection{Selection.init(1, 1, 1, 1)};
    var result = try TypeWithoutInterceptorsOperation.getEdits(allocator, .TypingOther, &selections, "x");
    defer result.deinit(allocator);
    try std.testing.expectEqual(EditOperationType.TypingOther, result.type);
    try std.testing.expectEqual(@as(usize, 1), result.commands.len);
    try std.testing.expectEqualStrings("x", result.commands[0].?.text);
}
