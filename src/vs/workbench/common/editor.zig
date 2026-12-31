// Port of the editor-group declarations in
// `src/vs/workbench/common/editor.ts`.
//
// Only the portions needed by `EditorGroupModel` and the terminal tab shell
// are ported. Upstream `IUntypedEditorInput` is a large union of resource
// editor inputs; the TUI workbench identifies inputs by a canonical path
// string until `src/vs/base/common/uri.zig` is ported, so `UntypedEditorInput`
// keeps the resource/editor-id matching fields only.

const std = @import("std");
const Position = @import("../../editor/common/core/position.zig").Position;
const Selection = @import("../../editor/common/core/selection.zig").Selection;

/// Local resource subset of IResourceDiffEditorInput.
pub const IResourceDiffEditorInput = struct {
    original: []const u8,
    modified: []const u8,
};

/// Local resource subset of IResourceMergeEditorInput. Names and
/// descriptions for the inputs are derived from the two file paths.
pub const IResourceMergeEditorInput = struct {
    input1: []const u8,
    input2: []const u8,
    base: []const u8,
    result: []const u8,
};

/// Port of IResourceMultiDiffEditorInput. The source is optional for
/// caller-supplied resource pairs; the concrete input owns a generated URI.
pub const IMultiDiffEditorResource = struct {
    /// Minecode extension for read-only text preceding the changed files.
    is_preamble: bool = false,
    original: ?std.Uri = null,
    modified: ?std.Uri = null,
    goToFileResource: ?std.Uri = null,
};
pub const IMultiDiffEditorOptions = struct {
    preserveFocus: bool = false,
    viewState: ?@import("../../editor/common/multiDiffEditor.zig").IMultiDiffEditorOptionsViewState = null,
};
pub const IResourceMultiDiffEditorInput = struct {
    multiDiffSource: ?std.Uri = null,
    label: ?[]const u8 = null,
    resources: ?[]const IMultiDiffEditorResource = null,
    isTransient: bool = false,
    options: IMultiDiffEditorOptions = .{},
};

pub const GroupIdentifier = u32;

pub const IEditorWillMoveEvent = struct {
    group_id: GroupIdentifier,
    editor: *@import("editor/editorInput.zig").EditorInput,
    target: GroupIdentifier,
};

pub const DEFAULT_EDITOR_ASSOCIATION = struct {
    pub const id = "default";
    pub const display_name = "Text Editor";
    pub const provider_display_name = "Built-in";
};

/// Mirrors upstream `EditorInputCapabilities`. Upstream uses a const enum with
/// bit flags; Zig has no flag enums, so the values are plain integers.
pub const EditorInputCapabilities = struct {
    pub const None: u32 = 0;
    pub const Readonly: u32 = 1 << 1;
    pub const Untitled: u32 = 1 << 2;
    pub const Singleton: u32 = 1 << 3;
    pub const RequiresTrust: u32 = 1 << 4;
    pub const CanSplitInGroup: u32 = 1 << 5;
    pub const ForceDescription: u32 = 1 << 6;
    pub const CanDropIntoEditor: u32 = 1 << 7;
    pub const MultipleEditors: u32 = 1 << 8;
    pub const Scratchpad: u32 = 1 << 9;
    pub const ForceReveal: u32 = 1 << 10;
    pub const RequiresModal: u32 = 1 << 11;
    pub const ExcludeFromEditorLimit: u32 = 1 << 12;
    pub const CannotClose: u32 = 1 << 13;
    pub const ProvidesTitle: u32 = 1 << 14;
};

pub const LabelFormat = enum { default, short, medium, long };

pub const Verbosity = enum {
    SHORT,
    MEDIUM,
    LONG,
};

/// Mirrors upstream `EditorPaneSelectionChangeReason`.
pub const EditorPaneSelectionChangeReason = enum {
    PROGRAMMATIC,
    USER,
    EDIT,
    NAVIGATION,
    JUMP,
};

pub const EditorPaneSelectionChangeEvent = struct {
    reason: EditorPaneSelectionChangeReason,
};

/// Mirrors upstream `EditorPaneSelectionCompareResult`.
pub const EditorPaneSelectionCompareResult = enum {
    IDENTICAL,
    SIMILAR,
    DIFFERENT,
};

