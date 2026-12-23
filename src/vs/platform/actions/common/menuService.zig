// Port of `src/vs/platform/actions/common/menuService.ts` (the portable menu
// resolution pipeline).
//
// Terminal adaptations and current scope:
// - `MenuService` is bound to explicit `MenuRegistry`/`CommandRegistry`
//   instances. `when`/`precondition`/`toggled` evaluation takes an `IContext`
//   with the originating service's change event. Each live menu subscribes
//   for its lifetime. The upstream listener is lazy and debounced.
// - The terminal action exposes a borrowed shortcut label to the context
//   menu and floating menu views. Only those views request a lookup.
// - Actions own their backing structs in the returned `Menu` arena.
const std = @import("std");
const support_sort = @import("../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../base/common/event.zig").Emitter;
const ArrayList = std.ArrayList;
const actions = @import("actions.zig");
const action_module = @import("../../action/common/action.zig");
const commands = @import("../../commands/common/commands.zig");
const contextkey = @import("../../contextkey/common/contextkey.zig");
const base_actions = @import("../../../base/common/actions.zig");
const storage_mod = @import("../../storage/common/storage.zig");
const CommandKeybindingLabels = @import("../../keybinding/common/keybinding.zig").CommandKeybindingLabels;
const StorageService = storage_mod.StorageService;
const StorageScope = storage_mod.StorageScope;
const StorageTarget = storage_mod.StorageTarget;

pub const menu_service_id = @import("../../instantiation/common/instantiation.zig").ServiceIdentifier(MenuService, "menuService");

const IAction = base_actions.IAction;
const MenuId = actions.MenuId;
const MenuEntry = actions.MenuEntry;
const MenuRegistry = actions.MenuRegistry;
const ICommandAction = action_module.ICommandAction;

pub const MenuGroup = struct {
    id: []const u8,
    title: ?[]const u8,
    actions: []const IAction,
};

pub const MenuActionOptions = struct {
    render_short_title: bool = false,
    arg: ?[]const u8 = null,
    args: []const []const u8 = &.{},
    should_forward_args: bool = false,
    // Scoped invoker for a menu with a captured command context.
    invoker: ?CommandInvoker = null,
};

pub const CommandInvoker = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, command_id: []const u8, args: []const []const u8) anyerror!void,
};

pub const MenuActions = struct {
    arena: std.heap.ArenaAllocator,
    groups: []const MenuGroup,

    pub fn deinit(self: *MenuActions) void {
        self.arena.deinit();
    }
};

pub const Menu = struct {
    allocator: Allocator,
    service: *MenuService,
    id: MenuId,
    context: contextkey.IContext,
    options: MenuActionOptions = .{},
    arena: std.heap.ArenaAllocator,
    groups: []const MenuGroup,
    menu_ids: std.StringHashMap(void),
    context_keys: std.StringHashMap(void),
    onDidChange: Emitter(void),
    registry_listener: usize,
    context_listener: ?@import("../../../base/common/event.zig").SignalSubscription = null,

    pub fn deinit(self: *Menu) void {
        self.service.registry.on_did_change.unlisten(self.registry_listener);
        if (self.context_listener) |listener| listener.dispose();
        self.onDidChange.deinit();
        freeMenuIds(self.allocator, &self.menu_ids);
        freeMenuIds(self.allocator, &self.context_keys);
        self.arena.deinit();
    }

    pub fn getActions(self: *const Menu) []const MenuGroup {
        return self.groups;
    }

    /// Rebuilds the menu from the registry. Upstream also recomputes when
    /// context keys change; the terminal host has no observable
    /// `IContextKeyService` yet, so only registry changes are tracked.
    pub fn refresh(self: *Menu) !void {
        self.arena.deinit();
        self.arena = std.heap.ArenaAllocator.init(self.allocator);
        freeMenuIds(self.allocator, &self.menu_ids);
        freeMenuIds(self.allocator, &self.context_keys);
        self.groups = try self.service.buildGroups(self.arena.allocator(), self.id, self.context, &self.menu_ids, &self.context_keys, self.options);
    }

    fn onRegistryChange(event: actions.MenuChangeEvent, menu: *Menu) anyerror!void {
        if (!menu.menu_ids.contains(event.menu.id)) return;
        menu.refresh() catch {};
        try menu.onDidChange.fire({});
    }

    /// Context keys drive visibility/precondition/toggled state. Refresh only
    /// when a changed key is one the menu actually depends on (upstream
    /// `affectsSome`).
    fn onContextChange(event: contextkey.ContextKeyChangeEvent, menu: *Menu) anyerror!void {
        var affected = false;
        var iterator = menu.context_keys.iterator();
        while (iterator.next()) |entry| {
            const single = [_][]const u8{entry.key_ptr.*};
            if (event.affectsSome(&single)) {
                affected = true;
                break;
            }
        }
        if (!affected) return;
        menu.refresh() catch {};
        try menu.onDidChange.fire({});
    }
};

pub const MenuItemAction = struct {
    item: ICommandAction,
    enabled: bool,
    checked: ?bool,
    hidden: bool,
    is_modified_from_default: bool,
    label: []const u8,
    keybindings: ?CommandKeybindingLabels = null,
    tooltip: []const u8,
    group_title: ?[]const u8,
    alt: ?*const IAction = null,
    command_registry: ?*commands.CommandRegistry,
    menu: MenuId,
    hide_state: *MenuHideState,
    allocator: Allocator,
    options: MenuActionOptions,
    invoker: ?CommandInvoker,

    pub fn runWithArgs(self: *MenuItemAction, forwarded: []const []const u8) !void {
        // Executing the command can rebuild the menu and dispose this action.
        const allocator = self.allocator;
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(allocator);
        if (self.options.args.len > 0) {
            try args.appendSlice(allocator, self.options.args);
        } else if (self.options.arg) |arg| {
            try args.append(allocator, arg);
        }
        if (self.options.should_forward_args) try args.appendSlice(allocator, forwarded);
        if (self.invoker) |invoker| {
            try invoker.run(invoker.context, self.item.id, args.items);
            return;
        }
        const registry = self.command_registry orelse return;
        _ = try registry.execute(self.item.id);
    }

    pub fn runWithArgument(self: *const MenuItemAction, argument: commands.CommandArgument) !void {
        const registry = self.command_registry orelse return;
        if (self.options.should_forward_args) {
            _ = try registry.executeWithArgument(self.item.id, argument);
        } else {
            _ = try registry.execute(self.item.id);
        }
    }

    pub fn toggleHidden(self: *MenuItemAction) void {
        self.hide_state.updateHidden(self.menu, self.item.id, !self.hide_state.isHidden(self.menu, self.item.id));
    }

    pub fn from(action: IAction) ?*const MenuItemAction {
        return if (action.kind == .menu_item_action) @ptrCast(@alignCast(action.context)) else null;
    }

    pub fn interface(self: *MenuItemAction) IAction {
        return .{
            .kind = .menu_item_action,
            .context = self,
            .get_id = getId,
            .get_label = getLabel,
            .get_tooltip = getTooltip,
            .get_class = getClass,
            .get_enabled = getEnabled,
            .get_checked = getChecked,
            .alt = self.alt,
            .run = run,
        };
    }

    fn getId(context: *anyopaque) []const u8 {
        const self: *MenuItemAction = @ptrCast(@alignCast(context));
        return self.item.id;
    }

    fn getLabel(context: *anyopaque) []const u8 {
        const self: *MenuItemAction = @ptrCast(@alignCast(context));
        return self.label;
    }

    fn getTooltip(context: *anyopaque) []const u8 {
        const self: *MenuItemAction = @ptrCast(@alignCast(context));
        return self.tooltip;
    }

    /// Mirror the view's lookupKeybinding(action.id). Registry and context
    /// notifications can rebuild invisible menus without resolving shortcuts.
    pub fn keybindingLabel(self: *const MenuItemAction) ?[]const u8 {
        const bindings = self.keybindings orelse return null;
        return bindings.lookup(bindings.context, self.item.id);
    }

    fn getClass(_: *anyopaque) ?[]const u8 {
        return null;
    }

    fn getEnabled(context: *anyopaque) bool {
        const self: *MenuItemAction = @ptrCast(@alignCast(context));
        return self.enabled;
    }

    fn getChecked(context: *anyopaque) ?bool {
        const self: *MenuItemAction = @ptrCast(@alignCast(context));
        return self.checked;
    }

    fn run(context: *anyopaque, _: ?*const anyopaque) anyerror!void {
        const self: *MenuItemAction = @ptrCast(@alignCast(context));
        try self.runWithArgs(&.{});
    }
};

pub const SubmenuItemAction = struct {
    id: []const u8,
    title: []const u8,
    actions: []const IAction,
    checked: ?bool,
    group_title: ?[]const u8,
    /// Upstream `ISubmenuItem.icon`: the submenu's own icon, used when it
    /// renders as a toolbar dropdown (for example the output log-level menu).
    icon: ?action_module.Icon = null,
    /// Upstream `ISubmenuItem.isSelection`: render the submenu as a select
    /// control instead of a dropdown action (the output channel selector).
    is_selection: bool = false,

    pub fn from(action: IAction) ?*const SubmenuItemAction {
        return if (action.kind == .submenu_item_action) @ptrCast(@alignCast(action.context)) else null;
    }

    pub fn interface(self: *SubmenuItemAction) IAction {
        return .{
            .kind = .submenu_item_action,
            .context = self,
            .get_id = getId,
            .get_label = getLabel,
            .get_tooltip = getTooltip,
            .get_class = getClass,
            .get_enabled = getEnabled,
            .get_checked = getChecked,
            .run = run,
        };
    }

    fn getId(context: *anyopaque) []const u8 {
        const self: *SubmenuItemAction = @ptrCast(@alignCast(context));
        return self.id;
    }

    fn getLabel(context: *anyopaque) []const u8 {
        const self: *SubmenuItemAction = @ptrCast(@alignCast(context));
        return self.title;
    }

    fn getTooltip(_: *anyopaque) []const u8 {
        return "";
    }

    fn getClass(_: *anyopaque) ?[]const u8 {
        return "submenu";
    }

    fn getEnabled(_: *anyopaque) bool {
        return true;
    }

    fn getChecked(context: *anyopaque) ?bool {
        const self: *SubmenuItemAction = @ptrCast(@alignCast(context));
        return self.checked;
    }

    fn run(_: *anyopaque, _: ?*const anyopaque) anyerror!void {}
};

