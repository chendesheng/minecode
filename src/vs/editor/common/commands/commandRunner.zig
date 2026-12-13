// Port of the command execution loop from
// `src/vs/editor/common/cursor/cursor.ts` (`_getEditOperations` /
// `_executeCommands`).
//
// The browser cursor controller cannot be ported directly. This module keeps
// the portable part: it runs a batch of `ICommand`s, maps tracked selections
// through the edits the commands produced, and asks each command for its
// resulting cursor state.
//
// Tracked selections are mapped through a `TextEdit` built from the command's
// forward edits. The model's decoration-backed tracked ranges are not used
// because its decoration id migration (string vs. u64) is still incomplete.
const std = @import("std");
const support_sort = @import("../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;

const String = @import("../../../base/common/strings.zig").String;
const Position = @import("../core/position.zig").Position;
const Range = @import("../core/range.zig").Range;
const selection_mod = @import("../core/selection.zig");
const Selection = selection_mod.Selection;
const SelectionDirection = selection_mod.SelectionDirection;
const TextLength = @import("../core/text/textLength.zig").TextLength;
const TextEdit = @import("../core/edits/textEdit.zig").TextEdit;
const TextReplacement = @import("../core/edits/textEdit.zig").TextReplacement;

const model_mod = @import("../model.zig");
const IdentifiedSingleEditOperation = model_mod.IdentifiedSingleEditOperation;
const SingleEditOperationIdentifier = model_mod.SingleEditOperationIdentifier;
const ValidEditOperation = model_mod.ValidEditOperation;

const editor_common = @import("../editorCommon.zig");
const ICommand = editor_common.ICommand;
const IEditOperationBuilder = editor_common.IEditOperationBuilder;
const ICursorStateComputerData = editor_common.ICursorStateComputerData;

const text_model = @import("../model/textModel.zig");
const TextModel = text_model.TextModel;
const CursorStateComputer = @import("../model/editStack.zig").CursorStateComputer;

const TrackedSelection = struct {
    original: Selection,
    direction: SelectionDirection,
    start_stick_before: bool,
    start_inside_end: bool,
    end_stick_before: bool,
    end_inside_end: bool,
};

const CommandRun = struct {
    command: ICommand,
    tracked: ArrayList(TrackedSelection),
    had_tracked_edit_operation: bool = false,
};

const BuilderState = struct {
    allocator: Allocator,
    model: *TextModel,
    major: i64,
    minor: i64 = 0,
    operations: *ArrayList(IdentifiedSingleEditOperation),
    tracked: *ArrayList(TrackedSelection),
    inserts_auto_whitespace: ?bool,
    had_tracked_edit_operation: bool = false,
    error_flag: ?anyerror = null,
};

fn addEditOperation(
    context: *anyopaque,
    range: Range,
    text: ?[]const u8,
    force_move_markers: bool,
) anyerror!void {
    const self: *BuilderState = @ptrCast(@alignCast(context));

    if (range.isEmpty() and (text == null or text.?.len == 0)) {
        // Commands sometimes want to add a no-op to force execution. The
        // model does not need one.
        return;
    }

    var owned_text: ?String = null;
    if (text) |value| {
        var buffer: std.ArrayList(u8) = .empty;
        errdefer buffer.deinit(self.allocator);
        try buffer.appendSlice(self.allocator, value);
        owned_text = String.initOwned(self.allocator, buffer);
    }
    errdefer {
        if (owned_text) |*value| value.deinit();
    }

    try self.operations.append(.{
        .range = range,
        .text = owned_text,
        .forceMoveMarkers = force_move_markers,
        .identifier = SingleEditOperationIdentifier{
            .major = self.major,
            .minor = self.minor,
        },
        .isAutoWhitespaceEdit = self.inserts_auto_whitespace,
        ._isTracked = false,
    });
    self.minor += 1;
}

fn addTrackedEditOperation(
    context: *anyopaque,
    range: Range,
    text: ?[]const u8,
    force_move_markers: bool,
) anyerror!void {
    const self: *BuilderState = @ptrCast(@alignCast(context));
    self.had_tracked_edit_operation = true;
    return addEditOperation(context, range, text, force_move_markers);
}

fn trackSelection(context: *anyopaque, selection: Selection) u64 {
    const self: *BuilderState = @ptrCast(@alignCast(context));

    const empty = selection.isEmpty();
    const at_line_end = empty and
        selection.startColumn == self.model.getLineMaxColumn(selection.startLineNumber);

    var start_stick_before = false;
    var start_inside_end = true;
    var end_stick_before = false;
    var end_inside_end = true;

    if (empty) {
        if (at_line_end) {
            start_stick_before = true;
            start_inside_end = false;
            end_stick_before = true;
            end_inside_end = false;
        }
    } else {
        start_inside_end = false;
        end_stick_before = true;
    }

    const index = self.tracked.items.len;
    self.tracked.append(.{
        .original = selection,
        .direction = selection.getDirection(),
        .start_stick_before = start_stick_before,
        .start_inside_end = start_inside_end,
        .end_stick_before = end_stick_before,
        .end_inside_end = end_inside_end,
    }) catch |err| {
        self.error_flag = err;
        return 0;
    };
    return @intCast(index);
}

const MappedEditIndex = struct {
    const State = struct {
        line_delta: isize = 0,
        current_line: usize = 0,
        column_delta_in_current_line: isize = 0,
    };

    replacements: []const TextReplacement,
    lengths: []const TextLength,
    states: []const State,

    fn init(allocator: Allocator, edit: *const TextEdit) !MappedEditIndex {
        const replacements = edit.replacements;
        const lengths = try allocator.alloc(TextLength, replacements.len);
        const states = try allocator.alloc(State, replacements.len + 1);
        var st = State{};
        states[0] = st;
        for (replacements, 0..) |replacement, i| {
            const start = replacement.range.getStartPosition();
            const end = replacement.range.getEndPosition();
            const len = TextLength.ofText(replacement.text);
            lengths[i] = len;

            if (@as(isize, @intCast(start.lineNumber)) + st.line_delta != @as(isize, @intCast(st.current_line))) {
                st.column_delta_in_current_line = 0;
            }
            st.line_delta += @as(isize, @intCast(len.lineCount)) - @as(isize, @intCast(replacement.range.endLineNumber - replacement.range.startLineNumber));
            if (len.lineCount == 0) {
                if (end.lineNumber != start.lineNumber) {
                    st.column_delta_in_current_line += @as(isize, @intCast(len.columnCount)) - @as(isize, @intCast(end.column - 1));
                } else {
                    st.column_delta_in_current_line += @as(isize, @intCast(len.columnCount)) - @as(isize, @intCast(end.column - start.column));
                }
            } else {
                st.column_delta_in_current_line = @intCast(len.columnCount);
            }
            st.current_line = @intCast(@as(isize, @intCast(end.lineNumber)) + st.line_delta);
            states[i + 1] = st;
        }
        return .{ .replacements = replacements, .lengths = lengths, .states = states };
    }

    fn applyState(st: State, position: Position) Position {
        const final_line_signed = @as(isize, @intCast(position.lineNumber)) + st.line_delta;
        return Position.init(
            @intCast(final_line_signed),
            @intCast(@as(isize, @intCast(position.column)) +
                if (final_line_signed == @as(isize, @intCast(st.current_line))) st.column_delta_in_current_line else 0),
        );
    }

    fn mapPosition(self: *const MappedEditIndex, position: Position, stick_before: bool, inside_end: bool) Position {
        // First replacement whose start is >= position (replacements are sorted ascending).
        var low: usize = 0;
        var high: usize = self.replacements.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.replacements[mid].range.getStartPosition().isBefore(position)) {
                low = mid + 1;
            } else {
                high = mid;
            }
        }
        const idx = low;

        if (!stick_before) {
            // A tracked marker that does not stick to the previous character moves
            // after text inserted exactly at its position.
            var scan = idx;
            while (scan < self.replacements.len) : (scan += 1) {
                const replacement = self.replacements[scan];
                const start_position = replacement.range.getStartPosition();
                if (!start_position.equals(position)) break;
                if (replacement.range.isEmpty()) {
                    const mapped_start = applyState(self.states[scan], position);
                    return self.lengths[scan].addToPosition(mapped_start);
                }
            }
        }

        if (idx > 0) {
            const prev = self.replacements[idx - 1];
            if (position.isBefore(prev.range.getEndPosition())) {
                const start_pos = applyState(self.states[idx - 1], prev.range.getStartPosition());
                const end_pos = self.lengths[idx - 1].addToPosition(start_pos);
                if (inside_end) {
                    // A marker that sticks to the previous character stays on the
                    // character before a replaced range's end.
                    if (end_pos.column > 1) return Position.init(end_pos.lineNumber, end_pos.column - 1);
                    return end_pos;
                }
                return start_pos;
            }
        }

        return applyState(self.states[idx], position);
    }
};

