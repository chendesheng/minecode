// Reusable modal message dialog rendered through the UI library's DOM and CSS
// layout engine.
//
// A host supplies a message, a detail line and button labels. The dialog
// mounts a full-viewport modal backdrop and centered rounded card into the
// owning `ui.Document` (z-index 2700), letting CSS flexbox and text wrapping
// lay out the icon, message, detail and buttons.
//
// The interaction rules follow the modal save-confirmation pattern used by
// VS Code's browser dialog:
// - the primary (first) button is focused when the dialog opens;
// - Tab / Shift-Tab / Left / Right / Up / Down wrap through the buttons;
// - Enter (or Space) activates the focused button, Escape cancels with the
//   cancel action (the host maps it to the last button);
// - a mouse press focuses a button and the matching release activates it; a
//   click elsewhere is consumed, not replayed to the host underneath.
//
// On a viewport too short for the vertical stacked buttons, the dialog switches
// to a compact single-row horizontal button strip so actions stay reachable.

const std = @import("std");
const Allocator = std.mem.Allocator;
const box = @import("../layout/box.zig");
const cell = @import("../render/cell.zig");
const cell_border = @import("../render/cell_border.zig");
const dom = @import("../dom/dom.zig");
const events = @import("../dom/event.zig");
const layout_mod = @import("../layout/layout.zig");
const paint_mod = @import("../render/paint.zig");
const style = @import("../style/style.zig");

const CellGrid = cell.CellGrid;

pub const overlay_z_index: i32 = 2700;

const dialog_max_width: usize = 50;
const border_width: usize = 1;
const horizontal_padding: usize = 2;
const vertical_padding: usize = 1;

const dialog_background = style.Color{ .r = 0x25, .g = 0x25, .b = 0x26 };
const dialog_border = style.Color{ .r = 0x58, .g = 0x58, .b = 0x5a };
const text_color = style.Color{ .r = 0xeb, .g = 0xeb, .b = 0xeb };
const detail_color = style.Color{ .r = 0xc4, .g = 0xc4, .b = 0xc4 };
const warning_color = style.Color{ .r = 0xe8, .g = 0xc2, .b = 0x5a };
const primary_background = style.Color{ .r = 0x00, .g = 0x7a, .b = 0xff };
const primary_focused_background = style.Color{ .r = 0x3d, .g = 0x9b, .b = 0xff };
const primary_foreground = style.Color{ .r = 0xff, .g = 0xff, .b = 0xff };
const secondary_background = style.Color{ .r = 0x3a, .g = 0x3a, .b = 0x3c };
const secondary_focused_background = style.Color{ .r = 0x5a, .g = 0x5a, .b = 0x5c };
const secondary_foreground = style.Color{ .r = 0xed, .g = 0xed, .b = 0xed };

pub const Severity = enum { info, warning, err };

pub const Theme = struct {
    background: style.Color = dialog_background,
    border: style.Color = dialog_border,
    text: style.Color = text_color,
    detail: style.Color = detail_color,
    warning: style.Color = warning_color,
    information: style.Color = .{ .r = 0x75, .g = 0xbe, .b = 0xff },
    err: style.Color = .{ .r = 0xf4, .g = 0x87, .b = 0x71 },
    primary_background: style.Color = primary_background,
    primary_focused_background: style.Color = primary_focused_background,
    primary_foreground: style.Color = primary_foreground,
    secondary_background: style.Color = secondary_background,
    secondary_focused_background: style.Color = secondary_focused_background,
    secondary_foreground: style.Color = secondary_foreground,
};

pub const ButtonRect = struct {
    x: usize = 0,
    y: usize = 0,
    width: usize = 0,
    height: usize = 0,
};

pub const Layout = struct {
    x: usize = 0,
    y: usize = 0,
    width: usize = 0,
    height: usize = 0,
    content_width: usize = 0,
    frame_cells: usize = border_width,
    message_rows: usize = 0,
    detail_rows: usize = 0,
    compact: bool = false,
};

