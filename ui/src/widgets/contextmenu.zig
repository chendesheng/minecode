//! Menu widget rendered through the UI library's DOM and CSS layout engine.
//!
//! Adaptation of VS Code's context-menu API in
//! `src/vs/base/parts/contextmenu/common/contextmenu.ts` and the
//! `NativeContextMenuService` popup path:
//!
//! - `Item` mirrors `IContextMenuItem` (`label`, `type`, `accelerator`,
//!   `enabled`, `visible`, `checked`, `click`, `submenu`).
//! - `Event` mirrors `IContextMenuEvent` with Zig snake_case fields.
//! - `Options` keeps `x`, `y` and `positioning_item` from `IPopupOptions` and
//!   adds the browser context view's rect anchoring (`layout2d` placement).
//! - `popup(items, options, on_hide)` mirrors the native `popup` helper.
//!
//! Each open menu level mounts as a rounded bordered flex-column DOM container
//! on the owning `ui.Document` (`z_index = 2600`).
//!
//! Browser/OS-only behavior is omitted: no shadows or animations, no OS
//! accessibility, no mnemonic/type-ahead handling, no submenu delay timer, and
//! accelerators are display-only. Checked items are rendered but never toggled
//! automatically.

const std = @import("std");
const box = @import("../layout/box.zig");
const cell = @import("../render/cell.zig");
const cell_border = @import("../render/cell_border.zig");
const dom = @import("../dom/dom.zig");
const event = @import("../dom/event.zig");
const layout_mod = @import("../layout/layout.zig");
const paint_mod = @import("../render/paint.zig");
const style = @import("../style/style.zig");

const Allocator = std.mem.Allocator;
const CellGrid = cell.CellGrid;

pub const overlay_z_index: i32 = 2600;

/// The native `type` field of `IContextMenuItem`.
pub const ItemType = enum { normal, separator, submenu, checkbox, radio };

/// The native `IContextMenuEvent` modifier payload.
pub const Event = struct {
    shift_key: bool = false,
    ctrl_key: bool = false,
    alt_key: bool = false,
    /// Terminal input does not report Command; present for native parity.
    meta_key: bool = false,
};

/// Zig stand-in for a JavaScript click closure.
pub const ClickHandler = struct {
    context: ?*anyopaque = null,
    callback: *const fn (context: ?*anyopaque, event: Event) void,
};

/// The native `IContextMenuItem` shape.
pub const Item = struct {
    label: []const u8 = "",
    type: ItemType = .normal,
    accelerator: []const u8 = "",
    enabled: bool = true,
    visible: bool = true,
    checked: bool = false,
    click: ?ClickHandler = null,
    submenu: []const Item = &.{},
};

/// Zig stand-in for the native `onHide` closure.
pub const OnHide = struct {
    context: ?*anyopaque = null,
    callback: *const fn (context: ?*anyopaque) void,
};

pub const Theme = struct {
    background: style.Color = .{ .r = 37, .g = 37, .b = 38 },
    border: style.Color = .{ .r = 69, .g = 69, .b = 69 },
    foreground: style.Color = .{ .r = 204, .g = 204, .b = 204 },
    disabled: style.Color = .{ .r = 138, .g = 138, .b = 138 },
    separator: style.Color = .{ .r = 69, .g = 69, .b = 69 },
    accelerator: style.Color = .{ .r = 150, .g = 150, .b = 150 },
    selection_background: style.Color = .{ .r = 0, .g = 95, .b = 184 },
    selection_foreground: style.Color = .{ .r = 255, .g = 255, .b = 255 },
    /// Terminal presentation glyphs. The standalone widget keeps its plain
    /// defaults; the host installs codicon text when Nerd Fonts are selected.
    check_text: []const u8 = "✓",
    radio_text: []const u8 = "●",
    submenu_text: []const u8 = "›",
};

/// A popup anchor rectangle in terminal cells. The browser context view
/// anchors menus to an element rect; the terminal host supplies the rect of
/// the action or control that opened the menu.
pub const Anchor = struct {
    x: usize = 0,
    y: usize = 0,
    width: usize = 1,
    height: usize = 1,
};

/// Upstream `AnchorAlignment`: align the popup's left (`left`) or right
/// (`right`) edge to the matching anchor edge. The opposite edge is used when
/// the preferred side does not fit. On the horizontal axis it picks the side
/// the popup opens towards.
pub const AnchorAlignment = enum { left, right };

/// Upstream `AnchorPosition`: which side of the anchor the popup prefers.
pub const AnchorPosition = enum { below, above };

/// Upstream `AnchorAxisAlignment`: align beside the anchor or below/above it.
pub const AnchorAxisAlignment = enum { vertical, horizontal };

/// `IPopupOptions` plus terminal sizing/theming and browser-context-view
/// rect anchoring.
pub const Options = struct {
    pub const AnchorPx = struct { x: f32, y: f32 };

    /// `IPopupOptions.x`; null anchors at 0 because the terminal has no cursor
    /// position service.
    x: ?usize = null,
    /// `IPopupOptions.y`; null anchors at 0.
    y: ?usize = null,
    /// `IPopupOptions.positioningItem`, indexing the cleaned root rows.
    positioning_item: ?usize = null,
    /// Rect the popup is placed against with the upstream `layout2d` rules.
    /// When set it takes precedence over `x`, `y` and `positioning_item`.
    anchor: ?Anchor = null,
    anchor_alignment: AnchorAlignment = .left,
    anchor_position: AnchorPosition = .below,
    anchor_axis: AnchorAxisAlignment = .vertical,
    /// Optional logical-pixel anchor for GUI hosts (takes precedence over
    /// cell-based `x`/`y` when mounted in a GUI document).
    anchor_px: ?AnchorPx = null,
    min_width: usize = 20,
    max_width: usize = 60,
    theme: Theme = .{},
};

pub const Action = enum { none, closed };

const border_cells: usize = 1;
const left_padding: usize = 1;
const check_width: usize = 1;
const check_gap: usize = 1;
const label_offset: usize = left_padding + check_width + check_gap;
const right_padding: usize = 1;

const gui_menu_pad: f32 = 4.0;
const gui_menu_border: f32 = 1.0;
const gui_item_height: f32 = 26.0;
const gui_sep_height: f32 = 9.0;
const gui_menu_bg = style.Color{ .r = 30, .g = 30, .b = 36 };
const gui_menu_border_col = style.Color{ .r = 62, .g = 62, .b = 74 };
const gui_menu_sep_col = style.Color{ .r = 52, .g = 52, .b = 64 };
const gui_menu_accent = style.Color{ .r = 47, .g = 129, .b = 247 };

const GuiRect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    fn contains(self: GuiRect, px: f32, py: f32) bool {
        return px >= self.x and px < self.x + self.w and py >= self.y and py < self.y + self.h;
    }
};

const LayoutRect = struct {
    x: usize = 0,
    y: usize = 0,
    width: usize = 0,
    height: usize = 0,

    fn contains(self: LayoutRect, x: usize, y: usize) bool {
        return x >= self.x and x < self.x + self.width and
            y >= self.y and y < self.y + self.height;
    }
};

const Placement = struct { x: usize, y: usize };

const AxisPosition = enum { before, after };
const AxisMode = enum { avoid, aligned };

const AxisAnchor = struct {
    offset: usize,
    size: usize,
    position: AxisPosition,
    mode: AxisMode = .avoid,
};

const AxisResult = struct {
    position: usize,
    result: enum { ok, flipped, overlap },
};

/// Port of `layout` from `src/vs/base/common/layout.ts`. The terminal viewport
/// is a cell grid, so the pixel `Math.max(viewportSize - viewSize, 0)` clamp
/// becomes a saturating subtraction.
fn layoutAxis(viewport_size: usize, view_size: usize, anchor: AxisAnchor) AxisResult {
    const after_boundary = if (anchor.mode == .aligned) anchor.offset else anchor.offset +| anchor.size;
    const before_boundary = if (anchor.mode == .aligned) anchor.offset +| anchor.size else anchor.offset;
    if (anchor.position == .before) {
        if (view_size <= viewport_size -| after_boundary) return .{ .position = after_boundary, .result = .ok };
        if (view_size <= before_boundary) return .{ .position = before_boundary - view_size, .result = .flipped };
        return .{ .position = viewport_size -| view_size, .result = .overlap };
    }
    if (view_size <= before_boundary) return .{ .position = before_boundary - view_size, .result = .ok };
    if (view_size <= viewport_size -| after_boundary and before_boundary < view_size / 2) {
        return .{ .position = after_boundary, .result = .flipped };
    }
    return .{ .position = 0, .result = .overlap };
}

