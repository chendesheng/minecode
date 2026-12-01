// Reusable modal message dialog for terminal hosts.
//
// A host supplies a message, a detail line and button labels. The dialog owns
// focus, layout, DOM construction and hit testing; it builds its nodes in the
// window overlay document (renderDom), which the host paints after the
// underlying content. The terminal lacks alpha, so four backdrop boxes with
// the `dim_backdrop` paint declaration dim the cells outside the dialog. The interaction rules
// follow the modal save-confirmation pattern used by VS Code's browser dialog:
//
// - the primary (first) button is focused when the dialog opens;
// - Tab / Shift-Tab / Left / Right / Up / Down wrap through the buttons;
// - Enter (or Space) activates the focused button, Escape cancels with the
//   cancel action (the host maps it to the last button);
// - a mouse press focuses a button and the matching release activates it; a
//   click elsewhere is consumed, not replayed to the host underneath.
//
// Layout uses the native macOS save-sheet shape: a centered warning dialog with
// the warning icon above the bold message, a detail line, and full-width
// buttons stacked vertically. On a terminal too short for that shape the buttons
// become one row and the icon/blank separators are dropped so the message,
// detail and actions still fit. The dialog dims every cell outside its
// rectangle; there is no shadow, border image or 1px styling.

const std = @import("std");
const Allocator = std.mem.Allocator;
const cell = @import("../render/cell.zig");
const dom = @import("../dom/dom.zig");
const events = @import("../dom/event.zig");
const style = @import("../style/style.zig");

const CellGrid = cell.CellGrid;
const PaintStyle = cell.PaintStyle;

const dialog_max_width: usize = 50;
const border_width: usize = 1;
const cell_border = @import("../render/cell_border.zig");
const horizontal_padding: usize = 2;
const vertical_padding: usize = 1;
const warning_glyph: u21 = 0x26A0; // ⚠
const ellipsis: u21 = 0x2026;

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

