// Port of the portable file-picker decisions of
// `src/vs/workbench/browser/parts/editor/breadcrumbsPicker.ts`.
//
// Upstream `BreadcrumbsFilePicker` and `BreadcrumbsOutlinePicker` are trees in
// an anchored context view. This file ports both tree pipelines: the file
// picker uses `AsyncDataTree` with an `IAsyncDataSource` over directory
// children, and the outline picker uses `AsyncDataTree` over the outline tree
// snapshot. Expansion, selection, navigation and activation come from the
// ported tree, not a parallel row list.
//
// Terminal adaptations: `IFileService.resolve` becomes direct `Io.Dir`
// iteration with synchronous children; the browser context view is replaced by
// an anchored `ui` DOM overlay (a rounded cell-border frame when the terminal
// supports it, glyph corners otherwise) because the terminal has no CSS context
// view or CSS pointer. Rows are one-cell text spans; labels keep their full
// text in the DOM and use the UI text ellipsis, like the browser icon labels.
// The tree still owns scrolling, selection, expansion and input. The visible
// picker tree registers with `IListService` through the shared `Picker` shell,
// so the VSCodeVim `list.*` keybindings reach it like upstream's workbench data
// trees. The tree behavior and data flow stay upstream-shaped.

const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const model_mod = @import("breadcrumbsModel.zig");
const FileElement = model_mod.FileElement;

pub const Entry = struct {
    path: []u8,
    name: []u8,
    is_dir: bool,

    pub fn deinit(self: *Entry, allocator: Allocator) void {
        allocator.free(self.path);
        allocator.free(self.name);
    }
};

/// The directory whose immediate children the picker shows for `file`.
/// Upstream shows the workspace for a root folder and the parent directory for
/// every other element. The TUI has no workspace tree in the picker, so a root
/// folder lists its own children.
pub fn inputDirectory(file: *const FileElement) []const u8 {
    if (file.kind == .ROOT_FOLDER) return file.path;
    return dirnamePath(file.path);
}

/// Lists the immediate children of `directory`, directories first and then
/// case-insensitive by name. The caller frees the returned entries.
pub fn list(allocator: Allocator, io: Io, directory: []const u8) ![]Entry {
    var dir = try Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
    defer dir.close(io);

    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |*entry| entry.deinit(allocator);
        entries.deinit(allocator);
    }

    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (entry.kind != .file and entry.kind != .directory) continue;
        const path = try std.fs.path.join(allocator, &.{ directory, entry.name });
        errdefer allocator.free(path);
        const name = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(name);
        try entries.append(allocator, .{
            .path = path,
            .name = name,
            .is_dir = entry.kind == .directory,
        });
    }

    support_sort.stable(Entry, entries.items, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            if (a.is_dir != b.is_dir) return a.is_dir;
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.lessThan);

    return try entries.toOwnedSlice(allocator);
}

/// Parent directory of a picker directory, or the same path at a filesystem
/// root. Used for the picker's leading `..` entry.
pub fn parentDirectory(directory: []const u8) []const u8 {
    return dirnamePath(directory);
}

pub fn freeEntries(allocator: Allocator, entries: []Entry) void {
    for (entries) |*entry| entry.deinit(allocator);
    allocator.free(entries);
}

fn isSeparator(ch: u8) bool {
    return ch == '/' or ch == '\\';
}

fn dirnamePath(path: []const u8) []const u8 {
    var end = path.len;
    if (end == 0) return path;
    while (end > 0 and isSeparator(path[end - 1])) end -= 1;
    var index = end;
    while (index > 0) : (index -= 1) {
        if (isSeparator(path[index - 1])) {
            const parent = index - 1;
            if (parent == 0) return path[0..1];
            if (parent == 2 and path[1] == ':') return path[0..3];
            return path[0..parent];
        }
    }
    return path;
}

test "breadcrumb picker: parent directory stops at the root" {
    try std.testing.expectEqualStrings("/a/b", parentDirectory("/a/b/c"));
    try std.testing.expectEqualStrings("/", parentDirectory("/a"));
    try std.testing.expectEqualStrings("/", parentDirectory("/"));
}

// ---------------------------------------------------------------------------
// Terminal breadcrumb picker
//
// Upstream `BreadcrumbsPicker` is a tree anchored under the clicked breadcrumb
// in a context view. The terminal equivalent is an overlay popup anchored under
// the item: a bordered list of the directory's children (or an outline
// element's siblings), navigated with the list widget. The popup is built as a
// `ui` DOM subtree (`renderDom`) in the window overlay document, like the
// context menu and dialog. It replaces the quick-pick fallback used by earlier
// terminal ports; selecting a file, folder or symbol is still reported through
// the workbench callback.
// ---------------------------------------------------------------------------

const ui = @import("ui");
const dom_list = @import("../../../../base/browser/ui/list/listView.zig");
const list_mod = @import("../../../../base/browser/ui/list/list.zig");
const list_view_mod = @import("../../../../base/browser/ui/list/listView.zig");
const theme_colors_mod = @import("../../themeColors.zig");
const file_icon_mod = @import("../../../services/themes/browser/fileIconThemeData.zig");

// ---------------------------------------------------------------------------
// Terminal breadcrumb pickers
//
// Port of `BreadcrumbsFilePicker` and `BreadcrumbsOutlinePicker` from
// `breadcrumbsPicker.ts`. Both upstream classes use a workbench data tree in an
// anchored context view. The terminal replaces the CSS context view with an
// anchored `ui` DOM overlay, but keeps the tree pipeline: `AsyncDataTree` for
// the file picker (lazy directory children) and `AsyncDataTree` over the
// outline tree snapshot for symbols. Expansion, selection, keyboard navigation
// and activation are the ported tree's behavior, not a parallel flat-list
// model; the DOM builder only reads the visible row projection.
// ---------------------------------------------------------------------------

const async_tree_mod = @import("../../../../base/browser/ui/tree/asyncDataTree.zig");
const abstract_tree = @import("../../../../base/browser/ui/tree/abstractTree.zig");
const outline_mod = @import("../../../services/outline/browser/outline.zig");
const SymbolKinds = @import("../../../../editor/common/languages.zig").SymbolKinds;
const SymbolIconColors = @import("../../../../editor/common/languages.zig").SymbolIconColors;
const markerSeverity = @import("../../../../platform/markers/common/markers.zig").MarkerSeverity;
const list_service = @import("../../../../platform/list/browser/listService.zig");

pub const FileNode = struct {
    path: []const u8,
    name: []const u8,
    is_dir: bool,
};

fn breadcrumbFileFindLabel(_: *anyopaque, element: *const anyopaque) []const u8 {
    const node: *const FileNode = @ptrCast(@alignCast(element));
    return node.name;
}

fn breadcrumbOutlineFindLabel(_: *anyopaque, element: *const anyopaque) []const u8 {
    const node: *const outline_mod.TreeElement = @ptrCast(@alignCast(element));
    return node.label;
}

pub const FileInput = union(enum) {
    workspace: void,
    directory: []const u8,
};

pub const FolderRef = struct {
    path: []const u8,
    name: []const u8,
};

/// Port of upstream's `event.node` plus `event.payload.posx` for positioning
/// the picker relative to the breadcrumb item within the viewport.
pub const Anchor = struct {
    start: usize,
    end: usize,
    cursor: ?usize = null,
};

pub const FileHost = struct {
    context: *anyopaque,
    io: Io,
    /// Strings/nodes created by the data source live in this arena, which the
    /// workbench resets when a new picker opens.
    arena: Allocator,
    open_file: *const fn (context: *anyopaque, path: []const u8) anyerror!void,
    file_icons: *const file_icon_mod.FileIconThemeData = &.{},
    did_hide: ?*const fn (*anyopaque) void = null,
};

pub const OutlineHost = struct {
    context: *anyopaque,
    arena: Allocator,
    reveal: *const fn (context: *anyopaque, outline: *outline_mod.IOutline, element: *anyopaque) anyerror!void,
    did_hide: ?*const fn (*anyopaque) void = null,
};

const FileTree = async_tree_mod.AsyncDataTree(FileInput, *const FileNode);
const OutlineTree = async_tree_mod.AsyncDataTree(*outline_mod.IOutline, *const outline_mod.TreeElement);

