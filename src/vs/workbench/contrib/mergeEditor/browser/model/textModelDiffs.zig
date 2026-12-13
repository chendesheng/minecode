// Port of `src/vs/workbench/contrib/mergeEditor/browser/model/textModelDiffs.ts`.
//
// The upstream recompute signal, state/diff observables and autorun are ported
// directly. Diff computation is synchronous in this port, so the autorun
// performs the whole update instead of resuming in a promise callback; the
// observable transitions (`initializing`/`updating`/`upToDate`/`error`) and
// `textChange`/`other` change reasons are unchanged.
const std = @import("std");
const support_sort = @import("../../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const base = @import("../../../../../base/common/observableInternal/base.zig");
const observableValueModule = @import("../../../../../base/common/observableInternal/observables/observableValue.zig");
const observableSignalModule = @import("../../../../../base/common/observableInternal/observables/observableSignal.zig");
const autorunModule = @import("../../../../../base/common/observableInternal/reactions/autorun.zig");
const transactionModule = @import("../../../../../base/common/observableInternal/transaction.zig");
const deps = @import("../../../../../base/common/observableInternal/commonFacade/deps.zig");
const DebugNameData = @import("../../../../../base/common/observableInternal/debugName.zig").DebugNameData;
const Emitter = @import("../../../../../base/common/event.zig").Emitter;
const InternalModelContentChangeEvent = @import("../../../../../editor/common/textModelEvents.zig").InternalModelContentChangeEvent;
const TextModel = @import("../../../../../editor/common/model/textModel.zig").TextModel;
const IdentifiedSingleEditOperation = @import("../../../../../editor/common/model.zig").IdentifiedSingleEditOperation;
const DetailedLineRangeMapping = @import("./mapping.zig").DetailedLineRangeMapping;
const deinitDetailedDiffs = @import("./mapping.zig").deinitDetailedDiffs;
const freeRangeMappings = @import("./mapping.zig").freeRangeMappings;
const LineRangeEdit = @import("./editing.zig").LineRangeEdit;
const freeEditOperationsSlice = @import("./editing.zig").freeEditOperationsSlice;
const MergeEditorLineRange = @import("./lineRange.zig").MergeEditorLineRange;
const IMergeDiffComputer = @import("./diffComputer.zig").IMergeDiffComputer;

const Observable = base.Observable;
const IReader = base.IReader;
const ITransaction = base.ITransaction;
const ObservableValue = observableValueModule.ObservableValue;
const ObservableSignal = observableSignalModule.ObservableSignal;

pub const TextModelDiffChangeReason = enum(u8) {
    other = 0,
    textChange = 1,
};

pub const TextModelDiffState = enum(u8) {
    initializing = 1,
    upToDate = 2,
    updating = 3,
    @"error" = 4,
};

pub const ITextModelDiffsState = struct {
    state: TextModelDiffState,
    diffs: []const DetailedLineRangeMapping,
};

pub const TextModelDiffs = struct {
    allocator: Allocator,
    base_text_model: *TextModel,
    text_model: *TextModel,
    diff_computer: IMergeDiffComputer,

    recompute_count: usize = 0,
    state_observable: *ObservableValue(TextModelDiffState, TextModelDiffChangeReason),
    diffs_observable: *ObservableValue([]const DetailedLineRangeMapping, TextModelDiffChangeReason),
    recompute_signal: *ObservableSignal(void),
    recompute_autorun: *autorunModule.AutorunObserver(void),
    is_initializing: bool = true,
    applying_change: bool = false,
    disposed: bool = false,

    base_listener_id: ?Emitter(InternalModelContentChangeEvent).ListenerId = null,
    text_listener_id: ?Emitter(InternalModelContentChangeEvent).ListenerId = null,

    const Self = @This();

    pub fn init(
        allocator: Allocator,
        base_text_model: *TextModel,
        text_model: *TextModel,
        diff_computer: IMergeDiffComputer,
    ) !*Self {
        const empty_diffs = try allocator.alloc(DetailedLineRangeMapping, 0);
        errdefer allocator.free(empty_diffs);

        const state_observable = try ObservableValue(TextModelDiffState, TextModelDiffChangeReason).init(
            allocator,
            DebugNameData.init(null, "diffState", null),
            .initializing,
            deps.strictEquals(TextModelDiffState),
            null,
        );
        errdefer state_observable.destroy();

        const diffs_observable = try ObservableValue([]const DetailedLineRangeMapping, TextModelDiffChangeReason).init(
            allocator,
            DebugNameData.init(null, "diffs", null),
            empty_diffs,
            deps.strictEquals([]const DetailedLineRangeMapping),
            null,
        );
        errdefer diffs_observable.destroy();
        diffs_observable.dispose_value = disposeDiffsValue;

        const recompute_signal = try observableSignalModule.observableSignal(void, allocator, "recompute", null);
        errdefer recompute_signal.destroy();

        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .base_text_model = base_text_model,
            .text_model = text_model,
            .diff_computer = diff_computer,
            .state_observable = state_observable,
            .diffs_observable = diffs_observable,
            .recompute_signal = recompute_signal,
            .recompute_autorun = undefined,
        };

        const Runner = struct {
            fn run(run_self: *Self, reader: *autorunModule.AutorunReader) anyerror!void {
                _ = reader.read(void, run_self.recompute_signal.observable());
                try run_self.recompute();
            }
        };
        self.recompute_autorun = try autorunModule.autorun(allocator, self, Runner.run, null);

        self.base_listener_id = try base_text_model.onDidChangeContentWithContextId(self, onContentChanged);
        errdefer base_text_model.removeDidChangeContentListener(self.base_listener_id.?);
        self.text_listener_id = try text_model.onDidChangeContentWithContextId(self, onContentChanged);
        errdefer text_model.removeDidChangeContentListener(self.text_listener_id.?);

        return self;
    }

    pub fn deinit(self: *Self) void {
        self.disposed = true;
        self.recompute_autorun.destroy();
        if (self.base_listener_id) |id| {
            self.base_text_model.removeDidChangeContentListener(id);
            self.base_listener_id = null;
        }
        if (self.text_listener_id) |id| {
            self.text_model.removeDidChangeContentListener(id);
            self.text_listener_id = null;
        }
        self.recompute_signal.destroy();
        self.state_observable.destroy();
        self.diffs_observable.destroy();
        self.allocator.destroy(self);
    }

    /// Diffs from base to input.
    pub fn diffs(self: *Self) Observable([]const DetailedLineRangeMapping) {
        return self.diffs_observable.observable();
    }

    pub fn state(self: *Self) Observable(TextModelDiffState) {
        return self.state_observable.observable();
    }

    pub fn diffsValue(self: *Self) []const DetailedLineRangeMapping {
        return self.diffs_observable.value;
    }

    pub fn stateValue(self: *Self) TextModelDiffState {
        return self.state_observable.value;
    }

    pub fn isApplyingChange(self: *const Self) bool {
        return self.applying_change;
    }

    pub fn isUpToDate(self: *Self) bool {
        return self.state_observable.value == .upToDate;
    }

    fn onContentChanged(_: InternalModelContentChangeEvent, self: *Self) anyerror!void {
        // `ReentrancyBarrier.makeExclusiveOrSkip`.
        if (self.applying_change or self.disposed) return;
        self.recompute_signal.trigger(null, null);
    }

    fn recompute(self: *Self) !void {
        self.recompute_count += 1;
        const current_recompute_idx = self.recompute_count;

        if (self.state_observable.value == .initializing) {
            self.is_initializing = true;
        }

        const Starting = struct {
            self: *Self,
            fn run(ctx: *@This(), tx: ITransaction) anyerror!void {
                ctx.self.state_observable.set(
                    if (ctx.self.is_initializing) .initializing else .updating,
                    tx,
                    .other,
                );
            }
        };
        var starting = Starting{ .self = self };
        try transactionModule.transaction(self.allocator, &starting, "Starting Diff Computation", Starting.run);

        const result = self.diff_computer.computeDiff(
            self.allocator,
            self.base_text_model,
            self.text_model,
        ) catch |err| {
            self.setError();
            return err;
        };

        if (self.disposed) {
            if (result.diffs) |computed| deinitDetailedDiffs(self.allocator, computed);
            return;
        }
        if (current_recompute_idx != self.recompute_count) {
            if (result.diffs) |computed| deinitDetailedDiffs(self.allocator, computed);
            return;
        }

        const Completing = struct {
            self: *Self,
            diffs: ?[]DetailedLineRangeMapping,
            fn run(ctx: *@This(), tx: ITransaction) anyerror!void {
                if (ctx.diffs) |computed| {
                    ctx.self.state_observable.set(.upToDate, tx, .textChange);
                    ctx.self.diffs_observable.set(computed, tx, .textChange);
                } else {
                    ctx.self.state_observable.set(.@"error", tx, .textChange);
                }
                ctx.self.is_initializing = false;
            }
        };
        var completing = Completing{ .self = self, .diffs = result.diffs };
        try transactionModule.transaction(self.allocator, &completing, "Completed Diff Computation", Completing.run);
    }

    fn setError(self: *Self) void {
        const Completing = struct {
            self: *Self,
            fn run(ctx: *@This(), tx: ITransaction) anyerror!void {
                ctx.self.state_observable.set(.@"error", tx, .textChange);
                ctx.self.is_initializing = false;
            }
        };
        var completing = Completing{ .self = self };
        transactionModule.transaction(self.allocator, &completing, "Diff Computation Failed", Completing.run) catch {};
    }

    fn ensureUpToDate(self: *Self) !void {
        if (self.state_observable.value != .upToDate) {
            return error.BugIndicatingError;
        }
    }

    /// Removes the diffs at `diff_indices` (indices into `diffs()`), bottom-up.
    pub fn removeDiffs(self: *Self, diff_indices: []const usize, tx: ?ITransaction) !void {
        try self.ensureUpToDate();

        const indices = try self.allocator.dupe(usize, diff_indices);
        defer self.allocator.free(indices);
        support_sort.unstable(usize, indices, {}, std.sort.asc(usize));
        var i: usize = 1;
        while (i < indices.len) : (i += 1) {
            if (indices[i] == indices[i - 1]) return error.BugIndicatingError;
        }
        for (indices) |index| {
            if (index >= self.diffs_observable.value.len) return error.BugIndicatingError;
        }

        var reverse_index = indices.len;
        while (reverse_index > 0) {
            reverse_index -= 1;
            const diff = self.diffs_observable.value[indices[reverse_index]];
            const edit = try diff.getReverseLineEdit(self.allocator);
            defer edit.deinit(self.allocator);
            const edits = try edit.toEdits(self.allocator, self.text_model.getLineCount());
            self.runExclusively(edits) catch |err| {
                // Validation moves the texts into the model before a later
                // failure, so only the operation slice is safe to release.
                freeEditOperationsSlice(edits, self.allocator);
                return err;
            };
            freeEditOperationsSlice(edits, self.allocator);
        }

        var new_diffs: std.ArrayList(DetailedLineRangeMapping) = .empty;
        defer new_diffs.deinit(self.allocator);
        errdefer deinitDiffContents(self.allocator, new_diffs.items);

        var cumulative_delta: isize = 0;
        var removed_cursor: usize = 0;
        for (self.diffs_observable.value, 0..) |diff, index| {
            if (removed_cursor < indices.len and indices[removed_cursor] == index) {
                cumulative_delta += @as(isize, @intCast(diff.input_range.length())) -
                    @as(isize, @intCast(diff.output_range.length()));
                removed_cursor += 1;
            } else if (cumulative_delta != 0) {
                try new_diffs.append(self.allocator, try diff.addOutputLineDelta(self.allocator, cumulative_delta));
            } else {
                try new_diffs.append(self.allocator, try diff.clone(self.allocator));
            }
        }

        const owned = try new_diffs.toOwnedSlice(self.allocator);
        try self.replaceDiffsWithManualUpdate(owned, tx);
    }

    /// Edit must be conflict free.
    pub fn applyEditRelativeToOriginal(self: *Self, edit: LineRangeEdit, tx: ?ITransaction) !void {
        try self.ensureUpToDate();

        const edit_mapping = DetailedLineRangeMapping.init(
            edit.range,
            self.base_text_model,
            MergeEditorLineRange.fromLength(edit.range.startLineNumber, edit.new_lines.len),
            self.text_model,
            null,
        );

        var first_after = false;
        var delta: isize = 0;
        var new_diffs: std.ArrayList(DetailedLineRangeMapping) = .empty;
        defer new_diffs.deinit(self.allocator);
        errdefer deinitDiffContents(self.allocator, new_diffs.items);

        for (self.diffs_observable.value) |diff| {
            if (diff.input_range.intersectsOrTouches(edit.range)) {
                return error.BugIndicatingError;
            } else if (diff.input_range.isAfter(edit.range)) {
                if (!first_after) {
                    first_after = true;
                    try new_diffs.append(self.allocator, try edit_mapping.addOutputLineDelta(self.allocator, delta));
                }
                try new_diffs.append(self.allocator, try diff.addOutputLineDelta(
                    self.allocator,
                    @as(isize, @intCast(edit.new_lines.len)) - @as(isize, @intCast(edit.range.length())),
                ));
            } else {
                try new_diffs.append(self.allocator, try diff.clone(self.allocator));
            }

            if (!first_after) {
                delta += @as(isize, @intCast(diff.output_range.length())) -
                    @as(isize, @intCast(diff.input_range.length()));
            }
        }

        if (!first_after) {
            first_after = true;
            try new_diffs.append(self.allocator, try edit_mapping.addOutputLineDelta(self.allocator, delta));
        }

        const shifted_edit = LineRangeEdit.initBorrowed(edit.range.delta(delta), edit.new_lines);
        const edits = try shifted_edit.toEdits(self.allocator, self.text_model.getLineCount());
        self.runExclusively(edits) catch |err| {
            freeEditOperationsSlice(edits, self.allocator);
            return err;
        };
        freeEditOperationsSlice(edits, self.allocator);

        const owned = try new_diffs.toOwnedSlice(self.allocator);
        try self.replaceDiffsWithManualUpdate(owned, tx);
    }

    fn runExclusively(self: *Self, edits: []IdentifiedSingleEditOperation) !void {
        // `ReentrancyBarrier.runExclusivelyOrThrow`.
        if (self.applying_change) return error.BugIndicatingError;
        self.applying_change = true;
        defer self.applying_change = false;
        _ = try self.text_model.pushEditOperations(null, edits, null, null);
    }

    fn replaceDiffsWithManualUpdate(self: *Self, new_diffs: []DetailedLineRangeMapping, tx: ?ITransaction) !void {
        self.diffs_observable.set(new_diffs, tx, .other);
    }

    pub fn findTouchingDiffs(self: *Self, base_range: MergeEditorLineRange) ![]usize {
        var result: std.ArrayList(usize) = .empty;
        errdefer result.deinit(self.allocator);
        for (self.diffs_observable.value, 0..) |diff, index| {
            if (diff.input_range.intersectsOrTouches(base_range)) {
                try result.append(self.allocator, index);
            }
        }
        return result.toOwnedSlice(self.allocator);
    }

    pub const ResultLine = union(enum) {
        line: usize,
        diff_index: usize,
    };

    fn getResultLine(self: *Self, line_number: usize, reader: ?*const IReader) ResultLine {
        var offset: isize = 0;
        const current_diffs = if (reader) |r| self.diffs_observable.observable().read(r) else self.diffs_observable.value;
        for (current_diffs, 0..) |diff, index| {
            if (diff.input_range.contains(line_number) or
                diff.input_range.endLineNumberExclusive == line_number)
            {
                return .{ .diff_index = index };
            } else if (diff.input_range.endLineNumberExclusive < line_number) {
                offset = diff.resultingDeltaFromOriginalToModified();
            } else {
                break;
            }
        }
        return .{ .line = @intCast(@as(isize, @intCast(line_number)) + offset) };
    }

    pub fn getResultLineRange(self: *Self, base_range: MergeEditorLineRange, reader: ?*const IReader) MergeEditorLineRange {
        const start_line = switch (self.getResultLine(base_range.startLineNumber, reader)) {
            .line => |line| line,
            .diff_index => |index| self.diffs_observable.value[index].output_range.startLineNumber,
        };
        const end_line = switch (self.getResultLine(base_range.endLineNumberExclusive, reader)) {
            .line => |line| line,
            .diff_index => |index| self.diffs_observable.value[index].output_range.endLineNumberExclusive,
        };
        return MergeEditorLineRange.fromLineNumbers(start_line, end_line);
    }
};

fn disposeDiffsValue(_: ?*anyopaque, allocator: Allocator, diffs: []const DetailedLineRangeMapping) void {
    deinitDiffContents(allocator, diffs);
    allocator.free(@constCast(diffs));
}

fn deinitDiffContents(allocator: Allocator, diffs: []const DetailedLineRangeMapping) void {
    for (diffs) |diff| freeRangeMappings(allocator, diff.range_mappings);
}

test "TextModelDiffs: state enum values match upstream" {
    try std.testing.expectEqual(@as(u8, 1), @backingInt(TextModelDiffState.initializing));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(TextModelDiffState.upToDate));
    try std.testing.expectEqual(@as(u8, 3), @backingInt(TextModelDiffState.updating));
    try std.testing.expectEqual(@as(u8, 4), @backingInt(TextModelDiffState.@"error"));
}
