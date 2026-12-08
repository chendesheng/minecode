//! Read-only text selection for cell-row projections of browser text.
//! Positions are cell boundaries; selected text is copied from the original
//! UTF-8 runs, never from terminal escape sequences or painted decorations.
const std = @import("std");
const SelectionFlash = @import("selection_flash.zig").SelectionFlash;
const dom = @import("dom.zig");
const style = @import("../style/style.zig");
const width = @import("../text_width.zig");

pub const Position = struct {
    row: usize,
    column: usize,

    fn less(a: Position, b: Position) bool {
        return a.row < b.row or (a.row == b.row and a.column < b.column);
    }
};

pub const Range = struct {
    start: usize,
    end: usize,
};

/// A visual wrap does not necessarily introduce a newline in copied text.
pub const Join = enum {
    newline,
    space,
    contiguous,

    fn text(self: Join) []const u8 {
        return switch (self) {
            .newline => "\n",
            .space => " ",
            .contiguous => "",
        };
    }
};

pub const RowInfo = struct {
    join: Join = .newline,
    synthetic_prefix: usize = 0,
};

pub const Paint = struct {
    range: Range,
    background: style.Color = .{ .r = 38, .g = 79, .b = 120 },
    foreground: ?style.Color = null,
};

pub const Selection = struct {
    anchor: ?Position = null,
    head: ?Position = null,
    dragging: bool = false,

    pub fn begin(self: *Selection, position: Position, extend: bool) void {
        if (!extend or self.anchor == null) self.anchor = position;
        self.head = position;
        self.dragging = true;
    }

    pub fn update(self: *Selection, position: Position) void {
        if (self.dragging) self.head = position;
    }

    pub fn clear(self: *Selection) void {
        self.* = .{};
    }

    pub fn nonempty(self: Selection) bool {
        return self.anchor != null and self.head != null and !std.meta.eql(self.anchor.?, self.head.?);
    }

    pub fn rowRange(self: Selection, row: usize) ?Range {
        if (!self.nonempty()) return null;
        const a = self.anchor.?;
        const b = self.head.?;
        const start = if (a.less(b)) a else b;
        const end = if (a.less(b)) b else a;
        if (row < start.row or row > end.row) return null;
        return .{
            .start = if (row == start.row) start.column else 0,
            .end = if (row == end.row) end.column else std.math.maxInt(usize),
        };
    }

    fn copiedRowRange(self: Selection, row: usize, info: RowInfo) ?Range {
        var range = self.rowRange(row) orelse return null;
        range.start = @max(range.start, info.synthetic_prefix);
        range.end = @max(range.start, range.end);
        return range;
    }

    /// Appends one selected row, including the row boundary even if the
    /// selected row contains no printable text.
    pub fn appendRow(self: Selection, allocator: std.mem.Allocator, out: *std.ArrayList(u8), row: usize, text: []const u8) !void {
        return self.appendProjectedRow(allocator, out, row, text, .{});
    }

    pub fn appendProjectedRow(self: Selection, allocator: std.mem.Allocator, out: *std.ArrayList(u8), row: usize, text: []const u8, info: RowInfo) !void {
        const range = self.copiedRowRange(row, info) orelse return;
        const a = self.anchor.?;
        const b = self.head.?;
        if (row != @min(a.row, b.row)) try out.appendSlice(allocator, info.join.text());
        try out.appendSlice(allocator, try slice(text, range));
    }
};

/// Clamp a terminal caret to the beginning of its grapheme, including wide
/// glyphs and combining sequences.
pub fn boundary(text: []const u8, column: usize) !usize {
    var it = width.iterator(text);
    defer it.deinit();
    var col: usize = 0;
    while (try it.next()) |cluster| {
        if (col + cluster.columns > column) break;
        col += cluster.columns;
    }
    return col;
}

pub fn slice(text: []const u8, range: Range) ![]const u8 {
    var it = width.iterator(text);
    defer it.deinit();
    var col: usize = 0;
    var start: usize = 0;
    var end: usize = 0;
    while (try it.next()) |cluster| {
        const next = col + cluster.columns;
        if (next <= range.start) start += cluster.bytes.len;
        if (col < range.end) end += cluster.bytes.len;
        col = next;
    }
    return text[start..@max(start, end)];
}

