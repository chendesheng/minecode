// Port of src/vs/editor/contrib/colorPicker/test/browser/colorPickerPointerMonitor.test.ts.
const std = @import("std");
const a = std.testing.allocator;
const Features = @import("../../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const all = @import("../../../../editor.all.zig");
const ViewBinding = @import("../../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const View = @import("../../../../standalone/browser/terminalEditorView.zig").View;
const Feature = @import("../../browser/defaultDocumentColorProvider.zig").DefaultDocumentColorProviderFeature;
const Detector = @import("../../browser/colorDetector.zig").ColorDetector;
const Controller = @import("../../browser/standaloneColorPicker/standaloneColorPickerController.zig").StandaloneColorPickerController;

test "ColorPicker: render, drag, switch format, replace, undo and hover activation" {
    var features = Features.init(a);
    defer features.deinit();
    const feature = try Feature.create(a, features.interface());
    defer feature.dispose();
    const editor = try all.createFromText(a, std.testing.io, "#ff0000", "colors.txt", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    editor.attachLanguageServices(&features, null, null);

    const view = try View.createHandle(a, editor);
    defer view.deinit();
    try ViewBinding.setView(editor, view);
    defer ViewBinding.setView(editor, null) catch unreachable;
    const detector = editor.getContribution(Detector).?;
    try std.testing.expectEqual(1, detector.color_datas.count());
    try view.refresh();
    try view.paint();
    const ui = @import("ui");
    const red = ui.cell.packColor(.{ .r = 255, .g = 0, .b = 0 });
    const index = std.mem.indexOfScalar(u32, view.grid().bg, red) orelse return error.MissingSwatch;
    var press = ui.MouseEvent{ .kind = .down, .button = .left, .x = index % view.grid().cols, .y = index / view.grid().cols };
    const hit = try view.mouseTargetAt(press.x, press.y);
    try std.testing.expect(@import("../../browser/hoverColorPicker/hoverColorPicker.zig").isOnColorDecorator(hit));
    const input = @import("../../../editorInputActions.zig");
    _ = try input.handleMouseEvent(view, null, null, editor, &press);
    const color_hover = editor.getContribution(@import("../../../hover/browser/contentHoverController.zig").ContentHoverController).?;
    try std.testing.expect(color_hover.isColorPickerVisible());
    color_hover.hideContentHover();
    const controller = editor.getContribution(Controller).?;
    const widget = &controller.widget;
    try controller.showOrFocus();
    try std.testing.expect(editor.standalone_color_picker_visible);
    try std.testing.expect(widget.found);
    try std.testing.expectEqualStrings("#ff0000", widget.model.presentation().?.label);
    try view.refresh();
    try std.testing.expect(widget.node != null);
    try controller.showOrFocus();
    try std.testing.expect(editor.standalone_color_picker_focused);
    for ([_]usize{ 31, 32, 34 }) |x| {
        var flushed: usize = 0;
        const subscription = try widget.model.on_color_flushed.listenSignal(&flushed, struct {
            fn count(value: *usize) !void {
                value.* += 1;
            }
        }.count);
        defer subscription.dispose();
        const initial = widget.model.on_color_flushed.listenerCount();
        for (0..5) |_| {
            try widget.pointer(.down, x, 2);
            try std.testing.expect(widget.dragging);
            try widget.pointer(.up, x, 2);
            try std.testing.expect(!widget.dragging);
        }
        try std.testing.expectEqual(initial, widget.model.on_color_flushed.listenerCount());
        try std.testing.expectEqual(5, flushed);
    }
    try widget.pointer(.down, 30, 0);
    try widget.pointer(.down, 2, 0);
    try controller.insertColor();
    try std.testing.expect(!editor.standalone_color_picker_visible);
    const text = try editor.model.getValue(null, false);
    defer text.deinit();
    try std.testing.expectEqualStrings("rgb(255, 0, 0)", text.items);
    try editor.undo();
    const restored = try editor.model.getValue(null, false);
    defer restored.deinit();
    try std.testing.expectEqualStrings("#ff0000", restored.items);
    const hover = editor.getContribution(@import("../../../hover/browser/contentHoverController.zig").ContentHoverController).?;
    try editor.updateOption(.colorDecoratorsActivatedOn, .click);
    hover.showContentHover(.init(1, 2, 1, 2), .immediate, .mouse, false);
    try std.testing.expect(!hover.isColorPickerVisible());
    hover.showContentHover(.init(1, 2, 1, 2), .immediate, .click, false);
    try std.testing.expect(hover.isColorPickerVisible());
    hover.hideContentHover();
    try std.testing.expect(!hover.isColorPickerVisible());
}