/// Retained overlay layer shared by both picker views. The layer is a
/// full-viewport transparent node under the overlay document's root; the
/// picker's frame is rebuilt inside it only when its state changes, matching
/// the context-menu/dialog `renderDom` pattern. Closing hides the layer so
/// reopening reuses the document node.
const DomLayer = struct {
    document: ?*ui.Document = null,
    node: ?*ui.Node = null,
    visible: bool = false,
    dirty: bool = true,
    cols: usize = 0,
    rows: usize = 0,
    cell_borders: bool = false,
    scroll_view: ?*ui.ScrollView = null,
    scroll_root: ?*ui.Node = null,

    const Prepared = struct { node: *ui.Node, rebuild: bool };

    fn deinit(self: *DomLayer, allocator: std.mem.Allocator) void {
        if (self.node) |node| {
            node.remove();
            node.release();
        }
        if (self.scroll_root) |root| root.release();
        if (self.scroll_view) |view| allocator.destroy(view);
        self.scroll_root = null;
        self.scroll_view = null;
        self.node = null;
        self.document = null;
        self.visible = false;
        self.dirty = true;
    }

    fn releaseFocus(self: *DomLayer) void {
        const node = self.node orelse return;
        const focused = node.ownerDocument().focusedElement() orelse return;
        if (node.contains(focused)) focused.blur();
    }

    fn hide(self: *DomLayer, document: *ui.Document) void {
        const node = self.node orelse return;
        if (!self.visible or self.document != document) return;
        node.setStyle(.{ .display = .none }) catch {};
        self.visible = false;
    }

    /// Returns the layer node and whether the caller must rebuild its content.
    fn prepare(
        self: *DomLayer,
        allocator: std.mem.Allocator,
        parent: *ui.Node,
        cols: usize,
        rows: usize,
        cell_borders: bool,
    ) !Prepared {
        const document = parent.ownerDocument();
        if (self.document != document) {
            if (self.node) |node| {
                node.remove();
                node.release();
            }
            if (self.scroll_root) |root| root.release();
            if (self.scroll_view) |view| allocator.destroy(view);
            self.scroll_root = null;
            self.scroll_view = null;
            self.node = null;
            self.document = document;
            self.visible = false;
            self.dirty = true;
            self.scroll_view = null;
        }
        if (self.node == null) {
            const node = try document.createElement(.div);
            try node.setStyle(layerStyle());
            _ = try parent.appendChild(node);
            self.node = node.retain();
            self.dirty = true;
        }
        const node = self.node.?;
        const rebuild = self.dirty or
            self.cols != cols or
            self.rows != rows or
            self.cell_borders != cell_borders;
        if (rebuild) {
            node.clearChildren();
            self.dirty = false;
            self.cols = cols;
            self.rows = rows;
            self.cell_borders = cell_borders;
        }
        return .{ .node = node, .rebuild = rebuild };
    }

    fn show(self: *DomLayer, node: *ui.Node) void {
        if (self.visible) return;
        node.setStyle(layerStyle()) catch {};
        self.visible = true;
    }
};

fn layerStyle() ui.Style {
    return .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    };
}

const RowState = struct {
    selected: bool = false,
    hovered: bool = false,
    render_indent_guides: bool = false,
    find_match: bool = false,
    find_current: bool = false,
};

const RowColors = struct {
    fg: ui.Color,
    bg: ui.Color,
};

const TextPaint = struct {
    color: ui.Color,
    dim: bool = false,
};