/// In-memory view of the persisted "hidden menu items" state. Upstream stores
/// this in the profile storage (`menu.hiddenCommands`) and reloads it on change;
/// the terminal host has no storage service yet, so the state lives in memory
/// for the session and `MenuService.deinit` releases it.
pub const MenuHideState = struct {
    pub const storage_key = "menu.hiddenCommands";

    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    hidden: std.StringHashMap(std.StringHashMap(bool)),
    defaults: std.StringHashMap(std.StringHashMap(bool)),
    storage: ?*StorageService = null,

    pub fn init(allocator: Allocator) MenuHideState {
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .hidden = std.StringHashMap(std.StringHashMap(bool)).init(allocator),
            .defaults = std.StringHashMap(std.StringHashMap(bool)).init(allocator),
        };
    }

    /// Loads the persisted `Record<menuId, commandId[]>` state from the
    /// profile storage, matching upstream `menu.hiddenCommands`.
    pub fn initWithStorage(allocator: Allocator, storage: *StorageService) MenuHideState {
        var self = init(allocator);
        self.storage = storage;
        self.load() catch {};
        return self;
    }

    fn load(self: *MenuHideState) !void {
        const storage = self.storage orelse return;
        const raw = storage.get(storage_key, .profile, null) orelse return;
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{}) catch return;
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |object| object,
            else => return,
        };
        var iterator = object.iterator();
        while (iterator.next()) |entry| {
            const command_list = switch (entry.value_ptr.*) {
                .array => |array| array,
                else => continue,
            };
            for (command_list.items) |command| {
                const id = switch (command) {
                    .string => |text| text,
                    else => continue,
                };
                if (self.hidden.getPtr(entry.key_ptr.*) == null) {
                    const key = try self.arena.allocator().dupe(u8, entry.key_ptr.*);
                    try self.hidden.put(key, std.StringHashMap(bool).init(self.allocator));
                }
                const map = self.hidden.getPtr(entry.key_ptr.*).?;
                try map.put(try self.arena.allocator().dupe(u8, id), true);
            }
        }
    }

    fn persist(self: *MenuHideState) void {
        const storage = self.storage orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const arena_allocator = arena.allocator();

        var root = std.json.ObjectMap{};
        var menus = self.hidden.iterator();
        while (menus.next()) |entry| {
            var array: std.json.Array = .init(arena_allocator);
            var commands_iter = entry.value_ptr.iterator();
            while (commands_iter.next()) |command| {
                array.append(.{ .string = command.key_ptr.* }) catch return;
            }
            root.put(arena_allocator, entry.key_ptr.*, .{ .array = array }) catch return;
        }

        var out: std.Io.Writer.Allocating = .init(arena_allocator);
        defer out.deinit();
        std.json.Stringify.value(std.json.Value{ .object = root }, .{}, &out.writer) catch return;
        storage.store(storage_key, .{ .string = out.written() }, .profile, .machine) catch return;
    }

    pub fn deinit(self: *MenuHideState) void {
        var hidden_iterator = self.hidden.valueIterator();
        while (hidden_iterator.next()) |map| map.deinit();
        self.hidden.deinit();
        self.arena.deinit();
        var defaults_iterator = self.defaults.valueIterator();
        while (defaults_iterator.next()) |map| map.deinit();
        self.defaults.deinit();
    }

    pub fn setDefaultState(self: *MenuHideState, menu: MenuId, command_id: []const u8, hidden: bool) void {
        const map = self.defaults.getOrPut(menu.id) catch return;
        if (!map.found_existing) map.value_ptr.* = std.StringHashMap(bool).init(self.allocator);
        map.value_ptr.put(command_id, hidden) catch {};
    }

    pub fn isHidden(self: *MenuHideState, menu: MenuId, command_id: []const u8) bool {
        const hidden_by_default = self.isHiddenByDefault(menu, command_id);
        const state = if (self.hidden.getPtr(menu.id)) |map| map.get(command_id) orelse false else false;
        return if (hidden_by_default) !state else state;
    }

    pub fn isModifiedFromDefault(self: *MenuHideState, menu: MenuId, command_id: []const u8) bool {
        return self.isHidden(menu, command_id) != self.isHiddenByDefault(menu, command_id);
    }

    pub fn updateHidden(self: *MenuHideState, menu: MenuId, command_id: []const u8, hidden: bool) void {
        const hidden_by_default = self.isHiddenByDefault(menu, command_id);
        const value = if (hidden_by_default) !hidden else hidden;
        if (self.hidden.getPtr(menu.id) == null) {
            const key = self.arena.allocator().dupe(u8, menu.id) catch return;
            self.hidden.put(key, std.StringHashMap(bool).init(self.allocator)) catch return;
        }
        const map = self.hidden.getPtr(menu.id).?;
        if (value) {
            const command_key = self.arena.allocator().dupe(u8, command_id) catch return;
            map.put(command_key, true) catch return;
        } else {
            _ = map.fetchRemove(command_id);
            if (map.count() == 0) {
                if (self.hidden.fetchRemove(menu.id)) |removed| {
                    var removed_map = removed.value;
                    removed_map.deinit();
                }
            }
        }
        self.persist();
    }

    pub fn reset(self: *MenuHideState, menu: ?MenuId) void {
        if (menu) |id| {
            if (self.hidden.fetchRemove(id.id)) |removed| {
                var removed_map = removed.value;
                removed_map.deinit();
            }
            self.persist();
            return;
        }
        var iterator = self.hidden.valueIterator();
        while (iterator.next()) |map| map.deinit();
        self.hidden.clearRetainingCapacity();
        self.persist();
    }

    fn isHiddenByDefault(self: *MenuHideState, menu: MenuId, command_id: []const u8) bool {
        if (self.defaults.getPtr(menu.id)) |map| return map.get(command_id) orelse false;
        return false;
    }
};

fn addMenuId(allocator: Allocator, set: *std.StringHashMap(void), id: MenuId) !void {
    if (set.contains(id.id)) return;
    const owned = try allocator.dupe(u8, id.id);
    errdefer allocator.free(owned);
    try set.put(owned, {});
}

fn collectEntryKeys(allocator: Allocator, set: *std.StringHashMap(void), entry: *const MenuEntry) !void {
    const when = switch (entry.*) {
        .command => |item| item.when,
        .submenu => |item| item.when,
    };
    if (when) |expression| try addKeys(allocator, set, expression);
    switch (entry.*) {
        .command => |item| {
            if (item.command.precondition) |expression| try addKeys(allocator, set, expression);
            if (item.command.toggled) |expression| try addKeys(allocator, set, expression);
            if (item.command.toggle_info) |info| try addKeys(allocator, set, info.condition);
        },
        .submenu => |item| {
            if (item.toggled) |expression| try addKeys(allocator, set, expression);
        },
    }
}

fn addKeys(allocator: Allocator, set: *std.StringHashMap(void), expression: *const contextkey.Expr) !void {
    const keys = try expression.keys(allocator);
    defer allocator.free(keys);
    for (keys) |key| {
        if (set.contains(key)) continue;
        const owned = try allocator.dupe(u8, key);
        errdefer allocator.free(owned);
        try set.put(owned, {});
    }
}

fn freeMenuIds(allocator: Allocator, set: *std.StringHashMap(void)) void {
    var iterator = set.iterator();
    while (iterator.next()) |entry| allocator.free(entry.key_ptr.*);
    set.deinit();
    set.* = std.StringHashMap(void).init(allocator);
}

