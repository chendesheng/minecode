// Port of `src/vs/workbench/contrib/mergeEditor/browser/model/modifiedBaseRange.ts`.
//
// Adaptation: upstream models the state as an abstract class hierarchy. Zig has
// no subclassing, so `ModifiedBaseRangeState` is one value type with the same
// discriminated transitions (`kind`, `firstInput`, `smartCombination`). The
// transition table of `ModifiedBaseRangeStateBase`, `...Input1`, `...Input2`,
// `...Both` and `...Unrecognized` is preserved exactly, including upstream's
// `ModifiedBaseRangeStateBoth.toString()` returning `2✓`.
//
// Cached smart/dumb combined edits use an explicit "uninitialized" discriminator
// because upstream distinguishes `undefined` (not computed yet) from `null`
// (computed, no valid combination). Returned edits carry an ownership flag;
// only freshly computed edits need `deinit`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const Position = @import("../../../../../editor/common/core/position.zig").Position;
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const range_module = @import("../../../../../editor/common/core/range.zig");
const TextModel = @import("../../../../../editor/common/model/textModel.zig").TextModel;
const strings = @import("../../../../../base/common/strings.zig");
const LineRangeEdit = @import("./editing.zig").LineRangeEdit;
const RangeEdit = @import("./editing.zig").RangeEdit;
const MergeEditorLineRange = @import("./lineRange.zig").MergeEditorLineRange;
const MAX_SAFE_SMALL_INTEGER = @import("./lineRange.zig").MAX_SAFE_SMALL_INTEGER;
const mapping = @import("./mapping.zig");
const DetailedLineRangeMapping = mapping.DetailedLineRangeMapping;
const MappingAlignment = mapping.MappingAlignment;
const RangeMapping = mapping.RangeMapping;

pub const ModifiedBaseRangeStateKind = enum(u8) {
    base = 0,
    input1 = 1,
    input2 = 2,
    both = 3,
    unrecognized = 4,
};

pub const InputNumber = enum(u8) {
    input1 = 1,
    input2 = 2,
};

pub fn getOtherInputNumber(input_number: InputNumber) InputNumber {
    return if (input_number == .input1) .input2 else .input1;
}

pub const InputState = enum(u8) {
    excluded = 0,
    first = 1,
    second = 2,
    unrecognized = 3,
};

pub const ModifiedBaseRangeState = struct {
    kind: ModifiedBaseRangeStateKind,
    first_input: InputNumber = .input1,
    smart_combination: bool = false,

    const Self = @This();

    pub const base: Self = .{ .kind = .base };
    pub const unrecognized: Self = .{ .kind = .unrecognized };

    pub fn includesInput1(self: Self) bool {
        return self.kind == .input1 or self.kind == .both;
    }

    pub fn includesInput2(self: Self) bool {
        return self.kind == .input2 or self.kind == .both;
    }

    pub fn includesInput(self: Self, input_number: InputNumber) bool {
        return if (input_number == .input1) self.includesInput1() else self.includesInput2();
    }

    pub fn isInputIncluded(self: Self, input_number: InputNumber) bool {
        return self.includesInput(input_number);
    }

    pub fn toString(self: Self, writer: *Io.Writer) !void {
        switch (self.kind) {
            .base => try writer.writeAll("base"),
            .input1 => try writer.writeAll("1✓"),
            .input2 => try writer.writeAll("2✓"),
            // Upstream `ModifiedBaseRangeStateBoth.toString()` returns `2✓`.
            .both => try writer.writeAll("2✓"),
            .unrecognized => try writer.writeAll("unrecognized"),
        }
    }

    pub fn swap(self: Self) Self {
        return switch (self.kind) {
            .base, .unrecognized => self,
            .input1 => .{ .kind = .input2 },
            .input2 => .{ .kind = .input1 },
            .both => .{
                .kind = .both,
                .first_input = getOtherInputNumber(self.first_input),
                .smart_combination = self.smart_combination,
            },
        };
    }

    pub fn withInputValue(self: Self, input_number: InputNumber, value: bool, smart_combination: bool) Self {
        return switch (self.kind) {
            .base => if (value) singleInputState(input_number) else self,
            .input1 => if (input_number == .input1)
                (if (value) self else base)
            else
                (if (value) bothState(.input1, smart_combination) else .{ .kind = .input2 }),
            .input2 => if (input_number == .input2)
                (if (value) self else base)
            else
                // Upstream `ModifiedBaseRangeStateInput2` keeps input 2 when
                // setting input 1 to false (unlike the Input1 counterpart).
                (if (value) bothState(.input2, smart_combination) else self),
            .both => if (value)
                self
            else if (input_number == .input1)
                .{ .kind = .input2 }
            else
                .{ .kind = .input1 },
            .unrecognized => if (!value) self else singleInputState(input_number),
        };
    }

    pub fn equals(self: Self, other: Self) bool {
        if (self.kind != other.kind) return false;
        if (self.kind == .both) {
            return self.first_input == other.first_input and
                self.smart_combination == other.smart_combination;
        }
        return true;
    }

    pub fn toggle(self: Self, input_number: InputNumber) Self {
        return self.withInputValue(input_number, !self.includesInput(input_number), true);
    }

    pub fn getInput(self: Self, input_number: InputNumber) InputState {
        if (!self.isInputIncluded(input_number)) {
            return .excluded;
        }
        if (self.kind == .both) {
            return if (input_number == self.first_input) .first else .second;
        }
        return .first;
    }

    fn singleInputState(input_number: InputNumber) Self {
        return .{ .kind = if (input_number == .input1) .input1 else .input2 };
    }

    fn bothState(first_input: InputNumber, smart_combination: bool) Self {
        return .{
            .kind = .both,
            .first_input = first_input,
            .smart_combination = smart_combination,
        };
    }
};

