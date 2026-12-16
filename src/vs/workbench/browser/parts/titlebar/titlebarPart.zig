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
    action: ?*ui.Node = null,
    manage: ?*@import("../globalCompositeBar.zig").GlobalActivityActionViewItem = null,
    theme: ?*const ThemeColors = null,
    ui_window: ?*ui.Window = null,
    before_paint: ?ui.Window.BeforePaintRegistration = null,

    pub fn init(allocator: std.mem.Allocator) TitlebarPart {
        var base = Part.init(allocator, .titlebar, TitlebarPart);
        base.create_content_area = createContentArea;
        return .{ .base = base };
    }

    pub fn attachWindow(self: *TitlebarPart, win: ?*ui.Window) void {
        if (self.ui_window == win) return;
        if (self.before_paint) |reg| {
            self.before_paint = null;
            if (self.ui_window) |prev| prev.removeBeforePaint(reg);
        }
        self.ui_window = win;
        if (win) |target| {
            self.before_paint = target.addBeforePaint(.{
                .context = self,
                .run = beforePaint,
                .order = 60,
            }) catch null;
        }
    }

    pub fn setThemeColors(self: *TitlebarPart, palette: ?*const ThemeColors) void {
        self.theme = palette;
    }

    fn beforePaint(context: *anyopaque) anyerror!void {
        const self: *TitlebarPart = @ptrCast(@alignCast(context));
        try self.render(self.theme);
    }

    pub fn deinit(self: *TitlebarPart) void {
        self.attachWindow(null);
        self.base.deinit();
    }

    fn createContentArea(base: *Part, parent: *ui.Node) !*ui.Node {
        const self: *TitlebarPart = @fieldParentPtr("base", base);
        const doc = parent.ownerDocument();
        const root = try parent.appendChild(try doc.createElement(.div));
        const right = try root.appendChild(try doc.createElement(.div));
        self.action = try right.appendChild(try doc.createElement(.div));
        if (self.manage) |item| try item.render(self.action.?);
        self.action.?.setFocusable(self.visible);
        return root;
    }

    pub fn activityActionsEnabled(position: layout.ActivityBarPosition) bool {
        return position == .top or position == .bottom;
    }

    pub fn setVisible(self: *TitlebarPart, visible: bool) !void {
        if (visible == self.visible) return;
        self.visible = visible;
        if (self.action) |action| action.setFocusable(visible);
        try self.base.setVisible(visible);
    }

    pub fn manageRect(self: *const TitlebarPart) ui.Rect {
        const rect = self.base.bounds orelse return .{};
        if (!self.visible or rect.floatH() == 0) return .{};
        const width = @min(3, rect.floatW());
        return ui.Rect.fromFloats(rect.floatRight() - width, rect.floatY(), width, 1);
    }

    pub fn render(self: *TitlebarPart, palette: ?*const ThemeColors) !void {
        const action = self.manageRect();
        if (action.floatW() == 0) return;
        const icon = icons.codicon(Codicon.gear, "⚙");
        const glyph = if (palette) |p| p.icon(icon) else icon.fallback;
        const cp = ui.dom.decodeAt(glyph, 0).cp;
        const width = ui.dom.defaultMeasureWidth(cp);
        const rect = self.base.bounds.?;
        const root = self.base.content_area orelse return;
        const node = self.action.?;
        const bg = if (palette) |p| p.colorOr("titleBar.activeBackground", p.background) else null;
        try root.setStyle(.{
            .position = .absolute,
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .background = bg,
            .color = if (palette) |p| p.colorOr("titleBar.activeForeground", p.foreground) else null,
        });
        const hover = if (palette) |p| p.colorOver("toolbar.hoverBackground", .{ 90, 93, 94 }, bg.?) else ui.Color{ .r = 90, .g = 93, .b = 94 };
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatCast(action.floatX() - rect.floatX()) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatCast(action.floatW()) },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .pointer = .pointer,
        });
        try node.setHoverStyle(.{ .background = hover });
        var buf: [64]u8 = undefined;
        try node.setTextContent(if (width > action.w.snap()) "" else if (action.w.snap() >= width + 2) try std.fmt.bufPrint(&buf, " {s}", .{glyph}) else glyph);
    }
};