pub const MenuService = struct {
    allocator: Allocator,
    registry: *MenuRegistry,
    command_registry: ?*commands.CommandRegistry,
    hide_state: MenuHideState,
    keybindings: ?CommandKeybindingLabels = null,
    invoker: ?CommandInvoker = null,

    pub fn initWithKeybindings(
        allocator: Allocator,
        registry: *MenuRegistry,
        command_registry: ?*commands.CommandRegistry,
        keybindings: CommandKeybindingLabels,
    ) MenuService {
        var service = init(allocator, registry, command_registry);
        service.keybindings = keybindings;
        return service;
    }

    pub fn resetHiddenStates(self: *MenuService, menu: ?MenuId) void {
        self.hide_state.reset(menu);
    }

    pub fn init(allocator: Allocator, registry: *MenuRegistry, command_registry: ?*commands.CommandRegistry) MenuService {
        return .{
            .allocator = allocator,
            .registry = registry,
            .command_registry = command_registry,
            .hide_state = MenuHideState.init(allocator),
        };
    }

    pub fn initWithStorage(allocator: Allocator, registry: *MenuRegistry, command_registry: ?*commands.CommandRegistry, storage: *StorageService) MenuService {
        return .{
            .allocator = allocator,
            .registry = registry,
            .command_registry = command_registry,
            .hide_state = MenuHideState.initWithStorage(allocator, storage),
        };
    }

    pub fn deinit(self: *MenuService) void {
        self.hide_state.deinit();
    }

    /// One-shot resolution without listeners (upstream `getMenuActions`).
    pub fn getMenuActions(self: *MenuService, allocator: Allocator, id: MenuId, context: contextkey.IContext) !MenuActions {
        return self.getMenuActionsWithOptions(allocator, id, context, .{});
    }

    pub fn getMenuActionsWithOptions(self: *MenuService, allocator: Allocator, id: MenuId, context: contextkey.IContext, options: MenuActionOptions) !MenuActions {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        var menu_ids = std.StringHashMap(void).init(allocator);
        defer freeMenuIds(allocator, &menu_ids);
        var context_keys = std.StringHashMap(void).init(allocator);
        defer freeMenuIds(allocator, &context_keys);
        const groups = try self.buildGroups(arena.allocator(), id, context, &menu_ids, &context_keys, options);
        return .{ .arena = arena, .groups = groups };
    }

    /// Context keys referenced by a menu, in first-seen order; caller frees.
    pub fn getMenuContexts(self: *MenuService, allocator: Allocator, id: MenuId) ![]const []const u8 {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var menu_ids = std.StringHashMap(void).init(allocator);
        defer freeMenuIds(allocator, &menu_ids);
        var context_keys = std.StringHashMap(void).init(allocator);
        defer freeMenuIds(allocator, &context_keys);
        const empty_context = contextkey.IContext{
            .context = @ptrFromInt(1),
            .get_value = emptyGetValue,
        };
        _ = try self.buildGroups(arena.allocator(), id, empty_context, &menu_ids, &context_keys, .{});
        const result = try allocator.alloc([]const u8, context_keys.count());
        var index: usize = 0;
        var iterator = context_keys.iterator();
        while (iterator.next()) |entry| : (index += 1) {
            result[index] = try allocator.dupe(u8, entry.key_ptr.*);
        }
        return result;
    }

    fn emptyGetValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
        return .undefined_value;
    }

    /// Resolves a menu: visibility filtering, upstream sorting/grouping, group
    /// titles, enablement/toggled state and flattened submenus.
    pub fn createMenu(self: *MenuService, allocator: Allocator, id: MenuId, context: contextkey.IContext) !*Menu {
        return self.createMenuWithOptions(allocator, id, context, .{});
    }

    pub fn createMenuWithOptions(self: *MenuService, allocator: Allocator, id: MenuId, context: contextkey.IContext, options: MenuActionOptions) !*Menu {
        const menu = try allocator.create(Menu);
        errdefer allocator.destroy(menu);
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        var menu_ids = std.StringHashMap(void).init(allocator);
        errdefer freeMenuIds(allocator, &menu_ids);
        var context_keys = std.StringHashMap(void).init(allocator);
        errdefer freeMenuIds(allocator, &context_keys);
        const groups = try self.buildGroups(arena.allocator(), id, context, &menu_ids, &context_keys, options);
        menu.* = .{
            .allocator = allocator,
            .service = self,
            .id = id,
            .context = context,
            .options = options,
            .arena = arena,
            .groups = groups,
            .menu_ids = menu_ids,
            .context_keys = context_keys,
            .onDidChange = Emitter(void).init(allocator),
            .registry_listener = try self.registry.on_did_change.listen(menu, Menu.onRegistryChange),
        };
        errdefer self.registry.on_did_change.unlisten(menu.registry_listener);
        if (context.on_did_change_context) |event| menu.context_listener = try event.listenDisposable(menu, Menu.onContextChange);
        return menu;
    }

    fn buildGroups(self: *MenuService, allocator: Allocator, id: MenuId, context: contextkey.IContext, menu_ids: *std.StringHashMap(void), context_keys: *std.StringHashMap(void), options: MenuActionOptions) ![]const MenuGroup {
        try addMenuId(menu_ids.allocator, menu_ids, id);
        var visible: ArrayList(*const MenuEntry) = .empty;
        defer visible.deinit(allocator);
        for (self.registry.getMenuItems(id)) |*entry| {
            try collectEntryKeys(context_keys.allocator, context_keys, entry);
            const when = switch (entry.*) {
                .command => |item| item.when,
                .submenu => |item| item.when,
            };
            if (when) |expression| {
                if (!expression.evaluate(context)) continue;
            }
            try visible.append(allocator, entry);
        }
        stableSortEntries(visible.items);

        var groups: ArrayList(MenuGroup) = .empty;
        var index: usize = 0;
        while (index < visible.items.len) {
            const group_name = groupOf(visible.items[index]);
            const start = index;
            while (index < visible.items.len and std.mem.eql(u8, groupOf(visible.items[index]), group_name)) : (index += 1) {}

            var group_actions: std.ArrayList(IAction) = .empty;
            const group_title = self.registry.getMenuGroupTitle(id, group_name);
            for (visible.items[start..index]) |entry| {
                switch (entry.*) {
                    .command => |item| {
                        self.hide_state.setDefaultState(id, item.command.id, item.is_hidden_by_default);
                        const checked = toggleState(item.command, context);
                        const base_label = if (options.render_short_title and item.command.short_title != null)
                            item.command.short_title.?
                        else
                            item.command.title;
                        const label = if (checked == true) blk: {
                            if (item.command.toggle_info) |info| {
                                if (info.title) |title| break :blk title;
                            }
                            break :blk base_label;
                        } else base_label;
                        const action = try allocator.create(MenuItemAction);
                        action.* = .{
                            .item = item.command,
                            .enabled = if (item.command.precondition) |when| when.evaluate(context) else true,
                            .checked = checked,
                            .hidden = self.hide_state.isHidden(id, item.command.id),
                            .is_modified_from_default = self.hide_state.isModifiedFromDefault(id, item.command.id),
                            .label = label,
                            .keybindings = self.keybindings,
                            .tooltip = commandTooltip(item.command, checked),
                            .group_title = group_title,
                            .command_registry = self.command_registry,
                            .menu = id,
                            .hide_state = &self.hide_state,
                            .allocator = self.allocator,
                            .options = options,
                            .invoker = options.invoker orelse self.invoker,
                        };
                        if (item.alt) |alt| {
                            const alt_action = try allocator.create(MenuItemAction);
                            const alt_checked = toggleState(alt, context);
                            alt_action.* = .{
                                .item = alt,
                                .enabled = if (alt.precondition) |when| when.evaluate(context) else true,
                                .checked = alt_checked,
                                .hidden = self.hide_state.isHidden(id, alt.id),
                                .is_modified_from_default = self.hide_state.isModifiedFromDefault(id, alt.id),
                                .label = if (alt_checked == true) blk: {
                                    if (alt.toggle_info) |info| {
                                        if (info.title) |title| break :blk title;
                                    }
                                    break :blk alt.title;
                                } else alt.title,
                                .keybindings = self.keybindings,
                                .tooltip = commandTooltip(alt, alt_checked),
                                .group_title = group_title,
                                .command_registry = self.command_registry,
                                .menu = id,
                                .hide_state = &self.hide_state,
                                .allocator = self.allocator,
                                .options = options,
                                .invoker = options.invoker orelse self.invoker,
                            };
                            const alt_interface = alt_action.interface();
                            const alt_storage = try allocator.create(IAction);
                            alt_storage.* = alt_interface;
                            action.alt = alt_storage;
                        }
                        try group_actions.append(allocator, action.interface());
                    },
                    .submenu => |submenu| {
                        const submenu_groups = try self.buildGroups(allocator, submenu.submenu, context, menu_ids, context_keys, options);
                        var flattened: std.ArrayList(IAction) = .empty;
                        var first_group = true;
                        for (submenu_groups) |submenu_group| {
                            if (submenu_group.actions.len == 0) continue;
                            if (!first_group) {
                                try flattened.append(allocator, try separator(allocator, null));
                            }
                            first_group = false;
                            try flattened.appendSlice(allocator, submenu_group.actions);
                        }
                        if (flattened.items.len == 0) continue;

                        const action = try allocator.create(SubmenuItemAction);
                        action.* = .{
                            .id = try std.fmt.allocPrint(allocator, "submenuitem.{s}", .{submenu.submenu.id}),
                            .title = submenu.title,
                            .actions = try flattened.toOwnedSlice(allocator),
                            .checked = if (submenu.toggled) |toggled| toggled.evaluate(context) else null,
                            .group_title = group_title,
                            .icon = submenu.icon,
                            .is_selection = submenu.is_selection,
                        };
                        try group_actions.append(allocator, action.interface());
                    },
                }
            }
            if (group_actions.items.len > 0) {
                try groups.append(allocator, .{
                    .id = group_name,
                    .title = group_title,
                    .actions = try group_actions.toOwnedSlice(allocator),
                });
            }
        }
        return groups.toOwnedSlice(allocator);
    }
};

fn separator(allocator: Allocator, label: ?[]const u8) !IAction {
    const value = try allocator.create(base_actions.Separator);
    value.* = .{ .label_text = label };
    return value.interface();
}

fn commandTooltip(command: ICommandAction, checked: ?bool) []const u8 {
    if (checked == true) if (command.toggle_info) |info| if (info.tooltip) |tooltip| return tooltip;
    return command.tooltip orelse "";
}

fn toggleState(command: ICommandAction, context: contextkey.IContext) ?bool {
    if (command.toggled) |toggled| return toggled.evaluate(context);
    if (command.toggle_info) |info| return info.condition.evaluate(context);
    return null;
}

fn groupOf(entry: *const MenuEntry) []const u8 {
    return switch (entry.*) {
        .command => |item| item.group,
        .submenu => |item| item.group,
    };
}

fn titleOf(entry: *const MenuEntry) []const u8 {
    return switch (entry.*) {
        .command => |item| item.command.title,
        .submenu => |item| item.title,
    };
}

fn orderOf(entry: *const MenuEntry) f64 {
    return switch (entry.*) {
        .command => |item| item.order,
        .submenu => |item| item.order,
    };
}

fn entryLessThan(a: *const MenuEntry, b: *const MenuEntry) bool {
    const a_group = groupOf(a);
    const b_group = groupOf(b);
    if (!std.mem.eql(u8, a_group, b_group)) {
        // Falsy groups come last.
        if (a_group.len == 0) return false;
        if (b_group.len == 0) return true;
        // `navigation` comes first.
        if (std.mem.eql(u8, a_group, "navigation")) return true;
        if (std.mem.eql(u8, b_group, "navigation")) return false;
        const order = compareGroups(a_group, b_group);
        if (order != .eq) return order == .lt;
    }

    const a_order = orderOf(a);
    const b_order = orderOf(b);
    if (a_order != b_order) return a_order < b_order;

    return std.mem.order(u8, titleOf(a), titleOf(b)) == .lt;
}

/// Stable insertion sort: equal items keep registry insertion order (upstream
/// keeps JS sort stability for case-equivalent groups/titles).
fn stableSortEntries(items: []*const MenuEntry) void {
    var index: usize = 1;
    while (index < items.len) : (index += 1) {
        const current = items[index];
        var position = index;
        while (position > 0 and entryLessThan(current, items[position - 1])) : (position -= 1) {
            items[position] = items[position - 1];
        }
        items[position] = current;
    }
}

/// Locale-ish group comparison without a collator: case-insensitive lexical
/// order (the TUI has no ICU); case variants compare equal and stay stable.
fn compareGroups(a: []const u8, b: []const u8) std.math.Order {
    const length = @min(a.len, b.len);
    for (0..length) |index| {
        const ca = std.ascii.toLower(a[index]);
        const cb = std.ascii.toLower(b[index]);
        if (ca != cb) return if (ca < cb) .lt else .gt;
    }
    if (a.len == b.len) return .eq;
    return if (a.len < b.len) .lt else .gt;
}

test "plain submenu is not a registered menu action" {
    var submenu = base_actions.SubmenuAction{ .label = "Set Default for '*.md'", .actions = &.{} };
    const action = submenu.interface();

    // Plain and registered submenus can have identical ID getters in an
    // optimized build, but their backing structs have different layouts.
    try std.testing.expect(MenuItemAction.from(action) == null);
    try std.testing.expect(SubmenuItemAction.from(action) == null);
    try std.testing.expect(base_actions.SubmenuAction.from(action).? == &submenu);
    try std.testing.expect(!base_actions.Separator.isSeparator(action));
}

