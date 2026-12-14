// Port of src/vs/editor/contrib/unicodeHighlighter/browser/bannerController.ts.
// A terminal overlay holds the message, action and close button on one row.
const ui = @import("ui");
const css = @import("bannerController_css.zig");
const OverlayWidget = @import("../../../browser/observableCodeEditor.zig").OverlayWidget;
pub const BannerController = struct {
    pub const widget_id = "unicodeHighlightBanner";
    overlay: OverlayWidget = undefined,
    closed: bool = false,
    message: []const u8 = "",
    key: []const u8 = "",
    pub fn show(self: *@This(), message: []const u8, key: []const u8) !void {
        if (self.closed) return;
        self.message = message;
        self.key = key;
        try self.overlay.setVisible(true);
    }
    pub fn hide(self: *@This()) !void {
        try self.overlay.setVisible(false);
    }
    pub fn width(_: *@This(), cols: usize) usize {
        return cols;
    }
    pub fn build(self: *@This(), doc: *ui.Document) !*ui.Node {
        const root = try doc.createElement(.div);
        try root.addClass(css.Class.editor_banner);
        inline for (.{ " × ", " Disable highlighting " }) |label| {
            const button = try doc.createElement(.div);
            try button.addClass(css.Class.action);
            try button.setAttribute("data-action", if (label.len < 6) "close" else "disable");
            try button.addEventListener(.{ .context = self, .mouse_down = click });
            _ = try button.appendChild(try doc.createText(label));
            _ = try root.appendChild(button);
        }
        _ = try root.appendChild(try doc.createText(self.message));
        return root;
    }
    fn click(ctx: ?*anyopaque, ev: *ui.MouseEvent) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        const action = (ev.current_target orelse return).getAttribute("data-action") orelse return;
        ev.preventDefault();
        ev.stopPropagation();
        if (@import("std").mem.eql(u8, action, "close")) self.closed = true else {
            const services = self.overlay.editor.contribution_services orelse return;
            services.invokeFunction(disable, .{self.key}) catch return;
        }
        self.hide() catch {};
    }
    fn disable(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, key: []const u8) !void {
        const config = @import("../../../../platform/configuration/common/configuration.zig");
        const service = try accessor.get(config.configuration_service_id);
        try service.updateValue(key, .{ .bool = false }, .USER);
    }
};
