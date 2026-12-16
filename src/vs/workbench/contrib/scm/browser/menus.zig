// Port of src/vs/workbench/contrib/scm/browser/menus.ts.
// The terminal group row has one inline action slot. Its menu and context live
// with the visible repository's group subscriptions, independently of rows.
const std = @import("std");
const menus = @import("../../../../platform/actions/common/menuService.zig");
const ids = @import("../../../../platform/actions/common/actions.zig").menu_ids;
const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const Group = @import("../common/scm.zig").ISCMResourceGroup;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;

pub const SCMMenusItem = struct {
    group: *Group,
    parent: keys.IContextKeyService,
    menu: *menus.Menu,
    metadata: Subscription,

    pub fn create(allocator: std.mem.Allocator, service: *menus.MenuService, parent: keys.IContextKeyService, group: *Group) !*SCMMenusItem {
        const self = try allocator.create(SCMMenusItem);
        errdefer allocator.destroy(self);
        self.group = group;
        self.parent = parent;
        self.menu = try service.createMenuWithOptions(allocator, ids.SCMResourceGroupContext, .{ .context = self, .get_value = getValue }, .{ .should_forward_args = true });
        errdefer self.disposeMenu();
        self.metadata = try group.on_did_change.listenSignal(self, groupChanged);
        return self;
    }

    fn getValue(context: *anyopaque, key: []const u8) keys.ContextKeyValue {
        const self: *SCMMenusItem = @ptrCast(@alignCast(context));
        const group = self.group;
        if (std.mem.eql(u8, key, "scmProvider")) return .{ .string = group.provider.provider_id };
        if (std.mem.eql(u8, key, "scmResourceGroup")) return .{ .string = group.id };
        if (std.mem.eql(u8, key, "multiDiffEditorEnableViewChanges")) return .{ .boolean = group.multi_diff_editor_enable_view_changes };
        if (std.mem.eql(u8, key, "scmResourceGroupState")) {
            if (group.context_value) |value| return .{ .string = value };
        }
        return self.parent.getContextKeyValue(key);
    }

    fn groupChanged(self: *SCMMenusItem) !void {
        try self.menu.refresh();
        try self.menu.onDidChange.fire({});
    }

    pub fn primaryAction(self: *const SCMMenusItem) ?*const menus.MenuItemAction {
        for (self.menu.getActions()) |section| {
            if (!std.mem.eql(u8, section.id, "inline")) continue;
            for (section.actions) |action| {
                const item = menus.MenuItemAction.from(action) orelse continue;
                if (!item.hidden) return item;
            }
        }
        return null;
    }

    fn disposeMenu(self: *SCMMenusItem) void {
        const allocator = self.menu.allocator;
        self.menu.deinit();
        allocator.destroy(self.menu);
    }

    pub fn destroy(self: *SCMMenusItem) void {
        const allocator = self.menu.allocator;
        self.metadata.dispose();
        self.disposeMenu();
        allocator.destroy(self);
    }
};