test "action kind discriminates all concrete menu actions" {
    const allocator = std.testing.allocator;
    var normal = try base_actions.toAction(allocator, .{ .id = "same", .label = "Normal" });
    defer normal.deinit();
    var separator_action = base_actions.Separator{};
    var submenu = base_actions.SubmenuAction{ .id = "same", .label = "Plain submenu", .actions = &.{} };
    var hide_state = MenuHideState.init(allocator);
    defer hide_state.deinit();
    var menu_item = MenuItemAction{
        .item = .{ .id = "same", .title = "Registered action" },
        .enabled = true,
        .checked = null,
        .hidden = false,
        .is_modified_from_default = false,
        .label = "Registered action",
        .tooltip = "",
        .group_title = "Group",
        .command_registry = null,
        .menu = .{ .id = "test.menu" },
        .hide_state = &hide_state,
        .allocator = allocator,
        .options = .{},
        .invoker = null,
    };
    var submenu_item = SubmenuItemAction{
        .id = "same",
        .title = "Registered submenu",
        .actions = &.{},
        .checked = null,
        .group_title = "Group",
    };

    const cases = [_]struct { action: IAction, kind: IAction.Kind }{
        .{ .action = normal.interface(), .kind = .action },
        .{ .action = separator_action.interface(), .kind = .separator },
        .{ .action = submenu.interface(), .kind = .submenu_action },
        .{ .action = menu_item.interface(), .kind = .menu_item_action },
        .{ .action = submenu_item.interface(), .kind = .submenu_item_action },
    };
    for (cases) |entry| {
        try std.testing.expectEqual(entry.kind, entry.action.kind);
        try std.testing.expectEqual(entry.kind == .separator, base_actions.Separator.isSeparator(entry.action));
        try std.testing.expectEqual(entry.kind == .submenu_action, base_actions.SubmenuAction.from(entry.action) != null);
        try std.testing.expectEqual(entry.kind == .menu_item_action, MenuItemAction.from(entry.action) != null);
        try std.testing.expectEqual(entry.kind == .submenu_item_action, SubmenuItemAction.from(entry.action) != null);
    }
    try std.testing.expectEqualStrings("Group", MenuItemAction.from(menu_item.interface()).?.group_title.?);
    try std.testing.expectEqualStrings("Group", SubmenuItemAction.from(submenu_item.interface()).?.group_title.?);
}

test "menu grouping, visibility, enablement and toggled state" {
    const allocator = std.testing.allocator;
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();

    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();

    const MenuIdTest = MenuId{ .id = "test.menu" };
    try registry.appendMenuGroup(MenuIdTest, "navigation", "Navigation");
    try registry.appendMenuItem(MenuIdTest, .{
        .command = .{ .id = "b", .title = "B" },
        .group = "navigation",
        .order = 2,
    });
    try registry.appendMenuItem(MenuIdTest, .{
        .command = .{ .id = "a", .title = "A", .precondition = try factory.has("enabled") },
        .group = "navigation",
        .order = 1,
    });
    try registry.appendMenuItem(MenuIdTest, .{
        .command = .{ .id = "hidden", .title = "Hidden" },
        .when = try factory.equals("view", .{ .string = "other" }),
    });
    try registry.appendMenuGroup(MenuIdTest, "2_group", "Group 2");
    try registry.appendMenuItem(MenuIdTest, .{
        .command = .{ .id = "c", .title = "C", .toggled = try factory.equals("checked", .{ .boolean = true }) },
        .group = "2_group",
    });

    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const Context = struct {
        enabled: bool = false,
        checked: bool = false,
        fn context(self: *@This()) contextkey.IContext {
            return .{ .context = self, .get_value = getValue };
        }
        fn getValue(context_ptr: *anyopaque, key: []const u8) contextkey.ContextKeyValue {
            const self: *@This() = @ptrCast(@alignCast(context_ptr));
            if (std.mem.eql(u8, key, "enabled")) return .{ .boolean = self.enabled };
            if (std.mem.eql(u8, key, "checked")) return .{ .boolean = self.checked };
            return .undefined_value;
        }
    };
    var context = Context{};

    var menu = try service.createMenu(allocator, MenuIdTest, context.context());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }

    const groups = menu.getActions();
    try std.testing.expectEqual(@as(usize, 2), groups.len);
    try std.testing.expectEqualStrings("navigation", groups[0].id);
    try std.testing.expectEqualStrings("Navigation", groups[0].title.?);
    try std.testing.expectEqual(@as(usize, 2), groups[0].actions.len);
    try std.testing.expectEqualStrings("a", groups[0].actions[0].id());
    try std.testing.expect(!groups[0].actions[0].enabled());
    try std.testing.expectEqualStrings("b", groups[0].actions[1].id());

    context.enabled = true;
    context.checked = true;
    var enabled_menu = try service.createMenu(allocator, MenuIdTest, context.context());
    defer {
        enabled_menu.deinit();
        allocator.destroy(enabled_menu);
    }
    try std.testing.expect(enabled_menu.getActions()[0].actions[0].enabled());
    try std.testing.expect(enabled_menu.getActions()[1].actions[0].checked().?);
}

test "menu submenus flatten and drop empty branches" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();

    const parent = MenuId{ .id = "test.parent" };
    const child = MenuId{ .id = "test.child" };
    const empty = MenuId{ .id = "test.empty" };

    try registry.appendSubmenuItem(parent, .{ .title = "Child", .submenu = child, .icon = "gear", .is_selection = true });
    try registry.appendSubmenuItem(parent, .{ .title = "Empty", .submenu = empty });
    try registry.appendMenuItem(child, .{ .command = .{ .id = "child.command", .title = "Child Command" } });

    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    var menu = try service.createMenu(allocator, parent, Context.context());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }

    try std.testing.expectEqual(@as(usize, 1), menu.getActions().len);
    try std.testing.expectEqual(@as(usize, 1), menu.getActions()[0].actions.len);
    try std.testing.expectEqualStrings("submenuitem.test.child", menu.getActions()[0].actions[0].id());
    const submenu_action = SubmenuItemAction.from(menu.getActions()[0].actions[0]).?;
    try std.testing.expect(submenu_action.is_selection);
    try std.testing.expectEqualStrings("gear", submenu_action.icon.?);
}

test "menu hide state inverts hidden-by-default items" {
    const allocator = std.testing.allocator;
    var state = MenuHideState.init(allocator);
    defer state.deinit();

    const menu = MenuId{ .id = "test.hide" };
    state.setDefaultState(menu, "visible", false);
    state.setDefaultState(menu, "hiddenByDefault", true);

    try std.testing.expect(!state.isHidden(menu, "visible"));
    try std.testing.expect(state.isHidden(menu, "hiddenByDefault"));
    try std.testing.expect(!state.isModifiedFromDefault(menu, "visible"));

    state.updateHidden(menu, "visible", true);
    try std.testing.expect(state.isHidden(menu, "visible"));
    try std.testing.expect(state.isModifiedFromDefault(menu, "visible"));

    // Showing a hidden-by-default item stores the inverse.
    state.updateHidden(menu, "hiddenByDefault", false);
    try std.testing.expect(!state.isHidden(menu, "hiddenByDefault"));
    try std.testing.expect(state.isModifiedFromDefault(menu, "hiddenByDefault"));

    state.reset(menu);
    try std.testing.expect(!state.isHidden(menu, "visible"));
    try std.testing.expect(state.isHidden(menu, "hiddenByDefault"));
    try std.testing.expect(!state.isModifiedFromDefault(menu, "visible"));
}

test "menu hide state persists through storage" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    const storage = try StorageService.init(allocator);
    defer storage.deinit();

    const menu = MenuId{ .id = "test.persist" };

    var first = MenuService.initWithStorage(allocator, &registry, null, storage);
    first.hide_state.setDefaultState(menu, "command", false);
    first.hide_state.updateHidden(menu, "command", true);
    try std.testing.expect(first.hide_state.isHidden(menu, "command"));
    first.deinit();

    var second = MenuService.initWithStorage(allocator, &registry, null, storage);
    defer second.deinit();
    try std.testing.expect(second.hide_state.isHidden(menu, "command"));

    second.hide_state.reset(null);
    var third = MenuService.initWithStorage(allocator, &registry, null, storage);
    defer third.deinit();
    try std.testing.expect(!third.hide_state.isHidden(menu, "command"));
}

test "menu refreshes and emits changes on registry updates" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();

    const menu_id = MenuId{ .id = "test.live" };
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    var menu = try service.createMenu(allocator, menu_id, Context.context());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }

    var changes: usize = 0;
    const Listener = struct {
        fn onChange(_: void, counter: *usize) anyerror!void {
            counter.* += 1;
        }
    };
    _ = try menu.onDidChange.listen(&changes, Listener.onChange);

    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "late", .title = "Late" } });
    try std.testing.expectEqual(@as(usize, 1), changes);
    try std.testing.expectEqual(@as(usize, 1), menu.getActions().len);
    try std.testing.expectEqualStrings("late", menu.getActions()[0].actions[0].id());
}

test "menu tracks nested submenu registrations" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();

    const parent = MenuId{ .id = "test.parent.live" };
    const child = MenuId{ .id = "test.child.live" };
    try registry.appendSubmenuItem(parent, .{ .title = "Child", .submenu = child });
    try registry.appendMenuItem(child, .{ .command = .{ .id = "one", .title = "One" } });

    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    var menu = try service.createMenu(allocator, parent, Context.context());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }

    var changes: usize = 0;
    const Listener = struct {
        fn onChange(_: void, counter: *usize) anyerror!void {
            counter.* += 1;
        }
    };
    _ = try menu.onDidChange.listen(&changes, Listener.onChange);

    try registry.appendMenuItem(child, .{ .command = .{ .id = "two", .title = "Two" } });
    try std.testing.expectEqual(@as(usize, 1), changes);
    const submenu_action: *SubmenuItemAction = @ptrCast(@alignCast(menu.getActions()[0].actions[0].context));
    try std.testing.expectEqual(@as(usize, 2), submenu_action.actions.len);
}

test "menu actions expose keybinding labels" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    const Labels = struct {
        calls: usize = 0,
        current: []const u8 = "Ctrl+K",

        fn lookup(ctx: ?*anyopaque, id: []const u8) ?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            return if (std.mem.eql(u8, id, "test.labelled")) self.current else null;
        }
    };
    var labels = Labels{};

    const menu_id = MenuId{ .id = "test.labels" };
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "test.labelled", .title = "Labelled" } });

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    var service = MenuService.initWithKeybindings(allocator, &registry, null, .{ .context = &labels, .lookup = Labels.lookup });
    defer service.deinit();
    var menu = try service.createMenu(allocator, menu_id, Context.context());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }

    const action: *MenuItemAction = @ptrCast(@alignCast(menu.getActions()[0].actions[0].context));
    try std.testing.expectEqual(@as(usize, 0), labels.calls);
    try std.testing.expectEqualStrings("Ctrl+K", action.keybindingLabel().?);
    labels.current = "Alt+K";
    try std.testing.expectEqualStrings("Alt+K", action.keybindingLabel().?);
    try std.testing.expectEqual(@as(usize, 2), labels.calls);
    try menu.refresh();
    try std.testing.expectEqual(@as(usize, 2), labels.calls);
}

