// Port of the active and visible editor contract from
// `src/vs/workbench/services/editor/common/editorService.ts`.
// Mounted-editor events and resource opening are portable; text-file and
// native pane creation are supplied by the browser EditorService.
const std = @import("std");
const editor = @import("../../../common/editor.zig");
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const instantiation = @import("../../../../platform/instantiation/common/instantiation.zig");

pub const editor_service_id = instantiation.ServiceIdentifier(IEditorService, "editorService");

// Upstream SIDE_GROUP and AUX_WINDOW_GROUP remain distinct targets. The
// terminal adapter reports auxiliary windows as unavailable.
pub const EditorTarget = enum { active, side, auxiliary_window };

pub const ITextEditorSelection = @import("../../../../platform/editor/common/editor.zig").ITextEditorSelection;
const Position = @import("../../../../editor/common/core/position.zig").Position;
const Range = @import("../../../../editor/common/core/range.zig").Range;

/// Upstream `applyTextEditorOptions` restores the selection as a range,
/// defaulting the end to the start for a point selection. Columns are only
/// converted from UTF-16 after the target model resolves.
pub fn applyTextEditorSelection(options: *OpenOptions, selection: ITextEditorSelection) void {
    options.selection_range_utf16 = Range.init(
        selection.start_line_number,
        selection.start_column,
        selection.end_line_number orelse selection.start_line_number,
        selection.end_column orelse selection.start_column,
    );
}

pub const USE_MODAL_EDITOR_SETTING = "workbench.editor.useModal";
pub const PreferredGroup = union(enum) {
    active,
    modal,
    side,
    source,
    specific: editor.GroupIdentifier,
};

pub const OpenOptions = struct {
    preferred_group: PreferredGroup = .active,
    /// Preview editors are replaced by the next preview in the group.
    pinned: bool = true,
    preserve_focus: bool = false,
    /// When true, reuse a group where the input is already the active editor
    /// before falling back to the active group (`revealIfVisible`).
    reveal_if_visible: bool = false,
    /// Explicit text editor override for image files.
    force_text: bool = false,
    /// Optional editor-id override (e.g. "vscode.markdown.preview.editor" or "default").
    override_editor_id: ?[]const u8 = null,
    /// Location DTOs use one-based UTF-16 columns. Convert after the file's
    /// actual model resolves, not at the caller or against a different model.
    selection_utf16: ?Position = null,
    selection_model: ?Range = null,
    selection_range_utf16: ?Range = null,
    /// Upstream `ITextEditorOptions.selectionSource`. Defaults to NAVIGATION
    /// when options are applied, matching `applyTextEditorOptions`.
    selection_source: ?@import("../../../../editor/common/cursorEvents.zig").TextEditorSelectionSource = null,
    on_text_editor_opened: ?@import("../../../../editor/browser/services/codeEditorService.zig").CodeEditorOpened = null,
};

/// Upstream IEditorCloseEvent, with the native pinned state retained for
/// reopening a terminal editor tab at its previous sequential index.
pub const IEditorCloseEvent = struct {
    editor: *EditorInput,
    group_id: @import("../../../common/editor.zig").GroupIdentifier,
    index: usize,
    sticky: bool,
    pinned: bool,
    context: @import("../../../common/editor.zig").EditorCloseContext,
};

pub const IEditorIdentifier = struct { editor: *EditorInput, group_id: editor.GroupIdentifier };
pub const EditorReplacement = struct { editor: *EditorInput, resource: []const u8, options: OpenOptions };

/// A comparison side can use a live model, a saved revision, clipboard text,
/// or a newly allocated untitled resource.
pub const DiffOperand = union(enum) {
    resource: std.Uri,
    labeled_resource: struct { resource: std.Uri, label: []const u8 },
    saved: std.Uri,
    clipboard: struct { resource: std.Uri, text: []const u8 },
    untitled,
};

const editor_browser = @import("../../../../editor/browser/editorBrowser.zig");

/// Typed form of the active pane control. A composite can expose its
/// active inner code editor without itself being a text-editor pane.
pub const TextEditorControl = union(enum) {
    code: editor_browser.ICodeEditor,
    diff: editor_browser.IDiffEditor,
    composite: editor_browser.ICodeEditor,

    pub fn getCodeEditor(self: TextEditorControl) ?editor_browser.ICodeEditor {
        return switch (self) {
            .code, .composite => |control| control,
            .diff => |control| control.getModifiedEditor(),
        };
    }
};

