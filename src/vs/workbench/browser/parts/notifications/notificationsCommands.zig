// Port of `src/vs/workbench/browser/parts/notifications/notificationsCommands.ts`.
// Terminal adaptation: the center and toasts share a focusable DOM list
// with cell-based navigation. Notification actions resolve the controller through
// the instantiation service instead of the workbench shell.
const std = @import("std");
const ui = @import("ui");
const layout = @import("../../../services/layout/browser/layoutService.zig");
const Dimension = @import("../../../../platform/layout/browser/layoutService.zig").Dimension;
const opener = @import("../../../../platform/opener/common/opener.zig");
const editor_groups = @import("../../../services/editor/common/editorGroupsService.zig");
const model = @import("../../../common/notifications.zig");
const Service = @import("../../../services/notification/common/notificationService.zig").NotificationService;
const Statusbar = @import("../statusbar/statusbarPart.zig").StatusbarService;
const ThemeColors = @import("../../themeColors.zig").ThemeColors;
const Center = @import("./notificationsCenter.zig").NotificationsCenter;
const Toasts = @import("./notificationsToasts.zig").NotificationsToasts;
const Status = @import("./notificationsStatus.zig").NotificationsStatus;
const List = @import("./notificationsList.zig").NotificationsList;
const Viewer = @import("./notificationsViewer.zig");
const context_menus = @import("../../../../platform/contextview/browser/contextMenuService.zig");
const clipboard_mod = @import("../../../../platform/clipboard/common/clipboardService.zig");
const Queue = @import("../../../../base/common/windowDispatch.zig").Queue;
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const instantiation = @import("../../../../platform/instantiation/common/instantiation.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");
const registry = @import("../../commands.zig");
const configuration_mod = @import("../../../../platform/configuration/common/configuration.zig");
const keys = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");

pub const factory_id = instantiation.ServiceIdentifier(Factory, "notificationsControllerFactory");

/// Terminal presentation dependencies live for the lifetime of the window.
/// Read the active configuration at controller creation, after service startup.
pub const Factory = struct {
    service: *Service,
    statusbar: *Statusbar,
    window: *Queue,
    colors: *@import("../../themeColors.zig").ColorChanges,
    icons: @import("../../themeColors.zig").IconSource,

    pub fn create(self: Factory, allocator: std.mem.Allocator, context_keys: contextkey.IContextKeyService, accessor: instantiation.ServicesAccessor) !*NotificationsController {
        const context_menu: ?context_menus.IContextMenuService = if (accessor.get(context_menus.context_menu_service_id)) |service| service.* else |_| null;
        const clipboard: ?clipboard_mod.IClipboardService = if (accessor.get(clipboard_mod.clipboard_service_id)) |service| service.* else |_| null;
        const controller = try NotificationsController.create(
            allocator,
            self.service,
            self.statusbar,
            self.window,
            context_keys,
            try accessor.get(opener.opener_service_id),
            try accessor.get(editor_groups.editor_groups_service_id),
            try accessor.get(configuration_mod.configuration_service_id),
            context_menu,
            clipboard,
        );
        errdefer controller.deinit();
        const layout_service = try accessor.get(layout.layout_service_id);
        controller.layout_listener = try layout_service.base.on_did_layout_main_container.listenDisposable(controller, NotificationsController.onLayout);
        controller.color_listener = try @import("../../themeColors.zig").bind(self.colors, self.icons.palette.*, controller);
        controller.icon_listener = try self.icons.bindIcons(controller.status);
        if (controller.configuration.on_did_change_configuration) |changes| {
            controller.configuration_listener = try changes.listenDisposable(controller, NotificationsController.onConfigurationChange);
        }
        controller.setPosition(model.getNotificationsPosition(controller.configuration.*));
        return controller;
    }
};

pub const controller_id = instantiation.ServiceIdentifier(NotificationsController, "notificationsController");
const center_context: contextkey.Expr = .{ .Defined = "notificationCenterVisible" };
const toast_context: contextkey.Expr = .{ .Defined = "notificationToastsVisible" };

