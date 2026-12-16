// Port of src/vs/platform/contextview/browser/contextMenuHandler.ts.
// A terminal context view paints a ui.ContextMenu over the cell grid.
// A button anchor carries the control's cell rect so the ui popup can place
// itself below or beside the control (the browser delegates to ContextView).
// The action context and menu-service snapshots live until its action returns.
const std = @import("std");
const ui = @import("ui");
const api = @import("../../actions/common/menuService.zig");
const IAction = @import("../../../base/common/actions.zig").IAction;

pub const Anchor = struct {
    x: usize,
    y: usize,
    /// Cell size of the action/control that opened the menu. A point anchor
    /// (the mouse) leaves both at zero; a button anchor lets the popup place
    /// itself beside the control instead of covering it.
    width: usize = 0,
    height: usize = 0,
    opening_press: bool = false,
    axis: ui.contextmenu.AnchorAxisAlignment = .vertical,
    alignment: ui.contextmenu.AnchorAlignment = .left,
    position: ui.contextmenu.AnchorPosition = .below,

    pub fn mouse(event: *const ui.MouseEvent) Anchor {
        return .{ .x = event.x, .y = event.y, .opening_press = event.kind == .down };
    }

    pub fn rect(rect_value: ui.Rect, opening_press: bool) Anchor {
        return .{
            .x = rect_value.x.snap(),
            .y = rect_value.y.snap(),
            .width = rect_value.w.snap(),
            .height = rect_value.h.snap(),
            .opening_press = opening_press,
        };
    }
};