/// A row is marked explicitly, so buttons, icons, and hover status actions
/// never become part of a Markdown selection. Traverse in document order.
pub fn markRow(node: *dom.Node) !void {
    try node.setSelectableTextRow(.{});
}

const Rows = struct {
    fn collect(node: *dom.Node, allocator: std.mem.Allocator, rows: *std.ArrayList(*dom.Node)) !void {
        if (node.computedStyle().user_select == .none) return;
        if (node.isSelectableTextRow()) {
            try rows.append(allocator, node);
            return;
        }
        var child = node.firstChild();
        while (child) |next| : (child = next.nextSibling()) try collect(next, allocator, rows);
    }
};

/// Apply the selection to newly built rows, or repaint the existing rows.
/// This state affects only painting, not layout or text content.
pub fn apply(root: *dom.Node, selection: Selection) void {
    var index: usize = 0;
    applyRows(root, selection, &index);
}

fn applyRows(node: *dom.Node, selection: Selection, index: *usize) void {
    if (node.computedStyle().user_select == .none and selection.nonempty()) return;
    if (node.isSelectableTextRow()) {
        node.setTextSelection(if (selection.rowRange(index.*)) |range| .{ .range = range } else null);
        index.* += 1;
        return;
    }
    var child = node.firstChild();
    while (child) |next| : (child = next.nextSibling()) applyRows(next, selection, index);
}

pub fn copy(root: *dom.Node, selection: Selection, allocator: std.mem.Allocator) ![]u8 {
    var rows: std.ArrayList(*dom.Node) = .empty;
    defer rows.deinit(allocator);
    try Rows.collect(root, allocator, &rows);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (rows.items, 0..) |row, index| {
        const info = row.selectableTextRowInfo().?;
        const range = selection.copiedRowRange(index, info) orelse continue;
        if (index != @min(selection.anchor.?.row, selection.head.?.row)) try out.appendSlice(allocator, info.join.text());
        const value = try row.textContentAlloc(allocator);
        defer allocator.free(value);
        const selected = try slice(value, range);
        const start = @intFromPtr(selected.ptr) - @intFromPtr(value.ptr);
        var offset: usize = 0;
        try appendOptedText(row, allocator, &out, &offset, start, start + selected.len);
    }
    return out.toOwnedSlice(allocator);
}

/// The cell range includes the geometry of inline opt-out controls, but copy
/// only includes text whose used user-select value is text.
fn appendOptedText(node: *dom.Node, allocator: std.mem.Allocator, out: *std.ArrayList(u8), offset: *usize, start: usize, end: usize) !void {
    if (node.kind == .text) {
        const text = node.asTextConst().data;
        const left = @max(offset.*, start);
        const right = @min(offset.* + text.len, end);
        if (left < right and node.computedStyle().user_select == .text) try out.appendSlice(allocator, text[left - offset.* .. right - offset.*]);
        offset.* += text.len;
        return;
    }
    var child = node.firstChild();
    while (child) |next| : (child = next.nextSibling()) try appendOptedText(next, allocator, out, offset, start, end);
}

pub fn isCopyKey(event: *const dom.KeyEvent) bool {
    return event.mods.ctrl and !event.mods.alt and !event.mods.shift and switch (event.key) {
        .char => |c| c == 'c' or c == 'C',
        .insert => true,
        else => false,
    };
}

