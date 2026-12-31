// Port of `src/vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditorFileList.ts`.
// The terminal keeps the existing CompressibleObjectTree/List for model,
// selection, focus, hit testing and scrolling state. Its body is a `ui` DOM
// subtree owned by the tree's shared `ui.RowHost`: each visible row owns one
// retained template (surface, twistie, icon, clipped inline line and trailing
// status letter) that is updated in place across repaints and relayout. Rows
// leaving the window are disposed by the host and recreated on re-entry.
// Model and viewport events drive contents and selection; no render-time model
// scan is needed.
const std = @import("std");
const editor_view = @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig");
const View = editor_view.IEditorView;
const ui = @import("ui");
const Allocator = std.mem.Allocator;
const common = @import("../common/multiDiffEditor.zig");
const css = @import("media/multiDiffEditorWithFileList_css.zig");
const widget_mod = @import("../../../../editor/browser/widget/multiDiffEditor/multiDiffEditorWidget.zig");
const model = @import("../../../../editor/browser/widget/multiDiffEditor/multiDiffEditorViewModel.zig");
const runOnChangeModule = @import("../../../../base/common/observableInternal/utils/runOnChange.zig");
const std_uri = @import("../../../../base/common/stdUri.zig");
const ResourceTree = @import("../../../../base/common/resourceTree.zig").ResourceTree;
const object_tree = @import("../../../../base/browser/ui/tree/objectTree.zig");
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;
const list_service = @import("../../../../platform/list/browser/listService.zig");
const abstract_tree_mod = @import("../../../../base/browser/ui/tree/abstractTree.zig");
const event = @import("../../../../base/common/event.zig");
const Workspace = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const WorkspaceFoldersChangeEvent = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceFoldersChangeEvent;
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;
const file_icon = @import("../../../services/themes/browser/fileIconThemeData.zig");

pub const MultiDiffFileStatus = enum {
    added,
    deleted,
    modified,
    renamed,
    pub fn letter(self: MultiDiffFileStatus) u21 {
        return switch (self) {
            .added => 'A',
            .deleted => 'D',
            .modified => 'M',
            .renamed => 'R',
        };
    }
    pub fn label(self: MultiDiffFileStatus) []const u8 {
        return switch (self) {
            .added => "Added",
            .deleted => "Deleted",
            .modified => "Modified",
            .renamed => "Renamed",
        };
    }
};

pub fn getItemUri(item: *model.DocumentDiffItemViewModel) std.Uri {
    const doc = item.documentDiffItem;
    return (doc.modified orelse doc.original.?).uri;
}

pub fn getFileStatus(item: *model.DocumentDiffItemViewModel, arena: Allocator) !MultiDiffFileStatus {
    const doc = item.documentDiffItem;
    const original = doc.original orelse return .added;
    const modified = doc.modified orelse return .deleted;
    return if (std.mem.eql(u8, try std_uri.path(original.uri, arena), try std_uri.path(modified.uri, arena))) .modified else .renamed;
}

fn parentPath(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "/";
    return if (slash == 0) "/" else path[0..slash];
}
fn basename(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
}
fn isParent(parent: []const u8, path: []const u8) bool {
    if (parent.len == 1 and parent[0] == '/') return true;
    if (path.len < parent.len) return false;
    const equal = if (@import("builtin").os.tag == .windows) std.ascii.eqlIgnoreCase(parent, path[0..parent.len]) else std.mem.eql(u8, parent, path[0..parent.len]);
    return equal and (path.len == parent.len or path[parent.len] == '/');
}

pub fn getCommonFolderPath(paths: []const []const u8) []const u8 {
    if (paths.len == 0) return "/";
    var common_path = parentPath(paths[0]);
    for (paths[1..]) |path| {
        const parent = parentPath(path);
        while (!isParent(common_path, parent)) {
            if (std.mem.eql(u8, common_path, "/")) break;
            common_path = parentPath(common_path);
        }
    }
    return common_path;
}

const FileListDomTemplate = struct {
    surface: *ui.Node,
    twistie: *ui.Node,
    icon: *ui.Node,
    line: *ui.Node,
    status: *ui.Node,
    runs: std.ArrayList(*ui.Node),
};