/// The subset of upstream `IEditorOptions` needed to restore a pane selection.
pub const EditorOptions = struct {
    pinned: ?bool = null,
    sticky: ?bool = null,
    index: ?usize = null,
    selection: ?Selection = null,
    center_selection_if_outside_viewport: bool = false,
    selection_source: ?@import("../../editor/common/cursorEvents.zig").TextEditorSelectionSource = null,
};

/// Port of IVisibleEditorPane. The terminal's pane adapter supplies a typed
/// input and editor ID; the control remains an opaque widget until the caller
/// checks that ID, as the browser does with its editor-pane type guards.
pub const IMultiDiffEditorFileListHost = struct {
    context: *anyopaque,
    focus_file_list: *const fn (*anyopaque) anyerror!void,
    restore_focus_file_list: ?*const fn (*anyopaque) void = null,
    pub fn focusFileList(self: IMultiDiffEditorFileListHost) !void {
        try self.focus_file_list(self.context);
    }
};

/// The terminal merge pane exposes the result editor as its control,
/// plus the actions the upstream MergeEditorViewModel supports here.
pub const IMergeEditor = struct {
    pub const Action = enum { next, previous, toggle_input1, toggle_input2 };

    context: *anyopaque,
    run: *const fn (*anyopaque, Action) anyerror!void,
};

pub const IVisibleEditorPane = struct {
    /// A retained file pane can show a custom editor in just one group.
    custom_editor_view_type: ?[]const u8 = null,
    merge_editor: ?IMergeEditor = null,
    on_will_dispose: ?*@import("../../base/common/event.zig").Emitter(void) = null,
    on_did_change_control: ?*@import("../../base/common/event.zig").Emitter(void) = null,
    context: *anyopaque,
    input: *@import("editor/editorInput.zig").EditorInput,
    /// Upstream `IEditorPane.options`, using the ported options subset.
    options: ?EditorOptions = null,
    id: []const u8,
    get_control_fn: *const fn (*anyopaque) ?*anyopaque,
    multi_diff_file_list_host: ?IMultiDiffEditorFileListHost = null,

    pub fn getId(self: IVisibleEditorPane) []const u8 {
        return self.id;
    }

    pub fn getControl(self: IVisibleEditorPane) ?*anyopaque {
        return self.get_control_fn(self.context);
    }
};

/// Port of upstream `IEditorPaneSelection`.
pub const IEditorPaneSelection = struct {
    context: *anyopaque,
    /// Terminal adapter for upstream's `instanceof TextEditorPaneSelection`.
    kind: []const u8 = "unknown",
    compare_fn: *const fn (context: *anyopaque, other: *const IEditorPaneSelection) EditorPaneSelectionCompareResult,
    restore_fn: *const fn (context: *anyopaque, options: EditorOptions) EditorOptions,
    log_fn: ?*const fn (context: *anyopaque) []const u8 = null,
    /// Terminal ownership hook; upstream selections are garbage-collected.
    dispose_fn: ?*const fn (context: *anyopaque) void = null,

    pub fn compare(self: IEditorPaneSelection, other: *const IEditorPaneSelection) EditorPaneSelectionCompareResult {
        return self.compare_fn(self.context, other);
    }
    pub fn restore(self: IEditorPaneSelection, options: EditorOptions) EditorOptions {
        return self.restore_fn(self.context, options);
    }
    pub fn log(self: IEditorPaneSelection) ?[]const u8 {
        const log_fn = self.log_fn orelse return null;
        return log_fn(self.context);
    }
    pub fn dispose(self: IEditorPaneSelection) void {
        if (self.dispose_fn) |dispose_fn| dispose_fn(self.context);
    }
};

/// Mirrors upstream `EditorCloseContext`.
pub const EditorCloseContext = enum {
    UNKNOWN,
    REPLACE,
    MOVE,
    UNPIN,
};

pub const SideBySideEditor = enum(u3) {
    PRIMARY = 1,
    SECONDARY = 2,
    BOTH = 3,
    ANY = 4,
};