const background_paint = PaintStyle{
    .fg = cell.packColor(text_color),
    .bg = cell.packColor(dialog_background),
};
const message_paint = PaintStyle{
    .fg = cell.packColor(text_color),
    .bg = cell.packColor(dialog_background),
    .attrs = cell.Attr.bold,
};
const detail_paint = PaintStyle{
    .fg = cell.packColor(detail_color),
    .bg = cell.packColor(dialog_background),
};
const warning_paint = PaintStyle{
    .fg = cell.packColor(warning_color),
    .bg = cell.packColor(dialog_background),
    .attrs = cell.Attr.bold,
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
    doc: ?*dom.Document = null,
    root: ?*dom.Node = null,
    dirty: bool = true,
    visible: bool = false,
    built_cols: usize = 0,
    built_rows: usize = 0,
    built_cell_borders: bool = false,

    fn backgroundPaint(self: *const Dialog) PaintStyle {
        return .{ .fg = cell.packColor(self.theme.text), .bg = cell.packColor(self.theme.background) };
    }
    fn messagePaint(self: *const Dialog) PaintStyle {
        return .{ .fg = cell.packColor(self.theme.text), .bg = cell.packColor(self.theme.background), .attrs = cell.Attr.bold };
    }
    fn detailPaint(self: *const Dialog) PaintStyle {
        return .{ .fg = cell.packColor(self.theme.detail), .bg = cell.packColor(self.theme.background) };
    }
    fn warningPaint(self: *const Dialog) PaintStyle {
        return .{ .fg = cell.packColor(switch (self.severity) {
            .warning => self.theme.warning,
            .info => self.theme.information,
            .err => self.theme.err,
        }), .bg = cell.packColor(self.theme.background), .attrs = cell.Attr.bold };
    }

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
        const self = try allocator.create(Dialog);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .message = message_copy,
            .detail = detail_copy,
            .buttons = label_copies,
            .button_rects = rects,
            .button_count = labels.len,
            .focused = 0,
        };
        return self;
    }

    pub fn deinit(self: *Dialog) void {
        if (self.root) |root| {
            if (self.doc) |doc| doc.destroy(root);
        }
        self.root = null;
        self.doc = null;
        for (self.buttons[0..self.button_count]) |label| self.allocator.free(label);
        self.allocator.free(self.buttons);
        self.allocator.free(self.button_rects);
        self.allocator.free(self.message);
        self.allocator.free(self.detail);
        self.allocator.destroy(self);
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
    /// Valid after `render` has computed the button rectangles.
    pub fn pointerAt(self: *const Dialog, x: usize, y: usize) style.Pointer {
        return if (self.buttonAt(x, y) != null) .pointer else .default;
    }

    pub fn focusNext(self: *Dialog) void {
        if (self.button_count == 0) return;
        self.focused = (self.focused + 1) % self.button_count;
        self.dirty = true;
    }

    pub fn focusPrevious(self: *Dialog) void {
        if (self.button_count == 0) return;
        self.focused = if (self.focused == 0) self.button_count - 1 else self.focused - 1;
        self.dirty = true;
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
            .move => {
                self.hovered = self.buttonAt(event.x, event.y);
                self.dirty = true;
                return null;
            },
            .down => {
                self.pressed = if (event.button == .left) self.buttonAt(event.x, event.y) else null;
                if (self.pressed) |index| self.focused = index;
                self.dirty = true;
                return null;
            },
            .up => {
                const pressed = self.pressed;
                self.pressed = null;
                self.dirty = true;
                if (event.button != .left) return null;
                const index = pressed orelse return null;
                if (self.buttonAt(event.x, event.y) != index) return null;
                return index;
            },
            .click => {
                if (event.button != .left) return null;
                return self.buttonAt(event.x, event.y);
            },
            .wheel => return null,
        }
    }

    fn computeLayout(self: *const Dialog, cols: usize, rows: usize, frame_cells: usize) Layout {
        if (cols == 0 or rows == 0) return .{};

        const width = dialogWidth(cols);
        const content_width = contentWidth(width, frame_cells);
        const message_rows = @max(countWrappedLines(self.message, content_width), 1);
        const detail_rows = countWrappedLines(self.detail, content_width);
        const details = if (detail_rows > 0) 1 + detail_rows else 0;
        const vertical_height = 2 * frame_cells + 2 * vertical_padding +
            1 + message_rows + details + 1 + self.button_count;
        const compact_height = 2 * frame_cells + 2 * vertical_padding +
            message_rows + detail_rows + 1;

        var compact = false;
        var height = vertical_height;
        if (vertical_height > rows) {
            compact = true;
            height = compact_height;
        }
        height = @min(height, rows);

        return .{
            .x = (cols -| width) / 2,
            .y = (rows -| height) / 2,
            .width = width,
            .height = height,
            .content_width = content_width,
            .frame_cells = frame_cells,
            .message_rows = message_rows,
            .detail_rows = detail_rows,
            .compact = compact,
        };
    }

    /// Builds the modal as overlay DOM nodes. The host calls this each frame
    /// while the dialog is open; only a state or viewport change rebuilds the
    /// small subtree. `cell_borders` selects the native rounded border
    /// protocol instead of glyph corners.
    pub fn renderDom(self: *Dialog, doc: *dom.Document, cell_borders: bool) !void {
        const frame_cells: usize = if (cell_borders) 0 else border_width;
        const layout = self.computeLayout(doc.cols, doc.rows, frame_cells);
        self.layout = layout;
        @memset(self.button_rects, .{});
        if (layout.width == 0 or layout.height == 0) {
            if (self.root) |root| {
                if (self.visible) {
                    root.setStyle(.{ .display = .none });
                    self.visible = false;
                }
            }
            return;
        }
        if (self.doc != doc) {
            if (self.root) |root| {
                if (self.doc) |old| old.destroy(root);
            }
            self.root = null;
            self.doc = doc;
            self.dirty = true;
        }
        if (self.root == null) {
            const root = try doc.createElement(.div);
            root.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .percent = 100 },
            });
            const parent = doc.root orelse blk: {
                const document_root = try doc.createElement(.div);
                document_root.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = 0 },
                    .width = .{ .percent = 100 },
                    .height = .{ .percent = 100 },
                });
                doc.setRoot(document_root);
                break :blk document_root;
            };
            _ = try parent.appendChild(root);
            self.root = root;
            self.dirty = true;
        }
        if (doc.cols != self.built_cols or doc.rows != self.built_rows or
            cell_borders != self.built_cell_borders)
        {
            self.dirty = true;
        }
        const root = self.root.?;
        if (self.dirty) {
            doc.destroyChildren(root);
            try self.buildContent(doc, root, layout, cell_borders);
            self.dirty = false;
            self.built_cols = doc.cols;
            self.built_rows = doc.rows;
            self.built_cell_borders = cell_borders;
        }
        if (!self.visible) {
            root.setStyle(.{ .display = .block });
            self.visible = true;
        }
    }

    const ContentLayout = struct {
        icon_row: ?usize = null,
        message_row: usize = 0,
        message_visible: usize = 0,
        detail_row: ?usize = null,
        detail_visible: usize = 0,
        button_row: usize = 0,
    };

    fn computeContent(self: *const Dialog, layout: Layout) ContentLayout {
        _ = self;
        const content_bottom = layout.y + layout.height -| layout.frame_cells;
        var row = layout.y + layout.frame_cells + vertical_padding;
        var content = ContentLayout{};
        if (!layout.compact) {
            if (row < content_bottom) {
                content.icon_row = row;
                row += 1;
            }
        }
        const text_bottom = if (layout.compact) content_bottom -| 1 else content_bottom;
        content.message_row = row;
        content.message_visible = @min(layout.message_rows, text_bottom -| row);
        row += content.message_visible;
        if (content.message_visible < layout.message_rows) {
            content.button_row = text_bottom;
            return content;
        }
        if (layout.detail_rows > 0) {
            if (!layout.compact and row < content_bottom) row += 1;
            content.detail_row = row;
            content.detail_visible = @min(layout.detail_rows, text_bottom -| row);
            row += content.detail_visible;
            if (content.detail_visible < layout.detail_rows) {
                content.button_row = text_bottom;
                return content;
            }
        }
        if (!layout.compact and row < content_bottom) row += 1;
        content.button_row = row;
        return content;
    }

    fn buildContent(
        self: *Dialog,
        doc: *dom.Document,
        root: *dom.Node,
        layout: Layout,
        cell_borders: bool,
    ) !void {
        const content = self.computeContent(layout);
        self.layoutButtons(layout, content.button_row);

        try self.buildBackdrops(doc, root, layout);

        const frame = try doc.createElement(.div);
        frame.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(layout.x) },
            .top = .{ .cells = @floatFromInt(layout.y) },
            .width = .{ .cells = @floatFromInt(layout.width) },
            .height = .{ .cells = @floatFromInt(layout.height) },
            .background = self.theme.background,
            .overflow = .hidden,
        });
        if (cell_borders) {
            frame.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(layout.x) },
                .top = .{ .cells = @floatFromInt(layout.y) },
                .width = .{ .cells = @floatFromInt(layout.width) },
                .height = .{ .cells = @floatFromInt(layout.height) },
                .background = self.theme.background,
                .overflow = .hidden,
                .border = .all(1),
                .border_style = .rounded,
                .border_color = self.theme.border,
            });
        }
        _ = try root.appendChild(frame);

        if (!cell_borders) try buildGlyphFrame(doc, frame, layout.width, layout.height, self.theme.border);
        if (content.icon_row) |icon_row| {
            const glyph = switch (self.severity) {
                .warning => "⚠",
                .info => "ℹ",
                .err => "✖",
            };
            _ = try dialogTextSpan(doc, frame, self.innerX(layout), icon_row - layout.y, glyph, .{
                .color = self.warningColor(),
                .bold = true,
            });
        }

        const inner_x = self.innerX(layout);
        var message_row = content.message_row;
        var start: usize = 0;
        var line_index: usize = 0;
        while (start < self.message.len and line_index < content.message_visible) : (line_index += 1) {
            const line = wrapLine(self.message, start, layout.content_width);
            if (line.next <= start) break;
            if (line.text.len > 0) {
                _ = try dialogTextSpan(doc, frame, inner_x, message_row - layout.y, line.text, .{
                    .color = self.theme.text,
                    .bold = true,
                });
            }
            message_row += 1;
            start = line.next;
        }

        if (content.detail_row) |detail_row| {
            var row = detail_row;
            start = 0;
            line_index = 0;
            while (start < self.detail.len and line_index < content.detail_visible) : (line_index += 1) {
                const line = wrapLine(self.detail, start, layout.content_width);
                if (line.next <= start) break;
                if (line.text.len > 0) {
                    _ = try dialogTextSpan(doc, frame, inner_x, row - layout.y, line.text, .{
                        .color = self.theme.detail,
                    });
                }
                row += 1;
                start = line.next;
            }
        }

        for (self.button_rects[0..self.button_count], 0..) |rect, index| {
            if (rect.width == 0 or rect.height == 0) continue;
            try self.buildButton(doc, frame, layout, rect, index);
        }
    }

    fn buildBackdrops(self: *Dialog, doc: *dom.Document, root: *dom.Node, layout: Layout) !void {
        _ = self;
        const rows = doc.rows;
        const cols = doc.cols;
        const shade: style.Style = .{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(cols) },
            .height = .{ .cells = @floatFromInt(rows) },
            .dim_backdrop = true,
        };
        const regions = [_]struct { x: usize, y: usize, w: usize, h: usize }{
            .{ .x = 0, .y = 0, .w = cols, .h = layout.y },
            .{ .x = 0, .y = layout.y + layout.height, .w = cols, .h = rows -| (layout.y + layout.height) },
            .{ .x = 0, .y = layout.y, .w = layout.x, .h = layout.height },
            .{ .x = layout.x + layout.width, .y = layout.y, .w = cols -| (layout.x + layout.width), .h = layout.height },
        };
        for (regions) |region| {
            if (region.w == 0 or region.h == 0) continue;
            var region_style = shade;
            region_style.left = .{ .cells = @floatFromInt(region.x) };
            region_style.top = .{ .cells = @floatFromInt(region.y) };
            region_style.width = .{ .cells = @floatFromInt(region.w) };
            region_style.height = .{ .cells = @floatFromInt(region.h) };
            const node = try doc.createElement(.div);
            node.setStyle(region_style);
            _ = try root.appendChild(node);
        }
    }

    fn buildButton(self: *Dialog, doc: *dom.Document, frame: *dom.Node, layout: Layout, rect: ButtonRect, index: usize) !void {
        const primary = index == 0;
        const focused = index == self.focused;
        const hovered = self.hovered != null and self.hovered.? == index;
        var background = if (primary) self.theme.primary_background else self.theme.secondary_background;
        if (hovered or focused) {
            background = if (primary) self.theme.primary_focused_background else self.theme.secondary_focused_background;
        }
        const button = try doc.createElement(.div);
        button.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(rect.x -| layout.x) },
            .top = .{ .cells = @floatFromInt(rect.y -| layout.y) },
            .width = .{ .cells = @floatFromInt(rect.width) },
            .height = .{ .cells = @floatFromInt(rect.height) },
            .background = background,
            .overflow = .hidden,
        });
        _ = try frame.appendChild(button);

        const available = rect.width -| 2;
        if (available == 0) return;
        var visible: []const u8 = self.buttons[index];
        var truncated = false;
        if (textWidth(visible) > available) {
            if (available <= 1) {
                visible = visible[0..0];
            } else {
                visible = truncateLabel(visible, available - 1);
            }
            truncated = true;
        }
        const label_width = textWidth(visible) + if (truncated) @as(usize, 1) else 0;
        const start = (rect.width -| label_width) / 2;
        _ = try dialogTextSpan(doc, button, start, 0, visible, .{
            .color = if (primary) self.theme.primary_foreground else self.theme.secondary_foreground,
            .bold = focused,
        });
        if (truncated) {
            _ = try dialogTextSpan(doc, button, start + textWidth(visible), 0, "…", .{
                .color = if (primary) self.theme.primary_foreground else self.theme.secondary_foreground,
                .bold = focused,
            });
        }
    }

    fn innerX(self: *const Dialog, layout: Layout) usize {
        _ = self;
        return layout.frame_cells + horizontal_padding;
    }

    fn warningColor(self: *const Dialog) style.Color {
        return switch (self.severity) {
            .warning => self.theme.warning,
            .info => self.theme.information,
            .err => self.theme.err,
        };
    }

    /// Computes the button rectangles without painting, matching the vertical
    /// or compact one-row shape. `buttonAt`/`pointerAt` stay valid after
    /// `renderDom`.
    fn layoutButtons(self: *Dialog, layout: Layout, row: usize) void {
        const content_bottom = layout.y + layout.height -| layout.frame_cells;
        if (row >= content_bottom) return;
        if (layout.compact) {
            const count = @min(self.button_count, @max(1, (layout.content_width + 1) / 4));
            const start = @min((self.focused / count) * count, self.button_count - count);
            const labels = self.buttons[start..][0..count];
            const gaps = count - 1;
            var natural_total = gaps;
            for (labels) |label| natural_total += textWidth(label) + 2;
            const usable = layout.content_width -| gaps;
            const total = @min(natural_total, layout.content_width);
            const inner_x = layout.x + layout.frame_cells + horizontal_padding;
            var col = inner_x + (layout.content_width -| total) / 2;
            for (labels, start..) |label, index| {
                const width = if (natural_total <= layout.content_width)
                    textWidth(label) + 2
                else
                    usable / count + @as(usize, @intFromBool(index - start < usable % count));
                if (width == 0) continue;
                self.button_rects[index] = .{ .x = col, .y = row, .width = width, .height = 1 };
                col += width + 1;
            }
            return;
        }
        const inner_x = layout.x + layout.frame_cells + horizontal_padding;
        for (0..self.button_count) |index| {
            const y = row + index;
            if (y >= content_bottom) break;
            self.button_rects[index] = .{
                .x = inner_x,
                .y = y,
                .width = layout.content_width,
                .height = 1,
            };
        }
    }

    fn buttonAt(self: *const Dialog, x: usize, y: usize) ?usize {
        for (self.button_rects[0..self.button_count], 0..) |rect, index| {
            if (rect.width == 0 or rect.height == 0) continue;
            if (x >= rect.x and x < rect.x + rect.width and y == rect.y) return index;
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

fn countWrappedLines(text: []const u8, width: usize) usize {
    var lines: usize = 0;
    var start: usize = 0;
    while (start < text.len) {
        const line = wrapLine(text, start, width);
        if (line.next <= start) break;
        lines += 1;
        start = line.next;
    }
    return lines;
}

const WrappedLine = struct {
    text: []const u8,
    next: usize,
};

fn wrapLine(text: []const u8, start: usize, width: usize) WrappedLine {
    const line_width = @max(width, 1);

    // Skip leading whitespace so a break at a space does not produce an empty
    // line on the next row. A newline still produces its own (empty) row.
    var line_start = start;
    while (line_start < text.len) {
        const decoded = dom.decodeAt(text, line_start);
        if (decoded.len == 0) break;
        if (decoded.cp == '\n') break;
        if (isWhitespace(decoded.cp)) {
            line_start += decoded.len;
            continue;
        }
        break;
    }

    var offset = line_start;
    var cells: usize = 0;
    var last_break: ?usize = null;
    while (offset < text.len) {
        const decoded = dom.decodeAt(text, offset);
        if (decoded.len == 0) break;
        if (decoded.cp == '\n') {
            return .{
                .text = trimRight(text[line_start..offset]),
                .next = offset + decoded.len,
            };
        }

        const char_width = dom.defaultMeasureWidth(decoded.cp);
        if (cells + char_width > line_width) {
            if (last_break) |break_at| {
                if (break_at > line_start) {
                    return .{
                        .text = trimRight(text[line_start..break_at]),
                        .next = skipWhitespace(text, break_at),
                    };
                }
            }
            if (cells == 0) {
                // A cell wider than the content area still has to advance or
                // the renderer would loop on the same character forever.
                return .{
                    .text = text[line_start .. offset + decoded.len],
                    .next = offset + decoded.len,
                };
            }
            return .{
                .text = trimRight(text[line_start..offset]),
                .next = offset,
            };
        }

        if (isWhitespace(decoded.cp)) last_break = offset;
        cells += char_width;
        offset += decoded.len;
    }

    return .{
        .text = trimRight(text[line_start..text.len]),
        .next = text.len,
    };
}

fn skipWhitespace(text: []const u8, start: usize) usize {
    var offset = start;
    while (offset < text.len) {
        const decoded = dom.decodeAt(text, offset);
        if (decoded.len == 0 or decoded.cp == '\n' or !isWhitespace(decoded.cp)) break;
        offset += decoded.len;
    }
    return offset;
}

fn trimRight(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0) {
        const ch = text[end - 1];
        if (ch != ' ' and ch != '\t' and ch != '\r') break;
        end -= 1;
    }
    return text[0..end];
}

fn isWhitespace(cp: u21) bool {
    return cp == ' ' or cp == '\t' or cp == '\r';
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

fn truncateLabel(label: []const u8, max_cells: usize) []const u8 {
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < label.len) {
        const decoded = dom.decodeAt(label, offset);
        if (decoded.len == 0) break;
        const char_width = dom.defaultMeasureWidth(decoded.cp);
        if (width + char_width > max_cells) break;
        width += char_width;
        offset += decoded.len;
    }
    return label[0..offset];
}

const SpanText = struct {
    color: style.Color,
    bold: bool = false,
};

fn dialogTextSpan(
    doc: *dom.Document,
    parent: *dom.Node,
    left: usize,
    top: usize,
    value: []const u8,
    paint: SpanText,
) !*dom.Node {
    const span = try doc.createElement(.span);
    span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .height = .{ .cells = 1 },
        .white_space = .nowrap,
        .overflow = .hidden,
    });
    const text = try doc.createText(value);
    text.setStyle(.{
        .color = paint.color,
        .bold = paint.bold,
    });
    _ = try span.appendChild(text);
    _ = try parent.appendChild(span);
    return span;
}

