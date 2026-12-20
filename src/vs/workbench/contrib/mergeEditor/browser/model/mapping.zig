// Port of `src/vs/workbench/contrib/mergeEditor/browser/model/mapping.ts`.
//
// Adaptation: upstream strings and objects are garbage collected; Zig values
// borrow the arrays that own them. `DetailedLineRangeMapping.range_mappings` is
// `null` when the diff computer did not compute inner changes, mirroring the
// upstream constructor that installs a default single mapping; consumers use
// `getRangeMappings`/`defaultRangeMapping` to read the effective list without
// allocating. Arrays returned by `MappingAlignment.compute`,
// `DocumentLineRangeMap.betweenOutputs` and `reverse` are owned by the caller
// and released with the matching `deinit`.
//
// Upstream `assertFn` reports diagnostics through the global error handler,
// which this port does not have; the adjacency checks are therefore not
// evaluated here (the behavior they guard is unchanged).
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const Position = @import("../../../../../editor/common/core/position.zig").Position;
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const TextModel = @import("../../../../../editor/common/model/textModel.zig").TextModel;
const LineRangeEdit = @import("./editing.zig").LineRangeEdit;
const MergeEditorLineRange = @import("./lineRange.zig").MergeEditorLineRange;
const range_utils = @import("./rangeUtils.zig");

/// Represents a mapping of an input line range to an output line range.
pub const LineRangeMapping = struct {
    input_range: MergeEditorLineRange,
    output_range: MergeEditorLineRange,

    const Self = @This();

    pub fn joinAll(mappings: []const Self) ?Self {
        if (mappings.len == 0) return null;
        var result = mappings[0];
        for (mappings[1..]) |mapping| {
            result = result.join(mapping);
        }
        return result;
    }

    pub fn join(self: Self, other: Self) Self {
        return .{
            .input_range = self.input_range.join(other.input_range),
            .output_range = self.output_range.join(other.output_range),
        };
    }

    pub fn extendInputRange(self: Self, extended_input_range: MergeEditorLineRange) !Self {
        if (!extended_input_range.containsRange(self.input_range)) {
            return error.BugIndicatingError;
        }

        const start_delta = @as(isize, @intCast(extended_input_range.startLineNumber)) -
            @as(isize, @intCast(self.input_range.startLineNumber));
        const end_delta = @as(isize, @intCast(extended_input_range.endLineNumberExclusive)) -
            @as(isize, @intCast(self.input_range.endLineNumberExclusive));
        return .{
            .input_range = extended_input_range,
            .output_range = MergeEditorLineRange.fromLength(
                @intCast(@as(isize, @intCast(self.output_range.startLineNumber)) + start_delta),
                @intCast(@as(isize, @intCast(self.output_range.length())) - start_delta + end_delta),
            ),
        };
    }

    /// `outputRange.endLineNumberExclusive - inputRange.endLineNumberExclusive`.
    pub fn resultingDeltaFromOriginalToModified(self: Self) isize {
        return @as(isize, @intCast(self.output_range.endLineNumberExclusive)) -
            @as(isize, @intCast(self.input_range.endLineNumberExclusive));
    }

    pub fn addOutputLineDelta(self: Self, delta: isize) Self {
        return .{
            .input_range = self.input_range,
            .output_range = self.output_range.delta(delta),
        };
    }

    pub fn addInputLineDelta(self: Self, delta: isize) Self {
        return .{
            .input_range = self.input_range.delta(delta),
            .output_range = self.output_range,
        };
    }

    pub fn reverse(self: Self) Self {
        return .{ .input_range = self.output_range, .output_range = self.input_range };
    }

    pub fn toString(self: Self, writer: *Io.Writer) !void {
        try self.input_range.toString(writer);
        try writer.writeAll(" -> ");
        try self.output_range.toString(writer);
    }
};

