// Port of `src/vs/workbench/contrib/mergeEditor/browser/model/textModelDiffs.ts`.
//
// Observable adaptation: the upstream `observableValue`/`autorun` pair and the
// asynchronous worker-based diff computation are replaced by eager synchronous
// recomputation plus an explicit listener. `state`/`diffs` are plain getters,
// `ReentrancyBarrier` keeps its upstream behavior (content changes caused by
// our own result edits are skipped), and manual `_diffs` updates report
// `TextModelDiffChangeReason.other`, which observers ignore exactly like
// upstream's `autorunHandleChanges` change tracker.
//
// `UndoRedoGroup`/`ITransaction` parameters are dropped: grouping is provided by
// the caller's undo/redo host in `mergeEditorModel.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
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

pub const TextModelDiffsListener = struct {
    context: *anyopaque,
    on_did_change: *const fn (
        context: *anyopaque,
        diffs: *TextModelDiffs,
        reason: TextModelDiffChangeReason,
    ) anyerror!void,
};

pub const TextModelDiffs = struct {
    allocator: Allocator,
    base_text_model: *TextModel,
    text_model: *TextModel,
    diff_computer: IMergeDiffComputer,

    recompute_count: usize = 0,
    state_: TextModelDiffState = .initializing,
    diffs_: []DetailedLineRangeMapping = &.{},
    is_initializing: bool = true,
    applying_change: bool = false,
    disposed: bool = false,

    base_listener_id: ?Emitter(InternalModelContentChangeEvent).ListenerId = null,
    text_listener_id: ?Emitter(InternalModelContentChangeEvent).ListenerId = null,
    listener: ?TextModelDiffsListener = null,

    const Self = @This();

    pub fn init(
        allocator: Allocator,
        base_text_model: *TextModel,
        text_model: *TextModel,
        diff_computer: IMergeDiffComputer,
    ) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .base_text_model = base_text_model,
            .text_model = text_model,
            .diff_computer = diff_computer,
        };

        self.base_listener_id = try base_text_model.onDidChangeContentWithContextId(self, onContentChanged);
        errdefer base_text_model.removeDidChangeContentListener(self.base_listener_id.?);
        self.text_listener_id = try text_model.onDidChangeContentWithContextId(self, onContentChanged);
        errdefer text_model.removeDidChangeContentListener(self.text_listener_id.?);

        try self.recompute();
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.disposed = true;
        if (self.base_listener_id) |id| {
            self.base_text_model.removeDidChangeContentListener(id);
            self.base_listener_id = null;
        }
        if (self.text_listener_id) |id| {
            self.text_model.removeDidChangeContentListener(id);
            self.text_listener_id = null;
        }
        deinitDetailedDiffs(self.allocator, self.diffs_);
        self.diffs_ = &.{};
        self.allocator.destroy(self);
    }

    pub fn setListener(self: *Self, listener: ?TextModelDiffsListener) void {
        self.listener = listener;
    }

    pub fn state(self: *const Self) TextModelDiffState {
        return self.state_;
    }

    /// Diffs from base to input.
    pub fn diffs(self: *const Self) []const DetailedLineRangeMapping {
        return self.diffs_;
    }

    pub fn isApplyingChange(self: *const Self) bool {
        return self.applying_change;
    }

    pub fn isUpToDate(self: *const Self) bool {
        return self.state_ == .upToDate;
    }

    fn onContentChanged(_: InternalModelContentChangeEvent, self: *Self) anyerror!void {
        // `ReentrancyBarrier.makeExclusiveOrSkip`.
        if (self.applying_change) return;
        self.applying_change = true;
        defer self.applying_change = false;
        try self.recompute();
    }

    fn recompute(self: *Self) !void {
        self.recompute_count += 1;
        const current_recompute_idx = self.recompute_count;

        if (self.state_ == .initializing) {
            self.is_initializing = true;
        }
        self.state_ = if (self.is_initializing) .initializing else .updating;

        const result = self.diff_computer.computeDiff(
            self.allocator,
            self.base_text_model,
            self.text_model,
        ) catch |err| {
            self.state_ = .@"error";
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

        if (result.diffs) |computed| {
            deinitDetailedDiffs(self.allocator, self.diffs_);
            self.diffs_ = computed;
            self.state_ = .upToDate;
        } else {
            self.state_ = .@"error";
        }
        self.is_initializing = false;

        if (self.listener) |listener| {
            listener.on_did_change(listener.context, self, .textChange) catch |err| {
                self.state_ = .@"error";
                return err;
            };
        }
    }

    fn replaceDiffsWithManualUpdate(self: *Self, new_diffs: []DetailedLineRangeMapping) !void {
        deinitDetailedDiffs(self.allocator, self.diffs_);
        self.diffs_ = new_diffs;
        // Upstream sets these observables with `TextModelDiffChangeReason.other`
        // and the merge model's autorun ignores that reason, but the mappings
        // derived from the diff observable still recompute when read. Notify so
        // the eager port can refresh those mappings without touching accepted
        // states.
        if (self.listener) |listener| {
            try listener.on_did_change(listener.context, self, .other);
        }
    }

    fn ensureUpToDate(self: *Self) !void {
        if (self.state_ != .upToDate) {
            return error.BugIndicatingError;
        }
    }

    /// Removes the diffs at `diff_indices` (indices into `diffs()`), bottom-up.
    pub fn removeDiffs(self: *Self, diff_indices: []const usize) !void {
        try self.ensureUpToDate();

        const indices = try self.allocator.dupe(usize, diff_indices);
        defer self.allocator.free(indices);
        std.mem.sort(usize, indices, {}, usizeLessThan);
        var i: usize = 1;
        while (i < indices.len) : (i += 1) {
            if (indices[i] == indices[i - 1]) return error.BugIndicatingError;
        }
        for (indices) |index| {
            if (index >= self.diffs_.len) return error.BugIndicatingError;
        }

        var reverse_index = indices.len;
        while (reverse_index > 0) {
            reverse_index -= 1;
            const diff = self.diffs_[indices[reverse_index]];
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

        var new_diffs = ArrayList(DetailedLineRangeMapping).init(self.allocator);
        defer new_diffs.deinit();
        errdefer deinitDiffContents(self.allocator, new_diffs.items);

        var cumulative_delta: isize = 0;
        var removed_cursor: usize = 0;
        for (self.diffs_, 0..) |diff, index| {
            if (removed_cursor < indices.len and indices[removed_cursor] == index) {
                cumulative_delta += @as(isize, @intCast(diff.input_range.length())) -
                    @as(isize, @intCast(diff.output_range.length()));
                removed_cursor += 1;
            } else if (cumulative_delta != 0) {
                try new_diffs.append(try diff.addOutputLineDelta(self.allocator, cumulative_delta));
            } else {
                try new_diffs.append(try diff.clone(self.allocator));
            }
        }

        const owned = try new_diffs.toOwnedSlice();
        try self.replaceDiffsWithManualUpdate(owned);
    }

    /// Edit must be conflict free.
    pub fn applyEditRelativeToOriginal(self: *Self, edit: LineRangeEdit) !void {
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
        var new_diffs = ArrayList(DetailedLineRangeMapping).init(self.allocator);
        defer new_diffs.deinit();
        errdefer deinitDiffContents(self.allocator, new_diffs.items);

        for (self.diffs_) |diff| {
            if (diff.input_range.intersectsOrTouches(edit.range)) {
                return error.BugIndicatingError;
            } else if (diff.input_range.isAfter(edit.range)) {
                if (!first_after) {
                    first_after = true;
                    try new_diffs.append(try edit_mapping.addOutputLineDelta(self.allocator, delta));
                }
                try new_diffs.append(try diff.addOutputLineDelta(
                    self.allocator,
                    @as(isize, @intCast(edit.new_lines.len)) - @as(isize, @intCast(edit.range.length())),
                ));
            } else {
                try new_diffs.append(try diff.clone(self.allocator));
            }

            if (!first_after) {
                delta += @as(isize, @intCast(diff.output_range.length())) -
                    @as(isize, @intCast(diff.input_range.length()));
            }
        }

        if (!first_after) {
            first_after = true;
            try new_diffs.append(try edit_mapping.addOutputLineDelta(self.allocator, delta));
        }

        const shifted_edit = LineRangeEdit.initBorrowed(edit.range.delta(delta), edit.new_lines);
        const edits = try shifted_edit.toEdits(self.allocator, self.text_model.getLineCount());
        self.runExclusively(edits) catch |err| {
            freeEditOperationsSlice(edits, self.allocator);
            return err;
        };
        freeEditOperationsSlice(edits, self.allocator);

        const owned = try new_diffs.toOwnedSlice();
        try self.replaceDiffsWithManualUpdate(owned);
    }

    fn runExclusively(self: *Self, edits: []IdentifiedSingleEditOperation) !void {
        // `ReentrancyBarrier.runExclusivelyOrThrow`.
        if (self.applying_change) return error.BugIndicatingError;
        self.applying_change = true;
        defer self.applying_change = false;
        _ = try self.text_model.pushEditOperations(null, edits, null, null);
    }

    pub fn findTouchingDiffs(self: *Self, base_range: MergeEditorLineRange) ![]usize {
        var result = ArrayList(usize).init(self.allocator);
        errdefer result.deinit();
        for (self.diffs_, 0..) |diff, index| {
            if (diff.input_range.intersectsOrTouches(base_range)) {
                try result.append(index);
            }
        }
        return result.toOwnedSlice();
    }

    pub const ResultLine = union(enum) {
        line: usize,
        diff_index: usize,
    };

    fn getResultLine(self: *Self, line_number: usize) ResultLine {
        var offset: isize = 0;
        for (self.diffs_, 0..) |diff, index| {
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

    pub fn getResultLineRange(self: *Self, base_range: MergeEditorLineRange) MergeEditorLineRange {
        const start_line = switch (self.getResultLine(base_range.startLineNumber)) {
            .line => |line| line,
            .diff_index => |index| self.diffs_[index].output_range.startLineNumber,
        };
        const end_line = switch (self.getResultLine(base_range.endLineNumberExclusive)) {
            .line => |line| line,
            .diff_index => |index| self.diffs_[index].output_range.endLineNumberExclusive,
        };
        return MergeEditorLineRange.fromLineNumbers(start_line, end_line);
    }
};

fn usizeLessThan(_: void, a: usize, b: usize) bool {
    return a < b;
}

fn deinitDiffContents(allocator: Allocator, diffs: []DetailedLineRangeMapping) void {
    for (diffs) |diff| freeRangeMappings(allocator, diff.range_mappings);
}

test "TextModelDiffs: state enum values match upstream" {
    try std.testing.expectEqual(@as(u8, 1), @backingInt(TextModelDiffState.initializing));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(TextModelDiffState.upToDate));
    try std.testing.expectEqual(@as(u8, 3), @backingInt(TextModelDiffState.updating));
    try std.testing.expectEqual(@as(u8, 4), @backingInt(TextModelDiffState.@"error"));
}
