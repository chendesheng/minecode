// Terminal background and tracked-range subset of
// `src/vs/editor/test/browser/services/decorationRenderOptions.test.ts`.
const editor_all = @import("../../../editor.all.zig");
const std = @import("std");
const Registry = @import("../../../browser/services/abstractCodeEditorService.zig").DecorationTypeRegistry;
const Range = @import("../../../common/core/range.zig").Range;

test "DecorationRenderOptions: registered background ranges replace and clear on editor detach" {
    const a = std.testing.allocator;
    const editor = try editor_all.createFromText(a, std.testing.io, "alpha\nbeta", "fixture.go", 40, 5);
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
    var first_background: ?@TypeOf(first[0]) = null;
    for (first) |decoration| {
        if (decoration.options.terminal_background != null) first_background = decoration;
    }
    try std.testing.expect(first_background != null);
    try std.testing.expectEqual(@as(u8, 64), first_background.?.options.terminal_background.?.r);
    try std.testing.expectEqual(@as(f32, 0.5), first_background.?.options.terminal_background.?.a);
    try registry.setDecorationsByType(editor.model, "coverage", &.{Range.init(2, 1, 2, 4)});
    const second = try editor.model.getAllDecorations(0, false);
    defer a.free(second);
    var background_count: usize = 0;
    for (second) |decoration| {
        if (decoration.options.terminal_background == null) continue;
        try std.testing.expectEqual(Range.init(2, 1, 2, 4), decoration.range);
        background_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), background_count);
    registry.clearEditor();
    const cleared = try editor.model.getAllDecorations(0, false);
    defer a.free(cleared);
    for (cleared) |decoration| {
        try std.testing.expect(decoration.options.terminal_background == null);
    }
    try registry.removeDecorationType("coverage");
}