/// Port of `layout2d` from `src/vs/base/common/layout.ts` for a viewport whose
/// origin is `(0, 0)`. It anchors the popup beside/below the caller's rect and
/// flips to the other side when the preferred side does not fit.
fn placeAgainstAnchor(
    cols: usize,
    rows: usize,
    width: usize,
    height: usize,
    anchor: Anchor,
    alignment: AnchorAlignment,
    position: AnchorPosition,
    axis: AnchorAxisAlignment,
) Placement {
    if (axis == .vertical) {
        const vertical = AxisAnchor{
            .offset = anchor.y,
            .size = anchor.height,
            .position = if (position == .below) .before else .after,
        };
        const vertical_result = layoutAxis(rows, height, vertical);
        const top = vertical_result.position;

        var horizontal = AxisAnchor{
            .offset = anchor.x,
            .size = anchor.width,
            .position = if (alignment == .left) .before else .after,
            .mode = .aligned,
        };
        // A view that overlaps the anchor vertically must avoid its columns.
        if (verticallyOverlaps(top, height, anchor)) horizontal.mode = .avoid;
        const horizontal_result = layoutAxis(cols, width, horizontal);
        return .{ .x = horizontal_result.position, .y = top };
    }

    const horizontal = AxisAnchor{
        .offset = anchor.x,
        .size = anchor.width,
        .position = if (alignment == .left) .before else .after,
    };
    const horizontal_result = layoutAxis(cols, width, horizontal);
    const left = horizontal_result.position;

    var vertical = AxisAnchor{
        .offset = anchor.y,
        .size = anchor.height,
        .position = if (position == .below) .before else .after,
        .mode = .aligned,
    };
    // A view that overlaps the anchor horizontally must avoid its rows.
    if (horizontallyOverlaps(left, width, anchor)) vertical.mode = .avoid;
    const vertical_result = layoutAxis(rows, height, vertical);
    return .{ .x = left, .y = vertical_result.position };
}

fn verticallyOverlaps(top: usize, height: usize, anchor: Anchor) bool {
    return !(top >= anchor.y +| anchor.height or anchor.y >= top +| height);
}

fn horizontallyOverlaps(left: usize, width: usize, anchor: Anchor) bool {
    return !(left >= anchor.x +| anchor.width or anchor.x >= left +| width);
}

const Level = struct {
    items: []const Item,
    owner_index: ?usize = null,
    focused: ?usize = null,
    scroll_top: usize = 0,
    visible: usize = 0,
    inner_width: usize = 0,
    natural_width: ?usize = null,
    /// Keep the focused row in the window on the next layout. Wheel scrolling
    /// clears it so the window can move while the selection stays off-screen.
    reveal_focus: bool = true,
    rect: LayoutRect = .{},
    gui_rect: GuiRect = .{},
    gui_inner_w: f32 = 0,
};

const Press = union(enum) {
    none,
    outside,
    item: struct { level: usize, index: usize },
};