pub const FilePicker = struct {
    allocator: Allocator,
    host: FileHost,
    tree: *FileTree,
    folders: []const FolderRef = &.{},
    anchor: Anchor = .{ .start = 0, .end = 0 },
    anchor_y: usize = 0,
    rect: ui.Rect = .{},
    visible: bool = false,
    theme: ?*const theme_colors_mod.ThemeColors = null,
    /// Retained overlay subtree. Painting only; input and tree state stay in
    /// the picker and the ported tree.
    dom: DomLayer = .{},

    pub fn init(allocator: Allocator, host: FileHost) !*FilePicker {
        const self = try allocator.create(FilePicker);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .host = host,
            .tree = undefined,
        };
        self.tree = try FileTree.init(allocator, "BreadcrumbsFilePicker", .{
            .context = @ptrCast(self),
            .has_children = fileHasChildren,
            .get_children = fileGetChildren,
        }, .{
            .compression_enabled = false,
            .indent = 2,
        });
        self.tree.setActivateHandler(self, fileActivate);
        self.tree.tree.view.setFindLabelProvider(self, breadcrumbFileFindLabel);
        return self;
    }

    pub fn deinit(self: *FilePicker) void {
        self.dom.deinit(self.allocator);
        self.tree.deinit();
        self.allocator.destroy(self);
    }

    pub fn setThemeColors(self: *FilePicker, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme = palette;
        self.dom.dirty = true;
    }

    pub fn isVisible(self: *const FilePicker) bool {
        return self.visible;
    }

    /// The overlay layer node, for a host that wants to push it on its popup
    /// stack. The layer exists after the first `renderDom` call.
    pub fn rootNode(self: *const FilePicker) ?*ui.Node {
        return self.dom.node;
    }

    pub fn showWorkspace(self: *FilePicker, folders: []const FolderRef, focus_path: ?[]const u8) !void {
        self.folders = folders;
        _ = try self.tree.setInput(.{ .workspace = {} });
        self.finishShow(focus_path);
    }

    pub fn showDirectory(self: *FilePicker, directory: []const u8, focus_path: ?[]const u8) !void {
        self.folders = &.{};
        _ = try self.tree.setInput(.{ .directory = directory });
        self.finishShow(focus_path);
    }

    fn finishShow(self: *FilePicker, focus_path: ?[]const u8) void {
        self.tree.setFocus(true);
        if (focus_path) |path| self.selectPath(path);
        self.visible = true;
        self.dom.dirty = true;
    }

    pub fn close(self: *FilePicker) void {
        if (!self.visible) return;
        self.visible = false;
        self.dom.dirty = true;
        self.dom.releaseFocus();
        self.tree.setFocus(false);
        self.tree.clearHover();
        if (self.host.did_hide) |hide| hide(self.host.context);
    }

    pub fn count(self: *const FilePicker) usize {
        return self.tree.count();
    }

    pub fn selectedPath(self: *const FilePicker) ?[]const u8 {
        const element = self.tree.selectionElement() orelse return null;
        return element.path;
    }

    /// `list.toggleExpand` on the picker tree. A file is not activated: the
    /// Vim binding only selects trees, and the Explorer's `runListCommand`
    /// applies the same rule so `o` never opens an editor.
    fn toggleExpanded(self: *FilePicker) bool {
        const node = self.tree.selectionNode() orelse return false;
        const element = node.element orelse return false;
        if (!element.is_dir) return true;
        _ = self.tree.toggleCollapsed(element, false);
        self.dom.dirty = true;
        return true;
    }

    fn selectPath(self: *FilePicker, path: []const u8) void {
        for (0..self.tree.count()) |index| {
            const element = self.tree.renderedItem(index) orelse continue;
            if (samePath(self.allocator, element.path, path)) {
                self.tree.setSelectionElement(element);
                return;
            }
        }
    }

    /// Builds the picker as overlay DOM nodes. The host calls this each frame
    /// while the picker may be open; only a state change rebuilds the subtree,
    /// like `ContextMenu.renderDom`. `cell_borders` selects the native rounded
    /// cell-border frame instead of glyph corners.
    pub fn renderDom(self: *FilePicker, parent: *ui.Node, cell_borders: bool) !void {
        const doc = parent.ownerDocument();
        if (!self.visible) {
            self.dom.hide(doc);
            return;
        }
        self.rect = overlayLayout(self.anchor, self.anchor_y, doc.cols, doc.rows, self.tree.count());
        const width = self.rect.w.snap();
        const height = self.rect.h.snap();
        if (width < 3 or height < 3) {
            self.dom.hide(doc);
            return;
        }
        const prepared = try self.dom.prepare(self.allocator, parent, doc.cols, doc.rows, cell_borders);
        if (prepared.rebuild) try self.buildDom(doc, prepared.node, width, height, cell_borders);
        self.dom.show(prepared.node);
    }

    fn buildDom(
        self: *FilePicker,
        doc: *ui.Document,
        layer: *ui.Node,
        width: usize,
        height: usize,
        cell_borders: bool,
    ) !void {
        const x = self.rect.x.snap();
        const y = self.rect.y.snap();
        const colors = frameColors(self.theme);
        const frame = try doc.createElement(.div);
        const frame_style = frameStyle(x, y, width, height, colors.background);
        try frame.setStyle(frame_style);
        try frame.setDecoration(.{ .rounded_frame = .{ .color = colors.border, .background = colors.background } });
        _ = try layer.appendChild(frame);
        _ = cell_borders;

        const body_width = width -| 2;
        const inner_width = ui.ScrollView.contentWidth(body_width, height -| 2, self.tree.count());
        const inner_height = height -| 2;
        if (inner_width == 0 or inner_height == 0) return;
        self.tree.tree.view.prepareRender(ui.Rect.fromFloats(@floatFromInt(x + 1), @floatFromInt(y + 1), @floatFromInt(inner_width), @floatFromInt(inner_height)));
        const view = &self.tree.tree.view.widget.view;
        const scroll_top = view.scroll_top;
        const total = self.tree.count();
        const scrollbar = theme_colors_mod.scrollbarStyle(self.theme);
        const options: ui.ScrollViewOptions = .{
            .left = 1,
            .top = 1,
            .width = body_width,
            .height = inner_height,
            .content_height = total,
            .initial_scroll = ui.cell.snap(scroll_top),
            .handle_mouse_wheel = true,
            .handle_scrollbar = true,
            .wheel_scroll_scale = 3,
            .scroll_by_page = view.scroll_by_page,
            .background = colors.background,
            .track_color = scrollbar.track,
            .thumb_color = scrollbar.thumb,
            .thumb_hover_color = scrollbar.hover,
            .thumb_active_color = scrollbar.active,
            .on_scroll = .{ .context = self, .callback = onScroll },
        };
        if (self.dom.scroll_view) |sv| {
            if (sv.doc == doc and self.dom.scroll_root != null) {
                _ = try frame.appendChild(self.dom.scroll_root.?);
                sv.contentNode().clearChildren();
                try sv.reconfigure(options);
                try self.renderScrollRows(sv.contentNode(), inner_width, inner_height);
                return;
            }
        }
        const scroll_view = try self.allocator.create(ui.ScrollView);
        errdefer self.allocator.destroy(scroll_view);
        try scroll_view.init(doc, frame, options);
        self.dom.scroll_view = scroll_view;
        self.dom.scroll_root = scroll_view.root.retain();
        try self.renderScrollRows(scroll_view.contentNode(), inner_width, inner_height);
    }

    fn renderScrollRows(self: *FilePicker, content: *ui.Node, inner_width: usize, inner_height: usize) !void {
        const doc = content.ownerDocument();
        const view = &self.tree.tree.view.widget.view;
        const scroll_top = view.scroll_top;
        const start: usize = @intCast(@max(0, view.range_map.indexAt(scroll_top)));
        const total = self.tree.count();
        const guides = switch (self.tree.tree.view.options.render_indent_guides) {
            .none => false,
            .always => true,
            .on_hover => view.mouse_inside,
        };
        var index = start;
        while (index < total) : (index += 1) {
            const node = self.tree.renderedNode(index) orelse continue;
            const top = view.range_map.positionAt(@intCast(index)) - scroll_top;
            if (top >= @as(f64, @floatFromInt(inner_height))) break;
            if (top + 1 <= 0) continue;
            const row_top = ui.cell.snap(view.range_map.positionAt(@intCast(index)));
            try self.buildRow(doc, content, node, index, row_top, inner_width, .{
                .selected = view.selected != null and view.selected.? == index,
                .hovered = view.hovered != null and view.hovered.? == index,
                .render_indent_guides = guides,
                .find_match = std.mem.indexOfScalar(usize, view.find_matches, index) != null,
                .find_current = view.find_current != null and view.find_current.? == index,
            });
        }
    }

    fn onScroll(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *FilePicker = @ptrCast(@alignCast(context orelse return));
        self.tree.tree.view.widget.view.setScrollTop(@floatFromInt(top));
        const sv = self.dom.scroll_view orelse return;
        sv.contentNode().clearChildren();
        self.renderScrollRows(sv.contentNode(), sv.viewportWidth(), sv.viewport_height) catch {};
        if (self.dom.node) |node| if (node.ownerDocument().defaultView()) |window| window.requestPresentation();
    }

    fn buildRow(
        self: *FilePicker,
        doc: *ui.Document,
        frame: *ui.Node,
        node: *const FileTree.Node,
        index: usize,
        row_top: usize,
        inner_width: usize,
        state: RowState,
    ) !void {
        const item = node.element orelse return;
        var colors = rowColors(self.theme, state.selected, state.hovered);
        if (state.find_match) {
            colors.bg = themeColor(self.theme, if (state.find_current) "editor.findMatchBackground" else "editor.findMatchHighlightBackground", .{ 63, 56, 24 });
        }
        const row = try doc.createElement(.div);
        try dom_list.setRowIndex(row, index);
        try row.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = @floatFromInt(row_top) },
            .width = .{ .cells = @floatFromInt(inner_width) },
            .height = .{ .cells = 1 },
            .background = colors.bg,
            .overflow = .hidden,
        });
        _ = try frame.appendChild(row);

        // The frame already provides the left inset; start at the tree indent.
        var col: usize = 0;
        const tree_indent = self.tree.tree.view.options.indent;
        const indent_width = (node.depth -| 1) * tree_indent;
        var indent: usize = 0;
        while (indent < indent_width and col < inner_width) : (indent += 1) {
            if (state.render_indent_guides and indent % tree_indent == 0) {
                const guide_color = themeColor(self.theme, "tree.indentGuidesStroke", .{ 80, 80, 80 });
                if (doc.viewport.mode == .gui) {
                    const cell_w: f32 = @max(1.0, @as(f32, @floatCast(doc.viewport.cell_width.toFloat())));
                    const guide = try doc.createElement(.div);
                    try guide.setStyle(.{
                        .position = .absolute,
                        .left = .{ .px = @as(f32, @floatFromInt(col)) * cell_w + cell_w * 0.5 },
                        .top = .{ .px = 0 },
                        .width = .{ .px = 1 },
                        .height = .{ .percent = 100 },
                        .border = .{ .left = 1 },
                        .border_style = .single,
                        .border_color = guide_color,
                        .pointer_events = .none,
                    });
                    _ = try row.appendChild(guide);
                } else {
                    _ = try textSpan(doc, row, col, 0, "│", .{ .color = guide_color });
                }
            }
            col += 1;
        }
        if (col < inner_width) {
            if (node.has_children) {
                _ = try textSpan(doc, row, col, 0, theme_colors_mod.treeTwistie(self.theme, !node.collapsed), .{ .color = colors.fg });
            }
            col += 1;
            if (col < inner_width) col += 1;
        }
        // Match the Explorer row: an expanded folder uses the open-folder glyph,
        // a collapsed folder the closed one. File icons keep their per-file glyph.
        if (col < inner_width) {
            const icons = self.host.file_icons;
            const name = std.fs.path.basename(item.path);
            if (if (item.is_dir) icons.forFolder(name, !node.collapsed) else icons.forFile(name, null)) |icon| {
                var buffer: [4]u8 = undefined;
                const length = std.unicode.utf8Encode(icon.glyph, &buffer) catch 0;
                if (length > 0) _ = try textSpan(doc, row, col, 0, buffer[0..length], .{ .color = icon.color });
                col += 1;
                if (col < inner_width) col += 1;
            }
        }
        const label_width = inner_width -| col;
        if (label_width > 0 and item.name.len > 0) {
            _ = try ellipsisTextSpan(doc, row, col, label_width, item.name, .{ .color = colors.fg });
        }
    }

    pub fn handleKey(self: *FilePicker, event: *const ui.KeyEvent) bool {
        if (!self.visible) return false;
        self.dom.dirty = true;
        if (event.key == .escape) {
            self.close();
            return true;
        }
        return self.tree.handleKey(event);
    }

    pub fn handleMouse(self: *FilePicker, event: *const ui.MouseEvent) bool {
        if (!self.visible) return false;
        if (event.target == null) {
            if (self.dom.scroll_view) |scroll| {
                const bar_x = self.rect.right().snap() -| 2;
                const inner_y = self.rect.y.snap() + 1;
                const inner_h = self.rect.h.snap() -| 2;
                if (event.kind == .wheel) {
                    if (scroll.handleWheel(event)) return true;
                } else if (event.x == bar_x and event.y >= inner_y and event.y < inner_y + inner_h) {
                    scroll.scroll_by_page = self.tree.tree.view.widget.view.scroll_by_page;
                    var copy = event.*;
                    if (scroll.handleScrollbarPointer(@intCast(event.y - inner_y), event.y, &copy)) return true;
                }
            }
        }
        self.dom.dirty = true;
        const widget = &self.tree.tree.view.widget;
        const x = self.rect.x.snap();
        const y = self.rect.y.snap();
        const width = self.rect.w.snap();
        const height = self.rect.h.snap();
        const inside = event.x >= x and event.x < x + width and event.y >= y and event.y < y + height;
        if (!inside) {
            if (event.kind == .down or event.kind == .click) self.close();
            return true;
        }
        const index = widget.eventIndex(event);
        _ = self.tree.handleMouse(event);
        if (event.kind == .down and event.button == .left) {
            if (index) |row| {
                const node = self.tree.renderedNode(row) orelse return true;
                const element = node.element orelse return true;
                const twistie_x = x + 1 + (node.depth -| 1) * self.tree.tree.view.options.indent;
                if (node.has_children and event.x == twistie_x) {
                    _ = self.tree.toggleCollapsed(element, false);
                } else {
                    fileActivate(self, element);
                }
            }
        }
        return true;
    }
};

