// Port of `src/vs/workbench/contrib/bulkEdit/browser/preview/bulkEditTree.ts`.
// The portable category/file/text-edit data source drives the shared ObjectTree
// and List selection/focus/scroll state. The terminal body is a `ui` DOM
// subtree: one-cell rows under a `ScrollView`, with absolute text spans for the
// twistie, checkbox, labels/descriptions and token-context edits. Only the
// visible window is materialized. Checkboxes and inserted/deleted spans use
// text glyphs and theme colors instead of browser HTML templates and CSS
// selectors; the list's scrollbar column is reserved by `ScrollView`.
const std = @import("std");
const ui = @import("ui");
const preview = @import("bulkEditPreview.zig");
const models = @import("../../../../../editor/common/services/modelService.zig").IModelService;
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const ranges = @import("../../../../../editor/common/core/range.zig");
const tree_mod = @import("../../../../../base/browser/ui/tree/objectTree.zig");
const list_mod = @import("../../../../../base/browser/ui/list/list.zig");
const domViewSurface = @import("../../../../../base/browser/ui/domViewSurface.zig");
const uri_util = @import("../../../../../base/common/stdUri.zig");
const ThemeColors = @import("../../../../browser/themeColors.zig").ThemeColors;
const SnippetParser = @import("../../../../../editor/contrib/snippet/browser/snippetParser.zig");
const Allocator = std.mem.Allocator;

const TextEdit = struct {
    identity: []const u8,
    file: FileElement,
    edit: preview.BulkTextEdit,
    prefix: []const u8,
    selecting: []const u8,
    inserting: []const u8,
    suffix: []const u8,
};
pub const FileElement = struct {
    identity: []const u8,
    operation: *preview.BulkFileOperation,
    category: ?*preview.BulkCategory = null,
    label: []const u8,
    description: []const u8,

    fn fileEditsChecked(self: FileElement, model: *preview.BulkFileOperations) bool {
        const operations: []const *preview.BulkFileOperation = if (self.category != null and self.operation.type_mask == @backingInt(preview.BulkFileOperationType.TextEdit)) model.file_operations.items else &.{self.operation};
        for (operations) |operation| {
            if (!std.mem.eql(u8, operation.key, self.operation.key)) continue;
            for (operation.original_edits.items) |index| if (model.edits[index] == .file and !model.checked.isChecked(index)) return false;
        }
        return true;
    }
    pub fn isChecked(self: FileElement, model: *preview.BulkFileOperations) bool {
        if (!self.fileEditsChecked(model)) return false;
        if (self.operation.type_mask == @backingInt(preview.BulkFileOperationType.TextEdit)) {
            for (self.operation.text_edits.items) |edit| if (model.checked.isChecked(edit.index)) return true;
            return false;
        }
        return true;
    }
    pub fn isDisabled(self: FileElement, model: *preview.BulkFileOperations) bool {
        return self.category != null and self.operation.type_mask == @backingInt(preview.BulkFileOperationType.TextEdit) and !self.fileEditsChecked(model);
    }
    pub fn setChecked(self: FileElement, model: *preview.BulkFileOperations, value: bool) void {
        for (self.operation.original_edits.items) |index| model.checked.updateChecked(index, value);
        if (self.category != null and self.operation.type_mask != @backingInt(preview.BulkFileOperationType.TextEdit)) {
            for (model.file_operations.items) |operation| {
                if (!std.mem.eql(u8, operation.key, self.operation.key)) continue;
                for (operation.original_edits.items) |index| model.checked.updateChecked(index, value);
            }
        }
    }
};
pub const CategoryElement = struct {
    category: *preview.BulkCategory,
    identity: []const u8,
};
pub const Element = union(enum) {
    category: CategoryElement,
    file: FileElement,
    text: TextEdit,

    pub fn isChecked(self: *const Element, operations: *preview.BulkFileOperations) bool {
        switch (self.*) {
            .category => |category| {
                for (category.category.file_operations.items) |operation| for (operation.original_edits.items) |index| {
                    if (!operations.checked.isChecked(index)) return false;
                };
                return true;
            },
            .file => |file| return file.isChecked(operations),
            .text => |text| return operations.checked.isChecked(text.edit.index),
        }
    }
    pub fn isDisabled(self: *const Element, operations: *preview.BulkFileOperations) bool {
        return switch (self.*) {
            .category => false,
            .file => |file| file.isDisabled(operations),
            .text => |text| text.file.isDisabled(operations),
        };
    }
    pub fn setChecked(self: *const Element, operations: *preview.BulkFileOperations, value: bool) void {
        if (self.isDisabled(operations)) return;
        switch (self.*) {
            .category => |category| for (category.category.file_operations.items) |operation| for (operation.original_edits.items) |index| operations.checked.updateChecked(index, value),
            .file => |file| file.setChecked(operations, value),
            .text => |text| {
                operations.checked.updateChecked(text.edit.index, value);
                if (value) for (text.file.operation.original_edits.items) |index| {
                    if (operations.edits[index] == .file) operations.checked.updateChecked(index, true);
                };
            },
        }
    }
    pub fn fileOperation(self: *const Element) ?*preview.BulkFileOperation {
        return switch (self.*) {
            .category => null,
            .file => |file| file.operation,
            .text => |text| text.file.operation,
        };
    }
    pub fn range(self: *const Element) ?Range {
        return switch (self.*) {
            .category => null,
            .file => |file| if (file.operation.text_edits.items.len > 0) file.operation.text_edits.items[0].text_edit.range else null,
            .text => |text| text.edit.text_edit.range,
        };
    }
};