const Helper = struct {
    edit_index: ?*const MappedEditIndex,
    tracked: []const TrackedSelection,
    inverse: []const ValidEditOperation,

    fn getInverseEditOperations(context: *anyopaque) []const ValidEditOperation {
        const self: *Helper = @ptrCast(@alignCast(context));
        return self.inverse;
    }

    fn getTrackedSelection(context: *anyopaque, id: u64) Selection {
        const self: *Helper = @ptrCast(@alignCast(context));
        const index: usize = @intCast(id);
        if (index >= self.tracked.len) {
            return Selection.init(1, 1, 1, 1);
        }

        const tracked = self.tracked[index];
        const edit_index = self.edit_index orelse return tracked.original;
        const start = edit_index.mapPosition(
            tracked.original.getStartPosition(),
            tracked.start_stick_before,
            tracked.start_inside_end,
        );
        const end = edit_index.mapPosition(
            tracked.original.getEndPosition(),
            tracked.end_stick_before,
            tracked.end_inside_end,
        );
        return selection_mod.createWithDirection(
            start.lineNumber,
            start.column,
            end.lineNumber,
            end.column,
            tracked.direction,
        );
    }

    fn interface(self: *Helper) ICursorStateComputerData {
        return .{
            .context = self,
            .get_inverse_edit_operations = getInverseEditOperations,
            .get_tracked_selection = getTrackedSelection,
        };
    }
};