/// The typed editor overloads of EditorResourceAccessor. Document URIs
/// borrow their model and path-only inputs borrow the original file path.
pub const EditorResourceAccessor = struct {
    const Input = @import("editor/editorInput.zig").EditorInput;
    const Sides = struct { primary: *Input, secondary: *Input };
    pub const Options = struct {
        support_side_by_side: ?enum { PRIMARY, SECONDARY, ANY } = null,
        filter_by_scheme: []const []const u8 = &.{},
    };
    pub const Pair = struct { primary: ?std.Uri, secondary: ?std.Uri };

    fn getSideEditors(input: *Input) ?Sides {
        if (@import("editor/sideBySideEditorInput.zig").is(input)) |side| return .{ .primary = side.primary, .secondary = side.secondary };
        if (@import("editor/diffEditorInput.zig").is(input)) |diff| return .{ .primary = diff.modified, .secondary = diff.original };
        return null;
    }

    // The browser's BOTH overload has a distinct return type.
    pub fn getOriginalUris(input: *Input, schemes: []const []const u8) ?Pair {
        const sides = getSideEditors(input) orelse return null;
        return .{
            .primary = getOriginalUri(sides.primary, .{ .filter_by_scheme = schemes }),
            .secondary = getOriginalUri(sides.secondary, .{ .filter_by_scheme = schemes }),
        };
    }

    // The browser's BOTH overload has a distinct return type.
    pub fn getCanonicalUris(input: *Input, schemes: []const []const u8) ?Pair {
        const sides = getSideEditors(input) orelse return null;
        return .{
            .primary = getCanonicalUri(sides.primary, .{ .filter_by_scheme = schemes }),
            .secondary = getCanonicalUri(sides.secondary, .{ .filter_by_scheme = schemes }),
        };
    }

    pub fn getCanonicalUri(editor: ?*Input, options: Options) ?std.Uri {
        var input = editor orelse return null;
        if (options.support_side_by_side) |side| {
            if (getSideEditors(input)) |sides| {
                input = switch (side) {
                    .PRIMARY => sides.primary,
                    .SECONDARY => sides.secondary,
                    .ANY => return getCanonicalUri(sides.primary, .{ .filter_by_scheme = options.filter_by_scheme }) orelse
                        getCanonicalUri(sides.secondary, .{ .filter_by_scheme = options.filter_by_scheme }),
                };
            }
        }
        // Preferred resources are not ported, so the canonical and original
        // resource resolve to the same URI in this workbench.
        const uri = original(input) orelse return null;
        if (options.filter_by_scheme.len == 0) return uri;
        for (options.filter_by_scheme) |scheme| if (std.mem.eql(u8, scheme, uri.scheme)) return uri;
        return null;
    }

    pub fn getOriginalUri(editor: ?*Input, options: Options) ?std.Uri {
        var input = editor orelse return null;
        if (options.support_side_by_side) |side| {
            if (getSideEditors(input)) |sides| {
                input = switch (side) {
                    .PRIMARY => sides.primary,
                    .SECONDARY => sides.secondary,
                    .ANY => return getOriginalUri(sides.primary, .{ .filter_by_scheme = options.filter_by_scheme }) orelse
                        getOriginalUri(sides.secondary, .{ .filter_by_scheme = options.filter_by_scheme }),
                };
            }
        }
        const uri = original(input) orelse return null;
        if (options.filter_by_scheme.len == 0) return uri;
        for (options.filter_by_scheme) |scheme| if (std.mem.eql(u8, scheme, uri.scheme)) return uri;
        return null;
    }

    fn original(input: *Input) ?std.Uri {
        const FileInput = IFileEditorInput;
        if (std.mem.eql(u8, input.type_id, FileInput.TYPE_ID) and input.impl != null) {
            const file: *FileInput = @ptrCast(@alignCast(input.impl.?));
            return file.document.model.uri();
        }
        const ResourceInput = @import("editor/textResourceEditorInput.zig").TextResourceEditorInput;
        if (std.mem.eql(u8, input.type_id, ResourceInput.ID) and input.impl != null) {
            const resource: *ResourceInput = @ptrCast(@alignCast(input.impl.?));
            return resource.document.model.uri();
        }
        const path = input.resource orelse return null;
        // Resource-backed controls such as a terminal carry a serialized
        // URI. Exclude drive-qualified paths just as the editor resolver does.
        if (@import("../services/editor/common/editorResolverService.zig").resourceScheme(path) != null) {
            return std.Uri.parse(path) catch null;
        }
        if (!std.fs.path.isAbsolute(path)) return null;
        return .{ .scheme = "file", .path = .{ .raw = path } };
    }
};

