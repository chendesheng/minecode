// Port of the result and context lifetime in
// src/vs/workbench/contrib/mergeEditor/browser/view/mergeEditor.ts.
// The terminal mounts a merge session on the ordinary result tab. The
// shared window key service scopes commands to the active pane in place
// of a browser context scoped to the merge editor element. The active
// result shows its conflict count in the terminal status entry.
const editor = @import("../../../../common/editor.zig");
const Tab = @import("../../../../browser/parts/editor/editorPane.zig").Tab;
const EditorInput = @import("../../../../common/editor/editorInput.zig").EditorInput;
const IStatusbarService = @import("../../../../services/statusbar/browser/statusbar.zig").IStatusbarService;
const IEditorService = @import("../../../../services/editor/common/editorService.zig").IEditorService;
const keys = @import("../../../../../platform/contextkey/common/contextkey.zig");
const Subscription = @import("../../../../../base/common/event.zig").SignalSubscription;
const MergeEditorInput = @import("../mergeEditorInput.zig").MergeEditorInput;
const EditorOpening = @import("../../../../services/editor/browser/editorService.zig").EditorOpening;
const text_files = @import("../../../../services/textfile/common/textFileService.zig");

pub const MergeEditor = struct {
    tab: ?*Tab = null,
    input: MergeEditorInput = undefined,
    editors: IEditorService = undefined,
    is_merge: keys.IContextKey = undefined,
    active_changed: Subscription = undefined,
    disposing: Subscription = undefined,
    statusbar: IStatusbarService = undefined,
    active: bool = false,

    /// Resolve against the active result document. A failed input must not
    /// install a merge scope or leave model listeners on the ordinary tab.
    pub fn setInput(self: *MergeEditor, resources: MergeEditorInput.Resources, opening: *EditorOpening, editors: IEditorService, context: keys.IContextKeyService) !void {
        if (self.tab != null) return error.InvalidMergeResult;
        self.input = .{ .resources = resources };
        errdefer self.input.deinit();
        try self.input.ensureResultFile(opening.io);
        try opening.openPathWithOptions(resources.result, .{ .force_text = true });
        const group = opening.part.activeView() orelse return error.InvalidMergeResult;
        const tab = group.activeTab() orelse return error.InvalidMergeResult;
        const file = tab.file_input orelse return error.InvalidMergeResult;
        if (tab.merge_editor != null or file.document != tab.editor.document or
            !text_files.samePath(opening.allocator, opening.io, file.document.path, resources.result))
            return error.InvalidMergeResult;

        _ = try self.input.resolve(opening.allocator, opening.io, file.document, if (opening.configuration) |config| config.* else null);
        self.is_merge = try context.createKey("isMergeEditor", .{ .boolean = false });
        errdefer self.is_merge.dispose();
        self.active_changed = try editors.on_did_active_editor_change.listenDisposable(self, onActiveEditor);
        errdefer self.active_changed.dispose();
        self.disposing = try tab.interface().on_will_dispose.?.listenDisposable(self, onDispose);
        self.tab = tab;
        self.editors = editors;
        self.statusbar = opening.statusbar.*;
        tab.merge_editor = self.interface();
        self.updateActive();
    }

    pub fn interface(self: *MergeEditor) editor.IMergeEditor {
        return .{ .context = self, .run = run };
    }

    fn onActiveEditor(_: ?*EditorInput, self: *MergeEditor) !void {
        self.updateActive();
    }

    fn updateActive(self: *MergeEditor) void {
        const pane = self.editors.activeEditorPane();
        self.active = if (pane) |p| if (p.merge_editor) |merge| merge.context == @as(*anyopaque, @ptrCast(self)) else false else false;
        self.is_merge.set(.{ .boolean = self.active });
        self.updateStatus();
    }

    fn updateStatus(self: *MergeEditor) void {
        var buffer: [128]u8 = undefined;
        self.statusbar.showHint(if (self.active) self.input.input_model.?.stateText(&buffer) else "");
    }

    fn run(context: *anyopaque, action: editor.IMergeEditor.Action) !void {
        const self: *MergeEditor = @ptrCast(@alignCast(context));
        if (!self.active) return;
        const session = self.input.input_model.?;
        switch (action) {
            .next => _ = session.nextConflict(),
            .previous => _ = session.previousConflict(),
            .toggle_input1 => try session.toggleConflict(session.active_conflict, .input1),
            .toggle_input2 => try session.toggleConflict(session.active_conflict, .input2),
        }
        self.updateStatus();
    }

    fn onDispose(_: void, self: *MergeEditor) !void {
        self.deinit();
    }

    pub fn deinit(self: *MergeEditor) void {
        const tab = self.tab orelse return;
        self.tab = null;
        tab.merge_editor = null;
        self.disposing.dispose();
        self.active_changed.dispose();
        self.is_merge.reset();
        self.is_merge.dispose();
        if (self.active) {
            self.active = false;
            self.updateStatus();
        }
        self.input.deinit();
    }
};
