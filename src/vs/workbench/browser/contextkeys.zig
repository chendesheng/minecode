// Port of the layout, working-copy and window context bindings in
// `src/vs/workbench/browser/contextkeys.ts`. A terminal has one main window.
const contextkeys = @import("../../platform/contextkey/common/contextkey.zig");
const groups = @import("../services/editor/common/editorGroupsService.zig");
const editor_service = @import("../services/editor/common/editorService.zig");
const workspace = @import("../services/workspaces/common/workspaceContextService.zig");
const SignalSubscription = @import("../../base/common/event.zig").SignalSubscription;
const services = @import("../services/layout/browser/layoutService.zig");
const working_copy = @import("../services/workingCopy/common/workingCopyService.zig");
const descriptors = @import("../../platform/instantiation/common/descriptors.zig");
const ServicesAccessor = @import("../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const IWorkingCopy = @import("../services/workingCopy/common/workingCopy.zig").IWorkingCopy;

const std = @import("std");
const tab_focus = @import("../../editor/browser/config/tabFocus.zig");
const Editor = @import("../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

const ui = @import("ui");
const group_class = @import("workbenchCss.zig").editor_group.Class.editor_group_container;
const code_editor_service = @import("../../editor/browser/services/codeEditorService.zig");

const WindowContextKeys = struct {
    workspace_folder_count: contextkeys.IContextKey,
    editor_text_focus: contextkeys.IContextKey,
    active_editor_group_empty: contextkeys.IContextKey,
    empty_editor_group_focus: contextkeys.IContextKey,
    markdown_preview_focus: contextkeys.IContextKey,
    image_preview_focus: contextkeys.IContextKey,
    text_input_focus: contextkeys.IContextKey,
    editor_tab_moves_focus: contextkeys.IContextKey,
    in_inline_edits_preview_editor: contextkeys.IContextKey,
    editor_lang_id: contextkeys.IContextKey,
    editor_has_code_lens_provider: contextkeys.IContextKey,
    editor_has_code_actions_provider: contextkeys.IContextKey,
    supported_code_actions: contextkeys.IContextKey,
    has_word_highlights: contextkeys.IContextKey,
    hover_visible: contextkeys.IContextKey,
    hover_focused: contextkeys.IContextKey,
    markers_navigation_visible: contextkeys.IContextKey,
    find_widget_visible: contextkeys.IContextKey,
    suggest_widget_visible: contextkeys.IContextKey,
    reference_search_visible: contextkeys.IContextKey,
    linked_editing_visible: contextkeys.IContextKey,
    standalone_color_picker_visible: contextkeys.IContextKey,
    standalone_color_picker_focused: contextkeys.IContextKey,
    selection_has_diagnostics: contextkeys.IContextKey,
    in_reference_search_editor: contextkeys.IContextKey,
    in_snippet_mode: contextkeys.IContextKey,
    has_next_tabstop: contextkeys.IContextKey,
    has_prev_tabstop: contextkeys.IContextKey,
    in_snippet_choice: contextkeys.IContextKey,
    message_visible: contextkeys.IContextKey,
    editor_has_rename_provider: contextkeys.IContextKey,
    rename_input_visible: contextkeys.IContextKey,
    rename_preview: contextkeys.IContextKey,
    editor_has_signature_help_provider: contextkeys.IContextKey,
    parameter_hints_visible: contextkeys.IContextKey,
    parameter_hints_multiple: contextkeys.IContextKey,
    quick_diff_decoration_count: contextkeys.IContextKey,
    dirty_diff_visible: contextkeys.IContextKey,
    editor_read_only: contextkeys.IContextKey,
    legacy_editor_read_only: contextkeys.IContextKey,

    fn init(service: contextkeys.IContextKeyService) !WindowContextKeys {
        return .{
            .workspace_folder_count = try service.createKey("workspaceFolderCount", .{ .number = 0 }),
            .editor_has_code_lens_provider = try service.createKey("editorHasCodeLensProvider", .{ .boolean = false }),
            .editor_has_code_actions_provider = try service.createKey("editorHasCodeActionsProvider", .{ .boolean = false }),
            .supported_code_actions = try service.createKey("supportedCodeAction", .{ .string = "" }),
            .has_word_highlights = try service.createKey("hasWordHighlights", .{ .boolean = false }),
            .hover_visible = try service.createKey("editorHoverVisible", .{ .boolean = false }),
            .hover_focused = try service.createKey("editorHoverFocused", .{ .boolean = false }),
            .markers_navigation_visible = try service.createKey("markersNavigationVisible", .{ .boolean = false }),
            .find_widget_visible = try service.createKey("findWidgetVisible", .{ .boolean = false }),
            .suggest_widget_visible = try service.createKey("suggestWidgetVisible", .{ .boolean = false }),
            .reference_search_visible = try service.createKey("referenceSearchVisible", .{ .boolean = false }),
            .linked_editing_visible = try service.createKey("LinkedEditingInputVisible", .{ .boolean = false }),
            .standalone_color_picker_visible = try service.createKey("standaloneColorPickerVisible", .{ .boolean = false }),
            .standalone_color_picker_focused = try service.createKey("standaloneColorPickerFocused", .{ .boolean = false }),
            .selection_has_diagnostics = try service.createKey("editorSelectionHasDiagnostics", .{ .boolean = false }),
            .in_reference_search_editor = try service.createKey("inReferenceSearchEditor", .{ .boolean = false }),
            .in_snippet_mode = try service.createKey("inSnippetMode", .{ .boolean = false }),
            .has_next_tabstop = try service.createKey("hasNextTabstop", .{ .boolean = false }),
            .has_prev_tabstop = try service.createKey("hasPrevTabstop", .{ .boolean = false }),
            .in_snippet_choice = try service.createKey("inSnippetChoice", .{ .boolean = false }),
            .editor_has_rename_provider = try service.createKey("editorHasRenameProvider", .{ .boolean = false }),
            .rename_input_visible = try service.createKey("renameInputVisible", .{ .boolean = false }),
            .rename_preview = try service.createKey("config.editor.rename.enablePreview", .{ .boolean = false }),
            .editor_has_signature_help_provider = try service.createKey("editorHasSignatureHelpProvider", .{ .boolean = false }),
            .parameter_hints_visible = try service.createKey("parameterHintsVisible", .{ .boolean = false }),
            .parameter_hints_multiple = try service.createKey("parameterHintsMultipleSignatures", .{ .boolean = false }),
            .message_visible = try service.createKey("messageVisible", .{ .boolean = false }),
            .quick_diff_decoration_count = try service.createKey("quickDiffDecorationCount", .{ .number = 0 }),
            .dirty_diff_visible = try service.createKey("dirtyDiffVisible", .{ .boolean = false }),
            .editor_lang_id = try service.createKey("editorLangId", .{ .string = "" }),
            .active_editor_group_empty = try service.createKey(@import("../common/contextkeys.zig").ActiveEditorGroupEmptyContext, .{ .boolean = false }),
            .empty_editor_group_focus = try service.createKey("emptyEditorGroupFocus", .{ .boolean = false }),
            .markdown_preview_focus = try service.createKey("markdownPreviewFocus", .{ .boolean = false }),
            .image_preview_focus = try service.createKey("imagePreviewFocus", .{ .boolean = false }),
            .editor_text_focus = try service.createKey("editorTextFocus", .{ .boolean = false }),
            .text_input_focus = try service.createKey("textInputFocus", .{ .boolean = false }),
            .editor_tab_moves_focus = try service.createKey("editorTabMovesFocus", .{ .boolean = false }),
            // Upstream binds this key as the default `true` on the scoped
            // context of an inline-edits preview editor. The terminal has no
            // preview editor yet, so the root window context starts false.
            .in_inline_edits_preview_editor = try service.createKey("inInlineEditsPreviewEditor", .{ .boolean = false }),
            .editor_read_only = try service.createKey("editorReadonly", .{ .boolean = false }),
            .legacy_editor_read_only = try service.createKey("editorReadOnly", .{ .boolean = false }),
        };
    }
};

pub const WorkbenchContextKeysHandler = struct {
    layout_service: services.IWorkbenchLayoutService,
    window_keys: WindowContextKeys,
    group_keys: @import("parts/editor/editorGroupView.zig").EditorGroupContextKeys = undefined,
    code_editors: code_editor_service.ICodeEditorService,
    document: ?*ui.Document = null,
    active_listener: SignalSubscription = undefined,
    visible_listener: SignalSubscription = undefined,
    active_editor: ?*Editor = null,
    editor_dispose: SignalSubscription = undefined,
    model_listener: SignalSubscription = undefined,
    tab_mode: *tab_focus.TabFocus,
    tab_listener: SignalSubscription = undefined,
    configuration_listener: SignalSubscription = undefined,
    text_focus_listener: ?usize = null,
    language_listener: SignalSubscription = undefined,
    read_only_listener: ?usize = null,
    code_lens_provider_listener: ?usize = null,
    word_highlights_listener: ?usize = null,
    hover_state_listener: ?usize = null,
    markers_navigation_listener: ?usize = null,
    find_widget_listener: ?usize = null,
    suggest_widget_listener: ?usize = null,
    reference_search_listener: ?usize = null,
    linked_editing_listener: ?usize = null,
    standalone_color_picker_visible_listener: ?usize = null,
    standalone_color_picker_focused_listener: ?usize = null,
    diagnostics_listener: ?usize = null,
    snippet_state_listener: ?usize = null,
    inline_message_listener: ?usize = null,
    parameter_hints_listener: ?usize = null,
    rename_listener: ?usize = null,
    code_action_provider_listener: ?usize = null,
    quick_diff_context_listener: ?usize = null,
    allocator: std.mem.Allocator,
    context_service: *workspace.WorkspaceContextService,
    folders_listener: SignalSubscription = undefined,
    working_copy_service: working_copy.IWorkingCopyService,
    dirty_working_copies: contextkeys.IContextKey,
    in_zen_mode: contextkeys.IContextKey,
    main_editor_centered: contextkeys.IContextKey,
    main_editor_visible: contextkeys.IContextKey,
    sidebar_visible: contextkeys.IContextKey,
    panel_visible: contextkeys.IContextKey,
    panel_maximized: contextkeys.IContextKey,
    panel_position: contextkeys.IContextKey,
    panel_alignment: contextkeys.IContextKey,
    workbench_state: contextkeys.IContextKey,
    enter_multi_root_workspace_support: contextkeys.IContextKey,
    state_listener: SignalSubscription = undefined,
    position_listener: usize,
    alignment_listener: usize,
    dirty_listener: usize,
    zen_listener: usize,
    centered_listener: usize,
    visibility_listener: usize,

    pub const descriptor = descriptors.SyncDescriptor(WorkbenchContextKeysHandler){
        .create = create,
        .dispose = dispose,
        .dependencies = &.{
            descriptors.dependency(contextkeys.context_key_service_id),
            descriptors.dependency(services.layout_service_id),
            descriptors.dependency(tab_focus.tab_focus_id),
            descriptors.dependency(workspace.workspace_context_service_id),
            descriptors.dependency(editor_service.editor_service_id),
            descriptors.dependency(groups.editor_groups_service_id),
            descriptors.dependency(code_editor_service.code_editor_service_id),
            descriptors.dependency(working_copy.working_copy_service_id),
        },
    };

    fn create(allocator: std.mem.Allocator, accessor: ServicesAccessor) !*WorkbenchContextKeysHandler {
        const self = try allocator.create(WorkbenchContextKeysHandler);
        errdefer allocator.destroy(self);
        const keys = (try accessor.get(contextkeys.context_key_service_id)).*;
        const layout = (try accessor.get(services.layout_service_id)).*;
        const copies = (try accessor.get(working_copy.working_copy_service_id)).*;
        self.* = .{
            .allocator = allocator,
            .layout_service = layout,
            .tab_mode = try accessor.get(tab_focus.tab_focus_id),
            .code_editors = (try accessor.get(code_editor_service.code_editor_service_id)).*,
            .context_service = try accessor.get(workspace.workspace_context_service_id),
            .window_keys = try WindowContextKeys.init(keys),
            .working_copy_service = copies,
            .dirty_working_copies = try keys.createKey("dirtyWorkingCopies", .{ .boolean = false }),
            .in_zen_mode = try keys.createKey("inZenMode", .{ .boolean = false }),
            .main_editor_centered = try keys.createKey("isCenteredLayout", .{ .boolean = false }),
            .main_editor_visible = try keys.createKey("mainEditorAreaVisible", .{ .boolean = true }),
            .sidebar_visible = try keys.createKey("sideBarVisible", .{ .boolean = false }),
            .panel_visible = try keys.createKey("panelVisible", .{ .boolean = false }),
            .panel_maximized = try keys.createKey("panelMaximized", .{ .boolean = false }),
            .panel_position = try keys.createKey("panelPosition", .{ .string = "bottom" }),
            .panel_alignment = try keys.createKey("panelAlignment", .{ .string = "center" }),
            .workbench_state = try keys.createKey("workbenchState", null),
            .enter_multi_root_workspace_support = try keys.createKey("enterMultiRootWorkspaceSupport", .{ .boolean = true }),
            .position_listener = undefined,
            .alignment_listener = undefined,
            .dirty_listener = undefined,
            .zen_listener = undefined,
            .centered_listener = undefined,
            .visibility_listener = undefined,
        };
        self.dirty_working_copies.set(.{ .boolean = copies.hasDirty() });
        self.in_zen_mode.set(.{ .boolean = layout.is_zen_mode_active(layout.context) });
        self.main_editor_centered.set(.{ .boolean = layout.is_main_editor_centered(layout.context) });
        self.updatePartVisibility();
        self.panel_position.set(.{ .string = @tagName(layout.getPanelPosition()) });
        self.panel_alignment.set(.{ .string = @tagName(layout.getPanelAlignment()) });
        // The terminal is a native desktop host, matching upstream isNative.
        self.enter_multi_root_workspace_support.set(.{ .boolean = true });
        self.zen_listener = try layout.on_did_change_zen_mode.listen(self, onZenMode);
        errdefer layout.on_did_change_zen_mode.unlisten(self.zen_listener);
        self.centered_listener = try layout.on_did_change_main_editor_centered.listen(self, onCenteredLayout);
        errdefer layout.on_did_change_main_editor_centered.unlisten(self.centered_listener);
        self.visibility_listener = try layout.on_did_change_part_visibility.listen(self, onPartVisibility);
        errdefer layout.on_did_change_part_visibility.unlisten(self.visibility_listener);
        self.position_listener = try layout.on_did_change_panel_position.listen(self, onPanelPosition);
        errdefer layout.on_did_change_panel_position.unlisten(self.position_listener);
        self.alignment_listener = try layout.on_did_change_panel_alignment.listen(self, onPanelAlignment);
        errdefer layout.on_did_change_panel_alignment.unlisten(self.alignment_listener);
        const providers = (try accessor.get(groups.editor_groups_service_id)).context_key_providers;
        const editors = (try accessor.get(editor_service.editor_service_id)).*;
        try self.group_keys.bind(allocator, keys, editors, providers);
        errdefer self.group_keys.dispose();
        self.tab_listener = try self.tab_mode.on_did_change_tab_focus.listenSignal(self, updateTabFocus);
        errdefer self.tab_listener.dispose();
        try self.updateTabFocus();
        try self.updateWorkspaceFolderCountContextKey();
        self.folders_listener = try self.context_service.on_did_change_workspace_folders.listenSignal(self, updateWorkspaceFolderCountContextKey);
        errdefer self.folders_listener.dispose();
        self.state_listener = try self.context_service.on_did_change_workbench_state.listenSignal(self, onWorkbenchStateChanged);
        errdefer self.state_listener.dispose();
        self.active_listener = try editors.on_did_active_editor_change.listenSignal(self, updateEditor);
        errdefer self.active_listener.dispose();
        self.visible_listener = try editors.on_did_visible_editors_change.listenSignal(self, updateEditor);
        errdefer self.visible_listener.dispose();
        self.dirty_listener = try copies.on_did_change_dirty.listen(self, onDidChangeDirty);
        return self;
    }

    fn dispose(_: std.mem.Allocator, self: *WorkbenchContextKeysHandler) void {
        self.deinit();
    }

    pub fn deinit(self: *@This()) void {
        defer self.allocator.destroy(self);
        if (self.document) |document| _ = document.removeEventListener(self.focusListener());
        self.active_listener.dispose();
        self.visible_listener.dispose();
        if (self.active_editor) |editor| self.detachEditor(editor);
        self.group_keys.dispose();
        self.tab_listener.dispose();
        self.folders_listener.dispose();
        self.state_listener.dispose();
        self.working_copy_service.on_did_change_dirty.unlisten(self.dirty_listener);
        self.layout_service.on_did_change_panel_position.unlisten(self.position_listener);
        self.layout_service.on_did_change_panel_alignment.unlisten(self.alignment_listener);
        self.layout_service.on_did_change_part_visibility.unlisten(self.visibility_listener);
        self.layout_service.on_did_change_main_editor_centered.unlisten(self.centered_listener);
        self.layout_service.on_did_change_zen_mode.unlisten(self.zen_listener);
    }

    fn updateWorkspaceFolderCountContextKey(self: *@This()) !void {
        self.window_keys.workspace_folder_count.set(.{ .number = @floatFromInt(self.context_service.getWorkspace().folders.items.len) });
        try self.updateWorkbenchStateContextKey();
    }

    fn onWorkbenchStateChanged(self: *@This()) !void {
        try self.updateWorkbenchStateContextKey();
    }

    fn updateWorkbenchStateContextKey(self: *@This()) !void {
        const state: []const u8 = switch (self.context_service.getWorkbenchState()) {
            .EMPTY => "empty",
            .FOLDER => "folder",
            .WORKSPACE => "workspace",
        };
        self.workbench_state.set(.{ .string = state });
    }

    /// A terminal document shares its command scope. Follow DOM focus as
    /// well as pane changes, including embedded editors and diff sides.
    pub fn attach(self: *@This(), document: *ui.Document) !void {
        try document.addEventListener(self.focusListener());
        self.document = document;
        try self.updateEditor();
    }

    fn focusListener(self: *@This()) ui.Listener {
        return .{ .context = self, .capture = true, .focus_in = onFocusChanged, .focus_out = onFocusChanged };
    }

    fn onFocusChanged(context: ?*anyopaque, _: *ui.FocusEvent) void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.updateEditor() catch {};
    }

    fn updateEditor(self: *@This()) !void {
        // The terminal substitutes a focusable body for each webview/viewer.
        // Child inputs and toolbar buttons own their own keybindings.
        const tab = if (self.group_keys.editors.activeEditorPane()) |pane|
            @import("parts/editor/editorPane.zig").Tab.fromInterface(pane)
        else
            null;
        const focused = if (self.document) |doc| doc.focusedElement() else null;
        // VS Code's activeEditorGroupEmpty describes the active input. The
        // terminal also distinguishes direct group focus from its action bar.
        const empty = self.group_keys.editors.activeEditor() == null;
        self.window_keys.active_editor_group_empty.set(.{ .boolean = empty });
        self.window_keys.empty_editor_group_focus.set(.{ .boolean = empty and focused != null and focused.?.hasClass(group_class) });
        const markdown = if (tab) |t| t.markdown_preview else null;
        const image = if (tab) |t| if (t.isImage()) t.registered_pane else null else null;
        self.window_keys.markdown_preview_focus.set(.{ .boolean = focused != null and markdown != null and markdown.?.body.element == focused });
        self.window_keys.image_preview_focus.set(.{ .boolean = focused != null and image != null and image.?.body.* == focused });

        // EditorAction2.run uses the focused code editor before the active one.
        const target = self.code_editors.getFocusedCodeEditor() orelse self.code_editors.getActiveCodeEditor();
        try self.bindEditor(Editor.fromInterface(target));
    }

    fn bindEditor(self: *@This(), editor: ?*Editor) !void {
        if (self.active_editor == editor) return;
        if (self.active_editor) |previous| self.detachEditor(previous);
        const active = editor orelse return;
        const text_focus_listener = try active.on_did_change_text_focus.listen(self, onTextFocusChanged);
        errdefer active.on_did_change_text_focus.unlisten(text_focus_listener);
        self.editor_dispose = try active.on_will_dispose.listenSignal(self, onEditorDisposed);
        errdefer self.editor_dispose.dispose();
        self.configuration_listener = try active.on_did_change_configuration.listenSignal(self, updateTabFocus);
        errdefer self.configuration_listener.dispose();
        self.model_listener = try active.on_did_change_model.listenSignal(self, updateLanguage);
        errdefer self.model_listener.dispose();
        self.language_listener = try active.on_did_change_model_language.listenSignal(self, updateLanguage);
        errdefer self.language_listener.dispose();
        const read_only_listener = try active.on_did_change_read_only.listen(self, onReadOnlyChanged);
        errdefer active.on_did_change_read_only.unlisten(read_only_listener);
        self.code_lens_provider_listener = try active.on_did_change_code_lens_provider.listen(self, onCodeLensProviderChanged);
        errdefer active.on_did_change_code_lens_provider.unlisten(self.code_lens_provider_listener.?);
        self.word_highlights_listener = try active.on_did_change_word_highlights.listen(self, onWordHighlightsChanged);
        errdefer active.on_did_change_word_highlights.unlisten(self.word_highlights_listener.?);
        self.hover_state_listener = try active.on_did_change_hover_state.listen(self, onHoverStateChanged);
        errdefer active.on_did_change_hover_state.unlisten(self.hover_state_listener.?);
        self.reference_search_listener = try active.on_did_change_reference_search_visible.listen(self, onReferenceSearchChanged);
        errdefer active.on_did_change_reference_search_visible.unlisten(self.reference_search_listener.?);
        self.linked_editing_listener = try active.on_did_change_linked_editing.listen(self, onLinkedEditingChanged);
        errdefer active.on_did_change_linked_editing.unlisten(self.linked_editing_listener.?);
        self.standalone_color_picker_visible_listener = try active.on_did_change_standalone_color_picker_visible.listen(self, onStandaloneColorPickerVisibleChanged);
        errdefer active.on_did_change_standalone_color_picker_visible.unlisten(self.standalone_color_picker_visible_listener.?);
        self.standalone_color_picker_focused_listener = try active.on_did_change_standalone_color_picker_focused.listen(self, onStandaloneColorPickerFocusedChanged);
        errdefer active.on_did_change_standalone_color_picker_focused.unlisten(self.standalone_color_picker_focused_listener.?);
        self.diagnostics_listener = try active.on_did_change_selection_diagnostics.listen(self, onDiagnosticsChanged);
        errdefer active.on_did_change_selection_diagnostics.unlisten(self.diagnostics_listener.?);
        self.find_widget_listener = try active.on_did_change_find_widget_visible.listen(self, onFindWidgetChanged);
        errdefer active.on_did_change_find_widget_visible.unlisten(self.find_widget_listener.?);
        self.suggest_widget_listener = try active.on_did_change_suggest_widget_visible.listen(self, onSuggestWidgetChanged);
        errdefer active.on_did_change_suggest_widget_visible.unlisten(self.suggest_widget_listener.?);
        self.markers_navigation_listener = try active.on_did_change_markers_navigation.listen(self, onMarkersNavigationChanged);
        errdefer active.on_did_change_markers_navigation.unlisten(self.markers_navigation_listener.?);
        self.snippet_state_listener = try active.on_did_change_snippet_state.listen(self, onSnippetStateChanged);
        errdefer active.on_did_change_snippet_state.unlisten(self.snippet_state_listener.?);
        self.inline_message_listener = try active.on_did_change_inline_message.listen(self, onInlineMessageChanged);
        errdefer active.on_did_change_inline_message.unlisten(self.inline_message_listener.?);
        self.parameter_hints_listener = try active.on_did_change_parameter_hints.listen(self, onParameterHintsChanged);
        errdefer active.on_did_change_parameter_hints.unlisten(self.parameter_hints_listener.?);
        self.rename_listener = try active.on_did_change_rename.listen(self, onRenameChanged);
        errdefer active.on_did_change_rename.unlisten(self.rename_listener.?);
        self.code_action_provider_listener = try active.on_did_change_code_action_provider.listen(self, onCodeActionsChanged);
        errdefer active.on_did_change_code_action_provider.unlisten(self.code_action_provider_listener.?);
        self.quick_diff_context_listener = try active.on_did_change_quick_diff_context.listen(self, onQuickDiffContextChanged);
        self.window_keys.editor_has_code_lens_provider.set(.{ .boolean = active.has_code_lens_provider });
        self.window_keys.has_word_highlights.set(.{ .boolean = active.has_word_highlights });
        self.updateHoverState(active);
        self.updateParameterHints(active);
        self.updateRename(active);
        self.window_keys.markers_navigation_visible.set(.{ .boolean = active.markers_navigation_visible });
        self.window_keys.find_widget_visible.set(.{ .boolean = active.find_widget_visible });
        self.window_keys.suggest_widget_visible.set(.{ .boolean = active.suggest_widget_visible });
        self.window_keys.reference_search_visible.set(.{ .boolean = active.reference_search_visible });
        self.window_keys.linked_editing_visible.set(.{ .boolean = active.linked_editing_visible });
        self.window_keys.standalone_color_picker_visible.set(.{ .boolean = active.standalone_color_picker_visible });
        self.window_keys.standalone_color_picker_focused.set(.{ .boolean = active.standalone_color_picker_focused });
        self.window_keys.selection_has_diagnostics.set(.{ .boolean = active.selection_has_diagnostics });
        self.window_keys.in_reference_search_editor.set(.{ .boolean = active.in_reference_search_editor });
        self.updateSnippetState(active.snippet_state);
        self.window_keys.message_visible.set(.{ .boolean = active.inline_message_visible });
        self.updateCodeActions(active);
        self.updateQuickDiffContext(active);
        self.read_only_listener = read_only_listener;
        self.active_editor = active;
        self.text_focus_listener = text_focus_listener;
        self.setTextFocus(active.hasViewFocus());
        self.updateLanguage() catch {};
        self.updateTabFocus() catch {};
        self.setReadOnly(active.isReadOnly());
    }

    fn onEditorDisposed(self: *@This()) !void {
        if (self.active_editor) |editor| self.detachEditor(editor);
    }

    fn detachEditor(self: *@This(), editor: *Editor) void {
        self.editor_dispose.dispose();
        self.model_listener.dispose();
        self.configuration_listener.dispose();
        if (self.text_focus_listener) |id| editor.on_did_change_text_focus.unlisten(id);
        self.text_focus_listener = null;
        self.setTextFocus(false);
        self.language_listener.dispose();
        if (self.read_only_listener) |listener| editor.on_did_change_read_only.unlisten(listener);
        if (self.code_lens_provider_listener) |listener| editor.on_did_change_code_lens_provider.unlisten(listener);
        if (self.word_highlights_listener) |listener| editor.on_did_change_word_highlights.unlisten(listener);
        self.word_highlights_listener = null;
        self.window_keys.has_word_highlights.set(.{ .boolean = false });
        if (self.hover_state_listener) |listener| editor.on_did_change_hover_state.unlisten(listener);
        self.hover_state_listener = null;
        if (self.markers_navigation_listener) |listener| editor.on_did_change_markers_navigation.unlisten(listener);
        self.markers_navigation_listener = null;
        self.window_keys.markers_navigation_visible.set(.{ .boolean = false });
        if (self.find_widget_listener) |listener| editor.on_did_change_find_widget_visible.unlisten(listener);
        self.find_widget_listener = null;
        self.window_keys.find_widget_visible.set(.{ .boolean = false });
        if (self.suggest_widget_listener) |listener| editor.on_did_change_suggest_widget_visible.unlisten(listener);
        self.suggest_widget_listener = null;
        self.window_keys.suggest_widget_visible.set(.{ .boolean = false });
        if (self.reference_search_listener) |listener| editor.on_did_change_reference_search_visible.unlisten(listener);
        if (self.linked_editing_listener) |listener| editor.on_did_change_linked_editing.unlisten(listener);
        if (self.standalone_color_picker_visible_listener) |listener| editor.on_did_change_standalone_color_picker_visible.unlisten(listener);
        if (self.standalone_color_picker_focused_listener) |listener| editor.on_did_change_standalone_color_picker_focused.unlisten(listener);
        if (self.diagnostics_listener) |listener| editor.on_did_change_selection_diagnostics.unlisten(listener);
        self.reference_search_listener = null;
        self.linked_editing_listener = null;
        self.standalone_color_picker_visible_listener = null;
        self.standalone_color_picker_focused_listener = null;
        self.diagnostics_listener = null;
        self.window_keys.reference_search_visible.set(.{ .boolean = false });
        self.window_keys.linked_editing_visible.set(.{ .boolean = false });
        self.window_keys.standalone_color_picker_visible.set(.{ .boolean = false });
        self.window_keys.standalone_color_picker_focused.set(.{ .boolean = false });
        self.window_keys.selection_has_diagnostics.set(.{ .boolean = false });
        self.window_keys.in_reference_search_editor.set(.{ .boolean = false });
        if (self.snippet_state_listener) |listener| editor.on_did_change_snippet_state.unlisten(listener);
        self.snippet_state_listener = null;
        self.updateSnippetState(.{});
        if (self.inline_message_listener) |listener| editor.on_did_change_inline_message.unlisten(listener);
        self.inline_message_listener = null;
        if (self.parameter_hints_listener) |listener| editor.on_did_change_parameter_hints.unlisten(listener);
        self.parameter_hints_listener = null;
        if (self.rename_listener) |id| editor.on_did_change_rename.unlisten(id);
        self.rename_listener = null;
        self.window_keys.editor_has_rename_provider.set(.{ .boolean = false });
        self.window_keys.rename_input_visible.set(.{ .boolean = false });
        self.window_keys.rename_preview.set(.{ .boolean = false });
        self.window_keys.editor_has_signature_help_provider.set(.{ .boolean = false });
        self.window_keys.parameter_hints_visible.set(.{ .boolean = false });
        self.window_keys.parameter_hints_multiple.set(.{ .boolean = false });
        self.window_keys.message_visible.set(.{ .boolean = false });
        if (self.code_action_provider_listener) |listener| editor.on_did_change_code_action_provider.unlisten(listener);
        self.code_action_provider_listener = null;
        self.window_keys.editor_has_code_actions_provider.set(.{ .boolean = false });
        self.window_keys.supported_code_actions.set(.{ .string = "" });
        self.window_keys.hover_visible.set(.{ .boolean = false });
        self.window_keys.hover_focused.set(.{ .boolean = false });
        if (self.quick_diff_context_listener) |listener| editor.on_did_change_quick_diff_context.unlisten(listener);
        self.quick_diff_context_listener = null;
        self.window_keys.quick_diff_decoration_count.set(.{ .number = 0 });
        self.window_keys.dirty_diff_visible.set(.{ .boolean = false });
        self.code_lens_provider_listener = null;
        self.window_keys.editor_has_code_lens_provider.set(.{ .boolean = false });
        self.read_only_listener = null;
        self.active_editor = null;
        self.window_keys.editor_lang_id.reset();
        self.setReadOnly(false);
        self.updateTabFocus() catch {};
    }

    fn updateTabFocus(self: *@This()) !void {
        const local = if (self.active_editor) |editor| editor.getTabFocusMode() else false;
        self.window_keys.editor_tab_moves_focus.set(.{ .boolean = local or self.tab_mode.getTabFocusMode() });
    }

    fn setTextFocus(self: *@This(), focused: bool) void {
        self.window_keys.editor_text_focus.set(.{ .boolean = focused and if (self.active_editor) |editor| !editor.is_simple_widget else false });
        self.window_keys.text_input_focus.set(.{ .boolean = focused });
    }

    fn onTextFocusChanged(focused: bool, self: *@This()) !void {
        self.setTextFocus(focused);
    }

    fn updateLanguage(self: *@This()) !void {
        const editor = self.active_editor orelse return;
        self.window_keys.editor_lang_id.set(.{ .string = if (editor.getModel()) |model| model.getLanguageId() else "" });
    }

    fn updateRename(self: *@This(), editor: *Editor) void {
        self.window_keys.editor_has_rename_provider.set(.{ .boolean = editor.rename_available });
        self.window_keys.rename_input_visible.set(.{ .boolean = editor.rename_input_visible });
        self.window_keys.rename_preview.set(.{ .boolean = editor.rename_preview });
    }

    fn onRenameChanged(_: void, self: *@This()) !void {
        if (self.active_editor) |editor| self.updateRename(editor);
    }

    fn updateParameterHints(self: *@This(), editor: *Editor) void {
        self.window_keys.editor_has_signature_help_provider.set(.{ .boolean = editor.parameter_hints_available });
        self.window_keys.parameter_hints_visible.set(.{ .boolean = editor.parameter_hints_visible });
        self.window_keys.parameter_hints_multiple.set(.{ .boolean = editor.parameter_hints_multiple });
    }

    fn onParameterHintsChanged(_: void, self: *@This()) !void {
        if (self.active_editor) |editor| self.updateParameterHints(editor);
    }

    fn updateHoverState(self: *@This(), editor: *Editor) void {
        self.window_keys.hover_visible.set(.{ .boolean = editor.hover_visible });
        self.window_keys.hover_focused.set(.{ .boolean = editor.hover_focused });
    }

    fn updateCodeActions(self: *@This(), editor: *Editor) void {
        self.window_keys.editor_has_code_actions_provider.set(.{ .boolean = editor.has_code_action_provider });
        self.window_keys.supported_code_actions.set(.{ .string = editor.supported_code_actions });
    }

    fn onCodeActionsChanged(_: void, self: *@This()) !void {
        if (self.active_editor) |editor| self.updateCodeActions(editor);
    }

    fn onInlineMessageChanged(visible: bool, self: *@This()) !void {
        self.window_keys.message_visible.set(.{ .boolean = visible });
    }

    fn onHoverStateChanged(_: void, self: *@This()) !void {
        if (self.active_editor) |editor| self.updateHoverState(editor);
    }

    fn updateSnippetState(self: *@This(), state: @import("../../editor/common/snippetState.zig").SnippetState) void {
        self.window_keys.in_snippet_mode.set(.{ .boolean = state.in_snippet_mode });
        self.window_keys.has_next_tabstop.set(.{ .boolean = state.has_next_tabstop });
        self.window_keys.has_prev_tabstop.set(.{ .boolean = state.has_prev_tabstop });
        self.window_keys.in_snippet_choice.set(.{ .boolean = state.in_snippet_choice });
    }

    fn onSnippetStateChanged(state: @import("../../editor/common/snippetState.zig").SnippetState, self: *@This()) !void {
        self.updateSnippetState(state);
    }

    fn onLinkedEditingChanged(value: bool, self: *@This()) !void {
        self.window_keys.linked_editing_visible.set(.{ .boolean = value });
    }
    fn onStandaloneColorPickerVisibleChanged(value: bool, self: *@This()) !void {
        self.window_keys.standalone_color_picker_visible.set(.{ .boolean = value });
    }
    fn onStandaloneColorPickerFocusedChanged(value: bool, self: *@This()) !void {
        self.window_keys.standalone_color_picker_focused.set(.{ .boolean = value });
    }
    fn onDiagnosticsChanged(value: bool, self: *@This()) !void {
        self.window_keys.selection_has_diagnostics.set(.{ .boolean = value });
    }

    fn onReferenceSearchChanged(visible: bool, self: *@This()) !void {
        self.window_keys.reference_search_visible.set(.{ .boolean = visible });
    }

    fn onFindWidgetChanged(visible: bool, self: *@This()) !void {
        self.window_keys.find_widget_visible.set(.{ .boolean = visible });
    }

    fn onSuggestWidgetChanged(visible: bool, self: *@This()) !void {
        self.window_keys.suggest_widget_visible.set(.{ .boolean = visible });
    }

    fn onMarkersNavigationChanged(visible: bool, self: *@This()) !void {
        self.window_keys.markers_navigation_visible.set(.{ .boolean = visible });
    }

    fn onWordHighlightsChanged(has_highlights: bool, self: *@This()) !void {
        self.window_keys.has_word_highlights.set(.{ .boolean = has_highlights });
    }

    fn onCodeLensProviderChanged(has_provider: bool, self: *@This()) !void {
        self.window_keys.editor_has_code_lens_provider.set(.{ .boolean = has_provider });
    }

    fn updateQuickDiffContext(self: *@This(), editor: *Editor) void {
        self.window_keys.quick_diff_decoration_count.set(.{ .number = @floatFromInt(editor.quick_diff_decoration_count) });
        self.window_keys.dirty_diff_visible.set(.{ .boolean = editor.dirty_diff_visible });
    }

    fn onQuickDiffContextChanged(_: void, self: *@This()) !void {
        if (self.active_editor) |editor| self.updateQuickDiffContext(editor);
    }

    fn onReadOnlyChanged(read_only: bool, self: *@This()) !void {
        self.setReadOnly(read_only);
    }

    fn setReadOnly(self: *@This(), read_only: bool) void {
        self.window_keys.editor_read_only.set(.{ .boolean = read_only });
        self.window_keys.legacy_editor_read_only.set(.{ .boolean = read_only });
    }

    fn onPanelPosition(position: services.Position, self: *@This()) !void {
        self.panel_position.set(.{ .string = @tagName(position) });
    }

    fn onPanelAlignment(alignment: services.PanelAlignment, self: *@This()) !void {
        self.panel_alignment.set(.{ .string = @tagName(alignment) });
    }

    fn updatePartVisibility(self: *@This()) void {
        self.main_editor_visible.set(.{ .boolean = self.layout_service.isVisible(.editor) });
        self.panel_visible.set(.{ .boolean = self.layout_service.isVisible(.panel) });
        self.panel_maximized.set(.{ .boolean = self.layout_service.isPanelMaximized() });
        self.sidebar_visible.set(.{ .boolean = self.layout_service.isVisible(.sidebar) });
    }

    fn onPartVisibility(_: services.IPartVisibilityChangeEvent, self: *@This()) !void {
        self.updatePartVisibility();
    }

    fn onZenMode(active: bool, self: *@This()) !void {
        self.in_zen_mode.set(.{ .boolean = active });
    }

    fn onCenteredLayout(centered: bool, self: *@This()) !void {
        self.main_editor_centered.set(.{ .boolean = centered });
    }

    fn onDidChangeDirty(copy: *const IWorkingCopy, self: *@This()) !void {
        self.dirty_working_copies.set(.{ .boolean = copy.getDirty() or self.working_copy_service.hasDirty() });
    }
};