pub const Action = union(enum) {
    none,
    activate: usize,
    cancel,
};

pub const Dialog = struct {
    allocator: Allocator,
    message: []u8,
    detail: []u8,
    buttons: [][]u8,
    button_count: usize = 0,
    focused: usize = 0,
    hovered: ?usize = null,
    pressed: ?usize = null,
    layout: Layout = .{},
    button_rects: []ButtonRect,
    theme: Theme = .{},
    severity: Severity = .warning,

    mounted_doc: ?*dom.Document = null,
    mounted_generation: u64 = 0,
    backdrop_node: ?*dom.Node = null,
    card_node: ?*dom.Node = null,
    message_node: ?*dom.Node = null,
    detail_node: ?*dom.Node = null,
    button_nodes: []?*dom.Node,
    scratch: ?*ScratchSurface = null,

    const ScratchSurface = struct {
        allocator: Allocator,
        doc: dom.Document,
        tree: *box.BoxTree,
        backdrop: *dom.Node,
        cols: usize,
        rows: usize,
        cell_borders: bool,
        compact: bool = false,
        button_window_start: usize = 0,
        button_window_count: usize = 0,
        built_theme: Theme = .{},
        built_severity: Severity = .warning,
        built_focused: usize = 0,
        built_hovered: ?usize = null,
        card_node: ?*dom.Node = null,
        message_node: ?*dom.Node = null,
        detail_node: ?*dom.Node = null,
        button_nodes: []?*dom.Node,

        fn init(allocator: Allocator, cols: usize, rows: usize, cell_borders: bool, button_count: usize) !*ScratchSurface {
            const self = try allocator.create(ScratchSurface);
            errdefer allocator.destroy(self);
            const tree = try box.BoxTree.create(allocator);
            errdefer tree.destroy();
            tree.cell_borders = cell_borders;
            const nodes = try allocator.alloc(?*dom.Node, button_count);
            errdefer allocator.free(nodes);
            @memset(nodes, null);
            self.* = .{
                .allocator = allocator,
                .doc = try dom.Document.init(allocator, .{ .cols = cols, .rows = rows }),
                .tree = tree,
                .backdrop = undefined,
                .cols = cols,
                .rows = rows,
                .cell_borders = cell_borders,
                .button_nodes = nodes,
            };
            errdefer self.doc.deinit();
            self.doc.setObserver(tree.observer());
            errdefer self.doc.setObserver(null);
            self.doc.setGeometryProvider(tree.geometryProvider());
            errdefer self.doc.setGeometryProvider(null);
            const root = try self.doc.createElement(.div);
            try root.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .percent = 100 },
            });
            self.doc.setRoot(root);
            const backdrop = try self.doc.createElement(.div);
            _ = try root.appendChild(backdrop);
            self.backdrop = backdrop;
            return self;
        }

        fn deinit(self: *ScratchSurface) void {
            self.doc.setObserver(null);
            self.doc.setGeometryProvider(null);
            self.doc.deinit();
            self.tree.destroy();
            self.allocator.free(self.button_nodes);
            self.allocator.destroy(self);
        }
    };

    pub fn init(
        allocator: Allocator,
        message: []const u8,
        detail: []const u8,
        labels: []const []const u8,
    ) !*Dialog {
        if (labels.len == 0) return error.NoDialogButtons;

        const message_copy = try allocator.dupe(u8, message);
        errdefer allocator.free(message_copy);
        const detail_copy = try allocator.dupe(u8, detail);
        errdefer allocator.free(detail_copy);

        const label_copies = try allocator.alloc([]u8, labels.len);
        errdefer allocator.free(label_copies);
        var copied: usize = 0;
        errdefer for (label_copies[0..copied]) |label| allocator.free(label);
        for (labels, 0..) |label, index| {
            label_copies[index] = try allocator.dupe(u8, label);
            copied += 1;
        }

        const rects = try allocator.alloc(ButtonRect, labels.len);
        errdefer allocator.free(rects);
        @memset(rects, .{});

        const nodes = try allocator.alloc(?*dom.Node, labels.len);
        errdefer allocator.free(nodes);
        @memset(nodes, null);

        const self = try allocator.create(Dialog);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .message = message_copy,
            .detail = detail_copy,
            .buttons = label_copies,
            .button_rects = rects,
            .button_nodes = nodes,
            .button_count = labels.len,
            .focused = 0,
        };
        return self;
    }

    pub fn deinit(self: *Dialog) void {
        self.unmount();
        if (self.scratch) |scratch| {
            scratch.deinit();
            self.scratch = null;
        }
        for (self.buttons[0..self.button_count]) |label| self.allocator.free(label);
        self.allocator.free(self.buttons);
        self.allocator.free(self.button_rects);
        self.allocator.free(self.button_nodes);
        self.allocator.free(self.message);
        self.allocator.free(self.detail);
        self.allocator.destroy(self);
    }

    pub fn mount(self: *Dialog, doc: *dom.Document) !void {
        if (self.mounted_doc == doc and self.mounted_generation == doc.generation and self.backdrop_node != null) {
            try self.syncDom();
            return;
        }
        self.unmount();
        const root = doc.root orelse return error.MissingDocumentRoot;
        const backdrop = try doc.createElement(.div);
        errdefer backdrop.remove();
        try backdrop.setAttribute("role", "dialog");
        try backdrop.setAttribute("aria-modal", "true");
        _ = try root.appendChild(backdrop);
        try doc.addModalLayer(backdrop);
        self.mounted_doc = doc;
        self.mounted_generation = doc.generation;
        self.backdrop_node = backdrop;
        try self.syncDom();
    }

    pub fn unmount(self: *Dialog) void {
        if (self.mounted_doc) |doc| {
            if (doc.generation == self.mounted_generation) {
                if (self.backdrop_node) |backdrop| {
                    doc.removeModalLayer(backdrop);
                    backdrop.remove();
                }
            }
        }
        self.mounted_doc = null;
        self.mounted_generation = 0;
        self.backdrop_node = null;
        self.card_node = null;
        self.message_node = null;
        self.detail_node = null;
        @memset(self.button_nodes, null);
    }

    pub fn syncDom(self: *Dialog) !void {
        const doc = self.mounted_doc orelse return;
        if (doc.generation != self.mounted_generation) {
            self.mounted_doc = null;
            self.backdrop_node = null;
            return;
        }
        const backdrop = self.backdrop_node orelse return;
        const win = doc.defaultView();
        const cell_borders = if (win) |w| w.cellBorders() else false;
        const frame_cells: usize = if (cell_borders) 0 else border_width;
        if (doc.cols == 0 or doc.rows == 0) {
            self.layout = .{};
            @memset(self.button_rects, .{});
            backdrop.clearChildren();
            return;
        }

        try self.buildDomInto(doc, backdrop, frame_cells, false);
        if (win) |w| try w.ensureLayout();
        var compact = false;
        if (self.card_node) |card| {
            if (card.boundingRect().h.snap() > doc.rows) {
                compact = true;
                try self.buildDomInto(doc, backdrop, frame_cells, true);
                if (win) |w| try w.ensureLayout();
            }
        }
        self.captureGeometry(frame_cells, compact);
    }

    pub fn buttonLabel(self: *const Dialog, index: usize) ?[]const u8 {
        if (index >= self.button_count) return null;
        return self.buttons[index];
    }

    pub fn buttonRect(self: *const Dialog, index: usize) ?ButtonRect {
        if (index >= self.button_count) return null;
        const rect = self.button_rects[index];
        if (rect.width == 0 or rect.height == 0) return null;
        return rect;
    }

    /// The pointer shape the dialog asks for at a host cell: a hand over a
    /// button, the terminal default over the dimmed backdrop and padding.
    pub fn pointerAt(self: *const Dialog, x: usize, y: usize) style.Pointer {
        return if (self.buttonAt(x, y) != null) .pointer else .default;
    }

    pub fn focusNext(self: *Dialog) void {
        if (self.button_count == 0) return;
        self.focused = (self.focused + 1) % self.button_count;
    }

    pub fn focusPrevious(self: *Dialog) void {
        if (self.button_count == 0) return;
        self.focused = if (self.focused == 0) self.button_count - 1 else self.focused - 1;
    }

    /// Portable dialog keyboard handling. The host consumes every key while
    /// the dialog is open; this method only reports an activation or cancel.
    pub fn handleKey(self: *Dialog, event: *const events.KeyEvent) Action {
        switch (event.key) {
            .escape => return .cancel,
            .enter => return .{ .activate = self.focused },
            .tab, .backtab => {
                if (event.key == .backtab or event.mods.shift) {
                    self.focusPrevious();
                } else {
                    self.focusNext();
                }
                return .none;
            },
            .left, .up => {
                self.focusPrevious();
                return .none;
            },
            .right, .down => {
                self.focusNext();
                return .none;
            },
            .char => |ch| {
                if (ch == ' ') return .{ .activate = self.focused };
                return .none;
            },
            .text => |text| {
                if (std.mem.eql(u8, text, " ")) return .{ .activate = self.focused };
                return .none;
            },
            else => return .none,
        }
    }

    /// Mouse handling for the whole workbench surface. A press focuses a
    /// button and remembers it; the release over the same button activates
    /// it. Returns the activated button index, or null when the event only
    /// changed focus/hover or was consumed outside the buttons.
    pub fn handleMouse(self: *Dialog, event: *const events.MouseEvent) ?usize {
        switch (event.kind) {
            .cancel => {
                self.pressed = null;
                return null;
            },
            .move => {
                self.hovered = self.buttonAt(event.x, event.y);
                return null;
            },
            .down => {
                self.pressed = if (event.button == .left) self.buttonAt(event.x, event.y) else null;
                if (self.pressed) |index| self.focused = index;
                return null;
            },
            .up => {
                const pressed = self.pressed;
                self.pressed = null;
                if (event.button != .left) return null;
                const index = pressed orelse return null;
                if (self.buttonAt(event.x, event.y) != index) return null;
                return index;
            },
            .click => {
                if (event.button != .left) return null;
                return self.buttonAt(event.x, event.y);
            },
            .dblclick => return null,
            .wheel => return null,
        }
    }

    /// Standalone render helper for unit tests and benchmarks: builds the
    /// dialog's DOM subtree into a scratch document and paints it through `ui`.
    pub fn render(self: *Dialog, grid: *CellGrid) void {
        self.renderWithBorderCapabilities(grid, .{});
    }

    pub fn renderWithBorderCapabilities(self: *Dialog, grid: *CellGrid, caps: cell_border.Capabilities) void {
        self.renderIntoGrid(grid, caps) catch {};
    }

    fn renderIntoGrid(self: *Dialog, grid: *CellGrid, caps: cell_border.Capabilities) !void {
        if (grid.cols == 0 or grid.rows == 0) {
            self.layout = .{};
            @memset(self.button_rects, .{});
            return;
        }
        const cell_borders = caps.has(.round);
        const frame_cells: usize = if (cell_borders) 0 else border_width;

        const saved_card = self.card_node;
        const saved_msg = self.message_node;
        const saved_detail = self.detail_node;
        const saved_buttons = self.button_nodes;
        defer {
            self.card_node = saved_card;
            self.message_node = saved_msg;
            self.detail_node = saved_detail;
            self.button_nodes = saved_buttons;
        }

        var needs_build = false;
        if (self.scratch) |scratch| {
            const same_env = scratch.cols == grid.cols and
                scratch.rows == grid.rows and
                scratch.cell_borders == cell_borders and
                std.meta.eql(scratch.built_theme, self.theme) and
                scratch.built_severity == self.severity;
            const same_window = !scratch.compact or
                (scratch.button_window_count > 0 and
                self.focused >= scratch.button_window_start and
                self.focused < scratch.button_window_start + scratch.button_window_count);
            if (!same_env) {
                scratch.deinit();
                self.scratch = null;
                needs_build = true;
            } else if (!same_window) {
                needs_build = true;
            }
        } else {
            needs_build = true;
        }

        if (self.scratch == null) {
            self.scratch = try ScratchSurface.init(self.allocator, grid.cols, grid.rows, cell_borders, self.button_count);
            needs_build = true;
        }
        const scratch = self.scratch.?;
        self.button_nodes = scratch.button_nodes;

        if (needs_build) {
            try self.buildDomInto(&scratch.doc, scratch.backdrop, frame_cells, false);
            try scratch.tree.rebuild(&scratch.doc);
            try layout_mod.layoutTree(scratch.tree, &scratch.doc);

            var compact = false;
            if (self.card_node) |card| {
                if (card.boundingRect().h.snap() > grid.rows) {
                    compact = true;
                    try self.buildDomInto(&scratch.doc, scratch.backdrop, frame_cells, true);
                    try scratch.tree.rebuild(&scratch.doc);
                    try layout_mod.layoutTree(scratch.tree, &scratch.doc);
                }
            }
            scratch.compact = compact;
            scratch.card_node = self.card_node;
            scratch.message_node = self.message_node;
            scratch.detail_node = self.detail_node;
            scratch.built_theme = self.theme;
            scratch.built_severity = self.severity;
            scratch.built_focused = self.focused;
            scratch.built_hovered = self.hovered;
            if (compact) {
                const width = dialogWidth(grid.cols);
                const content_w = contentWidth(width, frame_cells);
                const count = @min(self.button_count, @max(1, (content_w + 1) / 4));
                const start = @min((self.focused / count) * count, self.button_count - count);
                scratch.button_window_start = start;
                scratch.button_window_count = count;
            } else {
                scratch.button_window_start = 0;
                scratch.button_window_count = self.button_count;
            }
            self.captureGeometry(frame_cells, compact);
        } else {
            self.card_node = scratch.card_node;
            self.message_node = scratch.message_node;
            self.detail_node = scratch.detail_node;
            if (scratch.built_focused != self.focused or scratch.built_hovered != self.hovered) {
                try self.updateButtonState(scratch.tree, scratch.built_focused);
                try self.updateButtonState(scratch.tree, self.focused);
                if (scratch.built_hovered) |old_hover| try self.updateButtonState(scratch.tree, old_hover);
                if (self.hovered) |new_hover| try self.updateButtonState(scratch.tree, new_hover);
                scratch.built_focused = self.focused;
                scratch.built_hovered = self.hovered;
            }
            if (scratch.tree.needs_rebuild) try scratch.tree.rebuild(&scratch.doc);
            if (scratch.tree.needs_layout) try layout_mod.layoutTree(scratch.tree, &scratch.doc);
        }
        try paint_mod.paintTreeWithBorderCapabilities(scratch.tree, &scratch.doc, grid, caps);
    }

    fn updateButtonState(self: *const Dialog, tree: *box.BoxTree, index: usize) !void {
        if (index >= self.button_nodes.len) return;
        const button = self.button_nodes[index] orelse return;
        const primary = index == 0;
        const focused = index == self.focused;
        const hovered = self.hovered != null and self.hovered.? == index;
        var background = if (primary) self.theme.primary_background else self.theme.secondary_background;
        if (hovered or focused) {
            background = if (primary) self.theme.primary_focused_background else self.theme.secondary_focused_background;
        }
        try button.setStyleField(.background, background);
        try button.setStyleField(.bold, focused);
        if (tree.find(button)) |btn_box| {
            const elem_style = btn_box.stylePtr();
            elem_style.background = background;
            elem_style.setBold(focused);
        }
    }

    fn buildDomInto(
        self: *Dialog,
        doc: *dom.Document,
        backdrop: *dom.Node,
        frame_cells: usize,
        compact: bool,
    ) !void {
        backdrop.clearChildren();
        self.card_node = null;
        self.message_node = null;
        self.detail_node = null;
        @memset(self.button_nodes, null);

        try backdrop.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .z_index = overlay_z_index,
            .display = .flex,
            .flex_direction = .column,
            .justify_content = .center,
            .align_items = .center,
            .pointer = .default,
        });
        try backdrop.setDecoration(.dim);

        const width = dialogWidth(doc.cols);
        const content_w = contentWidth(width, frame_cells);
        const card = try doc.createElement(.div);
        var card_style: style.Style = .{
            .display = .flex,
            .flex_direction = .column,
            .flex_shrink = 0,
            .width = .{ .cells = @floatFromInt(content_w) },
            .padding = .{
                .top = @floatFromInt(vertical_padding),
                .bottom = @floatFromInt(vertical_padding),
                .left = @floatFromInt(horizontal_padding),
                .right = @floatFromInt(horizontal_padding),
            },
            .border = style.EdgeDecl.all(1),
            .border_style = .rounded,
            .border_color = self.theme.border,
            .background = self.theme.background,
            .color = self.theme.text,
            .overflow = .hidden,
        };
        if (compact) {
            const inner_h = doc.rows -| (2 * frame_cells) -| (2 * vertical_padding);
            card_style.height = .{ .cells = @floatFromInt(inner_h) };
        }
        try card.setStyle(card_style);
        _ = try backdrop.appendChild(card);
        self.card_node = card;

        const text_parent: *dom.Node = if (compact) blk: {
            const area = try doc.createElement(.div);
            try area.setStyle(.{
                .display = .flex,
                .flex_direction = .column,
                .flex_grow = 1,
                .flex_shrink = 1,
                .overflow = .hidden,
            });
            _ = try card.appendChild(area);
            break :blk area;
        } else card;

        if (!compact) {
            const icon = try doc.createElement(.div);
            try icon.setStyle(.{
                .height = .{ .cells = 1 },
                .color = self.severityColor(),
                .bold = true,
            });
            _ = try icon.appendText(switch (self.severity) {
                .warning => "\u{26A0}",
                .info => "\u{2139}",
                .err => "\u{2716}",
            });
            _ = try text_parent.appendChild(icon);
        }

        const msg = try doc.createElement(.p);
        try msg.setStyle(.{
            .white_space = .normal,
            .overflow_wrap = .break_word,
            .color = self.theme.text,
            .bold = true,
        });
        _ = try msg.appendText(self.message);
        _ = try text_parent.appendChild(msg);
        self.message_node = msg;

        if (self.detail.len > 0) {
            const detail = try doc.createElement(.p);
            try detail.setStyle(.{
                .margin = if (compact) null else .{ .top = .{ .cells = 1 } },
                .white_space = .normal,
                .overflow_wrap = .break_word,
                .color = self.theme.detail,
            });
            _ = try detail.appendText(self.detail);
            _ = try text_parent.appendChild(detail);
            self.detail_node = detail;
        }

        const buttons_container = try doc.createElement(.div);
        if (compact) {
            try buttons_container.setStyle(.{
                .display = .flex,
                .flex_direction = .row,
                .justify_content = .center,
                .gap = .{ .column = 1 },
                .height = .{ .cells = 1 },
                .flex_shrink = 0,
                .overflow = .hidden,
            });
            _ = try card.appendChild(buttons_container);

            // A narrow viewport cannot show arbitrarily many buttons at once.
            // Keep keyboard focus visible in a window of buttons.
            const count = @min(self.button_count, @max(1, (content_w + 1) / 4));
            const start = @min((self.focused / count) * count, self.button_count - count);
            const labels = self.buttons[start..][0..count];
            var natural_total: usize = count - 1;
            for (labels) |label| natural_total += doc.measureText(label) + 2;
            const shrink_even = natural_total > content_w;

            for (labels, start..) |label, index| {
                const button = try self.createButtonNode(doc, index, label, true, shrink_even);
                _ = try buttons_container.appendChild(button);
                self.button_nodes[index] = button;
            }
        } else {
            try buttons_container.setStyle(.{
                .margin = .{ .top = .{ .cells = 1 } },
                .display = .flex,
                .flex_direction = .column,
            });
            _ = try card.appendChild(buttons_container);

            for (self.buttons[0..self.button_count], 0..) |label, index| {
                const button = try self.createButtonNode(doc, index, label, false, false);
                _ = try buttons_container.appendChild(button);
                self.button_nodes[index] = button;
            }
        }
    }

    fn createButtonNode(
        self: *const Dialog,
        doc: *dom.Document,
        index: usize,
        label: []const u8,
        compact: bool,
        shrink_even: bool,
    ) !*dom.Node {
        const primary = index == 0;
        const focused = index == self.focused;
        const hovered = self.hovered != null and self.hovered.? == index;
        var background = if (primary) self.theme.primary_background else self.theme.secondary_background;
        if (hovered or focused) {
            background = if (primary) self.theme.primary_focused_background else self.theme.secondary_focused_background;
        }
        const foreground = if (primary) self.theme.primary_foreground else self.theme.secondary_foreground;

        const button = try doc.createElement(.button);
        try button.setAttribute("type", "button");
        var btn_style: style.Style = .{
            .height = .{ .cells = 1 },
            .padding = .{ .left = 1, .right = 1 },
            .white_space = .nowrap,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
            .text_align = .center,
            .pointer = .pointer,
            .background = background,
            .color = foreground,
            .bold = focused,
        };
        if (compact) {
            if (shrink_even) {
                btn_style.flex_grow = 1;
                btn_style.flex_shrink = 1;
                btn_style.flex_basis = .{ .cells = 0 };
            } else {
                btn_style.flex_shrink = 0;
            }
        }
        try button.setStyle(btn_style);
        _ = try button.appendText(label);
        return button;
    }

    fn severityColor(self: *const Dialog) style.Color {
        return switch (self.severity) {
            .warning => self.theme.warning,
            .info => self.theme.information,
            .err => self.theme.err,
        };
    }

    fn captureGeometry(self: *Dialog, frame_cells: usize, compact: bool) void {
        @memset(self.button_rects, .{});
        const card = self.card_node orelse {
            self.layout = .{};
            return;
        };
        const rect = card.boundingRect();
        const width = rect.w.snap();
        self.layout = .{
            .x = rect.x.snap(),
            .y = rect.y.snap(),
            .width = width,
            .height = rect.h.snap(),
            .content_width = contentWidth(width, frame_cells),
            .frame_cells = frame_cells,
            .message_rows = if (self.message_node) |n| n.boundingRect().h.snap() else 0,
            .detail_rows = if (self.detail_node) |n| n.boundingRect().h.snap() else 0,
            .compact = compact,
        };
        for (self.button_nodes[0..self.button_count], 0..) |maybe_node, index| {
            const node = maybe_node orelse continue;
            const b = node.boundingRect();
            self.button_rects[index] = .{
                .x = b.x.snap(),
                .y = b.y.snap(),
                .width = b.w.snap(),
                .height = b.h.snap(),
            };
        }
    }

    fn buttonAt(self: *const Dialog, x: usize, y: usize) ?usize {
        for (self.button_rects[0..self.button_count], 0..) |rect, index| {
            if (rect.width == 0 or rect.height == 0) continue;
            if (x >= rect.x and x < rect.x + rect.width and y >= rect.y and y < rect.y + rect.height) return index;
        }
        return null;
    }
};

fn dialogWidth(cols: usize) usize {
    var width = @min(dialog_max_width, cols);
    if (cols > 4) width = @min(width, cols - 2);
    width = @max(width, @min(cols, 12));
    return width;
}

fn contentWidth(width: usize, frame_cells: usize) usize {
    return @max(width -| (2 * frame_cells) -| (2 * horizontal_padding), 1);
}