pub const ContextMenu = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    items: []const Item = &.{},
    options: Options,
    on_hide: ?OnHide = null,
    levels: std.ArrayList(Level) = .empty,
    open: bool = false,
    viewport_cols: usize = 0,
    viewport_rows: usize = 0,
    gui_mode: bool = false,
    gui_vp_w: f32 = 0,
    gui_vp_h: f32 = 0,
    pressed: Press = .none,
    mounted_doc: ?*dom.Document = null,
    mounted_generation: u64 = 0,
    overlay_root: ?*dom.Node = null,
    scratch: ?*ScratchSurface = null,

    const RowDom = struct {
        row: ?*dom.Node = null,
        accel: ?*dom.Node = null,
        row_box: ?*box.LayoutBox = null,
        accel_box: ?*box.LayoutBox = null,
    };

    const LevelDom = struct {
        frame: *dom.Node,
        frame_box: ?*box.LayoutBox = null,
        items_ptr: [*]const Item,
        items_len: usize,
        scroll_top: usize,
        visible: usize,
        rect: LayoutRect,
        focused: ?usize,
        shown: bool,
        rows: []RowDom,
    };

    const ScratchSurface = struct {
        allocator: Allocator,
        doc: dom.Document,
        tree: *box.BoxTree,
        layer: *dom.Node,
        cols: usize,
        rows: usize,
        cell_borders: bool,
        levels: std.ArrayList(LevelDom) = .empty,

        fn init(allocator: Allocator, cols: usize, rows: usize, cell_borders: bool) !*ScratchSurface {
            const self = try allocator.create(ScratchSurface);
            errdefer allocator.destroy(self);
            const tree = try box.BoxTree.create(allocator);
            errdefer tree.destroy();
            tree.cell_borders = cell_borders;
            self.* = .{
                .allocator = allocator,
                .doc = try dom.Document.init(allocator, .{ .cols = cols, .rows = rows }),
                .tree = tree,
                .layer = undefined,
                .cols = cols,
                .rows = rows,
                .cell_borders = cell_borders,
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
            const layer = try self.doc.createElement(.div);
            try layer.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .percent = 100 },
                .z_index = overlay_z_index,
            });
            _ = try root.appendChild(layer);
            self.layer = layer;
            return self;
        }

        fn clearLevels(self: *ScratchSurface) void {
            for (self.levels.items) |entry| self.allocator.free(entry.rows);
            self.levels.clearRetainingCapacity();
            self.layer.clearChildren();
        }

        fn deinit(self: *ScratchSurface) void {
            for (self.levels.items) |entry| self.allocator.free(entry.rows);
            self.levels.deinit(self.allocator);
            self.doc.setObserver(null);
            self.doc.setGeometryProvider(null);
            self.doc.deinit();
            self.tree.destroy();
            self.allocator.destroy(self);
        }
    };

    pub fn deinit(self: *ContextMenu) void {
        self.unmount();
        if (self.scratch) |scratch| {
            scratch.deinit();
            self.scratch = null;
        }
        self.levels.deinit(self.allocator);
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    pub fn mount(self: *ContextMenu, doc: *dom.Document) !void {
        if (self.mounted_doc == doc and self.mounted_generation == doc.generation and self.overlay_root != null) {
            try self.syncDom();
            return;
        }
        self.unmount();
        const root = doc.root orelse return error.MissingDocumentRoot;
        const layer = try doc.createElement(.div);
        errdefer layer.remove();
        try layer.setAttribute("role", "menu");
        _ = try root.appendChild(layer);
        try doc.addModalLayer(layer);
        self.mounted_doc = doc;
        self.mounted_generation = doc.generation;
        self.overlay_root = layer;
        try self.syncDom();
    }

    pub fn unmount(self: *ContextMenu) void {
        if (self.mounted_doc) |doc| {
            if (doc.generation == self.mounted_generation) {
                if (self.overlay_root) |layer| {
                    doc.removeModalLayer(layer);
                    layer.remove();
                }
            }
        }
        self.mounted_doc = null;
        self.mounted_generation = 0;
        self.overlay_root = null;
    }

    pub fn syncDom(self: *ContextMenu) !void {
        const doc = self.mounted_doc orelse return;
        if (doc.generation != self.mounted_generation) {
            self.mounted_doc = null;
            self.overlay_root = null;
            return;
        }
        const layer = self.overlay_root orelse return;
        const win = doc.defaultView();
        const cell_borders = if (win) |w| w.cellBorders() else false;
        try self.buildDomInto(doc, layer, cell_borders);
    }

    /// Standalone render helper for unit tests and benchmarks: builds the
    /// menu's DOM subtree into a scratch document and paints it through `ui`.
    pub fn render(self: *ContextMenu, grid: *CellGrid) void {
        self.renderWithBorderCapabilities(grid, .{});
    }

    pub fn renderWithBorderCapabilities(
        self: *ContextMenu,
        grid: *CellGrid,
        caps: cell_border.Capabilities,
    ) void {
        self.renderIntoGrid(grid, caps) catch {};
    }

    fn renderIntoGrid(self: *ContextMenu, grid: *CellGrid, caps: cell_border.Capabilities) !void {
        if (!self.open or self.levels.items.len == 0) return;
        if (grid.cols == 0 or grid.rows == 0) return;
        const cell_borders = caps.has(.round);

        if (self.scratch) |scratch| {
            if (scratch.cols != grid.cols or scratch.rows != grid.rows or scratch.cell_borders != cell_borders) {
                scratch.deinit();
                self.scratch = null;
            }
        }
        if (self.scratch == null) {
            self.scratch = try ScratchSurface.init(self.allocator, grid.cols, grid.rows, cell_borders);
        }
        const scratch = self.scratch.?;
        self.layout(grid.cols, grid.rows);

        var matched = true;
        if (self.levels.items.len > scratch.levels.items.len) {
            matched = false;
        } else {
            for (self.levels.items, 0..) |*level, idx| {
                const cached = &scratch.levels.items[idx];
                if (cached.items_ptr != level.items.ptr or
                    cached.items_len != level.items.len or
                    cached.scroll_top != level.scroll_top or
                    cached.visible != level.visible or
                    !std.meta.eql(cached.rect, level.rect))
                {
                    matched = false;
                    break;
                }
            }
        }

        if (!matched) {
            // Preserve matching prefix levels and only rebuild from the first
            // diverging level so opening a new submenu does not rebuild root.
            var prefix: usize = 0;
            while (prefix < self.levels.items.len and prefix < scratch.levels.items.len) : (prefix += 1) {
                const level = &self.levels.items[prefix];
                const cached = &scratch.levels.items[prefix];
                if (cached.items_ptr != level.items.ptr or
                    cached.items_len != level.items.len or
                    cached.scroll_top != level.scroll_top or
                    cached.visible != level.visible or
                    !std.meta.eql(cached.rect, level.rect))
                {
                    break;
                }
            }
            while (scratch.levels.items.len > prefix) {
                const dropped = scratch.levels.pop().?;
                dropped.frame.remove();
                self.allocator.free(dropped.rows);
            }
            for (self.levels.items[prefix..]) |*level| {
                const built = try self.appendLevelDomTracked(&scratch.doc, scratch.layer, level, cell_borders);
                try scratch.levels.append(self.allocator, built);
            }
        }

        if (scratch.tree.needs_rebuild) {
            try scratch.tree.rebuild(&scratch.doc);
            for (scratch.levels.items) |*cached| {
                cached.frame_box = scratch.tree.find(cached.frame);
                for (cached.rows) |*slot| {
                    slot.row_box = if (slot.row) |r| scratch.tree.find(r) else null;
                    slot.accel_box = if (slot.accel) |a| scratch.tree.find(a) else null;
                }
            }
        }
        if (scratch.tree.needs_layout) try layout_mod.layoutTree(scratch.tree, &scratch.doc);

        for (self.levels.items, 0..) |*level, idx| {
            const cached = &scratch.levels.items[idx];
            if (!cached.shown) {
                try cached.frame.setStyleField(.display, .flex);
                if (cached.frame_box) |fb| fb.stylePtr().display = .flex;
                cached.shown = true;
            }
            if (cached.focused != level.focused) {
                if (cached.focused) |old| try self.updateTrackedRowFocus(level, cached, old, false);
                if (level.focused) |new| try self.updateTrackedRowFocus(level, cached, new, true);
                cached.focused = level.focused;
            }
        }
        for (scratch.levels.items[self.levels.items.len..]) |*hidden| {
            if (hidden.shown) {
                try hidden.frame.setStyleField(.display, .none);
                if (hidden.frame_box) |fb| fb.stylePtr().display = .none;
                hidden.shown = false;
            }
        }

        try paint_mod.paintTreeWithBorderCapabilities(scratch.tree, &scratch.doc, grid, caps);
    }

    fn updateTrackedRowFocus(self: *const ContextMenu, level: *const Level, cached: *const LevelDom, index: usize, selected: bool) !void {
        if (index < level.scroll_top or index >= level.scroll_top + level.visible) return;
        const row_idx = index - level.scroll_top;
        if (row_idx >= cached.rows.len) return;
        const item = &level.items[index];
        const slot = cached.rows[row_idx];
        const row = slot.row orelse return;
        const theme = self.options.theme;
        const enabled = item.enabled;
        const fg = if (!enabled)
            theme.disabled
        else if (selected)
            theme.selection_foreground
        else
            theme.foreground;
        const bg = if (selected) theme.selection_background else null;
        try row.setStyleField(.background, bg);
        try row.setStyleField(.color, fg);
        if (slot.row_box) |row_box| {
            const rs = row_box.stylePtr();
            rs.background = bg;
            rs.color = fg;
        }
        if (slot.accel) |accel| {
            const accel_fg = if (!enabled)
                theme.disabled
            else if (selected)
                theme.selection_foreground
            else
                theme.accelerator;
            try accel.setStyleField(.color, accel_fg);
            if (slot.accel_box) |accel_box| accel_box.stylePtr().color = accel_fg;
        }
    }

    fn appendLevelDomTracked(
        self: *const ContextMenu,
        doc: *dom.Document,
        layer: *dom.Node,
        level: *const Level,
        cell_borders: bool,
    ) !LevelDom {
        const rect = level.rect;
        const theme = self.options.theme;
        const frame = try doc.createElement(.div);
        try frame.setTestId("context-menu");
        if (rect.width == 0 or rect.height == 0 or
            rect.x >= doc.cols or rect.y >= doc.rows or
            rect.x + rect.width > doc.cols or rect.y + rect.height > doc.rows)
        {
            try frame.setStyle(.{ .position = .absolute, .visibility = .hidden });
            _ = try layer.appendChild(frame);
            return .{
                .frame = frame,
                .items_ptr = level.items.ptr,
                .items_len = level.items.len,
                .scroll_top = level.scroll_top,
                .visible = level.visible,
                .rect = rect,
                .focused = level.focused,
                .shown = false,
                .rows = try self.allocator.alloc(RowDom, 0),
            };
        }
        try frame.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(rect.x) },
            .top = .{ .cells = @floatFromInt(rect.y) },
            .width = .{ .cells = @floatFromInt(level.inner_width) },
            .height = .{ .cells = @floatFromInt(level.visible) },
            .padding = if (cell_borders) style.EdgeDecl.all(border_cells) else null,
            .border = style.EdgeDecl.all(border_cells),
            .border_style = .rounded,
            .border_color = theme.border,
            .display = .flex,
            .flex_direction = .column,
            .background = theme.background,
            .color = theme.foreground,
            .overflow = .hidden,
        });
        _ = try layer.appendChild(frame);

        const rows = try self.allocator.alloc(RowDom, level.visible);
        errdefer self.allocator.free(rows);
        @memset(rows, .{});
        var row_index: usize = 0;
        while (row_index < level.visible) : (row_index += 1) {
            const index = level.scroll_top + row_index;
            if (index >= level.items.len) break;
            rows[row_index] = try self.appendItemDomTracked(doc, frame, level, &level.items[index], index);
        }
        return .{
            .frame = frame,
            .items_ptr = level.items.ptr,
            .items_len = level.items.len,
            .scroll_top = level.scroll_top,
            .visible = level.visible,
            .rect = rect,
            .focused = level.focused,
            .shown = true,
            .rows = rows,
        };
    }

    fn appendItemDomTracked(
        self: *const ContextMenu,
        doc: *dom.Document,
        frame: *dom.Node,
        level: *const Level,
        item: *const Item,
        index: usize,
    ) !RowDom {
        const theme = self.options.theme;
        if (item.type == .separator) {
            const sep = try doc.createElement(.hr);
            try sep.setStyle(.{
                .height = .{ .cells = 1 },
                .flex_shrink = 0,
                .padding = .{ .left = 1, .right = 1 },
                .border_color = theme.separator,
            });
            _ = try frame.appendChild(sep);
            return .{};
        }

        const selected = level.focused != null and level.focused.? == index;
        const enabled = item.enabled;
        const fg = if (!enabled)
            theme.disabled
        else if (selected)
            theme.selection_foreground
        else
            theme.foreground;

        const row = try doc.createElement(.div);
        try row.setAttribute("role", "menuitem");
        const row_left_pad: usize = if (item.checked) left_padding else left_padding + check_width + check_gap;
        try row.setStyle(.{
            .display = .flex,
            .flex_direction = .row,
            .align_items = .center,
            .height = .{ .cells = 1 },
            .flex_shrink = 0,
            .padding = .{ .left = @floatFromInt(row_left_pad), .right = right_padding },
            .background = if (selected) theme.selection_background else null,
            .color = fg,
            .dim = !enabled,
            .pointer = if (enabled) .pointer else .default,
            .overflow = .hidden,
        });
        _ = try frame.appendChild(row);

        if (item.checked) {
            const indicator = try doc.createElement(.span);
            try indicator.setStyle(.{
                .width = .{ .cells = check_width + check_gap },
                .height = .{ .cells = 1 },
                .flex_shrink = 0,
                .white_space = .pre,
            });
            _ = try indicator.appendText(if (item.type == .radio) theme.radio_text else theme.check_text);
            _ = try row.appendChild(indicator);
        }

        const label = try doc.createElement(.span);
        try label.setStyle(.{
            .flex_grow = 1,
            .flex_shrink = 1,
            .height = .{ .cells = 1 },
            .white_space = .nowrap,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
        });
        if (item.label.len > 0) _ = try label.appendText(item.label);
        _ = try row.appendChild(label);

        var accel_node: ?*dom.Node = null;
        const submenu = item.submenu.len > 0;
        const accelerator_width = textWidth(item.accelerator);
        const content_end = level.inner_width -| right_padding -| (if (submenu) @as(usize, 2) else 0);
        if (accelerator_width > 0 and content_end >= label_offset + 1 + accelerator_width) {
            const accel = try doc.createElement(.span);
            try accel.setStyle(.{
                .margin = .{ .left = .{ .cells = 1 } },
                .flex_shrink = 0,
                .height = .{ .cells = 1 },
                .white_space = .nowrap,
                .color = if (!enabled)
                    theme.disabled
                else if (selected)
                    theme.selection_foreground
                else
                    theme.accelerator,
                .dim = true,
            });
            _ = try accel.appendText(item.accelerator);
            _ = try row.appendChild(accel);
            accel_node = accel;
        }

        if (submenu) {
            const arrow = try doc.createElement(.span);
            try arrow.setStyle(.{
                .margin = .{ .left = .{ .cells = 1 } },
                .flex_shrink = 0,
                .height = .{ .cells = 1 },
                .white_space = .nowrap,
                .dim = true,
            });
            _ = try arrow.appendText(theme.submenu_text);
            _ = try row.appendChild(arrow);
        }
        return .{ .row = row, .accel = accel_node };
    }

    /// Consumes one key while the menu is open. Returns `.closed` only when the
    /// root menu was dismissed; submenu collapses return `.none`.
    pub fn handleKey(self: *ContextMenu, key_event: *const event.KeyEvent) Action {
        if (!self.open) return .none;
        const deepest = self.levels.items.len - 1;
        const mods = eventFromMods(key_event.mods);

        switch (key_event.key) {
            .up => _ = self.moveFocus(deepest, false),
            .down => _ = self.moveFocus(deepest, true),
            .home => _ = self.focusEdge(deepest, false),
            .end => _ = self.focusEdge(deepest, true),
            .page_up => self.pageFocus(deepest, false),
            .page_down => self.pageFocus(deepest, true),
            .left => {
                if (deepest > 0) {
                    self.truncateLevels(deepest);
                    self.relayout();
                }
            },
            .right => {
                const level = &self.levels.items[deepest];
                if (level.focused) |index| _ = self.openSubmenu(deepest, index, true);
            },
            .enter => return self.activateFocused(deepest, mods),
            .char => |ch| {
                if (ch == ' ') return self.activateFocused(deepest, mods);
            },
            .text => |text| {
                if (std.mem.eql(u8, text, " ")) return self.activateFocused(deepest, mods);
            },
            .escape => {
                if (deepest > 0) {
                    self.truncateLevels(deepest);
                    self.relayout();
                } else {
                    self.close();
                    return .closed;
                }
            },
            else => {},
        }
        return .none;
    }

    /// Consumes one mouse event while the menu is open. The host must not
    /// forward the event to the UI underneath.
    pub fn handleMouse(self: *ContextMenu, mouse_event: *const event.MouseEvent) Action {
        if (!self.open) return .none;
        const mods = eventFromMods(mouse_event.mods);
        const use_gui = self.gui_mode and mouse_event.has_client_coords;

        switch (mouse_event.kind) {
            .cancel => {
                self.pressed = .none;
                return .none;
            },
            .down => {
                const hit = if (use_gui)
                    self.hitItemGui(mouse_event.client_x, mouse_event.client_y)
                else
                    self.hitItem(mouse_event.x, mouse_event.y);
                if (hit) |h| {
                    if (self.isFocusable(h.level, h.index)) {
                        self.setFocus(h.level, h.index);
                        self.pressed = .{ .item = .{ .level = h.level, .index = h.index } };
                    } else {
                        self.pressed = .none;
                    }
                } else {
                    const inside_any = if (use_gui)
                        self.levelAtGui(mouse_event.client_x, mouse_event.client_y) != null
                    else
                        self.levelAt(mouse_event.x, mouse_event.y) != null;
                    self.pressed = if (inside_any) .none else .outside;
                }
                return .none;
            },
            .move => {
                if (use_gui) {
                    self.hoverGui(mouse_event.client_x, mouse_event.client_y);
                } else {
                    self.hover(mouse_event.x, mouse_event.y);
                }
                return .none;
            },
            .up => {
                // Ignore a release that had no matching press inside/outside
                // this menu (such as the right-mouse-up from the click that
                // opened the menu, or a press on a separator/disabled row).
                if (self.pressed == .none) return .none;
                const hit = if (use_gui)
                    self.hitItemGui(mouse_event.client_x, mouse_event.client_y)
                else
                    self.hitItem(mouse_event.x, mouse_event.y);
                return self.mouseReleaseHit(hit, mods);
            },
            .click => {
                const hit = if (use_gui)
                    self.hitItemGui(mouse_event.client_x, mouse_event.client_y)
                else
                    self.hitItem(mouse_event.x, mouse_event.y);
                return self.mouseReleaseHit(hit, mods);
            },
            .dblclick => return .none,
            .wheel => {
                self.wheel(mouse_event);
                return .none;
            },
        }
    }

    pub fn pointerAt(self: *ContextMenu, x: usize, y: usize) style.Pointer {
        if (!self.open) return .default;
        if (self.hitItem(x, y)) |hit| {
            if (self.isFocusable(hit.level, hit.index)) return .pointer;
        }
        return .default;
    }

    pub fn pointerAtLogical(self: *ContextMenu, x: f32, y: f32) style.Pointer {
        if (!self.open) return .default;
        if (self.hitItemGui(x, y)) |hit| {
            if (self.isFocusable(hit.level, hit.index)) return .pointer;
        }
        return .default;
    }

    pub fn focusedItem(self: *const ContextMenu) ?*const Item {
        if (!self.open or self.levels.items.len == 0) return null;
        const level = &self.levels.items[self.levels.items.len - 1];
        const index = level.focused orelse return null;
        if (index >= level.items.len) return null;
        return &level.items[index];
    }

    pub fn isOpen(self: *const ContextMenu) bool {
        return self.open;
    }

    /// Closes the menu and fires `on_hide` once. The caller still owns the
    /// allocation and must call `deinit` when convenient.
    pub fn close(self: *ContextMenu) void {
        if (!self.open) return;
        self.open = false;
        self.pressed = .none;
        self.unmount();
        self.levels.clearRetainingCapacity();
        if (self.on_hide) |hook| hook.callback(hook.context);
    }

    fn layout(self: *ContextMenu, cols: usize, rows: usize) void {
        self.viewport_cols = cols;
        self.viewport_rows = rows;
        if (cols == 0 or rows == 0 or self.levels.items.len == 0) return;
        if (cols < 1 + 2 * border_cells or rows < 1 + 2 * border_cells) return;

        for (self.levels.items) |*level| self.measureLevel(level, cols, rows);

        const root = &self.levels.items[0];
        if (self.options.anchor) |anchor| {
            const placed = placeAgainstAnchor(
                cols,
                rows,
                root.rect.width,
                root.rect.height,
                anchor,
                self.options.anchor_alignment,
                self.options.anchor_position,
                self.options.anchor_axis,
            );
            root.rect.x = @min(placed.x, cols -| root.rect.width);
            root.rect.y = @min(placed.y, rows -| root.rect.height);
        } else {
            const x = self.options.x orelse 0;
            var y = self.options.y orelse 0;
            if (self.options.positioning_item) |index| {
                if (index < root.items.len and root.items.len > 0) {
                    const offset = border_cells + index;
                    y = y -| offset;
                }
            }
            root.rect.x = @min(x, cols -| root.rect.width);
            root.rect.y = @min(y, rows -| root.rect.height);
        }

        var level_index: usize = 1;
        while (level_index < self.levels.items.len) : (level_index += 1) {
            const parent = &self.levels.items[level_index - 1];
            const child = &self.levels.items[level_index];
            const owner = child.owner_index orelse 0;
            const row = if (owner >= parent.scroll_top and owner < parent.scroll_top + parent.visible)
                owner - parent.scroll_top
            else
                0;

            var child_x = parent.rect.x + parent.rect.width;
            if (child_x + child.rect.width > cols) {
                child_x = if (parent.rect.x >= child.rect.width)
                    parent.rect.x - child.rect.width
                else
                    cols -| child.rect.width;
            }
            var child_y = parent.rect.y + border_cells + row;
            child_x = @min(child_x, cols -| child.rect.width);
            child_y = @min(child_y, rows -| child.rect.height);
            child.rect.x = child_x;
            child.rect.y = child_y;
        }
    }

    fn measureLevel(self: *ContextMenu, level: *Level, cols: usize, rows: usize) void {
        var natural_width = level.natural_width orelse blk: {
            var measured: usize = 0;
            for (level.items) |*item| {
                if (item.type == .separator) continue;
                measured = @max(measured, itemNaturalWidth(item));
            }
            level.natural_width = measured;
            break :blk measured;
        };
        natural_width = @max(natural_width, self.options.min_width);

        const available_width = cols -| (2 * border_cells);
        var inner_width = @min(natural_width, self.options.max_width);
        inner_width = @max(inner_width, self.options.min_width);
        inner_width = @min(inner_width, available_width);
        level.inner_width = inner_width;
        level.rect.width = inner_width + 2 * border_cells;

        // A terminal row is already the item height, so there is no extra
        // vertical padding inside the border; one padded row would double the
        // gap VS Code draws in pixels.
        const available_rows = rows -| (2 * border_cells);
        const visible = @min(level.items.len, available_rows);
        level.visible = visible;
        level.rect.height = visible + 2 * border_cells;

        const max_top = level.items.len -| visible;
        level.scroll_top = @min(level.scroll_top, max_top);
        if (level.reveal_focus) {
            if (level.focused) |focused| {
                if (visible > 0) {
                    if (focused < level.scroll_top) {
                        level.scroll_top = focused;
                    } else if (focused >= level.scroll_top + visible) {
                        level.scroll_top = focused - visible + 1;
                    }
                }
            }
        }
    }

    fn relayout(self: *ContextMenu) void {
        if (self.mounted_doc) |doc| {
            if (doc.viewport.mode == .gui) {
                self.syncDom() catch {};
                return;
            }
        }
        if (self.viewport_cols == 0 or self.viewport_rows == 0) return;
        self.layout(self.viewport_cols, self.viewport_rows);
        if (self.mounted_doc != null) self.syncDom() catch {};
    }

    fn buildDomInto(
        self: *ContextMenu,
        doc: *dom.Document,
        layer: *dom.Node,
        cell_borders: bool,
    ) !void {
        layer.clearChildren();
        try layer.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .z_index = overlay_z_index,
        });
        if (!self.open or self.levels.items.len == 0) return;
        if (doc.viewport.mode == .gui) {
            self.gui_mode = true;
            self.gui_vp_w = @floatCast(doc.viewport.width.toFloat());
            self.gui_vp_h = @floatCast(doc.viewport.height.toFloat());
            self.layoutGui(doc);
            for (self.levels.items) |*level| try self.appendLevelDomGui(doc, layer, level);
            return;
        }
        self.gui_mode = false;
        self.layout(doc.cols, doc.rows);
        for (self.levels.items) |*level| try self.appendLevelDom(doc, layer, level, cell_borders);
    }

    fn guiItemHeight(item: *const Item) f32 {
        return if (item.type == .separator) gui_sep_height else gui_item_height;
    }

    fn layoutGui(self: *ContextMenu, doc: *const dom.Document) void {
        const vp_w = self.gui_vp_w;
        const vp_h = self.gui_vp_h;
        if (vp_w <= 20.0 or vp_h <= 20.0 or self.levels.items.len == 0) return;
        const chrome: f32 = (gui_menu_pad + gui_menu_border) * 2.0;
        const font = @import("../text/engine.zig").FontDesc{ .family = .system_ui, .size_px = 13.0 };
        const cell_w: f32 = @max(1.0, @as(f32, @floatCast(doc.viewport.cell_width.toFloat())));
        const cell_h: f32 = @max(1.0, @as(f32, @floatCast(doc.viewport.cell_height.toFloat())));
        const min_inner_w: f32 = @max(160.0, @as(f32, @floatFromInt(self.options.min_width)) * 7.5);
        const max_inner_w: f32 = @min(@max(min_inner_w, @as(f32, @floatFromInt(self.options.max_width)) * 8.0), vp_w - chrome - 8.0);

        for (self.levels.items) |*level| {
            var natural_w: f32 = min_inner_w;
            var total_h: f32 = 0.0;
            for (level.items) |*item| {
                total_h += guiItemHeight(item);
                if (item.type == .separator) continue;
                var w: f32 = 16.0 + 18.0 + @as(f32, @floatCast(doc.measureTextLogical(font, item.label).toFloat())) + 16.0;
                if (item.accelerator.len > 0) {
                    w += 20.0 + @as(f32, @floatCast(doc.measureTextLogical(font, item.accelerator).toFloat()));
                }
                if (item.submenu.len > 0) w += 18.0;
                natural_w = @max(natural_w, w);
            }
            const inner_w = std.math.clamp(natural_w, min_inner_w, max_inner_w);
            const max_content_h = @max(gui_item_height, vp_h - chrome - 8.0);
            // Compute how many items fit from scroll_top.
            var vis: usize = 0;
            var content_h: f32 = 0.0;
            if (level.scroll_top >= level.items.len) level.scroll_top = 0;
            for (level.items[level.scroll_top..]) |*item| {
                const ih = guiItemHeight(item);
                if (vis > 0 and content_h + ih > max_content_h) break;
                content_h += ih;
                vis += 1;
            }
            level.visible = vis;
            level.gui_inner_w = inner_w;
            level.gui_rect.w = inner_w + chrome;
            level.gui_rect.h = content_h + chrome;
        }

        const root = &self.levels.items[0];
        var rx: f32 = 0;
        var ry: f32 = 0;
        if (self.options.anchor_px) |ap| {
            rx = ap.x;
            ry = ap.y;
        } else if (self.options.anchor) |anchor| {
            rx = @as(f32, @floatFromInt(anchor.x)) * cell_w;
            ry = @as(f32, @floatFromInt(anchor.y + anchor.height)) * cell_h + 4.0;
        } else {
            rx = @as(f32, @floatFromInt(self.options.x orelse 0)) * cell_w;
            ry = @as(f32, @floatFromInt(self.options.y orelse 0)) * cell_h;
        }
        root.gui_rect.x = std.math.clamp(rx, 4.0, @max(4.0, vp_w - root.gui_rect.w - 4.0));
        root.gui_rect.y = std.math.clamp(ry, 4.0, @max(4.0, vp_h - root.gui_rect.h - 4.0));

        var li: usize = 1;
        while (li < self.levels.items.len) : (li += 1) {
            const parent = &self.levels.items[li - 1];
            const child = &self.levels.items[li];
            const owner = child.owner_index orelse 0;
            var owner_y = parent.gui_rect.y + gui_menu_border + gui_menu_pad;
            if (owner >= parent.scroll_top) {
                var idx = parent.scroll_top;
                while (idx < owner and idx < parent.items.len) : (idx += 1) {
                    owner_y += guiItemHeight(&parent.items[idx]);
                }
            }
            var cx = parent.gui_rect.x + parent.gui_rect.w + 2.0;
            if (cx + child.gui_rect.w > vp_w - 4.0) {
                cx = @max(4.0, parent.gui_rect.x - child.gui_rect.w - 2.0);
            }
            const cy = std.math.clamp(owner_y - gui_menu_border - gui_menu_pad, 4.0, @max(4.0, vp_h - child.gui_rect.h - 4.0));
            child.gui_rect.x = cx;
            child.gui_rect.y = cy;
        }
    }

    fn appendLevelDomGui(
        self: *const ContextMenu,
        doc: *dom.Document,
        layer: *dom.Node,
        level: *const Level,
    ) !void {
        const rect = level.gui_rect;
        if (rect.w <= 0 or rect.h <= 0) return;
        const theme = self.options.theme;
        const chrome: f32 = (gui_menu_pad + gui_menu_border) * 2.0;
        const frame = try doc.createElement(.div);
        try frame.setTestId("context-menu");
        try frame.setStyle(.{
            .position = .absolute,
            .left = .{ .px = rect.x },
            .top = .{ .px = rect.y },
            .width = .{ .px = level.gui_inner_w },
            .height = .{ .px = @max(1.0, rect.h - chrome) },
            .padding = style.EdgeDecl.allPx(gui_menu_pad),
            .border = style.EdgeDecl.allPx(gui_menu_border),
            .border_style = .rounded,
            .border_color = gui_menu_border_col,
            .border_radius = style.CornerRadiiDecl.all(8),
            .box_shadow = .{
                .offset_y = 10.0,
                .blur_radius = 26.0,
                .color = .{ .r = 0, .g = 0, .b = 0, .a = 155 },
            },
            .display = .flex,
            .flex_direction = .column,
            .background = gui_menu_bg,
            .color = theme.foreground,
            .font_family = .system_ui,
            .font_size = 13.0,
            .line_height = .normal,
            .overflow = .hidden,
        });
        _ = try layer.appendChild(frame);

        var row_index: usize = 0;
        while (row_index < level.visible) : (row_index += 1) {
            const index = level.scroll_top + row_index;
            if (index >= level.items.len) break;
            try self.appendItemDomGui(doc, frame, level, &level.items[index], index);
        }
    }

    fn appendItemDomGui(
        self: *const ContextMenu,
        doc: *dom.Document,
        frame: *dom.Node,
        level: *const Level,
        item: *const Item,
        index: usize,
    ) !void {
        const theme = self.options.theme;
        if (item.type == .separator) {
            const sep_wrap = try doc.createElement(.div);
            try sep_wrap.setStyle(.{
                .display = .flex,
                .align_items = .center,
                .height = .{ .px = gui_sep_height },
                .flex_shrink = 0,
                .padding = .{ .top = 0, .right = 8, .bottom = 0, .left = 8, .unit = .px },
            });
            const line = try doc.createElement(.div);
            try line.setStyle(.{
                .width = .{ .percent = 100 },
                .height = .{ .px = 1.0 },
                .background = gui_menu_sep_col,
            });
            _ = try sep_wrap.appendChild(line);
            _ = try frame.appendChild(sep_wrap);
            return;
        }

        const selected = level.focused != null and level.focused.? == index;
        const enabled = item.enabled;
        const fg = if (!enabled)
            style.Color{ .r = 112, .g = 112, .b = 124 }
        else if (selected)
            style.Color{ .r = 255, .g = 255, .b = 255 }
        else
            style.Color{ .r = 232, .g = 232, .b = 240 };

        const row = try doc.createElement(.div);
        try row.setAttribute("role", "menuitem");
        try row.setStyle(.{
            .display = .flex,
            .flex_direction = .row,
            .align_items = .center,
            .height = .{ .px = gui_item_height },
            .flex_shrink = 0,
            .padding = .{ .top = 0, .right = 8, .bottom = 0, .left = 8, .unit = .px },
            .border_radius = style.CornerRadiiDecl.all(5),
            .background = if (selected and enabled) gui_menu_accent else null,
            .color = fg,
            .dim = !enabled,
            .pointer = if (enabled) .pointer else .default,
            .overflow = .hidden,
        });
        _ = try frame.appendChild(row);

        const indicator = try doc.createElement(.span);
        try indicator.setStyle(.{
            .width = .{ .px = 18.0 },
            .flex_shrink = 0,
            .white_space = .pre,
        });
        if (item.checked) {
            _ = try indicator.appendText(if (item.type == .radio) theme.radio_text else theme.check_text);
        }
        _ = try row.appendChild(indicator);

        const label = try doc.createElement(.span);
        try label.setStyle(.{
            .flex_grow = 1,
            .flex_shrink = 1,
            .white_space = .nowrap,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
        });
        if (item.label.len > 0) _ = try label.appendText(item.label);
        _ = try row.appendChild(label);

        if (item.accelerator.len > 0) {
            const accel = try doc.createElement(.span);
            try accel.setStyle(.{
                .margin = .{ .left = .{ .px = 16.0 } },
                .flex_shrink = 0,
                .white_space = .nowrap,
                .font_size = 12.0,
                .color = if (!enabled)
                    style.Color{ .r = 100, .g = 100, .b = 112 }
                else if (selected)
                    style.Color{ .r = 228, .g = 238, .b = 255 }
                else
                    style.Color{ .r = 148, .g = 148, .b = 164 },
            });
            _ = try accel.appendText(item.accelerator);
            _ = try row.appendChild(accel);
        }

        if (item.submenu.len > 0) {
            const arrow = try doc.createElement(.span);
            try arrow.setStyle(.{
                .margin = .{ .left = .{ .px = 10.0 } },
                .flex_shrink = 0,
                .white_space = .nowrap,
                .color = if (selected) style.Color{ .r = 255, .g = 255, .b = 255 } else style.Color{ .r = 152, .g = 152, .b = 168 },
            });
            _ = try arrow.appendText(theme.submenu_text);
            _ = try row.appendChild(arrow);
        }
    }

    fn appendLevelDom(
        self: *const ContextMenu,
        doc: *dom.Document,
        layer: *dom.Node,
        level: *const Level,
        cell_borders: bool,
    ) !void {
        const rect = level.rect;
        if (rect.width == 0 or rect.height == 0) return;
        if (rect.x >= doc.cols or rect.y >= doc.rows) return;
        if (rect.x + rect.width > doc.cols or rect.y + rect.height > doc.rows) return;

        const theme = self.options.theme;
        const frame = try doc.createElement(.div);
        try frame.setTestId("context-menu");
        try frame.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(rect.x) },
            .top = .{ .cells = @floatFromInt(rect.y) },
            .width = .{ .cells = @floatFromInt(level.inner_width) },
            .height = .{ .cells = @floatFromInt(level.visible) },
            .padding = if (cell_borders) style.EdgeDecl.all(border_cells) else null,
            .border = style.EdgeDecl.all(border_cells),
            .border_style = .rounded,
            .border_color = theme.border,
            .display = .flex,
            .flex_direction = .column,
            .background = theme.background,
            .color = theme.foreground,
            .overflow = .hidden,
        });
        _ = try layer.appendChild(frame);

        var row_index: usize = 0;
        while (row_index < level.visible) : (row_index += 1) {
            const index = level.scroll_top + row_index;
            if (index >= level.items.len) break;
            try self.appendItemDom(doc, frame, level, &level.items[index], index);
        }
    }

    fn appendItemDom(
        self: *const ContextMenu,
        doc: *dom.Document,
        frame: *dom.Node,
        level: *const Level,
        item: *const Item,
        index: usize,
    ) !void {
        const theme = self.options.theme;
        if (item.type == .separator) {
            const sep = try doc.createElement(.hr);
            try sep.setStyle(.{
                .height = .{ .cells = 1 },
                .flex_shrink = 0,
                .padding = .{ .left = 1, .right = 1 },
                .border_color = theme.separator,
            });
            _ = try frame.appendChild(sep);
            return;
        }

        const selected = level.focused != null and level.focused.? == index;
        const enabled = item.enabled;
        const fg = if (!enabled)
            theme.disabled
        else if (selected)
            theme.selection_foreground
        else
            theme.foreground;

        const row = try doc.createElement(.div);
        try row.setAttribute("role", "menuitem");
        const row_left_pad: usize = if (item.checked) left_padding else left_padding + check_width + check_gap;
        try row.setStyle(.{
            .display = .flex,
            .flex_direction = .row,
            .align_items = .center,
            .height = .{ .cells = 1 },
            .flex_shrink = 0,
            .padding = .{ .left = @floatFromInt(row_left_pad), .right = right_padding },
            .background = if (selected) theme.selection_background else null,
            .color = fg,
            .dim = !enabled,
            .pointer = if (enabled) .pointer else .default,
            .overflow = .hidden,
        });
        _ = try frame.appendChild(row);

        if (item.checked) {
            const indicator = try doc.createElement(.span);
            try indicator.setStyle(.{
                .width = .{ .cells = check_width + check_gap },
                .height = .{ .cells = 1 },
                .flex_shrink = 0,
                .white_space = .pre,
            });
            _ = try indicator.appendText(if (item.type == .radio) theme.radio_text else theme.check_text);
            _ = try row.appendChild(indicator);
        }

        const label = try doc.createElement(.span);
        try label.setStyle(.{
            .flex_grow = 1,
            .flex_shrink = 1,
            .height = .{ .cells = 1 },
            .white_space = .nowrap,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
        });
        if (item.label.len > 0) _ = try label.appendText(item.label);
        _ = try row.appendChild(label);

        const submenu = item.submenu.len > 0;
        const accelerator_width = textWidth(item.accelerator);
        const content_end = level.inner_width -| right_padding -| (if (submenu) @as(usize, 2) else 0);
        if (accelerator_width > 0 and content_end >= label_offset + 1 + accelerator_width) {
            const accel = try doc.createElement(.span);
            try accel.setStyle(.{
                .margin = .{ .left = .{ .cells = 1 } },
                .flex_shrink = 0,
                .height = .{ .cells = 1 },
                .white_space = .nowrap,
                .color = if (!enabled)
                    theme.disabled
                else if (selected)
                    theme.selection_foreground
                else
                    theme.accelerator,
                .dim = true,
            });
            _ = try accel.appendText(item.accelerator);
            _ = try row.appendChild(accel);
        }

        if (submenu) {
            const arrow = try doc.createElement(.span);
            try arrow.setStyle(.{
                .margin = .{ .left = .{ .cells = 1 } },
                .flex_shrink = 0,
                .height = .{ .cells = 1 },
                .white_space = .nowrap,
                .dim = true,
            });
            _ = try arrow.appendText(theme.submenu_text);
            _ = try row.appendChild(arrow);
        }
    }

    fn moveFocus(self: *ContextMenu, level_index: usize, forward: bool) bool {
        const level = &self.levels.items[level_index];
        if (level.items.len == 0) return false;

        const target = if (level.focused) |focused|
            nextFocusable(level.items, focused, forward)
        else if (forward)
            edgeFocusable(level.items, false)
        else
            edgeFocusable(level.items, true);
        const index = target orelse return false;
        self.setFocus(level_index, index);
        return true;
    }

    fn focusEdge(self: *ContextMenu, level_index: usize, last: bool) bool {
        const level = &self.levels.items[level_index];
        const index = edgeFocusable(level.items, last) orelse return false;
        self.setFocus(level_index, index);
        return true;
    }

    fn pageFocus(self: *ContextMenu, level_index: usize, forward: bool) void {
        const level = &self.levels.items[level_index];
        const step = @max(level.visible -| 1, 1);
        var count: usize = 0;
        while (count < step) : (count += 1) {
            if (!self.moveFocus(level_index, forward)) break;
        }
    }

    fn setFocus(self: *ContextMenu, level_index: usize, index: usize) void {
        if (level_index >= self.levels.items.len) return;
        const level = &self.levels.items[level_index];
        if (level.focused != null and level.focused.? == index) {
            level.reveal_focus = true;
            return;
        }
        level.focused = index;
        level.reveal_focus = true;
        if (self.levels.items.len > level_index + 1) {
            if (self.levels.items[level_index + 1].owner_index != index) {
                self.truncateLevels(level_index + 1);
            }
        }
        self.relayout();
    }

    fn openSubmenu(
        self: *ContextMenu,
        level_index: usize,
        owner_index: usize,
        select_first: bool,
    ) bool {
        if (level_index >= self.levels.items.len) return false;
        const level = &self.levels.items[level_index];
        if (owner_index >= level.items.len) return false;
        const owner = &level.items[owner_index];
        if (!owner.enabled or owner.type == .separator or owner.submenu.len == 0) return false;

        if (self.levels.items.len > level_index + 1) {
            if (self.levels.items[level_index + 1].owner_index == owner_index) {
                if (select_first) {
                    if (edgeFocusable(self.levels.items[level_index + 1].items, false)) |first| {
                        self.levels.items[level_index + 1].focused = first;
                        self.levels.items[level_index + 1].reveal_focus = true;
                    }
                }
                self.relayout();
                return true;
            }
            self.truncateLevels(level_index + 1);
        }

        const submenu = owner.submenu;
        var child = Level{ .items = submenu, .owner_index = owner_index };
        if (select_first) {
            child.focused = edgeFocusable(submenu, false);
            child.reveal_focus = true;
        } else {
            child.reveal_focus = false;
        }
        self.levels.append(self.allocator, child) catch return false;
        self.levels.items[level_index].focused = owner_index;
        self.levels.items[level_index].reveal_focus = true;
        self.relayout();
        return true;
    }

    fn truncateLevels(self: *ContextMenu, length: usize) void {
        if (self.levels.items.len > length) self.levels.items.len = length;
    }

    fn activateFocused(self: *ContextMenu, level_index: usize, mods: Event) Action {
        const level = &self.levels.items[level_index];
        const index = level.focused orelse return .none;
        if (index >= level.items.len) return .none;
        return self.activate(level_index, index, mods);
    }

    fn activate(self: *ContextMenu, level_index: usize, index: usize, mods: Event) Action {
        if (level_index >= self.levels.items.len) return .none;
        const item = &self.levels.items[level_index].items[index];
        if (!item.enabled or item.type == .separator) return .none;
        if (item.submenu.len > 0) {
            _ = self.openSubmenu(level_index, index, true);
            return .none;
        }

        const click = item.click;
        self.close();
        if (click) |handler| handler.callback(handler.context, mods);
        return .closed;
    }

    fn hover(self: *ContextMenu, x: usize, y: usize) void {
        const level_index = self.levelAt(x, y) orelse return;
        const index = self.itemAt(level_index, x, y) orelse return;
        if (!self.isFocusable(level_index, index)) return;
        self.setFocus(level_index, index);
        const item = &self.levels.items[level_index].items[index];
        if (item.submenu.len > 0) _ = self.openSubmenu(level_index, index, false);
    }

    fn hoverGui(self: *ContextMenu, px: f32, py: f32) void {
        const hit = self.hitItemGui(px, py) orelse return;
        if (!self.isFocusable(hit.level, hit.index)) return;
        self.setFocus(hit.level, hit.index);
        const item = &self.levels.items[hit.level].items[hit.index];
        if (item.submenu.len > 0) _ = self.openSubmenu(hit.level, hit.index, false);
    }

    fn mouseReleaseHit(self: *ContextMenu, hit: ?Hit, mods: Event) Action {
        const pressed = self.pressed;
        self.pressed = .none;

        if (pressed == .outside) {
            self.close();
            return .closed;
        }

        switch (pressed) {
            .item => |press| {
                if (hit) |current| {
                    if (current.level == press.level and current.index == press.index) {
                        return self.activateOrOpen(current.level, current.index, mods);
                    }
                }
                return .none;
            },
            .outside => unreachable,
            .none => {
                if (hit) |current| {
                    return self.activateOrOpen(current.level, current.index, mods);
                }
                self.close();
                return .closed;
            },
        }
    }

    fn activateOrOpen(self: *ContextMenu, level_index: usize, index: usize, mods: Event) Action {
        if (level_index >= self.levels.items.len) return .none;
        const item = &self.levels.items[level_index].items[index];
        if (!item.enabled or item.type == .separator) return .none;
        if (item.submenu.len > 0) {
            _ = self.openSubmenu(level_index, index, true);
            return .none;
        }
        return self.activate(level_index, index, mods);
    }

    fn wheel(self: *ContextMenu, mouse_event: *const event.MouseEvent) void {
        const level_index = self.levelAt(mouse_event.x, mouse_event.y) orelse return;
        const level = &self.levels.items[level_index];
        if (level.visible == 0) return;
        const max_top = level.items.len -| level.visible;
        const distance = @abs(mouse_event.delta_y);
        level.reveal_focus = false;
        level.scroll_top = @min(max_top, if (mouse_event.delta_y < 0) level.scroll_top -| distance else level.scroll_top +| distance);
        self.relayout();
    }

    const Hit = struct { level: usize, index: usize };

    fn hitItem(self: *ContextMenu, x: usize, y: usize) ?Hit {
        const level_index = self.levelAt(x, y) orelse return null;
        const index = self.itemAt(level_index, x, y) orelse return null;
        return .{ .level = level_index, .index = index };
    }

    fn hitItemGui(self: *const ContextMenu, px: f32, py: f32) ?Hit {
        const level_index = self.levelAtGui(px, py) orelse return null;
        const index = self.itemAtGui(level_index, px, py) orelse return null;
        return .{ .level = level_index, .index = index };
    }

    fn levelAtGui(self: *const ContextMenu, px: f32, py: f32) ?usize {
        var i = self.levels.items.len;
        while (i > 0) {
            i -= 1;
            if (self.levels.items[i].gui_rect.contains(px, py)) return i;
        }
        return null;
    }

    fn itemAtGui(self: *const ContextMenu, level_index: usize, px: f32, py: f32) ?usize {
        const level = &self.levels.items[level_index];
        const inner_x = level.gui_rect.x + gui_menu_border + gui_menu_pad;
        if (px < inner_x or px >= inner_x + level.gui_inner_w) return null;
        var y = level.gui_rect.y + gui_menu_border + gui_menu_pad;
        if (py < y) return null;
        var row_i: usize = 0;
        while (row_i < level.visible) : (row_i += 1) {
            const idx = level.scroll_top + row_i;
            if (idx >= level.items.len) break;
            const ih = guiItemHeight(&level.items[idx]);
            if (py >= y and py < y + ih) return idx;
            y += ih;
        }
        return null;
    }

    fn levelAt(self: *const ContextMenu, x: usize, y: usize) ?usize {
        var i = self.levels.items.len;
        while (i > 0) {
            i -= 1;
            if (self.levels.items[i].rect.contains(x, y)) return i;
        }
        return null;
    }

    fn itemAt(self: *const ContextMenu, level_index: usize, x: usize, y: usize) ?usize {
        const level = &self.levels.items[level_index];
        const inner_x = level.rect.x + border_cells;
        if (x < inner_x or x >= inner_x + level.inner_width) return null;
        const top = level.rect.y + border_cells;
        if (y < top) return null;
        const slot = y - top;
        if (slot >= level.visible) return null;
        const index = level.scroll_top + slot;
        if (index >= level.items.len) return null;
        return index;
    }

    fn isFocusable(self: *const ContextMenu, level_index: usize, index: usize) bool {
        if (level_index >= self.levels.items.len) return false;
        const level = &self.levels.items[level_index];
        if (index >= level.items.len) return false;
        const item = &level.items[index];
        return item.enabled and item.type != .separator;
    }
};

