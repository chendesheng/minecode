// Port of OpenRecentAction and ReloadWindowAction from src/vs/workbench/browser/actions/windowActions.ts.
const std = @import("std");
const quick = @import("../../../platform/quickinput/common/quickInput.zig");
const recent = @import("../../../platform/workspaces/common/workspaces.zig");
const dialogs = @import("../../services/dialogs/browser/abstractFileDialogService.zig");
const Accessor = @import("../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const keys = @import("../../../base/common/keyCodes.zig");
const keybindings = @import("../../../platform/keybinding/common/keybindingsRegistry.zig");
// Terminal adaptation: Ctrl+H is Backspace in terminals, so editor Replace
// uses Ctrl+R when `editorTextFocus` is active; Open Recent keeps Ctrl+R
// everywhere else.
const no_editor_text_focus = contextkey.Expr{ .Not = "editorTextFocus" };
pub const open_recent = actions.Action2{
    .command = .{ .id = "workbench.action.openRecent", .title = "Open Recent...", .category = "File" },
    .context = @constCast(&{}),
    .run_fn = open,
    .f1 = true,
    .keybindings = &.{.{
        .id = "workbench.action.openRecent",
        .weight = @backingInt(keybindings.KeybindingWeight.WorkbenchContrib),
        .when = &no_editor_text_focus,
        .bindings = .{ .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.KeyR), .mac = .{ .primary = keys.KeyMod.WinCtrl | @backingInt(keys.KeyCode.KeyR) } },
    }},
};

fn open(_: *anyopaque, accessor: Accessor) !void {
    const services = try dialogs.OpenServices.init(accessor);
    const a = services.workspace.allocator;
    const state = try a.create(Pick);
    errdefer a.destroy(state);
    state.* = .{
        .arena = .init(a),
        .services = services,
        .workspaces = (try accessor.get(recent.workspaces_service_id)).*,
        .input = try accessor.get(quick.quick_input_service_id),
        .notifications = try accessor.get(@import("../../../platform/notification/common/notification.zig").notification_service_id),
    };
    errdefer state.arena.deinit();
    const items = try state.items();
    try state.input.showSession(.{
        .placeholder = "Select to open",
        .items = items,
        .active_id = state.activeId(items),
        .match_on_description = true,
    }, .{ .context = state, .on_accept = Pick.accept, .on_hide = Pick.hidden, .on_button = Pick.button });
}

const Pick = struct {
    arena: std.heap.ArenaAllocator,
    services: dialogs.OpenServices,
    input: *quick.IQuickInputService,
    notifications: *@import("../../../platform/notification/common/notification.zig").INotificationService,
    workspaces: recent.IWorkspacesService,
    entries: []const recent.Recent = &.{},

    fn items(self: *Pick) ![]const quick.QuickPickItem {
        const a = self.arena.allocator();
        self.entries = try self.workspaces.getRecentlyOpened(a);
        const has_workspace = for (self.entries) |entry| {
            if (entry.kind == .workspace) break true;
        } else false;
        var rows: std.ArrayList(quick.QuickPickItem) = .empty;
        for ([_]bool{ false, true }) |files| {
            var first = true;
            for (self.entries) |entry| {
                if ((entry.kind == .file) != files) continue;
                if (first) try rows.append(a, .{ .separator = .{ .label = if (files) "files" else if (has_workspace) "folders & workspaces" else "folders" } });
                first = false;
                const name = std.fs.path.basename(entry.path);
                try rows.append(a, .{ .item = .{
                    .id = entry.path,
                    .label = if (name.len == 0) entry.path else name,
                    .description = std.fs.path.dirname(entry.path) orelse "",
                    .file_icon = files,
                    .buttons = &.{.{ .handle = 0, .tooltip = "Remove from Recently Opened", .glyph = '×' }},
                } });
            }
        }
        return rows.items;
    }

    fn activeId(self: *Pick, rows: []const quick.QuickPickItem) ?[]const u8 {
        const workspace = self.services.workspace.getWorkspace();
        const current = workspace.configuration orelse if (workspace.folders.items.len == 1) workspace.folders.items[0].resource else return null;
        var skip_current = false;
        for (rows) |row| if (row == .item) {
            if (!skip_current and std.mem.eql(u8, row.item.id, current)) {
                skip_current = true;
                continue;
            }
            return row.item.id;
        };
        return null;
    }

    fn button(ctx: *anyopaque, id: ?[]const u8, _: quick.Button) void {
        const self: *Pick = @ptrCast(@alignCast(ctx));
        self.workspaces.removeRecentlyOpened(id orelse return) catch return;
        const rows = self.items() catch return;
        _ = self.input.updateSession(self, .{ .items = rows }) catch {};
    }

    fn accept(ctx: *anyopaque, _: []const u8, selection: []const []const u8) void {
        const self: *Pick = @ptrCast(@alignCast(ctx));
        if (selection.len != 1) return;
        for (self.entries) |entry| {
            if (!std.mem.eql(u8, entry.path, selection[0])) continue;
            const a = self.arena.child_allocator;
            const path = a.dupe(u8, entry.path) catch return;
            defer a.free(path);
            const services = self.services;
            const kind: dialogs.OpenKind = switch (entry.kind) {
                .file => .file,
                .workspace => .workspace,
                .folder => .folder,
            };
            const notifications = self.notifications;
            self.input.hideSession(self);
            services.open(kind, path) catch |err| notifications.err(.{ .text = @errorName(err) });
            return;
        }
    }

    fn hidden(ctx: *anyopaque) void {
        const self: *Pick = @ptrCast(@alignCast(ctx));
        const a = self.arena.child_allocator;
        self.arena.deinit();
        a.destroy(self);
    }
};

const actions = @import("../../../platform/actions/common/actions.zig");
const contextkey = @import("../../../platform/contextkey/common/contextkey.zig");
const is_development = contextkey.Expr{ .Defined = "isDevelopment" };
pub const reload_window: actions.Action2 = .{
    .command = .{ .id = "workbench.action.reloadWindow", .title = "Reload Window", .category = "Developer" },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = reload,
    .keybindings = &.{.{
        .id = "workbench.action.reloadWindow",
        .bindings = .{ .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.KeyR) },
        .weight = 250,
        .when = &is_development,
    }},
};

fn reload(_: *anyopaque, accessor: Accessor) !void {
    try (try accessor.get(@import("../../services/host/browser/host.zig").host_service_id)).reload();
}