/// Represents a total monotonous mapping of line ranges in one document to
/// another document.
pub const DocumentLineRangeMap = struct {
    /// The line range mappings that define this document mapping.
    /// The space between two input ranges must equal the space between two
    /// output ranges. These holes act as dense sequence of 1:1 line mappings.
    line_range_mappings: []const LineRangeMapping,
    input_line_count: isize,
    owns_mappings: bool,

    const Self = @This();

    pub fn init(line_range_mappings: []const LineRangeMapping, input_line_count: isize) Self {
        return .{
            .line_range_mappings = line_range_mappings,
            .input_line_count = input_line_count,
            .owns_mappings = false,
        };
    }

    pub fn initOwned(line_range_mappings: []LineRangeMapping, input_line_count: isize) Self {
        return .{
            .line_range_mappings = line_range_mappings,
            .input_line_count = input_line_count,
            .owns_mappings = true,
        };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        if (self.owns_mappings) {
            allocator.free(@constCast(self.line_range_mappings));
            self.owns_mappings = false;
        }
        self.line_range_mappings = &.{};
    }

    pub fn betweenOutputs(
        allocator: Allocator,
        input_to_output1: []const LineRangeMapping,
        input_to_output2: []const LineRangeMapping,
        input_line_count: isize,
    ) !Self {
        const alignments = try MappingAlignment(LineRangeMapping).compute(allocator, input_to_output1, input_to_output2);
        defer MappingAlignment(LineRangeMapping).deinitAll(allocator, alignments);

        const mappings = try allocator.alloc(LineRangeMapping, alignments.len);
        for (alignments, 0..) |alignment, i| {
            mappings[i] = .{
                .input_range = alignment.output1_range,
                .output_range = alignment.output2_range,
            };
        }
        return initOwned(mappings, input_line_count);
    }

    pub fn project(self: Self, line_number: usize) LineRangeMapping {
        var last_before: ?LineRangeMapping = null;
        var i = self.line_range_mappings.len;
        while (i > 0) {
            i -= 1;
            const candidate = self.line_range_mappings[i];
            if (candidate.input_range.startLineNumber <= line_number) {
                last_before = candidate;
                break;
            }
        }

        if (last_before) |mapping| {
            if (mapping.input_range.contains(line_number)) {
                return mapping;
            }
            const containing_range = MergeEditorLineRange.fromLength(line_number, 1);
            const mapped_line_number: usize = @intCast(@max(
                0,
                @as(isize, @intCast(line_number)) +
                    @as(isize, @intCast(mapping.output_range.endLineNumberExclusive)) -
                    @as(isize, @intCast(mapping.input_range.endLineNumberExclusive)),
            ));
            const mapped_range = MergeEditorLineRange.fromLength(mapped_line_number, 1);
            return .{ .input_range = containing_range, .output_range = mapped_range };
        }

        return .{
            .input_range = MergeEditorLineRange.fromLength(line_number, 1),
            .output_range = MergeEditorLineRange.fromLength(line_number, 1),
        };
    }

    pub fn outputLineCount(self: Self) isize {
        if (self.line_range_mappings.len == 0) {
            return self.input_line_count;
        }
        const last = self.line_range_mappings[self.line_range_mappings.len - 1];
        return self.input_line_count + last.resultingDeltaFromOriginalToModified();
    }

    pub fn reverse(self: Self, allocator: Allocator) !Self {
        const mappings = try allocator.alloc(LineRangeMapping, self.line_range_mappings.len);
        for (self.line_range_mappings, 0..) |mapping, i| {
            mappings[i] = mapping.reverse();
        }
        return initOwned(mappings, self.outputLineCount());
    }
};