/// Mirrors the native `popup(items, options?, onHide?)` entry point. The
/// returned handle is the terminal host's menu window.
pub fn popup(
    allocator: Allocator,
    items: []const Item,
    options: Options,
    on_hide: ?OnHide,
) !*ContextMenu {
    const self = try allocator.create(ContextMenu);
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .arena = std.heap.ArenaAllocator.init(allocator),
        .options = options,
        .on_hide = on_hide,
    };
    errdefer self.arena.deinit();

    self.items = try copyItems(self.arena.allocator(), items);
    if (self.items.len == 0) return error.EmptyContextMenu;

    try self.levels.append(allocator, .{ .items = self.items });
    self.open = true;
    return self;
}

fn copyItems(arena: Allocator, source: []const Item) ![]const Item {
    var out: std.ArrayList(Item) = .empty;
    errdefer out.deinit(arena);

    for (source) |source_item| {
        if (!source_item.visible) continue;

        if (source_item.type == .separator) {
            if (out.items.len == 0) continue;
            if (out.items[out.items.len - 1].type == .separator) continue;
            try out.append(arena, .{ .type = .separator });
            continue;
        }

        var item = source_item;
        item.label = try arena.dupe(u8, source_item.label);
        item.accelerator = try arena.dupe(u8, source_item.accelerator);
        item.click = source_item.click;

        if (source_item.submenu.len > 0) {
            item.submenu = try copyItems(arena, source_item.submenu);
            if (item.submenu.len == 0) continue;
            item.type = .submenu;
        } else {
            if (source_item.type == .submenu) continue;
            item.submenu = &.{};
        }

        if (item.type == .separator) continue;
        try out.append(arena, item);
    }

    while (out.items.len > 0 and out.items[out.items.len - 1].type == .separator) {
        out.items.len -= 1;
    }
    return out.toOwnedSlice(arena);
}