const CursorComputer = struct {
    allocator: Allocator,
    model: *TextModel,
    runs: []const CommandRun,
    before: []const Selection,
    edit_index: ?*const MappedEditIndex,

    fn compute(context: *anyopaque, inverse_operations: []ValidEditOperation) ?[]Selection {
        const self: *CursorComputer = @ptrCast(@alignCast(context));

        var groups = self.allocator.alloc(ArrayList(ValidEditOperation), self.runs.len) catch return null;
        defer {
            for (groups) |*group| group.deinit();
            self.allocator.free(groups);
        }
        for (groups) |*group| group.* = ArrayList(ValidEditOperation).init(self.allocator);

        for (inverse_operations) |op| {
            const identifier = op.identifier orelse continue;
            if (identifier.major < 0) continue;
            const major: usize = @intCast(identifier.major);
            if (major >= groups.len) continue;
            groups[major].append(op) catch return null;
        }

        for (groups) |*group| {
            // BuilderState assigns a unique minor index within each command.
            support_sort.unstable(ValidEditOperation, group.items, {}, struct {
                fn lessThan(_: void, a: ValidEditOperation, b: ValidEditOperation) bool {
                    const a_minor = if (a.identifier) |id| id.minor else 0;
                    const b_minor = if (b.identifier) |id| id.minor else 0;
                    return a_minor < b_minor;
                }
            }.lessThan);
        }

        const result = self.allocator.alloc(Selection, self.before.len) catch return null;
        for (self.runs, 0..) |run, i| {
            if (i >= groups.len or groups[i].items.len == 0) {
                result[i] = self.before[i];
                continue;
            }

            var helper = Helper{
                .edit_index = self.edit_index,
                .tracked = run.tracked.items,
                .inverse = groups[i].items,
            };
            result[i] = run.command.computeCursorState(self.model, helper.interface()) catch self.before[i];
        }
        return result;
    }

    fn interface(self: *CursorComputer) CursorStateComputer {
        return .{ .context = self, .compute = compute };
    }
};