/// Aligns two mappings with a common input range.
pub fn MappingAlignment(comptime T: type) type {
    return struct {
        input_range: MergeEditorLineRange,
        output1_range: MergeEditorLineRange,
        output1_line_mappings: []T,
        output2_range: MergeEditorLineRange,
        output2_line_mappings: []T,

        const Self = @This();

        const Combined = struct {
            source: u8,
            diff: *const T,
        };

        pub fn compute(
            allocator: Allocator,
            from_input_to_output1: []const T,
            from_input_to_output2: []const T,
        ) ![]Self {
            var combined: ArrayList(Combined) = .empty;
            defer combined.deinit(allocator);
            try combined.ensureTotalCapacity(allocator, from_input_to_output1.len + from_input_to_output2.len);
            for (from_input_to_output1) |*diff| {
                combined.appendAssumeCapacity(.{ .source = 0, .diff = diff });
            }
            for (from_input_to_output2) |*diff| {
                combined.appendAssumeCapacity(.{ .source = 1, .diff = diff });
            }

            // Stable sort by input start line, like the upstream comparator
            // (input 1 before input 2 on ties).
            var i: usize = 1;
            while (i < combined.items.len) : (i += 1) {
                const item = combined.items[i];
                var j = i;
                while (j > 0 and combined.items[j - 1].diff.input_range.startLineNumber > item.diff.input_range.startLineNumber) {
                    combined.items[j] = combined.items[j - 1];
                    j -= 1;
                }
                combined.items[j] = item;
            }

            var current_diffs = [2]std.ArrayList(T){ .empty, .empty };
            defer {
                current_diffs[0].deinit(allocator);
                current_diffs[1].deinit(allocator);
            }
            var delta_from_base_to_input = [2]isize{ 0, 0 };
            var alignments: std.ArrayList(Self) = .empty;
            errdefer {
                for (alignments.items) |*alignment| alignment.deinit(allocator);
                alignments.deinit(allocator);
            }

            var current_input_range: ?MergeEditorLineRange = null;
            for (combined.items) |item| {
                const diff_input_range = item.diff.input_range;
                if (current_input_range) |input_range| {
                    if (!input_range.intersectsOrTouches(diff_input_range)) {
                        try pushAndReset(allocator, &alignments, &current_diffs, delta_from_base_to_input, input_range);
                        current_input_range = null;
                    }
                }
                delta_from_base_to_input[item.source] = item.diff.resultingDeltaFromOriginalToModified();
                current_input_range = if (current_input_range) |input_range| input_range.join(diff_input_range) else diff_input_range;
                try current_diffs[item.source].append(allocator, item.diff.*);
            }
            if (current_input_range) |input_range| {
                try pushAndReset(allocator, &alignments, &current_diffs, delta_from_base_to_input, input_range);
            }

            return alignments.toOwnedSlice(allocator);
        }

        fn joinRanges(mappings: []const T) ?LineRangeMapping {
            if (mappings.len == 0) return null;
            var result = LineRangeMapping{
                .input_range = mappings[0].input_range,
                .output_range = mappings[0].output_range,
            };
            for (mappings[1..]) |mapping| {
                result = result.join(.{
                    .input_range = mapping.input_range,
                    .output_range = mapping.output_range,
                });
            }
            return result;
        }

        fn pushAndReset(
            allocator: Allocator,
            alignments: *std.ArrayList(Self),
            current_diffs: *[2]std.ArrayList(T),
            delta_from_base_to_input: [2]isize,
            input_range: MergeEditorLineRange,
        ) !void {
            const joined1 = joinRanges(current_diffs[0].items) orelse LineRangeMapping{
                .input_range = input_range,
                .output_range = input_range.delta(delta_from_base_to_input[0]),
            };
            const joined2 = joinRanges(current_diffs[1].items) orelse LineRangeMapping{
                .input_range = input_range,
                .output_range = input_range.delta(delta_from_base_to_input[1]),
            };
            const mapping1 = try joined1.extendInputRange(input_range);
            const mapping2 = try joined2.extendInputRange(input_range);

            const output1 = try current_diffs[0].toOwnedSlice(allocator);
            errdefer allocator.free(output1);
            const output2 = try current_diffs[1].toOwnedSlice(allocator);
            errdefer allocator.free(output2);

            try alignments.append(allocator, .{
                .input_range = input_range,
                .output1_range = mapping1.output_range,
                .output1_line_mappings = output1,
                .output2_range = mapping2.output_range,
                .output2_line_mappings = output2,
            });
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            allocator.free(self.output1_line_mappings);
            allocator.free(self.output2_line_mappings);
            self.output1_line_mappings = &.{};
            self.output2_line_mappings = &.{};
        }

        pub fn deinitAll(allocator: Allocator, alignments: []Self) void {
            for (alignments) |*alignment| alignment.deinit(allocator);
            allocator.free(alignments);
        }

        pub fn toString(self: Self, writer: *Io.Writer) !void {
            try self.output1_range.toString(writer);
            try writer.writeAll(" <- ");
            try self.input_range.toString(writer);
            try writer.writeAll(" -> ");
            try self.output2_range.toString(writer);
        }
    };
}