test "live menus subscribe to their own context even when they share a menu id" {
    const a = std.testing.allocator;
    var registry = MenuRegistry.init(a);
    defer registry.deinit();
    var left = contextkey.ContextKeyService.init(a);
    defer left.deinit();
    var right = contextkey.ContextKeyService.init(a);
    defer right.deinit();
    var service = MenuService.init(a, &registry, null);
    defer service.deinit();
    const id = MenuId{ .id = "test.independentContexts" };
    const when = contextkey.Expr{ .Defined = "active" };
    try registry.appendMenuItem(id, .{ .command = .{ .id = "run", .title = "Run" }, .when = &when });
    const left_key = try left.createKey("active", .{ .boolean = false });
    const right_key = try right.createKey("active", .{ .boolean = false });
    const first = try service.createMenu(a, id, left.asContext());
    defer {
        first.deinit();
        a.destroy(first);
    }
    {
        const second = try service.createMenu(a, id, right.asContext());
        defer {
            second.deinit();
            a.destroy(second);
        }
        right_key.set(.{ .boolean = true });
        try std.testing.expectEqual(0, first.getActions().len);
        try std.testing.expectEqual(1, second.getActions().len);
    }
    try std.testing.expectEqual(0, right.onDidChangeContext.listenerCount());
    left_key.set(.{ .boolean = true });
    try std.testing.expectEqual(1, first.getActions().len);
}

test "menus refresh when context keys change" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var context_keys = contextkey.ContextKeyService.init(allocator);
    defer context_keys.deinit();
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();

    const menu_id = MenuId{ .id = "test.context.refresh" };
    try registry.appendMenuItem(menu_id, .{
        .command = .{ .id = "conditional", .title = "Conditional" },
        .when = try factory.has("show"),
    });

    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();

    var menu = try service.createMenu(allocator, menu_id, context_keys.interface().getContext());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }
    try std.testing.expectEqual(@as(usize, 0), menu.getActions().len);

    var changes: usize = 0;
    const Listener = struct {
        fn onChange(_: void, counter: *usize) anyerror!void {
            counter.* += 1;
        }
    };
    _ = try menu.onDidChange.listen(&changes, Listener.onChange);

    const unrelated = try context_keys.createKey("other", .{ .boolean = true });
    unrelated.set(.{ .boolean = true });
    try std.testing.expectEqual(@as(usize, 0), changes);

    const key = try context_keys.createKey("show", .{ .boolean = true });
    key.set(.{ .boolean = true });
    try std.testing.expectEqual(@as(usize, 1), changes);
    try std.testing.expectEqual(@as(usize, 1), menu.getActions().len);
}

test "live menus unsubscribe from registry and context changes" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var context_keys = contextkey.ContextKeyService.init(allocator);
    defer context_keys.deinit();

    const menu_id = MenuId{ .id = "test.unsubscribe" };
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();

    var menu = try service.createMenu(allocator, menu_id, context_keys.asContext());
    try std.testing.expectEqual(@as(usize, 1), registry.on_did_change.listenerCount());
    try std.testing.expectEqual(@as(usize, 1), context_keys.onDidChangeContext.listenerCount());

    menu.deinit();
    allocator.destroy(menu);
    try std.testing.expectEqual(@as(usize, 0), registry.on_did_change.listenerCount());
    try std.testing.expectEqual(@as(usize, 0), context_keys.onDidChangeContext.listenerCount());
}

test "createMenu collects menu items only once" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();

    const menu_id = MenuId{ .id = "test.collect.once" };
    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    var menu = try service.createMenu(allocator, menu_id, Context.context());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }
    try std.testing.expectEqual(@as(usize, 1), registry.getMenuItemsCallCount(menu_id));
}

test "one-shot getMenuActions evaluates each row context independently" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();
    const menu_id = MenuId{ .id = "test.row.context" };

    try registry.appendMenuItem(menu_id, .{
        .command = .{ .id = "file", .title = "File" },
        .when = try factory.equals("viewItem", .{ .string = "file" }),
    });
    try registry.appendMenuItem(menu_id, .{
        .command = .{ .id = "folder", .title = "Folder" },
        .when = try factory.equals("viewItem", .{ .string = "folder" }),
    });

    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();

    var expected: std.ArrayList([]const u8) = .empty;
    defer expected.deinit(allocator);
    for (0..100) |index| {
        var row_context = contextkey.ContextKeyService.init(allocator);
        defer row_context.deinit();
        const key = try row_context.createKey("viewItem", .{ .string = if (index % 2 == 0) "file" else "folder" });
        key.set(.{ .string = if (index % 2 == 0) "file" else "folder" });
        try expected.append(allocator, if (index % 2 == 0) "file" else "folder");

        var menu_actions = try service.getMenuActions(allocator, menu_id, row_context.interface().getContext());
        defer menu_actions.deinit();
        try std.testing.expectEqual(@as(usize, 1), menu_actions.groups.len);
        try std.testing.expectEqual(@as(usize, 1), menu_actions.groups[0].actions.len);
        try std.testing.expectEqualStrings(expected.items[index], menu_actions.groups[0].actions[0].id());
    }

    const contexts = try service.getMenuContexts(allocator, menu_id);
    defer {
        for (contexts) |context| allocator.free(context);
        allocator.free(contexts);
    }
    try std.testing.expectEqual(@as(usize, 1), contexts.len);
    try std.testing.expectEqualStrings("viewItem", contexts[0]);
}

test "one-shot menus observe registrations synchronously" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const menu_id = MenuId{ .id = "test.sync.registration" };

    _ = try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "b", .title = "B" } });

    const GetIds = struct {
        fn run(alloc: Allocator, svc: *MenuService, id: MenuId) ![]const []const u8 {
            var menu_actions = try svc.getMenuActions(alloc, id, emptyContext());
            defer menu_actions.deinit();
            var ids: std.ArrayList([]const u8) = .empty;
            for (menu_actions.groups) |group| for (group.actions) |action| try ids.append(alloc, try alloc.dupe(u8, action.id()));
            return ids.toOwnedSlice(alloc);
        }
        fn emptyContext() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    const first = try GetIds.run(allocator, &service, menu_id);
    defer {
        for (first) |id| allocator.free(id);
        allocator.free(first);
    }
    try std.testing.expectEqual(@as(usize, 1), first.len);

    const registration = try registry.appendMenuItemTracked(menu_id, .{
        .command = .{ .id = "a", .title = "A" },
        .when = try factory.not("missing"),
    });
    const second = try GetIds.run(allocator, &service, menu_id);
    defer {
        for (second) |id| allocator.free(id);
        allocator.free(second);
    }
    try std.testing.expectEqual(@as(usize, 2), second.len);
    try std.testing.expectEqualStrings("a", second[0]);
    try std.testing.expectEqualStrings("b", second[1]);

    const contexts = try service.getMenuContexts(allocator, menu_id);
    defer {
        for (contexts) |key| allocator.free(key);
        allocator.free(contexts);
    }
    try std.testing.expectEqual(@as(usize, 1), contexts.len);
    try std.testing.expectEqualStrings("missing", contexts[0]);

    registration.dispose();
    const third = try GetIds.run(allocator, &service, menu_id);
    defer {
        for (third) |id| allocator.free(id);
        allocator.free(third);
    }
    try std.testing.expectEqual(@as(usize, 1), third.len);
}

test "one-shot and persistent menus use the same group and item ordering" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const menu_id = MenuId{ .id = "test.ordering" };

    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "z", .title = "Z" } });
    try registry.appendMenuItem(menu_id, .{
        .command = .{ .id = "hidden", .title = "Hidden" },
        .when = try factory.has("hidden"),
    });
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "a", .title = "A" } });
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "first", .title = "First" }, .order = -1 });
    try registry.appendMenuItem(menu_id, .{
        .command = .{ .id = "navigation", .title = "Navigation" },
        .group = "navigation",
    });
    try registry.appendMenuItem(menu_id, .{
        .command = .{ .id = "localized", .title = "AAA" },
        .group = "primary",
    });
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "middle", .title = "BBB" }, .group = "primary" });
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "tie", .title = "BBC" }, .group = "primary" });

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    var menu = try service.createMenu(allocator, menu_id, Context.context());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }
    var one_shot = try service.getMenuActions(allocator, menu_id, Context.context());
    defer one_shot.deinit();

    const Snapshot = struct {
        fn groups(alloc: Allocator, menu_groups: []const MenuGroup) ![]const []const []const u8 {
            var result: std.ArrayList([]const []const u8) = .empty;
            for (menu_groups) |group| {
                var ids: std.ArrayList([]const u8) = .empty;
                for (group.actions) |action| try ids.append(alloc, try alloc.dupe(u8, action.id()));
                try result.append(alloc, try ids.toOwnedSlice(alloc));
            }
            return result.toOwnedSlice(alloc);
        }
        fn freeGroups(alloc: Allocator, groups_value: []const []const []const u8) void {
            for (groups_value) |ids| {
                for (ids) |id| alloc.free(id);
                alloc.free(ids);
            }
            alloc.free(groups_value);
        }
    };

    const persistent = try Snapshot.groups(allocator, menu.getActions());
    defer Snapshot.freeGroups(allocator, persistent);
    const one = try Snapshot.groups(allocator, one_shot.groups);
    defer Snapshot.freeGroups(allocator, one);

    try std.testing.expectEqual(persistent.len, one.len);
    for (persistent, one) |expected, actual| {
        try std.testing.expectEqual(expected.len, actual.len);
        for (expected, actual) |expected_id, actual_id| {
            try std.testing.expectEqualStrings(expected_id, actual_id);
        }
    }

    try std.testing.expectEqual(@as(usize, 3), persistent.len);
    try std.testing.expectEqualStrings("navigation", persistent[0][0]);
    try std.testing.expectEqualStrings("localized", persistent[1][0]);
    try std.testing.expectEqualStrings("middle", persistent[1][1]);
    try std.testing.expectEqualStrings("tie", persistent[1][2]);
    try std.testing.expectEqualStrings("first", persistent[2][0]);
    try std.testing.expectEqualStrings("a", persistent[2][1]);
    try std.testing.expectEqualStrings("z", persistent[2][2]);
}

