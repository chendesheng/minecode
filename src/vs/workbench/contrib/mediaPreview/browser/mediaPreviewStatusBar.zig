// Port of `src/vs/workbench/contrib/mediaPreview/browser/mediaPreviewStatusBar.ts`.
//
// Upstream contributes three right-aligned status entries (zoom, dimensions,
// file size) and updates them when the active media preview changes. The
// terminal controller keeps that shape and observes active editor/control
// changes. Terminal image-load and zoom events refresh the active preview.

const std = @import("std");
const Allocator = std.mem.Allocator;

const statusbar_part = @import("../../../browser/parts/statusbar/statusbarPart.zig");
const statusbar = @import("../../../services/statusbar/browser/statusbar.zig");
const viewer_mod = @import("imageViewer.zig");
const files = @import("../../../../platform/files/common/files.zig");

const StatusbarService = statusbar_part.StatusbarService;
const EntryAccessor = statusbar_part.EntryAccessor;
const StatusbarEntry = statusbar.StatusbarEntry;
const editor_service = @import("../../../services/editor/common/editorService.zig");
const active = @import("activeMediaPreview.zig");
const Image = @import("imagePreviewPane.zig").ImagePreviewPane;

pub const SELECT_IMAGE_ZOOM_LEVEL_COMMAND_ID = "imagePreview.selectZoomLevel";

pub const ZoomLabel = struct {
    buffer: [32]u8 = undefined,

    pub fn format(self: *ZoomLabel, scale: viewer_mod.Scale) []const u8 {
        return switch (scale) {
            .fit => "Whole Image",
            .number => |value| std.fmt.bufPrint(&self.buffer, "{d}%", .{@as(i64, @intFromFloat(@round(value * 100)))}) catch "100%",
        };
    }
};

pub const Info = struct {
    scale: ?viewer_mod.Scale = null,
    dimensions: ?viewer_mod.PixelSize = null,
    file_size: ?usize = null,
};

pub const MediaPreviewStatus = struct {
    pub const ID = "workbench.contrib.mediaPreviewStatusBar";
    pub const Dependencies = struct { allocator: Allocator, statusbar: *StatusbarService };
    allocator: Allocator,
    statusbar: *StatusbarService,
    observer: active.ActiveInnerEditorPane,
    metadata_event: ?*@import("../../../../base/common/event.zig").Emitter(void) = null,
    metadata_listener: ?usize = null,
    zoom: ?EntryAccessor = null,
    dimensions: ?EntryAccessor = null,
    file_size: ?EntryAccessor = null,
    zoom_label: ZoomLabel = .{},
    dimensions_buffer: [32]u8 = undefined,
    size_buffer: [32]u8 = undefined,
    last: Info = .{},

    pub fn createContribution(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, args: *Dependencies) !@import("../../../../base/common/lifecycle.zig").IDisposable {
        const editors = try accessor.get(editor_service.editor_service_id);
        const self = try args.allocator.create(MediaPreviewStatus);
        self.* = .{ .allocator = args.allocator, .statusbar = args.statusbar, .observer = .{ .editors = editors.*, .context = self, .callback = showStatusOf } };
        errdefer self.deinit();
        try self.observer.onDidChangeActiveInnerEditorPane();
        return .from(MediaPreviewStatus, self, deinit);
    }

    pub fn deinit(self: *MediaPreviewStatus) void {
        self.observer.deinit();
        self.detachMetadata();
        if (self.file_size) |entry| entry.dispose();
        if (self.dimensions) |entry| entry.dispose();
        if (self.zoom) |entry| entry.dispose();
        self.allocator.destroy(self);
    }

    fn detachMetadata(self: *MediaPreviewStatus) void {
        if (self.metadata_event) |event| {
            if (self.metadata_listener) |id| event.unlisten(id);
        }
        self.metadata_event = null;
        self.metadata_listener = null;
    }

    fn onMetadataChanged(_: void, self: *MediaPreviewStatus) !void {
        try self.observer.update();
    }

    fn showStatusOf(context: *anyopaque, preview: ?*Image) void {
        const self: *MediaPreviewStatus = @ptrCast(@alignCast(context));
        const event = if (preview) |image| &image.editor.on_did_change_metadata else null;
        if (self.metadata_event != event) {
            self.detachMetadata();
            if (event) |source| {
                if (source.listen(self, onMetadataChanged)) |id| {
                    self.metadata_listener = id;
                    self.metadata_event = source;
                } else |_| {}
            }
        }
        const info = if (preview) |image| image.statusInfoPtr() else null;
        self.update(if (info) |value| value.* else null);
    }

    fn updateEntry(self: *MediaPreviewStatus, entry: *?EntryAccessor, id: []const u8, priority: f64, value: ?StatusbarEntry) void {
        if (value) |props| {
            if (entry.*) |handle| handle.update(props) else entry.* = self.statusbar.addEntry(props, id, .right, .{ .number = priority }) catch null;
        } else {
            if (entry.*) |handle| handle.dispose();
            entry.* = null;
        }
    }

    pub fn update(self: *MediaPreviewStatus, info: ?Info) void {
        const value = info orelse Info{};
        const zoom_text = if (value.scale) |scale| self.zoom_label.format(scale) else "";
        const dimensions_text = if (value.dimensions) |size|
            std.fmt.bufPrint(&self.dimensions_buffer, "{d}x{d}", .{ size.width, size.height }) catch ""
        else
            "";
        const size_text = if (value.file_size) |size|
            files.ByteSize.formatSize(&self.size_buffer, size)
        else
            "";

        self.updateEntry(&self.zoom, "status.imagePreview.zoom", 102, if (zoom_text.len == 0) null else .{
            .name = "Image Zoom",
            .text = zoom_text,
            .aria_label = zoom_text,
            .tooltip = "Select Zoom Level",
            .command = .{ .id = SELECT_IMAGE_ZOOM_LEVEL_COMMAND_ID },
        });
        self.updateEntry(&self.dimensions, "status.imagePreview.dimensions", 101, if (dimensions_text.len == 0) null else .{
            .name = "Image Dimensions",
            .text = dimensions_text,
            .aria_label = dimensions_text,
        });
        self.updateEntry(&self.file_size, "status.mediaPreview.fileSize", 100, if (size_text.len == 0) null else .{
            .name = "Media File Size",
            .text = size_text,
            .aria_label = size_text,
        });
        self.last = value;
    }
};

test "mediaPreviewStatusBar: labels match VS Code" {
    var label = ZoomLabel{};
    try std.testing.expectEqualStrings("Whole Image", label.format(.fit));
    try std.testing.expectEqualStrings("100%", label.format(.{ .number = 1 }));
    try std.testing.expectEqualStrings("150%", label.format(.{ .number = 1.5 }));
    try std.testing.expectEqualStrings("10%", label.format(.{ .number = 0.1 }));
}