pub const MultiDiffEditorFileList = struct {
    const Self = @This();
    const Widget = widget_mod.MultiDiffEditorWidget;
    pub const FileRow = struct {
        item: *model.DocumentDiffItemViewModel,
        path: []const u8,
        name: []const u8,
        description: []const u8,
        status: MultiDiffFileStatus,
        element: ElementData,
    };
    pub const FolderRow = struct { path: []const u8, name: []const u8, element: ElementData };
    pub const ElementData = union(enum) { file: *FileRow, folder: *FolderRow };
    pub const Element = *const ElementData;
    pub const Tree = object_tree.CompressibleObjectTree(Element);
    const PathTree = ResourceTree(std.ArrayList(*FileRow), void);
    pub const Host = struct { context: *anyopaque, focus_diff: *const fn (*anyopaque) void };

    allocator: Allocator,
    widget: *Widget,
    workspace: ?*Workspace,
    host: Host,
    tree: *Tree,
    list_focus: list_service.ListFocus,
    arena: std.heap.ArenaAllocator,
    files: []*FileRow = &.{},
    folders: []*FolderRow = &.{},
    model_value: ?*model.MultiDiffEditorViewModel = null,
    model_listener: ?*runOnChangeModule.RunOnChange(void, void) = null,
    layout_listener: ?event.SignalSubscription = null,
    workspace_listener: ?event.SignalSubscription = null,
    mode: common.MultiDiffEditorFileListViewMode,
    theme: ?*const ThemeColors = null,
    file_icons: *const file_icon.FileIconThemeData = &.{},
    last_error: ?anyerror = null,
    last_clicked_item: ?*model.DocumentDiffItemViewModel = null,
    last_click_time: i64 = 0,
    dom_body: ViewBody = .{},
    /// RowHost lifecycle diagnostics: visible-row templates are created once
    /// and disposed only when their row leaves the window or the host rebinds.
    dom_templates_created: usize = 0,
    dom_templates_disposed: usize = 0,

    pub fn create(allocator: Allocator, widget: *Widget, workspace: ?*Workspace, lists: ?*list_service.ListService, host: Host, mode: common.MultiDiffEditorFileListViewMode) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        const tree_settings = if (lists) |service| service.workbenchTreeSettings() else list_service.WorkbenchTreeSettings{};
        const tree = try Tree.init(allocator, "MultiDiffEditorFileList", true, .{
            .multiple_selection_support = false,
            .indent = tree_settings.indent,
            .render_indent_guides = tree_settings.render_indent_guides,
            .expand_only_on_twistie_click = tree_settings.expand_only_on_twistie_click,
            .enable_sticky_scroll = tree_settings.enable_sticky_scroll,
        });
        errdefer tree.deinit();
        self.* = .{
            .allocator = allocator,
            .widget = widget,
            .workspace = workspace,
            .host = host,
            .tree = tree,
            .list_focus = .init(allocator),
            .arena = std.heap.ArenaAllocator.init(allocator),
            .mode = mode,
        };
        errdefer {
            self.detachListeners();
            self.list_focus.deinit();
            self.arena.deinit();
        }
        tree.setActivateHandler(self, onActivate);
        tree.view.setFindLabelProvider(self, treeFindLabel);
        self.tree.setDomRenderer(self.fileListDomRenderer());
        self.tree.view.widget.selection_context = self;
        self.tree.view.widget.on_selection = onListSelection;
        self.tree.view.widget.view.setScrollObserver(.{ .context = self, .callback = onListScroll });
        self.layout_listener = try widget.on_did_change_layout.listenDisposable(self, onLayout);
        if (workspace) |service| self.workspace_listener = try service.on_did_change_workspace_folders.listenDisposable(self, onWorkspaceFolder);
        if (lists) |service| try service.register(.{
            .context = self,
            .focus = &self.list_focus,
            .run = runListCommand,
            .update_tree_options = applyTreeOptions,
            .selection_count = listSelectionCount,
            .multiple_selection_support = false,
            .scroll_boundary = listScrollBoundary,
            .tree_element_state = treeElementState,
            .clear_selection = clearListSelection,
            .has_focus = hasListFocus,
            .sticky_scroll_focused = stickyScrollFocused,
            .on_did_change_sticky_scroll_focused = &self.tree.view.on_did_change_sticky_scroll_focused,
            .focus_index = listFocusIndex,
            .selection_indices = listSelectionIndices,
            .set_selection_indices = setListSelectionIndices,
            .focus_parent = focusParentList,
            .collapse_all = collapseAllList,
            .collapse_all_to_focus = collapseAllToFocusList,
            .select_all = selectAllList,
            .scroll_top = scrollTopValue,
            .set_scroll_top = setScrollTopValue,
            .scroll_left = scrollLeftValue,
            .set_scroll_left = setScrollLeftValue,
            .sticky_scroll_collapse = stickyScrollCollapseList,
            .sticky_scroll_select = stickyScrollSelectList,
            .sticky_scroll_toggle_expand = stickyScrollToggleExpandList,
            .tree_find = self.tree.view.treeFindAccess(),
        });
        try self.setModel(widget.getViewModel());
        return self;
    }

    fn applyTreeOptions(context: *anyopaque, update: abstract_tree_mod.OptionsUpdate) !void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.tree.view.updateOptions(update);
    }

    fn listSelectionCount(context: *anyopaque) usize {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.tree.view.widget.getSelection().len;
    }

    fn listFocusIndex(context: *anyopaque) ?usize {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.tree.view.focusIndex();
    }

    fn listSelectionIndices(context: *anyopaque) []const usize {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.tree.view.widget.getSelection();
    }

    fn setListSelectionIndices(context: *anyopaque, indices: []const usize) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.tree.view.setSelectionIndices(indices);
    }

    fn focusParentList(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.tree.view.focusParent();
    }

    fn collapseAllList(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.tree.view.collapseAll();
    }

    fn collapseAllToFocusList(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.tree.view.collapseAllToFocus();
    }

    fn selectAllList(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.tree.view.selectAll();
    }

    fn scrollTopValue(context: *anyopaque) f64 {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.tree.view.widget.scrollTop();
    }

    fn setScrollTopValue(context: *anyopaque, value: f64) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.tree.view.widget.setScrollTop(value);
    }

    fn scrollLeftValue(context: *anyopaque) usize {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.tree.view.widget.scrollLeft();
    }

    fn setScrollLeftValue(context: *anyopaque, value: usize) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.tree.view.widget.setScrollLeft(value);
    }

    fn stickyScrollCollapseList(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.tree.view.stickyScrollCollapseFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn treeFindLabel(_: *anyopaque, element: *const anyopaque) []const u8 {
        const item: *const ElementData = @ptrCast(@alignCast(element));
        return switch (item.*) {
            .file => |file| file.name,
            .folder => |folder| folder.name,
        };
    }

    fn stickyScrollSelectList(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.tree.view.stickyScrollSelectFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn stickyScrollToggleExpandList(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.tree.view.stickyScrollToggleExpandFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn onListSelection(context: ?*anyopaque, _: ?usize) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        self.list_focus.notifySelectionChanged();
    }

    fn listScrollBoundary(context: *anyopaque) list_service.ListScrollBoundary {
        const self: *Self = @ptrCast(@alignCast(context));
        const view = &self.tree.view.widget.view;
        return list_service.scrollBoundaryFor(view.scroll_top, view.scrollHeight(), view.viewport_height);
    }

    fn onListScroll(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.list_focus.notifyScrollChanged();
    }

    fn treeElementState(context: *anyopaque) ?list_service.TreeElementState {
        const self: *Self = @ptrCast(@alignCast(context));
        return list_service.treeElementStateFromNode(self.tree.view.focusedNode());
    }

    fn hasListFocus(context: *anyopaque) bool {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.tree.view.focusedNode() != null;
    }

    fn stickyScrollFocused(context: *anyopaque) bool {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.tree.stickyScrollFocused();
    }

    fn clearListSelection(context: *anyopaque, use_selection_navigation: bool) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.tree.view.clearSelection(use_selection_navigation);
        self.list_focus.notifySelectionChanged();
    }
    fn detachListeners(self: *Self) void {
        if (self.model_listener) |listener| listener.destroy();
        if (self.layout_listener) |listener| listener.dispose();
        if (self.workspace_listener) |listener| listener.dispose();
        self.model_listener = null;
        self.layout_listener = null;
        self.workspace_listener = null;
    }
    pub fn destroy(self: *Self) void {
        self.detachListeners();
        self.list_focus.deinit();
        self.tree.deinit();
        self.dom_body.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }
    pub fn setWorkspace(self: *Self, workspace: ?*Workspace) !void {
        if (self.workspace == workspace) return;
        if (self.workspace_listener) |listener| listener.dispose();
        self.workspace_listener = null;
        self.workspace = workspace;
        if (workspace) |service| self.workspace_listener = try service.on_did_change_workspace_folders.listenDisposable(self, onWorkspaceFolder);
        try self.rebuild();
    }
    pub fn setModel(self: *Self, value: ?*model.MultiDiffEditorViewModel) !void {
        if (self.model_value == value) return;
        if (self.model_listener) |listener| listener.destroy();
        self.model_listener = null;
        self.model_value = value;
        if (value) |vm| self.model_listener = try runOnChangeModule.runOnChange(void, void, self.allocator, vm.on_did_change_items.observable(), self, onItemsSignal);
        try self.rebuild();
    }
    fn onItemsSignal(self: *Self, _: void, _: void, _: []const void) !void {
        try self.rebuild();
    }
    fn onLayout(_: void, self: *Self) !void {
        if (self.model_value != self.widget.getViewModel()) {
            // The pane explicitly calls setModel when attaching; variant
            // replacement preserves that model and does not rebuild rows.
            return;
        }
        self.syncSelection();
    }
    fn onWorkspaceFolder(_: WorkspaceFoldersChangeEvent, self: *Self) !void {
        try self.rebuild();
    }
    pub fn setMode(self: *Self, mode: common.MultiDiffEditorFileListViewMode) !void {
        if (self.mode == mode) return;
        self.mode = mode;
        try self.rebuild();
    }
    fn workspaceRoot(self: *Self, arena: Allocator, common_path: []const u8) ![]const u8 {
        const workspace = self.workspace orelse return common_path;
        const URI = @import("../../../../base/common/uri.zig").URI;
        for (workspace.getWorkspace().folders.items) |folder| {
            var uri = try URI.file(arena, folder.resource);
            defer uri.deinit();
            if (isParent(uri.path, common_path)) return common_path[0..uri.path.len];
        }
        return common_path;
    }
    pub fn fileDescription(workspace: ?*Workspace, arena: Allocator, path: []const u8) ![]const u8 {
        const dirname = parentPath(path);
        if (workspace) |service| for (service.getWorkspace().folders.items) |folder| {
            var uri = try @import("../../../../base/common/uri.zig").URI.file(arena, folder.resource);
            defer uri.deinit();
            if (isParent(uri.path, dirname)) return std.mem.trimStart(u8, dirname[uri.path.len..], "/");
        };
        return dirname;
    }
    fn rebuild(self: *Self) !void {
        var next = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next.deinit();
        const a = next.allocator();
        var collapsed: std.StringHashMap(bool) = .init(a);
        for (self.folders) |folder| try collapsed.put(folder.path, self.tree.isCollapsed(&folder.element));
        const items = if (self.model_value) |vm| vm.items() else &.{};
        const preamble_len: usize = @intFromBool(items.len != 0 and items[0].documentDiffItem.is_preamble);
        const sorted = try common.sortMultiDiffEditorFileListItems(*model.DocumentDiffItemViewModel, a, items, preamble_len, getItemUri, self.mode);
        const files = try a.alloc(*FileRow, sorted.len);
        const paths = try a.alloc([]const u8, sorted.len);
        for (sorted, files, paths) |item, *file, *path| {
            path.* = try a.dupe(u8, try std_uri.path(getItemUri(item), a));
            file.* = try a.create(FileRow);
            file.*.* = .{ .item = item, .path = path.*, .name = basename(path.*), .description = try fileDescription(self.workspace, a, path.*), .status = try getFileStatus(item, a), .element = .{ .file = file.* } };
        }
        var folders: std.ArrayList(*FolderRow) = .empty;
        var elements: std.ArrayList(Tree.Element) = .empty;
        if (self.mode == .list or files.len == preamble_len) {
            for (files) |file| try elements.append(a, .{ .element = &file.element, .incompressible = true });
        } else {
            for (files[0..preamble_len]) |file| try elements.append(a, .{ .element = &file.element, .incompressible = true });
            const root = try self.workspaceRoot(a, getCommonFolderPath(paths[preamble_len..]));
            var path_tree = try PathTree.init(a, {}, root);
            defer path_tree.deinit();
            for (files[preamble_len..]) |file| {
                if (path_tree.getNode(file.path)) |node| {
                    if (node.element) |*bucket| {
                        try bucket.append(a, file);
                        continue;
                    }
                }
                var bucket: std.ArrayList(*FileRow) = .empty;
                try bucket.append(a, file);
                _ = try path_tree.add(file.path, bucket);
            }
            try appendTreeElements(a, path_tree.root, &elements, &folders, &collapsed);
        }
        self.tree.setChildren(null, elements.items) catch |err| {
            self.tree.setChildren(null, &.{}) catch {};
            return err;
        };
        var previous = self.arena;
        self.arena = next;
        self.files = files;
        self.folders = folders.items;
        self.last_clicked_item = null;
        previous.deinit();
        self.syncSelection();
    }
    fn appendTreeElements(a: Allocator, node: *PathTree.NodeType, out: *std.ArrayList(Tree.Element), folders: *std.ArrayList(*FolderRow), collapsed: *const std.StringHashMap(bool)) !void {
        for (node.childNodes()) |child| {
            if (child.element) |bucket| for (bucket.items) |file| try out.append(a, .{ .element = &file.element, .incompressible = true });
            if (child.childrenCount() == 0) continue;
            const folder = try a.create(FolderRow);
            folder.* = .{ .path = try a.dupe(u8, child.path), .name = try a.dupe(u8, child.name), .element = .{ .folder = folder } };
            try folders.append(a, folder);
            var children: std.ArrayList(Tree.Element) = .empty;
            try appendTreeElements(a, child, &children, folders, collapsed);
            try out.append(a, .{ .element = &folder.element, .children = children.items, .collapsible = true, .collapsed = collapsed.get(folder.path) orelse false });
        }
    }
    pub fn currentSelection(self: *Self) ?*model.DocumentDiffItemViewModel {
        const selected = self.tree.selectionElement() orelse return null;
        return switch (selected.*) {
            .file => |file| file.item,
            .folder => null,
        };
    }
    fn syncSelection(self: *Self) void {
        const item = self.widget.impl.currentVisibleItem() orelse {
            self.tree.setSelectionElement(null);
            return;
        };
        if (self.currentSelection() == item) return;
        for (self.files) |file| if (file.item == item) {
            // Expand ancestors of a newly revealed resource, like the
            // tree's reveal operation, while preserving other folders.
            const element: Element = &file.element;
            var node = self.tree.model.getNode(element) catch null;
            while (node) |current| : (node = current.parent) {
                if (current.parent) |ancestor| if (Tree.elementOfNode(ancestor)) |parent| {
                    _ = self.tree.setCollapsed(parent, false, false) catch {};
                };
            }
            self.tree.setSelectionElement(element);
            return;
        };
        self.tree.setSelectionElement(null);
    }
    pub fn focus(self: *Self, value: bool) void {
        if (value and self.tree.selectionElement() == null and self.tree.count() != 0) self.tree.setSelectionNode(self.tree.renderedNode(0));
        self.tree.setFocus(value);
        self.list_focus.setFocused(value);
    }
    pub fn isFocused(self: *const Self) bool {
        return self.list_focus.focused;
    }
    /// Mounts visible file/folder rows through the tree's shared RowHost.
    /// Repaints and relayout update the retained row templates in place; the
    /// tree keeps selection, focus, hover, hit testing and scrolling.
    pub fn render(self: *Self, rect: ui.Rect) !void {
        const background = self.color(css.background, .{ .r = 30, .g = 30, .b = 30 });
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        try self.dom_body.mount(self.widget.impl.host.parent);
        const root = try self.dom_body.layout(x, y, width, height, background);
        const scrollbar = @import("../../../browser/themeColors.zig").scrollbarStyle(self.theme);
        self.tree.view.widget.view.setScrollbarStyle(scrollbar.track, scrollbar.thumb, scrollbar.hover, scrollbar.active);
        try self.tree.renderDom(root.ownerDocument(), root, rect, background);
    }

    fn fileListDomRenderer(self: *Self) ui.RowRenderer {
        return .{
            .context = self,
            .render_template = fileListDomTemplate,
            .render_element = fileListDomElement,
            .dispose_template = disposeFileListDomTemplate,
        };
    }

    fn disposeFileListDomTemplate(context: *anyopaque, template_ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        const template: *FileListDomTemplate = @ptrCast(@alignCast(template_ptr));
        const doc = template.surface.ownerDocument();
        template.runs.deinit(doc.allocator);
        doc.allocator.destroy(template);
        self.dom_templates_disposed += 1;
    }

    fn fileListDomTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        const self: *Self = @ptrCast(@alignCast(context));
        const doc = container.ownerDocument();
        const template = try doc.allocator.create(FileListDomTemplate);
        errdefer doc.allocator.destroy(template);
        var runs: std.ArrayList(*ui.Node) = .empty;
        errdefer runs.deinit(doc.allocator);
        const surface = try container.appendChild(try doc.createElement(.div));
        try surface.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .display = .flex,
            .align_items = .center,
            .overflow = .hidden,
        });
        const twistie = try createDomSpanRun(doc, surface);
        const icon = try createDomSpanRun(doc, surface);
        const line = try doc.createElement(.div);
        _ = try surface.appendChild(line);
        try hideDomSpan(line);
        const status = try createDomSpanRun(doc, surface);
        try hideDomSpan(twistie);
        try hideDomSpan(icon);
        try hideDomSpan(status);
        template.* = .{
            .surface = surface,
            .twistie = twistie,
            .icon = icon,
            .line = line,
            .status = status,
            .runs = runs,
        };
        self.dom_templates_created += 1;
        return @ptrCast(template);
    }

    fn fileListDomElement(
        context: *anyopaque,
        element_ptr: *const anyopaque,
        _: usize,
        template_ptr: *anyopaque,
        details: ui.RowDetails,
    ) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(context));
        const template: *FileListDomTemplate = @ptrCast(@alignCast(template_ptr));
        const node: *const Tree.Node = @ptrCast(@alignCast(element_ptr));
        try hideFileListDomTemplate(template);
        const actual = node.element orelse return;
        if (actual.elements.len == 0) return;
        const element = actual.elements[actual.elements.len - 1];
        const list_view = &self.tree.view.widget.view;
        const width = if (list_view.dom_host) |*host| host.contentWidth() else 0;
        if (width == 0) return;
        var bg = self.color(css.background, .{ .r = 30, .g = 30, .b = 30 });
        var fg = self.color("editor.foreground", .{ .r = 204, .g = 204, .b = 204 });
        const focused = details.focused;
        if (details.selected) {
            bg = self.color(if (focused) "list.activeSelectionBackground" else "list.inactiveSelectionBackground", if (focused) .{ .r = 4, .g = 57, .b = 94 } else .{ .r = 55, .g = 55, .b = 61 });
            if (focused) fg = self.color("list.activeSelectionForeground", .{ .r = 255, .g = 255, .b = 255 });
        } else if (details.hovered) {
            bg = self.color("list.hoverBackground", .{ .r = 42, .g = 45, .b = 46 });
            fg = self.color("list.hoverForeground", .{ .r = 255, .g = 255, .b = 255 });
        }
        if (details.find_match) {
            bg = self.color(if (details.find_current) "editor.findMatchBackground" else "editor.findMatchHighlightBackground", .{ .r = 63, .g = 56, .b = 24 });
        }
        const pad_left = css.padding + (node.depth -| 1) * self.tree.view.options.indent;
        try template.surface.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .height = .{ .percent = 100 },
            .display = .flex,
            .align_items = .center,
            .padding = .{ .left = @floatFromInt(pad_left), .right = @floatFromInt(css.padding) },
            .overflow = .hidden,
            .background = bg,
        });

        try setFlexSpan(template.twistie, 2, 0, if (node.collapsible) @import("../../../browser/themeColors.zig").treeTwistie(self.theme, !node.collapsed) else " ", .{ .color = fg });
        switch (element.*) {
            .file => |file| {
                if (self.file_icons.forFile(file.name, null)) |icon| {
                    try setFlexGlyph(template.icon, icon.glyph, 2, 0, icon.color, false);
                }
                var run_count: usize = 0;
                try showDomLine(template.line, fg);
                var scratch = std.heap.ArenaAllocator.init(self.allocator);
                defer scratch.deinit();
                const name = try ensureDomLineRun(template, run_count);
                run_count += 1;
                try setDomLineRunText(scratch.allocator(), name, file.name, .{
                    .color = fg,
                    .strikethrough = file.status == .deleted,
                });
                if (self.mode == .list and file.description.len != 0) {
                    const space = try ensureDomLineRun(template, run_count);
                    run_count += 1;
                    try setDomLineRunText(scratch.allocator(), space, " ", .{ .color = fg });
                    const description = try ensureDomLineRun(template, run_count);
                    run_count += 1;
                    try setDomLineRunText(scratch.allocator(), description, file.description, .{
                        .color = self.color("descriptionForeground", .{ .r = 145, .g = 145, .b = 145 }),
                    });
                }
                try clearDomLineRuns(template, run_count);
                const status_color = switch (file.status) {
                    .added => self.color(css.added_foreground, .{ .r = 129, .g = 184, .b = 139 }),
                    .deleted => self.color(css.deleted_foreground, .{ .r = 241, .g = 76, .b = 76 }),
                    .modified, .renamed => self.color(css.modified_foreground, .{ .r = 226, .g = 192, .b = 141 }),
                };
                if (!file.item.documentDiffItem.is_preamble) try setFlexGlyph(template.status, file.status.letter(), 1, css.status_gap, status_color, true);
            },
            .folder => |folder| {
                if (self.file_icons.forFolder(folder.name, !node.collapsed)) |icon| {
                    try setFlexGlyph(template.icon, icon.glyph, 2, 0, icon.color, false);
                }
                // The path is one inline line: separator and segment runs flow
                // together and the shared ellipsis trims the tail.
                try showDomLine(template.line, fg);
                var scratch = std.heap.ArenaAllocator.init(self.allocator);
                defer scratch.deinit();
                var run_count: usize = 0;
                for (actual.elements, 0..) |part, part_index| {
                    if (part_index != 0) {
                        const separator = try ensureDomLineRun(template, run_count);
                        run_count += 1;
                        try setDomLineRunText(scratch.allocator(), separator, "/", .{ .color = fg });
                    }
                    if (part.* == .folder) {
                        const name = try ensureDomLineRun(template, run_count);
                        run_count += 1;
                        try setDomLineRunText(scratch.allocator(), name, part.folder.name, .{ .color = fg });
                    }
                }
                try clearDomLineRuns(template, run_count);
            },
        }
    }

    pub fn handleKey(self: *Self, input: *const ui.KeyEvent) bool {
        return self.tree.handleKey(input);
    }
    pub fn handleMouse(self: *Self, input: *const ui.MouseEvent) bool {
        const handled = self.tree.handleMouse(input);
        if (handled and input.kind == .down and input.button == .left) {
            if (self.tree.selectionElement()) |element| switch (element.*) {
                .file => |file| {
                    const now = @import("../../../../base/common/timeCompat.zig").milliTimestamp(self.widget.impl.queue.io);
                    const double_click = self.last_clicked_item == file.item and now - self.last_click_time <= 300;
                    self.last_clicked_item = if (double_click) null else file.item;
                    self.last_click_time = now;
                    self.open(file.item, !double_click) catch |err| {
                        self.last_error = err;
                    };
                },
                .folder => {
                    _ = self.tree.setCollapsed(element, !self.tree.isCollapsed(element), false) catch {};
                },
            };
        }
        return handled;
    }
    fn runListCommand(context: *anyopaque, operation: list_service.Navigation) !void {
        const self: *Self = @ptrCast(@alignCast(context));
        defer self.list_focus.notifySelectionChanged();
        if (operation == .select_preserve_focus) {
            if (self.tree.selectionElement()) |element| switch (element.*) {
                .file => |file| self.open(file.item, true) catch |err| {
                    self.last_error = err;
                },
                .folder => {
                    _ = self.tree.setCollapsed(element, !self.tree.isCollapsed(element), false) catch {};
                },
            };
            return;
        }
        _ = self.handleKey(&.{ .key = operation.key() });
    }
    fn onActivate(context: ?*anyopaque, element: Element) void {
        const self: *Self = @ptrCast(@alignCast(context orelse return));
        switch (element.*) {
            .file => |file| self.open(file.item, false) catch |err| {
                self.last_error = err;
            },
            .folder => {
                _ = self.tree.setCollapsed(element, !self.tree.isCollapsed(element), false) catch {};
            },
        }
    }
    pub fn open(self: *Self, item: *model.DocumentDiffItemViewModel, preserve_focus: bool) !void {
        const vm = self.model_value orelse return;
        if (std.mem.indexOfScalar(*model.DocumentDiffItemViewModel, vm.items(), item) == null) return;
        if (!preserve_focus and item.collapsed()) try item.setCollapsed(false);
        const doc = item.documentDiffItem;
        try self.widget.reveal(.{ .original = if (doc.original) |side| side.uri else null, .modified = if (doc.modified) |side| side.uri else null }, null);
        if (!preserve_focus) self.host.focus_diff(self.host.context);
    }
    pub fn widgetAriaLabel(allocator: Allocator, screen_reader_optimized: bool, verbosity: bool, help_keybinding: ?[]const u8) ![]u8 {
        if (!screen_reader_optimized or !verbosity) return allocator.dupe(u8, "Changed Files");
        if (help_keybinding) |binding| return std.fmt.allocPrint(allocator, "Changed Files, use {s} for accessibility help", .{binding});
        return allocator.dupe(u8, "Changed Files, run the Open Accessibility Help command for more information");
    }
    pub fn getAriaLabel(self: *Self, allocator: Allocator, element: Element) ![]u8 {
        _ = self;
        return switch (element.*) {
            .folder => |folder| allocator.dupe(u8, std.mem.trimStart(u8, folder.path, "/")),
            .file => |file| if (file.item.documentDiffItem.is_preamble) allocator.dupe(u8, file.name) else std.fmt.allocPrint(allocator, "{s}, {s}, {s}", .{ file.name, file.status.label(), file.description }),
        };
    }
    fn color(self: *Self, name: []const u8, fallback: ui.Color) ui.Color {
        return if (self.theme) |palette| palette.color(name, .{ fallback.r, fallback.g, fallback.b }) else fallback;
    }
};