pub const OutlinePicker = struct {
    allocator: Allocator,
    host: OutlineHost,
    tree: *OutlineTree,
    outline: ?*outline_mod.IOutline = null,
    owned_input: ?*outline_mod.IOutline = null,
    anchor: Anchor = .{ .start = 0, .end = 0 },
    anchor_y: usize = 0,
    rect: ui.Rect = .{},
    visible: bool = false,
    theme: ?*const theme_colors_mod.ThemeColors = null,
    /// Retained overlay subtree. Painting only; input and tree state stay in
    /// the picker and the ported tree.
    dom: DomLayer = .{},

    pub fn init(allocator: Allocator, host: OutlineHost) !*OutlinePicker {
        const self = try allocator.create(OutlinePicker);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .host = host,
            .tree = undefined,
        };
        self.tree = try OutlineTree.init(allocator, "BreadcrumbsOutlinePicker", .{
            .context = @ptrCast(self),
            .has_children = outlineHasChildren,
            .get_children = outlineGetChildren,
        }, .{
            .compression_enabled = false,
            .indent = 2,
        });
        self.tree.setActivateHandler(self, outlineActivate);
        self.tree.tree.view.setFindLabelProvider(self, breadcrumbOutlineFindLabel);
        return self;
    }

    pub fn deinit(self: *OutlinePicker) void {
        self.dom.deinit(self.allocator);
        self.tree.deinit();
        if (self.owned_input) |input| input.dispose();
        self.allocator.destroy(self);
    }

    pub fn setThemeColors(self: *OutlinePicker, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme = palette;
        self.dom.dirty = true;
    }

    pub fn isVisible(self: *const OutlinePicker) bool {
        return self.visible;
    }

    /// The overlay layer node, for a host that wants to push it on its popup
    /// stack. The layer exists after the first `renderDom` call.
    pub fn rootNode(self: *const OutlinePicker) ?*ui.Node {
        return self.dom.node;
    }

    pub fn show(self: *OutlinePicker, live_outline: *outline_mod.IOutline, element: ?*anyopaque) !void {
        self.dom.dirty = true;
        const owned_input = if (live_outline.retain_picker_input) |retain| try retain(live_outline.context) else null;
        const outline = owned_input orelse live_outline;
        const previous = self.owned_input;
        defer if (previous) |input| input.dispose();
        self.owned_input = owned_input;
        self.outline = outline;
        _ = try self.tree.setInput(outline);
        const source = outline.config.tree_data_source orelse {
            self.tree.setFocus(true);
            self.visible = true;
            return;
        };
        const roots = source.get_roots(source.context);
        const target = (if (element) |value| findElementInTree(roots, value) else null) orelse {
            self.tree.setFocus(true);
            self.visible = true;
            return;
        };
        const target_element = findTreeElementById(roots, target.id) orelse {
            self.tree.setFocus(true);
            self.visible = true;
            return;
        };
        const path = try outlinePath(self.allocator, roots, target.id);
        defer self.allocator.free(path);
        for (path[0..path.len -| 1]) |ancestor| {
            _ = self.tree.expand(ancestor, false);
        }
        self.tree.setSelectionElement(target_element);
        self.tree.setFocus(true);
        self.visible = true;
    }

    pub fn close(self: *OutlinePicker) void {
        if (!self.visible) return;
        self.visible = false;
        self.dom.dirty = true;
        self.dom.releaseFocus();
        self.tree.setFocus(false);
        self.tree.clearHover();
        self.outline = null;
        if (self.host.did_hide) |hide| hide(self.host.context);
    }

    pub fn count(self: *const OutlinePicker) usize {
        return self.tree.count();
    }

    pub fn selectedLabel(self: *const OutlinePicker) ?[]const u8 {
        const element = self.tree.selectionElement() orelse return null;
        return element.label;
    }

    /// `list.toggleExpand` on the symbol tree: toggle a collapsible node and
    /// leave a leaf selected without revealing it.
    fn toggleExpanded(self: *OutlinePicker) bool {
        const node = self.tree.selectionNode() orelse return false;
        const element = node.element orelse return false;
        if (!node.has_children) return true;
        _ = self.tree.toggleCollapsed(element, false);
        self.dom.dirty = true;
        return true;
    }

    /// Builds the picker as overlay DOM nodes. See `FilePicker.renderDom`.
    pub fn renderDom(self: *OutlinePicker, parent: *ui.Node, cell_borders: bool) !void {
        const doc = parent.ownerDocument();
        if (!self.visible) {
            self.dom.hide(doc);
            return;
        }
        self.rect = overlayLayout(self.anchor, self.anchor_y, doc.cols, doc.rows, self.tree.count());
        const width = self.rect.w.snap();
        const height = self.rect.h.snap();
        if (width < 3 or height < 3) {
            self.dom.hide(doc);
            return;
        }
        const prepared = try self.dom.prepare(self.allocator, parent, doc.cols, doc.rows, cell_borders);
        if (prepared.rebuild) try self.buildDom(doc, prepared.node, width, height, cell_borders);
        self.dom.show(prepared.node);
    }

    fn buildDom(
        self: *OutlinePicker,
        doc: *ui.Document,
        layer: *ui.Node,
        width: usize,
        height: usize,
        cell_borders: bool,
    ) !void {
        const x = self.rect.x.snap();
        const y = self.rect.y.snap();
        const colors = frameColors(self.theme);
        const frame = try doc.createElement(.div);
        const frame_style = frameStyle(x, y, width, height, colors.background);
        try frame.setStyle(frame_style);
        try frame.setDecoration(.{ .rounded_frame = .{ .color = colors.border, .background = colors.background } });
        _ = try layer.appendChild(frame);
        _ = cell_borders;

        const body_width = width -| 2;
        const inner_width = ui.ScrollView.contentWidth(body_width, height -| 2, self.tree.count());
        const inner_height = height -| 2;
        if (inner_width == 0 or inner_height == 0) return;
        self.tree.tree.view.prepareRender(ui.Rect.fromFloats(@floatFromInt(x + 1), @floatFromInt(y + 1), @floatFromInt(inner_width), @floatFromInt(inner_height)));
        const view = &self.tree.tree.view.widget.view;
        const scroll_top = view.scroll_top;
        const total = self.tree.count();
        const scrollbar = theme_colors_mod.scrollbarStyle(self.theme);
        const options: ui.ScrollViewOptions = .{
            .left = 1,
            .top = 1,
            .width = body_width,
            .height = inner_height,
            .content_height = total,
            .initial_scroll = ui.cell.snap(scroll_top),
            .handle_mouse_wheel = true,
            .handle_scrollbar = true,
            .wheel_scroll_scale = 3,
            .scroll_by_page = view.scroll_by_page,
            .background = colors.background,
            .track_color = scrollbar.track,
            .thumb_color = scrollbar.thumb,
            .thumb_hover_color = scrollbar.hover,
            .thumb_active_color = scrollbar.active,
            .on_scroll = .{ .context = self, .callback = onScroll },
        };
        if (self.dom.scroll_view) |sv| {
            if (sv.doc == doc and self.dom.scroll_root != null) {
                _ = try frame.appendChild(self.dom.scroll_root.?);
                sv.contentNode().clearChildren();
                try sv.reconfigure(options);
                try self.renderScrollRows(sv.contentNode(), inner_width, inner_height);
                return;
            }
        }
        const scroll_view = try self.allocator.create(ui.ScrollView);
        errdefer self.allocator.destroy(scroll_view);
        try scroll_view.init(doc, frame, options);
        self.dom.scroll_view = scroll_view;
        self.dom.scroll_root = scroll_view.root.retain();
        try self.renderScrollRows(scroll_view.contentNode(), inner_width, inner_height);
    }

    fn renderScrollRows(self: *OutlinePicker, content: *ui.Node, inner_width: usize, inner_height: usize) !void {
        const doc = content.ownerDocument();
        const view = &self.tree.tree.view.widget.view;
        const scroll_top = view.scroll_top;
        const start: usize = @intCast(@max(0, view.range_map.indexAt(scroll_top)));
        const total = self.tree.count();
        const guides = switch (self.tree.tree.view.options.render_indent_guides) {
            .none => false,
            .always => true,
            .on_hover => view.mouse_inside,
        };
        var index = start;
        while (index < total) : (index += 1) {
            const node = self.tree.renderedNode(index) orelse continue;
            const top = view.range_map.positionAt(@intCast(index)) - scroll_top;
            if (top >= @as(f64, @floatFromInt(inner_height))) break;
            if (top + 1 <= 0) continue;
            const row_top = ui.cell.snap(view.range_map.positionAt(@intCast(index)));
            try self.buildRow(doc, content, node, index, row_top, inner_width, .{
                .selected = view.selected != null and view.selected.? == index,
                .hovered = view.hovered != null and view.hovered.? == index,
                .render_indent_guides = guides,
                .find_match = std.mem.indexOfScalar(usize, view.find_matches, index) != null,
                .find_current = view.find_current != null and view.find_current.? == index,
            });
        }
    }

    fn onScroll(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *OutlinePicker = @ptrCast(@alignCast(context orelse return));
        self.tree.tree.view.widget.view.setScrollTop(@floatFromInt(top));
        const sv = self.dom.scroll_view orelse return;
        sv.contentNode().clearChildren();
        self.renderScrollRows(sv.contentNode(), sv.viewportWidth(), sv.viewport_height) catch {};
        if (self.dom.node) |node| if (node.ownerDocument().defaultView()) |window| window.requestPresentation();
    }

    fn buildRow(
        self: *OutlinePicker,
        doc: *ui.Document,
        frame: *ui.Node,
        node: *const OutlineTree.Node,
        index: usize,
        row_top: usize,
        inner_width: usize,
        state: RowState,
    ) !void {
        const item = node.element orelse return;
        var colors = rowColors(self.theme, state.selected, state.hovered);
        if (state.find_match) {
            colors.bg = themeColor(self.theme, if (state.find_current) "editor.findMatchBackground" else "editor.findMatchHighlightBackground", .{ 63, 56, 24 });
        }
        const row = try doc.createElement(.div);
        try dom_list.setRowIndex(row, index);
        try row.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = @floatFromInt(row_top) },
            .width = .{ .cells = @floatFromInt(inner_width) },
            .height = .{ .cells = 1 },
            .background = colors.bg,
            .overflow = .hidden,
        });
        _ = try frame.appendChild(row);

        // The frame already provides the left inset; start at the tree indent.
        var col: usize = 0;
        const tree_indent = self.tree.tree.view.options.indent;
        const indent_width = (node.depth -| 1) * tree_indent;
        var indent: usize = 0;
        while (indent < indent_width and col < inner_width) : (indent += 1) {
            if (state.render_indent_guides and indent % tree_indent == 0) {
                const guide_color = themeColor(self.theme, "tree.indentGuidesStroke", .{ 80, 80, 80 });
                if (doc.viewport.mode == .gui) {
                    const cell_w: f32 = @max(1.0, @as(f32, @floatCast(doc.viewport.cell_width.toFloat())));
                    const guide = try doc.createElement(.div);
                    try guide.setStyle(.{
                        .position = .absolute,
                        .left = .{ .px = @as(f32, @floatFromInt(col)) * cell_w + cell_w * 0.5 },
                        .top = .{ .px = 0 },
                        .width = .{ .px = 1 },
                        .height = .{ .percent = 100 },
                        .border = .{ .left = 1 },
                        .border_style = .single,
                        .border_color = guide_color,
                        .pointer_events = .none,
                    });
                    _ = try row.appendChild(guide);
                } else {
                    _ = try textSpan(doc, row, col, 0, "│", .{ .color = guide_color });
                }
            }
            col += 1;
        }
        if (col < inner_width) {
            if (node.has_children) {
                _ = try textSpan(doc, row, col, 0, theme_colors_mod.treeTwistie(self.theme, !node.collapsed), .{ .color = colors.fg });
            }
            col += 1;
            if (col < inner_width) col += 1;
        }
        if (col < inner_width) {
            const icon = SymbolKinds.terminalIcon(item.symbol_kind orelse 0);
            const glyph = if (self.theme) |palette| palette.icon(icon) else icon.fallback;
            if (glyph.len > 0) {
                const allocator = doc.allocator;
                const visible = try clippedText(allocator, glyph, inner_width -| col);
                defer allocator.free(visible);
                var glyph_color = colors.fg;
                if (self.theme) |palette| {
                    if (SymbolIconColors.foregroundForIcon(icon.theme_icon)) |color_id| {
                        glyph_color = palette.colorOr(color_id, colors.fg);
                    }
                }
                _ = try textSpan(doc, row, col, 0, visible, .{ .color = glyph_color });
                col += textWidth(visible);
            }
            if (col < inner_width) col += 1;
        }
        const label_width = inner_width -| col;
        if (label_width > 0 and item.label.len > 0) {
            _ = try ellipsisTextSpan(doc, row, col, label_width, item.label, .{ .color = colors.fg });
        }
        if (item.marker_severity) |severity| {
            var buffer: [8]u8 = undefined;
            const badge = if (item.marker_count > 0)
                std.fmt.bufPrint(&buffer, "{d}", .{@min(item.marker_count, 9)}) catch "+"
            else
                "\u{25CF}";
            const badge_width = textWidth(badge);
            if (inner_width > badge_width + 1) {
                const badge_col = inner_width -| badge_width -| 1;
                const color = if (severity == markerSeverity.Error)
                    themeColor(self.theme, "list.errorForeground", .{ 244, 135, 113 })
                else
                    themeColor(self.theme, "list.warningForeground", .{ 204, 167, 0 });
                _ = try textSpan(doc, row, badge_col, 0, badge, .{ .color = color });
            }
        }
    }

    pub fn handleKey(self: *OutlinePicker, event: *const ui.KeyEvent) bool {
        if (!self.visible) return false;
        self.dom.dirty = true;
        if (event.key == .escape) {
            self.close();
            return true;
        }
        return self.tree.handleKey(event);
    }

    pub fn handleMouse(self: *OutlinePicker, event: *const ui.MouseEvent) bool {
        if (!self.visible) return false;
        if (event.target == null) {
            if (self.dom.scroll_view) |scroll| {
                const bar_x = self.rect.right().snap() -| 2;
                const inner_y = self.rect.y.snap() + 1;
                const inner_h = self.rect.h.snap() -| 2;
                if (event.kind == .wheel) {
                    if (scroll.handleWheel(event)) return true;
                } else if (event.x == bar_x and event.y >= inner_y and event.y < inner_y + inner_h) {
                    scroll.scroll_by_page = self.tree.tree.view.widget.view.scroll_by_page;
                    var copy = event.*;
                    if (scroll.handleScrollbarPointer(@intCast(event.y - inner_y), event.y, &copy)) return true;
                }
            }
        }
        self.dom.dirty = true;
        const widget = &self.tree.tree.view.widget;
        const x = self.rect.x.snap();
        const y = self.rect.y.snap();
        const width = self.rect.w.snap();
        const height = self.rect.h.snap();
        const inside = event.x >= x and event.x < x + width and event.y >= y and event.y < y + height;
        if (!inside) {
            if (event.kind == .down or event.kind == .click) self.close();
            return true;
        }
        const index = widget.eventIndex(event);
        _ = self.tree.handleMouse(event);
        if (event.kind == .down and event.button == .left) {
            if (index) |row| {
                const node = self.tree.renderedNode(row) orelse return true;
                const element = node.element orelse return true;
                const twistie_x = x + 1 + (node.depth -| 1) * self.tree.tree.view.options.indent;
                if (node.has_children and event.x == twistie_x) {
                    _ = self.tree.toggleCollapsed(element, false);
                } else {
                    outlineActivate(self, element);
                }
            }
        }
        return true;
    }
};

