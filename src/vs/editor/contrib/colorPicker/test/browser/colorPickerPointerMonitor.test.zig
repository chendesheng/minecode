// Port of src/vs/editor/contrib/colorPicker/test/browser/colorPickerPointerMonitor.test.ts.
const std = @import("std");
const a = std.testing.allocator;
const ui = @import("ui");
const Features = @import("../../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const all = @import("../../../../editor.all.zig");
const ViewBinding = @import("../../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const View = @import("../../../../standalone/browser/terminalEditorView.zig").View;
const Feature = @import("../../browser/defaultDocumentColorProvider.zig").DefaultDocumentColorProviderFeature;
const Detector = @import("../../browser/colorDetector.zig").ColorDetector;
const Controller = @import("../../browser/standaloneColorPicker/standaloneColorPickerController.zig").StandaloneColorPickerController;
const ColorPickerWidget = @import("../../browser/colorPickerWidget.zig").ColorPickerWidget;

fn isInside(node: *ui.Node, ancestor: *ui.Node) bool {
    var current: ?*ui.Node = node;
    while (current) |value| : (current = value.parent) {
        if (value == ancestor) return true;
    }
    return false;
}

/// Dispatches a real mounted pointer event at a cell inside the color picker
/// widget root. The widget handles the event through the DOM listener it
/// registered in `build`, not through a direct model call.
fn dispatchWidgetPointer(window: *ui.Window, widget: *ColorPickerWidget, kind: ui.MouseKind, x: usize, y: usize) !void {
    const root = widget.node orelse return error.MissingColorPickerNode;
    const box = root.boundingRect();
    const point_x = box.x.snap() + x;
    const point_y = box.y.snap() + y;
    const target = (try window.elementFromPoint(point_x, point_y)) orelse return error.MissingColorPickerTarget;
    if (!isInside(target, root)) return error.ColorPickerTargetOutsideWidget;
    var event = ui.MouseEvent{ .kind = kind, .button = .left, .x = point_x, .y = point_y };
    _ = try window.dispatchMouseAt(&event);
}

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

    // The editor is mounted in the window that owns its DOM. The test paints
    // that window and reads the freshly presented grid, never a view grid.
    var window = try ui.Window.init(a, .{ .cols = 88, .rows = 24 });
    defer window.deinit();
    const doc = window.document();
    try @import("../../../../browser/editorCss.zig").register(doc);
    try @import("../../../editorContribCss.zig").register(doc);
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const pane = try doc.createElement(.div);
    const mount_x: usize = 4;
    const mount_y: usize = 2;
    try pane.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(mount_x) },
        .top = .{ .cells = @floatFromInt(mount_y) },
        .width = .{ .cells = 80 },
        .height = .{ .cells = 20 },
    });
    _ = try root.appendChild(pane);

    const view = try View.createHandle(a, editor);
    defer view.deinit();
    try ViewBinding.setView(editor, view);
    defer ViewBinding.setView(editor, null) catch unreachable;
    try view.mountInto(pane, mount_x, mount_y, 0);
    try std.testing.expectEqual(&window, view.surfaceContext().surface);
    const detector = editor.getContribution(Detector).?;
    try std.testing.expectEqual(1, detector.color_datas.count());
    try view.refresh();
    try window.paintFrame();

    const red = ui.cell.packColor(.{ .r = 255, .g = 0, .b = 0 });
    const grid = window.grid();
    var swatch_x: ?usize = null;
    var swatch_y: ?usize = null;
    for (mount_y..mount_y + 20) |row| {
        for (mount_x..mount_x + 80) |col| {
            if (grid.bg[grid.index(col, row)] == red) {
                swatch_x = col;
                swatch_y = row;
                break;
            }
        }
        if (swatch_x != null) break;
    }
    const surface_x = swatch_x orelse return error.MissingSwatch;
    const surface_y = swatch_y orelse return error.MissingSwatch;
    const swatch_target = (try window.elementFromPoint(surface_x, surface_y)) orelse return error.MissingSwatchTarget;
    try std.testing.expect(isInside(swatch_target, pane));

    const local_x = surface_x - mount_x;
    const local_y = surface_y - mount_y;
    var press = ui.MouseEvent{ .kind = .down, .button = .left, .x = local_x, .y = local_y };
    const hit = try view.mouseTargetAt(local_x, local_y);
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
    try window.paintFrame();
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
            try dispatchWidgetPointer(&window, widget, .down, x, 2);
            try std.testing.expect(widget.dragging);
            try dispatchWidgetPointer(&window, widget, .up, x, 2);
            try std.testing.expect(!widget.dragging);
            try view.refresh();
            try window.paintFrame();
        }
        try std.testing.expectEqual(initial, widget.model.on_color_flushed.listenerCount());
        try std.testing.expectEqual(5, flushed);
    }
    try dispatchWidgetPointer(&window, widget, .down, 30, 0);
    try dispatchWidgetPointer(&window, widget, .down, 2, 0);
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