fn buildGlyphFrame(doc: *dom.Document, frame: *dom.Node, width: usize, height: usize, color: style.Color) !void {
    if (width < 2 or height < 2) return;
    const allocator = doc.arena.allocator();
    var top: std.ArrayList(u8) = .empty;
    defer top.deinit(allocator);
    try top.appendSlice(allocator, "╭");
    var index: usize = 0;
    while (index < width - 2) : (index += 1) try top.appendSlice(allocator, "─");
    try top.appendSlice(allocator, "╮");
    var bottom: std.ArrayList(u8) = .empty;
    defer bottom.deinit(allocator);
    try bottom.appendSlice(allocator, "╰");
    index = 0;
    while (index < width - 2) : (index += 1) try bottom.appendSlice(allocator, "─");
    try bottom.appendSlice(allocator, "╯");
    _ = try dialogTextSpan(doc, frame, 0, 0, top.items, .{ .color = color });
    _ = try dialogTextSpan(doc, frame, 0, height - 1, bottom.items, .{ .color = color });
    if (height > 2) {
        for (1..height - 1) |row| {
            _ = try dialogTextSpan(doc, frame, 0, row, "│", .{ .color = color });
            _ = try dialogTextSpan(doc, frame, width - 1, row, "│", .{ .color = color });
        }
    }
}