pub const NotificationsController = struct {
    allocator: std.mem.Allocator,
    service: *Service,
    center: *Center,
    toasts: *Toasts,
    status: *Status,
    list: List,
    opener_service: *const opener.IOpenerService,
    editor_group_service: *const editor_groups.IEditorGroupsService,
    center_key: contextkey.IContextKey,
    toasts_key: contextkey.IContextKey,
    focus_key: contextkey.IContextKey,
    center_focus: bool = false,
    position: model.NotificationsPosition = .bottom_right,
    configuration: *const configuration_mod.IConfigurationService,
    context_menu: ?context_menus.IContextMenuService = null,
    clipboard: ?clipboard_mod.IClipboardService = null,
    configuration_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    host_focus_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    ui_window: ?*ui.Window = null,
    cursor_provider: ?ui.Window.CursorRegistration = null,
    layout_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    rendering: bool = false,
    render_again: bool = false,
    render_container: ?*ui.Node = null,
    theme: ?*const ThemeColors = null,
    color_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    icon_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    center_visibility: usize,
    toasts_visibility: usize,
    center_listener: usize,
    toasts_listener: usize,

    pub fn create(
        allocator: std.mem.Allocator,
        service: *Service,
        statusbar: *Statusbar,
        window: *Queue,
        context_keys: contextkey.IContextKeyService,
        opener_service: *const opener.IOpenerService,
        editor_group_service: *const editor_groups.IEditorGroupsService,
        configuration: *const configuration_mod.IConfigurationService,
        context_menu: ?context_menus.IContextMenuService,
        clipboard: ?clipboard_mod.IClipboardService,
    ) !*NotificationsController {
        const self = try allocator.create(NotificationsController);
        errdefer allocator.destroy(self);
        const center = try Center.create(allocator, &service.model);
        errdefer center.deinit();
        const toasts = try Toasts.create(allocator, &service.model, window);
        errdefer toasts.deinit();
        const status = try Status.create(allocator, service, statusbar, window);
        errdefer status.deinit();
        self.* = .{
            .allocator = allocator,
            .service = service,
            .center = center,
            .toasts = toasts,
            .status = status,
            .list = .init(allocator),
            .opener_service = opener_service,
            .editor_group_service = editor_group_service,
            .configuration = configuration,
            .context_menu = context_menu,
            .clipboard = clipboard,
            .center_key = try context_keys.createKey("notificationCenterVisible", .{ .boolean = false }),
            .toasts_key = undefined,
            .focus_key = undefined,
            .center_visibility = undefined,
            .toasts_visibility = undefined,
            .center_listener = undefined,
            .toasts_listener = undefined,
        };
        self.list.host = .{
            .context = self,
            .open_link = openNotificationLink,
            .configure_item = configureNotification,
            .header_action = headerAction,
        };
        self.list.listener = .{
            .context = self,
            .key_down = onKeyDown,
            .blur = onBlur,
            .mouse_move = onMouseMove,
            .mouse_leave = onMouseLeave,
            .mouse_down = onMouse,
            .dblclick = onMouse,
            .wheel = onMouse,
        };
        errdefer self.center_key.dispose();
        self.toasts_key = try context_keys.createKey("notificationToastsVisible", .{ .boolean = false });
        errdefer self.toasts_key.dispose();
        self.focus_key = try context_keys.createKey("notificationFocus", .{ .boolean = false });
        errdefer self.focus_key.dispose();
        self.center_visibility = try center.on_did_change_visibility.listen(self, centerVisibility);
        errdefer center.on_did_change_visibility.unlisten(self.center_visibility);
        self.toasts_visibility = try toasts.on_did_change_visibility.listen(self, toastsVisibility);
        errdefer toasts.on_did_change_visibility.unlisten(self.toasts_visibility);
        self.center_listener = try center.on_did_change.listen(self, changed);
        errdefer center.on_did_change.unlisten(self.center_listener);
        self.toasts_listener = try toasts.on_did_change.listen(self, changed);
        return self;
    }
    pub fn attachHostService(self: *NotificationsController, host: @import("../../../services/host/browser/host.zig").IHostService) !void {
        if (self.host_focus_listener) |listener| listener.dispose();
        self.host_focus_listener = null;
        self.host_focus_listener = try host.on_did_change_focus.listenDisposable(self, onWindowFocus);
        self.toasts.onWindowFocus(host.hasFocus());
    }

    fn onWindowFocus(focused: bool, self: *NotificationsController) !void {
        self.toasts.onWindowFocus(focused);
    }

    pub fn setThemeColors(self: *NotificationsController, palette: ?*const ThemeColors) void {
        self.theme = palette;
        self.scheduleRender();
    }

    pub fn attachWindow(self: *NotificationsController, window: ?*ui.Window, container: ?*ui.Node) void {
        if (self.cursor_provider) |reg| {
            self.cursor_provider = null;
            if (self.ui_window) |prev| prev.removeCursorProvider(reg);
        }
        self.ui_window = null;
        if (self.render_container != container) self.list.unmount();
        self.ui_window = window;
        self.status.ui_window = window;
        self.render_container = container;
        if (window) |win| {
            self.cursor_provider = win.addCursorProvider(.{
                .context = self,
                .resolve = resolveCursor,
                .priority = 220,
            }) catch null;
            self.scheduleRender();
        }
    }

    // NotificationsCenter and NotificationsToasts share a terminal list.
    // Size the toasts when the main container changes, before projecting
    // their rows. A model event can then use the available height directly.
    fn onLayout(dimension: Dimension, self: *NotificationsController) !void {
        self.toasts.layout(@min(dimension.width -| 2, 56), dimension.height -| 2);
        self.scheduleRender();
    }

    fn scheduleRender(self: *NotificationsController) void {
        const window = self.ui_window orelse return;
        const container = self.render_container orelse return;
        if (!self.center.is_visible and self.toasts.toasts.items.len == 0 and self.list.dom_root == null) return;
        if (self.rendering) {
            self.render_again = true;
            return;
        }
        self.rendering = true;
        defer self.rendering = false;
        var passes: usize = 0;
        while (passes < 8) : (passes += 1) {
            self.render_again = false;
            self.render(container, self.theme) catch |err| {
                std.log.scoped(.workbench).err("notification render failed: {s}", .{@errorName(err)});
                break;
            };
            if (!self.render_again) break;
        }
        window.requestPresentation();
    }

    fn resolveCursor(context: *anyopaque) ui.Window.CursorResult {
        const self: *NotificationsController = @ptrCast(@alignCast(context));
        if (self.focusedItem() != null or (self.center.is_visible and self.center_focus)) return .suppress;
        return .pass;
    }

    pub fn deinit(self: *NotificationsController) void {
        if (self.color_listener) |listener| listener.dispose();
        if (self.icon_listener) |listener| listener.dispose();
        if (self.layout_listener) |listener| listener.dispose();
        self.attachWindow(null, null);
        if (self.host_focus_listener) |listener| listener.dispose();
        if (self.configuration_listener) |listener| listener.dispose();
        self.center.on_did_change_visibility.unlisten(self.center_visibility);
        self.toasts.on_did_change_visibility.unlisten(self.toasts_visibility);
        self.center.on_did_change.unlisten(self.center_listener);
        self.toasts.on_did_change.unlisten(self.toasts_listener);
        self.center_key.dispose();
        self.toasts_key.dispose();
        self.focus_key.dispose();
        self.status.deinit();
        self.center.deinit();
        self.toasts.deinit();
        self.list.deinit();
        self.allocator.destroy(self);
    }
    fn centerVisibility(_: void, self: *NotificationsController) !void {
        self.status.update(self.center.is_visible, self.toasts.is_visible);
        self.toasts.update(self.center.is_visible);
        self.center_key.set(.{ .boolean = self.center.is_visible });
        if (!self.center.is_visible and self.center_focus) {
            self.center_focus = false;
            self.restoreFocus();
        }
        try changed({}, self);
    }
    fn toastsVisibility(_: void, self: *NotificationsController) !void {
        self.status.update(self.center.is_visible, self.toasts.is_visible);
        self.toasts_key.set(.{ .boolean = self.toasts.is_visible });
        if (!self.toasts.is_visible) {
            self.toasts.focus_index = null;
            if (!self.center.is_visible) self.restoreFocus();
        }
        try changed({}, self);
    }
    fn changed(_: void, self: *NotificationsController) !void {
        self.list.invalidate();
        self.requestFrame();
    }
    fn requestFrame(self: *NotificationsController) void {
        self.focus_key.set(.{ .boolean = (self.center.is_visible and self.center_focus) or self.toasts.focusedItem() != null });
        self.scheduleRender();
    }
    pub fn show(self: *NotificationsController) void {
        self.toasts.hide();
        self.center_focus = true;
        self.center.show();
        self.focusList();
        self.requestFrame();
    }
    pub fn hide(self: *NotificationsController) void {
        self.center.hide();
    }
    fn onConfigurationChange(change: configuration_mod.Change, self: *NotificationsController) !void {
        if (configuration_mod.affectsConfiguration(change, model.NotificationsSettings.notifications_position)) {
            self.setPosition(model.getNotificationsPosition(self.configuration.*));
        }
    }
    pub fn setPosition(self: *NotificationsController, position: model.NotificationsPosition) void {
        self.position = position;
        self.list.position = position;
        self.status.setPosition(position);
        self.scheduleRender();
    }
    pub fn focusedItem(self: *const NotificationsController) ?*model.NotificationViewItem {
        return if (self.center_focus) self.center.focusedItem() else self.toasts.focusedItem();
    }
    fn acceptPrimary(self: *NotificationsController) !void {
        const item = self.focusedItem() orelse if (self.service.model.notifications.items.len > 0) self.service.model.notifications.items[0] else return;
        if (item.actions.primary.len != 0 and item.actions.primary[0].enabled()) try item.actions.primary[0].execute(null);
    }
    fn runHit(self: *NotificationsController, hit: List.Hit) !void {
        if (hit.item) |item| {
            if (std.mem.indexOfScalar(*model.NotificationViewItem, self.service.model.notifications.items, item) == null) return;
            switch (hit.action) {
                .row => {},
                .close => if (!item.hasActiveProgress()) item.close(),
                .toggle => item.toggle(),
                .primary => |index| Viewer.runPrimaryAction(item, index),
                .secondary => |index| Viewer.runSecondaryAction(item, index),
                .configure => {},
                .link => |index| if (index < item.message.linked_text.nodes.len and item.message.linked_text.nodes[index] == .link) try self.opener_service.openUrl(item.message.linked_text.nodes[index].link.href, .{ .allow_commands = true }),
                else => {},
            }
        } else switch (hit.action) {
            .clear_all => self.center.clearAll(),
            .hide => self.hide(),
            .filter => try self.toggleDoNotDisturb(),
            .position => {},
            else => {},
        }
        self.requestFrame();
    }
    fn onMouseMove(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *NotificationsController = @ptrCast(@alignCast(context.?));
        if (self.center.is_visible) return;
        self.toasts.hovered = if (self.list.hitAt(event.x, event.y)) |hit| hit.item else null;
    }

    fn onMouseLeave(context: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *NotificationsController = @ptrCast(@alignCast(context.?));
        self.toasts.hovered = null;
    }

    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *NotificationsController = @ptrCast(@alignCast(context.?));
        if (event.default_prevented) return;
        if (event.target) |target| if (ui.Window.activationControl(target) != null) return;
        const hit = self.list.hitAt(event.x, event.y) orelse return;
        event.preventDefault();
        event.stopPropagation();
        if (event.kind == .down and event.button == .right) {
            if (hit.item) |item| self.showCopyMenu(item, event);
            return;
        }
        if (event.kind == .down and event.button == .left) {
            self.center_focus = self.center.is_visible;
            if (hit.item) |item| {
                if (self.center.is_visible) {
                    if (std.mem.indexOfScalar(*model.NotificationViewItem, self.service.model.notifications.items, item)) |index| self.center.focus_index = index;
                } else {
                    for (self.toasts.toasts.items, 0..) |toast, index| {
                        if (toast.item == item) {
                            self.toasts.focus_index = index;
                            break;
                        }
                    }
                }
            }
            self.focusList();
            self.list.keyboard_hit = null;
            self.runHit(hit) catch {};
        } else if (event.kind == .dblclick and hit.action == .row) {
            if (hit.item) |item| item.toggle();
        } else if (event.kind == .wheel and self.center.is_visible) {
            if (event.delta_y > 0) self.center.focusNext() else self.center.focusPrevious();
        }
    }
    fn focusList(self: *NotificationsController) void {
        const parent = self.render_container orelse return;
        const root = self.list.mount(parent) catch return;
        _ = root.focus();
    }

    fn restoreFocus(self: *NotificationsController) void {
        const root = self.list.dom_root orelse return;
        if (root.ownerDocument().focusedElement() != root) return;
        root.blur();
        if (self.editor_group_service.activeGroup()) |group| group.focus();
    }

    fn onBlur(context: ?*anyopaque, event: *ui.FocusEvent) void {
        const self: *NotificationsController = @ptrCast(@alignCast(context.?));
        if (self.list.dom_root) |root| {
            var related = event.related_target;
            while (related) |node| : (related = node.parent) if (node == root) return;
        }
        self.center_focus = false;
        self.toasts.focus_index = null;
        self.list.keyboard_hit = null;
        self.requestFrame();
    }

    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *NotificationsController = @ptrCast(@alignCast(context.?));
        if (!event.default_prevented and self.handleKey(event)) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn handleKey(self: *NotificationsController, event: *const ui.KeyEvent) bool {
        if (self.focusedItem() == null and !(self.center_focus and self.center.is_visible)) return false;
        switch (event.key) {
            .escape => if (self.center.is_visible) self.hide() else self.toasts.hide(),
            .up => if (self.center.is_visible) self.center.focusPrevious() else {
                _ = self.toasts.focusPrevious();
            },
            .down => if (self.center.is_visible) self.center.focusNext() else {
                _ = self.toasts.focusNext();
            },
            .home, .page_up => if (self.center.is_visible) {
                self.center.focus_index = 0;
                self.center.scroll_index = 0;
                self.center.scroll_offset = 0;
                self.center.scroll_free = false;
            } else {
                _ = self.toasts.focusFirst();
            },
            .end, .page_down => if (self.center.is_visible) {
                self.center.focus_index = self.service.model.notifications.items.len -| 1;
            } else {
                _ = self.toasts.focusLast();
            },
            .right => if (self.focusedItem()) |item| item.expand(),
            .left => if (self.focusedItem()) |item| item.collapse(false),
            .delete => if (self.focusedItem()) |item| {
                if (!item.hasActiveProgress()) item.close();
            },
            .tab, .backtab => if (self.focusedItem()) |item| {
                _ = self.list.focusAction(item, event.key == .backtab or event.mods.shift);
            },
            .enter => if (self.focusedItem()) |item| {
                if (self.list.focusedAction(item)) |hit| self.runHit(hit) catch {} else item.toggle();
            },
            .char => |cp| if (cp == ' ') {
                if (self.focusedItem()) |item| {
                    const hit = self.list.focusedAction(item);
                    if (hit != null and hit.?.action == .link) self.runHit(hit.?) catch {} else item.toggle();
                }
            } else return false,
            else => return false,
        }
        if (event.key != .tab and event.key != .backtab) self.list.keyboard_hit = null;
        self.requestFrame();
        return true;
    }
    fn render(self: *NotificationsController, parent: *ui.Node, theme: ?*const ThemeColors) !void {
        self.list.clear();
        const width = self.toasts.max_width;
        const max_height = self.toasts.max_height;
        if (width < 6 or max_height < 1 or (!self.center.is_visible and self.toasts.toasts.items.len == 0)) {
            self.list.unmount();
            return;
        }
        const x: usize = if (self.position == .bottom_left) 1 else parent.ownerDocument().cols -| width -| 1;
        if (self.center.is_visible) {
            const items = self.service.model.notifications.items;
            var total: usize = 0;
            for (items) |item| total += List.rowHeight(item, width, 2);
            const height = @max(@min(max_height, 1 + total), 1);
            const list_height = height -| 1;
            const max_scroll = total -| list_height;
            if (!self.center.scroll_free) {
                if (self.center.focus_index < items.len) {
                    var focus_top: usize = 0;
                    for (items[0..self.center.focus_index]) |item| focus_top += List.rowHeight(item, width, 2);
                    const focus_height = List.rowHeight(items[self.center.focus_index], width, 2);
                    if (focus_top < self.center.scroll_offset) self.center.scroll_offset = focus_top;
                    if (focus_top + focus_height > self.center.scroll_offset + list_height)
                        self.center.scroll_offset = focus_top + focus_height -| list_height;
                } else self.center.scroll_offset = 0;
            }
            self.center.scroll_offset = @min(self.center.scroll_offset, max_scroll);
            var content_top: usize = 0;
            var top_index: usize = items.len;
            for (items, 0..) |item, index| {
                const row_height = List.rowHeight(item, width, 2);
                if (top_index == items.len and content_top + row_height > self.center.scroll_offset) top_index = index;
                content_top += row_height;
            }
            self.center.scroll_index = top_index;
            const y = if (self.position == .top_right) 0 else parent.ownerDocument().rows -| height -| 1;
            if (list_height > 0) {
                const scroll = try self.list.beginCenterFrame(
                    parent,
                    x,
                    0,
                    width,
                    parent.ownerDocument().rows,
                    y + 1,
                    list_height,
                    total,
                    self.center.scroll_offset,
                    theme,
                    .{ .context = self, .callback = onCenterScroll },
                );
                try self.list.renderHeader(&self.service.model, rectangle(x, y, width, 1), theme);
                self.list.center_scroll_active = true;
                self.list.center_scroll_offset = self.center.scroll_offset;
                self.list.center_scroll_top = y + 1;
                content_top = 0;
                for (items, 0..) |item, index| {
                    const row_height = List.rowHeight(item, width, 2);
                    if (content_top + row_height > self.center.scroll_offset and content_top < self.center.scroll_offset + list_height) {
                        const screen_y = y + 1 + content_top - self.center.scroll_offset;
                        try self.list.renderItem(item, rectangle(x, screen_y, width, row_height), theme, self.center_focus and self.center.focus_index == index);
                    }
                    content_top += row_height;
                }
                self.list.center_scroll_active = false;
                _ = scroll;
            } else {
                try self.list.beginFrame(parent, x, 0, width, parent.ownerDocument().rows);
                try self.list.renderHeader(&self.service.model, rectangle(x, y, width, 1), theme);
            }
        } else {
            try self.list.beginFrame(parent, x, 0, width, parent.ownerDocument().rows);
            var row = if (self.position == .top_right) @as(usize, 0) else parent.ownerDocument().rows -| 1;
            for (self.toasts.toasts.items, 0..) |toast, index| {
                if (!toast.visible) continue;
                const height = self.toasts.heightFor(toast.item);
                const y = if (self.position == .top_right) row else row -| height;
                try self.list.renderItem(toast.item, rectangle(x, y, width, height), theme, self.toasts.focus_index == index);
                row = if (self.position == .top_right) row + height else y;
            }
        }
        try self.list.endFrame();
    }
    fn onCenterScroll(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *NotificationsController = @ptrCast(@alignCast(context orelse return));
        self.center.scroll_offset = top;
        self.center.scroll_free = true;
        self.scheduleRender();
    }

    fn rectangle(x: usize, y: usize, width: usize, height: usize) ui.Rect {
        return ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(y), @floatFromInt(width), @floatFromInt(height));
    }
    fn toggleDoNotDisturb(self: *NotificationsController) !void {
        try self.service.setFilter(if (self.service.getFilter(null) == .ERROR) .OFF else .ERROR);
    }

    fn openNotificationLink(context: *anyopaque, href: []const u8) void {
        const self: *NotificationsController = @ptrCast(@alignCast(context));
        self.opener_service.openUrl(href, .{ .allow_commands = true }) catch {};
        self.requestFrame();
    }

    fn configureNotification(context: *anyopaque, item: *model.NotificationViewItem, node: *ui.Node) void {
        const self: *NotificationsController = @ptrCast(@alignCast(context));
        showConfigureNotificationMenu(self, item, node) catch {};
    }

    fn headerAction(context: *anyopaque, action: List.Action, node: *ui.Node) void {
        const self: *NotificationsController = @ptrCast(@alignCast(context));
        switch (action) {
            .clear_all => self.center.clearAll(),
            .filter => showDoNotDisturbMenu(self, node) catch {},
            .position => showPositionMenu(self, node) catch {},
            .hide => self.hide(),
            else => {},
        }
        self.requestFrame();
    }

    fn showCopyMenu(self: *NotificationsController, item: *model.NotificationViewItem, event: *const ui.MouseEvent) void {
        const service = self.context_menu orelse return;
        showCopyMenuImpl(self, item, event, service) catch {};
    }

    fn showCopyMenuImpl(self: *NotificationsController, item: *model.NotificationViewItem, event: *const ui.MouseEvent, service: context_menus.IContextMenuService) !void {
        const clipboard = self.clipboard orelse return;
        const menu = try context_menus.Menu.init(self.allocator, @as(u8, 0), noMenuCommand);
        errdefer menu.deinit();
        const text = try menu.arena.allocator().dupe(u8, item.message.raw);
        try menu.addAction("workbench.action.copyNotificationMessage", "Copy Text", null, CopyNotificationText{ .clipboard = clipboard, .text = text });
        try service.showContextMenu(menu, context_menus.Anchor.mouse(event));
    }

    fn showConfigureNotificationMenu(self: *NotificationsController, item: *model.NotificationViewItem, node: *ui.Node) !void {
        const service = self.context_menu orelse return;
        const menu = try context_menus.Menu.init(self.allocator, @as(u8, 0), noMenuCommand);
        errdefer menu.deinit();
        const arena = menu.arena.allocator();
        if (item.source_id) |source_id| {
            const source_label = item.source orelse source_id;
            const id = try arena.dupe(u8, source_id);
            const label = try arena.dupe(u8, source_label);
            const filtered = self.service.getFilter(.{ .id = id, .label = label }) == .ERROR;
            const action_label = if (filtered)
                try std.fmt.allocPrint(arena, "Turn On All Notifications from '{s}'", .{label})
            else
                try std.fmt.allocPrint(arena, "Turn Off Info and Warning Notifications from '{s}'", .{label});
            try menu.addAction(
                if (filtered) "notifications.turnOnBySource" else "notifications.turnOffBySource",
                action_label,
                null,
                ToggleSource{ .service = self.service, .id = id, .label = label, .filter = if (filtered) .OFF else .ERROR },
            );
        }
        if (item.source_id != null and item.actions.secondary.len != 0) try menu.separator();
        try menu.appendActions(item.actions.secondary);
        if (menu.items.items.len == 0) {
            menu.deinit();
            return;
        }
        try service.showContextMenu(menu, context_menus.Anchor.rect(node.boundingRect(), false));
    }

    fn showDoNotDisturbMenu(self: *NotificationsController, node: *ui.Node) !void {
        const service = self.context_menu orelse {
            try self.toggleDoNotDisturb();
            return;
        };
        const menu = try context_menus.Menu.init(self.allocator, @as(u8, 0), noMenuCommand);
        errdefer menu.deinit();
        const arena = menu.arena.allocator();
        const blocked = self.service.getFilter(null) == .ERROR;
        try menu.addAction(
            "notifications.toggleDoNotDisturbMode",
            if (blocked) "Disable Do Not Disturb Mode" else "Enable Do Not Disturb Mode",
            null,
            ToggleGlobal{ .service = self.service, .filter = if (blocked) .OFF else .ERROR },
        );
        const filters = try self.service.getFilters(self.allocator);
        defer self.allocator.free(filters);
        std.mem.sort(@TypeOf(filters[0]), filters, {}, struct {
            fn lessThan(_: void, a: @TypeOf(filters[0]), b: @TypeOf(filters[0])) bool {
                return std.mem.order(u8, a.label, b.label) == .lt;
            }
        }.lessThan);
        if (filters.len != 0) try menu.separator();
        for (filters[0..@min(filters.len, 9)]) |source| {
            const id = try arena.dupe(u8, source.id);
            const label = try arena.dupe(u8, source.label);
            try menu.addAction(
                try std.fmt.allocPrint(arena, "notifications.toggleDoNotDisturbMode.{s}", .{id}),
                label,
                source.filter != .ERROR,
                ToggleSource{ .service = self.service, .id = id, .label = label, .filter = if (source.filter == .ERROR) .OFF else .ERROR },
            );
        }
        try service.showContextMenu(menu, context_menus.Anchor.rect(node.boundingRect(), false));
    }

    fn showPositionMenu(self: *NotificationsController, node: *ui.Node) !void {
        const service = self.context_menu orelse return;
        const menu = try context_menus.Menu.init(self.allocator, @as(u8, 0), noMenuCommand);
        errdefer menu.deinit();
        const entries = [_]struct { position: model.NotificationsPosition, label: []const u8 }{
            .{ .position = .bottom_right, .label = "Bottom Right" },
            .{ .position = .bottom_left, .label = "Bottom Left" },
            .{ .position = .top_right, .label = "Top Right" },
        };
        for (entries) |entry| {
            try menu.addAction(
                switch (entry.position) {
                    .bottom_right => "workbench.action.setNotificationsPosition.bottomRight",
                    .bottom_left => "workbench.action.setNotificationsPosition.bottomLeft",
                    .top_right => "workbench.action.setNotificationsPosition.topRight",
                },
                entry.label,
                self.position == entry.position,
                PositionAction{ .controller = self, .position = entry.position },
            );
        }
        try service.showContextMenu(menu, context_menus.Anchor.rect(node.boundingRect(), false));
    }
};