/// Hit-test the marked rows against laid-out geometry. Coordinates are
/// relative to the document, not the editor or scroll viewport.
fn handleMouse(root: *dom.Node, selection: *Selection, event: *dom.MouseEvent) !bool {
    if (event.kind != .down and event.kind != .move and event.kind != .up) return false;
    if (event.kind == .down and event.button != .left) return false;
    if (event.kind != .down and !selection.dragging) return false;
    if (event.kind == .move and event.button != .left) {
        selection.dragging = false;
        return false;
    }
    const allocator = root.document.allocator;
    var rows: std.ArrayList(*dom.Node) = .empty;
    defer rows.deinit(allocator);
    try Rows.collect(root, allocator, &rows);
    const Unit = style.LayoutUnit;
    const x = Unit.fromUsize(event.x);
    const y = Unit.fromUsize(event.y);
    var closest: ?usize = null;
    var distance: i64 = std.math.maxInt(i64);
    for (rows.items, 0..) |row, index| {
        const rect = row.boundingRect();
        const dy: i64 = if (y.raw < rect.y.raw)
            @as(i64, rect.y.raw) - @as(i64, y.raw)
        else if (y.raw >= rect.bottom().raw)
            @as(i64, y.raw) - @as(i64, rect.bottom().raw) + Unit.scale
        else
            0;
        if (event.kind == .down and (dy != 0 or x.raw < rect.x.raw or x.raw >= rect.right().raw)) continue;
        if (dy < distance) {
            closest = index;
            distance = dy;
        }
    }
    const index = closest orelse {
        if (event.kind == .down) {
            selection.clear();
            apply(root, selection.*);
        }
        if (event.kind == .up) selection.dragging = false;
        return false;
    };
    const row = rows.items[index];
    const value = try row.textContentAlloc(allocator);
    defer allocator.free(value);
    const col: usize = @intCast(@max(0, x.sub(row.boundingRect().x).floor()));
    const pos: Position = .{ .row = index, .column = try boundary(value, col) };
    if (event.kind == .down) {
        selection.begin(pos, event.mods.shift);
        // Keep normal focus and click defaults for a collapsed selection, in
        // particular following a link on a plain click.
    } else {
        selection.update(pos);
        if (event.kind == .up) selection.dragging = false;
        if (selection.nonempty()) {
            event.preventDefault();
            event.stopPropagation();
        }
    }
    apply(root, selection.*);
    return true;
}

/// Window capabilities borrowed by documents and directly hosted inputs.
pub const CopySupport = struct {
    clipboard: ?Clipboard = null,
    feedback: ?SelectionFlash.Feedback = null,
};

pub const Clipboard = struct {
    context: *anyopaque,
    write: *const fn (*anyopaque, []const u8) anyerror!void,
};

fn within(node: *const dom.Node, root: *const dom.Node) bool {
    var current: ?*const dom.Node = node;
    while (current) |candidate| : (current = candidate.parent) {
        if (candidate == root) return true;
    }
    return false;
}

/// Both retained DOM and virtual rows paint the same snapshot. Each visible
/// row or span supplies its logical offset and clips to the cells it owns.
const RowFlash = struct {
    effect: SelectionFlash = .{},
    selection: Selection = .{},
    colors: SelectionFlash.Colors = .{},

    fn start(self: *RowFlash, selection: Selection, feedback: ?SelectionFlash.Feedback, changed: ?SelectionFlash.Callback) void {
        const options = feedback orelse return;
        self.selection = selection;
        self.colors = options.colors;
        self.effect.start(options.host, changed);
    }

    fn paint(self: *const RowFlash, row: usize, info: RowInfo, offset: usize, cells: usize) ?Paint {
        if (!self.effect.active()) return null;
        const range = self.selection.copiedRowRange(row, info) orelse return null;
        const left = range.start -| offset;
        const right = @min(range.end -| offset, cells);
        if (left >= right) return null;
        return .{ .range = .{ .start = left, .end = right }, .background = self.colors.background, .foreground = self.colors.foreground };
    }

    pub fn cancel(self: *RowFlash) void {
        self.effect.cancel();
    }
};

