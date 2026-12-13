// Port of the line-change editing helpers in `vscode/extensions/git/src/staging.ts`.
// Model coordinates are one-based internally; the upstream staging algorithm
// works in zero-based TextDocument coordinates and preserves each source EOL.
const std = @import("std");
const support_sort = @import("../../../support/sort.zig");
const TextModel = @import("../../../vs/editor/common/model/textModel.zig").TextModel;
const Range = @import("../../../vs/editor/common/core/range.zig").Range;
pub const LineChange = @import("../../../vs/editor/common/diff/linesDiffComputer.zig").IChange;

fn appendRange(result: *std.ArrayList(u8), allocator: std.mem.Allocator, model: *TextModel, start_line: usize, start_character: usize, end_line: usize, end_character: usize) !void {
    var text = try model.getValueInRange(Range.init(start_line + 1, start_character + 1, end_line + 1, end_character + 1), null);
    defer text.deinit();
    try result.appendSlice(allocator, text.items);
}

pub fn applyLineChanges(allocator: std.mem.Allocator, original: *TextModel, modified: *TextModel, diffs: []const LineChange) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var current_line: usize = 0;
    for (diffs) |diff| {
        const is_insertion = diff.originalEndLineNumber == 0;
        const is_deletion = diff.modifiedEndLineNumber == 0;
        var end_line = if (is_insertion) diff.originalStartLineNumber else diff.originalStartLineNumber -| 1;
        var end_character: usize = 0;
        if (is_deletion and diff.originalEndLineNumber == original.getLineCount() and end_line > 0) {
            end_line -= 1;
            end_character = original.getLineMaxColumn(end_line + 1);
            end_character -|= 1;
        }
        try appendRange(&result, allocator, original, current_line, 0, end_line, end_character);
        if (!is_deletion) {
            var from_line = diff.modifiedStartLineNumber -| 1;
            var from_character: usize = 0;
            if (is_insertion and diff.originalStartLineNumber == original.getLineCount() and from_line > 0) {
                from_line -= 1;
                from_character = modified.getLineMaxColumn(from_line + 1) -| 1;
            }
            try appendRange(&result, allocator, modified, from_line, from_character, diff.modifiedEndLineNumber, 0);
        }
        current_line = if (is_insertion) diff.originalStartLineNumber else diff.originalEndLineNumber;
    }
    try appendRange(&result, allocator, original, current_line, 0, original.getLineCount(), 0);
    return result.toOwnedSlice(allocator);
}

const Selection = @import("../../../vs/editor/common/core/selection.zig").Selection;

fn startsBefore(_: void, a: Range, b: Range) bool {
    return a.startLineNumber < b.startLineNumber;
}

/// A cursor selects its entire line. Match the extension's intersection of
/// overlapping selections and merge adjacent line ranges.
pub fn toLineRanges(allocator: std.mem.Allocator, selections: []const Selection, model: *TextModel) ![]Range {
    var ranges: std.ArrayList(Range) = .empty;
    defer ranges.deinit(allocator);
    for (selections) |s| try ranges.append(allocator, Range.init(s.startLineNumber, 1, s.endLineNumber, model.getLineMaxColumn(s.endLineNumber)));
    // Ranges with the same start intersect down to the shortest one.
    support_sort.unstable(Range, ranges.items, {}, startsBefore);
    var count: usize = 0;
    for (ranges.items) |range| {
        if (count > 0) {
            const last = &ranges.items[count - 1];
            if (range.intersectRanges(last)) |intersection| {
                last.* = intersection;
                continue;
            }
            if (range.startLineNumber == last.endLineNumber + 1) {
                last.* = last.plusRange(&range);
                continue;
            }
        }
        ranges.items[count] = range;
        count += 1;
    }
    ranges.shrinkRetainingCapacity(count);
    return ranges.toOwnedSlice(allocator);
}

fn getModifiedRange(model: *TextModel, change: LineChange) Range {
    const start = change.modifiedStartLineNumber;
    const end = change.modifiedEndLineNumber;
    if (end != 0) return Range.init(start, 1, end, model.getLineMaxColumn(end));
    if (start == 0) return Range.init(1, 1, 1, model.getLineMaxColumn(1));
    const column = model.getLineMaxColumn(start);
    if (start == model.getLineCount()) return Range.init(start, column, start, column);
    return Range.init(start, column, start + 1, 1);
}

pub fn intersectDiffWithRange(model: *TextModel, change: LineChange, range: Range) ?LineChange {
    const intersection = range.intersectRanges(&getModifiedRange(model, change)) orelse return null;
    if (change.modifiedEndLineNumber == 0) return change;
    var result = change;
    result.modifiedStartLineNumber = intersection.startLineNumber;
    result.modifiedEndLineNumber = intersection.endLineNumber;
    if (change.originalEndLineNumber >= change.originalStartLineNumber and
        change.originalEndLineNumber - change.originalStartLineNumber == change.modifiedEndLineNumber - change.modifiedStartLineNumber)
    {
        result.originalStartLineNumber += intersection.startLineNumber - change.modifiedStartLineNumber;
        result.originalEndLineNumber = result.originalStartLineNumber + (intersection.endLineNumber - intersection.startLineNumber);
    }
    return result;
}

pub fn invertLineChange(change: LineChange) LineChange {
    return .{ .originalStartLineNumber = change.modifiedStartLineNumber, .originalEndLineNumber = change.modifiedEndLineNumber, .modifiedStartLineNumber = change.originalStartLineNumber, .modifiedEndLineNumber = change.originalEndLineNumber };
}

pub fn compareLineChanges(_: void, a: LineChange, b: LineChange) bool {
    return @import("../../../vs/workbench/contrib/scm/common/quickDiff.zig").compareChanges(a, b) < 0;
}
