// Port of `src/vs/workbench/services/editor/browser/editorPaneService.ts`.
// The descriptor event and set live with the window's registry in Zig.
const std = @import("std");
const IEditorPaneService = @import("../common/editorPaneService.zig").IEditorPaneService;
const Emitter = @import("../../../../base/common/event.zig").Emitter;

pub const EditorPaneService = struct {
    instantiated: std.StringHashMapUnmanaged(void) = .empty,
    on_will_instantiate_editor_pane: Emitter([]const u8),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) EditorPaneService {
        return .{ .allocator = allocator, .on_will_instantiate_editor_pane = .init(allocator) };
    }
    pub fn deinit(self: *EditorPaneService) void {
        self.instantiated.deinit(self.allocator);
        self.on_will_instantiate_editor_pane.deinit();
    }
    pub fn interface(self: *EditorPaneService) IEditorPaneService {
        return .{ .context = self, .on_will_instantiate_editor_pane = &self.on_will_instantiate_editor_pane, .did_instantiate = didInstantiate };
    }
    fn didInstantiate(context: *anyopaque, id: []const u8) bool {
        const self: *EditorPaneService = @ptrCast(@alignCast(context));
        return self.instantiated.contains(id);
    }
};