fn noMenuCommand(_: *u8, _: []const u8) anyerror!void {}

const CopyNotificationText = struct {
    clipboard: clipboard_mod.IClipboardService,
    text: []const u8,

    pub fn run(self: *@This()) !void {
        try self.clipboard.writeText(self.text);
    }
};

const ToggleGlobal = struct {
    service: *Service,
    filter: @import("../../../../platform/notification/common/notification.zig").NotificationsFilter,

    pub fn run(self: *@This()) !void {
        try self.service.setFilter(self.filter);
    }
};

const ToggleSource = struct {
    service: *Service,
    id: []const u8,
    label: []const u8,
    filter: @import("../../../../platform/notification/common/notification.zig").NotificationsFilter,

    pub fn run(self: *@This()) !void {
        try self.service.setSourceFilter(.{ .id = self.id, .label = self.label, .filter = self.filter });
    }
};

const PositionAction = struct {
    controller: *NotificationsController,
    position: model.NotificationsPosition,

    pub fn run(self: *@This()) !void {
        self.controller.configuration.updateValue(model.NotificationsSettings.notifications_position, .{ .string = self.position.name() }, .USER) catch {};
        self.controller.setPosition(self.position);
    }
};

const Command = enum { show, hide, toggle, hide_toasts, focus, next, previous, first, last, collapse, expand, accept, toggle_item, clear, clear_all, dnd };
fn notificationAction(comptime command: Command, comptime id: []const u8, title: []const u8, f1: bool, condition: ?*const contextkey.Expr, comptime key: ?u32) actions.Action2 {
    return .{ .command = .{ .id = id, .title = title, .category = "Notifications", .precondition = condition }, .f1 = f1, .keybindings = if (key) |primary| &.{.{ .id = id, .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib), .bindings = .{ .primary = primary } }} else &.{}, .context = @constCast(&{}), .run_fn = struct {
        fn run(_: *anyopaque, accessor: instantiation.ServicesAccessor) !void {
            const controller = try accessor.get(controller_id);
            switch (command) {
                .show => controller.show(),
                .hide => controller.hide(),
                .toggle => if (controller.center.is_visible) controller.hide() else controller.show(),
                .hide_toasts => controller.toasts.hide(),
                .focus => {
                    _ = controller.toasts.focusFirst();
                },
                .next => {
                    _ = controller.toasts.focusNext();
                },
                .previous => {
                    _ = controller.toasts.focusPrevious();
                },
                .first => {
                    _ = controller.toasts.focusFirst();
                },
                .last => {
                    _ = controller.toasts.focusLast();
                },
                .collapse => if (controller.focusedItem()) |item| item.collapse(false),
                .expand => if (controller.focusedItem()) |item| item.expand(),
                .toggle_item => if (controller.focusedItem()) |item| item.toggle(),
                .accept => try controller.acceptPrimary(),
                .clear => if (controller.focusedItem()) |item| {
                    if (!item.hasActiveProgress()) item.close();
                },
                .clear_all => controller.center.clearAll(),
                .dnd => try controller.toggleDoNotDisturb(),
            }
            switch (command) {
                .focus, .next, .previous, .first, .last => if (controller.toasts.focusedItem() != null) controller.focusList(),
                else => {},
            }
            controller.requestFrame();
        }
    }.run };
}