const TextOptions = struct {
    color: ui.Color,
    bold: bool = false,
    strikethrough: bool = false,
};

fn hideFileListDomTemplate(template: *FileListDomTemplate) !void {
    try hideDomSpan(template.twistie);
    try hideDomSpan(template.icon);
    try hideDomSpan(template.status);
    try template.line.setStyle(.{ .display = .none });
}

fn hideDomSpan(span: *ui.Node) !void {
    try span.setStyle(.{ .display = .none });
}

fn createDomSpanRun(doc: *ui.Document, parent: *ui.Node) !*ui.Node {
    const span = try doc.createElement(.span);
    _ = try span.appendChild(try doc.createText(""));
    _ = try parent.appendChild(span);
    return span;
}

fn setFlexSpan(span: *ui.Node, width: usize, pad_left: usize, text: []const u8, options: TextOptions) !void {
    try span.setStyle(.{
        .width = .{ .cells = @floatFromInt(width) },
        .flex_shrink = 0,
        .padding = if (pad_left > 0) .{ .left = @floatFromInt(pad_left) } else null,
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
    });
    const value = span.firstChild().?;
    try value.setTextContent(text);
    try value.setStyle(.{
        .color = options.color,
        .bold = options.bold,
        .strikethrough = options.strikethrough,
    });
}

