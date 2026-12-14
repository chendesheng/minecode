// Port of `src/vs/editor/contrib/colorPicker/browser/colorPickerParticipantUtils.ts`.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

const languages = @import("../../../common/languages.zig");
const Range = @import("../../../common/core/range.zig").Range;
const Color = @import("../../../../base/common/color.zig").Color;
const Token = @import("../../../../base/common/cancellation.zig").CancellationToken;
const Data = @import("color.zig").IColorData;
const Selection = @import("../../../common/core/selection.zig").Selection;
const TextEdit = @import("../../../browser/editorBrowser.zig").TextEdit;
pub fn selectionRange(s: Selection) Range {
    return .init(s.startLineNumber, s.startColumn, s.endLineNumber, s.endColumn);
}
pub fn updateColorPresentations(a: std.mem.Allocator, e: *Editor, data: Data, c: Color, t: Token) ![]const languages.IColorPresentation {
    const info = languages.IColorInformation{ .range = data.color_info.range, .color = .{ .red = @as(f32, @floatFromInt(c.r)) / 255, .green = @as(f32, @floatFromInt(c.g)) / 255, .blue = @as(f32, @floatFromInt(c.b)) / 255, .alpha = c.a } };
    return try data.provider.provide_color_presentations(data.provider.context, a, e.model.interface(), info, t) orelse &.{};
}
pub fn updateEditorModel(e: *Editor, range: Range, p: languages.IColorPresentation, all_selections: bool) !Range {
    const main = p.text_edit orelse languages.TextEdit{ .range = range, .text = p.label };
    const selections = if (all_selections) try e.getSelections() else &[_]Selection{};
    defer e.allocator.free(selections);
    const extra = p.additional_text_edits;
    const edits = try e.allocator.alloc(TextEdit, extra.len + @max(1, selections.len));
    defer e.allocator.free(edits);
    for (extra, 0..) |edit, i| edits[i] = .{ .range = edit.range, .text = edit.text };
    if (selections.len == 0) edits[extra.len] = .{ .range = main.range, .text = main.text } else for (selections, extra.len..) |s, i| {
        edits[i] = .{ .range = selectionRange(s), .text = main.text };
    }
    const result = try e.applyTextEditsWithPositions(edits);
    defer e.allocator.free(result);
    const r = result[extra.len];
    return .init(r.start.lineNumber, r.start.column, r.end.lineNumber, r.end.column);
}
