// Tests for `src/vs/editor/browser/observableCodeEditor.zig` (mirroring the
// selection tests in `src/vs/editor/test/browser/widget/observableCodeEditor.test.ts`).
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ObservableCodeEditor = @import("../../../browser/observableCodeEditor.zig").ObservableCodeEditor;
const Selection = @import("../../../common/core/selection.zig").Selection;
const Range = @import("../../../common/core/range.zig").Range;
const observable = @import("../../../../base/common/observable.zig");

test "ObservableCodeEditor tracks selection changes and suppresses equal selections" {
    const allocator = std.testing.allocator;
    const editor = try Editor.createFromText(allocator, std.testing.io, "alpha\nbeta\ngamma\n", "file:///test.txt", 80, 10);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const obs_editor = try ObservableCodeEditor.init(allocator, editor);
    defer obs_editor.deinit();

    var fire_count: usize = 0;
    const Ctx = struct {
        obs_editor: *ObservableCodeEditor,
        fire_count: *usize,
        fn run(self: *@This(), reader: *observable.AutorunReader) !void {
            _ = self.obs_editor.selectionsObservable().read(reader);
            self.fire_count.* += 1;
        }
    };
    var ctx = Ctx{ .obs_editor = obs_editor, .fire_count = &fire_count };
    const ar = try observable.autorun(allocator, &ctx, Ctx.run, null);
    defer ar.destroy();
    try std.testing.expectEqual(@as(usize, 1), fire_count);

    // Move selection to a new range -> notifies once.
    try editor.setSelection(Range.init(2, 1, 2, 4));
    try std.testing.expectEqual(@as(usize, 2), fire_count);
    const cur = obs_editor.cursorSelection().?;
    try std.testing.expectEqual(@as(u32, 2), cur.startLineNumber);
    try std.testing.expectEqual(@as(u32, 4), cur.positionColumn);

    // Re-setting the exact same selection -> suppressed by selectionsEqual.
    try editor.setSelections(&.{Selection.init(2, 1, 2, 4)});
    try std.testing.expectEqual(@as(usize, 2), fire_count);
}