fn setFlexGlyph(span: *ui.Node, glyph: u21, width: usize, pad_left: usize, color: ui.Color, bold: bool) !void {
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(glyph, &buffer) catch return hideDomSpan(span);
    try setFlexSpan(span, width, pad_left, buffer[0..len], .{ .color = color, .bold = bold });
}

/// One inline text line inside a row: the browser's label container, clipped
/// with the shared text ellipsis in the flex row's remaining space.
fn showDomLine(line: *ui.Node, color: ui.Color) !void {
    try line.setStyle(.{
        .flex_grow = 1,
        .min_width = .{ .cells = 0 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .color = color,
    });
}

fn ensureDomLineRun(template: *FileListDomTemplate, index: usize) !*ui.Node {
    const doc = template.surface.ownerDocument();
    while (template.runs.items.len <= index) {
        const run = try doc.createText("");
        _ = try template.line.appendChild(run);
        try template.runs.append(doc.allocator, run);
    }
    return template.runs.items[index];
}

fn clearDomLineRuns(template: *const FileListDomTemplate, from: usize) !void {
    for (template.runs.items[@min(from, template.runs.items.len)..]) |run| try run.setTextContent("");
}

/// Updates one inline run; control characters become spaces so a name cannot
/// break the single-line block.
fn setDomLineRunText(allocator: Allocator, run: *ui.Node, text: []const u8, paint: ui.Style) !void {
    if (text.len == 0) {
        try run.setTextContent("");
        return;
    }
    var has_control = false;
    for (text) |byte| {
        if (byte == '\n' or byte == '\r' or byte == '\t') {
            has_control = true;
            break;
        }
    }
    var owned: []u8 = &.{};
    defer if (owned.len > 0) allocator.free(owned);
    const value = if (has_control) blk: {
        owned = try allocator.dupe(u8, text);
        for (owned) |*byte| {
            if (byte.* == '\n' or byte.* == '\r' or byte.* == '\t') byte.* = ' ';
        }
        break :blk owned;
    } else text;
    try run.setTextContent(value);
    try run.setStyle(paint);
}
