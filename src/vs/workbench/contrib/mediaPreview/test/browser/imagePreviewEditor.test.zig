// Port of the portable cases in
// `src/vs/workbench/contrib/mediaPreview/test/browser/imagePreviewEditor.test.ts`.
//
// Upstream drives real `<img>`/canvas decoding and deferred file reads. The
// terminal controller is synchronous and takes a host boundary; these tests
// cover the same load/reload/LFS/failure outcomes with a fake host. The
// mounted cases below cover file changes, group identity and reopening
// the preview's own input in a text editor.

const std = @import("std");
const image_preview_editor = @import("../../browser/imagePreviewEditor.zig");
const mediaImage = @import("../../common/mediaImage.zig");
const viewer_mod = @import("../../browser/imageViewer.zig");
const Allocator = std.mem.Allocator;
const ImagePreviewEditor = image_preview_editor.ImagePreviewEditor;
const Host = image_preview_editor.Host;
const FileContent = image_preview_editor.FileContent;
const message_read_error = image_preview_editor.message_read_error;
const message_unsupported = image_preview_editor.message_unsupported;
const message_git_lfs = image_preview_editor.message_git_lfs;
const message_empty = image_preview_editor.message_empty;

const png_1x1 = [_]u8{
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
    0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
    0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
    0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
    0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
    0x44, 0xAE, 0x42, 0x60, 0x82,
};

const FakeHost = struct {
    contents: []const u8 = &png_1x1,
    read_error: bool = false,
    show_error: bool = false,
    reads: usize = 0,
    clears: usize = 0,
    shown_width: usize = 0,
    shown_height: usize = 0,

    fn read(context: *anyopaque, allocator: Allocator, _: []const u8) anyerror!FileContent {
        const self: *FakeHost = @ptrCast(@alignCast(context));
        self.reads += 1;
        if (self.read_error) return error.FileNotFound;
        const bytes = try allocator.dupe(u8, self.contents);
        return .{ .bytes = bytes, .size = bytes.len };
    }

    fn show(context: *anyopaque, decoded: mediaImage.Decoded) anyerror!void {
        const self: *FakeHost = @ptrCast(@alignCast(context));
        var owned = decoded;
        defer owned.deinit(std.testing.allocator);
        if (self.show_error) return error.WriteFailed;
        self.shown_width = owned.width;
        self.shown_height = owned.height;
    }

    fn clear(context: *anyopaque) void {
        const self: *FakeHost = @ptrCast(@alignCast(context));
        self.clears += 1;
    }

    fn host(self: *FakeHost) Host {
        return .{ .context = self, .read = read, .show = show, .clear = clear };
    }
};

fn createEditor(fake: *FakeHost) !*ImagePreviewEditor {
    return ImagePreviewEditor.init(std.testing.allocator, fake.host(), "image.png");
}

test "imagePreviewEditor: loads dimensions and file size" {
    var fake = FakeHost{};
    const editor = try createEditor(&fake);
    defer editor.deinit();
    try std.testing.expect(editor.hasImage());
    try std.testing.expectEqual(@as(usize, 1), editor.naturalSize().?.width);
    try std.testing.expectEqual(png_1x1.len, editor.file_size.?);
    try std.testing.expect(editor.message == null);
    try std.testing.expectEqual(@as(usize, 1), fake.shown_width);
}

test "imagePreviewEditor: reports read, format, LFS and empty failures" {
    var read_error = FakeHost{ .read_error = true };
    const unreadable = try createEditor(&read_error);
    defer unreadable.deinit();
    try std.testing.expectEqualStrings(message_read_error, unreadable.message.?);
    try std.testing.expect(!unreadable.hasImage());

    var avif = FakeHost{ .contents = "\x00\x00\x00\x18ftypavif" };
    const unsupported = try createEditor(&avif);
    defer unsupported.deinit();
    try std.testing.expectEqualStrings(message_unsupported, unsupported.message.?);

    var lfs = FakeHost{ .contents = "version https://git-lfs.github.com/spec/v1\noid sha256:00\nsize 1\n" };
    const pointer = try createEditor(&lfs);
    defer pointer.deinit();
    try std.testing.expectEqualStrings(message_git_lfs, pointer.message.?);

    var empty = FakeHost{ .contents = "" };
    const empty_editor = try createEditor(&empty);
    defer empty_editor.deinit();
    try std.testing.expectEqualStrings(message_empty, empty_editor.message.?);
}