/// A line range mapping with inner range mappings.
pub const DetailedLineRangeMapping = struct {
    input_range: MergeEditorLineRange,
    output_range: MergeEditorLineRange,
    input_text_model: *TextModel,
    output_text_model: *TextModel,
    /// `null` mirrors the upstream constructor default: one mapping from
    /// `inputRange.toExclusiveRange()` to `outputRange.toExclusiveRange()`.
    range_mappings: ?[]const RangeMapping,

    const Self = @This();

    pub fn init(
        input_range: MergeEditorLineRange,
        input_text_model: *TextModel,
        output_range: MergeEditorLineRange,
        output_text_model: *TextModel,
        range_mappings: ?[]const RangeMapping,
    ) Self {
        return .{
            .input_range = input_range,
            .output_range = output_range,
            .input_text_model = input_text_model,
            .output_text_model = output_text_model,
            .range_mappings = range_mappings,
        };
    }

    pub fn joinAll(mappings: []const Self) ?Self {
        if (mappings.len == 0) return null;
        var result = mappings[0];
        for (mappings[1..]) |mapping| {
            result = result.join(mapping);
        }
        return result;
    }

    pub fn join(self: Self, other: Self) Self {
        return init(
            self.input_range.join(other.input_range),
            self.input_text_model,
            self.output_range.join(other.output_range),
            self.output_text_model,
            null,
        );
    }

    pub fn resultingDeltaFromOriginalToModified(self: Self) isize {
        return @as(isize, @intCast(self.output_range.endLineNumberExclusive)) -
            @as(isize, @intCast(self.input_range.endLineNumberExclusive));
    }

    pub fn defaultRangeMapping(self: Self) RangeMapping {
        return .{
            .input_range = self.input_range.toExclusiveRange(),
            .output_range = self.output_range.toExclusiveRange(),
        };
    }

    /// The effective inner mappings: the computed list or the upstream default.
    pub fn getRangeMappings(self: Self, buffer: *[1]RangeMapping) []const RangeMapping {
        if (self.range_mappings) |mappings| return mappings;
        buffer[0] = self.defaultRangeMapping();
        return buffer[0..1];
    }

    pub fn addOutputLineDelta(self: Self, allocator: Allocator, delta: isize) !Self {
        var mappings: ?[]RangeMapping = null;
        if (self.range_mappings) |inner| {
            const shifted = try allocator.alloc(RangeMapping, inner.len);
            for (inner, 0..) |mapping, i| {
                shifted[i] = mapping.addOutputLineDelta(delta);
            }
            mappings = shifted;
        }
        return init(
            self.input_range,
            self.input_text_model,
            self.output_range.delta(delta),
            self.output_text_model,
            mappings,
        );
    }

    pub fn addInputLineDelta(self: Self, allocator: Allocator, delta: isize) !Self {
        var mappings: ?[]RangeMapping = null;
        if (self.range_mappings) |inner| {
            const shifted = try allocator.alloc(RangeMapping, inner.len);
            for (inner, 0..) |mapping, i| {
                shifted[i] = mapping.addInputLineDelta(delta);
            }
            mappings = shifted;
        }
        return init(
            self.input_range.delta(delta),
            self.input_text_model,
            self.output_range,
            self.output_text_model,
            mappings,
        );
    }

    /// Copies a diff so its inner mapping array can outlive the source list.
    pub fn clone(self: Self, allocator: Allocator) !Self {
        const inner = if (self.range_mappings) |mappings|
            try allocator.dupe(RangeMapping, mappings)
        else
            null;
        return init(
            self.input_range,
            self.input_text_model,
            self.output_range,
            self.output_text_model,
            inner,
        );
    }

    pub fn getLineEdit(self: Self, allocator: Allocator) !LineRangeEdit {
        const lines = try self.output_range.getLines(allocator, self.output_text_model);
        defer MergeEditorLineRange.freeLines(allocator, lines);
        return LineRangeEdit.init(allocator, self.input_range, lines);
    }

    pub fn getReverseLineEdit(self: Self, allocator: Allocator) !LineRangeEdit {
        const lines = try self.input_range.getLines(allocator, self.input_text_model);
        defer MergeEditorLineRange.freeLines(allocator, lines);
        return LineRangeEdit.init(allocator, self.output_range, lines);
    }

    pub fn toString(self: Self, writer: *Io.Writer) !void {
        try self.input_range.toString(writer);
        try writer.writeAll(" -> ");
        try self.output_range.toString(writer);
    }
};

