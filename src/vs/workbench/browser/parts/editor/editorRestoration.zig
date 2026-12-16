// Terminal adaptation of editor group restoration in `src/vs/workbench/browser/parts/editor/editorPart.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ui = @import("ui");
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const FileEditorInput = @import("../../../common/editor.zig").IFileEditorInput;
const groups = @import("../../../services/editor/common/editorGroupsService.zig");
const Tab = @import("editorPane.zig").Tab;
const DiffView = @import("editorPane.zig").DiffView;
const EditorMemento = @import("editorPane.zig").EditorMemento;
const EditorViewFactory = @import("editorPane.zig").EditorViewFactory;

const history = @import("../../../services/history/common/history.zig");
const EditorFactoryRegistry = @import("../../../common/editor/editorFactory.zig").EditorFactoryRegistry;

pub const PaneOptions = struct {
    view_factory: EditorViewFactory,
    window: *@import("../../../../base/common/windowDispatch.zig").Queue,
    io: Io,
    width: usize,
    height: usize,
    images: *ui.image.Runtime,
    working_copies: *@import("../../../services/workingCopy/common/workingCopyService.zig").WorkingCopyService,
    diff_options: @import("textDiffEditor.zig").Options = .{},
    editor_view_states: []const groups.SerializedEditorViewState = &.{},
    share_view_state: bool = false,
    registry: *@import("editorPaneRegistry.zig").Registry,
    on_restore: ?struct { context: *anyopaque, run: *const fn (*anyopaque, *Tab) anyerror!void } = null,
};

/// The group owns the restored view from addTab onward. The model keeps
/// its original active, pinned, sticky and preview selections.
const RestoredEditorPanes = struct {
    options: PaneOptions,
    history_service: history.IHistoryService,

    pub fn createPane(self: RestoredEditorPanes, allocator: Allocator, input: *EditorInput) !?*Tab {
        if (self.options.registry.getEditorPane(input.type_id)) |descriptor| {
            return try descriptor.createPane(input, .{ .width = self.options.width, .height = self.options.height, .restoring = true, .preserve_focus = true });
        }
        if (@import("../../../common/editor/diffEditorInput.zig").is(input)) |diff_input| {
            const diff = try DiffView.createFromInput(.{ .view_factory = self.options.view_factory, .window = self.options.window }, allocator, self.options.io, diff_input, self.options.width, self.options.height, self.options.diff_options);
            return try Tab.initDiff(allocator, diff);
        }
        const ResourceInput = @import("../../../common/editor/textResourceEditorInput.zig").TextResourceEditorInput;
        if (std.mem.eql(u8, input.type_id, ResourceInput.ID)) {
            const resource: *ResourceInput = @ptrCast(@alignCast(input.impl.?));
            const tab = try Tab.initResourceFromInput(self.options.view_factory, allocator, resource, self.options.width, self.options.height);
            resource.destroy(); // the pane now owns the deserialized reference
            return tab;
        }
        if (!std.mem.eql(u8, input.type_id, FileEditorInput.TYPE_ID)) return null;
        const file: *FileEditorInput = @ptrCast(@alignCast(input.impl.?));
        const editor = try Editor.createViewFromDocument(file.document, self.options.width, self.options.height, .{ .reserve_scrollbar = true });
        errdefer {
            editor.deinit();
            allocator.destroy(editor);
        }
        const tab = try Tab.initFromInput(self.options.view_factory, allocator, file, editor);
        tab.setImageRuntime(self.options.images);
        return tab;
    }

    pub fn didRestore(self: RestoredEditorPanes, tab: *Tab, group: u32) !void {
        try tab.view.setStatusBarVisible(false);
        if (self.options.on_restore) |callback| {
            try callback.run(callback.context, tab);
        } else {
            const text_file_model = @import("../../../services/textfile/common/textFileEditorModel.zig");
            for (0..tab.workingCopyCount()) |index| if (tab.workingCopyAt(index)) |editor| {
                self.options.working_copies.acquireWorkingCopy(text_file_model.workingCopyInterface(editor)) catch |err| switch (err) {
                    error.AlreadyRegistered => {},
                    else => return err,
                };
            };
        }
        if (tab.diff) |diff| {
            const resource = try diff.viewStateResource(tab.allocator);
            defer tab.allocator.free(resource);
            if (EditorMemento.loadEditorState(self.options.editor_view_states, group, resource, self.options.share_view_state)) |state| {
                try diff.restoreEditorViewState(state);
            } else try diff.widget.revealFirstDiff();
        }
        if (tab.multi_diff) |multi| {
            const resource = multi.source_uri;
            if (EditorMemento.loadEditorState(self.options.editor_view_states, group, resource, self.options.share_view_state)) |state| try multi.vtable.restore_editor_view_state(multi.context, state);
        } else try self.history_service.add(tab.editor.path);
    }
};

pub const restoration_id = @import("../../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(Restoration, "editorRestoration");

/// The session owns serialized data until startup returns. Consume it once,
/// after the editor factory registry has started and the parts are mounted.
pub const Restoration = struct {
    data: ?groups.SerializedEditorPart,
    panes: PaneOptions,
    configuration: @import("../../../../platform/configuration/common/configuration.zig").IConfigurationService,

    fn restore(self: *Restoration, part: anytype, factories: *EditorFactoryRegistry, history_service: history.IHistoryService) !void {
        const data = self.data orelse return error.MissingEditorState;
        self.data = null;
        try part.service.restoreSerializedEditors(data, factories);
        var panes = self.panes;
        panes.editor_view_states = data.editor_view_states;
        panes.diff_options = @import("textDiffEditor.zig").computeConfiguration(self.configuration);
        panes.share_view_state = self.configuration.getBool("workbench.editor.sharedViewState", false);
        try part.restoreEditors(RestoredEditorPanes{ .options = panes, .history_service = history_service });
    }
};

/// History needs to observe the first activation even in a fresh editor area.
pub fn restoreEditors(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, part: anytype, factories: *EditorFactoryRegistry, has_previous_state: bool) !void {
    const history_service = try accessor.get(history.history_service_id);
    if (!has_previous_state) return part.when_restored.open(part.allocator);
    const state = try accessor.get(restoration_id);
    try state.restore(part, factories, history_service.*);
}
