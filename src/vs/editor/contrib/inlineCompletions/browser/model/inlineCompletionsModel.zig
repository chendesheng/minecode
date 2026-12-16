// Port of getIndentationInfo from src/vs/editor/contrib/inlineCompletions/browser/model/inlineCompletionsModel.ts.
// The terminal ghost text provides the first displayed part in UTF-8.
const std = @import("std");
const strings = @import("../../../../../base/common/strings.zig");
const CursorColumns = @import("../../../../common/core/cursorColumns.zig").CursorColumns;
const TextModel = @import("../../../../common/model/textModel.zig").TextModel;
const Position = @import("../../../../common/core/position.zig").Position;

pub const IndentationInfo = struct {
    starts_with_indentation: bool = false,
    less_than_tab_size: bool = true,
};

pub fn getIndentationInfo(model: *TextModel, position: Position, text: []const u8) !IndentationInfo {
    const first = try model.getLineFirstNonWhitespaceColumn(position.lineNumber);
    const end = if (first == 0) model.getLineMaxColumn(position.lineNumber) else first;
    if (position.column > end) return .{};
    const line = text[0 .. std.mem.indexOfAny(u8, text, "\r\n") orelse text.len];
    const index = strings.firstNonWhitespaceIndex(line) orelse line.len -| 1;
    const size = model.getOptions().tabSize;
    return .{
        .starts_with_indentation = index > 0,
        .less_than_tab_size = CursorColumns.visibleColumnFromColumn(line, index + 1, size) < size,
    };
}
