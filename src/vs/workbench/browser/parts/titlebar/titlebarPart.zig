// Port of the global activity toolbar in
// `src/vs/workbench/browser/parts/titlebar/titlebarPart.ts`.
// The terminal host owns the native window title and decorations. A one-cell
// toolbar exposes Manage in the main window when the rail moves into the sidebar.
const std = @import("std");
const ui = @import("ui");
const Part = @import("../../part.zig").Part;
const ThemeColors = @import("../../themeColors.zig").ThemeColors;
const layout = @import("../../../services/layout/browser/layoutService.zig");
const icons = @import("../../../../platform/theme/common/iconPresentation.zig");
const Codicon = @import("../../../../base/common/codicons.zig").Codicon;

pub const TitlebarPart = struct {
    base: Part,
    visible: bool = false,

    pub fn init(allocator: std.mem.Allocator) TitlebarPart {
        return .{ .base = Part.init(allocator, .titlebar, TitlebarPart) };
    }

    pub fn activityActionsEnabled(position: layout.ActivityBarPosition) bool {
        return position == .top or position == .bottom;
    }

    pub fn setVisible(self: *TitlebarPart, visible: bool) !void {
        if (visible == self.visible) return;
        self.visible = visible;
        try self.base.setVisible(visible);
    }

    pub fn manageRect(self: *const TitlebarPart) ui.Rect {
        const rect = self.base.bounds orelse return .{};
        if (!self.visible or rect.h == 0) return .{};
        const width = @min(3, rect.w);
        return .{ .x = rect.right() - width, .y = rect.y, .w = width, .h = 1 };
    }

    pub fn paint(self: *const TitlebarPart, grid: *ui.CellGrid, palette: ?*const ThemeColors) void {
        const action = self.manageRect();
        if (action.w == 0) return;
        const icon = icons.codicon(Codicon.gear, "⚙");
        const glyph = if (palette) |p| p.icon(icon) else icon.fallback;
        const cp = ui.dom.decodeAt(glyph, 0).cp;
        const width = ui.dom.defaultMeasureWidth(cp);
        const rect = self.base.bounds.?;
        const style: ui.cell.PaintStyle = if (palette) |p| .{
            .fg = ui.cell.packColor(p.colorOr("titleBar.activeForeground", p.foreground)),
            .bg = ui.cell.packColor(p.colorOr("titleBar.activeBackground", p.background)),
        } else .{};
        grid.fillRect(rect.x, rect.y, rect.w, rect.h, style);
        if (width <= ui.cell.snap(action.w)) grid.putCodepoint(ui.cell.snap(action.x) + (ui.cell.snap(action.w) - width) / 2, ui.cell.snap(action.y), cp, width, style);
    }
};