/// The context view mounts and lays out the selected tree. Tree, theme and
/// input events mark the retained DOM dirty and request presentation; the
/// host's presentation step flushes it before painting.
pub const Picker = struct {
    allocator: Allocator,
    file: ?*FilePicker = null,
    outline: ?*OutlinePicker = null,
    file_host: FileHost,
    keybindings: ?*@import("../../../services/keybinding/browser/keybindingService.zig").WindowKeybindings = null,
    outline_host: OutlineHost,
    theme: ?*const theme_colors_mod.ThemeColors = null,
    /// Focus ownership reported to `IListService`. The shared `list.*` commands
    /// reach the visible picker tree through `runListCommand`, so the
    /// VSCodeVim list bindings need no separate key translation here.
    list_focus: list_service.ListFocus,
    list_service: ?*list_service.ListService = null,
    find_open: @import("../../../../base/common/event.zig").Emitter(bool),
    find_pattern: @import("../../../../base/common/event.zig").Emitter([]const u8),
    find_render: @import("../../../../base/common/event.zig").Emitter(void),
    file_find: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    file_pattern: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    file_render: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    outline_find: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    outline_pattern: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    outline_render: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    file_sticky: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    outline_sticky: ?@import("../../../../base/common/event.zig").SignalSubscription = null,

    pub fn init(allocator: Allocator, file_host: FileHost, outline_host: OutlineHost) !*Picker {
        const self = try allocator.create(Picker);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .file_host = file_host,
            .outline_host = outline_host,
            .list_focus = list_service.ListFocus.init(allocator),
            .find_open = .init(allocator),
            .find_pattern = .init(allocator),
            .find_render = .init(allocator),
        };
        return self;
    }

    pub fn deinit(self: *Picker) void {
        if (self.file_find) |listener| listener.dispose();
        if (self.file_pattern) |listener| listener.dispose();
        if (self.file_render) |listener| listener.dispose();
        if (self.outline_find) |listener| listener.dispose();
        if (self.outline_pattern) |listener| listener.dispose();
        if (self.outline_render) |listener| listener.dispose();
        if (self.file_sticky) |listener| listener.dispose();
        if (self.outline_sticky) |listener| listener.dispose();
        if (self.file) |picker| picker.deinit();
        if (self.outline) |picker| picker.deinit();
        self.file = null;
        self.outline = null;
        self.list_service = null;
        self.list_focus.deinit();
        self.find_open.deinit();
        self.find_pattern.deinit();
        self.find_render.deinit();
        self.allocator.destroy(self);
    }

    /// Registers the shell as the focused list while either picker is visible.
    /// Upstream's `Workbench{Async}DataTree` constructors register with
    /// `IListService`; the terminal shell owns both trees, so it registers once
    /// and forwards each navigation to the visible one.
    pub fn registerList(self: *Picker, service: ?*list_service.ListService) !void {
        const lists = service orelse return;
        self.list_service = lists;
        try lists.register(.{
            .context = self,
            .focus = &self.list_focus,
            .run = runListCommand,
            .update_options = applyListOptions,
            .update_tree_options = applyTreeOptions,
            .selection_count = listSelectionCount,
            .multiple_selection_support = false,
            .scroll_boundary = listScrollBoundary,
            .tree_element_state = treeElementState,
            .clear_selection = clearListSelection,
            .has_focus = hasListFocus,
            .sticky_scroll_focused = stickyScrollFocused,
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
            .tree_find = treeFindAccess(self),
        });
    }

    fn visibleTreeFind(self: *Picker) ?abstract_tree.TreeFindAccess {
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.treeFindAccess();
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.treeFindAccess();
        }
        return null;
    }

    fn treeFindAccess(self: *Picker) abstract_tree.TreeFindAccess {
        return .{
            .context = self,
            .is_open = treeFindIsOpen,
            .on_did_change_find_open_state = &self.find_open,
            .on_did_change_find_pattern = &self.find_pattern,
            .on_did_render_find = &self.find_render,
            .open = treeFindOpen,
            .close = treeFindClose,
            .toggle_mode = treeFindToggleMode,
            .toggle_match_type = treeFindToggleMatchType,
            .set_mode = treeFindSetMode,
            .set_match_type = treeFindSetMatchType,
            .get_mode = treeFindGetMode,
            .get_match_type = treeFindGetMatchType,
            .get_pattern = treeFindGetPattern,
            .set_pattern = treeFindSetPattern,
            .find_next = treeFindNext,
            .get_match_count = treeFindGetMatchCount,
            .get_total_count = treeFindGetTotalCount,
            .get_current_match = treeFindGetCurrentMatch,
        };
    }

    fn treeFindIsOpen(context: *anyopaque) bool {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return false;
        return access.is_open(access.context);
    }

    fn treeFindOpen(context: *anyopaque) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return;
        access.open(access.context);
    }

    fn treeFindClose(context: *anyopaque) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return;
        access.close(access.context);
    }

    fn treeFindToggleMode(context: *anyopaque) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return;
        access.toggle_mode(access.context);
    }

    fn treeFindToggleMatchType(context: *anyopaque) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return;
        access.toggle_match_type(access.context);
    }

    fn treeFindSetMode(context: *anyopaque, mode: abstract_tree.TreeFindMode) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return;
        access.set_mode(access.context, mode);
    }

    fn treeFindSetMatchType(context: *anyopaque, match_type: abstract_tree.TreeFindMatchType) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return;
        access.set_match_type(access.context, match_type);
    }

    fn treeFindGetMode(context: *anyopaque) abstract_tree.TreeFindMode {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return .highlight;
        return access.get_mode(access.context);
    }

    fn treeFindGetMatchType(context: *anyopaque) abstract_tree.TreeFindMatchType {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return .fuzzy;
        return access.get_match_type(access.context);
    }

    fn treeFindGetPattern(context: *anyopaque) []const u8 {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return "";
        return access.get_pattern(access.context);
    }

    fn treeFindSetPattern(context: *anyopaque, pattern: []const u8) anyerror!void {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return;
        try access.set_pattern(access.context, pattern);
    }

    fn treeFindNext(context: *anyopaque, reverse: bool) bool {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return false;
        return access.find_next(access.context, reverse);
    }

    fn treeFindGetMatchCount(context: *anyopaque) usize {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return 0;
        return access.get_match_count(access.context);
    }

    fn treeFindGetTotalCount(context: *anyopaque) usize {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return 0;
        return access.get_total_count(access.context);
    }

    fn treeFindGetCurrentMatch(context: *anyopaque) usize {
        const self: *Picker = @ptrCast(@alignCast(context));
        const access = self.visibleTreeFind() orelse return 0;
        return access.get_current_match(access.context);
    }

    fn applyListOptions(context: *anyopaque, options: list_view_mod.OptionsUpdate) !void {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| try picker.tree.tree.view.widget.updateOptions(options);
        if (self.outline) |picker| try picker.tree.tree.view.widget.updateOptions(options);
    }

    fn applyTreeOptions(context: *anyopaque, update: abstract_tree.OptionsUpdate) !void {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| picker.tree.tree.view.updateOptions(update);
        if (self.outline) |picker| picker.tree.tree.view.updateOptions(update);
    }

    fn listSelectionCount(context: *anyopaque) usize {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return if (picker.selectedPath() != null) 1 else 0;
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) return if (picker.selectedLabel() != null) 1 else 0;
        }
        return 0;
    }

    fn listFocusIndex(context: *anyopaque) ?usize {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.focusIndex();
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.focusIndex();
        }
        return null;
    }

    fn listSelectionIndices(context: *anyopaque) []const usize {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.widget.getSelection();
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.widget.getSelection();
        }
        return &.{};
    }

    fn setListSelectionIndices(context: *anyopaque, indices: []const usize) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) {
                picker.tree.tree.view.setSelectionIndices(indices);
                return;
            }
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) picker.tree.tree.view.setSelectionIndices(indices);
        }
    }

    fn focusParentList(context: *anyopaque) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.focusParent();
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) picker.tree.tree.view.focusParent();
        }
    }

    fn collapseAllList(context: *anyopaque) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.collapseAll();
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) picker.tree.tree.view.collapseAll();
        }
    }

    fn collapseAllToFocusList(context: *anyopaque) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.collapseAllToFocus();
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) picker.tree.tree.view.collapseAllToFocus();
        }
    }

    fn selectAllList(context: *anyopaque) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.selectAll();
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) picker.tree.tree.view.selectAll();
        }
    }

    fn scrollTopValue(context: *anyopaque) f64 {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.widget.scrollTop();
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.widget.scrollTop();
        }
        return 0;
    }

    fn setScrollTopValue(context: *anyopaque, value: f64) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.widget.setScrollTop(value);
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) picker.tree.tree.view.widget.setScrollTop(value);
        }
    }

    fn scrollLeftValue(context: *anyopaque) usize {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.widget.scrollLeft();
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.widget.scrollLeft();
        }
        return 0;
    }

    fn setScrollLeftValue(context: *anyopaque, value: usize) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.widget.setScrollLeft(value);
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) picker.tree.tree.view.widget.setScrollLeft(value);
        }
    }

    fn stickyScrollCollapseList(context: *anyopaque) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.stickyScrollCollapseFocused();
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) picker.tree.tree.view.stickyScrollCollapseFocused();
        }
    }

    fn stickyScrollSelectList(context: *anyopaque) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.stickyScrollSelectFocused();
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) picker.tree.tree.view.stickyScrollSelectFocused();
        }
    }

    fn stickyScrollToggleExpandList(context: *anyopaque) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.stickyScrollToggleExpandFocused();
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) picker.tree.tree.view.stickyScrollToggleExpandFocused();
        }
    }

    fn onListSelection(context: ?*anyopaque, _: ?usize) void {
        const self: *Picker = @ptrCast(@alignCast(context.?));
        self.scheduleRender();
        self.list_focus.notifySelectionChanged();
    }

    fn listScrollBoundary(context: *anyopaque) list_service.ListScrollBoundary {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) {
                const view = &picker.tree.tree.view.widget.view;
                return list_service.scrollBoundaryFor(view.scroll_top, view.scrollHeight(), view.viewport_height);
            }
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) {
                const view = &picker.tree.tree.view.widget.view;
                return list_service.scrollBoundaryFor(view.scroll_top, view.scrollHeight(), view.viewport_height);
            }
        }
        return .none;
    }

    fn onListScroll(context: *anyopaque) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        self.scheduleRender();
        self.list_focus.notifyScrollChanged();
    }

    fn treeElementState(context: *anyopaque) ?list_service.TreeElementState {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return list_service.treeElementStateFromNode(picker.tree.tree.view.focusedNode());
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) return list_service.treeElementStateFromNode(picker.tree.tree.view.focusedNode());
        }
        return null;
    }

    fn hasListFocus(context: *anyopaque) bool {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.focusedNode() != null;
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) return picker.tree.tree.view.focusedNode() != null;
        }
        return false;
    }

    fn stickyScrollFocused(context: *anyopaque) bool {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) return picker.tree.stickyScrollFocused();
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) return picker.tree.stickyScrollFocused();
        }
        return false;
    }

    fn clearListSelection(context: *anyopaque, use_selection_navigation: bool) void {
        const self: *Picker = @ptrCast(@alignCast(context));
        if (self.file) |picker| {
            if (picker.isVisible()) {
                picker.tree.tree.view.clearSelection(use_selection_navigation);
                self.list_focus.notifySelectionChanged();
                return;
            }
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) {
                picker.tree.tree.view.clearSelection(use_selection_navigation);
                self.list_focus.notifySelectionChanged();
            }
        }
    }

    fn renderFind(self: *Picker) !void {
        if (treeFindIsOpen(self)) try self.find_render.fire({});
    }

    fn onFindPatternChange(_: []const u8, self: *Picker) !void {
        self.scheduleRender();
        const access = self.visibleTreeFind() orelse return;
        try self.find_pattern.fire(access.get_pattern(access.context));
    }

    fn onFindOpenChange(_: bool, self: *Picker) !void {
        self.scheduleRender();
        try self.find_open.fire(treeFindIsOpen(self));
    }

    fn onStickyFocusChange(_: bool, self: *Picker) !void {
        self.scheduleRender();
        if (self.list_focus.focused) try self.list_focus.on_did_change.fire({});
    }

    fn bindFileListHandle(self: *Picker) !void {
        if (self.file_find == null) self.file_find = try self.file.?.tree.tree.view.on_did_change_find_open_state.listenDisposable(self, onFindOpenChange);
        if (self.file_pattern == null) self.file_pattern = try self.file.?.tree.tree.view.on_did_change_find_pattern.listenDisposable(self, onFindPatternChange);
        if (self.file_render == null) self.file_render = try self.file.?.tree.tree.view.on_did_render_find.listenSignal(self, renderFind);
        if (self.file_sticky == null) self.file_sticky = try self.file.?.tree.tree.view.on_did_change_sticky_scroll_focused.listenDisposable(self, onStickyFocusChange);
        const list_widget = &self.file.?.tree.tree.view.widget;
        list_widget.multiple_selection_support = false;
        list_widget.selection_context = self;
        list_widget.on_selection = onListSelection;
        list_widget.view.setScrollObserver(.{ .context = self, .callback = onListScroll });
        if (self.list_service) |service| {
            try service.configureListWidget(list_widget);
            self.file.?.tree.tree.view.updateOptions(service.configuredWorkbenchTreeOptions(.{}));
        }
    }

    fn bindOutlineListHandle(self: *Picker) !void {
        if (self.outline_find == null) self.outline_find = try self.outline.?.tree.tree.view.on_did_change_find_open_state.listenDisposable(self, onFindOpenChange);
        if (self.outline_pattern == null) self.outline_pattern = try self.outline.?.tree.tree.view.on_did_change_find_pattern.listenDisposable(self, onFindPatternChange);
        if (self.outline_render == null) self.outline_render = try self.outline.?.tree.tree.view.on_did_render_find.listenSignal(self, renderFind);
        if (self.outline_sticky == null) self.outline_sticky = try self.outline.?.tree.tree.view.on_did_change_sticky_scroll_focused.listenDisposable(self, onStickyFocusChange);
        const list_widget = &self.outline.?.tree.tree.view.widget;
        list_widget.multiple_selection_support = false;
        list_widget.selection_context = self;
        list_widget.on_selection = onListSelection;
        list_widget.view.setScrollObserver(.{ .context = self, .callback = onListScroll });
        if (self.list_service) |service| {
            try service.configureListWidget(list_widget);
            self.outline.?.tree.tree.view.updateOptions(service.configuredWorkbenchTreeOptions(.{}));
        }
    }

    /// Mirrors the tree visibility into the list focus registration so the
    /// shared list commands only target an open picker.
    fn syncListFocus(self: *Picker) void {
        self.list_focus.setFocused(self.isVisible());
    }

    fn runListCommand(context: *anyopaque, operation: list_service.Navigation) !void {
        const self: *Picker = @ptrCast(@alignCast(context));
        self.scheduleRender();
        defer self.list_focus.notifySelectionChanged();
        if (self.file) |picker| {
            if (picker.isVisible()) {
                if (operation == .toggle_expand) {
                    _ = picker.toggleExpanded();
                } else {
                    _ = picker.handleKey(&.{ .key = operation.key() });
                }
                self.syncListFocus();
                return;
            }
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) {
                if (operation == .toggle_expand) {
                    _ = picker.toggleExpanded();
                } else {
                    _ = picker.handleKey(&.{ .key = operation.key() });
                }
                self.syncListFocus();
            }
        }
    }

    pub fn setThemeColors(self: *Picker, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.scheduleRender();
        self.theme = palette;
        if (self.file) |picker| picker.setThemeColors(palette);
        if (self.outline) |picker| picker.setThemeColors(palette);
    }

    pub fn showFileWorkspace(self: *Picker, folders: []const FolderRef, focus_path: ?[]const u8, anchor: Anchor, anchor_y: usize) !void {
        self.closeOutline();
        if (self.file == null) {
            self.file = try FilePicker.init(self.allocator, self.file_host);
            self.file.?.setThemeColors(self.theme);
        }
        try self.bindFileListHandle();
        self.file.?.anchor = anchor;
        self.file.?.anchor_y = anchor_y;
        try self.file.?.showWorkspace(folders, focus_path);
        self.syncListFocus();
    }

    pub fn showFileDirectory(self: *Picker, directory: []const u8, focus_path: ?[]const u8, anchor: Anchor, anchor_y: usize) !void {
        self.closeOutline();
        if (self.file == null) {
            self.file = try FilePicker.init(self.allocator, self.file_host);
            self.file.?.setThemeColors(self.theme);
        }
        try self.bindFileListHandle();
        self.file.?.anchor = anchor;
        self.file.?.anchor_y = anchor_y;
        try self.file.?.showDirectory(directory, focus_path);
        self.syncListFocus();
    }

    pub fn showOutline(self: *Picker, outline: *outline_mod.IOutline, element: ?*anyopaque, anchor: Anchor, anchor_y: usize) !void {
        self.closeFile();
        if (self.outline == null) {
            self.outline = try OutlinePicker.init(self.allocator, self.outline_host);
            self.outline.?.setThemeColors(self.theme);
        }
        try self.bindOutlineListHandle();
        self.outline.?.anchor = anchor;
        self.outline.?.anchor_y = anchor_y;
        try self.outline.?.show(outline, element);
        self.syncListFocus();
    }

    pub fn isVisible(self: *const Picker) bool {
        if (self.file) |picker| if (picker.isVisible()) return true;
        if (self.outline) |picker| if (picker.isVisible()) return true;
        return false;
    }

    pub fn close(self: *Picker) void {
        self.closeFile();
        self.closeOutline();
        self.syncListFocus();
    }

    fn closeFile(self: *Picker) void {
        if (self.file) |picker| picker.close();
    }

    fn closeOutline(self: *Picker) void {
        if (self.outline) |picker| picker.close();
    }

    /// Builds the picker as overlay DOM nodes. Both picker kinds are visited
    /// so a hidden one hides its retained frame instead of leaving stale cells
    /// in the overlay document.
    pub fn renderDom(self: *Picker, parent: *ui.Node, cell_borders: bool) !void {
        const previous = self.root();
        if (self.file) |picker| try picker.renderDom(parent, cell_borders);
        if (self.outline) |picker| try picker.renderDom(parent, cell_borders);
        const node = self.root() orelse return;
        if (previous != node) {
            try node.addEventListener(.{ .context = self, .key_down = onKeyDown });
            // BreadcrumbsPicker focuses its DOM node on show. The tree
            // stays mounted and keeps focus across subsequent layout passes.
            node.setFocusable(true);
            try node.setTabIndex(-1);
            _ = node.focus();
        }
    }

    pub fn scheduleRender(self: *Picker) void {
        if (self.file) |file| file.dom.dirty = true;
        if (self.outline) |outline| outline.dom.dirty = true;
        const node = self.root() orelse return;
        const window = node.ownerDocument().defaultView() orelse return;
        window.requestPresentation();
    }

    /// Flushes dirty picker DOM during the host's presentation step, after
    /// input dispatch has finished with the previous event targets.
    pub fn renderForPresentation(self: *Picker) void {
        const node = self.root() orelse return;
        const parent = node.parent orelse return;
        const window = node.ownerDocument().defaultView() orelse return;
        self.renderDom(parent, window.cellBorders()) catch return;
    }

    fn root(self: *Picker) ?*ui.Node {
        if (self.file) |picker| if (picker.isVisible()) return picker.rootNode();
        if (self.outline) |picker| if (picker.isVisible()) return picker.rootNode();
        return null;
    }

    fn onKeyDown(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *Picker = @ptrCast(@alignCast(ctx.?));
        // Let the original event bubble to the window keybinding service.
        // A chord continuation takes precedence over tree navigation.
        if (self.keybindings) |bindings| if (bindings.inChordMode()) return;
        if (self.handleKey(event)) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    pub fn handleKey(self: *Picker, event: *const ui.KeyEvent) bool {
        var handled = false;
        if (self.file) |picker| {
            if (picker.isVisible()) handled = picker.handleKey(event);
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) handled = picker.handleKey(event);
        }
        self.syncListFocus();
        if (handled) self.scheduleRender();
        return handled;
    }

    pub fn handleMouse(self: *Picker, event: *const ui.MouseEvent) bool {
        var handled = false;
        if (self.file) |picker| {
            if (picker.isVisible()) handled = picker.handleMouse(event);
        }
        if (self.outline) |picker| {
            if (picker.isVisible()) handled = picker.handleMouse(event);
        }
        self.syncListFocus();
        if (handled) self.scheduleRender();
        return handled;
    }
};

