// Port of src/vs/workbench/browser/parts/views/viewFilter.ts.
// The Problems body filter reveals a one-row control on demand. The panel
// title (`compact`) form stays visible, omits the label and Esc hint, shows
// the upstream placeholder and reserves the funnel button for the More
// Filters menu. InputBox owns editing, selection and the native caret. The
// panel supplies layout and colors. MenuWorkbenchToolBar has a single
// navigation dropdown here. The terminal presents its menu through
// ContextMenuService on key-down or mouse-down. The retained button is the
// toolbar tab stop.
const std = @import("std");
const ui = @import("ui");
const css = @import("media/views_css.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");

const actions = @import("../../../../platform/actions/common/actions.zig");
const view_filter_menu = actions.MenuId{ .id = "menu.view.filter" };
pub const view_filter_submenu = actions.MenuId{ .id = "submenu.view.filter" };

pub fn registerFilterMenu(registry: *actions.MenuRegistry) !void {
    try registry.appendSubmenuItem(view_filter_menu, .{
        .submenu = view_filter_submenu,
        .title = "More Filters...",
        .group = "navigation",
        .icon = @import("../../../../base/common/codicons.zig").Codicon.filter.id,
    });
}

const menus = @import("../../../../platform/actions/common/menuService.zig");
const context_menu = @import("../../../../platform/contextview/browser/contextMenuService.zig");
const ThemeColors = @import("../../themeColors.zig").ThemeColors;