pub const IEditorService = struct {
    active_text_editor_control_fn: ?*const fn (*anyopaque) ?TextEditorControl = null,
    open_diff_fn: ?*const fn (*anyopaque, DiffOperand, DiffOperand) anyerror!void = null,
    new_untitled_fn: ?*const fn (*anyopaque, ?[]const u8) anyerror!void = null,

    context: *anyopaque,
    active_editor_pane_fn: *const fn (*anyopaque) ?editor.IVisibleEditorPane,
    active_editor_fn: *const fn (*anyopaque) ?*EditorInput,
    open_editor_fn: *const fn (*anyopaque, []const u8, OpenOptions) anyerror!void,
    open_editor_input_fn: ?*const fn (*anyopaque, *EditorInput, OpenOptions) anyerror!void = null,
    save_all_fn: ?*const fn (*anyopaque, *@import("../../../../base/common/windowDispatch.zig").Queue, bool) anyerror!bool = null,
    open_text_resource_fn: ?*const fn (*anyopaque, *@import("../../../common/editor/textResourceEditorInput.zig").TextResourceEditorInput, EditorTarget) anyerror!void = null,
    request_open_resource_uri_fn: ?*const fn (*anyopaque, std.Uri, []const u8) anyerror!void = null,
    open_multi_diff_source_fn: ?*const fn (*anyopaque, []const u8, []const u8) anyerror!void = null,
    open_multi_diff_resources_fn: ?*const fn (*anyopaque, editor.IResourceMultiDiffEditorInput) anyerror!void = null,
    request_close_editor: ?*const fn (*anyopaque, editor.GroupIdentifier, *EditorInput, bool) anyerror!void = null,
    request_open_editor: *const fn (*anyopaque, []const u8, OpenOptions, EditorTarget) anyerror!void,
    get_editors: *const fn (*anyopaque, std.mem.Allocator) anyerror![]IEditorIdentifier,
    next_visible_editor: ?*const fn (*anyopaque, *usize) ?*EditorInput = null,
    get_visible_text_resources: ?*const fn (*anyopaque, std.mem.Allocator) anyerror![]std.Uri = null,
    replace_editors: *const fn (*anyopaque, []const EditorReplacement, editor.GroupIdentifier) anyerror!void,
    on_did_active_editor_change: *Emitter(?*EditorInput),
    on_did_visible_editors_change: *Emitter(void),
    on_did_close_editor: *Emitter(IEditorCloseEvent),

    pub fn openDiff(self: IEditorService, original: DiffOperand, modified: DiffOperand) !void {
        return (self.open_diff_fn orelse return error.EditorOpeningUnavailable)(self.context, original, modified);
    }

    pub fn newUntitled(self: IEditorService, language: ?[]const u8) !void {
        return (self.new_untitled_fn orelse return error.EditorOpeningUnavailable)(self.context, language);
    }

    pub fn saveAll(self: IEditorService, window: *@import("../../../../base/common/windowDispatch.zig").Queue, include_untitled: bool) !bool {
        const save = self.save_all_fn orelse return error.SaveUnsupported;
        return save(self.context, window, include_untitled);
    }

    pub fn openEditor(self: IEditorService, resource: []const u8, options: OpenOptions) !void {
        try self.open_editor_fn(self.context, resource, options);
    }

    /// Opens a typed editor input (the terminal equivalent of upstream
    /// `IEditorService.openEditor(editor: IEditorInput)`). Panes that are not
    /// resource-backed (the Settings editor) use this entry.
    pub fn openEditorInput(self: IEditorService, input: *EditorInput, options: OpenOptions) !void {
        const open = self.open_editor_input_fn orelse return error.EditorOpeningUnavailable;
        try open(self.context, input, options);
    }

    pub fn openTextResource(self: IEditorService, input: *@import("../../../common/editor/textResourceEditorInput.zig").TextResourceEditorInput, target: EditorTarget) !void {
        const open = self.open_text_resource_fn orelse return error.EditorOpeningUnavailable;
        try open(self.context, input, target);
    }

    pub fn requestOpenResourceUri(self: IEditorService, uri: std.Uri, label: []const u8) !void {
        const open = self.request_open_resource_uri_fn orelse return error.EditorOpeningUnavailable;
        try open(self.context, uri, label);
    }

    pub fn openMultiDiffSource(self: IEditorService, source_uri: []const u8, label: []const u8) !void {
        const open = self.open_multi_diff_source_fn orelse return error.MultiDiffUnavailable;
        try open(self.context, source_uri, label);
    }

    pub fn openMultiDiffResources(self: IEditorService, input: editor.IResourceMultiDiffEditorInput) !void {
        const open = self.open_multi_diff_resources_fn orelse return error.MultiDiffUnavailable;
        try open(self.context, input);
    }

    pub fn requestOpenEditor(self: IEditorService, resource: []const u8, options: OpenOptions, target: EditorTarget) !void {
        try self.request_open_editor(self.context, resource, options, target);
    }

    pub fn requestCloseEditor(self: IEditorService, group: editor.GroupIdentifier, input: *EditorInput, preserve_focus: bool) !void {
        const close = self.request_close_editor orelse return error.EditorClosingUnavailable;
        try close(self.context, group, input, preserve_focus);
    }

    /// Sequential editors in grid appearance order. Caller owns the slice.
    pub fn getEditors(self: IEditorService, allocator: std.mem.Allocator) ![]IEditorIdentifier {
        return self.get_editors(self.context, allocator);
    }

    /// One active input per nonempty group. Iterate synchronously so a
    /// tree filter can query visibleEditors without allocating per item.
    pub fn visibleEditors(self: IEditorService) VisibleEditors {
        return .{ .context = self.context, .next_fn = self.next_visible_editor };
    }

    pub const VisibleEditors = struct {
        context: *anyopaque,
        next_fn: ?*const fn (*anyopaque, *usize) ?*EditorInput,
        index: usize = 0,

        pub fn next(self: *VisibleEditors) ?*EditorInput {
            const advance = self.next_fn orelse return null;
            return advance(self.context, &self.index);
        }
    };

    /// URI projection of the mounted visible text editor controls. The
    /// caller owns the slice; URI components remain borrowed from the models.
    pub fn getVisibleTextResources(self: IEditorService, allocator: std.mem.Allocator) ![]std.Uri {
        if (self.get_visible_text_resources) |get| return get(self.context, allocator);
        return allocator.alloc(std.Uri, 0);
    }

    pub fn replaceEditors(self: IEditorService, replacements: []const EditorReplacement, group_id: editor.GroupIdentifier) !void {
        try self.replace_editors(self.context, replacements, group_id);
    }

    pub fn activeTextEditorControl(self: IEditorService) ?TextEditorControl {
        const get = self.active_text_editor_control_fn orelse return null;
        return get(self.context);
    }

    pub fn activeEditorPane(self: IEditorService) ?editor.IVisibleEditorPane {
        return self.active_editor_pane_fn(self.context);
    }

    pub fn activeEditor(self: IEditorService) ?*EditorInput {
        return self.active_editor_fn(self.context);
    }
};