fn fileHasChildren(_: *anyopaque, node: *const FileNode) bool {
    return node.is_dir;
}

fn fileGetChildren(context: *anyopaque, element: async_tree_mod.DataElement(FileInput, *const FileNode)) async_tree_mod.Children(*const FileNode) {
    const self: *FilePicker = @ptrCast(@alignCast(context));
    var result: std.ArrayList(*const FileNode) = .empty;
    switch (element) {
        .input => |input| switch (input) {
            .workspace => {
                for (self.folders) |folder| {
                    const node = self.host.arena.create(FileNode) catch continue;
                    node.* = .{ .path = folder.path, .name = folder.name, .is_dir = true };
                    result.append(self.host.arena, node) catch continue;
                }
            },
            .directory => |directory| appendDirectory(self, &result, directory),
        },
        .item => |node| appendDirectory(self, &result, node.path),
    }
    return .{ .items = result.toOwnedSlice(self.host.arena) catch &.{} };
}

fn appendDirectory(self: *FilePicker, result: *std.ArrayList(*const FileNode), directory: []const u8) void {
    const entries = list(self.allocator, self.host.io, directory) catch return;
    defer freeEntries(self.allocator, entries);
    const arena = self.host.arena;
    for (entries) |entry| {
        const path = arena.dupe(u8, entry.path) catch continue;
        const name = arena.dupe(u8, entry.name) catch continue;
        const node = arena.create(FileNode) catch continue;
        node.* = .{ .path = path, .name = name, .is_dir = entry.is_dir };
        result.append(arena, node) catch continue;
    }
}