/// Browser-like selection is owned by Document, not individual widgets.
/// Scope identity follows the retained element. Row annotations preserve
/// logical soft-wrap separators for views that pre-project their text.
pub const Controller = struct {
    flash: RowFlash = .{},
    scope: ?*dom.Node = null,
    selection: Selection = .{},
    suppress_click: bool = false,

    pub fn clear(self: *Controller) void {
        self.flash.cancel();
        if (self.scope) |root| apply(root, .{});
        self.* = .{};
    }

    pub fn detach(self: *Controller, subtree: *dom.Node) void {
        if (self.scope) |root| if (within(root, subtree)) self.clear();
    }

    pub fn focusChanged(self: *Controller, focused: *dom.Node) void {
        if (self.scope) |root| {
            if (!within(focused, root) or focused.computedStyle().user_select == .none) self.clear();
        }
    }

    pub fn hasSelectionWithin(self: *const Controller, root: *const dom.Node) bool {
        return self.selection.nonempty() and if (self.scope) |scope| within(scope, root) else false;
    }

    pub fn refreshPaint(self: *Controller) void {
        if (self.scope) |root| {
            if (root.computedStyle().user_select == .none) {
                self.clear();
                return;
            }
            if (self.selection.nonempty()) {
                var rows: std.ArrayList(*dom.Node) = .empty;
                defer rows.deinit(root.document.allocator);
                Rows.collect(root, root.document.allocator, &rows) catch return;
                if (rows.items.len == 0) markImplicitRows(root) catch return;
            }
            apply(root, self.selection);
            if (self.flash.effect.active()) self.refreshFlash();
        }
    }

    fn refreshFlash(self: *Controller) void {
        const root = self.scope orelse return;
        var index: usize = 0;
        self.applyFlashRows(root, &index);
    }

    fn applyFlashRows(self: *Controller, node: *dom.Node, index: *usize) void {
        if (self.flash.effect.active() and node.computedStyle().user_select == .none) return;
        if (node.selectableTextRowInfo()) |info| {
            node.setTextFlash(self.flash.paint(index.*, info, 0, std.math.maxInt(usize)));
            index.* += 1;
            return;
        }
        var child = node.firstChild();
        while (child) |next| : (child = next.nextSibling()) self.applyFlashRows(next, index);
    }

    fn flashChanged(context: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        self.refreshFlash();
    }

    fn scopeAt(hit: *dom.Node) ?*dom.Node {
        var root = if (hit.isElement()) hit else hit.parent orelse return null;
        if (root.computedStyle().user_select != .text) return null;
        while (root.parent) |parent| {
            if (parent.computedStyle().user_select != .text) break;
            root = parent;
        }
        return root;
    }

    /// Plain opted-in single-line elements need no Markdown annotation.
    fn markImplicitRows(node: *dom.Node) !void {
        if (!node.isElement() or node.computedStyle().user_select != .text) return;
        var has_block_child = false;
        var child = node.firstChild();
        while (child) |next| : (child = next.nextSibling()) {
            if (next.isElement() and next.computedStyle().display == .block) {
                has_block_child = true;
                try markImplicitRows(next);
            }
        }
        if (!has_block_child and node.firstChild() != null) try markRow(node);
    }

    pub fn mouseDown(self: *Controller, hit: *dom.Node, event: *dom.MouseEvent) void {
        if (event.kind != .down or event.button != .left) return;
        self.suppress_click = false;
        const scope = scopeAt(hit) orelse {
            self.clear();
            return;
        };
        if (self.scope != scope) {
            self.clear();
            self.scope = scope;
        }
        var rows: std.ArrayList(*dom.Node) = .empty;
        defer rows.deinit(scope.document.allocator);
        Rows.collect(scope, scope.document.allocator, &rows) catch return;
        if (rows.items.len == 0) markImplicitRows(scope) catch return;
        _ = handleMouse(scope, &self.selection, event) catch false;
    }

    /// A selection drag consumes the pointer gesture, not an ordinary click.
    pub fn beforeMouse(self: *Controller, target: *dom.Node, event: *dom.MouseEvent) bool {
        if (event.kind == .down and event.button == .left) {
            self.suppress_click = false;
            if (scopeAt(target) != self.scope) self.clear();
        }
        if (event.kind == .click and self.suppress_click) {
            self.suppress_click = false;
            event.preventDefault();
            event.stopPropagation();
            return true;
        }
        if (event.kind != .move and event.kind != .up) return false;
        if (!self.selection.dragging) return false;
        const scope = self.scope orelse return false;
        _ = handleMouse(scope, &self.selection, event) catch false;
        if (event.kind == .up) self.suppress_click = event.default_prevented;
        return event.default_prevented;
    }

    pub fn copyTo(self: *const Controller, document: *dom.Document, clipboard: Clipboard) !bool {
        if (!self.selection.nonempty()) return false;
        const root = self.scope orelse return false;
        if (document.focusedElement()) |focused| {
            if (within(focused, root)) {
                if (focused.computedStyle().user_select == .none) return false;
            } else if (!within(root, focused)) return false;
        }
        const value = try copy(root, self.selection, document.allocator);
        defer document.allocator.free(value);
        try clipboard.write(clipboard.context, value);
        return true;
    }

    pub fn handleKey(self: *Controller, document: *dom.Document, event: *dom.KeyEvent, clipboard: Clipboard) bool {
        if (!isCopyKey(event)) return false;
        if (!(self.copyTo(document, clipboard) catch false)) return false;
        self.flash.start(self.selection, document.copy_support.feedback, .{ .context = self, .notify = flashChanged });
        event.preventDefault();
        event.stopPropagation();
        return true;
    }
};