fn eventFromMods(mods: event.Modifiers) Event {
    return .{
        .shift_key = mods.shift,
        .ctrl_key = mods.ctrl,
        .alt_key = mods.alt,
        .meta_key = mods.meta,
    };
}

fn nextFocusable(items: []const Item, from: usize, forward: bool) ?usize {
    if (items.len == 0) return null;
    var index = from;
    var count: usize = 0;
    while (count < items.len) : (count += 1) {
        index = if (forward)
            (index + 1) % items.len
        else if (index == 0)
            items.len - 1
        else
            index - 1;
        if (focusable(items[index])) return index;
    }
    return null;
}

fn edgeFocusable(items: []const Item, last: bool) ?usize {
    if (items.len == 0) return null;
    if (!last) {
        for (items, 0..) |item, index| {
            if (focusable(item)) return index;
        }
    } else {
        var i = items.len;
        while (i > 0) {
            i -= 1;
            if (focusable(items[i])) return i;
        }
    }
    return null;
}

fn focusable(item: Item) bool {
    return item.enabled and item.type != .separator;
}

fn itemNaturalWidth(item: *const Item) usize {
    if (item.type == .separator) return 0;
    var width = label_offset + textWidth(item.label) + right_padding;
    const accel_width = textWidth(item.accelerator);
    if (accel_width > 0) width += 1 + accel_width;
    if (item.submenu.len > 0) width += 2;
    return width;
}

fn textWidth(text: []const u8) usize {
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = dom.decodeAt(text, offset);
        if (decoded.len == 0) break;
        width += dom.defaultMeasureWidth(decoded.cp);
        offset += decoded.len;
    }
    return width;
}