pub const FilterWidget = struct {
    pub const ToolbarServices = struct {
        menu: *menus.MenuService,
        popup: context_menu.IContextMenuService,
        keys: contextkey.IContextKeyService,
        view_id: []const u8,
    };
    pub const delay_ms = 300;
    const Placement = struct { parent: *ui.Node, bounds: ui.Rect, content: ui.Rect };
    toolbar_services: ?ToolbarServices = null,
    toolbar: ?*menus.Menu = null,
    scope: ?*contextkey.ScopedContextKeyService = null,
    button: ?*ui.Node = null,
    palette: ?*const ThemeColors = null,
    allocator: std.mem.Allocator,
    input: ui.InputBox,
    history: std.ArrayList([]u8),
    history_index: ?usize = null,
    focus_key: contextkey.IContextKey,
    on_did_change_filter_text: Emitter([]const u8),
    delayed_filter_update: dispatch.Task,

    on_did_accept_filter_text: Emitter(void),
    placement: ?Placement = null,
    element: ?*ui.Node = null,
    holder: *ui.Node = undefined,
    controls: ?*ui.Node = null,
    badge: *ui.Node = undefined,
    more_filters_checked: bool = false,
    badge_text: std.ArrayList(u8) = .empty,
    badge_foreground: ui.Color = undefined,
    badge_background: ui.Color = undefined,
    pending_focus: bool = false,
    /// Upstream `IFilterWidgetOptions.placeholder`. The input shows it while
    /// empty, including while focused (as a browser input does).
    placeholder: []const u8 = "",
    /// Terminal presentation for the panel title toolbar: no "Filter:" label
    /// or Esc hint, the placeholder fills the field, and the control stays
    /// visible even without focus. The Problems body filter keeps the one-row
    /// label/hint form above.
    compact: bool = false,
    always_visible: bool = false,

    pub fn init(allocator: std.mem.Allocator, key: contextkey.IContextKey, window: *dispatch.Queue) FilterWidget {
        return .{
            .allocator = allocator,
            .input = .init(allocator),
            .focus_key = key,
            .delayed_filter_update = .{ .queue = window, .run = onDidInputChange },
            .history = .empty,
            .on_did_change_filter_text = .init(allocator),
            .on_did_accept_filter_text = .init(allocator),
        };
    }

    pub fn deinit(self: *FilterWidget) void {
        self.delayed_filter_update.schedule(null);
        self.blur();
        self.disposeToolbar();
        if (self.element) |element| {
            element.remove();
            element.release();
        }
        self.input.deinit();
        self.badge_text.deinit(self.allocator);
        self.focus_key.dispose();
        for (self.history.items) |entry| self.allocator.free(entry);
        self.history.deinit(self.allocator);
        self.on_did_change_filter_text.deinit();
        self.on_did_accept_filter_text.deinit();
    }

    pub fn setPlaceholder(self: *FilterWidget, text: []const u8) void {
        self.placeholder = text;
        self.input.placeholder = text;
        self.input.placeholder_when_focused = text.len > 0;
    }

    pub fn hasFocus(self: *const FilterWidget) bool {
        return self.input.focused;
    }

    pub fn getFilterText(self: *const FilterWidget) []const u8 {
        return self.input.getValue();
    }

    // FilterWidget.createInput initializes the value before subscribing.
    pub fn restoreText(self: *FilterWidget, value: []const u8) !void {
        self.delayed_filter_update.schedule(null);
        const listener = self.input.on_change;
        self.input.on_change = null;
        defer self.input.on_change = listener;
        try self.input.setValue(value);
    }

    pub fn setFilterText(self: *FilterWidget, value: []const u8) !void {
        self.input.callback_context = self;
        self.input.on_change = onChange;
        const index = self.history_index;
        defer self.history_index = index;
        try self.input.setValue(value);
    }

    pub fn clearFilterText(self: *FilterWidget) !void {
        self.history_index = null;
        try self.setFilterText("");
    }

    pub fn focus(self: *FilterWidget) void {
        self.history_index = null;
        self.pending_focus = true;
        self.update() catch self.blur();
    }

    pub fn blur(self: *FilterWidget) void {
        self.pending_focus = false;
        if (self.input.currentNode()) |node| node.blur();
        if (self.button) |button| button.blur();
    }

    pub fn checkMoreFilters(self: *FilterWidget, checked: bool) void {
        if (self.more_filters_checked == checked) return;
        self.more_filters_checked = checked;
        self.update() catch {};
    }

    pub fn updateBadge(self: *FilterWidget, message: ?[]const u8) void {
        const label = message orelse "";
        self.badge_text.ensureTotalCapacity(self.allocator, label.len) catch return;
        self.badge_text.clearRetainingCapacity();
        self.badge_text.appendSliceAssumeCapacity(label);
        self.update() catch {};
    }

    pub fn layout(self: *FilterWidget, parent: *ui.Node, bounds: ui.Rect, content: ui.Rect, foreground: ui.Color, background: ui.Color, badge_foreground: ui.Color, badge_background: ui.Color, palette: ?*const ThemeColors) void {
        self.palette = palette;
        self.badge_foreground = badge_foreground;
        self.badge_background = badge_background;
        self.input.placeholder_color = if (palette) |colors| colors.colorOr("input.placeholderForeground", .{ .r = 140, .g = 140, .b = 150 }) else .{ .r = 140, .g = 140, .b = 150 };
        self.placement = .{ .parent = parent, .bounds = bounds, .content = content };
        self.input.color = foreground;
        self.input.background = background;
        self.update() catch {};
    }

    fn create(self: *FilterWidget, parent: *ui.Node, width: usize) !void {
        const doc = parent.ownerDocument();
        const root = try doc.createElement(.div);
        errdefer root.remove();
        try root.addClass(css.Class.viewpane_filter);
        if (!self.compact) {
            const label = try doc.createElement(.div);
            _ = try root.appendChild(label);
            try label.addClass(css.Class.label);
            _ = try label.appendChild(try doc.createText("Filter: "));
        }
        self.holder = try doc.createElement(.div);
        _ = try root.appendChild(self.holder);
        try self.holder.addClass(css.Class.input);
        self.badge = try doc.createElement(.div);
        _ = try root.appendChild(self.badge);
        try self.badge.addClass(css.Class.badge);
        self.controls = null;
        if (!self.compact) {
            const controls = try doc.createElement(.div);
            _ = try root.appendChild(controls);
            try controls.addClass(css.Class.controls);
            _ = try controls.appendChild(try doc.createText("Esc clears"));
            self.controls = controls;
        }
        self.input.callback_context = self;
        self.input.on_change = onChange;
        self.input.on_enter = onAccept;
        self.input.on_escape = onEscape;
        errdefer self.input.releaseNode();
        const node = try self.input.build(doc, width);
        _ = try self.holder.appendChild(node);
        try node.addEventListener(.{
            .context = self,
            .key_down = onKeyDown,
            .focus = onFocus,
            .blur = onBlur,
            .mouse_down = onMouse,
            .mouse_move = onMouse,
            .wheel = onMouse,
        });
        try root.addEventListener(.{ .context = self, .focus_out = onFocusOut });
        if (self.toolbar_services) |services| try self.createToolbar(root, services);
        errdefer self.disposeToolbar();
        _ = try parent.appendChild(root);
        self.element = root.retain();
    }

    fn createToolbar(self: *FilterWidget, root: *ui.Node, services: ToolbarServices) !void {
        const scope = try services.keys.createScoped(root);
        self.scope = scope;
        errdefer self.disposeToolbar();
        scope.setValue("view", .{ .string = services.view_id });
        const menu = try services.menu.createMenu(self.allocator, view_filter_menu, scope.asContext());
        self.toolbar = menu;
        _ = try menu.onDidChange.listen(self, onMenuChanged);
        const button = try root.ownerDocument().createElement(.div);
        _ = try root.appendChild(button);
        try button.addClass(css.Class.action_label);
        try button.setAttribute("role", "button");
        try button.setAttribute("aria-haspopup", "menu");
        button.setFocusable(true);
        try button.setTabIndex(0);
        try button.addEventListener(.{
            .context = self,
            .key_down = onToolbarKey,
            .mouse_down = onToolbarPress,
            .focus = onToolbarFocus,
            .blur = onToolbarFocus,
        });
        self.button = button;
    }

    fn disposeToolbar(self: *FilterWidget) void {
        if (self.toolbar) |menu| {
            menu.deinit();
            self.allocator.destroy(menu);
        }
        self.toolbar = null;
        if (self.scope) |scope| scope.deinit();
        self.scope = null;
        self.button = null;
    }

    fn moreFilters(self: *FilterWidget) ?*const menus.SubmenuItemAction {
        const menu = self.toolbar orelse return null;
        for (menu.getActions()) |group| {
            for (group.actions) |action| {
                if (std.mem.eql(u8, action.id(), "submenuitem." ++ view_filter_submenu.id))
                    return menus.SubmenuItemAction.from(action);
            }
        }
        return null;
    }

    fn onMenuChanged(_: void, self: *FilterWidget) !void {
        try self.update();
    }

    fn toolbarFocused(self: *FilterWidget) bool {
        const button = self.button orelse return false;
        return button.ownerDocument().focusedElement() == button;
    }

    fn update(self: *FilterWidget) !void {
        if (!self.compact and !self.always_visible and !self.pending_focus and !self.hasFocus() and !self.toolbarFocused()) return;
        const where = self.placement orelse return;
        const width = where.content.w.snap();
        if (self.element == null) try self.create(where.parent, width -| css.indent);
        const action = self.moreFilters();
        const show_button = action != null and (self.compact and width >= 8 or !self.compact and width >= css.indent + 5);
        // The compact action-label class is a 3-cell content box with one
        // cell of horizontal padding on each side (5 cells total).
        const button_width: usize = if (show_button) (if (self.compact) 5 else 3) else 0;
        const badge_width = @import("../../../../base/browser/ui/domText.zig").textCellWidth(self.badge_text.items);
        const holder_left: usize = if (self.compact) 1 else css.indent;
        const show_controls = !self.compact and width >= css.indent + 20 + button_width;
        var field_width: usize = 0;
        var show_badge = false;
        var badge_left: usize = 0;
        if (self.compact) {
            const right_inset: usize = if (show_button) 0 else 1;
            field_width = width -| button_width -| holder_left -| right_inset;
        } else {
            const available = width -| button_width -| css.indent -| @as(usize, if (show_controls) 13 else 0);
            show_badge = badge_width > 0 and width >= css.small_width and available > badge_width + 4;
            field_width = if (show_badge) available -| badge_width -| 4 else available;
            badge_left = css.indent + field_width + 1;
        }
        const button_left = width -| button_width;
        const root = self.element.?;
        if (root.parent != where.parent) _ = try where.parent.appendChild(root);
        try root.setStyle(.{
            .left = .{ .cells = @floatFromInt(where.content.x.snap() -| where.bounds.x.snap()) },
            .top = .{ .cells = @floatFromInt(where.content.y.snap() -| where.bounds.y.snap()) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .background = self.input.background,
            .color = self.input.color,
        });
        try self.holder.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(holder_left) },
            .top = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
            .width = .{ .cells = @floatFromInt(field_width) },
        });
        try self.badge.setStyle(.{
            .display = if (show_badge) null else .none,
            .left = .{ .cells = @floatFromInt(badge_left) },
            .width = .{ .cells = @floatFromInt(badge_width + 2) },
            .background = self.badge_background,
            .color = self.badge_foreground,
        });
        if (show_badge) try self.badge.setTextContent(self.badge_text.items);
        if (self.controls) |controls| try controls.setStyle(.{
            .display = if (show_controls) null else .none,
            .left = .{ .cells = @floatFromInt(width -| button_width -| 11) },
            .width = .{ .cells = 10 },
        });
        if (self.button) |button| {
            if (!show_button and self.toolbarFocused()) self.pending_focus = true;
            const checked = self.more_filters_checked;
            const colors = self.palette;
            try button.setStyle(.{
                .display = if (show_button) null else .none,
                .left = .{ .cells = @floatFromInt(button_left) },
                .color = if (checked and colors != null) colors.?.color("inputOption.activeForeground", .{ 255, 255, 255 }) else self.input.color,
                .background = if (checked and colors != null) colors.?.color("inputOption.activeBackground", .{ 0, 85, 125 }) else self.input.background,
            });
            if (checked) try button.addClass(css.Class.checked) else button.removeClass(css.Class.checked);
            if (show_button) {
                const icon = @import("../../../../platform/theme/common/iconPresentation.zig").codicon(@import("../../../../base/common/codicons.zig").Codicon.filter, "+");
                try button.setTextContent(if (colors) |palette| palette.icon(icon) else icon.fallback);
                try button.setAttribute("aria-label", action.?.title);
            }
        }
        try self.input.render(field_width);
        if (self.pending_focus) {
            self.pending_focus = false;
            if (!self.input.currentNode().?.focus()) try root.setStyleField(.display, .none);
        }
    }

    fn from(context: ?*anyopaque) *FilterWidget {
        return @ptrCast(@alignCast(context.?));
    }

    fn onFocus(context: ?*anyopaque, _: *ui.FocusEvent) void {
        from(context).focus_key.set(.{ .boolean = true });
    }

    fn onBlur(context: ?*anyopaque, _: *ui.FocusEvent) void {
        const self = from(context);
        self.history_index = null;
        self.focus_key.reset();
    }

    fn onFocusOut(context: ?*anyopaque, event: *ui.FocusEvent) void {
        const self = from(context);
        if (self.compact or self.always_visible) return;
        const root = self.element orelse return;
        if (event.related_target) |next| if (root.contains(next)) return;
        root.setStyleField(.display, .none) catch {};
    }

    fn onToolbarFocus(context: ?*anyopaque, _: *ui.FocusEvent) void {
        const self = from(context);
        const button = self.button orelse return;
        if (self.toolbarFocused()) {
            button.addClass(css.Class.focused) catch {};
        } else button.removeClass(css.Class.focused);
    }

    fn showDropdown(self: *FilterWidget, press: bool) !void {
        const button = self.button orelse return;
        const services = self.toolbar_services orelse return;
        const menu = try context_menu.Menu.init(self.allocator, @as(u8, 0), struct {
            fn run(_: *u8, _: []const u8) !void {}
        }.run);
        errdefer menu.deinit();
        // The popup owns a separate resolution. Context changes refresh
        // the live toolbar and can release its action arena during a command.
        try menu.appendMenuActions(services.menu, view_filter_submenu, self.scope.?.asContext(), false);
        try services.popup.showContextMenu(menu, .rect(button.boundingRect(), press));
    }

    fn onToolbarPress(context: ?*anyopaque, event: *ui.MouseEvent) void {
        if (event.button != .left or event.default_prevented) return;
        const self = from(context);
        event.preventDefault();
        event.stopPropagation();
        if (self.button.?.focus()) self.showDropdown(true) catch {};
    }

    fn onToolbarKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self = from(context);
        if (event.default_prevented or event.mods.ctrl or event.mods.alt) return;
        if (event.key == .backtab or (event.key == .tab and event.mods.shift)) {
            self.focus();
        } else if (event.key == .enter or (event.key == .char and event.key.char == ' ')) {
            self.showDropdown(false) catch {};
        } else switch (event.key) {
            .home, .end, .left, .right => {},
            else => return,
        }
        event.preventDefault();
        event.stopPropagation();
    }

    fn onChange(context: ?*anyopaque, _: []const u8) void {
        const self = from(context);
        self.history_index = null;
        self.input.render(self.input.last_width) catch {};
        const task = &self.delayed_filter_update;
        task.context = self;
        task.schedule(@import("../../../../base/common/async.zig").nowMs(task.queue.?.workerIo()) + delay_ms);
    }

    fn onDidInputChange(context: *anyopaque, _: i64, _: bool) bool {
        const self: *FilterWidget = @ptrCast(@alignCast(context));
        const value = self.getFilterText();
        if (self.history_index == null) self.addToHistory(value) catch {};
        self.on_did_change_filter_text.fire(value) catch {};
        return true;
    }

    fn onAccept(context: ?*anyopaque) void {
        const self = from(context);
        self.on_did_accept_filter_text.fire({}) catch {};
    }

    fn onEscape(context: ?*anyopaque) void {
        from(context).clearFilterText() catch {};
        onAccept(context);
    }

    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self = from(context);
        if (event.kind != .move or self.input.mouse_selecting) self.input.render(self.input.last_width) catch {};
    }

    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self = from(context);
        if (event.default_prevented) {
            // InputBox also handles caret moves without a value change.
            if (self.hasFocus()) self.input.render(self.input.last_width) catch {};
            return;
        }
        if (event.mods.ctrl or event.mods.alt) return;
        if (event.key == .tab and !event.mods.shift and self.moreFilters() != null) {
            if (self.button.?.focus()) {
                event.stopPropagation();
                event.preventDefault();
            }
            return;
        }
        if (event.key != .up and event.key != .down) return;
        self.navigateFilterHistory(if (event.key == .up) -1 else 1) catch {};
        event.stopPropagation();
        event.preventDefault();
    }

    pub fn addToHistory(self: *FilterWidget, text: []const u8) !void {
        if (text.len == 0) return;
        const copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(copy);
        var index: usize = 0;
        while (index < self.history.items.len) {
            if (std.mem.eql(u8, self.history.items[index], text)) {
                const removed = self.history.orderedRemove(index);
                self.allocator.free(removed);
            } else {
                index += 1;
            }
        }
        try self.history.append(self.allocator, copy);
        while (self.history.items.len > 100) {
            const removed = self.history.orderedRemove(0);
            self.allocator.free(removed);
        }
    }

    fn navigateFilterHistory(self: *FilterWidget, delta: isize) !void {
        if (self.history.items.len == 0) return;
        if (delta < 0) {
            if (self.history_index) |index| {
                self.history_index = if (index > 0) index - 1 else 0;
            } else if (self.getFilterText().len > 0) {
                try self.addToHistory(self.getFilterText());
                if (self.history.items.len < 2) return;
                self.history_index = self.history.items.len - 2;
            } else {
                self.history_index = self.history.items.len - 1;
            }
            if (self.history_index) |index| try self.setFilterText(self.history.items[index]);
        } else if (self.history_index) |index| {
            if (index + 1 < self.history.items.len) {
                self.history_index = index + 1;
                try self.setFilterText(self.history.items[index + 1]);
            } else {
                self.history_index = null;
                try self.setFilterText("");
            }
        }
    }
};
