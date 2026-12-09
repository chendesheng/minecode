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
    /// The pointer is over the Manage action. The terminal paints this part
    /// directly, so the workbench forwards pointer motion here instead of
    /// relying on the DOM hover chain.
    hovered: bool = false,

    pub fn init(allocator: std.mem.Allocator) TitlebarPart {
        return .{ .base = Part.init(allocator, .titlebar, TitlebarPart) };
    }

    pub fn activityActionsEnabled(position: layout.ActivityBarPosition) bool {
        return position == .top or position == .bottom;
    }

    pub fn setVisible(self: *TitlebarPart, visible: bool) !void {
        if (visible == self.visible) return;
        self.visible = visible;
        if (!visible) self.hovered = false;
        try self.base.setVisible(visible);
    }

    pub fn manageRect(self: *const TitlebarPart) ui.Rect {
        const rect = self.base.bounds orelse return .{};
        if (!self.visible or rect.floatH() == 0) return .{};
        const width = @min(3, rect.floatW());
        return ui.Rect.fromFloats(rect.floatRight() - width, rect.floatY(), width, 1);
    }

    pub fn setHovered(self: *TitlebarPart, hovered: bool) void {
        self.hovered = hovered;
    }

    pub fn paint(self: *const TitlebarPart, grid: *ui.CellGrid, palette: ?*const ThemeColors) void {
        const action = self.manageRect();
        if (action.floatW() == 0) return;
        const icon = icons.codicon(Codicon.gear, "⚙");
        const glyph = if (palette) |p| p.icon(icon) else icon.fallback;
        const cp = ui.dom.decodeAt(glyph, 0).cp;
        const width = ui.dom.defaultMeasureWidth(cp);
        const rect = self.base.bounds.?;
        const style: ui.cell.PaintStyle = if (palette) |p| .{
            .fg = ui.cell.packColor(p.colorOr("titleBar.activeForeground", p.foreground)),
            .bg = ui.cell.packColor(p.colorOr("titleBar.activeBackground", p.background)),
        } else .{};
        grid.fillLayoutRect(rect, style);
        // `toolbar.hoverBackground` is the generic rule for horizontal
        // workbench action bars (`workbench/browser/media/style.css`), which
        // is what the title-bar Manage action is. It is translucent, so it
        // composites over the title-bar background rather than the editor
        // background.
        const action_style: ui.cell.PaintStyle = if (self.hovered) .{
            .fg = style.fg,
            .bg = ui.cell.packColor(if (palette) |p|
                p.colorOver(
                    "toolbar.hoverBackground",
                    .{ 90, 93, 94 },
                    p.colorOr("titleBar.activeBackground", p.background),
                )
            else
                .{ .r = 90, .g = 93, .b = 94 }),
        } else style;
        if (self.hovered) grid.fillLayoutRect(action, action_style);
        if (width <= action.w.snap()) grid.putCodepoint(action.x.snap() + (action.w.snap() - width) / 2, action.y.snap(), cp, width, action_style);
    }
};
