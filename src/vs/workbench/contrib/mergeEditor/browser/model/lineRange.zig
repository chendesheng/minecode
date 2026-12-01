// Port of `src/vs/workbench/contrib/mergeEditor/browser/model/lineRange.ts`.
//
// Adaptation: upstream's `MergeEditorLineRange extends LineRange`. Zig has no
// subclassing, so this is a value type with the same fields and methods plus
// explicit `toLineRange`/`fromLineRange` conversions. Signed deltas stay
// `isize` like upstream's numbers; arithmetic on line numbers clamps at zero
// and at `MAX_SAFE_SMALL_INTEGER` (`offsetClamped`) instead of producing
// negative values that the unsigned editor `LineRange` cannot represent.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const LineRange = @import("../../../../../editor/common/core/ranges/lineRange.zig").LineRange;
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const TextModel = @import("../../../../../editor/common/model/textModel.zig").TextModel;
const offsetClamped = @import("../../../../../base/common/numbers.zig").offsetClamped;

/// Upstream `Constants.MAX_SAFE_SMALL_INTEGER` (`1 << 30`).
pub const MAX_SAFE_SMALL_INTEGER: usize = 1 << 30;

/// Upstream `Number.MAX_SAFE_INTEGER` (`2^53 - 1`).
pub const MAX_SAFE_INTEGER: usize = (1 << 53) - 1;

/// TODO: Deprecate in favor of LineRange!
pub const MergeEditorLineRange = struct {
    startLineNumber: usize,
    endLineNumberExclusive: usize,

    const Self = @This();

    pub fn fromLineNumbers(start_line_number: usize, end_exclusive_line_number: usize) Self {
        return fromLength(start_line_number, end_exclusive_line_number -| start_line_number);
    }

    pub fn fromLength(start_line_number: usize, length_: usize) Self {
        return .{
            .startLineNumber = start_line_number,
            .endLineNumberExclusive = start_line_number +| length_,
        };
    }

    pub fn fromLineRange(line_range: LineRange) Self {
        return .{
            .startLineNumber = line_range.startLineNumber,
            .endLineNumberExclusive = line_range.endLineNumberExclusive,
        };
    }

    pub fn toLineRange(self: Self) LineRange {
        return LineRange.init(self.startLineNumber, self.endLineNumberExclusive);
    }

    /// Upstream `join` override.
    pub fn join(self: Self, other: Self) Self {
        return fromLineNumbers(
            @min(self.startLineNumber, other.startLineNumber),
            @max(self.endLineNumberExclusive, other.endLineNumberExclusive),
        );
    }

    pub fn isAfter(self: Self, range: Self) bool {
        return self.startLineNumber >= range.endLineNumberExclusive;
    }

    pub fn isBefore(self: Self, range: Self) bool {
        return range.startLineNumber >= self.endLineNumberExclusive;
    }

    /// Upstream `delta(lineDelta)`, which moves only the start line.
    pub fn delta(self: Self, line_delta: isize) Self {
        return fromLength(offsetClamped(self.startLineNumber, line_delta, MAX_SAFE_SMALL_INTEGER), self.length());
    }

    pub fn deltaEnd(self: Self, delta_amount: isize) Self {
        return fromLength(
            self.startLineNumber,
            offsetClamped(self.length(), delta_amount, MAX_SAFE_SMALL_INTEGER),
        );
    }

    pub fn deltaStart(self: Self, line_delta: isize) Self {
        return fromLength(
            offsetClamped(self.startLineNumber, line_delta, MAX_SAFE_SMALL_INTEGER),
            offsetClamped(self.length(), -line_delta, MAX_SAFE_SMALL_INTEGER),
        );
    }

    /// Returns owned copies of every line in the range. The caller frees each
    /// line and the returned slice (see `freeLines`).
    pub fn getLines(self: Self, allocator: Allocator, model: *TextModel) ![][]u8 {
        const count = self.length();
        const result = try allocator.alloc([]u8, count);
        errdefer allocator.free(result);
        var initialized: usize = 0;
        errdefer for (result[0..initialized]) |line| allocator.free(line);

        for (0..count) |i| {
            var content = try model.getLineContent(self.startLineNumber + i);
            defer content.deinit();
            result[i] = try allocator.dupe(u8, content.items);
            initialized += 1;
        }
        return result;
    }

    pub fn freeLines(allocator: Allocator, lines: [][]u8) void {
        for (lines) |line| allocator.free(line);
        allocator.free(lines);
    }

    pub fn toInclusiveRangeOrEmpty(self: Self) Range {
        if (self.isEmpty()) {
            return Range.init(self.startLineNumber, 1, self.startLineNumber, 1);
        }
        return Range.init(
            self.startLineNumber,
            1,
            self.endLineNumberExclusive - 1,
            MAX_SAFE_SMALL_INTEGER,
        );
    }

    /// Inherited `LineRange` members used by the model layer.
    pub fn contains(self: Self, line_number: usize) bool {
        return self.startLineNumber <= line_number and line_number < self.endLineNumberExclusive;
    }

    pub fn containsRange(self: Self, range: Self) bool {
        return self.startLineNumber <= range.startLineNumber and
            range.endLineNumberExclusive <= self.endLineNumberExclusive;
    }

    pub fn isEmpty(self: Self) bool {
        return self.startLineNumber == self.endLineNumberExclusive;
    }

    pub fn length(self: Self) usize {
        return self.endLineNumberExclusive - self.startLineNumber;
    }

    pub fn intersectsStrict(self: Self, other: Self) bool {
        return self.startLineNumber < other.endLineNumberExclusive and
            other.startLineNumber < self.endLineNumberExclusive;
    }

    pub fn intersectsOrTouches(self: Self, other: Self) bool {
        return self.startLineNumber <= other.endLineNumberExclusive and
            other.startLineNumber <= self.endLineNumberExclusive;
    }

    pub fn equals(self: Self, other: Self) bool {
        return self.startLineNumber == other.startLineNumber and
            self.endLineNumberExclusive == other.endLineNumberExclusive;
    }

    /// Upstream `LineRange.compareByStart`.
    pub fn compareByStart(a: Self, b: Self) isize {
        return @as(isize, @intCast(a.startLineNumber)) - @as(isize, @intCast(b.startLineNumber));
    }

    // @deprecated Using this function is discouraged because it might lead to bugs:
    // the end position is not guaranteed to be a valid position!
    pub fn toExclusiveRange(self: Self) Range {
        return Range.init(self.startLineNumber, 1, self.endLineNumberExclusive, 1);
    }

    pub fn toString(self: Self, writer: *Io.Writer) !void {
        try writer.print("[{d},{d})", .{ self.startLineNumber, self.endLineNumberExclusive });
    }
};