pub const BulkEditIdentityProvider = struct {
    pub fn interface(self: *BulkEditIdentityProvider) @import("../../../../../base/browser/ui/tree/tree.zig").IdentityProvider(*Element) {
        return .{ .context = self, .get_id = getId };
    }
    fn getId(_: *anyopaque, element: *Element) []const u8 {
        return switch (element.*) {
            .category => |category| category.identity,
            .file => |file| file.identity,
            .text => |text| text.identity,
        };
    }
};

pub const BulkEditDataSource = struct {
    model_service: models,
    group_by_file: bool = true,
    const Tree = tree_mod.ObjectTree(*Element);

    pub fn children(self: BulkEditDataSource, a: Allocator, operations: *preview.BulkFileOperations) ![]Tree.Element {
        if (self.group_by_file) return self.fileChildren(a, operations.file_operations.items, null);
        const result = try a.alloc(Tree.Element, operations.categories.items.len);
        for (operations.categories.items, result) |category, *item| {
            const element = try a.create(Element);
            element.* = .{ .category = .{ .category = category, .identity = try std.fmt.allocPrint(a, "category:{s}", .{category.key}) } };
            const items = try self.fileChildren(a, category.file_operations.items, category);
            item.* = .{ .element = element, .children = items, .collapsible = items.len > 0 };
        }
        return result;
    }

    fn fileChildren(self: BulkEditDataSource, a: Allocator, operations: []*preview.BulkFileOperation, category: ?*preview.BulkCategory) ![]Tree.Element {
        const ordered = try a.dupe(*preview.BulkFileOperation, operations);
        std.mem.sort(*preview.BulkFileOperation, ordered, {}, struct {
            fn less(_: void, lhs: *preview.BulkFileOperation, rhs: *preview.BulkFileOperation) bool {
                return std.mem.order(u8, lhs.key, rhs.key) == .lt;
            }
        }.less);
        const result = try a.alloc(Tree.Element, ordered.len);
        for (ordered, result) |operation, *item| {
            const path = try uri_util.fsPath(operation.uri, a);
            const file: FileElement = .{
                .identity = try std.fmt.allocPrint(a, "file:{d}:{s}{s}", .{ operation.key.len, operation.key, if (category) |value| value.key else "" }),
                .operation = operation,
                .category = category,
                .label = std.fs.path.basename(path),
                .description = std.fs.path.dirname(path) orelse "",
            };
            const element = try a.create(Element);
            element.* = .{ .file = file };
            const edits = try self.textChildren(a, file);
            item.* = .{ .element = element, .children = edits, .collapsible = edits.len > 0 };
        }
        return result;
    }

    fn textChildren(self: BulkEditDataSource, a: Allocator, file: FileElement) ![]Tree.Element {
        const sorted = try a.dupe(preview.BulkTextEdit, file.operation.text_edits.items);
        std.mem.sort(preview.BulkTextEdit, sorted, {}, struct {
            fn less(_: void, lhs: preview.BulkTextEdit, rhs: preview.BulkTextEdit) bool {
                const lhs_range = lhs.text_edit.range orelse return rhs.text_edit.range != null;
                const rhs_range = rhs.text_edit.range orelse return false;
                return ranges.compareRangesUsingStarts(&lhs_range, &rhs_range) < 0;
            }
        }.less);
        const result = try a.alloc(Tree.Element, sorted.len);
        for (sorted, result) |edit, *item| {
            const element = try a.create(Element);
            var text: TextEdit = .{ .identity = try std.fmt.allocPrint(a, "edit:{d}", .{edit.index}), .file = file, .edit = edit, .prefix = "", .selecting = "", .inserting = if (edit.text_edit.insert_as_snippet) try SnippetParser.asInsertText(a, edit.text_edit.text) else edit.text_edit.text, .suffix = "" };
            if (self.model_service.getModel(file.operation.uri)) |reference| {
                const model = reference.textEditorModel;
                if (edit.text_edit.range) |raw_range| {
                    const converted = if (edit.text_edit.column_encoding == .utf16) try @import("../bulkTextEdits.zig").convertRange(model, raw_range) else raw_range;
                    const range = model.validateRange(converted);
                    var start_tokens = try model.tokenization().getLineTokens(range.startLineNumber);
                    defer start_tokens.deinit();
                    var prefix_len: usize = 23;
                    var token_index = start_tokens.findTokenIndexAtOffset(range.startColumn - 1);
                    while (prefix_len < 50 and token_index > 0) {
                        token_index -= 1;
                        prefix_len = range.startColumn -| start_tokens.getStartOffset(token_index);
                    }
                    var end_tokens = try model.tokenization().getLineTokens(range.endLineNumber);
                    defer end_tokens.deinit();
                    var suffix_len: usize = 0;
                    token_index = end_tokens.findTokenIndexAtOffset(range.endColumn - 1);
                    while (suffix_len < 50 and token_index < end_tokens.getCount()) : (token_index += 1) {
                        suffix_len += end_tokens.getEndOffset(token_index) - end_tokens.getStartOffset(token_index);
                    }
                    var prefix = try model.getValueInRange(Range.init(range.startLineNumber, @max(1, range.startColumn -| prefix_len), range.startLineNumber, range.startColumn), null);
                    defer prefix.deinit();
                    text.prefix = try a.dupe(u8, prefix.items);
                    var selecting = try model.getValueInRange(range, null);
                    defer selecting.deinit();
                    text.selecting = try a.dupe(u8, selecting.items);
                    var suffix = try model.getValueInRange(Range.init(range.endLineNumber, range.endColumn, range.endLineNumber, range.endColumn +| suffix_len), null);
                    defer suffix.deinit();
                    text.suffix = try a.dupe(u8, suffix.items);
                }
            }
            element.* = .{ .text = text };
            item.* = .{ .element = element };
        }
        return result;
    }
};