test "imagePreviewEditor: decodes WebP images and reports their size" {
    if (!mediaImage.magickwand_available) return error.SkipZigTest;
    const fixture = @embedFile("../common/fixtures/rgba-lossless.webp");
    var fake = FakeHost{ .contents = fixture };
    const editor = try createEditor(&fake);
    defer editor.deinit();
    try std.testing.expect(editor.hasImage());
    try std.testing.expectEqual(@as(usize, 2), editor.naturalSize().?.width);
    try std.testing.expectEqual(@as(usize, 2), editor.naturalSize().?.height);
    try std.testing.expectEqual(fixture.len, editor.file_size.?);
    try std.testing.expectEqual(@as(usize, 2), fake.shown_width);
    try std.testing.expectEqual(@as(usize, 2), fake.shown_height);
}

test "imagePreviewEditor: SVG reports intrinsic dimensions and original file size" {
    if (!mediaImage.magickwand_available) return error.SkipZigTest;
    var fake = FakeHost{ .contents = "<svg width='48' height='16'><circle r='8'/></svg>" };
    const editor = try ImagePreviewEditor.init(std.testing.allocator, fake.host(), "badge.svg");
    defer editor.deinit();
    try std.testing.expect(editor.hasImage());
    try std.testing.expectEqual(fake.contents.len, editor.file_size.?);
    try std.testing.expectEqual(@as(usize, 48), fake.shown_width);
    try std.testing.expectEqual(@as(usize, 16), fake.shown_height);
}

test "imagePreviewEditor: reload preserves the view state for the view to apply" {
    var fake = FakeHost{};
    const editor = try createEditor(&fake);
    defer editor.deinit();
    const viewport = viewer_mod.CellRect{ .cols = 20, .rows = 10 };
    const cell = viewer_mod.CellSize{ .width_px = 8, .height_px = 16 };
    editor.setScale(.{ .number = 3 }, viewport, cell);

    editor.reload();
    try std.testing.expect(editor.pending_view_state != null);
    editor.applyPendingViewState(viewport, cell);
    try std.testing.expect(editor.viewer.scale.eql(.{ .number = 3 }));
    try std.testing.expectEqual(@as(usize, 2), fake.reads);
    try std.testing.expectEqual(@as(usize, 2), fake.clears);
}

test "imagePreviewEditor: a failed show leaves no image and reports a read error" {
    var fake = FakeHost{ .show_error = true };
    const editor = try createEditor(&fake);
    defer editor.deinit();
    try std.testing.expect(!editor.hasImage());
    try std.testing.expectEqualStrings(message_read_error, editor.message.?);
}

const Io = std.Io;
const ui = @import("ui");
const seedBinary = window_fixture.seedBinary;
const seedFile = window_fixture.seedFile;
const test_png_1x1 = window_fixture.test_png_1x1;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

