// Port of the image cases in
// `src/vs/workbench/contrib/mediaPreview/test/browser/mediaPreviewEditorInputs.test.ts`.
//
// The upstream suite also covers the audio/video `MediaPlayerEditorInput`,
// webview rendering and file-dialog "Save As"; those subsystems are not ported
// (the terminal has no media playback or file dialog).

const std = @import("std");
const media_preview = @import("../../common/mediaPreview.zig");
const input_mod = @import("../../browser/imagePreviewEditorInput.zig");
const ImagePreviewEditorInput = input_mod.ImagePreviewEditorInput;
const ImagePreviewEditorInputSerializer = input_mod.ImagePreviewEditorInputSerializer;

test "imagePreviewEditorInput: read-only path identity and serialization" {
    const allocator = std.testing.allocator;
    const input = try ImagePreviewEditorInput.init(allocator, "/images/logo.png");
    defer input.deinit();
    const same = try ImagePreviewEditorInput.init(allocator, "/images/logo.png");
    defer same.deinit();
    const other = try ImagePreviewEditorInput.init(allocator, "/images/other.png");
    defer other.deinit();

    try std.testing.expectEqualStrings("workbench.input.imagePreview", input.base.type_id);
    try std.testing.expectEqualStrings(media_preview.IMAGE_PREVIEW_EDITOR_ID, input.base.editor_id.?);
    try std.testing.expect(@import("../../../customEditor/common/customEditor.zig").isCustomEditorCompatibleInput(&input.base));
    try std.testing.expectEqualStrings(media_preview.IMAGE_PREVIEW_EDITOR_ID, input.base.custom_editor_view_type.?);
    try std.testing.expectEqualStrings("logo.png", input.base.getName());
    try std.testing.expect(input.base.isReadonly());
    try std.testing.expect(input.base.matches(.{ .input = &same.base }));
    try std.testing.expect(!input.base.matches(.{ .input = &other.base }));
    try std.testing.expect(input.base.matches(.{ .untyped = .{
        .resource = "/images/logo.png",
        .editor_id = media_preview.IMAGE_PREVIEW_EDITOR_ID,
    } }));
    try std.testing.expect(!input.base.matches(.{ .untyped = .{
        .resource = "/images/logo.png",
        .editor_id = "default",
    } }));

    var serializer = ImagePreviewEditorInputSerializer.init(allocator);
    const interface = serializer.interface();
    const serialized = (try interface.serialize(interface.context, &input.base, allocator)).?;
    defer allocator.free(@constCast(serialized));
    try std.testing.expectEqualStrings("/images/logo.png", serialized);
    const restored = (try interface.deserialize(interface.context, serialized)).?;
    const restored_input: *ImagePreviewEditorInput = @ptrCast(@alignCast(restored.impl.?));
    defer restored_input.deinit();
    try std.testing.expectEqualStrings("/images/logo.png", restored_input.base.resource.?);
}

const FileEditorInput = @import("../../../files/browser/editors/fileEditorInputTerminal.zig").FileEditorInput;
const FileEditorSerializer = @import("../../../files/browser/editors/fileEditorInputTerminal.zig").FileEditorSerializer;
const editor_factory = @import("../../../../common/editor/editorFactory.zig");
const seedBinary = window_fixture.seedBinary;
const test_png_1x1 = window_fixture.test_png_1x1;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

/// Exercise the installed commands and real group lifecycle through the desktop test window.
pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    return struct {
        test "Workbench: session serialization restores image tabs" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedBinary(allocator, io, &tmp, "logo.png", &test_png_1x1);
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var registry = editor_factory.EditorFactoryRegistry.init(allocator);
            defer registry.deinit();
            var file_serializer = FileEditorSerializer.init(allocator, io);
            defer file_serializer.deinit();
            _ = try registry.registerEditorSerializer(FileEditorInput.TYPE_ID, file_serializer.interface());
            var image_serializer = ImagePreviewEditorInputSerializer.init(allocator);
            _ = try registry.registerEditorSerializer(ImagePreviewEditorInput.ID, image_serializer.interface());

            var serialized = try workbench.part.createState(allocator, &registry);
            defer serialized.deinit(allocator);

            const Probe = struct {
                serializer: *ImagePreviewEditorInputSerializer,
                started: bool = false,
                fn create(context: *anyopaque, accessor: @import("../../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !editor_factory.IEditorSerializer {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    const lifecycle = try accessor.get(@import("../../../../services/lifecycle/common/lifecycle.zig").lifecycle_service_id);
                    try std.testing.expectEqual(.Ready, lifecycle.phase());
                    self.started = true;
                    return self.serializer.interface();
                }
            };
            var probe = Probe{ .serializer = &image_serializer };
            var restore_registry = editor_factory.EditorFactoryRegistry.init(allocator);
            defer restore_registry.deinit();
            try restore_registry.registerEditorSerializerFactory(ImagePreviewEditorInput.ID, .{ .context = &probe, .create = Probe.create });
            try std.testing.expect(!probe.started);
            try std.testing.expect(restore_registry.getEditorSerializerByType(ImagePreviewEditorInput.ID) == null);
            const restored_window = try TestWindow.initWithOptions(allocator, io, &.{}, 40, 12, .{}, .{ .data = serialized, .registry = &restore_registry });
            const restored = restored_window.workbench;
            defer restored_window.deinit();
            try std.testing.expect(probe.started);
            const restored_tab = restored.activeTab().?;
            try std.testing.expect(restored_tab.isImage());
            try std.testing.expectEqualStrings("logo.png", restored_tab.input.getName());
        }
    };
}
