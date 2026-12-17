// Port of shared group view contracts from `src/vs/workbench/browser/parts/editor/editor.ts`.
// TextEditorPaneSelection mirrors the value object in the sibling textEditor.ts.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const editor = @import("../../../common/editor.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const Selection = @import("../../../../editor/common/core/selection.zig").Selection;

/// Upstream's `TEXT_EDITOR_SELECTION_THRESHOLD`.
const selection_threshold = 10;

/// Match the source before borrowing the active pane's selection. A menu
/// can stay open across a change of editor in the same group.
pub fn fillActiveEditorSelection(allocator: Allocator, group: anytype, expected: *@import("../../../common/editor/editorInput.zig").EditorInput, options: editor.EditorOptions) !editor.EditorOptions {
    const active = group.activeTab() orelse return options;
    if (!expected.matches(.{ .input = active.input })) return options;
    const selection = try active.getSelection(allocator) orelse return options;
    defer selection.dispose();
    return selection.restore(options);
}

pub const EditorPartOptions = struct {
    show_tabs: @import("../../../services/layout/browser/layoutService.zig").EditorTabsMode = .multiple,
    breadcrumbs_enabled: bool = false,
};

pub const EditorPartOptionsChange = struct { old: EditorPartOptions, new: EditorPartOptions };

pub fn impactsEditorPartOptions(change: configuration.Change) bool {
    return configuration.affectsConfiguration(change, "workbench.editor") or
        configuration.affectsConfiguration(change, "workbench.iconTheme") or
        configuration.affectsConfiguration(change, "window.density");
}

pub const TextEditorPaneSelection = struct {
    allocator: std.mem.Allocator,
    selection: Selection,
    log_buf: [128]u8 = undefined,

    pub fn init(allocator: std.mem.Allocator, selection: Selection) TextEditorPaneSelection {
        return .{ .allocator = allocator, .selection = selection };
    }

    pub fn create(allocator: std.mem.Allocator, selection: Selection) !*TextEditorPaneSelection {
        const self = try allocator.create(TextEditorPaneSelection);
        self.* = init(allocator, selection);
        return self;
    }

    fn dispose(context: *anyopaque) void {
        const self: *TextEditorPaneSelection = @ptrCast(@alignCast(context));
        self.allocator.destroy(self);
    }

    pub fn interface(self: *TextEditorPaneSelection) editor.IEditorPaneSelection {
        return .{
            .context = self,
            .kind = "text",
            .compare_fn = compare,
            .restore_fn = restore,
            .log_fn = log,
            .dispose_fn = dispose,
        };
    }

    fn compare(context: *anyopaque, other: *const editor.IEditorPaneSelection) editor.EditorPaneSelectionCompareResult {
        const self: *TextEditorPaneSelection = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, other.kind, "text")) return .DIFFERENT;
        const other_text: *const TextEditorPaneSelection = @ptrCast(@alignCast(other.context));
        const this_line = @min(self.selection.selectionStartLineNumber, self.selection.positionLineNumber);
        const other_line = @min(other_text.selection.selectionStartLineNumber, other_text.selection.positionLineNumber);
        if (this_line == other_line) return .IDENTICAL;
        const distance = if (this_line > other_line) this_line - other_line else other_line - this_line;
        if (distance < selection_threshold) return .SIMILAR;
        return .DIFFERENT;
    }

    fn restore(context: *anyopaque, options: editor.EditorOptions) editor.EditorOptions {
        const self: *TextEditorPaneSelection = @ptrCast(@alignCast(context));
        var restored = options;
        restored.selection = self.selection;
        restored.center_selection_if_outside_viewport = true;
        return restored;
    }

    fn log(context: *anyopaque) []const u8 {
        const self: *TextEditorPaneSelection = @ptrCast(@alignCast(context));
        return std.fmt.bufPrint(&self.log_buf, "line: {d}-{d}, col: {d}-{d}", .{
            self.selection.startLineNumber,
            self.selection.endLineNumber,
            self.selection.startColumn,
            self.selection.endColumn,
        }) catch "";
    }
};

/// Handle returned by a contribution's resource input factory. The tab
/// consumes it on a successful mount. Copying creates an independent input
/// for the target group.
pub const ResourceInput = struct {
    base: *@import("../../../common/editor/editorInput.zig").EditorInput,
    context: *anyopaque,
    path: []const u8,
    dispose: *const fn (*anyopaque) void,
    create: *const fn (Allocator, []const u8) anyerror!ResourceInput,
};

/// Hit rectangle of one visible tab in the terminal tab strip. The browser
/// derives the same information from DOM tab elements.
pub const TabHit = struct {
    start: usize,
    end: usize,
    index: usize,
    /// The close/dirty cell, when the tab paints one.
    close_start: ?usize = null,
    close_end: ?usize = null,
};

/// The group supplies the model, geometry and retained title controls consumed by the tab strip.
pub fn TabStrip(comptime Tab: type) type {
    return struct {
        context: *anyopaque,
        allocator: Allocator,
        group: *@import("../../../services/editor/common/editorGroupsService.zig").EditorGroup,
        rect: ui.Rect,
        visible: bool,
        title: ?*ui.Node,
        active: ?Tab,
        ordered_tabs: *const fn (*anyopaque, Allocator, *std.ArrayList(Tab)) anyerror!void,
        title_action_hit: *?TitleActionHit,
        title_control: *@import("editorTitleControl.zig").EditorTitleControl,
        toolbar_hits: *std.array_list.Managed(@import("editorTitleControl.zig").ToolbarHit),
        hits: *std.array_list.Managed(TabHit),
        tab_dom_root: *?*ui.Node,
    };
}

pub const TitleActionHit = struct { start: usize, end: usize, dropdown_start: ?usize = null };
