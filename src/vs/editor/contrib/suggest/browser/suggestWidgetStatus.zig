// Port of `src/vs/editor/contrib/suggest/browser/suggestWidgetStatus.ts`.
// The two action bars use text-only terminal buttons bound to MenuService.
const std = @import("std");
const ui = @import("ui");
const actions = @import("../../../../platform/actions/common/actions.zig");
const menus = @import("../../../../platform/actions/common/menuService.zig");
const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const css = @import("media/suggest_css.zig");
const details = @import("suggestWidgetDetails.zig");
const Widget = @import("suggestWidget.zig").SuggestWidget;

pub const status_bar_menu = actions.MenuId{ .id = "suggestWidgetStatusBar" };

pub const SuggestWidgetStatus = struct {
    owner: *Widget,
    service: ?*menus.MenuService = null,
    menu: ?*menus.Menu = null,

    fn getValue(context: *anyopaque, key: []const u8) keys.ContextKeyValue {
        const self: *SuggestWidgetStatus = @ptrCast(@alignCast(context));
        const selected = self.owner.model.selectedItem();
        if (std.mem.eql(u8, key, "suggestWidgetHasFocusedSuggestion")) return .{ .boolean = selected != null };
        if (std.mem.eql(u8, key, "suggestWidgetDetailsVisible")) return .{ .boolean = self.owner.details.isVisible() };
        if (std.mem.eql(u8, key, "suggestionInsertMode")) return .{ .string = if (self.owner.model.insert_mode_replace) "replace" else "insert" };
        if (std.mem.eql(u8, key, "suggestionHasInsertAndReplaceRange")) {
            const item = selected orelse return .{ .boolean = false };
            const insert = item.insert_range orelse return .{ .boolean = false };
            const replace = item.range orelse return .{ .boolean = false };
            return .{ .boolean = insert.endColumn != replace.endColumn or insert.endLineNumber != replace.endLineNumber };
        }
        if (std.mem.eql(u8, key, "suggestionCanResolve")) {
            if (selected) |item| {
                const providers = self.owner.model.active_providers;
                if (item.provider_index < providers.len) {
                    const provider = providers[item.provider_index];
                    if (provider.resolve_completion_item != null or provider.request_resolve_completion_item != null) return .{ .boolean = true };
                }
            }
            return .{ .boolean = details.canExpandCompletionItem(selected) };
        }
        return .undefined_value;
    }

    pub fn show(self: *SuggestWidgetStatus) !void {
        const service = self.service orelse return;
        if (self.menu != null) return self.refresh();
        self.menu = try service.createMenu(self.owner.allocator, status_bar_menu, .{ .context = self, .get_value = getValue });
        errdefer self.hide();
        _ = try self.menu.?.onDidChange.listen(self, onChange);
    }

    fn onChange(_: void, self: *SuggestWidgetStatus) !void {
        self.owner.host.request_frame(self.owner.host.context);
    }

    pub fn refresh(self: *SuggestWidgetStatus) !void {
        if (self.menu) |menu| try menu.refresh();
    }

    pub fn hide(self: *SuggestWidgetStatus) void {
        if (self.menu) |menu| {
            self.menu = null;
            menu.deinit();
            self.owner.allocator.destroy(menu);
        }
    }

    pub fn render(self: *SuggestWidgetStatus, node: *ui.Node) !void {
        node.clearChildren();
        const menu = self.menu orelse return;
        const left = try css.append(node, .div, .status_actions);
        const right = try css.append(node, .div, .status_actions);
        for (menu.getActions()) |group| {
            const bar = if (std.mem.eql(u8, group.id, "left")) left else right;
            for (group.actions) |*action| {
                if (bar.firstChild() != null) _ = try bar.appendChild(try node.ownerDocument().createText(", "));
                const button = try css.append(bar, .span, .action_label);
                try button.setTextContent(action.label());
                try button.setHoverStyle(.{ .underline = true });
                try button.setAttribute("data-command", action.id());
                try button.addEventListener(.{ .context = self, .mouse_down = details.stop, .click = click });
            }
        }
    }

    fn click(context: ?*anyopaque, event: *ui.MouseEvent) void {
        details.stop(null, event);
        const self: *SuggestWidgetStatus = @ptrCast(@alignCast(context orelse return));
        // A context change can replace the menu's action arena between
        // rendering a button and receiving the click.
        const menu = self.menu orelse return;
        const id = (event.current_target orelse return).getAttribute("data-command") orelse return;
        for (menu.getActions()) |group| {
            for (group.actions) |action| {
                if (!std.mem.eql(u8, action.id(), id)) continue;
                if (action.enabled()) action.run(action.context, null) catch {};
                return;
            }
        }
    }
};
