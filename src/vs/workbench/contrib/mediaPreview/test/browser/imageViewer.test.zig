// Port of the portable cases in
// `src/vs/workbench/contrib/mediaPreview/test/browser/imageViewer.test.ts`.
//
// The mounted cases exercise the viewer with the window's image protocol,
// focus, press modifiers and wheel reports. Browser decoding, clipboard,
// context menu and pixelation behavior are outside these tests.

const std = @import("std");
const viewer = @import("../../browser/imageViewer.zig");
const ImageViewer = viewer.ImageViewer;
const CellRect = viewer.CellRect;
const CellSize = viewer.CellSize;
const getNextZoomLevel = viewer.getNextZoomLevel;
const getPreviousZoomLevel = viewer.getPreviousZoomLevel;

test "imageViewer: predefined zoom levels match VS Code" {
    const probes = [_]f64{ 0.05, 0.1, 0.95, 1, 2.5, 20, 25 };
    const expected_next = [_]f64{ 0.1, 0.2, 1, 1.5, 3, 20, 20 };
    const expected_previous = [_]f64{ 0.1, 0.1, 0.9, 0.9, 2, 15, 20 };
    for (probes, 0..) |probe, index| {
        try std.testing.expectEqual(expected_next[index], getNextZoomLevel(probe));
        try std.testing.expectEqual(expected_previous[index], getPreviousZoomLevel(probe));
    }
}

test "imageViewer: fit does not upscale and zooming steps from the fitted scale" {
    var model = ImageViewer{};
    model.setImage(.{ .width = 40, .height = 20 });
    const viewport = CellRect{ .cols = 40, .rows = 20 };
    const cell = CellSize{ .width_px = 10, .height_px = 20 };

    try std.testing.expectEqual(@as(f64, 1), model.fitScale(viewport, cell));
    model.zoomIn(viewport, cell);
    try std.testing.expect(model.scale.eql(.{ .number = 1.5 }));

    model.setScale(.{ .number = 5 }, viewport, cell);
    try std.testing.expect(model.scale.eql(.{ .number = 5 }));

    model.setScale(.fit, viewport, cell);
    try std.testing.expect(model.scale.eql(.fit));

    model.zoomOut(viewport, cell);
    try std.testing.expect(model.scale.eql(.{ .number = 0.9 }));
}

test "imageViewer: large images fit down and scroll is clamped" {
    var model = ImageViewer{};
    model.setImage(.{ .width = 1000, .height = 500 });
    const viewport = CellRect{ .cols = 50, .rows = 20 };
    const cell = CellSize{ .width_px = 10, .height_px = 20 };
    const rendered = model.renderedCells(viewport, cell);
    try std.testing.expect(rendered.cols <= viewport.cols);
    try std.testing.expect(rendered.rows <= viewport.rows);
    try std.testing.expect(model.fitScale(viewport, cell) < 1);

    model.setScale(.{ .number = 2 }, viewport, cell);
    model.scrollBy(100000, 100000, viewport, cell);
    const zoomed = model.renderedCells(viewport, cell);
    try std.testing.expectEqual(zoomed.cols -| viewport.cols, model.scroll_left);
    try std.testing.expectEqual(zoomed.rows -| viewport.rows, model.scroll_top);
}

test "imageViewer: view state restores the zoom and scroll" {
    var model = ImageViewer{};
    model.setImage(.{ .width = 40, .height = 20 });
    const viewport = CellRect{ .cols = 20, .rows = 10 };
    const cell = CellSize{ .width_px = 8, .height_px = 16 };
    model.setScale(.{ .number = 3 }, viewport, cell);
    const state = model.getViewState();

    model.setImage(.{ .width = 40, .height = 20 });
    try std.testing.expect(model.scale.eql(.fit));
    model.setViewState(state, viewport, cell);
    try std.testing.expect(model.scale.eql(.{ .number = 3 }));
}

test "imageViewer: an image that failed to load does not zoom" {
    var model = ImageViewer{};
    const viewport = CellRect{ .cols = 20, .rows = 10 };
    const cell = CellSize{ .width_px = 8, .height_px = 16 };
    model.zoomIn(viewport, cell);
    model.setScale(.{ .number = 5 }, viewport, cell);
    try std.testing.expect(model.scale.eql(.fit));
    try std.testing.expect(!model.has_image);
}

test "imageViewer: rendered grids stay within the placeholder table" {
    var model = ImageViewer{};
    model.setImage(.{ .width = 20000, .height = 10000 });
    const viewport = CellRect{ .cols = 80, .rows = 24 };
    const cell = CellSize{ .width_px = 8, .height_px = 16 };
    model.setScale(.{ .number = 20 }, viewport, cell);
    const rendered = model.renderedCells(viewport, cell);
    try std.testing.expect(rendered.cols <= viewer.max_rendered_cells);
    try std.testing.expect(rendered.rows <= viewer.max_rendered_cells);
}

const Io = std.Io;
const ui = @import("ui");
const seedBinary = window_fixture.seedBinary;
const test_png_1x1 = window_fixture.test_png_1x1;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