const LineRangeEditCache = struct {
    initialized: bool = false,
    value: ?LineRangeEdit = null,

    fn get(self: *const LineRangeEditCache) ?LineRangeEdit {
        if (!self.initialized) return null;
        return self.value;
    }

    fn set(self: *LineRangeEditCache, value: ?LineRangeEdit) void {
        self.initialized = true;
        self.value = value;
    }

    fn deinit(self: *LineRangeEditCache, allocator: Allocator) void {
        if (self.value) |edit| edit.deinit(allocator);
        self.value = null;
        self.initialized = false;
    }
};

/// Describes modifications in input 1 and input 2 for a specific range in base.
///
/// The UI offers a mechanism to either apply all changes from input 1 or input 2
/// or both.
///
/// Immutable.
pub const ModifiedBaseRange = struct {
    base_range: MergeEditorLineRange,
    base_text_model: *TextModel,
    input1_range: MergeEditorLineRange,
    input1_text_model: *TextModel,
    /// From base to input1.
    input1_diffs: []DetailedLineRangeMapping,
    input2_range: MergeEditorLineRange,
    input2_text_model: *TextModel,
    /// From base to input2.
    input2_diffs: []DetailedLineRangeMapping,

    input1_combined_diff: ?DetailedLineRangeMapping,
    input2_combined_diff: ?DetailedLineRangeMapping,
    is_equal_change: bool,

    smart_input1_line_range_edit: LineRangeEditCache = .{},
    smart_input2_line_range_edit: LineRangeEditCache = .{},
    dumb_input1_line_range_edit: LineRangeEditCache = .{},
    dumb_input2_line_range_edit: LineRangeEditCache = .{},

    const Self = @This();

    pub fn fromDiffs(
        allocator: Allocator,
        diffs1: []const DetailedLineRangeMapping,
        diffs2: []const DetailedLineRangeMapping,
        base_text_model: *TextModel,
        input1_text_model: *TextModel,
        input2_text_model: *TextModel,
    ) ![]Self {
        const alignments = try MappingAlignment(DetailedLineRangeMapping).compute(allocator, diffs1, diffs2);
        defer MappingAlignment(DetailedLineRangeMapping).deinitAll(allocator, alignments);

        const result = try allocator.alloc(Self, alignments.len);
        errdefer allocator.free(result);
        var initialized: usize = 0;
        errdefer for (result[0..initialized]) |*range| range.deinit(allocator);

        for (alignments, 0..) |alignment, i| {
            const input1_diffs = try allocator.dupe(DetailedLineRangeMapping, alignment.output1_line_mappings);
            const input2_diffs = allocator.dupe(DetailedLineRangeMapping, alignment.output2_line_mappings) catch |err| {
                allocator.free(input1_diffs);
                return err;
            };

            // `init` takes ownership of both diff slices and releases them when
            // it rejects a range without any diff.
            result[i] = try init(
                allocator,
                alignment.input_range,
                base_text_model,
                alignment.output1_range,
                input1_text_model,
                input1_diffs,
                alignment.output2_range,
                input2_text_model,
                input2_diffs,
            );
            initialized += 1;
        }
        return result;
    }

    pub fn init(
        allocator: Allocator,
        base_range: MergeEditorLineRange,
        base_text_model: *TextModel,
        input1_range: MergeEditorLineRange,
        input1_text_model: *TextModel,
        input1_diffs: []DetailedLineRangeMapping,
        input2_range: MergeEditorLineRange,
        input2_text_model: *TextModel,
        input2_diffs: []DetailedLineRangeMapping,
    ) !Self {
        var result = Self{
            .base_range = base_range,
            .base_text_model = base_text_model,
            .input1_range = input1_range,
            .input1_text_model = input1_text_model,
            .input1_diffs = input1_diffs,
            .input2_range = input2_range,
            .input2_text_model = input2_text_model,
            .input2_diffs = input2_diffs,
            .input1_combined_diff = DetailedLineRangeMapping.joinAll(input1_diffs),
            .input2_combined_diff = DetailedLineRangeMapping.joinAll(input2_diffs),
            .is_equal_change = try lineEditsEqual(allocator, input1_diffs, input2_diffs),
        };
        if (input1_diffs.len == 0 and input2_diffs.len == 0) {
            result.deinit(allocator);
            return error.BugIndicatingError;
        }
        return result;
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        allocator.free(self.input1_diffs);
        allocator.free(self.input2_diffs);
        self.smart_input1_line_range_edit.deinit(allocator);
        self.smart_input2_line_range_edit.deinit(allocator);
        self.dumb_input1_line_range_edit.deinit(allocator);
        self.dumb_input2_line_range_edit.deinit(allocator);
        self.input1_diffs = &.{};
        self.input2_diffs = &.{};
    }

    pub fn freeRanges(allocator: Allocator, ranges: []Self) void {
        for (ranges) |*range| range.deinit(allocator);
        allocator.free(ranges);
    }

    pub fn getInputRange(self: Self, input_number: InputNumber) MergeEditorLineRange {
        return if (input_number == .input1) self.input1_range else self.input2_range;
    }

    pub fn getInputCombinedDiff(self: Self, input_number: InputNumber) ?DetailedLineRangeMapping {
        return if (input_number == .input1) self.input1_combined_diff else self.input2_combined_diff;
    }

    pub fn getInputDiffs(self: Self, input_number: InputNumber) []const DetailedLineRangeMapping {
        return if (input_number == .input1) self.input1_diffs else self.input2_diffs;
    }

    pub fn isConflicting(self: Self) bool {
        return self.input1_diffs.len > 0 and self.input2_diffs.len > 0;
    }

    pub fn canBeCombined(self: *Self) !bool {
        return (try self.smartCombineInputs(.input1)) != null;
    }

    pub fn isOrderRelevant(self: *Self) !bool {
        const input1 = try self.smartCombineInputs(.input1);
        const input2 = try self.smartCombineInputs(.input2);
        if (input1 == null or input2 == null) return false;
        return !input1.?.equals(input2.?);
    }

    pub const EditForBaseResult = struct {
        edit: ?LineRangeEdit,
        effective_state: ModifiedBaseRangeState,
    };

    pub fn getEditForBase(self: *Self, state: ModifiedBaseRangeState) !EditForBaseResult {
        const DiffEntry = struct {
            diff: DetailedLineRangeMapping,
            input_number: InputNumber,
        };
        var diffs: ArrayList(DiffEntry) = .empty;
        defer diffs.deinit(self.input1_text_model.getAllocator());

        if (state.includesInput1()) {
            if (self.input1_combined_diff) |diff| {
                try diffs.append(self.input1_text_model.getAllocator(), .{ .diff = diff, .input_number = .input1 });
            }
        }
        if (state.includesInput2()) {
            if (self.input2_combined_diff) |diff| {
                try diffs.append(self.input1_text_model.getAllocator(), .{ .diff = diff, .input_number = .input2 });
            }
        }

        if (diffs.items.len == 0) {
            return .{ .edit = null, .effective_state = ModifiedBaseRangeState.base };
        }
        if (diffs.items.len == 1) {
            const entry = diffs.items[0];
            const edit = try entry.diff.getLineEdit(self.base_text_model.getAllocator());
            return .{
                .edit = edit,
                .effective_state = ModifiedBaseRangeState.base.withInputValue(entry.input_number, true, false),
            };
        }

        if (state.kind != .both) {
            return error.BugIndicatingError;
        }

        const smart_combined_edit = if (state.smart_combination)
            try self.smartCombineInputs(state.first_input)
        else
            try self.dumbCombineInputs(state.first_input);
        if (smart_combined_edit) |edit| {
            return .{ .edit = LineRangeEdit.initBorrowed(edit.range, edit.new_lines), .effective_state = state };
        }

        const other_input = getOtherInputNumber(state.first_input);
        for (diffs.items) |entry| {
            if (entry.input_number == other_input) {
                return .{
                    .edit = try entry.diff.getLineEdit(self.base_text_model.getAllocator()),
                    .effective_state = ModifiedBaseRangeState.base.withInputValue(other_input, true, false),
                };
            }
        }
        return error.BugIndicatingError;
    }

    fn smartCombineInputs(self: *Self, first_input: InputNumber) !?LineRangeEdit {
        const cache = if (first_input == .input1)
            &self.smart_input1_line_range_edit
        else
            &self.smart_input2_line_range_edit;
        if (cache.initialized) {
            return cache.get();
        }

        const allocator = self.base_text_model.getAllocator();
        const result = try self.smartCombineInputsUncached(allocator, first_input);
        cache.set(result);
        return cache.get();
    }

    const CombinedMapping = struct {
        mapping: RangeMapping,
        input: InputNumber,
    };

    fn smartCombineInputsUncached(self: *Self, allocator: Allocator, first_input: InputNumber) !?LineRangeEdit {
        var combined: ArrayList(CombinedMapping) = .empty;
        defer combined.deinit(allocator);

        for ([_]InputNumber{ .input1, .input2 }) |input_number| {
            const diffs = self.getInputDiffs(input_number);
            var buffer: [1]RangeMapping = undefined;
            for (diffs) |diff| {
                const mappings = diff.getRangeMappings(&buffer);
                for (mappings) |range_mapping| {
                    try combined.append(allocator, .{ .mapping = range_mapping, .input = input_number });
                }
            }
        }

        // `tieBreakComparators`: input range start, then the first input wins.
        var i: usize = 1;
        while (i < combined.items.len) : (i += 1) {
            const item = combined.items[i];
            var j = i;
            while (j > 0 and combinedMappingLessThan(item, combined.items[j - 1], first_input)) {
                combined.items[j] = combined.items[j - 1];
                j -= 1;
            }
            combined.items[j] = item;
        }

        var sorted_edits: ArrayList(RangeEdit) = .empty;
        defer {
            for (sorted_edits.items) |*edit| edit.deinit(allocator);
            sorted_edits.deinit(allocator);
        }
        try sorted_edits.ensureTotalCapacity(allocator, combined.items.len);
        for (combined.items) |entry| {
            const source_text_model = if (entry.input == .input1)
                self.input1_text_model
            else
                self.input2_text_model;
            var text = try source_text_model.getValueInRange(entry.mapping.output_range, null);
            defer text.deinit();
            sorted_edits.appendAssumeCapacity(try RangeEdit.init(allocator, entry.mapping.input_range, text.items));
        }

        return editsToLineRangeEdit(allocator, self.base_range, sorted_edits.items, self.base_text_model);
    }

    fn dumbCombineInputs(self: *Self, first_input: InputNumber) !?LineRangeEdit {
        const cache = if (first_input == .input1)
            &self.dumb_input1_line_range_edit
        else
            &self.dumb_input2_line_range_edit;
        if (cache.initialized) {
            return cache.get();
        }

        const allocator = self.base_text_model.getAllocator();
        const input1_lines = try self.input1_range.getLines(allocator, self.input1_text_model);
        defer MergeEditorLineRange.freeLines(allocator, input1_lines);
        const input2_lines = try self.input2_range.getLines(allocator, self.input2_text_model);
        defer MergeEditorLineRange.freeLines(allocator, input2_lines);

        var all_lines: std.ArrayList([]const u8) = .empty;
        defer all_lines.deinit(allocator);
        try all_lines.ensureTotalCapacity(allocator, input1_lines.len + input2_lines.len);
        const first_lines = if (first_input == .input1) input1_lines else input2_lines;
        const second_lines = if (first_input == .input1) input2_lines else input1_lines;
        for (first_lines) |line| all_lines.appendAssumeCapacity(line);
        for (second_lines) |line| all_lines.appendAssumeCapacity(line);

        const result = try LineRangeEdit.init(allocator, self.base_range, all_lines.items);
        cache.set(result);
        return cache.get();
    }
};

