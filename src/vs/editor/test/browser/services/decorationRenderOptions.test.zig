// Terminal background and tracked-range subset of
// `src/vs/editor/test/browser/services/decorationRenderOptions.test.ts`.
const std = @import("std");
const Registry = @import("../../../browser/services/abstractCodeEditorService.zig").DecorationTypeRegistry;
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Range = @import("../../../common/core/range.zig").Range;

test "DecorationRenderOptions: registered background ranges replace and clear on editor detach" {
    const a = std.testing.allocator;
    const editor = try Editor.createFromText(a, std.testing.io, "alpha\nbeta", "fixture.go", 40, 5);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    var registry = Registry.init(a);
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const options = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"backgroundColor\":\"rgba(64,128,128,0.5)\",\"rangeBehavior\":1}", .{});
    try registry.registerDecorationType("coverage", options);
    try registry.setDecorationsByType(editor.model, "coverage", &.{Range.init(1, 1, 1, 3)});
    const first = try editor.model.getAllDecorations(0, false);
    defer a.free(first);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqual(@as(u8, 64), first[0].options.terminal_background.?.r);
    try std.testing.expectEqual(@as(f32, 0.5), first[0].options.terminal_background.?.a);
    try registry.setDecorationsByType(editor.model, "coverage", &.{Range.init(2, 1, 2, 4)});
    const second = try editor.model.getAllDecorations(0, false);
    defer a.free(second);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expectEqual(Range.init(2, 1, 2, 4), second[0].range);
    registry.clearEditor();
    const cleared = try editor.model.getAllDecorations(0, false);
    defer a.free(cleared);
    try std.testing.expectEqual(@as(usize, 0), cleared.len);
    try registry.removeDecorationType("coverage");
}