pub const Menu = struct {
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(ui.ContextMenuItem) = .empty,
    resolved: std.ArrayList(api.MenuActions) = .empty,
    /// Maps click contexts back to entries owned by this menu. A click
    /// callback's address is not a runtime type or ownership identifier.
    entries: std.AutoHashMapUnmanaged(*anyopaque, *Entry) = .empty,
    popup: ?*ui.ContextMenu = null,
    opening_press: bool = false,
    context: *anyopaque,
    context_type: []const u8,
    run: *const fn (*anyopaque, []const u8) anyerror!void,
    selected: ?*Entry = null,
    selected_event: ui.ContextMenuEvent = .{},
    on_hide: ?*const fn (*anyopaque) void = null,
    on_focus: ?*const fn (*anyopaque, ?[]const u8) void = null,
    focused_entry: ?*Entry = null,
    preview_activation: bool = false,
    map_key: ?*const fn (*anyopaque, ui.KeyEvent) ui.KeyEvent = null,

    const Entry = struct {
        owner: *Menu,
        action: union(enum) { command: []const u8, registered: IAction },

        fn click(context: ?*anyopaque, event: ui.ContextMenuEvent) void {
            const entry: *Entry = @ptrCast(@alignCast(context.?));
            entry.owner.selected = entry;
            entry.owner.selected_event = event;
        }
    };

    pub fn init(allocator: std.mem.Allocator, value: anytype, comptime handler: fn (*@TypeOf(value), []const u8) anyerror!void) !*Menu {
        const T = @TypeOf(value);
        const menu = try allocator.create(Menu);
        errdefer allocator.destroy(menu);
        menu.arena = .init(allocator);
        errdefer menu.arena.deinit();
        const context = try menu.arena.allocator().create(T);
        context.* = value;
        menu.* = .{
            .arena = menu.arena,
            .context = context,
            .context_type = @typeName(T),
            .run = struct {
                fn invoke(ptr: *anyopaque, id: []const u8) !void {
                    try handler(@ptrCast(@alignCast(ptr)), id);
                }
            }.invoke,
        };
        return menu;
    }

    pub fn getActionsContext(self: *Menu, comptime T: type) ?*T {
        return if (std.mem.eql(u8, self.context_type, @typeName(T))) @ptrCast(@alignCast(self.context)) else null;
    }

    pub fn deinit(self: *Menu) void {
        const allocator = self.arena.child_allocator;
        if (self.popup) |popup| popup.deinit();
        for (self.resolved.items) |*actions| actions.deinit();
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn clickable(self: *Menu, action: @FieldType(Entry, "action"), row: ui.ContextMenuItem) !ui.ContextMenuItem {
        const arena = self.arena.allocator();
        const entry = try arena.create(Entry);
        entry.* = .{ .owner = self, .action = action };
        try self.entries.put(arena, entry, entry);
        var item = row;
        item.click = .{ .context = entry, .callback = Entry.click };
        return item;
    }

    pub fn add(self: *Menu, id: []const u8, item: ui.ContextMenuItem) !void {
        try self.items.append(self.arena.allocator(), try self.clickable(.{ .command = id }, item));
    }

    /// Local upstream Action subclasses are allocated with this menu. The action
    /// and its arguments remain available through the hide event and dispatch.
    pub fn addAction(self: *Menu, id: []const u8, label: []const u8, checked: ?bool, value: anytype) !void {
        const T = @TypeOf(value);
        const arena = self.arena.allocator();
        const context = try arena.create(T);
        context.* = value;
        const Action = @import("../../../base/common/actions.zig").Action;
        const action = try arena.create(Action);
        action.* = Action.init(arena, id, label, null, true, struct {
            fn run(ptr: *anyopaque, _: ?*const anyopaque) !void {
                const target: *T = @ptrCast(@alignCast(ptr));
                return target.run();
            }
        }.run, context);
        action.checked_state = checked;
        try self.items.append(arena, try self.menuItem(action.interface()));
    }

    pub fn separator(self: *Menu) !void {
        try self.items.append(self.arena.allocator(), .{ .type = .separator });
    }

    pub fn appendActions(self: *Menu, entries: []const IAction) !void {
        try self.createMenu(&self.items, entries);
    }

    pub fn appendMenuActions(self: *Menu, service: *api.MenuService, id: @import("../../actions/common/actions.zig").MenuId, context: @import("../../contextkey/common/contextkey.zig").IContext, exclude_navigation: bool) !void {
        return self.appendMenuActionsWithOptions(service, id, context, exclude_navigation, .{});
    }

    pub fn appendMenuActionsWithOptions(self: *Menu, service: *api.MenuService, id: @import("../../actions/common/actions.zig").MenuId, context: @import("../../contextkey/common/contextkey.zig").IContext, exclude_navigation: bool, options: api.MenuActionOptions) !void {
        const arena = self.arena.allocator();
        try self.resolved.ensureUnusedCapacity(arena, 1);
        const actions = try service.getMenuActionsWithOptions(arena, id, context, options);
        self.resolved.appendAssumeCapacity(actions);
        for (actions.groups) |group| {
            if (exclude_navigation and std.mem.eql(u8, group.id, "navigation")) continue;
            if (group.actions.len == 0) continue;
            if (self.items.items.len != 0) try self.separator();
            try self.createMenu(&self.items, group.actions);
        }
    }

    // NativeContextMenuService.createMenu represents group titles as disabled
    // rows. A labeled separator takes precedence over the first action's title.
    fn createMenu(self: *Menu, items: *std.ArrayList(ui.ContextMenuItem), entries: []const IAction) anyerror!void {
        const arena = self.arena.allocator();
        var group_start = true;
        var separator_label: []const u8 = "";
        for (entries) |action| {
            if (@import("../../../base/common/actions.zig").Separator.isSeparator(action)) {
                group_start = true;
                separator_label = action.label();
                if (separator_label.len != 0 and items.items.len == 0) continue;
                try items.append(arena, .{ .type = .separator });
                continue;
            }
            if (group_start) {
                group_start = false;
                const title = if (separator_label.len != 0) separator_label else if (api.MenuItemAction.from(action)) |item| item.group_title else if (api.SubmenuItemAction.from(action)) |submenu| submenu.group_title else null;
                if (title) |label| try items.append(arena, .{ .label = try self.nativeLabel(label), .enabled = false });
            }
            try items.append(arena, try self.menuItem(action));
        }
    }

    fn nativeLabel(self: *Menu, label: []const u8) ![]const u8 {
        // Electron escapes ampersands for native mnemonics. Cells display them literally.
        const plain = try @import("../../../base/common/iconLabels.zig").stripIcons(self.arena.allocator(), label);
        return std.mem.trim(u8, plain, " \t\n\r");
    }

    fn menuItem(self: *Menu, action: IAction) anyerror!ui.ContextMenuItem {
        if (api.SubmenuItemAction.from(action)) |submenu| {
            var children: std.ArrayList(ui.ContextMenuItem) = .empty;
            try self.createMenu(&children, submenu.actions);
            return .{ .type = .submenu, .label = try self.nativeLabel(action.label()), .enabled = action.enabled(), .submenu = children.items };
        }
        if (@import("../../../base/common/actions.zig").SubmenuAction.from(action)) |submenu| {
            var children: std.ArrayList(ui.ContextMenuItem) = .empty;
            try self.createMenu(&children, submenu.actions);
            return .{ .type = .submenu, .label = try self.nativeLabel(action.label()), .enabled = action.enabled(), .submenu = children.items };
        }
        const checked = action.checked();
        const registered = api.MenuItemAction.from(action);
        const radio = if (registered) |item| if (item.item.toggled) |expr| expr.* == .Equals else false else false;
        const shortcut = if (registered) |item| item.keybindingLabel() else null;
        return self.clickable(.{ .registered = action }, .{ .label = try self.nativeLabel(action.label()), .enabled = action.enabled(), .type = if (radio) .radio else if (checked != null) .checkbox else .normal, .checked = checked orelse false, .accelerator = if (shortcut) |label| try self.arena.allocator().dupe(u8, label) else "" });
    }

    pub fn notifyFocus(self: *Menu) void {
        const on_focus = self.on_focus orelse return;
        const entry: ?*Entry = blk: {
            const item = self.popup.?.focusedItem() orelse break :blk null;
            const handler = item.click orelse break :blk null;
            break :blk self.entries.get(handler.context orelse break :blk null);
        };
        if (entry == self.focused_entry) return;
        self.focused_entry = entry;
        on_focus(self.context, if (entry) |value| switch (value.action) {
            .command => |id| id,
            .registered => |action| action.id(),
        } else null);
    }

    pub fn runSelected(self: *Menu) !void {
        const entry = self.selected orelse return;
        switch (entry.action) {
            .command => |id| try self.run(self.context, id),
            .registered => |action| {
                const actions = @import("../../../base/common/actions.zig");
                const target = actions.getActionForAltMode(action, self.selected_event.alt_key, self.selected_event.shift_key);
                try target.execute(null);
            },
        }
    }

    pub fn show(self: *Menu, anchor: Anchor, theme: ui.ContextMenuTheme) !void {
        self.opening_press = anchor.opening_press;
        var options: ui.contextmenu.Options = .{ .theme = theme };
        if (anchor.width > 0 and anchor.height > 0) {
            options.anchor = .{ .x = anchor.x, .y = anchor.y, .width = anchor.width, .height = anchor.height };
            options.anchor_axis = anchor.axis;
            options.anchor_alignment = anchor.alignment;
            options.anchor_position = anchor.position;
        } else {
            options.x = anchor.x;
            options.y = anchor.y;
        }
        self.popup = try ui.contextmenu.popup(self.arena.child_allocator, self.items.items, options, null);
    }
};

test "context menu focus only resolves entries owned by the menu" {
    const allocator = std.testing.allocator;
    const Probe = struct {
        focused: ?[]const u8 = null,

        fn run(_: *@This(), _: []const u8) anyerror!void {}

        fn focus(context: *anyopaque, id: ?[]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.focused = id;
        }
    };
    const menu = try Menu.init(allocator, Probe{}, Probe.run);
    defer menu.deinit();
    const foreign = try Menu.init(allocator, Probe{}, Probe.run);
    defer foreign.deinit();
    try menu.add("local", .{ .label = "Local" });
    try foreign.add("foreign", .{ .label = "Foreign" });
    // The foreign row has the same click callback but belongs to another menu.
    try menu.items.append(menu.arena.allocator(), foreign.items.items[0]);

    menu.on_focus = Probe.focus;
    try menu.show(.{ .x = 0, .y = 0 }, .{});
    _ = menu.popup.?.handleKey(&.{ .key = .home });
    menu.notifyFocus();
    const probe = menu.getActionsContext(Probe).?;
    try std.testing.expectEqualStrings("local", probe.focused.?);
    _ = menu.popup.?.handleKey(&.{ .key = .down });
    menu.notifyFocus();
    try std.testing.expect(probe.focused == null);
    _ = menu.popup.?.handleKey(&.{ .key = .up });
    menu.notifyFocus();
    try std.testing.expectEqualStrings("local", probe.focused.?);
}
