// Port of src/vs/workbench/contrib/scm/browser/menus.ts.
// The visible repository's group subscriptions own both group and resource
// menus. Resource rows borrow menus, never a provider's transient context string.
const std = @import("std");
const menus = @import("../../../../platform/actions/common/menuService.zig");
const ids = @import("../../../../platform/actions/common/actions.zig").menu_ids;
const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const Resource = @import("../common/scm.zig").ISCMResource;
const Config = @import("scmViewPane.zig").Config;
const Group = @import("../common/scm.zig").ISCMResourceGroup;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;

pub const SCMMenusItem = struct {
    group: *Group,
    parent: keys.IContextKeyService,
    menu: *menus.Menu,
    metadata: Subscription,
    config: *const Config,
    generic_resource_menu: ?*ResourceMenu = null,
    contextual_resource_menus: std.StringHashMapUnmanaged(*ResourceMenu) = .empty,

    const ResourceMenu = struct {
        owner: *SCMMenusItem,
        state: ?[]const u8,
        menu: *menus.Menu,
        changed: Subscription,

        fn create(owner: *SCMMenusItem, state: ?[]const u8) !*ResourceMenu {
            const allocator = owner.menu.allocator;
            const self = try allocator.create(ResourceMenu);
            errdefer allocator.destroy(self);
            self.owner = owner;
            self.state = if (state) |value| try allocator.dupe(u8, value) else null;
            errdefer if (self.state) |value| allocator.free(value);
            self.menu = try owner.menu.service.createMenuWithOptions(allocator, ids.SCMResourceContext, owner.parent.getContext().overlay(self, resourceValue), .{ .should_forward_args = true });
            errdefer {
                self.menu.deinit();
                allocator.destroy(self.menu);
            }
            self.changed = try self.menu.onDidChange.listenSignal(owner, resourceChanged);
            return self;
        }

        fn resourceValue(context: *anyopaque, key: []const u8) keys.ContextKeyValue {
            const self: *ResourceMenu = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, key, "scmResourceState")) {
                if (self.state) |value| return .{ .string = value };
            }
            const owner = self.owner;
            if (std.mem.eql(u8, key, "gitFreshRepository")) return .{ .boolean = owner.group.provider.fresh_repository };
            if (std.mem.eql(u8, key, "config.git.showInlineOpenFileAction")) return .{ .boolean = owner.config.inline_open_file_action };
            if (std.mem.eql(u8, key, "config.git.openDiffOnClick")) return .{ .boolean = owner.config.open_diff_on_click };
            return getValue(owner, key);
        }

        fn destroy(self: *ResourceMenu) void {
            const allocator = self.menu.allocator;
            self.changed.dispose();
            self.menu.deinit();
            allocator.destroy(self.menu);
            if (self.state) |value| allocator.free(value);
            allocator.destroy(self);
        }
    };

    pub fn getResourceMenu(self: *SCMMenusItem, resource: *const Resource) !*menus.Menu {
        const state = resource.context_value orelse {
            if (self.generic_resource_menu == null) self.generic_resource_menu = try ResourceMenu.create(self, null);
            return self.generic_resource_menu.?.menu;
        };
        if (self.contextual_resource_menus.get(state)) |item| return item.menu;
        const item = try ResourceMenu.create(self, state);
        errdefer item.destroy();
        try self.contextual_resource_menus.put(self.menu.allocator, item.state.?, item);
        return item.menu;
    }

    pub fn refreshResourceMenus(self: *SCMMenusItem) !void {
        if (self.generic_resource_menu) |item| try item.menu.refresh();
        var items = self.contextual_resource_menus.valueIterator();
        while (items.next()) |item| try item.*.menu.refresh();
    }

    fn resourceChanged(self: *SCMMenusItem) !void {
        try self.menu.onDidChange.fire({});
    }

    pub fn create(allocator: std.mem.Allocator, service: *menus.MenuService, parent: keys.IContextKeyService, group: *Group, config: *const Config) !*SCMMenusItem {
        const self = try allocator.create(SCMMenusItem);
        errdefer allocator.destroy(self);
        self.* = .{ .group = group, .parent = parent, .config = config, .menu = undefined, .metadata = undefined };
        self.menu = try service.createMenuWithOptions(allocator, ids.SCMResourceGroupContext, parent.getContext().overlay(self, getValue), .{ .should_forward_args = true });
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
        try self.refreshResourceMenus();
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
        if (self.generic_resource_menu) |item| item.destroy();
        var items = self.contextual_resource_menus.valueIterator();
        while (items.next()) |item| item.*.destroy();
        self.contextual_resource_menus.deinit(allocator);
        self.disposeMenu();
        allocator.destroy(self);
    }
};