test "one-shot menus omit empty submenus and observe nested registrations" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const parent = MenuId{ .id = "test.parent.submenu" };
    const child = MenuId{ .id = "test.child.submenu" };
    const nested = MenuId{ .id = "test.nested.submenu" };

    const parent_registration = try registry.appendSubmenuItemTracked(parent, .{ .title = "Submenu", .submenu = child });
    defer parent_registration.dispose();
    const child_registration = try registry.appendSubmenuItemTracked(child, .{ .title = "Nested submenu", .submenu = nested });
    defer child_registration.dispose();

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    var before = try service.getMenuActions(allocator, parent, Context.context());
    defer before.deinit();
    try std.testing.expectEqual(@as(usize, 0), before.groups.len);

    const nested_registration = try registry.appendMenuItemTracked(nested, .{ .command = .{ .id = "nested", .title = "Nested" } });

    var during = try service.getMenuActions(allocator, parent, Context.context());
    defer during.deinit();
    try std.testing.expectEqual(@as(usize, 1), during.groups.len);
    try std.testing.expectEqual(@as(usize, 1), during.groups[0].actions.len);
    const submenu_action: *SubmenuItemAction = @ptrCast(@alignCast(during.groups[0].actions[0].context));
    try std.testing.expectEqual(@as(usize, 1), submenu_action.actions.len);
    const nested_action: *SubmenuItemAction = @ptrCast(@alignCast(submenu_action.actions[0].context));
    try std.testing.expectEqual(@as(usize, 1), nested_action.actions.len);
    try std.testing.expectEqualStrings("nested", nested_action.actions[0].id());

    nested_registration.dispose();

    var after = try service.getMenuActions(allocator, parent, Context.context());
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 0), after.groups.len);
}

test "one-shot menus observe implicit command palette items synchronously" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();

    const Contains = struct {
        fn run(alloc: Allocator, svc: *MenuService) !bool {
            var menu_actions = try svc.getMenuActions(alloc, actions.menu_ids.CommandPalette, context());
            defer menu_actions.deinit();
            for (menu_actions.groups) |group| {
                for (group.actions) |action| {
                    if (std.mem.eql(u8, action.id(), "implicit.command")) return true;
                }
            }
            return false;
        }
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    const before = try Contains.run(allocator, &service);
    const registration = try registry.addCommandTracked(.{ .id = "implicit.command", .title = "Implicit" });
    const during = try Contains.run(allocator, &service);
    registration.dispose();
    const after = try Contains.run(allocator, &service);

    try std.testing.expect(!before);
    try std.testing.expect(during);
    try std.testing.expect(!after);
}

test "one-shot menus evaluate submenu toggle state without checking children" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();
    var context_keys = contextkey.ContextKeyService.init(allocator);
    defer context_keys.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();

    const parent = MenuId{ .id = "test.toggle.parent" };
    const child = MenuId{ .id = "test.toggle.child" };
    const parent_registration = try registry.appendSubmenuItemTracked(parent, .{
        .title = "Submenu",
        .submenu = child,
        .toggled = try factory.has("submenuActive"),
    });
    defer parent_registration.dispose();
    const child_registration = try registry.appendMenuItemTracked(child, .{ .command = .{ .id = "child", .title = "Child" } });
    defer child_registration.dispose();

    const active = try context_keys.createKey("submenuActive", .{ .boolean = false });

    const Snapshot = struct {
        fn run(alloc: Allocator, svc: *MenuService, keys: *contextkey.ContextKeyService) !struct { checked: ?bool, child_checked: ?bool } {
            var menu_actions = try svc.getMenuActions(alloc, parent, keys.interface().getContext());
            defer menu_actions.deinit();
            const submenu: *SubmenuItemAction = @ptrCast(@alignCast(menu_actions.groups[0].actions[0].context));
            return .{
                .checked = submenu.checked,
                .child_checked = submenu.actions[0].checked(),
            };
        }
    };

    active.set(.{ .boolean = false });
    const inactive = try Snapshot.run(allocator, &service, &context_keys);
    active.set(.{ .boolean = true });
    const active_state = try Snapshot.run(allocator, &service, &context_keys);

    try std.testing.expectEqual(@as(?bool, false), inactive.checked);
    try std.testing.expect(inactive.child_checked == null);
    try std.testing.expectEqual(@as(?bool, true), active_state.checked);
    try std.testing.expect(active_state.child_checked == null);

    const contexts = try service.getMenuContexts(allocator, parent);
    defer {
        for (contexts) |key| allocator.free(key);
        allocator.free(contexts);
    }
    try std.testing.expectEqual(@as(usize, 1), contexts.len);
    try std.testing.expectEqualStrings("submenuActive", contexts[0]);
}

test "one-shot menus give actions their group title and keep plain separators" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const parent = MenuId{ .id = "test.titles.parent" };
    const canvas = MenuId{ .id = "test.titles.canvas" };

    const files = try registry.appendMenuItemTracked(parent, .{ .command = .{ .id = "files", .title = "Files" }, .group = "navigation" });
    defer files.dispose();
    const canvas_submenu = try registry.appendSubmenuItemTracked(parent, .{ .title = "Canvas", .submenu = canvas, .group = "2_tools" });
    defer canvas_submenu.dispose();
    const recent = try registry.appendMenuItemTracked(canvas, .{ .command = .{ .id = "recent", .title = "Recent Plan" }, .group = "0_recent" });
    defer recent.dispose();
    const plan = try registry.appendMenuItemTracked(canvas, .{ .command = .{ .id = "plan", .title = "Plan" }, .group = "1_available" });
    defer plan.dispose();
    const hidden = try registry.appendMenuItemTracked(canvas, .{
        .command = .{ .id = "hidden", .title = "Hidden" },
        .group = "3_discover",
        .when = try factory.has("missing"),
    });
    defer hidden.dispose();
    const create = try registry.appendMenuItemTracked(canvas, .{ .command = .{ .id = "create", .title = "Create a Canvas" }, .group = "3_discover", .order = 1 });
    defer create.dispose();
    const browse = try registry.appendMenuItemTracked(canvas, .{ .command = .{ .id = "browse", .title = "Browse Canvases" }, .group = "3_discover", .order = 2 });
    defer browse.dispose();

    try registry.appendMenuGroup(parent, "2_tools", "Tools");
    try registry.appendMenuGroup(canvas, "0_recent", "Recent");
    try registry.appendMenuGroup(canvas, "3_discover", "Discover More");

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    var menu_actions = try service.getMenuActions(allocator, parent, Context.context());
    defer menu_actions.deinit();
    try std.testing.expectEqual(@as(usize, 2), menu_actions.groups.len);
    try std.testing.expectEqualStrings("navigation", menu_actions.groups[0].id);
    try std.testing.expectEqual(@as(usize, 1), menu_actions.groups[0].actions.len);
    const files_action: *MenuItemAction = @ptrCast(@alignCast(menu_actions.groups[0].actions[0].context));
    try std.testing.expect(files_action.group_title == null);

    try std.testing.expectEqualStrings("2_tools", menu_actions.groups[1].id);
    const canvas_action: *SubmenuItemAction = @ptrCast(@alignCast(menu_actions.groups[1].actions[0].context));
    try std.testing.expectEqualStrings("Tools", canvas_action.group_title.?);
    try std.testing.expectEqual(@as(usize, 6), canvas_action.actions.len);

    const expected_ids = [_][]const u8{ "recent", "sep", "plan", "sep", "create", "browse" };
    const expected_titles = [_]?[]const u8{ "Recent", null, null, null, "Discover More", "Discover More" };
    for (canvas_action.actions, 0..) |action, index| {
        try std.testing.expectEqualStrings(expected_ids[index], action.id());
        if (std.mem.eql(u8, action.id(), "sep")) {
            const separator_action: *base_actions.Separator = @ptrCast(@alignCast(action.context));
            try std.testing.expect(separator_action.label_text == null);
        } else {
            const item_action: *MenuItemAction = @ptrCast(@alignCast(action.context));
            if (expected_titles[index]) |title| {
                try std.testing.expectEqualStrings(title, item_action.group_title.?);
            } else {
                try std.testing.expect(item_action.group_title == null);
            }
        }
    }
}

test "latest menu group description applies until disposed" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const menu_id = MenuId{ .id = "test.group.stack" };
    const item_registration = try registry.appendMenuItemTracked(menu_id, .{
        .command = .{ .id = "create", .title = "Create a Canvas" },
        .group = "3_discover",
    });
    defer item_registration.dispose();

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    var menu = try service.createMenu(allocator, menu_id, Context.context());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }

    const title = struct {
        fn get(menu_value: *Menu) ?[]const u8 {
            const action: *MenuItemAction = @ptrCast(@alignCast(menu_value.getActions()[0].actions[0].context));
            return action.group_title;
        }
    }.get;

    try std.testing.expect(title(menu) == null);
    const original = try registry.appendMenuGroupTracked(menu_id, "3_discover", "Discover More");
    try std.testing.expectEqualStrings("Discover More", title(menu).?);
    const override = try registry.appendMenuGroupTracked(menu_id, "3_discover", "Explore");
    try std.testing.expectEqualStrings("Explore", title(menu).?);
    override.dispose();
    try std.testing.expectEqualStrings("Discover More", title(menu).?);
    original.dispose();
    try std.testing.expect(title(menu) == null);
}