/// A virtual document supplies off-screen rows without mounting them in DOM.
pub const RowSource = struct {
    context: *const anyopaque,
    count: usize,
    get: *const fn (*const anyopaque, std.mem.Allocator, usize) anyerror!ProjectedRow,
};

pub const ProjectedRow = struct {
    text: []u8,
    info: RowInfo = .{},
    /// Additional visual offset, not copied text.
    indent: usize = 0,
};

pub const Viewport = struct {
    left: usize = 0,
    top: usize = 0,
    width: usize,
    height: usize,
    first_row: usize,
};

pub const MouseResult = enum { ignored, changed, click };

pub const Projection = struct {
    selection: Selection = .{},
    flash: RowFlash = .{},
    repaint_rows: ?SelectionFlash.Callback = null,
    feedback: ?SelectionFlash.Feedback = null,

    pub fn clear(self: *Projection) void {
        self.flash.cancel();
        self.selection.clear();
    }

    pub fn positionAt(source: RowSource, allocator: std.mem.Allocator, row: usize, column: usize) !?Position {
        if (source.count == 0) return null;
        const index = @min(row, source.count - 1);
        const value = try source.get(source.context, allocator, index);
        defer allocator.free(value.text);
        return .{ .row = index, .column = try boundary(value.text, column -| value.indent) };
    }

    pub fn handleMouse(self: *Projection, source: RowSource, allocator: std.mem.Allocator, viewport: Viewport, event: *const dom.MouseEvent) !MouseResult {
        if (event.kind == .down) {
            if (event.button != .left or event.x < viewport.left or event.x >= viewport.left + viewport.width or
                event.y < viewport.top or event.y >= viewport.top + viewport.height) return .ignored;
        } else if (event.kind == .move or event.kind == .up) {
            if (!self.selection.dragging) return .ignored;
            if (event.kind == .move and event.button != .left) {
                self.selection.dragging = false;
                return .ignored;
            }
        } else return .ignored;
        const position = try positionAt(source, allocator, viewport.first_row + @min(event.y -| viewport.top, viewport.height -| 1), @min(event.x -| viewport.left, viewport.width)) orelse return .ignored;
        if (event.kind == .down) {
            self.selection.begin(position, event.mods.shift);
        } else {
            self.selection.update(position);
            if (event.kind == .up) {
                self.selection.dragging = false;
                if (!self.selection.nonempty()) return .click;
            }
        }
        return .changed;
    }

    pub fn copyText(self: Projection, source: RowSource, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (0..source.count) |index| {
            if (self.selection.rowRange(index) == null) continue;
            const value = try source.get(source.context, allocator, index);
            defer allocator.free(value.text);
            try self.selection.appendProjectedRow(allocator, &out, index, value.text, value.info);
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn handleKey(self: *Projection, source: RowSource, allocator: std.mem.Allocator, event: *const dom.KeyEvent, clipboard: Clipboard) !bool {
        if (!isCopyKey(event) or !self.selection.nonempty()) return false;
        const value = try self.copyText(source, allocator);
        defer allocator.free(value);
        try clipboard.write(clipboard.context, value);
        self.flash.start(self.selection, self.feedback, self.repaint_rows);
        return true;
    }

    pub fn paintRow(self: *const Projection, node: *dom.Node, row: usize, offset: usize, cells: usize, color: style.Color) !void {
        try self.paintProjectedRow(node, row, offset, cells, color, .{});
    }

    pub fn paintProjectedRow(self: *const Projection, node: *dom.Node, row: usize, offset: usize, cells: usize, color: style.Color, info: RowInfo) !void {
        node.setTextFlash(self.flash.paint(row, info, offset, cells));
        const range = self.selection.rowRange(row) orelse return;
        const start = range.start -| offset;
        const end = @min(range.end -| offset, cells);
        if (start >= end) return;
        try markRow(node);
        node.setTextSelection(.{ .range = .{ .start = start, .end = end }, .background = color });
    }
};
