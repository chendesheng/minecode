// Port of `src/vs/editor/contrib/floatingMenu/browser/floatingMenu.ts`.
// The terminal toolbar renders each primary menu entry in one cell row.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const ui = @import("ui");
const menus = @import("../../../../platform/actions/common/menuService.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const context = @import("../../../../platform/contextkey/common/contextkey.zig");
const Scoped = @import("../../../browser/editorExtensions.zig").EditorScopedContext;
const OverlayWidget = @import("../../../browser/observableCodeEditor.zig").OverlayWidget;
const css = @import("floatingMenu_css.zig");

pub const FloatingEditorToolbar = struct {
    pub const ID = "editor.contrib.floatingToolbar";
    editor: *Editor,
    widget: FloatingEditorToolbarWidget = .{},
    listeners: [3]?Subscription = @splat(null),
    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor };
        try self.widget.overlay.createOverlayWidget(editor, &self.widget);
        errdefer self.release();
        self.listeners[0] = try editor.on_did_change_contribution_services.listenSignal(self, bind);
        self.listeners[1] = try editor.on_did_change_model.listenSignal(self, bind);
        self.listeners[2] = try editor.on_will_dispose.listenSignal(self, unbind);
        try self.bind();
        return self;
    }
    fn unbind(self: *@This()) !void {
        try self.widget.detach();
    }
    fn bind(self: *@This()) !void {
        try self.unbind();
        const services = self.editor.contribution_services orelse return;
        try services.invokeFunction(attach, .{self});
    }
    fn attach(accessor: Accessor, self: *@This()) !void {
        const menu_service = accessor.get(menus.menu_service_id) catch return;
        const keys = accessor.get(context.context_key_service_id) catch return;
        self.widget.scope = .{ .editor = self.editor.interface(), .parent = keys.getContext() };
        const menu = try menu_service.createMenuWithOptions(self.editor.allocator, actions.menu_ids.EditorContent, self.widget.scope.interface(), .{ .should_forward_args = true });
        self.widget.menu = menu;
        self.widget.listener = try menu.onDidChange.listenSignal(&self.widget, FloatingEditorToolbarWidget.update);
        try self.widget.update();
    }
    fn release(self: *@This()) void {
        self.widget.detach() catch {};
        self.widget.overlay.dispose();
        for (self.listeners) |l| if (l) |sub| sub.dispose();
    }
    pub fn dispose(self: *@This()) void {
        self.release();
        self.editor.allocator.destroy(self);
    }
};

pub const FloatingEditorToolbarWidget = struct {
    pub const widget_id = "floating-menu-overlay-widget";
    pub const preference = @import("../../../browser/editorBrowser.zig").OverlayWidgetPositionPreference.bottom_right_corner;
    overlay: OverlayWidget = undefined,
    scope: Scoped = undefined,
    menu: ?*menus.Menu = null,
    listener: ?Subscription = null,
    count: usize = 0,
    fn detach(self: *@This()) !void {
        if (self.listener) |l| l.dispose();
        self.listener = null;
        if (self.menu) |m| {
            m.deinit();
            self.overlay.editor.allocator.destroy(m);
        }
        self.menu = null;
        self.count = 0;
        try self.overlay.setVisible(false);
    }
    fn update(self: *@This()) !void {
        self.count = 0;
        for (self.menu.?.getActions()) |group| for (group.actions) |action| {
            if (action.kind != .separator) self.count += 1;
        };
        try self.overlay.setVisible(self.count > 0);
    }
    pub fn width(self: *@This(), cols: usize) usize {
        var result: usize = 0;
        for ((self.menu orelse return 0).getActions()) |group| for (group.actions) |action| {
            if (action.kind == .separator) continue;
            result += 2 + ui.text.width(action.label());
            if (menus.MenuItemAction.from(action)) |item| if (item.keybindingLabel()) |key| {
                result += 3 + ui.text.width(key);
            };
        };
        return @min(cols, result);
    }
    fn click(ctx: ?*anyopaque, event: *ui.MouseEvent) void {
        if (event.button != .left) return;
        event.preventDefault();
        event.stopPropagation();
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        const id = (event.current_target orelse return).getAttribute("data-action") orelse return;
        for ((self.menu orelse return).getActions()) |group| for (group.actions) |action| {
            if (!action.enabled() or !std.mem.eql(u8, id, action.id())) continue;
            if (menus.MenuItemAction.from(action)) |item| if (self.overlay.editor.getModel()) |model| {
                const uri = model.uri();
                item.runWithArgument(.from(std.Uri, &uri)) catch {};
                return;
            };
            action.run(action.context, null) catch {};
            return;
        };
    }
    pub fn build(self: *@This(), doc: *ui.Document) !*ui.Node {
        const root = try doc.createElement(.div);
        try root.addClass(css.Class.floating_menu_overlay_widget);
        if (self.count == 1) try root.addClass(css.Class.single_button);
        var primary = true;
        for ((self.menu orelse return root).getActions()) |group| for (group.actions) |action| {
            if (action.kind == .separator) continue;
            const node = try doc.createElement(.div);
            try node.addClass(css.Class.action_label);
            if (primary) try node.addClass(css.Class.primary);
            primary = false;
            try node.setAttribute("data-action", action.id());
            try node.addEventListener(.{ .context = self, .mouse_down = click });
            const key = if (menus.MenuItemAction.from(action)) |item| item.keybindingLabel() else null;
            const label = try std.fmt.allocPrint(self.overlay.editor.allocator, " {s}{s}{s}{s} ", .{ action.label(), if (key != null) " (" else "", key orelse "", if (key != null) ")" else "" });
            defer self.overlay.editor.allocator.free(label);
            _ = try node.appendChild(try doc.createText(label));
            _ = try root.appendChild(node);
        };
        return root;
    }
};