pub const BulkEditTree = struct {
    const Tree = tree_mod.ObjectTree(*Element);

    /// The tree model keeps the row/selection/focus/scroll state. The terminal
    /// body is a `ui` DOM subtree built from the visible rows only; row nodes
    /// live in the body surface's document, which is cleared each frame.
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    operations: *preview.BulkFileOperations,
    source: BulkEditDataSource,
    tree: *Tree,
    theme: ?*const ThemeColors = null,
    identity: BulkEditIdentityProvider = .{},
    dom_body: ?domViewSurface.BodySurface = null,
    dom_scroll: ui.ScrollView = undefined,

    pub const ViewState = @import("../../../../../base/browser/ui/tree/abstractTree.zig").AbstractTreeViewState;

    pub fn create(a: Allocator, operations: *preview.BulkFileOperations, model_service: models, group_by_file: bool) !*BulkEditTree {
        const self = try a.create(BulkEditTree);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .arena = .init(a), .operations = operations, .source = .{ .model_service = model_service, .group_by_file = group_by_file }, .tree = undefined };
        errdefer self.arena.deinit();
        self.tree = try Tree.init(a, "BulkEdit", .{ .context = self, .render = renderCellRow }, true, .{});
        errdefer self.tree.deinit();
        try self.rebuild(null);
        return self;
    }
    pub fn dispose(self: *BulkEditTree) void {
        if (self.dom_body) |*body| body.deinit();
        self.tree.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }
    fn initialExpansion(children: []Tree.Element, expanded: bool) void {
        for (children) |*child| {
            child.collapsed = !expanded;
            initialExpansion(@constCast(child.children), expanded);
        }
    }
    pub fn rebuild(self: *BulkEditTree, state: ?*const ViewState) !void {
        var new_arena = std.heap.ArenaAllocator.init(self.allocator);
        var arena_owned = true;
        errdefer if (arena_owned) new_arena.deinit();
        const children = try self.source.children(new_arena.allocator(), self.operations);
        // Upstream expands the first ten root nodes recursively when the
        // grouping has no saved state, leaving later roots collapsed.
        for (children, 0..) |_, index| initialExpansion(children[index..][0..1], index < 10);
        try self.tree.setChildren(null, children);
        self.arena.deinit();
        self.arena = new_arena;
        arena_owned = false;
        if (state) |saved| {
            try self.tree.view.restoreViewState(self.identity.interface(), saved);
        } else {
            self.tree.view.widget.view.setScrollTop(0);
            if (self.tree.count() > 0) self.tree.view.setSelectionNode(self.tree.view.rendered.items[0]);
        }
    }
    pub fn getViewState(self: *BulkEditTree) !ViewState {
        return self.tree.view.getViewState(self.identity.interface());
    }
    pub fn setGrouping(self: *BulkEditTree, group_by_file: bool, state: ?*const ViewState) !void {
        if (self.source.group_by_file == group_by_file) return;
        self.source.group_by_file = group_by_file;
        try self.rebuild(state);
    }
    pub fn setFocus(self: *BulkEditTree, focus: bool) void {
        self.tree.setFocus(focus);
    }
    pub fn selected(self: *BulkEditTree) ?*Element {
        return self.tree.view.selectedElement();
    }
    pub fn selectElementAt(self: *BulkEditTree, x: usize, y: usize) bool {
        return self.tree.view.selectElementAt(x, y) != null;
    }

    pub fn selectedAnchor(self: *BulkEditTree) ?@import("../../../../../platform/contextview/browser/contextMenuService.zig").Anchor {
        const anchor = self.tree.view.selectionAnchor() orelse return null;
        return .{ .x = anchor.x, .y = anchor.y };
    }

    pub fn toggleChecked(self: *BulkEditTree) void {
        if (self.selected()) |element| element.setChecked(self.operations, !element.isChecked(self.operations));
    }
    pub fn setActivateHandler(self: *BulkEditTree, context: *anyopaque, handler: *const fn (?*anyopaque, *Element) void) void {
        self.tree.view.setActivateHandler(context, handler);
    }
    pub fn handleKey(self: *BulkEditTree, event: *const ui.KeyEvent) bool {
        switch (event.key) {
            .char => |value| if (value == ' ') {
                self.toggleChecked();
                return true;
            },
            else => {},
        }
        return self.tree.handleKey(event);
    }
    pub fn handleMouse(self: *BulkEditTree, event: *const ui.MouseEvent) bool {
        const handled = self.tree.handleMouse(event);
        if (handled and event.kind == .down and event.button == .left) {
            if (self.tree.selection()) |node| {
                // Tree/list hit testing owns the selected row. The checkbox is
                // at the same depth-relative coordinate as the row renderer.
                const relative_x = event.x -| ui.cell.snap(self.tree.view.widget.last_rect.x);
                const twisty = 1 + (node.depth -| 1) * 2;
                const checkbox = twisty + 2;
                if (relative_x == twisty and node.collapsible) {
                    _ = self.tree.setCollapsed(node.element, !node.collapsed, false) catch {};
                } else if (relative_x == checkbox) self.toggleChecked();
            }
        }
        return handled;
    }

    /// Builds the visible rows as DOM elements under a `ScrollView`, paints
    /// that surface and blits it into the host grid. Selection, focus, hover,
    /// hit testing and scrolling remain owned by the ported tree.
    pub fn render(self: *BulkEditTree, grid: *ui.CellGrid, rect: ui.Rect, focused: bool, theme: ?*const ThemeColors) !void {
        self.theme = theme;
        _ = focused; // focus transitions are delivered before input/render
        const x = ui.cell.snap(rect.x);
        const y = ui.cell.snap(rect.y);
        const width = ui.cell.snap(rect.w);
        const height = ui.cell.snap(rect.h);
        if (width == 0 or height == 0) return;
        try self.renderDomBody(grid, x, y, width, height);
    }

    fn bodySurface(self: *BulkEditTree) *domViewSurface.BodySurface {
        if (self.dom_body == null) self.dom_body = domViewSurface.BodySurface.init(self.allocator);
        return &self.dom_body.?;
    }

    fn renderDomBody(self: *BulkEditTree, grid: *ui.CellGrid, x: usize, y: usize, width: usize, height: usize) !void {
        self.tree.view.prepareRender(.{
            .x = @floatFromInt(x),
            .y = @floatFromInt(y),
            .w = @floatFromInt(width),
            .h = @floatFromInt(height),
        });
        const background = self.color("editor.background", .{ 30, 30, 33 });
        const doc = (try self.bodySurface().begin(width, height, background)) orelse return;
        const view = &self.tree.view.widget.view;
        const total = self.tree.count();
        const scroll_top = ui.cell.snap(view.scroll_top);
        try self.dom_scroll.init(doc, doc.root.?, .{
            .width = width,
            .height = height,
            .content_height = total,
            .initial_scroll = @min(scroll_top, total),
            .scrollbar = true,
            .background = background,
            .track_color = null,
            .thumb_color = if (self.theme) |palette|
                palette.color("scrollbarSlider.background", .{ 105, 108, 122 })
            else
                .{ .r = 105, .g = 108, .b = 122 },
        });
        const content_width = self.dom_scroll.viewportWidth();
        const start = @min(scroll_top, total);
        const end = @min(start + height, total);
        var index = start;
        while (index < end) : (index += 1) {
            const node = if (index < self.tree.view.rendered.items.len)
                self.tree.view.rendered.items[index]
            else
                continue;
            try self.renderDomRow(doc, self.dom_scroll.contentNode(), index, node, content_width);
        }
        try self.bodySurface().finish(grid, x, y, width, height);
    }

    fn renderDomRow(
        self: *BulkEditTree,
        doc: *ui.Document,
        parent: *ui.Node,
        index: usize,
        node: *const Tree.Model.Node,
        width: usize,
    ) !void {
        const element = node.element orelse return;
        const view = &self.tree.view.widget.view;
        var bg = self.color("editor.background", .{ 30, 30, 33 });
        var fg = self.color("editor.foreground", .{ 204, 204, 204 });
        const is_selected = view.selection() != null and view.selection().? == index;
        if (is_selected) {
            bg = self.color(if (view.focused) "list.activeSelectionBackground" else "list.inactiveSelectionBackground", .{ 55, 55, 61 });
            if (view.focused) fg = self.color("list.activeSelectionForeground", .{ 255, 255, 255 });
        } else if (view.hovered != null and view.hovered.? == index) {
            bg = self.color("list.hoverBackground", .{ 42, 45, 46 });
        }
        const dim = element.isDisabled(self.operations);

        const row = try doc.createElement(.div);
        try row.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = @floatFromInt(index) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
            .background = bg,
        });
        _ = try parent.appendChild(row);

        const right = width;
        var x = 1 + (node.depth -| 1) * 2;
        if (x >= right) return;
        if (node.collapsible) try appendTextSpan(doc, row, x, 1, @import("../../../../browser/themeColors.zig").treeTwistie(self.theme, !node.collapsed), .{ .color = fg, .dim = dim });
        x += 2;
        if (x >= right) return;
        try appendGlyph(doc, row, if (element.isChecked(self.operations)) '☑' else '☐', x, fg, dim);
        x += 2;
        if (x >= right) return;
        switch (element.*) {
            .category => |category| {
                const label = try clipText(doc.arena.allocator(), category.category.metadata.label, right - x, false);
                try appendTextSpan(doc, row, x, right - x, label.text, .{ .color = fg, .dim = dim });
            },
            .file => |file| {
                const deleted = file.operation.type_mask & @backingInt(preview.BulkFileOperationType.Delete) != 0;
                const label = try clipText(doc.arena.allocator(), file.label, right - x, false);
                try appendTextSpan(doc, row, x, right - x, label.text, .{ .color = fg, .dim = dim, .strikethrough = deleted });
                x += label.width;
                if (x < right -| 1) {
                    const description = try clipText(doc.arena.allocator(), file.description, right - x - 1, false);
                    try appendTextSpan(doc, row, x + 1, right - x - 1, description.text, .{ .color = self.color("descriptionForeground", .{ 145, 145, 145 }) });
                }
            },
            .text => |text| {
                const prefix = try clipText(doc.arena.allocator(), text.prefix, right - x, false);
                try appendTextSpan(doc, row, x, right - x, prefix.text, .{ .color = fg, .dim = dim });
                x += prefix.width;
                const selecting_width = right -| x;
                const selecting = try clipText(doc.arena.allocator(), text.selecting, selecting_width, false);
                try appendTextSpan(doc, row, x, selecting_width, selecting.text, .{ .color = self.color("diffEditor.removedTextForeground", .{ 245, 120, 120 }), .dim = dim, .strikethrough = true });
                x += selecting.width;
                const inserting_width = right -| x;
                const inserting = try clipText(doc.arena.allocator(), text.inserting, inserting_width, false);
                try appendTextSpan(doc, row, x, inserting_width, inserting.text, .{ .color = self.color("diffEditor.insertedTextForeground", .{ 129, 184, 139 }), .dim = dim });
                x += inserting.width;
                const suffix_width = right -| x;
                const suffix = try clipText(doc.arena.allocator(), text.suffix, suffix_width, false);
                try appendTextSpan(doc, row, x, suffix_width, suffix.text, .{ .color = fg, .dim = dim });
            },
        }
    }

    fn color(self: *BulkEditTree, id: []const u8, fallback: [3]u8) ui.Color {
        if (self.theme) |theme| return theme.color(id, fallback);
        return .{ .r = fallback[0], .g = fallback[1], .b = fallback[2] };
    }

    /// The tree still requires a cell renderer contract; the DOM body renders
    /// every visible row itself, so this adapter paints nothing.
    fn renderCellRow(_: *anyopaque, _: *const list_mod.Row, _: *const Tree.Model.Node) void {}
};