/// Runs a batch of commands against `model`.
///
/// `commands[i]` corresponds to `before_selections[i]` and produces one
/// resulting selection. The returned slice is allocated with `allocator` and
/// owned by the caller; `null` means the commands produced no edits at all.
pub fn executeCommands(
    allocator: Allocator,
    model: *TextModel,
    commands: []const ?ICommand,
    before_selections: []const Selection,
) !?[]Selection {
    if (commands.len != before_selections.len) {
        return error.InvalidArgument;
    }

    var runs = ArrayList(CommandRun).init(allocator);
    defer {
        for (runs.items) |*run| run.tracked.deinit();
        runs.deinit();
    }

    var operations = ArrayList(IdentifiedSingleEditOperation).init(allocator);
    defer {
        for (operations.items) |*op| {
            if (op.text) |*text| text.deinit();
        }
        operations.deinit();
    }

    for (commands, 0..) |maybe_command, index| {
        const command = maybe_command orelse continue;

        try runs.append(.{
            .command = command,
            .tracked = ArrayList(TrackedSelection).init(allocator),
        });
        const run = &runs.items[runs.items.len - 1];

        var state = BuilderState{
            .allocator = allocator,
            .model = model,
            .major = @intCast(index),
            .operations = &operations,
            .tracked = &run.tracked,
            .inserts_auto_whitespace = command.inserts_auto_whitespace,
        };
        const builder = IEditOperationBuilder{
            .context = &state,
            .add_edit_operation = addEditOperation,
            .add_tracked_edit_operation = addTrackedEditOperation,
            .track_selection = trackSelection,
        };

        try command.getEditOperations(model, builder);
        if (state.error_flag) |err| return err;
        run.had_tracked_edit_operation = state.had_tracked_edit_operation;
    }

    if (operations.items.len == 0) {
        return null;
    }

    for (runs.items) |run| {
        if (run.had_tracked_edit_operation) {
            operations.items[0]._isTracked = true;
            break;
        }
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var has_tracked = false;
    for (runs.items) |run| {
        if (run.tracked.items.len > 0) {
            has_tracked = true;
            break;
        }
    }

    var edit_index: ?MappedEditIndex = null;
    if (has_tracked) {
        var replacements = ArrayList(TextReplacement).init(arena);
        try replacements.ensureTotalCapacity(operations.items.len);
        for (operations.items) |op| {
            const text = if (op.text) |value| value.items else "";
            replacements.appendAssumeCapacity(TextReplacement.init(op.range, text));
        }
        const text_edit = try TextEdit.fromParallelReplacementsUnsorted(arena, replacements.items);
        edit_index = try MappedEditIndex.init(arena, &text_edit);
    }

    const before = try allocator.dupe(Selection, before_selections);
    defer allocator.free(before);

    var computer = CursorComputer{
        .allocator = allocator,
        .model = model,
        .runs = runs.items,
        .before = before,
        .edit_index = if (edit_index) |*idx| idx else null,
    };
    return try model.pushEditOperations(before, operations.items, computer.interface(), null);
}

test "MappedEditIndex matches TextEdit.mapPosition across multi-cursor and multiline edits" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Mixed empty insertions, single-line replacements, and multiline edits.
    const reps = [_]TextReplacement{
        TextReplacement.init(Range.init(1, 2, 1, 2), "XX"),
        TextReplacement.init(Range.init(1, 5, 1, 8), "y"),
        TextReplacement.init(Range.init(2, 1, 3, 3), "a\nb\nc"),
        TextReplacement.init(Range.init(5, 4, 5, 4), "Z"),
    };
    const text_edit = try TextEdit.fromParallelReplacementsUnsorted(arena, &reps);
    const index = try MappedEditIndex.init(arena, &text_edit);

    // Every position with stick_before = true matches TextEdit.mapPosition directly.
    for (1..7) |line| {
        for (1..10) |col| {
            const pos = Position.init(line, col);
            for ([_]bool{ false, true }) |inside_end| {
                const expected = switch (text_edit.mapPosition(pos)) {
                    .position => |mapped| mapped,
                    .range => |mapped| if (inside_end) blk: {
                        const end = mapped.getEndPosition();
                        if (end.column > 1) break :blk Position.init(end.lineNumber, end.column - 1);
                        break :blk end;
                    } else mapped.getStartPosition(),
                };
                try std.testing.expectEqual(expected, index.mapPosition(pos, true, inside_end));
            }
        }
    }

    // Empty insertion at exact position with stick_before = false advances past inserted text,
    // including cumulative line delta from earlier multiline edits.
    try std.testing.expectEqual(Position.init(1, 4), index.mapPosition(Position.init(1, 2), false, false));
    try std.testing.expectEqual(Position.init(6, 5), index.mapPosition(Position.init(5, 4), false, false));

    // 1,000 parallel insertions on 1,000 lines.
    const many = try arena.alloc(TextReplacement, 1000);
    for (many, 0..) |*rep, i| {
        rep.* = TextReplacement.init(Range.init(i + 1, 3, i + 1, 3), "ab");
    }
    const big_edit = try TextEdit.fromParallelReplacementsUnsorted(arena, many);
    const big_index = try MappedEditIndex.init(arena, &big_edit);
    try std.testing.expectEqual(Position.init(1, 5), big_index.mapPosition(Position.init(1, 3), false, false));
    try std.testing.expectEqual(Position.init(1000, 5), big_index.mapPosition(Position.init(1000, 3), false, false));
    try std.testing.expectEqual(Position.init(500, 7), big_index.mapPosition(Position.init(500, 5), true, false));
}