/// Represents a mapping of an input range to an output range.
pub const RangeMapping = struct {
    input_range: Range,
    output_range: Range,

    const Self = @This();

    pub fn fromLineRangeMapping(mapping: LineRangeMapping) Self {
        return .{
            .input_range = mapping.input_range.toExclusiveRange(),
            .output_range = mapping.output_range.toExclusiveRange(),
        };
    }

    pub fn addOutputLineDelta(self: Self, delta_lines: isize) Self {
        return .{
            .input_range = self.input_range,
            .output_range = self.output_range.deltaSigned(delta_lines),
        };
    }

    pub fn addInputLineDelta(self: Self, delta_lines: isize) Self {
        return .{
            .input_range = self.input_range.deltaSigned(delta_lines),
            .output_range = self.output_range,
        };
    }

    pub fn reverse(self: Self) Self {
        return .{ .input_range = self.output_range, .output_range = self.input_range };
    }

    pub fn equals(self: Self, other: Self) bool {
        return Range.equalsRange(self.input_range, other.input_range) and
            Range.equalsRange(self.output_range, other.output_range);
    }

    pub fn toString(self: Self, writer: *Io.Writer) !void {
        try writer.print(
            "[{d}:{d}, {d}:{d}) -> [{d}:{d}, {d}:{d})",
            .{
                self.input_range.startLineNumber,  self.input_range.startColumn,
                self.input_range.endLineNumber,    self.input_range.endColumn,
                self.output_range.startLineNumber, self.output_range.startColumn,
                self.output_range.endLineNumber,   self.output_range.endColumn,
            },
        );
    }
};

/// Represents a total monotonous mapping of ranges in one document to another
/// document.
pub const DocumentRangeMap = struct {
    /// The range mappings that define this document mapping. Can have holes.
    range_mappings: []const RangeMapping,
    input_line_count: isize,
    owns_mappings: bool,

    const Self = @This();

    pub fn init(range_mappings: []const RangeMapping, input_line_count: isize) Self {
        return .{
            .range_mappings = range_mappings,
            .input_line_count = input_line_count,
            .owns_mappings = false,
        };
    }

    pub fn initOwned(range_mappings: []RangeMapping, input_line_count: isize) Self {
        return .{
            .range_mappings = range_mappings,
            .input_line_count = input_line_count,
            .owns_mappings = true,
        };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        if (self.owns_mappings) {
            allocator.free(@constCast(self.range_mappings));
            self.owns_mappings = false;
        }
        self.range_mappings = &.{};
    }

    pub fn project(self: Self, position: Position) RangeMapping {
        var last_before: ?RangeMapping = null;
        var i = self.range_mappings.len;
        while (i > 0) {
            i -= 1;
            const candidate = self.range_mappings[i];
            const start_position = candidate.input_range.getStartPosition();
            if (start_position.isBeforeOrEqual(position)) {
                last_before = candidate;
                break;
            }
        }

        if (last_before) |mapping| {
            if (range_utils.rangeContainsPosition(mapping.input_range, position)) {
                return mapping;
            }

            const dist = range_utils.lengthBetweenPositions(mapping.input_range.getEndPosition(), position);
            const output_pos = range_utils.addLength(mapping.output_range.getEndPosition(), dist);
            return .{
                .input_range = Range.fromPositions(position, position),
                .output_range = Range.fromPositions(output_pos, output_pos),
            };
        }

        return .{
            .input_range = Range.fromPositions(position, position),
            .output_range = Range.fromPositions(position, position),
        };
    }

    pub fn projectRange(self: Self, range_value: Range) RangeMapping {
        const start = self.project(range_value.getStartPosition());
        const end = self.project(range_value.getEndPosition());
        return .{
            .input_range = Range.plusRange(&start.input_range, &end.input_range),
            .output_range = Range.plusRange(&start.output_range, &end.output_range),
        };
    }

    pub fn outputLineCount(self: Self) isize {
        if (self.range_mappings.len == 0) {
            return self.input_line_count;
        }
        const last = self.range_mappings[self.range_mappings.len - 1];
        return self.input_line_count +
            @as(isize, @intCast(last.output_range.endLineNumber)) -
            @as(isize, @intCast(last.input_range.endLineNumber));
    }

    pub fn reverse(self: Self, allocator: Allocator) !Self {
        const mappings = try allocator.alloc(RangeMapping, self.range_mappings.len);
        for (self.range_mappings, 0..) |mapping, i| {
            mappings[i] = mapping.reverse();
        }
        return initOwned(mappings, self.outputLineCount());
    }
};