fn combinedMappingLessThan(a: ModifiedBaseRange.CombinedMapping, b: ModifiedBaseRange.CombinedMapping, first_input: InputNumber) bool {
    const start_order = range_module.compareRangesUsingStarts(&a.mapping.input_range, &b.mapping.input_range);
    if (start_order != 0) return start_order < 0;
    const a_rank: u8 = if (a.input == first_input) 0 else 1;
    const b_rank: u8 = if (b.input == first_input) 0 else 1;
    return a_rank < b_rank;
}

fn lineEditsEqual(
    allocator: Allocator,
    left: []const DetailedLineRangeMapping,
    right: []const DetailedLineRangeMapping,
) !bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| {
        const left_edit = try a.getLineEdit(allocator);
        defer left_edit.deinit(allocator);
        const right_edit = try b.getLineEdit(allocator);
        defer right_edit.deinit(allocator);
        if (!left_edit.equals(right_edit)) return false;
    }
    return true;
}

fn editsToLineRangeEdit(
    allocator: Allocator,
    range: MergeEditorLineRange,
    sorted_edits: []const RangeEdit,
    text_model: *TextModel,
) !?LineRangeEdit {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    const starts_line_before = range.startLineNumber > 1;
    var current_position = if (starts_line_before)
        Position.init(range.startLineNumber - 1, text_model.getLineMaxColumn(range.startLineNumber - 1))
    else
        Position.init(range.startLineNumber, 1);

    for (sorted_edits) |edit| {
        const diff_start = edit.range.getStartPosition();
        if (!current_position.isBeforeOrEqual(diff_start)) {
            return null;
        }
        var original_text = try text_model.getValueInRange(Range.fromPositions(current_position, diff_start), null);
        defer original_text.deinit();
        try text.appendSlice(allocator, original_text.items);
        if (diff_start.lineNumber > text_model.getLineCount()) {
            // getValueInRange doesn't include this virtual line break, as the
            // document ends the line before. endsLineAfter will be false.
            try text.append(allocator, '\n');
        }
        try text.appendSlice(allocator, edit.new_text);
        current_position = edit.range.getEndPosition();
    }

    const ends_line_after = range.endLineNumberExclusive <= text_model.getLineCount();
    const end = if (ends_line_after)
        Position.init(range.endLineNumberExclusive, 1)
    else
        Position.init(range.endLineNumberExclusive - 1, MAX_SAFE_SMALL_INTEGER);
    var original_text = try text_model.getValueInRange(Range.fromPositions(current_position, end), null);
    defer original_text.deinit();
    try text.appendSlice(allocator, original_text.items);

    var lines = try strings.splitLines(allocator, text.items);
    defer lines.deinit(allocator);

    var begin: usize = 0;
    var end_exclusive: usize = lines.items.len;
    if (starts_line_before) {
        if (begin >= end_exclusive or lines.items[begin].len != 0) {
            return null;
        }
        begin += 1;
    }
    if (ends_line_after) {
        if (begin >= end_exclusive or lines.items[end_exclusive - 1].len != 0) {
            return null;
        }
        end_exclusive -= 1;
    }
    return try LineRangeEdit.init(allocator, range, lines.items[begin..end_exclusive]);
}