/// Exercise the installed commands and real group lifecycle through the desktop test window.
pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const restoreContributions = TestWindow.restoreContributions;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    return struct {
        fn tagScale(scale: @import("../../browser/imageViewer.zig").Scale) f64 {
            return switch (scale) {
                .fit => 1,
                .number => |value| value,
            };
        }

        test "Workbench: a capable terminal uploads and paints the image" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedBinary(allocator, io, &tmp, "logo.png", &test_png_1x1);
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try restoreContributions(workbench);
            try std.testing.expect(workbench.context_keys.getValue("activeImagePreview").boolean);
            Desktop.setImageProtocol(workbench, .unicode_placeholders);
            Desktop.setCellPixelSize(workbench, 8, 16);
            const tab = workbench.activeTab().?;
            try std.testing.expect(tab.isImage());

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_Ga=t,f=100") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "\u{10EEEE}") != null);
            var saw_placeholder = false;
            const surface = workbench.ui_window;
            var row: usize = 0;
            while (row < surface.grid().rows) : (row += 1) {
                var col: usize = 0;
                while (col < surface.grid().cols) : (col += 1) {
                    if (surface.grid().cluster[surface.grid().index(col, row)] == ui.image.placeholder_codepoint) saw_placeholder = true;
                }
            }
            try std.testing.expect(saw_placeholder);

            // The zoom command updates the viewer and the status entries.
            try workbench.commands.execute("imagePreview.zoomIn");
            const media = workbench.contributions.getIfCreated(@import("../../browser/mediaPreviewStatusBar.zig").MediaPreviewStatus) orelse return error.MissingMediaStatus;
            try std.testing.expect(media.last.scale != null);
            const scale = tagScale(media.last.scale.?);
            try std.testing.expect(scale > 1);

            // The registered Action2 resolves the mounted image pane through the
            // editor service and accepts a zoom value through IQuickInputService.
            try workbench.commands.execute("imagePreview.selectZoomLevel");
            const picker = workbench.quick_access.inputService().pickerRef();
            var zoom_index: ?usize = null;
            for (picker.items.items, 0..) |entry, index| {
                if (entry == .item and std.mem.eql(u8, entry.item.id, "2")) {
                    zoom_index = index;
                    break;
                }
            }
            picker.setActiveIndex(zoom_index orelse return error.TestExpectedZoomLevel);
            picker.accept();
            try std.testing.expectEqual(@as(f64, 2), tagScale(@import("../../browser/imagePreviewPane.zig").fromTab(tab).?.currentScale()));

            // The viewer records focus and modifiers before the group takes focus.
            try renderFrame(workbench, &out.writer);
            const image = @import("../../browser/imagePreviewPane.zig").fromTab(tab).?;
            const body = image.body.element.?;
            const origin = body.boundingRect();
            const x = origin.x.snap() + 2;
            const y = origin.y.snap() + 2;
            const down = ui.MouseEvent{ .kind = .down, .button = .left, .x = x, .y = y };
            const up = ui.MouseEvent{ .kind = .up, .button = .left, .x = x, .y = y };
            workbench.ui_window.document().blur();
            try dispatchWindowPointer(workbench, down);
            try std.testing.expect(body.contains(workbench.ui_window.document().focusedElement()));
            try dispatchWindowPointer(workbench, up);
            try std.testing.expectEqual(@as(f64, 2), tagScale(image.currentScale()));
            try dispatchWindowPointer(workbench, down);
            try std.testing.expectEqual(@as(f64, 2), tagScale(image.currentScale()));
            try dispatchWindowPointer(workbench, up);
            try std.testing.expect(tagScale(image.currentScale()) > 2);
            var zoom_out = down;
            zoom_out.mods = .{ .alt = true, .ctrl = true };
            try dispatchWindowPointer(workbench, zoom_out);
            try dispatchWindowPointer(workbench, up);
            try std.testing.expectEqual(@as(f64, 2), tagScale(image.currentScale()));
            try dispatchWindowPointer(workbench, .{ .kind = .wheel, .x = x, .y = y, .mods = .{ .ctrl = true }, .delta_y = 1 });
            try std.testing.expectApproxEqAbs(@as(f64, 1.85), tagScale(image.currentScale()), 0.0001);
        }

        test "Workbench: closing an image tab releases the terminal image" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedBinary(allocator, io, &tmp, "logo.png", &test_png_1x1);
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            Desktop.setImageProtocol(workbench, .unicode_placeholders);
            var first: std.Io.Writer.Allocating = .init(allocator);
            defer first.deinit();
            try renderFrame(workbench, &first.writer);
            try std.testing.expect(std.mem.indexOf(u8, first.written(), "a=t,f=100") != null);

            try workbench.commands.execute("workbench.action.closeActiveEditor");
            try std.testing.expect(workbench.images.hasPending());
            var second: std.Io.Writer.Allocating = .init(allocator);
            defer second.deinit();
            try renderFrame(workbench, &second.writer);
            try std.testing.expect(std.mem.indexOf(u8, second.written(), "a=d,d=I") != null);
        }
    };
}
