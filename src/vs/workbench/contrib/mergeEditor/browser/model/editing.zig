// Port of `src/vs/workbench/contrib/mergeEditor/browser/model/editing.ts`.
//
// Adaptation: upstream strings are immutable and garbage collected. Zig uses
// owned `[]const u8` slices, so `LineRangeEdit`/`RangeEdit` copy their text on
// construction and expose `deinit`. `initBorrowed` marks an edit whose memory
// is owned by a cache on `ModifiedBaseRange`; `deinit` is then a no-op.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const IdentifiedSingleEditOperation = @import("../../../../../editor/common/model.zig").IdentifiedSingleEditOperation;
const String = @import("../../../../../base/common/strings.zig").String;
const MergeEditorLineRange = @import("./lineRange.zig").MergeEditorLineRange;
const MAX_SAFE_INTEGER = @import("./lineRange.zig").MAX_SAFE_INTEGER;

/// Represents an edit, expressed in whole lines:
/// At (before) `range.startLineNumber`, delete `range.length` many lines and
/// insert `new_lines`.
pub const LineRangeEdit = struct {
    range: MergeEditorLineRange,
    new_lines: []const []const u8,
    owns_memory: bool,

    const Self = @This();

    pub fn init(allocator: Allocator, range: MergeEditorLineRange, new_lines: []const []const u8) !Self {
        const lines = try allocator.alloc([]const u8, new_lines.len);
        errdefer allocator.free(lines);
        var initialized: usize = 0;
        errdefer for (lines[0..initialized]) |line| allocator.free(@constCast(line));

        for (new_lines, 0..) |line, i| {
            lines[i] = try allocator.dupe(u8, line);
            initialized += 1;
        }
        return .{ .range = range, .new_lines = lines, .owns_memory = true };
    }

    /// Wraps text borrowed from a cache. `deinit` does not release it.
    pub fn initBorrowed(range: MergeEditorLineRange, new_lines: []const []const u8) Self {
        return .{ .range = range, .new_lines = new_lines, .owns_memory = false };
    }

    pub fn deinit(self: Self, allocator: Allocator) void {
        if (!self.owns_memory) return;
        for (self.new_lines) |line| allocator.free(@constCast(line));
        allocator.free(self.new_lines);
    }

    pub fn equals(self: Self, other: Self) bool {
        if (!self.range.equals(other.range) or self.new_lines.len != other.new_lines.len) {
            return false;
        }
        for (self.new_lines, other.new_lines) |a, b| {
            if (!std.mem.eql(u8, a, b)) return false;
        }
        return true;
    }

    pub fn toEdits(self: Self, allocator: Allocator, model_line_count: usize) ![]IdentifiedSingleEditOperation {
        return (LineEdits{ .edits = &.{self} }).toEdits(allocator, model_line_count);
    }
};

pub const RangeEdit = struct {
    range: Range,
    new_text: []const u8,
    owns_memory: bool,

    const Self = @This();

    pub fn init(allocator: Allocator, range: Range, new_text: []const u8) !Self {
        return .{
            .range = range,
            .new_text = try allocator.dupe(u8, new_text),
            .owns_memory = true,
        };
    }

    pub fn deinit(self: Self, allocator: Allocator) void {
        if (!self.owns_memory) return;
        allocator.free(self.new_text);
    }

    pub fn equals(self: Self, other: Self) bool {
        return Range.equalsRange(self.range, other.range) and std.mem.eql(u8, self.new_text, other.new_text);
    }
};

pub const LineEdits = struct {
    edits: []const LineRangeEdit,

    pub fn toEdits(self: LineEdits, allocator: Allocator, model_line_count: usize) ![]IdentifiedSingleEditOperation {
        const result = try allocator.alloc(IdentifiedSingleEditOperation, self.edits.len);
        errdefer allocator.free(result);
        var initialized: usize = 0;
        errdefer deinitEditOperations(result[0..initialized], allocator);

        for (self.edits, 0..) |edit, i| {
            if (edit.range.endLineNumberExclusive <= model_line_count) {
                result[i] = IdentifiedSingleEditOperation.init(
                    Range.init(edit.range.startLineNumber, 1, edit.range.endLineNumberExclusive, 1),
                    try linesWithLineBreaks(allocator, edit.new_lines),
                );
            } else if (edit.range.startLineNumber == 1) {
                result[i] = IdentifiedSingleEditOperation.init(
                    Range.init(1, 1, model_line_count, MAX_SAFE_INTEGER),
                    try joinWith(allocator, edit.new_lines, "\n"),
                );
            } else {
                result[i] = IdentifiedSingleEditOperation.init(
                    Range.init(edit.range.startLineNumber - 1, MAX_SAFE_INTEGER, model_line_count, MAX_SAFE_INTEGER),
                    try linesWithLeadingLineBreaks(allocator, edit.new_lines),
                );
            }
            initialized += 1;
        }
        return result;
    }
};

/// Releases edit operations that were never applied. `TextModel.applyEdits`
/// / `TextModel.pushEditOperations` take ownership of each operation's text.
pub fn deinitEditOperations(edits: []IdentifiedSingleEditOperation, allocator: Allocator) void {
    for (edits) |edit| {
        if (edit.text) |text| text.deinit();
    }
    allocator.free(edits);
}

/// Releases only the operation slice after the model has taken ownership of the
/// replacement texts.
pub fn freeEditOperationsSlice(edits: []IdentifiedSingleEditOperation, allocator: Allocator) void {
    allocator.free(edits);
}

fn linesWithLineBreaks(allocator: Allocator, lines: []const []const u8) !?String {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    for (lines) |line| {
        try text.appendSlice(allocator, line);
        try text.append(allocator, '\n');
    }
    return String.initOwned(allocator, text);
}

fn linesWithLeadingLineBreaks(allocator: Allocator, lines: []const []const u8) !?String {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    for (lines) |line| {
        try text.append(allocator, '\n');
        try text.appendSlice(allocator, line);
    }
    return String.initOwned(allocator, text);
}

fn joinWith(allocator: Allocator, lines: []const []const u8, separator: []const u8) !?String {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    for (lines, 0..) |line, i| {
        if (i > 0) try text.appendSlice(allocator, separator);
        try text.appendSlice(allocator, line);
    }
    return String.initOwned(allocator, text);
}

test "LineRangeEdit: toEdits inside the document" {
    const allocator = std.testing.allocator;
    const edit = try LineRangeEdit.init(allocator, MergeEditorLineRange.fromLineNumbers(2, 3), &.{"a\nb"});
    defer edit.deinit(allocator);
    const equal_edit = try LineRangeEdit.init(allocator, MergeEditorLineRange.fromLineNumbers(2, 3), &.{"a\nb"});
    defer equal_edit.deinit(allocator);
    try std.testing.expect(edit.equals(equal_edit));

    const edits = try edit.toEdits(allocator, 5);
    defer deinitEditOperations(edits, allocator);
    try std.testing.expectEqual(@as(usize, 1), edits.len);
    try std.testing.expectEqual(Range.init(2, 1, 3, 1), edits[0].range);
    try std.testing.expectEqualStrings("a\nb\n", edits[0].text.?.items);
}