/// The ported async tree still requires a cell-row renderer contract, but the
/// picker paints rows as DOM nodes in `renderDom`; the tree only supplies the
fn samePath(allocator: Allocator, left: []const u8, right: []const u8) bool {
    if (std.mem.eql(u8, left, right)) return true;
    const resolved_left = std.fs.path.resolve(allocator, &.{left}) catch return false;
    defer allocator.free(resolved_left);
    const resolved_right = std.fs.path.resolve(allocator, &.{right}) catch return false;
    defer allocator.free(resolved_right);
    return std.mem.eql(u8, resolved_left, resolved_right);
}

fn fileActivate(context: ?*anyopaque, element: *const FileNode) void {
    const self: *FilePicker = @ptrCast(@alignCast(context orelse return));
    if (element.is_dir) {
        _ = self.tree.toggleCollapsed(element, false);
        return;
    }
    self.close();
    self.host.open_file(self.host.context, element.path) catch {};
}

fn outlineHasChildren(_: *anyopaque, node: *const outline_mod.TreeElement) bool {
    return node.children.len > 0;
}

fn outlineGetChildren(context: *anyopaque, element: async_tree_mod.DataElement(*outline_mod.IOutline, *const outline_mod.TreeElement)) async_tree_mod.Children(*const outline_mod.TreeElement) {
    const self: *OutlinePicker = @ptrCast(@alignCast(context));
    const children = switch (element) {
        .input => |outline| blk: {
            const source = outline.config.tree_data_source orelse break :blk &.{};
            break :blk source.get_roots(source.context);
        },
        .item => |node| node.children,
    };
    const result = self.host.arena.alloc(*const outline_mod.TreeElement, children.len) catch return .{ .items = &.{} };
    for (children, 0..) |_, index| result[index] = &children[index];
    return .{ .items = result };
}

