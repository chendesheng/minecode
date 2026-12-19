// Port of src/vs/workbench/contrib/mediaPreview/browser/activeMediaPreview.ts.
// The native image viewer is a single pane. Text diff panes expose changes
// of the focused side but do not yet host image or video editors.
const std = @import("std");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const Editor = @import("../../../services/editor/common/editorService.zig");
const Disposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const Image = @import("imagePreviewPane.zig").ImagePreviewPane;
const ImagePreviewEditor = @import("imagePreviewEditor.zig").ImagePreviewEditor;
pub const ActiveImagePreviewContext = contextkey.Expr{ .Defined = "activeImagePreview" };

pub fn getImageViewer(editors: Editor.IEditorService) ?*Image {
    const pane = editors.activeEditorPane() orelse return null;
    if (!std.mem.eql(u8, pane.getId(), ImagePreviewEditor.ID)) return null;
    return @ptrCast(@alignCast(pane.getControl() orelse return null));
}

pub const ActiveInnerEditorPane = struct {
    editors: Editor.IEditorService,
    context: *anyopaque,
    callback: *const fn (*anyopaque, ?*Image) void,
    active: ?Subscription = null,
    control: ?Subscription = null,
    disposing: ?Subscription = null,

    pub fn onDidChangeActiveInnerEditorPane(self: *ActiveInnerEditorPane) !void {
        self.active = try self.editors.on_did_active_editor_change.listenSignal(self, activeChanged);
        try self.activeChanged();
    }
    fn activeChanged(self: *ActiveInnerEditorPane) !void {
        self.detach();
        if (self.editors.activeEditorPane()) |pane| {
            if (pane.on_will_dispose) |event| self.disposing = try event.listenSignal(self, disposed);
            if (pane.on_did_change_control) |event| self.control = try event.listenSignal(self, update);
        }
        try self.update();
    }
    pub fn update(self: *ActiveInnerEditorPane) !void {
        self.callback(self.context, getImageViewer(self.editors));
    }
    fn disposed(self: *ActiveInnerEditorPane) !void {
        self.detach();
        self.callback(self.context, null);
    }
    fn detach(self: *ActiveInnerEditorPane) void {
        if (self.control) |listener| listener.dispose();
        if (self.disposing) |listener| listener.dispose();
        self.control = null;
        self.disposing = null;
    }
    pub fn deinit(self: *ActiveInnerEditorPane) void {
        self.detach();
        if (self.active) |listener| listener.dispose();
        self.active = null;
    }
};

pub const ActiveImagePreviewContextKeyContribution = struct {
    pub const ID = "workbench.contrib.activeImagePreviewContextKey";
    allocator: std.mem.Allocator,
    key: contextkey.IContextKey,
    observer: ActiveInnerEditorPane,

    pub fn createContribution(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, allocator: *std.mem.Allocator) !Disposable {
        const editors = try accessor.get(Editor.editor_service_id);
        const keys = try accessor.get(contextkey.context_key_service_id);
        const self = try allocator.create(ActiveImagePreviewContextKeyContribution);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator.*, .key = try keys.createKey("activeImagePreview", .{ .boolean = false }), .observer = .{ .editors = editors.*, .context = self, .callback = update } };
        errdefer self.key.dispose();
        errdefer self.observer.deinit();
        try self.observer.onDidChangeActiveInnerEditorPane();
        return .from(ActiveImagePreviewContextKeyContribution, self, destroy);
    }
    fn update(context: *anyopaque, preview: ?*Image) void {
        const self: *ActiveImagePreviewContextKeyContribution = @ptrCast(@alignCast(context));
        self.key.set(.{ .boolean = preview != null });
    }
    fn destroy(self: *ActiveImagePreviewContextKeyContribution) void {
        self.observer.deinit();
        self.key.dispose();
        self.allocator.destroy(self);
    }
};