/// Mirrors upstream `EditorsOrder`.
pub const EditorsOrder = enum {
    MOST_RECENTLY_ACTIVE,
    SEQUENTIAL,
};

/// Mirrors upstream `GroupModelChangeKind`.
pub const GroupModelChangeKind = enum {
    // Group changes
    GROUP_ACTIVE,
    GROUP_INDEX,
    GROUP_LABEL,
    GROUP_LOCKED,

    // Editors change
    EDITORS_SELECTION,

    // Editor changes
    EDITOR_OPEN,
    EDITOR_CLOSE,
    EDITOR_MOVE,
    EDITOR_ACTIVE,
    EDITOR_LABEL,
    EDITOR_CAPABILITIES,
    EDITOR_PIN,
    EDITOR_TRANSIENT,
    EDITOR_STICKY,
    EDITOR_DIRTY,
    EDITOR_WILL_DISPOSE,
};

/// Mirrors upstream `IMatchEditorOptions`.
pub const MatchEditorOptions = struct {
    support_side_by_side: ?SideBySideEditor = null,
    strict_equals: bool = false,
};

/// Terminal adaptation of upstream `IUntypedEditorInput`: identity is the
/// canonical resource string plus the optional editor-id override.
pub const UntypedEditorInput = struct {
    resource: ?[]const u8 = null,
    editor_id: ?[]const u8 = null,
    /// Composite (side-by-side/diff) untyped inputs carry both sides.
    primary: ?*const UntypedEditorInput = null,
    secondary: ?*const UntypedEditorInput = null,
};

test "capabilities keep upstream bit values" {
    try std.testing.expectEqual(@as(u32, 0), EditorInputCapabilities.None);
    try std.testing.expectEqual(@as(u32, 2), EditorInputCapabilities.Readonly);
    try std.testing.expectEqual(@as(u32, 16), EditorInputCapabilities.RequiresTrust);
}

/// Active editor position and selection summary for the status bar.
pub const SelectionStatus = struct {
    line: usize = 1,
    column: usize = 1,
    selections: usize = 0,
    /// Index of the primary selection in document order. The editor puts it first.
    primary_index: usize = 0,
    characters: usize = 0,
};

pub const SelectionFormatter = *const fn (buffer: []u8, status: SelectionStatus) []const u8;

// IFileEditorInput retains the resolved document across pane changes. The
// files contribution supplies the implementation and owns the dirty listener.
const FileDocument = @import("../../editor/common/services/editorDocument.zig").EditorDocument;
pub const IFileEditorFactory = struct {
    type_id: []const u8,
    createFileEditor: *const fn (std.mem.Allocator, *FileDocument) anyerror!*IFileEditorInput,
    isFileEditor: *const fn (*const @import("editor/editorInput.zig").EditorInput) bool,
};

pub const IFileEditorInput = struct {
    pub const TYPE_ID = "workbench.editors.files.fileEditorInput";
    base: @import("editor/editorInput.zig").EditorInput,
    document: *FileDocument,
    refs: usize = 1,
    destroy: *const fn (*IFileEditorInput) void,
    create: *const fn (std.mem.Allocator, *FileDocument) anyerror!*IFileEditorInput,

    pub fn retain(self: *IFileEditorInput) *IFileEditorInput {
        self.refs += 1;
        return self;
    }
    pub fn deinit(self: *IFileEditorInput) void {
        self.refs -= 1;
        if (self.refs == 0) self.destroy(self);
    }
    pub fn copyInput(self: *IFileEditorInput) !*IFileEditorInput {
        return self.create(self.base.allocator, self.document);
    }
    pub fn interface(self: *IFileEditorInput) *@import("editor/editorInput.zig").EditorInput {
        return &self.base;
    }
};