fn outlineActivate(context: ?*anyopaque, element: *const outline_mod.TreeElement) void {
    const self: *OutlinePicker = @ptrCast(@alignCast(context orelse return));
    const outline = self.outline orelse return;
    self.close();
    self.host.reveal(self.host.context, outline, element.element) catch {};
}

fn themeColor(theme: ?*const theme_colors_mod.ThemeColors, key: []const u8, fallback: [3]u8) ui.Color {
    return if (theme) |palette| palette.color(key, fallback) else .{ .r = fallback[0], .g = fallback[1], .b = fallback[2] };
}

fn rowColors(theme: ?*const theme_colors_mod.ThemeColors, selected: bool, hovered: bool) RowColors {
    var bg = themeColor(theme, "menu.background", .{ 37, 37, 38 });
    var fg = themeColor(theme, "menu.foreground", .{ 204, 204, 204 });
    if (selected) {
        bg = themeColor(theme, "list.activeSelectionBackground", .{ 4, 57, 94 });
        fg = .{ .r = 255, .g = 255, .b = 255 };
    } else if (hovered) {
        bg = themeColor(theme, "list.hoverBackground", .{ 42, 45, 46 });
    }
    return .{ .fg = fg, .bg = bg };
}

const FrameColors = struct {
    background: ui.Color,
    border: ui.Color,
};

fn frameColors(theme: ?*const theme_colors_mod.ThemeColors) FrameColors {
    return .{
        .background = themeColor(theme, "menu.background", .{ 37, 37, 38 }),
        .border = themeColor(theme, "widget.border", .{ 69, 69, 69 }),
    };
}

fn frameStyle(x: usize, y: usize, width: usize, height: usize, background: ui.Color) ui.Style {
    return .{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(x) },
        .top = .{ .cells = @floatFromInt(y) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = @floatFromInt(height) },
        .background = background,
        .overflow = .hidden,
    };
}

/// An absolutely positioned, clipped span of picker text. Text nodes cannot be
/// positioned themselves, so each glyph or label gets one span.
fn textSpan(
    doc: *ui.Document,
    parent: *ui.Node,
    left: usize,
    top: usize,
    value: []const u8,
    paint: TextPaint,
) !*ui.Node {
    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .height = .{ .cells = 1 },
        .white_space = .nowrap,
        .overflow = .hidden,
    });
    const text = try doc.createText(value);
    try text.setStyle(.{ .color = paint.color, .dim = paint.dim });
    _ = try span.appendChild(text);
    _ = try parent.appendChild(span);
    return span;
}

/// A row label fitted into `max_width` cells. The label keeps its full text;
/// the UI text pipeline draws the grapheme-aware trailing ellipsis, like the
/// browser's icon-label `text-overflow: ellipsis`.
fn ellipsisTextSpan(
    doc: *ui.Document,
    parent: *ui.Node,
    left: usize,
    max_width: usize,
    value: []const u8,
    paint: TextPaint,
) !*ui.Node {
    const span = try textSpan(doc, parent, left, 0, value, paint);
    var label_style = span.style();
    label_style.width = .{ .cells = @floatFromInt(max_width) };
    label_style.text_overflow = .ellipsis;
    label_style.white_space = .pre;
    try span.setStyle(label_style);
    return span;
}

/// Mirrors the old `drawTextClipped`: keep every codepoint that fits and add
/// the ellipsis only when at least one cell remains after the last full glyph.
fn clippedText(allocator: Allocator, text: []const u8, max_width: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var column: usize = 0;
    var offset: usize = 0;
    while (offset < text.len and column < max_width) {
        const decoded = ui.dom.decodeAt(text, offset);
        const width = ui.dom.defaultMeasureWidth(decoded.cp);
        if (column + width > max_width) break;
        try out.appendSlice(allocator, text[offset .. offset + decoded.len]);
        column += width;
        offset += decoded.len;
    }
    if (offset < text.len and column < max_width) try out.appendSlice(allocator, "…");
    return out.toOwnedSlice(allocator);
}

/// Port of the context-view anchor math. Keep the anchor column within the
/// frame as the picker shifts to fit the viewport.
fn overlayLayout(anchor: Anchor, anchor_y: usize, cols: usize, rows: usize, count: usize) ui.Rect {
    // Upstream uses max(240px, innerWidth / 4.17), limited by the window.
    // At eight pixels per monospace cell the minimum is 30 cells.
    const available = cols -| 1;
    const width = @min(available, @max(30, available * 100 / 417));
    const height = @min(rows, @min(@max(count, 1) + 2, @min(@max(rows * 7 / 10, 3), 14)));
    const anchor_column = anchor.cursor orelse anchor.start + (anchor.end -| anchor.start) * 3 / 10;
    const x = @min(cols -| width, @max(anchor.start, anchor_column -| (width -| 2)));
    var y = anchor_y + 1;
    if (y + height > rows) y = anchor_y -| height;
    if (y + height > rows) y = rows -| height;
    return ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(y), @floatFromInt(width), @floatFromInt(height));
}

fn findElementInTree(roots: []const outline_mod.TreeElement, element: *anyopaque) ?outline_mod.TreeElement {
    for (roots) |root| {
        if (root.element == element) return root;
        if (findElementInTree(root.children, element)) |found| return found;
    }
    return null;
}

fn findTreeElementById(roots: []const outline_mod.TreeElement, id: []const u8) ?*const outline_mod.TreeElement {
    for (roots) |*root| {
        if (std.mem.eql(u8, root.id, id)) return root;
        if (findTreeElementById(root.children, id)) |found| return found;
    }
    return null;
}

fn outlinePath(allocator: Allocator, roots: []const outline_mod.TreeElement, id: []const u8) ![]const *const outline_mod.TreeElement {
    var path: std.ArrayList(*const outline_mod.TreeElement) = .empty;
    errdefer path.deinit(allocator);
    for (roots) |*root| {
        if (try appendPath(allocator, &path, root, id)) return path.toOwnedSlice(allocator);
    }
    return path.toOwnedSlice(allocator);
}

fn appendPath(allocator: std.mem.Allocator, path: *std.ArrayList(*const outline_mod.TreeElement), element: *const outline_mod.TreeElement, id: []const u8) !bool {
    try path.append(allocator, element);
    if (std.mem.eql(u8, element.id, id)) return true;
    for (element.children) |*child| {
        if (try appendPath(allocator, path, child, id)) return true;
    }
    _ = path.pop();
    return false;
}

fn textWidth(text: []const u8) usize {
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        width += ui.dom.defaultMeasureWidth(decoded.cp);
        offset += decoded.len;
    }
    return width;
}
