// Port of the layout, working-copy and window context bindings in
// `src/vs/workbench/browser/contextkeys.ts`. A terminal has one main window.
const contextkeys = @import("../../platform/contextkey/common/contextkey.zig");
const services = @import("../services/layout/browser/layoutService.zig");
const working_copy = @import("../services/workingCopy/common/workingCopyService.zig");
const descriptors = @import("../../platform/instantiation/common/descriptors.zig");
const ServicesAccessor = @import("../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const IWorkingCopy = @import("../services/workingCopy/common/workingCopy.zig").IWorkingCopy;

const std = @import("std");
const preferences = @import("../services/preferences/common/preferences.zig");
const Editor = @import("../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ModelLanguageChangedEvent = @import("../../editor/common/textModelEvents.zig").ModelLanguageChangedEvent;

/// Terminal adaptation of the browser's scoped focus/context services. One
/// native window supplies these values on actual focus and editor events.
pub const WindowContextState = struct {
    workspace_folder_count: usize = 0,
    can_toggle_readonly: bool = false,
    active_editor: ?*Editor,
    active_diff: bool = false,
    active_multi_diff: bool = false,
    /// Upstream `activeEditorPane` context key; empty when no pane is active.
    active_pane_id: []const u8 = "",
    editor_part_modal: bool = false,
    in_settings_editor: bool = false,
    settings_search_has_value: bool = false,
    in_settings_search: bool = false,
    suggest_widget_visible: bool = false,
    multi_diff_all_collapsed: bool = false,
    multi_diff_render_side_by_side: bool = true,
    multi_diff_file_list_available: bool = false,
    multi_diff_file_list_enabled: bool = false,
    multi_diff_file_list_visible: bool = false,
    multi_diff_file_list_focused: bool = false,
    bulk_edit_preview_focused: bool = false,
    repl_view_focused: bool = false,
    multi_diff_file_list_view_mode: []const u8 = "list",
    multi_diff_file_list_position: []const u8 = "right",
    visible_diff: bool = false,
    comparing_moved_code: bool = false,
    diff_original_uri: []const u8 = "",
    diff_modified_uri: []const u8 = "",
    language_visible: bool,
    language_id: []const u8,
    custom_editor_id: []const u8,
    editor_focused: bool,
    editor_tab_moves_focus: bool = false,
    sidebar_focused: bool,
    sidebar_visible: bool,
    active_activity: []const u8,
    search_results_focused: bool,
    /// Whether the registered workbench list that most recently took focus
    /// still owns it. The list owner updates this from its ListFocus handle,
    /// including when an input inside the same view takes focus.
    list_focused: bool = false,
    /// Upstream `listHasSelectionOrFocus` on the last focused list's scoped
    /// context key service.
    list_has_selection_or_focus: bool = false,
    list_double_selection: bool = false,
    list_multi_selection: bool = false,
    list_selection_navigation: bool = false,
    list_supports_multiselect: bool = true,
    list_supports_find: bool = true,
    list_scroll_at_boundary: []const u8 = "none",
    tree_element_can_collapse: bool = false,
    tree_element_has_parent: bool = false,
    tree_element_can_expand: bool = false,
    tree_element_has_child: bool = false,
    tree_sticky_scroll_focused: bool = false,
    tree_find_open: bool = false,
    list_search_active: bool = false,
    /// The anchored breadcrumb picker tree owns the keyboard. This is the
    /// terminal stand-in for upstream's scoped `listFocus` on the picker's
    /// workbench data tree, which has no separate window context key.
    breadcrumbs_picker_focused: bool = false,
    statusbar_focused: bool,
    terminal_focused: bool,
    panel_focused: bool,
    active_panel: []const u8,
    problems_view_mode: []const u8 = "tree",
    problems_visible: bool = false,
    problems_filter_focus: bool = false,
    problems_filter_errors: bool = true,
    problems_filter_warnings: bool = true,
    problems_filter_info: bool = true,
    problems_filter_active_file: bool = false,
    problems_filter_excluded_files: bool = false,
    quick_access_open: bool,
    files_picker_open: bool,
    resource_scheme: []const u8,
    editor_read_only: bool,
    legacy_editor_read_only: bool,
};

const WindowContextKeys = struct {
    workspace_folder_count: contextkeys.IContextKey,
    can_toggle_readonly: contextkeys.IContextKey,
    editor_focus: contextkeys.IContextKey,
    active_editor_pane: contextkeys.IContextKey,
    editor_part_modal: contextkeys.IContextKey,
    in_settings_editor: contextkeys.IContextKey,
    settings_search_has_value: contextkeys.IContextKey,
    in_settings_search: contextkeys.IContextKey,
    suggest_widget_visible: contextkeys.IContextKey,
    in_multi_diff_editor: contextkeys.IContextKey,
    multi_diff_editor_all_collapsed: contextkeys.IContextKey,
    multi_diff_editor_render_side_by_side: contextkeys.IContextKey,
    multi_diff_file_list_available: contextkeys.IContextKey,
    multi_diff_file_list_enabled: contextkeys.IContextKey,
    multi_diff_file_list_visible: contextkeys.IContextKey,
    multi_diff_file_list_focus: contextkeys.IContextKey,
    multi_diff_file_list_view_mode: contextkeys.IContextKey,
    multi_diff_file_list_position: contextkeys.IContextKey,
    text_compare_editor_active: contextkeys.IContextKey,
    active_compare_editor_can_swap: contextkeys.IContextKey,
    text_compare_editor_visible: contextkeys.IContextKey,
    is_in_diff_editor: contextkeys.IContextKey,
    comparing_moved_code: contextkeys.IContextKey,
    diff_original_uri: contextkeys.IContextKey,
    diff_modified_uri: contextkeys.IContextKey,
    editor_text_focus: contextkeys.IContextKey,
    text_input_focus: contextkeys.IContextKey,
    editor_tab_moves_focus: contextkeys.IContextKey,
    editor_lang_id: contextkeys.IContextKey,
    editor_has_code_lens_provider: contextkeys.IContextKey,
    editor_has_code_actions_provider: contextkeys.IContextKey,
    supported_code_actions: contextkeys.IContextKey,
    has_word_highlights: contextkeys.IContextKey,
    hover_visible: contextkeys.IContextKey,
    hover_focused: contextkeys.IContextKey,
    markers_navigation_visible: contextkeys.IContextKey,
    find_widget_visible: contextkeys.IContextKey,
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
    active_custom_editor_id: contextkeys.IContextKey,
    input_focus: contextkeys.IContextKey,
    list_focus: contextkeys.IContextKey,
    list_has_selection_or_focus: contextkeys.IContextKey,
    list_double_selection: contextkeys.IContextKey,
    list_multi_selection: contextkeys.IContextKey,
    list_selection_navigation: contextkeys.IContextKey,
    /// Raw type-navigation overrides read by ListService.typeNavigationMode;
    /// their empty/true defaults preserve upstream's undefined fallthrough.
    list_type_navigation_mode: contextkeys.IContextKey,
    list_automatic_keyboard_navigation: contextkeys.IContextKey,
    list_supports_multiselect: contextkeys.IContextKey,
    list_supports_find: contextkeys.IContextKey,
    list_scroll_at_boundary: contextkeys.IContextKey,
    tree_element_can_collapse: contextkeys.IContextKey,
    tree_element_has_parent: contextkeys.IContextKey,
    tree_element_can_expand: contextkeys.IContextKey,
    tree_element_has_child: contextkeys.IContextKey,
    tree_sticky_scroll_focused: contextkeys.IContextKey,
    breadcrumbs_picker_focus: contextkeys.IContextKey,
    focused_view: contextkeys.IContextKey,
    side_bar_focus: contextkeys.IContextKey,
    status_bar_focus: contextkeys.IContextKey,
    legacy_status_bar_focus: contextkeys.IContextKey,
    terminal_focus: contextkeys.IContextKey,
    panel_focus: contextkeys.IContextKey,
    active_panel: contextkeys.IContextKey,
    problems_view_mode: contextkeys.IContextKey,
    problems_visible: contextkeys.IContextKey,
    problems_filter_focus: contextkeys.IContextKey,
    problems_filter_errors: contextkeys.IContextKey,
    problems_filter_warnings: contextkeys.IContextKey,
    problems_filter_info: contextkeys.IContextKey,
    problems_filter_active_file: contextkeys.IContextKey,
    problems_filter_excluded_files: contextkeys.IContextKey,
    in_quick_open: contextkeys.IContextKey,
    in_files_picker: contextkeys.IContextKey,
    explorer_viewlet_visible: contextkeys.IContextKey,
    explorer_viewlet_focus: contextkeys.IContextKey,
    files_explorer_focus: contextkeys.IContextKey,
    search_viewlet_visible: contextkeys.IContextKey,
    search_view_focus: contextkeys.IContextKey,
    scm_viewlet_visible: contextkeys.IContextKey,
    scm_view_focus: contextkeys.IContextKey,
    explorer_resource_is_root: contextkeys.IContextKey,
    explorer_resource_readonly: contextkeys.IContextKey,
    tree_find_open: contextkeys.IContextKey,
    resource_scheme: contextkeys.IContextKey,
    editor_read_only: contextkeys.IContextKey,
    legacy_editor_read_only: contextkeys.IContextKey,

    fn init(service: contextkeys.IContextKeyService) !WindowContextKeys {
        return .{
            .editor_focus = try service.createKey("editorFocus", .{ .boolean = false }),
            .workspace_folder_count = try service.createKey("workspaceFolderCount", .{ .number = 0 }),
            .can_toggle_readonly = try service.createKey("activeEditorCanToggleReadonly", .{ .boolean = false }),
            .active_editor_pane = try service.createKey("activeEditor", .{ .string = "" }),
            .editor_part_modal = try service.createKey("editorPartModal", .{ .boolean = false }),
            .in_settings_editor = try service.createKey(preferences.CONTEXT_SETTINGS_EDITOR, .{ .boolean = false }),
            .settings_search_has_value = try service.createKey("settingsSearchHasValue", .{ .boolean = false }),
            .in_settings_search = try service.createKey(preferences.CONTEXT_SETTINGS_SEARCH_FOCUS, .{ .boolean = false }),
            .suggest_widget_visible = try service.createKey("suggestWidgetVisible", .{ .boolean = false }),
            .in_multi_diff_editor = try service.createKey("inMultiDiffEditor", .{ .boolean = false }),
            .multi_diff_editor_all_collapsed = try service.createKey("multiDiffEditorAllCollapsed", .{ .boolean = false }),
            .multi_diff_editor_render_side_by_side = try service.createKey("multiDiffEditorRenderSideBySide", .{ .boolean = true }),
            .multi_diff_file_list_available = try service.createKey("multiDiffEditorFileListAvailable", .{ .boolean = false }),
            .multi_diff_file_list_enabled = try service.createKey("multiDiffEditorFileListEnabled", .{ .boolean = false }),
            .multi_diff_file_list_visible = try service.createKey("multiDiffEditorFileListVisible", .{ .boolean = false }),
            .multi_diff_file_list_focus = try service.createKey("multiDiffEditorFileListFocus", .{ .boolean = false }),
            .multi_diff_file_list_view_mode = try service.createKey("multiDiffEditorFileListViewMode", .{ .string = "list" }),
            .multi_diff_file_list_position = try service.createKey("multiDiffEditorFileListPosition", .{ .string = "right" }),
            .text_compare_editor_active = try service.createKey("textCompareEditorActive", .{ .boolean = false }),
            .active_compare_editor_can_swap = try service.createKey("activeCompareEditorCanSwap", .{ .boolean = false }),
            .text_compare_editor_visible = try service.createKey("textCompareEditorVisible", .{ .boolean = false }),
            .is_in_diff_editor = try service.createKey("isInDiffEditor", .{ .boolean = false }),
            .comparing_moved_code = try service.createKey("comparingMovedCode", .{ .boolean = false }),
            .diff_original_uri = try service.createKey("diffEditorOriginalUri", .{ .string = "" }),
            .diff_modified_uri = try service.createKey("diffEditorModifiedUri", .{ .string = "" }),
            .editor_has_code_lens_provider = try service.createKey("editorHasCodeLensProvider", .{ .boolean = false }),
            .editor_has_code_actions_provider = try service.createKey("editorHasCodeActionsProvider", .{ .boolean = false }),
            .supported_code_actions = try service.createKey("supportedCodeAction", .{ .string = "" }),
            .has_word_highlights = try service.createKey("hasWordHighlights", .{ .boolean = false }),
            .hover_visible = try service.createKey("hoverVisible", .{ .boolean = false }),
            .hover_focused = try service.createKey("hoverFocused", .{ .boolean = false }),
            .markers_navigation_visible = try service.createKey("markersNavigationVisible", .{ .boolean = false }),
            .find_widget_visible = try service.createKey("findWidgetVisible", .{ .boolean = false }),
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
            .active_custom_editor_id = try service.createKey("activeCustomEditorId", .{ .string = "" }),
            .editor_text_focus = try service.createKey("editorTextFocus", .{ .boolean = false }),
            .text_input_focus = try service.createKey("textInputFocus", .{ .boolean = false }),
            .editor_tab_moves_focus = try service.createKey("editorTabMovesFocus", .{ .boolean = false }),
            .input_focus = try service.createKey("inputFocus", .{ .boolean = false }),
            .list_focus = try service.createKey("listFocus", .{ .boolean = false }),
            .list_has_selection_or_focus = try service.createKey("listHasSelectionOrFocus", .{ .boolean = false }),
            .list_double_selection = try service.createKey("listDoubleSelection", .{ .boolean = false }),
            .list_multi_selection = try service.createKey("listMultiSelection", .{ .boolean = false }),
            .list_selection_navigation = try service.createKey("listSelectionNavigation", .{ .boolean = false }),
            .list_type_navigation_mode = try service.createKey("listTypeNavigationMode", .{ .string = "" }),
            .list_automatic_keyboard_navigation = try service.createKey("listAutomaticKeyboardNavigation", .{ .boolean = true }),
            .list_supports_multiselect = try service.createKey("listSupportsMultiselect", .{ .boolean = true }),
            .list_supports_find = try service.createKey("listSupportsFind", .{ .boolean = true }),
            .list_scroll_at_boundary = try service.createKey("listScrollAtBoundary", .{ .string = "none" }),
            .tree_element_can_collapse = try service.createKey("treeElementCanCollapse", .{ .boolean = false }),
            .tree_element_has_parent = try service.createKey("treeElementHasParent", .{ .boolean = false }),
            .tree_element_can_expand = try service.createKey("treeElementCanExpand", .{ .boolean = false }),
            .tree_element_has_child = try service.createKey("treeElementHasChild", .{ .boolean = false }),
            .tree_sticky_scroll_focused = try service.createKey("treestickyScrollFocused", .{ .boolean = false }),
            .breadcrumbs_picker_focus = try service.createKey("breadcrumbsPickerFocus", .{ .boolean = false }),
            .focused_view = try service.createKey("focusedView", .{ .string = "" }),
            .side_bar_focus = try service.createKey("sideBarFocus", .{ .boolean = false }),
            .status_bar_focus = try service.createKey("statusBarFocused", .{ .boolean = false }),
            .legacy_status_bar_focus = try service.createKey("statusBarFocus", .{ .boolean = false }),
            .terminal_focus = try service.createKey("terminalFocus", .{ .boolean = false }),
            .panel_focus = try service.createKey("panelFocus", .{ .boolean = false }),
            .active_panel = try service.createKey("activePanel", .{ .string = "" }),
            .problems_view_mode = try service.createKey("problemsViewMode", .{ .string = "tree" }),
            .problems_visible = try service.createKey("problemsVisibility", .{ .boolean = false }),
            .problems_filter_focus = try service.createKey("problemsFilterFocus", .{ .boolean = false }),
            .problems_filter_errors = try service.createKey("problems.filter.errors", .{ .boolean = true }),
            .problems_filter_warnings = try service.createKey("problems.filter.warnings", .{ .boolean = true }),
            .problems_filter_info = try service.createKey("problems.filter.info", .{ .boolean = true }),
            .problems_filter_active_file = try service.createKey("problems.filter.activeFile", .{ .boolean = false }),
            .problems_filter_excluded_files = try service.createKey("problems.filter.excludedFiles", .{ .boolean = false }),
            .in_quick_open = try service.createKey("inQuickOpen", .{ .boolean = false }),
            .in_files_picker = try service.createKey("inFilesPicker", .{ .boolean = false }),
            .explorer_viewlet_visible = try service.createKey("explorerViewletVisible", .{ .boolean = false }),
            .explorer_viewlet_focus = try service.createKey("explorerViewletFocus", .{ .boolean = false }),
            .files_explorer_focus = try service.createKey("filesExplorerFocus", .{ .boolean = false }),
            .search_viewlet_visible = try service.createKey("searchViewletVisible", .{ .boolean = false }),
            .search_view_focus = try service.createKey("searchViewFocus", .{ .boolean = false }),
            .scm_viewlet_visible = try service.createKey("scmViewletVisible", .{ .boolean = false }),
            .scm_view_focus = try service.createKey("scmViewFocus", .{ .boolean = false }),
            .explorer_resource_is_root = try service.createKey("explorerResourceIsRoot", .{ .boolean = false }),
            .explorer_resource_readonly = try service.createKey("explorerResourceReadonly", .{ .boolean = false }),
            .tree_find_open = try service.createKey("treeFindOpen", .{ .boolean = false }),
            .resource_scheme = try service.createKey("resourceScheme", .{ .string = "file" }),
            .editor_read_only = try service.createKey("editorReadonly", .{ .boolean = false }),
            .legacy_editor_read_only = try service.createKey("editorReadOnly", .{ .boolean = false }),
        };
    }
};

pub const WorkbenchContextKeysHandler = struct {
    layout_service: services.IWorkbenchLayoutService,
    window_keys: WindowContextKeys,
    active_editor: ?*Editor = null,
    diff_original_uri_owned: []const u8 = "",
    diff_modified_uri_owned: []const u8 = "",
    language_visible: bool = false,
    text_focus_listener: ?usize = null,
    language_listener: ?usize = null,
    read_only_listener: ?usize = null,
    code_lens_provider_listener: ?usize = null,
    word_highlights_listener: ?usize = null,
    hover_state_listener: ?usize = null,
    markers_navigation_listener: ?usize = null,
    find_widget_listener: ?usize = null,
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
        self.dirty_listener = try copies.on_did_change_dirty.listen(self, onDidChangeDirty);
        return self;
    }

    fn dispose(_: std.mem.Allocator, self: *WorkbenchContextKeysHandler) void {
        self.deinit();
    }

    pub fn deinit(self: *@This()) void {
        defer self.allocator.destroy(self);
        self.window_keys.diff_original_uri.reset();
        self.window_keys.diff_modified_uri.reset();
        self.allocator.free(self.diff_original_uri_owned);
        self.allocator.free(self.diff_modified_uri_owned);
        if (self.active_editor) |editor| self.detachEditor(editor);
        self.working_copy_service.on_did_change_dirty.unlisten(self.dirty_listener);
        self.layout_service.on_did_change_panel_position.unlisten(self.position_listener);
        self.layout_service.on_did_change_panel_alignment.unlisten(self.alignment_listener);
        self.layout_service.on_did_change_part_visibility.unlisten(self.visibility_listener);
        self.layout_service.on_did_change_main_editor_centered.unlisten(self.centered_listener);
        self.layout_service.on_did_change_zen_mode.unlisten(self.zen_listener);
    }

    fn updateUriKey(self: *@This(), key: contextkeys.IContextKey, owned: *[]const u8, value: []const u8) void {
        if (std.mem.eql(u8, owned.*, value)) return;
        const allocator = self.allocator;
        const copy = allocator.dupe(u8, value) catch return;
        const old = owned.*;
        owned.* = copy;
        key.set(.{ .string = copy });
        allocator.free(old);
    }

    pub fn updateWindowContext(self: *@This(), state: WindowContextState) void {
        self.language_visible = state.language_visible;
        self.bindEditor(state.active_editor) catch {};
        const keys = self.window_keys;
        const explorer_active = std.mem.eql(u8, state.active_activity, "explorer");
        const search_active = std.mem.eql(u8, state.active_activity, "search");
        const scm_active = std.mem.eql(u8, state.active_activity, "scm");
        keys.workspace_folder_count.set(.{ .number = @floatFromInt(state.workspace_folder_count) });
        keys.can_toggle_readonly.set(.{ .boolean = state.can_toggle_readonly });
        keys.editor_focus.set(.{ .boolean = state.editor_focused });
        keys.text_compare_editor_active.set(.{ .boolean = state.active_diff });
        keys.active_compare_editor_can_swap.set(.{ .boolean = state.active_diff });
        keys.text_compare_editor_visible.set(.{ .boolean = state.visible_diff });
        keys.active_editor_pane.set(.{ .string = state.active_pane_id });
        keys.editor_part_modal.set(.{ .boolean = state.editor_part_modal });
        keys.in_settings_editor.set(.{ .boolean = state.in_settings_editor });
        keys.settings_search_has_value.set(.{ .boolean = state.settings_search_has_value });
        keys.in_settings_search.set(.{ .boolean = state.in_settings_search });
        keys.suggest_widget_visible.set(.{ .boolean = state.suggest_widget_visible });
        keys.in_multi_diff_editor.set(.{ .boolean = state.active_multi_diff });
        keys.multi_diff_editor_all_collapsed.set(.{ .boolean = state.multi_diff_all_collapsed });
        keys.multi_diff_editor_render_side_by_side.set(.{ .boolean = state.multi_diff_render_side_by_side });
        keys.multi_diff_file_list_available.set(.{ .boolean = state.multi_diff_file_list_available });
        keys.multi_diff_file_list_enabled.set(.{ .boolean = state.multi_diff_file_list_enabled });
        keys.multi_diff_file_list_visible.set(.{ .boolean = state.multi_diff_file_list_visible });
        keys.multi_diff_file_list_focus.set(.{ .boolean = state.multi_diff_file_list_focused });
        keys.multi_diff_file_list_view_mode.set(.{ .string = state.multi_diff_file_list_view_mode });
        keys.multi_diff_file_list_position.set(.{ .string = state.multi_diff_file_list_position });
        keys.is_in_diff_editor.set(.{ .boolean = state.active_diff or state.active_multi_diff });
        keys.comparing_moved_code.set(.{ .boolean = state.comparing_moved_code });
        self.updateUriKey(keys.diff_original_uri, &self.diff_original_uri_owned, state.diff_original_uri);
        self.updateUriKey(keys.diff_modified_uri, &self.diff_modified_uri_owned, state.diff_modified_uri);
        keys.editor_lang_id.set(.{ .string = state.language_id });
        keys.active_custom_editor_id.set(.{ .string = state.custom_editor_id });
        keys.editor_tab_moves_focus.set(.{ .boolean = state.editor_tab_moves_focus });
        keys.side_bar_focus.set(.{ .boolean = state.sidebar_focused });
        keys.list_focus.set(.{ .boolean = state.list_focused });
        keys.list_has_selection_or_focus.set(.{ .boolean = state.list_has_selection_or_focus });
        keys.list_double_selection.set(.{ .boolean = state.list_double_selection });
        keys.list_multi_selection.set(.{ .boolean = state.list_multi_selection });
        keys.list_selection_navigation.set(.{ .boolean = state.list_selection_navigation });
        keys.list_supports_multiselect.set(.{ .boolean = state.list_supports_multiselect });
        keys.list_supports_find.set(.{ .boolean = state.list_supports_find });
        keys.list_scroll_at_boundary.set(.{ .string = state.list_scroll_at_boundary });
        keys.tree_element_can_collapse.set(.{ .boolean = state.tree_element_can_collapse });
        keys.tree_element_has_parent.set(.{ .boolean = state.tree_element_has_parent });
        keys.tree_element_can_expand.set(.{ .boolean = state.tree_element_can_expand });
        keys.tree_element_has_child.set(.{ .boolean = state.tree_element_has_child });
        keys.tree_sticky_scroll_focused.set(.{ .boolean = state.tree_sticky_scroll_focused });
        keys.tree_find_open.set(.{ .boolean = state.tree_find_open });
        keys.breadcrumbs_picker_focus.set(.{ .boolean = state.breadcrumbs_picker_focused });
        keys.focused_view.set(.{ .string = if (state.bulk_edit_preview_focused)
            "refactorPreview"
        else if (state.repl_view_focused)
            "workbench.panel.repl.view"
        else if (state.panel_focused and std.mem.eql(u8, state.active_panel, "workbench.panel.markers"))
            "workbench.panel.markers.view"
        else
            "" });
        keys.input_focus.set(.{ .boolean = !state.breadcrumbs_picker_focused and (state.list_search_active or (state.sidebar_focused and search_active and !state.search_results_focused)) });
        keys.status_bar_focus.set(.{ .boolean = state.statusbar_focused });
        keys.legacy_status_bar_focus.set(.{ .boolean = state.statusbar_focused });
        keys.terminal_focus.set(.{ .boolean = state.terminal_focused });
        keys.panel_focus.set(.{ .boolean = state.panel_focused });
        keys.active_panel.set(.{ .string = state.active_panel });
        keys.problems_view_mode.set(.{ .string = state.problems_view_mode });
        keys.problems_visible.set(.{ .boolean = state.problems_visible });
        keys.problems_filter_focus.set(.{ .boolean = state.problems_filter_focus });
        keys.problems_filter_errors.set(.{ .boolean = state.problems_filter_errors });
        keys.problems_filter_warnings.set(.{ .boolean = state.problems_filter_warnings });
        keys.problems_filter_info.set(.{ .boolean = state.problems_filter_info });
        keys.problems_filter_active_file.set(.{ .boolean = state.problems_filter_active_file });
        keys.problems_filter_excluded_files.set(.{ .boolean = state.problems_filter_excluded_files });
        keys.in_quick_open.set(.{ .boolean = state.quick_access_open });
        keys.in_files_picker.set(.{ .boolean = state.files_picker_open });
        keys.explorer_viewlet_visible.set(.{ .boolean = state.sidebar_visible and explorer_active });
        keys.explorer_viewlet_focus.set(.{ .boolean = state.sidebar_focused and explorer_active });
        keys.files_explorer_focus.set(.{ .boolean = state.sidebar_focused and explorer_active });
        keys.search_viewlet_visible.set(.{ .boolean = state.sidebar_visible and search_active });
        keys.search_view_focus.set(.{ .boolean = state.sidebar_focused and search_active });
        keys.scm_viewlet_visible.set(.{ .boolean = state.sidebar_visible and scm_active });
        keys.scm_view_focus.set(.{ .boolean = state.sidebar_focused and scm_active });
        // Unported Explorer operations keep their required bindings inert.
        keys.explorer_resource_is_root.set(.{ .boolean = false });
        keys.explorer_resource_readonly.set(.{ .boolean = false });
        keys.resource_scheme.set(.{ .string = state.resource_scheme });
        keys.editor_read_only.set(.{ .boolean = state.editor_read_only });
        keys.legacy_editor_read_only.set(.{ .boolean = state.legacy_editor_read_only });
    }

    fn bindEditor(self: *@This(), editor: ?*Editor) !void {
        if (self.active_editor == editor) return;
        if (self.active_editor) |previous| self.detachEditor(previous);
        const active = editor orelse return;
        const text_focus_listener = try active.on_did_change_text_focus.listen(self, onTextFocusChanged);
        errdefer active.on_did_change_text_focus.unlisten(text_focus_listener);
        const language_listener = try active.model.listenDidChangeLanguage(self, onLanguageChanged);
        errdefer active.model.removeDidChangeLanguageListener(language_listener);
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
        self.language_listener = language_listener;
        self.active_editor = active;
        self.text_focus_listener = text_focus_listener;
        self.setTextFocus(active.hasViewFocus());
    }

    pub fn detachEditor(self: *@This(), editor: *Editor) void {
        if (self.active_editor != editor) return;
        if (self.text_focus_listener) |id| editor.on_did_change_text_focus.unlisten(id);
        self.text_focus_listener = null;
        self.setTextFocus(false);
        if (self.language_listener) |listener| editor.model.removeDidChangeLanguageListener(listener);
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
        self.language_listener = null;
        self.read_only_listener = null;
        self.active_editor = null;
    }

    fn setTextFocus(self: *@This(), focused: bool) void {
        self.window_keys.editor_text_focus.set(.{ .boolean = focused and if (self.active_editor) |editor| !editor.is_simple_widget else false });
        self.window_keys.text_input_focus.set(.{ .boolean = focused });
    }

    fn onTextFocusChanged(focused: bool, self: *@This()) !void {
        self.setTextFocus(focused);
    }

    fn onLanguageChanged(_: ModelLanguageChangedEvent, self: *@This()) !void {
        if (self.active_editor) |editor| self.window_keys.editor_lang_id.set(.{ .string = if (self.language_visible) editor.languageId() else "" });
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