test "one-shot menus observe registered title, order and group changes" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const menu_id = MenuId{ .id = "test.mutations" };

    const dynamic_registration = try registry.appendMenuItemTracked(menu_id, .{
        .command = .{ .id = "dynamic", .title = "A" },
        .group = "primary",
    });
    defer dynamic_registration.dispose();
    const fixed_registration = try registry.appendMenuItemTracked(menu_id, .{
        .command = .{ .id = "fixed", .title = "B" },
        .group = "primary",
    });
    defer fixed_registration.dispose();

    const Snapshot = struct {
        const Group = struct { id: []const u8, labels: []const []const u8 };
        fn run(alloc: Allocator, svc: *MenuService, id: MenuId) ![]const Group {
            var menu_actions = try svc.getMenuActions(alloc, id, context());
            defer menu_actions.deinit();
            var result: std.ArrayList(Group) = .empty;
            for (menu_actions.groups) |group| {
                var labels: std.ArrayList([]const u8) = .empty;
                for (group.actions) |action| try labels.append(alloc, try alloc.dupe(u8, action.label()));
                try result.append(alloc, .{ .id = try alloc.dupe(u8, group.id), .labels = try labels.toOwnedSlice(alloc) });
            }
            return result.toOwnedSlice(alloc);
        }
        fn free(alloc: Allocator, groups: []const Group) void {
            for (groups) |group| {
                alloc.free(group.id);
                for (group.labels) |label| alloc.free(label);
                alloc.free(group.labels);
            }
            alloc.free(groups);
        }
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    const first = try Snapshot.run(allocator, &service, menu_id);
    defer Snapshot.free(allocator, first);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqualStrings("A", first[0].labels[0]);
    try std.testing.expectEqualStrings("B", first[0].labels[1]);

    const dynamic = registry.getMenuItemPtr(menu_id, "dynamic").?;
    dynamic.command.title = "Z";
    const second = try Snapshot.run(allocator, &service, menu_id);
    defer Snapshot.free(allocator, second);
    try std.testing.expectEqualStrings("B", second[0].labels[0]);
    try std.testing.expectEqualStrings("Z", second[0].labels[1]);

    dynamic.order = -1;
    const third = try Snapshot.run(allocator, &service, menu_id);
    defer Snapshot.free(allocator, third);
    try std.testing.expectEqualStrings("Z", third[0].labels[0]);
    try std.testing.expectEqualStrings("B", third[0].labels[1]);

    dynamic.group = "navigation";
    const fourth = try Snapshot.run(allocator, &service, menu_id);
    defer Snapshot.free(allocator, fourth);
    try std.testing.expectEqual(@as(usize, 2), fourth.len);
    try std.testing.expectEqualStrings("navigation", fourth[0].id);
    try std.testing.expectEqualStrings("Z", fourth[0].labels[0]);
    try std.testing.expectEqualStrings("primary", fourth[1].id);
    try std.testing.expectEqualStrings("B", fourth[1].labels[0]);
}

test "one-shot menus reevaluate enablement, toggled state and alternates" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();
    var context_keys = contextkey.ContextKeyService.init(allocator);
    defer context_keys.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const menu_id = MenuId{ .id = "test.reevaluate" };

    try registry.appendMenuItem(menu_id, .{
        .command = .{
            .id = "command",
            .title = "Command",
            .precondition = try factory.has("enabled"),
            .toggled = try factory.has("toggled"),
            .toggle_info = .{ .condition = try factory.has("toggled"), .title = "Toggled" },
        },
        .alt = .{ .id = "alt", .title = "Alternate", .precondition = try factory.has("enabled") },
    });

    const enabled = try context_keys.createKey("enabled", .{ .boolean = true });
    const toggled = try context_keys.createKey("toggled", .{ .boolean = false });
    const context = context_keys.interface().getContext();

    var menu = try service.createMenu(allocator, menu_id, context);
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }

    const Check = struct {
        fn run(groups: []const MenuGroup, iteration: usize) !void {
            const action: *MenuItemAction = @ptrCast(@alignCast(groups[0].actions[0].context));
            if (iteration == 0) {
                try std.testing.expect(action.enabled);
                try std.testing.expectEqual(@as(?bool, false), action.checked);
                try std.testing.expectEqualStrings("Command", action.label);
                try std.testing.expect(action.alt.?.enabled());
            } else {
                try std.testing.expect(!action.enabled);
                try std.testing.expectEqual(@as(?bool, true), action.checked);
                try std.testing.expectEqualStrings("Toggled", action.label);
                try std.testing.expect(!action.alt.?.enabled());
            }
        }
    };

    for (0..2) |pass| {
        enabled.set(.{ .boolean = true });
        toggled.set(.{ .boolean = false });
        for (0..2) |iteration| {
            if (pass == 0) {
                try Check.run(menu.getActions(), iteration);
            } else {
                var one_shot = try service.getMenuActions(allocator, menu_id, context);
                defer one_shot.deinit();
                try Check.run(one_shot.groups, iteration);
            }
            enabled.set(.{ .boolean = false });
            toggled.set(.{ .boolean = true });
        }
    }
}

test "menu hidden-by-default state tracks divergence and resets" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const menu_id = MenuId{ .id = "test.hidden.modified" };

    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "hiddenByDefault", .title = "Hidden By Default" }, .is_hidden_by_default = true });
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "visibleByDefault", .title = "Visible By Default" } });

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    const Flags = struct {
        fn read(alloc: Allocator, svc: *MenuService, id: MenuId) ![2]bool {
            var menu_actions = try svc.getMenuActions(alloc, id, context());
            defer menu_actions.deinit();
            const first: *MenuItemAction = @ptrCast(@alignCast(menu_actions.groups[0].actions[0].context));
            const second: *MenuItemAction = @ptrCast(@alignCast(menu_actions.groups[0].actions[1].context));
            return .{ first.is_modified_from_default, second.is_modified_from_default };
        }
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    const initial = try Flags.read(allocator, &service, menu_id);
    try std.testing.expectEqual([2]bool{ false, false }, initial);

    var menu_actions = try service.getMenuActions(allocator, menu_id, Context.context());
    const first: *MenuItemAction = @ptrCast(@alignCast(menu_actions.groups[0].actions[0].context));
    first.toggleHidden();
    menu_actions.deinit();

    menu_actions = try service.getMenuActions(allocator, menu_id, Context.context());
    const second: *MenuItemAction = @ptrCast(@alignCast(menu_actions.groups[0].actions[1].context));
    second.toggleHidden();
    menu_actions.deinit();

    const modified = try Flags.read(allocator, &service, menu_id);
    try std.testing.expectEqual([2]bool{ true, true }, modified);

    service.resetHiddenStates(menu_id);
    const reset = try Flags.read(allocator, &service, menu_id);
    try std.testing.expectEqual([2]bool{ false, false }, reset);
}

test "one-shot menu contexts observe changes to registered expressions" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var factory = contextkey.ContextKeyExpr.init(allocator);
    defer factory.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const menu_id = MenuId{ .id = "test.context.mutations" };

    const item = try registry.appendMenuItemTracked(menu_id, .{
        .command = .{
            .id = "command",
            .title = "Command",
            .precondition = try factory.has("enabled"),
            .toggled = try factory.has("toggled"),
        },
        .when = try factory.has("visible"),
    });
    defer item.dispose();

    const Sort = struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    };
    const Contexts = struct {
        fn read(alloc: Allocator, svc: *MenuService, id: MenuId) ![]const []const u8 {
            const contexts = try svc.getMenuContexts(alloc, id);
            support_sort.stable([]const u8, @constCast(contexts), {}, Sort.lessThan);
            return contexts;
        }
    };
    const Free = struct {
        fn run(alloc: Allocator, contexts: []const []const u8) void {
            for (contexts) |key| alloc.free(key);
            alloc.free(contexts);
        }
    };

    const first = try Contexts.read(allocator, &service, menu_id);
    defer Free.run(allocator, first);
    try std.testing.expectEqual(@as(usize, 3), first.len);
    try std.testing.expectEqualStrings("enabled", first[0]);
    try std.testing.expectEqualStrings("toggled", first[1]);
    try std.testing.expectEqualStrings("visible", first[2]);

    const mutable = registry.getMenuItemPtr(menu_id, "command").?;
    mutable.when = try factory.has("newVisible");
    mutable.command.precondition = try factory.has("newEnabled");
    mutable.command.toggled = try factory.has("newToggled");

    const second = try Contexts.read(allocator, &service, menu_id);
    defer Free.run(allocator, second);
    try std.testing.expectEqual(@as(usize, 3), second.len);
    try std.testing.expectEqualStrings("newEnabled", second[0]);
    try std.testing.expectEqualStrings("newToggled", second[1]);
    try std.testing.expectEqualStrings("newVisible", second[2]);
}

test "one-shot menus observe implicit palette exclusions from alternate changes" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();

    const first = try registry.addCommandTracked(.{ .id = "testo/prefix/first", .title = "First" });
    defer first.dispose();
    const second = try registry.addCommandTracked(.{ .id = "testo/prefix/second", .title = "Second" });
    defer second.dispose();

    const explicit = try registry.appendMenuItemTracked(actions.menu_ids.CommandPalette, .{
        .command = .{ .id = "testo/prefix/explicit", .title = "Explicit" },
        .alt = .{ .id = "testo/prefix/first", .title = "First" },
    });
    defer explicit.dispose();

    const Snapshot = struct {
        fn run(alloc: Allocator, svc: *MenuService) ![]const []const u8 {
            var menu_actions = try svc.getMenuActions(alloc, actions.menu_ids.CommandPalette, context());
            defer menu_actions.deinit();
            var labels: std.ArrayList([]const u8) = .empty;
            for (menu_actions.groups) |group| {
                for (group.actions) |action| {
                    if (std.mem.startsWith(u8, action.id(), "testo/prefix/")) {
                        try labels.append(alloc, try alloc.dupe(u8, action.label()));
                    }
                }
            }
            return labels.toOwnedSlice(alloc);
        }
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    const first_snapshot = try Snapshot.run(allocator, &service);
    defer {
        for (first_snapshot) |label| allocator.free(label);
        allocator.free(first_snapshot);
    }
    try std.testing.expectEqual(@as(usize, 2), first_snapshot.len);
    try std.testing.expectEqualStrings("Explicit", first_snapshot[0]);
    try std.testing.expectEqualStrings("Second", first_snapshot[1]);

    registry.getMenuItemPtr(actions.menu_ids.CommandPalette, "testo/prefix/explicit").?.alt = .{
        .id = "testo/prefix/second",
        .title = "Second",
    };

    const second_snapshot = try Snapshot.run(allocator, &service);
    defer {
        for (second_snapshot) |label| allocator.free(label);
        allocator.free(second_snapshot);
    }
    try std.testing.expectEqual(@as(usize, 2), second_snapshot.len);
    try std.testing.expectEqualStrings("Explicit", second_snapshot[0]);
    try std.testing.expectEqualStrings("First", second_snapshot[1]);
}