pub const notification_actions = [_]actions.Action2{
    notificationAction(.show, "notifications.showList", "Show Notifications", true, null, keys.KeyChord(keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.KeyK), keys.KeyMod.CtrlCmd | keys.KeyMod.Shift | @backingInt(keys.KeyCode.KeyN))),
    notificationAction(.hide, "notifications.hideList", "Hide Notifications", true, &center_context, null),
    notificationAction(.toggle, "notifications.toggleList", "Toggle Notifications", false, null, null),
    notificationAction(.hide_toasts, "notifications.hideToasts", "Hide Notification Toasts", false, &toast_context, null),
    notificationAction(.focus, "notifications.focusToasts", "Focus Notification Toast", true, &toast_context, null),
    notificationAction(.next, "notifications.focusNextToast", "Focus Next Notification Toast", false, null, null),
    notificationAction(.previous, "notifications.focusPreviousToast", "Focus Previous Notification Toast", false, null, null),
    notificationAction(.first, "notifications.focusFirstToast", "Focus First Notification Toast", false, null, null),
    notificationAction(.last, "notifications.focusLastToast", "Focus Last Notification Toast", false, null, null),
    notificationAction(.collapse, "notification.collapse", "Collapse Notification", false, null, null),
    notificationAction(.expand, "notification.expand", "Expand Notification", false, null, null),
    notificationAction(.accept, "notification.acceptPrimaryAction", "Accept Notification Primary Action", true, null, null),
    notificationAction(.toggle_item, "notification.toggle", "Toggle Notification", false, null, null),
    notificationAction(.clear, "notification.clear", "Clear Notification", false, null, null),
    notificationAction(.clear_all, "notifications.clearAll", "Clear All Notifications", true, null, null),
    notificationAction(.dnd, "notifications.toggleDoNotDisturbMode", "Toggle Do Not Disturb Mode", true, null, null),
};

pub fn registerNotificationCommands(commands: *registry.CommandRegistry, service: *@import("../../../../platform/instantiation/common/instantiationService.zig").InstantiationService) !void {
    for (notification_actions) |action| try commands.registerAction(service, action);
}
