// Port of the Manage action in src/vs/workbench/browser/parts/globalCompositeBar.ts.
// The terminal has key-down only. The menu retains the two locally registered
// destinations. Account actions, touch and profile context menus are separate.
const std = @import("std");
const ui = @import("ui");
const CommandRegistry = @import("../commands.zig").CommandRegistry;
const context_menu = @import("../../../platform/contextview/browser/contextMenuService.zig");

pub const GlobalActivityActionViewItem = struct {
    allocator: std.mem.Allocator,
    commands: *CommandRegistry,
    menus: context_menu.IContextMenuService,

    in_activity_bar: bool = false,

    fn anchorFor(self: *const GlobalActivityActionViewItem, container: *ui.Node, press: bool) context_menu.Anchor {
        var anchor = context_menu.Anchor.rect(container.boundingRect(), press);
        if (self.in_activity_bar) {
            anchor.axis = .horizontal;
            anchor.alignment = .right;
        }
        return anchor;
    }

    pub fn render(self: *GlobalActivityActionViewItem, container: *ui.Node) !void {
        try container.setAttribute("role", "button");
        try container.setAttribute("aria-label", "Manage");
        container.setFocusable(true);
        try container.addEventListener(.{ .context = self, .mouse_down = onMouseDown, .key_down = onKeyDown });
    }

    fn onMouseDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
        event.preventDefault();
        event.stopPropagation();
        if (event.button == .right) return;
        const self: *GlobalActivityActionViewItem = @ptrCast(@alignCast(context.?));
        self.run(self.anchorFor(event.current_target.?, true)) catch {};
    }

    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        if (event.mods.ctrl or event.mods.alt or event.mods.shift) return;
        switch (event.key) {
            .enter => {},
            .char => |ch| if (ch != ' ') return,
            else => return,
        }
        event.preventDefault();
        event.stopPropagation();
        const self: *GlobalActivityActionViewItem = @ptrCast(@alignCast(context.?));
        self.run(self.anchorFor(event.current_target.?, false)) catch {};
    }

    pub fn run(self: *GlobalActivityActionViewItem, anchor: context_menu.Anchor) !void {
        const CommandAction = struct {
            commands: *CommandRegistry,
            id: []const u8,

            pub fn run(action: *@This()) !void {
                _ = try action.commands.execute(action.id);
            }
        };
        const menu = try context_menu.Menu.init(self.allocator, @as(u8, 0), struct {
            fn run(_: *u8, _: []const u8) !void {}
        }.run);
        errdefer menu.deinit();
        try menu.addAction("workbench.action.openSettings", "Settings", null, CommandAction{ .commands = self.commands, .id = "workbench.action.openSettings" });
        try menu.addAction("workbench.action.openGlobalKeybindingsFile", "Keyboard Shortcuts (JSON)", null, CommandAction{ .commands = self.commands, .id = "workbench.action.openGlobalKeybindingsFile" });
        try self.menus.showContextMenu(menu, anchor);
    }
};