test "one-shot menus preserve per-call options, hidden state and forwarded args" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const menu_id = MenuId{ .id = "test.options" };

    const item = try registry.appendMenuItemTracked(menu_id, .{
        .command = .{ .id = "command", .title = "Long title", .short_title = "Short" },
        .is_hidden_by_default = true,
    });
    defer item.dispose();

    const Recorder = struct {
        const Call = struct { id: []const u8, args: []const []const u8 };

        arena: std.heap.ArenaAllocator,
        calls: std.ArrayList(Call),

        fn init(alloc: Allocator) @This() {
            return .{
                .arena = std.heap.ArenaAllocator.init(alloc),
                .calls = .empty,
            };
        }
        fn deinit(self: *@This(), alloc: Allocator) void {
            self.calls.deinit(alloc);
            self.arena.deinit();
        }
        fn run(context: *anyopaque, command_id: []const u8, args: []const []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            var copied: std.ArrayList([]const u8) = .empty;
            for (args) |arg| try copied.append(self.arena.allocator(), try self.arena.allocator().dupe(u8, arg));
            try self.calls.append(self.arena.child_allocator, .{ .id = try self.arena.allocator().dupe(u8, command_id), .args = try copied.toOwnedSlice(self.arena.allocator()) });
        }
    };
    var recorder = Recorder.init(allocator);
    defer recorder.deinit(allocator);
    service.invoker = .{ .context = &recorder, .run = Recorder.run };

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    var first_actions = try service.getMenuActionsWithOptions(allocator, menu_id, Context.context(), .{
        .render_short_title = true,
        .args = &.{"first"},
        .should_forward_args = true,
    });
    defer first_actions.deinit();
    const first: *MenuItemAction = @ptrCast(@alignCast(first_actions.groups[0].actions[0].context));
    try std.testing.expectEqualStrings("Short", first.label);
    try std.testing.expect(first.hidden);
    try std.testing.expect(!first.is_modified_from_default);
    first.toggleHidden();

    var second_actions = try service.getMenuActionsWithOptions(allocator, menu_id, Context.context(), .{ .arg = "second" });
    defer second_actions.deinit();
    const second: *MenuItemAction = @ptrCast(@alignCast(second_actions.groups[0].actions[0].context));
    try std.testing.expectEqualStrings("Long title", second.label);
    try std.testing.expect(!second.hidden);
    try std.testing.expect(second.is_modified_from_default);

    service.resetHiddenStates(menu_id);
    var third_actions = try service.getMenuActions(allocator, menu_id, Context.context());
    defer third_actions.deinit();
    const third: *MenuItemAction = @ptrCast(@alignCast(third_actions.groups[0].actions[0].context));
    try std.testing.expect(third.hidden);
    try std.testing.expect(!third.is_modified_from_default);

    try first.runWithArgs(&.{"forwarded"});
    try second.runWithArgs(&.{});

    try std.testing.expectEqual(@as(usize, 2), recorder.calls.items.len);
    try std.testing.expectEqualStrings("command", recorder.calls.items[0].id);
    try std.testing.expectEqual(@as(usize, 2), recorder.calls.items[0].args.len);
    try std.testing.expectEqualStrings("first", recorder.calls.items[0].args[0]);
    try std.testing.expectEqualStrings("forwarded", recorder.calls.items[0].args[1]);
    try std.testing.expectEqual(@as(usize, 1), recorder.calls.items[1].args.len);
    try std.testing.expectEqualStrings("second", recorder.calls.items[1].args[0]);
}

test "command palette menu includes explicit and implicit items" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();

    const explicit = try registry.appendMenuItemTracked(actions.menu_ids.CommandPalette, .{
        .command = .{ .id = "a", .title = "Explicit" },
    });
    defer explicit.dispose();
    const implicit = try registry.addCommandTracked(.{ .id = "b", .title = "Implicit" });
    defer implicit.dispose();

    var found_a = false;
    var found_b = false;
    for (registry.getMenuItems(actions.menu_ids.CommandPalette)) |entry| {
        if (!is_command_entry(entry)) continue;
        const command = entry.command.command;
        if (std.mem.eql(u8, command.id, "a")) {
            try std.testing.expectEqualStrings("Explicit", command.title);
            found_a = true;
        }
        if (std.mem.eql(u8, command.id, "b")) {
            try std.testing.expectEqualStrings("Implicit", command.title);
            found_b = true;
        }
    }
    try std.testing.expect(found_a);
    try std.testing.expect(found_b);
}

fn is_command_entry(entry: MenuEntry) bool {
    return entry == .command;
}

test "live menus emit changes for nested submenu registrations" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const parent = MenuId{ .id = "test.nested.events.parent" };
    const child = MenuId{ .id = "test.nested.events.child" };
    const parent_registration = try registry.appendSubmenuItemTracked(parent, .{ .title = "Submenu", .submenu = child });
    defer parent_registration.dispose();

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    var menu = try service.createMenu(allocator, parent, Context.context());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }
    try std.testing.expectEqual(@as(usize, 0), menu.getActions().len);

    var changes: usize = 0;
    const Listener = struct {
        fn onChange(_: void, counter: *usize) anyerror!void {
            counter.* += 1;
        }
    };
    _ = try menu.onDidChange.listen(&changes, Listener.onChange);

    const nested = try registry.appendMenuItemTracked(child, .{ .command = .{ .id = "nested", .title = "Nested" } });
    defer nested.dispose();
    try std.testing.expectEqual(@as(usize, 1), changes);
    try std.testing.expectEqual(@as(usize, 1), menu.getActions().len);
    const submenu: *SubmenuItemAction = @ptrCast(@alignCast(menu.getActions()[0].actions[0].context));
    try std.testing.expectEqualStrings("nested", submenu.actions[0].id());
}

fn groupIds(allocator: Allocator, menu: *Menu) ![]const []const u8 {
    const ids = try allocator.alloc([]const u8, menu.getActions().len);
    for (menu.getActions(), 0..) |group, index| ids[index] = group.id;
    return ids;
}

fn freeGroupIds(allocator: Allocator, ids: []const []const u8) void {
    allocator.free(ids);
}

test "menu group sorting puts navigation first, falsy last and compares case-insensitively" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const menu_id = MenuId{ .id = "test.sort.groups" };

    inline for (.{
        .{ "one", "0_hello" },
        .{ "two", "hello" },
        .{ "three", "Hello" },
        .{ "four", "" },
        .{ "five", "navigation" },
    }) |spec| {
        try registry.appendMenuItem(menu_id, .{ .command = .{ .id = spec[0], .title = "FOO" }, .group = spec[1] });
    }

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };

    var menu = try service.createMenu(allocator, menu_id, Context.context());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }
    const ids = try groupIds(allocator, menu);
    defer freeGroupIds(allocator, ids);
    try std.testing.expectEqual(@as(usize, 5), ids.len);
    try std.testing.expectEqualStrings("navigation", ids[0]);
    try std.testing.expectEqualStrings("0_hello", ids[1]);
    try std.testing.expectEqualStrings("hello", ids[2]);
    try std.testing.expectEqualStrings("Hello", ids[3]);
    try std.testing.expectEqualStrings("", ids[4]);
}

fn actionIds(allocator: Allocator, group: MenuGroup) ![]const []const u8 {
    const ids = try allocator.alloc([]const u8, group.actions.len);
    for (group.actions, 0..) |action, index| ids[index] = action.id();
    return ids;
}

test "menu items sort by title inside a group" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const menu_id = MenuId{ .id = "test.sort.titles" };
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "a", .title = "aaa" }, .group = "Hello" });
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "b", .title = "fff" }, .group = "Hello" });
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "c", .title = "zzz" }, .group = "Hello" });

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };
    var menu = try service.createMenu(allocator, menu_id, Context.context());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }
    try std.testing.expectEqual(@as(usize, 1), menu.getActions().len);
    const ids = try actionIds(allocator, menu.getActions()[0]);
    defer allocator.free(ids);
    try std.testing.expectEqualSlices([]const u8, &.{ "a", "b", "c" }, ids);
}

test "menu items sort by order before title inside a group" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const menu_id = MenuId{ .id = "test.sort.order" };
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "a", .title = "aaa" }, .group = "Hello", .order = 10 });
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "b", .title = "fff" }, .group = "Hello" });
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "c", .title = "zzz" }, .group = "Hello", .order = -1 });
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "d", .title = "yyy" }, .group = "Hello", .order = -1 });

    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "e", .title = "aaa" }, .group = "Hello", .order = 0.1 });

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };
    var menu = try service.createMenu(allocator, menu_id, Context.context());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }
    const ids = try actionIds(allocator, menu.getActions()[0]);
    defer allocator.free(ids);
    try std.testing.expectEqualSlices([]const u8, &.{ "d", "c", "b", "e", "a" }, ids);
}

test "menu navigation group sorts by explicit order" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var service = MenuService.init(allocator, &registry, null);
    defer service.deinit();
    const menu_id = MenuId{ .id = "test.sort.navigation" };
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "a", .title = "aaa" }, .group = "navigation", .order = 1 });
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "b", .title = "fff" }, .group = "navigation", .order = 2 });
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "c", .title = "zzz" }, .group = "navigation", .order = 3 });

    const Context = struct {
        fn context() contextkey.IContext {
            return .{ .context = @ptrFromInt(1), .get_value = getValue };
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };
    var menu = try service.createMenu(allocator, menu_id, Context.context());
    defer {
        menu.deinit();
        allocator.destroy(menu);
    }
    const ids = try actionIds(allocator, menu.getActions()[0]);
    defer allocator.free(ids);
    try std.testing.expectEqualSlices([]const u8, &.{ "a", "b", "c" }, ids);
}

test "menu forwards typed command argument only when requested" {
    const allocator = std.testing.allocator;
    var registry = MenuRegistry.init(allocator);
    defer registry.deinit();
    var command_registry = commands.CommandRegistry.init(allocator);
    defer command_registry.deinit();
    var service = MenuService.init(allocator, &registry, &command_registry);
    defer service.deinit();
    const menu_id = MenuId{ .id = "test.typed.context" };
    const State = struct {
        value: u32 = 0,
        fn run(ptr: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.value = 1;
        }
        fn runWithArgument(ptr: *anyopaque, argument: commands.CommandArgument) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.value = (argument.as(u32) orelse return error.InvalidArgument).*;
        }
        fn getValue(_: *anyopaque, _: []const u8) contextkey.ContextKeyValue {
            return .undefined_value;
        }
    };
    var state: State = .{};
    try command_registry.register(.{ .id = "test.action", .context = &state, .run = State.run, .run_with_argument = State.runWithArgument });
    try registry.appendMenuItem(menu_id, .{ .command = .{ .id = "test.action", .title = "Action" } });
    const context: contextkey.IContext = .{ .context = &state, .get_value = State.getValue };
    const argument: u32 = 42;
    var normal = try service.getMenuActions(allocator, menu_id, context);
    defer normal.deinit();
    try MenuItemAction.from(normal.groups[0].actions[0]).?.runWithArgument(.from(u32, &argument));
    try std.testing.expectEqual(@as(u32, 1), state.value);
    var forwarding = try service.getMenuActionsWithOptions(allocator, menu_id, context, .{ .should_forward_args = true });
    defer forwarding.deinit();
    try MenuItemAction.from(forwarding.groups[0].actions[0]).?.runWithArgument(.from(u32, &argument));
    try std.testing.expectEqual(argument, state.value);
}
