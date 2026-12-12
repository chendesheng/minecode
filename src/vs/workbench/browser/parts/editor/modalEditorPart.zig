// Port of src/vs/workbench/browser/parts/editor/modalEditorPart.ts.
// One registered group floats above the main grid. The terminal uses a
// one-row title and cell edges instead of CSS shadows and pixel sashes.
// Pixel constraints are expressed in 8 x 16 editor character cells.
const std = @import("std");
const ui = @import("ui");
const css = @import("media/modalEditorPart_css.zig");
const ThemeColors = @import("../../themeColors.zig").ThemeColors;

pub const Action = enum { content, consume, close, maximize, move_to_main };

pub fn ModalEditorPart(comptime GroupView: type) type {
    return struct {
        const Self = @This();
        pub const Bounds = struct { x: usize, y: usize, width: usize, height: usize };
        view: ?*GroupView = null,
        header: ?struct { root: *ui.Node, label: *ui.Node, actions: *ui.Node } = null,
        parent: ?*ui.Node = null,
        available: Bounds = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
        bounds: Bounds = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
        custom: ?Bounds = null,
        maximized: bool = false,
        use_modal_for_all: bool = false,
        drag: ?struct { x: usize, y: usize, bounds: Bounds, left: bool, right: bool, bottom: bool } = null,

        pub fn detach(self: *Self) void {
            if (self.header) |header| header.root.remove();
            self.header = null;
            self.view = null;
            self.drag = null;
        }

        pub fn layoutContainer(self: *Self, parent: ?*ui.Node, width: usize, height: usize, top: usize) void {
            self.parent = parent;
            self.available = .{ .x = 0, .y = top, .width = width, .height = height -| top };
            self.layout();
        }

        pub fn toggleMaximized(self: *Self) void {
            self.maximized = !self.maximized;
            self.drag = null;
            self.layout();
        }

        pub fn layout(self: *Self) void {
            const view = self.view orelse return;
            const a = self.available;
            const custom = if (self.maximized) null else self.custom;
            const w = if (self.maximized) a.width -| 2 else if (custom) |b| @min(a.width, b.width) else @min(a.width, std.math.clamp((a.width * 4 + 2) / 5, 50, 175));
            const h = if (self.maximized) a.height -| 1 else if (custom) |b| @min(a.height, b.height) else @min(a.height, std.math.clamp((a.height * 4 + 2) / 5, 19, 56));
            const x = if (custom) |b| @min(b.x, a.width - w) else (a.width - w) / 2;
            const y = if (custom) |b| std.math.clamp(b.y, a.y, a.y + a.height - h) else @max(a.y, (a.y + a.height - h) / 2);
            self.bounds = .{ .x = x, .y = y, .width = w, .height = h };
            view.rect = ui.Rect.fromFloats(@floatFromInt(x + 1), @floatFromInt(y + 1), @floatFromInt(w -| 2), @floatFromInt(h -| 2));
            view.updatePartOptions(if (self.use_modal_for_all and view.tabs.items.len > 1) .multiple else .none, false);
            view.layout();
        }

        pub fn handleMouse(self: *Self, event: *const ui.MouseEvent) Action {
            const x = event.x;
            const y = event.y;
            if (self.drag) |drag| {
                if (event.kind == .up or event.kind == .down) self.drag = null;
                if (event.kind == .move) {
                    var b = drag.bounds;
                    if (drag.left) {
                        const right = b.x + b.width;
                        b.x = @min(x, right -| 50);
                        b.width = right - b.x;
                    }
                    if (drag.right) b.width = @min(self.available.width -| b.x, @max(50, x + 1 -| b.x));
                    if (drag.bottom) b.height = @min(self.available.y + self.available.height -| b.y, @max(19, y + 1 -| b.y));
                    if (!drag.left and !drag.right and !drag.bottom) {
                        b.x = b.x + x -| drag.x;
                        b.y = b.y + y -| drag.y;
                    }
                    self.custom = b;
                    self.layout();
                    return .consume;
                }
                if (event.kind == .up) return .consume;
            }
            const b = self.bounds;
            if (x < b.x or y < b.y or x >= b.x + b.width or y >= b.y + b.height)
                return if (event.kind == .down) .close else .consume;
            const left = x == b.x;
            const right = x + 1 == b.x + b.width;
            const bottom = y + 1 == b.y + b.height;
            if (y == b.y) {
                if (event.kind == .down and b.width >= 12) {
                    const offset = b.x + b.width - x;
                    if (offset <= 3) return .close;
                    if (offset <= 6) return .maximize;
                    if (offset <= 9) return .move_to_main;
                }
                if (event.kind == .dblclick) return .maximize;
            } else if (!left and !right and !bottom) return .content;
            if (event.kind == .down and !self.maximized) self.drag = .{ .x = x, .y = y, .bounds = b, .left = left, .right = right, .bottom = bottom };
            return .consume;
        }

        fn renderHeader(self: *Self, window: *ui.Window, grid: *ui.CellGrid, fg: ui.Color, bg: ui.Color) !void {
            const view = self.view orelse return;
            const b = self.bounds;
            if (self.header == null) {
                const doc = window.document();
                const root = try doc.createElement(.div);
                errdefer root.remove();
                try root.addClass(css.Class.modal_editor_header);
                _ = try self.parent.?.appendChild(root);
                const label = try root.appendChild(try doc.createElement(.div));
                try label.addClass(css.Class.modal_editor_title);
                const actions = try root.appendChild(try doc.createElement(.div));
                try actions.addClass(css.Class.modal_editor_action_container);
                self.header = .{ .root = root, .label = label, .actions = actions };
            }
            const header = self.header.?;
            try header.root.setStyle(.{
                .left = .{ .cells = @floatFromInt(b.x) },
                .top = .{ .cells = @floatFromInt(b.y) },
                .width = .{ .cells = @floatFromInt(b.width) },
                .color = fg,
                .background = bg,
            });
            try header.label.setStyle(.{ .width = .{ .cells = @floatFromInt(b.width -| 12) } });
            try header.label.setTextContent(if (view.activeTab()) |tab| tab.input.getName() else "");
            try header.actions.setStyle(.{ .left = .{ .cells = @floatFromInt(b.width -| 9) } });
            try header.actions.setTextContent(if (self.maximized) " ↗  ▣  × " else " ↗  □  × ");
            try window.paintElementInto(header.root, grid);
        }

        pub fn paint(self: *Self, window: *ui.Window, grid: *ui.CellGrid, palette: ?*const ThemeColors) !void {
            const b = self.bounds;
            if (b.width < 2 or b.height < 2) return;
            const fg = if (palette) |p| p.color("titleBar.activeForeground", .{ 220, 220, 220 }) else ui.Color{ .r = 220, .g = 220, .b = 220 };
            const bg = if (palette) |p| p.colorOr("titleBar.activeBackground", p.background) else ui.Color{ .r = 38, .g = 38, .b = 40 };
            const border = if (palette) |p| p.colorOr("editorWidget.border", p.colorOr("contrastBorder", fg)) else fg;
            const style = ui.cell.PaintStyle{ .fg = ui.cell.packColor(fg), .bg = ui.cell.packColor(bg) };
            const edge = ui.cell.PaintStyle{ .fg = ui.cell.packColor(border), .bg = style.bg };
            grid.text_cursor = null;
            // Composite the 50% black scrim over the existing workbench.
            for (grid.fg, grid.bg, grid.attrs) |*foreground, *background, *attr| {
                if (foreground.* != 0) foreground.* = darken(foreground.*) else attr.* |= ui.cell.Attr.dim;
                if (background.* != 0) background.* = darken(background.*);
            }
            grid.clearLayoutBordersRect(ui.Rect.fromFloats(@floatFromInt(b.x), @floatFromInt(b.y), @floatFromInt(b.width), @floatFromInt(b.height)));
            grid.fillRect(@floatFromInt(b.x), @floatFromInt(b.y), @floatFromInt(b.width), @floatFromInt(b.height), style);
            const right = b.x + b.width - 1;
            const bottom = b.y + b.height - 1;
            for (b.y + 1..bottom) |row| {
                grid.putCodepoint(b.x, row, '│', 1, edge);
                grid.putCodepoint(right, row, '│', 1, edge);
            }
            for (b.x + 1..right) |col| grid.putCodepoint(col, bottom, '─', 1, edge);
            grid.putCodepoint(b.x, bottom, '╰', 1, edge);
            grid.putCodepoint(right, bottom, '╯', 1, edge);
            if (b.width < 12) return;
            try self.renderHeader(window, grid, fg, bg);
        }

        fn darken(packed_color: u32) u32 {
            const c = ui.cell.unpackColor(packed_color);
            return ui.cell.packColor(.{ .r = c.r / 2, .g = c.g / 2, .b = c.b / 2 });
        }
    };
}