/// Frees the inner range mapping arrays owned by a diff list.
pub fn freeRangeMappings(allocator: Allocator, mappings: ?[]const RangeMapping) void {
    if (mappings) |inner| allocator.free(@constCast(inner));
}

test "LineRangeMapping: extend, deltas and reverse" {
    const mapping = LineRangeMapping{
        .input_range = MergeEditorLineRange.fromLineNumbers(2, 4),
        .output_range = MergeEditorLineRange.fromLineNumbers(3, 6),
    };
    try std.testing.expectEqual(@as(isize, 2), mapping.resultingDeltaFromOriginalToModified());
    const extended = try mapping.extendInputRange(MergeEditorLineRange.fromLineNumbers(1, 5));
    try std.testing.expectEqual(MergeEditorLineRange.fromLineNumbers(1, 5), extended.input_range);
    try std.testing.expectEqual(MergeEditorLineRange.fromLineNumbers(2, 7), extended.output_range);
    try std.testing.expectEqual(
        MergeEditorLineRange.fromLineNumbers(4, 7),
        mapping.addOutputLineDelta(1).output_range,
    );
    try std.testing.expectEqual(
        MergeEditorLineRange.fromLineNumbers(3, 6),
        mapping.reverse().input_range,
    );
    try std.testing.expectError(
        error.BugIndicatingError,
        mapping.extendInputRange(MergeEditorLineRange.fromLineNumbers(3, 4)),
    );
}

test "DocumentLineRangeMap: project and output count" {
    const mappings = [_]LineRangeMapping{
        .{
            .input_range = MergeEditorLineRange.fromLineNumbers(2, 2),
            .output_range = MergeEditorLineRange.fromLineNumbers(2, 3),
        },
    };
    const map = DocumentLineRangeMap.init(&mappings, 5);
    try std.testing.expectEqual(@as(isize, 6), map.outputLineCount());
    try std.testing.expectEqual(MergeEditorLineRange.fromLineNumbers(1, 2), map.project(1).input_range);
    try std.testing.expectEqual(MergeEditorLineRange.fromLineNumbers(5, 6), map.project(4).output_range);
}

test "DocumentRangeMap: project and reverse" {
    const mappings = [_]RangeMapping{.{
        .input_range = Range.init(2, 1, 3, 1),
        .output_range = Range.init(2, 1, 4, 1),
    }};
    const map = DocumentRangeMap.init(&mappings, 4);
    const projected = map.project(Position.init(2, 2));
    try std.testing.expectEqual(Range.init(2, 1, 3, 1), projected.input_range);
    try std.testing.expectEqual(Range.init(2, 1, 4, 1), projected.output_range);

    var reversed = try map.reverse(std.testing.allocator);
    defer reversed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(isize, 5), reversed.input_line_count);
}

/// Releases a diff list produced by the merge diff computer: each inner
/// `RangeMapping` array and the outer slice.
pub fn deinitDetailedDiffs(allocator: Allocator, diffs: []DetailedLineRangeMapping) void {
    for (diffs) |diff| freeRangeMappings(allocator, diff.range_mappings);
    allocator.free(diffs);
}