/// Exercise the installed commands and real group lifecycle through the desktop test window.
pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    return struct {
        fn paneTextAlloc(allocator: Allocator, pane: *@import("../../browser/imagePreviewPane.zig").ImagePreviewPane) ![]u8 {
            const root = pane.body.element orelse return allocator.alloc(u8, 0);
            return root.textContentAlloc(allocator);
        }

        fn hasPalettePick(wb: anytype, allocator: Allocator, command_id: []const u8) !bool {
            const source = wb.commands.source();
            const picks = try source.get_picks(source.context, allocator);
            defer allocator.free(picks);
            for (picks) |pick| {
                if (std.mem.eql(u8, pick.command_id, command_id)) return true;
            }
            return false;
        }

        fn pumpConfigUpdatesForTests(wb: anytype) !void {
            const config = wb.configuration orelse return;
            const time_compat = @import("../../../../../base/common/timeCompat.zig");
            const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (config.updates.items.len != 0 or config.update_group.token.load(.acquire) != null) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (time_compat.milliTimestamp(std.testing.io) >= deadline) return error.TestExpectedOperationCompletion;
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        }

        fn chooseContextMenuSubmenuItem(wb: anytype, submenu_label: []const u8, item_label: []const u8) !void {
            const service = &wb.context_menu_service;
            try std.testing.expect(service.handleKey(&.{ .key = .home }));
            const count = service.current.?.items.items.len;
            var opened = false;
            for (0..count) |_| {
                if (service.current.?.popup.?.focusedItem()) |item| {
                    if (std.mem.eql(u8, item.label, submenu_label)) {
                        try std.testing.expect(service.handleKey(&.{ .key = .right }));
                        opened = true;
                        break;
                    }
                }
                try std.testing.expect(service.handleKey(&.{ .key = .down }));
            }
            if (!opened) return error.TestUnexpectedResult;
            for (0..16) |_| {
                if (service.current.?.popup.?.focusedItem()) |item| {
                    if (std.mem.eql(u8, item.label, item_label)) {
                        try std.testing.expect(service.handleKey(&.{ .key = .enter }));
                        return;
                    }
                }
                try std.testing.expect(service.handleKey(&.{ .key = .down }));
            }
            return error.TestUnexpectedResult;
        }

        test "Workbench: image files open in an image preview tab without touching the file" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedBinary(allocator, io, &tmp, "logo.png", &test_png_1x1);
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const tab = workbench.activeTab().?;
            try std.testing.expect(tab.isImage());
            try std.testing.expect(tab.image_input != null);
            try std.testing.expect(tab.file_input == null);
            try std.testing.expect(tab.editor.read_only);
            try std.testing.expectEqualStrings("logo.png", tab.input.getName());

            // No kitty support: the pane renders the message instead of alt/binary text.
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const message_text = try paneTextAlloc(allocator, @import("../../browser/imagePreviewPane.zig").fromTab(tab).?);
            defer allocator.free(message_text);
            try std.testing.expect(std.mem.indexOf(u8, message_text, "kitty graphics") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "kitty graphics") != null);

            // Ctrl-S is a no-op for image tabs.
            try workbench.commands.execute("workbench.action.files.save");
            const bytes = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4096));
            defer allocator.free(bytes);
            try std.testing.expectEqualSlices(u8, &test_png_1x1, bytes);

            // The message button acts on the pane's input even when another group
            // becomes active before the action finishes.
            const source = workbench.activePane().?;
            const message = tab.registered_pane.?.body.* orelse return error.ExpectedImageMessage;
            try std.testing.expectEqual(message, workbench.ui_window.document().focusedElement());
            _ = try workbench.group_actions.newEmptyGroup(.RIGHT);
            const other_path = try seedBinary(allocator, io, &tmp, "other.png", &test_png_1x1);
            defer allocator.free(other_path);
            try workbench.openPath(other_path);
            const other = workbench.activePane().?;
            var enter: ui.KeyEvent = .{ .key = .enter };
            try std.testing.expect(!ui.event.dispatchSyntheticKey(message, &enter));
            try std.testing.expect(!source.activeTab().?.isImage());
            try std.testing.expectEqualStrings("logo.png", source.activeTab().?.input.getName());
            try std.testing.expect(other.activeTab().?.isImage());
        }

        test "Workbench: image preview plays GIFs on startup, reload and interactive open" {
            if (!mediaImage.magickwand_available) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedBinary(allocator, io, &tmp, "movie.gif", @embedFile("../common/fixtures/two-frame.gif"));
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 40, 12);
            defer window.deinit();
            const wb = window.workbench;
            Desktop.setImageProtocol(wb, .unicode_placeholders);
            const preview = @import("../../browser/imagePreviewPane.zig");
            const time = @import("../../../../../base/common/timeCompat.zig");
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            var requested = false;
            wb.ui_window.setPresentationScheduler(.{ .context = &requested, .request = struct {
                fn request(context: *anyopaque) void {
                    const flag: *bool = @ptrCast(context);
                    flag.* = true;
                }
            }.request });
            defer wb.ui_window.setPresentationScheduler(null);

            const other = try seedBinary(allocator, io, &tmp, "other.gif", @embedFile("../common/fixtures/two-frame.gif"));
            defer allocator.free(other);
            const Open = enum { startup, reload, interactive };
            for ([_]Open{ .startup, .reload, .interactive }) |mode| {
                if (mode == .interactive) try wb.editor_api.requestOpenEditor(other, .{}, .active);
                const pane = preview.fromTab(wb.activeTab().?).?;
                if (mode == .reload) pane.reload();
                if (mode == .interactive) {
                    try std.testing.expect(pane.usesPath(other));
                    try std.testing.expect(pane.hasPendingLoad());
                    const limit = time.milliTimestamp(io) + 2000;
                    while (pane.hasPendingLoad() and time.milliTimestamp(io) < limit) {
                        _ = wb.window_events.dispatch(time.milliTimestamp(io));
                        try io.sleep(.fromMilliseconds(1), .awake);
                    }
                    try std.testing.expect(!pane.hasPendingLoad());
                }
                out.clearRetainingCapacity();
                try renderFrame(wb, &out.writer);
                try std.testing.expectEqual(1, std.mem.count(u8, out.written(), "a=t,f=100,"));
                try std.testing.expectEqual(0, std.mem.count(u8, out.written(), "a=f,"));
                pane.zoomIn();
                try renderFrame(wb, &out.writer);
                requested = false;
                const deadline = time.milliTimestamp(io) + 2000;
                while (time.milliTimestamp(io) < deadline) {
                    _ = wb.window_events.dispatch(time.milliTimestamp(io));
                    if (requested) {
                        requested = false;
                        try renderFrame(wb, &out.writer);
                        if (std.mem.indexOf(u8, out.written(), "a=f,") != null) break;
                    }
                    try io.sleep(.fromMilliseconds(1), .awake);
                }
                try std.testing.expectEqual(1, std.mem.count(u8, out.written(), "a=f,f=100,r=1,"));
                try std.testing.expectEqual(1, std.mem.count(u8, out.written(), "a=t,f=100,"));
            }
        }

        test "Workbench: image preview opens the bound text input on button click" {
            const allocator = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedBinary(allocator, std.testing.io, &tmp, "message.png", &test_png_1x1);
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, std.testing.io, &.{path}, 72, 18);
            defer window.deinit();
            const wb = window.workbench;
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            const pane = @import("../../browser/imagePreviewPane.zig").fromTab(wb.activeTab().?).?;
            const button = pane.button_node.?.boundingRect();
            const x = button.x.snap() + button.w.snap() / 2;
            const y = button.y.snap() + button.h.snap() / 2;
            const down = ui.MouseEvent{ .kind = .down, .button = .left, .x = x, .y = y };
            try TestWindow.dispatchWindowPointer(wb, down);
            try TestWindow.dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = 0, .y = 0 });
            try std.testing.expect(wb.activeTab().?.isImage());
            try TestWindow.dispatchWindowPointer(wb, down);
            try std.testing.expect(wb.activeTab().?.isImage());
            try TestWindow.dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = x, .y = y });
            try std.testing.expect(!wb.activeTab().?.isImage());
            try std.testing.expectEqualStrings("message.png", wb.activeTab().?.input.getName());
        }

        test "Workbench: image files reload on change and open in a text editor" {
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
            const tab = workbench.activeTab().?;
            const pane = @import("../../browser/imagePreviewPane.zig").fromTab(tab).?;
            const before = pane.editor.load_id;

            var frame_requested = false;
            workbench.ui_window.setPresentationScheduler(.{ .context = &frame_requested, .request = struct {
                fn request(ctx: *anyopaque) void {
                    const requested: *bool = @ptrCast(@alignCast(ctx));
                    requested.* = true;
                }
            }.request });
            defer workbench.ui_window.setPresentationScheduler(null);
            workbench.disk_resource_provider.emitFileChanges(&.{.{ .type = .UPDATED, .resource = path }});
            try std.testing.expect(pane.editor.load_id > before);
            try std.testing.expect(frame_requested);

            try @import("../../browser/mediaPreviewActions.zig").reopenActiveImageAsText(workbench.editor_api);
            const text_tab = workbench.activeTab().?;
            try std.testing.expect(!text_tab.isImage());
            try std.testing.expectEqualStrings("logo.png", text_tab.input.getName());

            // The typed replacement targets its own group even when the text model
            // is already open in another group, instead of revealing that group.
            const source = workbench.activePane().?;
            _ = try workbench.group_actions.newEmptyGroup(.RIGHT);
            const target = workbench.activePane().?;
            try workbench.openPath(path);
            try std.testing.expect(workbench.activeTab().?.isImage());
            try workbench.commands.execute("imagePreview.openInTextEditor");
            try std.testing.expect(workbench.activePane().? == target);
            try std.testing.expect(!workbench.activeTab().?.isImage());
            try std.testing.expectEqual(@as(usize, 1), target.group.model.count());
            try std.testing.expectEqual(@as(usize, 2), workbench.groupCount());
            try std.testing.expect(source.activeTab().?.editor.model == workbench.activeTab().?.editor.model);
        }

        test "Workbench: SVG image preview and source text switch through title actions and commands" {
            if (!mediaImage.magickwand_available) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"16\" height=\"8\"><rect width=\"16\" height=\"8\" fill=\"#ff0000\"/></svg>";
            const path = try seedBinary(allocator, io, &tmp, "badge.svg", svg);
            defer allocator.free(path);

            const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try TestWindow.restoreContributions(wb);
            const pane = wb.activePane().?;
            const group_id = pane.group.id;
            try std.testing.expect(wb.activeTab().?.isImage());
            try std.testing.expectEqualStrings("imagePreview.previewEditor", wb.activeTab().?.input.editor_id.?);
            try std.testing.expectEqualStrings("workbench.editor.imagePreview", wb.editor_api.activeEditorPane().?.getId());
            try std.testing.expectEqualStrings("workbench.editor.imagePreview", wb.context_keys.getValue("activeEditor").string);
            try std.testing.expectEqualStrings(".svg", wb.context_keys.getValue("resourceExtname").string);
            try std.testing.expect(wb.context_keys.getValue("activeImagePreview").boolean);

            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(usize, 1), pane.toolbar_hits.items.len);
            try std.testing.expectEqualStrings("imagePreview.reopenAsText", pane.toolbar_hits.items[0].id);
            try std.testing.expectEqualStrings("imagePreview.reopenAsText", pane.title_control.primaryActions()[0].id());

            // The breadcrumbs row shows the SVG path and image preview editor type.
            const control = wb.breadcrumbs.getControl(pane).?;
            try std.testing.expectEqualStrings("Image Preview", control.editor_type_label.?);
            try std.testing.expect(control.editor_type_hit != null);
            try std.testing.expect(try hasPalettePick(wb, allocator, "imagePreview.reopenAsText"));
            try std.testing.expect(!try hasPalettePick(wb, allocator, "imagePreview.reopenAsPreview"));

            // The title action reopens the same tab as source text.
            var click = ui.MouseEvent{ .kind = .down, .button = .left, .x = pane.toolbar_hits.items[0].start + 1, .y = pane.rect.y.snap() };
            try std.testing.expect(TestWindow.dispatchDomPointer(wb, &click));
            const text_tab = wb.activeTab().?;
            try std.testing.expect(!text_tab.isImage());
            try std.testing.expectEqualStrings(path, text_tab.editor.path);
            try std.testing.expectEqual(@as(usize, 1), pane.group.model.count());
            try std.testing.expectEqual(group_id, wb.activePane().?.group.id);
            var line = try text_tab.editor.model.getLineContent(1);
            defer line.deinit();
            try std.testing.expectEqualStrings(svg, line.items);
            try std.testing.expectEqualStrings("workbench.editors.files.textFileEditor", wb.context_keys.getValue("activeEditor").string);
            try std.testing.expectEqualStrings(".svg", wb.context_keys.getValue("resourceExtname").string);
            try std.testing.expect(!wb.context_keys.getValue("activeImagePreview").boolean);
            try std.testing.expect(!try hasPalettePick(wb, allocator, "imagePreview.reopenAsText"));
            try std.testing.expect(try hasPalettePick(wb, allocator, "imagePreview.reopenAsPreview"));

            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(usize, 1), pane.toolbar_hits.items.len);
            try std.testing.expectEqualStrings("imagePreview.reopenAsPreview", pane.toolbar_hits.items[0].id);
            try std.testing.expectEqualStrings("Text Editor", control.editor_type_label.?);

            // Reopen as Image Preview through the title action restores the
            // image tab in the same slot and updates the context keys.
            click.x = pane.toolbar_hits.items[0].start + 1;
            try std.testing.expect(TestWindow.dispatchDomPointer(wb, &click));
            try std.testing.expect(wb.activeTab().?.isImage());
            try std.testing.expectEqual(@as(usize, 1), pane.group.model.count());
            try std.testing.expectEqualStrings(path, wb.activeTab().?.input.resource.?);
            try std.testing.expectEqualStrings("workbench.editor.imagePreview", wb.context_keys.getValue("activeEditor").string);
            try std.testing.expectEqualStrings("Image Preview", control.editor_type_label.?);

            // The commands execute the same replacement.
            _ = try wb.commands.platform.execute("imagePreview.reopenAsText");
            try std.testing.expect(!wb.activeTab().?.isImage());
            _ = try wb.commands.platform.execute("imagePreview.reopenAsPreview");
            try std.testing.expect(wb.activeTab().?.isImage());
        }

        test "Workbench: SVG reopen action is limited to SVG and the editor type picker switches in place" {
            if (!mediaImage.magickwand_available) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"4\" height=\"4\"/>";
            const svg_path = try seedBinary(allocator, io, &tmp, "icon.svg", svg);
            defer allocator.free(svg_path);
            const png_path = try seedBinary(allocator, io, &tmp, "icon.png", &test_png_1x1);
            defer allocator.free(png_path);
            const second_svg = try seedBinary(allocator, io, &tmp, "second.svg", svg);
            defer allocator.free(second_svg);
            const settings_path = try seedFile(allocator, io, &tmp, "settings.json", "{}");
            defer allocator.free(settings_path);

            const window = try TestWindow.init(allocator, io, &.{ svg_path, png_path }, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings_path});
            try TestWindow.restoreContributions(wb);
            const pane = wb.activePane().?;
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();

            // A non-SVG image has no SVG reopen action.
            try std.testing.expect(std.mem.endsWith(u8, pane.activeTab().?.input.resource.?, ".png"));
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(usize, 0), pane.toolbar_hits.items.len);

            var svg_tab: ?*@import("../../../../browser/parts/editor/editorPane.zig").Tab = null;
            for (pane.tabs.items) |tab| {
                if (tab.isImage() and std.mem.eql(u8, tab.input.resource.?, svg_path)) svg_tab = tab;
            }
            try pane.activateTab(svg_tab orelse return error.ExpectedSvgTab);
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(usize, 1), pane.toolbar_hits.items.len);
            try std.testing.expectEqualStrings("imagePreview.reopenAsText", pane.toolbar_hits.items[0].id);

            // Switch to Text Editor from the breadcrumbs editor-type picker.
            const control = wb.breadcrumbs.getControl(pane).?;
            const breadcrumb_y = pane.rect.y.snap() + pane.titleHeight();
            const hit = control.editor_type_hit.?;
            try std.testing.expect(TestWindow.dispatchDomPointer(wb, &.{ .kind = .down, .button = .left, .x = hit.start + 1, .y = breadcrumb_y }));
            try TestWindow.chooseContextMenuItem(wb, "Text Editor");
            try std.testing.expect(!pane.activeTab().?.isImage());
            try std.testing.expectEqualStrings("Text Editor", control.editor_type_label.?);

            // Switch back to Image Preview from the picker.
            try renderFrame(wb, &frame.writer);
            const hit_back = control.editor_type_hit.?;
            try std.testing.expect(TestWindow.dispatchDomPointer(wb, &.{ .kind = .down, .button = .left, .x = hit_back.start + 1, .y = breadcrumb_y }));
            try TestWindow.chooseContextMenuItem(wb, "Image Preview");
            try std.testing.expect(pane.activeTab().?.isImage());
            try std.testing.expectEqualStrings("Image Preview", control.editor_type_label.?);

            // Set Default persists the editor association and applies it to
            // newly opened SVG files.
            try renderFrame(wb, &frame.writer);
            const default_hit = control.editor_type_hit.?;
            try std.testing.expect(TestWindow.dispatchDomPointer(wb, &.{ .kind = .down, .button = .left, .x = default_hit.start + 1, .y = breadcrumb_y }));
            try chooseContextMenuSubmenuItem(wb, "Set Default for '*.{jpg,jpe,jpeg,png,bmp,gif,ico,webp,avif,svg}'", "Text Editor");
            try pumpConfigUpdatesForTests(wb);
            try std.testing.expect(!pane.activeTab().?.isImage());
            try std.testing.expectEqualStrings("Text Editor", control.editor_type_label.?);
            try wb.openPath(second_svg);
            try std.testing.expect(!wb.activeTab().?.isImage());
            try std.testing.expectEqualStrings(second_svg, wb.activeTab().?.editor.path);

            // Restore the natural Image Preview default.
            try renderFrame(wb, &frame.writer);
            const restore_hit = control.editor_type_hit.?;
            try std.testing.expect(TestWindow.dispatchDomPointer(wb, &.{ .kind = .down, .button = .left, .x = restore_hit.start + 1, .y = breadcrumb_y }));
            try chooseContextMenuSubmenuItem(wb, "Set Default for '*.{jpg,jpe,jpeg,png,bmp,gif,ico,webp,avif,svg}'", "Image Preview");
            try pumpConfigUpdatesForTests(wb);
            try std.testing.expect(wb.activeTab().?.isImage());
            try std.testing.expectEqualStrings("Image Preview", control.editor_type_label.?);
        }

        test "Workbench: relative SVG paths still get the preview and source actions" {
            if (!mediaImage.magickwand_available) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"4\" height=\"4\"/>";
            const path = try seedFile(allocator, io, &tmp, "relative.svg", svg);
            defer allocator.free(path);

            const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            const pane = wb.activePane().?;
            try std.testing.expect(wb.activeTab().?.isImage());
            try std.testing.expectEqualStrings(".svg", wb.context_keys.getValue("resourceExtname").string);
            try std.testing.expectEqualStrings("workbench.editor.imagePreview", wb.context_keys.getValue("activeEditor").string);
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(usize, 1), pane.toolbar_hits.items.len);
            try std.testing.expectEqualStrings("imagePreview.reopenAsText", pane.toolbar_hits.items[0].id);
            const control = wb.breadcrumbs.getControl(pane).?;
            try std.testing.expectEqualStrings("Image Preview", control.editor_type_label.?);
            _ = try wb.commands.platform.execute("imagePreview.reopenAsText");
            try std.testing.expect(!wb.activeTab().?.isImage());
            _ = try wb.commands.platform.execute("imagePreview.reopenAsPreview");
            try std.testing.expect(wb.activeTab().?.isImage());
        }

        test "Workbench: SVG reopen commands replace selected tabs and preserve their order" {
            if (!mediaImage.magickwand_available) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"4\" height=\"4\"/>";
            const first = try seedBinary(allocator, io, &tmp, "first.svg", svg);
            defer allocator.free(first);
            const second = try seedBinary(allocator, io, &tmp, "second.svg", svg);
            defer allocator.free(second);
            const third = try seedBinary(allocator, io, &tmp, "third.svg", svg);
            defer allocator.free(third);

            const Tab = @import("../../../../browser/parts/editor/editorPane.zig").Tab;
            const tabForPath = struct {
                fn find(pane: anytype, path: []const u8) ?*Tab {
                    for (pane.tabs.items) |tab| {
                        if (tab.input.resource) |resource| {
                            if (std.mem.eql(u8, resource, path)) return tab;
                        }
                    }
                    return null;
                }
            }.find;

            const window = try TestWindow.init(allocator, io, &.{ first, second, third }, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            const pane = wb.activePane().?;
            try pane.activateTab(pane.tabs.items[1]);
            try std.testing.expectEqualStrings(second, wb.activeTab().?.input.resource.?);
            const active_input = pane.activeTab().?.input;
            try pane.group.model.setSelection(active_input, &.{pane.tabs.items[0].input});
            _ = try wb.commands.platform.execute("imagePreview.reopenAsText");
            try std.testing.expectEqual(@as(usize, 3), pane.group.model.count());
            try std.testing.expect(!pane.activeTab().?.isImage());
            try std.testing.expectEqualStrings(second, pane.activeTab().?.editor.path);
            try std.testing.expect(!tabForPath(pane, first).?.isImage());
            try std.testing.expect(!tabForPath(pane, second).?.isImage());
            try std.testing.expect(tabForPath(pane, third).?.isImage());

            const editors = try pane.group.model.getEditors(allocator, .SEQUENTIAL, false);
            defer allocator.free(editors);
            try std.testing.expectEqual(@as(usize, 3), editors.len);
            try std.testing.expectEqualStrings(first, editors[0].resource.?);
            try std.testing.expectEqualStrings(second, editors[1].resource.?);
            try std.testing.expectEqualStrings(third, editors[2].resource.?);

            try pane.group.model.setSelection(pane.activeTab().?.input, &.{tabForPath(pane, first).?.input});
            _ = try wb.commands.platform.execute("imagePreview.reopenAsPreview");
            try std.testing.expectEqual(@as(usize, 3), pane.group.model.count());
            try std.testing.expect(tabForPath(pane, first).?.isImage());
            try std.testing.expect(tabForPath(pane, second).?.isImage());
            try std.testing.expect(tabForPath(pane, third).?.isImage());
            try std.testing.expectEqualStrings(second, pane.activeTab().?.input.resource.?);
        }
    };
}