test "editor service: text editor selections keep points and ranges" {
    var point_options = OpenOptions{};
    applyTextEditorSelection(&point_options, .{ .start_line_number = 2, .start_column = 3 });
    const point = point_options.selection_range_utf16.?;
    try std.testing.expectEqual(@as(usize, 2), point.startLineNumber);
    try std.testing.expectEqual(@as(usize, 3), point.startColumn);
    try std.testing.expectEqual(@as(usize, 2), point.endLineNumber);
    try std.testing.expectEqual(@as(usize, 3), point.endColumn);

    var range_options = OpenOptions{};
    applyTextEditorSelection(&range_options, .{ .start_line_number = 2, .start_column = 3, .end_line_number = 4, .end_column = 5 });
    const range = range_options.selection_range_utf16.?;
    try std.testing.expectEqual(@as(usize, 4), range.endLineNumber);
    try std.testing.expectEqual(@as(usize, 5), range.endColumn);
}

/// Mounted pane operations used by history to track and restore navigation.
pub const NavigationPane = struct {
    context: *anyopaque,
    on_will_dispose: *Emitter(void),
    path: []const u8,
    top_line: usize,
    selection: *const fn (*anyopaque, std.mem.Allocator, bool) anyerror!?editor.IEditorPaneSelection,
    subscribe: *const fn (*anyopaque, SelectionListener, ContentListener) anyerror!void,
    unsubscribe: *const fn (*anyopaque, SelectionListener, ContentListener) void,
    restore: *const fn (*anyopaque, ?editor.EditorOptions, usize) void,
    report_error: *const fn (*anyopaque, anyerror) void,

    pub const ContentListener = @import("../../../../editor/common/services/editorDocument.zig").ChangeListener;
    pub const SelectionListener = struct {
        context: *anyopaque,
        callback: *const fn (*anyopaque, editor.EditorPaneSelectionChangeReason) void,
    };
};

pub const IEditorNavigationHost = struct {
    context: *anyopaque,
    active_changed: *Emitter(?*EditorInput),
    visible_changed: *Emitter(void),
    closed: *Emitter(IEditorCloseEvent),
    active_group: *const fn (*anyopaque) editor.GroupIdentifier,
    active_pane: *const fn (*anyopaque, PaneSource) ?NavigationPane,
    activate_group: *const fn (*anyopaque, editor.GroupIdentifier) bool,
    reveal_active: *const fn (*anyopaque) void,
    restore_closed: *const fn (*anyopaque, usize, bool) void,
    visit_paths: *const fn (*anyopaque, *anyopaque, *const fn (*anyopaque, []const u8) void) void,

    pub const PaneSource = enum { model, mounted };
};
