// Port of the Manage action in src/vs/workbench/browser/parts/globalCompositeBar.ts.
// The terminal has key-down only. The menu retains the two locally registered
// destinations. Account actions, touch and profile context menus are separate.
// With a horizontal activity bar, the status bar hosts the Manage gear instead
// of reserving a title-bar row for it.
const std = @import("std");
const ui = @import("ui");
const CommandRegistry = @import("../commands.zig").CommandRegistry;
const context_menu = @import("../../../platform/contextview/browser/contextMenuService.zig");
const statusbar_mod = @import("statusbar/statusbarPart.zig");
const config_keys = @import("../../../platform/configuration/common/configuration.zig");
const layout_service = @import("../../services/layout/browser/layoutService.zig");
const WorkspaceContextService = @import("../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const icon_presentation = @import("../../../platform/theme/common/iconPresentation.zig");
const codicons = @import("../../../base/common/codicons.zig");
const SignalSubscription = @import("../../../base/common/event.zig").SignalSubscription;

pub const global_activity_id = "workbench.actions.manage";
pub const status_entry_id = "status.manage";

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

/// Hosts Manage in the status bar when the activity bar moves to the top or
/// bottom of the side bar. The gear occupies no extra row and keeps the same
/// menu anchored above its status-bar cell.
pub const GlobalActivityStatus = struct {
    statusbar: ?*statusbar_mod.StatusbarService = null,
    action: ?*GlobalActivityActionViewItem = null,
    commands: ?*CommandRegistry = null,
    configuration: ?config_keys.IConfigurationService = null,
    workspace: ?*const WorkspaceContextService = null,
    configuration_listener: ?SignalSubscription = null,
    entry: ?statusbar_mod.EntryAccessor = null,
    icons: ?icon_presentation.IIconPresenter = null,
    glyph: []const u8 = "⚙",
    visible: bool = false,

    pub fn attach(self: *GlobalActivityStatus) !void {
        const commands = self.commands orelse return;
        try commands.platform.register(.{
            .id = global_activity_id,
            .context = self,
            .run = activate,
        });
    }

    pub fn bindConfiguration(
        self: *GlobalActivityStatus,
        configuration: config_keys.IConfigurationService,
        workspace: *const WorkspaceContextService,
    ) !void {
        self.configuration = configuration;
        self.workspace = workspace;
        if (self.configuration_listener) |listener| listener.dispose();
        self.configuration_listener = if (configuration.on_did_change_configuration) |changes|
            try changes.listenDisposable(self, onConfigurationChange)
        else
            null;
        try self.apply();
    }

    pub fn deinit(self: *GlobalActivityStatus) void {
        if (self.configuration_listener) |listener| listener.dispose();
        self.configuration_listener = null;
        self.setVisible(false) catch {};
    }

    pub fn setIconPresenter(self: *GlobalActivityStatus, icons: ?icon_presentation.IIconPresenter) void {
        self.icons = icons;
        self.glyph = resolveGlyph(icons);
        if (self.entry) |entry| updateEntry(entry, self.glyph);
    }

    fn onConfigurationChange(change: config_keys.Change, self: *GlobalActivityStatus) !void {
        if (change.keys.len > 0 and !config_keys.affectsConfiguration(change, layout_service.LayoutSettings.activity_bar_location)) return;
        try self.apply();
    }

    fn apply(self: *GlobalActivityStatus) !void {
        const configuration = self.configuration orelse return;
        const root: ?[]const u8 = if (self.workspace) |workspace| blk: {
            const folders = workspace.workspaceFolders();
            break :blk if (folders.len == 0) null else folders[0].resource;
        } else null;
        const values = layout_service.LayoutSettingsValues.load(configuration, root);
        const show = values.activity_bar_location == .top or values.activity_bar_location == .bottom;
        try self.setVisible(show);
    }

    fn setVisible(self: *GlobalActivityStatus, visible: bool) !void {
        if (visible == self.visible) return;
        if (visible) {
            const statusbar = self.statusbar orelse return;
            self.glyph = resolveGlyph(self.icons);
            self.entry = try statusbar.addEntry(.{
                .name = "Manage",
                .aria_label = "Manage",
                .text = self.glyph,
                .tooltip = "Manage",
                .command = .{ .id = global_activity_id },
            }, status_entry_id, .right, .{ .number = -1 });
            self.visible = true;
        } else {
            self.visible = false;
            if (self.entry) |entry| entry.dispose();
            self.entry = null;
        }
    }

    fn activate(context: *anyopaque) anyerror!void {
        const self: *GlobalActivityStatus = @ptrCast(@alignCast(context));
        const action = self.action orelse return;
        const statusbar = self.statusbar orelse return;
        const rect = statusbar.main_part.entryRect(status_entry_id) orelse return;
        var anchor = context_menu.Anchor.rect(rect, false);
        anchor.alignment = .right;
        anchor.position = .above;
        try action.run(anchor);
    }
};

fn resolveGlyph(presenter: ?icon_presentation.IIconPresenter) []const u8 {
    const icon = icon_presentation.codicon(codicons.Codicon.gear, "⚙");
    return if (presenter) |icons| icons.resolveIcon(icon) else icon.fallback;
}

fn updateEntry(accessor: statusbar_mod.EntryAccessor, glyph: []const u8) void {
    accessor.update(.{
        .name = "Manage",
        .aria_label = "Manage",
        .text = glyph,
        .tooltip = "Manage",
        .command = .{ .id = global_activity_id },
    });
}