const TextOptions = struct {
    color: ui.Color,
    background: ?ui.Color = null,
    bold: bool = false,
    dim: bool = false,
    strikethrough: bool = false,
};

fn appendTextSpan(doc: *ui.Document, parent: *ui.Node, left: usize, width: usize, text: []const u8, options: TextOptions) !void {
    if (width == 0 or text.len == 0) return;
    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .white_space = .nowrap,
        .overflow = .hidden,
    });
    const value = try span.appendText(text);
    try value.setStyle(.{
        .color = options.color,
        .background = options.background,
        .bold = options.bold,
        .dim = options.dim,
        .strikethrough = options.strikethrough,
    });
    _ = try parent.appendChild(span);
}

fn appendGlyph(doc: *ui.Document, parent: *ui.Node, glyph: u21, left: usize, color: ui.Color, dim: bool) !void {
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(glyph, &buffer) catch return;
    try appendTextSpan(doc, parent, left, 1, buffer[0..len], .{ .color = color, .dim = dim });
}

const ClippedText = struct { text: []const u8, width: usize };

fn hasControlCharacters(text: []const u8) bool {
    for (text) |byte| if (byte == '\n' or byte == '\r' or byte == '\t') return true;
    return false;
}

/// Fits `text` into `max_width` cells and reports the painted width, like the
/// removed cell `drawText` helper. Control characters become spaces; the
/// multi-diff list enables the trailing ellipsis, the bulk edit rows do not.
fn clipText(allocator: Allocator, text: []const u8, max_width: usize, ellipsis: bool) !ClippedText {
    if (max_width == 0 or text.len == 0) return .{ .text = text, .width = 0 };
    const scrub = hasControlCharacters(text);
    const full_width = if (scrub) 0 else ui.text.width(text);
    if (!scrub and full_width <= max_width) return .{ .text = text, .width = full_width };
    var out: std.ArrayList(u8) = .empty;
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        if (decoded.len == 0) break;
        const control = decoded.cp == '\n' or decoded.cp == '\r' or decoded.cp == '\t';
        const cp = if (control) ' ' else decoded.cp;
        const size = ui.dom.defaultMeasureWidth(cp);
        if (width + size > max_width) break;
        if (control) {
            try out.append(allocator, ' ');
        } else {
            try out.appendSlice(allocator, text[offset .. offset + decoded.len]);
        }
        width += size;
        offset += decoded.len;
    }
    if (ellipsis and offset < text.len and width < max_width) {
        try out.appendSlice(allocator, "…");
        width += 1;
    }
    return .{ .text = try out.toOwnedSlice(allocator), .width = width };
}