test "ModifiedBaseRangeState: transitions match upstream" {
    const base = ModifiedBaseRangeState.base;
    try std.testing.expectEqual(ModifiedBaseRangeStateKind.base, base.kind);
    try std.testing.expect(base.equals(base));
    try std.testing.expect(!base.equals(ModifiedBaseRangeState.unrecognized));

    const input1 = base.withInputValue(.input1, true, false);
    try std.testing.expectEqual(ModifiedBaseRangeStateKind.input1, input1.kind);
    try std.testing.expect(input1.includesInput1());
    try std.testing.expect(!input1.includesInput2());
    try std.testing.expect(input1.equals(input1.toggle(.input1).toggle(.input1).swap().swap()));

    const both = input1.withInputValue(.input2, true, true);
    try std.testing.expectEqual(ModifiedBaseRangeStateKind.both, both.kind);
    try std.testing.expectEqual(InputNumber.input1, both.first_input);
    try std.testing.expect(both.smart_combination);
    try std.testing.expectEqual(InputState.first, both.getInput(.input1));
    try std.testing.expectEqual(InputState.second, both.getInput(.input2));
    try std.testing.expectEqual(ModifiedBaseRangeStateKind.input2, both.toggle(.input1).kind);

    const other = input1.withInputValue(.input2, true, true).swap();
    try std.testing.expectEqual(InputNumber.input2, other.first_input);
    try std.testing.expect(other.smart_combination);

    var buffer: [32]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    try both.toString(&writer);
    try std.testing.expectEqualStrings("2✓", writer.buffered());

    var buffer2: [32]u8 = undefined;
    var writer2 = Io.Writer.fixed(&buffer2);
    try ModifiedBaseRangeState.unrecognized.toString(&writer2);
    try std.testing.expectEqualStrings("unrecognized", writer2.buffered());
}