test "MergeEditorLineRange: conversions and inherited operations" {
    const range = MergeEditorLineRange.fromLineNumbers(2, 5);
    try std.testing.expectEqual(@as(usize, 3), range.length());
    try std.testing.expect(range.contains(2));
    try std.testing.expect(!range.contains(5));
    try std.testing.expect(range.containsRange(MergeEditorLineRange.fromLineNumbers(3, 4)));
    try std.testing.expect(range.intersectsOrTouches(MergeEditorLineRange.fromLineNumbers(5, 7)));
    try std.testing.expect(!range.intersectsStrict(MergeEditorLineRange.fromLineNumbers(5, 7)));
    try std.testing.expect(range.isBefore(MergeEditorLineRange.fromLineNumbers(5, 7)));
    try std.testing.expectEqual(LineRange.init(2, 5), range.toLineRange());
    try std.testing.expectEqual(range, MergeEditorLineRange.fromLineRange(range.toLineRange()));
    try std.testing.expectEqual(Range.init(2, 1, 4, MAX_SAFE_SMALL_INTEGER), range.toInclusiveRangeOrEmpty());
    try std.testing.expectEqual(
        Range.init(3, 1, 3, 1),
        MergeEditorLineRange.fromLength(3, 0).toInclusiveRangeOrEmpty(),
    );
}

test "MergeEditorLineRange: joins and signed deltas" {
    try std.testing.expectEqual(
        MergeEditorLineRange.fromLineNumbers(1, 7),
        MergeEditorLineRange.fromLineNumbers(1, 3).join(MergeEditorLineRange.fromLineNumbers(2, 7)),
    );
    try std.testing.expectEqual(
        MergeEditorLineRange.fromLineNumbers(2, 4),
        MergeEditorLineRange.fromLineNumbers(3, 5).delta(-1),
    );
    try std.testing.expectEqual(
        MergeEditorLineRange.fromLineNumbers(3, 6),
        MergeEditorLineRange.fromLineNumbers(3, 5).deltaEnd(1),
    );
    try std.testing.expectEqual(
        MergeEditorLineRange.fromLineNumbers(2, 4),
        MergeEditorLineRange.fromLineNumbers(3, 4).deltaStart(-1),
    );
    // Line 1 clamps like the JS line numbers do not go below zero.
    try std.testing.expectEqual(
        MergeEditorLineRange.fromLineNumbers(0, 1),
        MergeEditorLineRange.fromLineNumbers(1, 1).deltaStart(-1),
    );
}
