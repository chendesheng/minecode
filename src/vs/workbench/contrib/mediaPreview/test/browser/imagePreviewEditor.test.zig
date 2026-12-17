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

    var webp = FakeHost{ .contents = "RIFF\x00\x00\x00\x00WEBPVP8 " };
    const unsupported = try createEditor(&webp);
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
    };
}
