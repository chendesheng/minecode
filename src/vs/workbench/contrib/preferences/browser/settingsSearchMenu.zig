// Port of src/vs/workbench/contrib/preferences/browser/settingsSearchMenu.ts.
// The terminal context menu owns the action snapshot until dispatch. The pane
// supplies the search widget's live value and the focus/suggest operation.
const std = @import("std");
const context = @import("../../../../platform/contextview/browser/contextMenuService.zig");
const preferences = @import("../../../services/preferences/common/preferences.zig");
const EXP_ASSIGNMENT_SETTING_TAG = @import("../common/preferences.zig").EXP_ASSIGNMENT_SETTING_TAG;

pub const SettingsSearchFilterDropdownMenuActionViewItem = struct {
    allocator: std.mem.Allocator,
    widget: *anyopaque,
    get_value: *const fn (*anyopaque) []const u8,
    set_and_focus: *const fn (*anyopaque, []const u8, bool) anyerror!void,

    const Self = @This();
    const Kind = enum { toggle, exclusive, suggest, append, separator };
    const Action = struct {
        id: []const u8 = "",
        label: []const u8 = "",
        token: []const u8 = "",
        kind: Kind = .toggle,

        pub fn checked(action: Action, query: []const u8) ?bool {
            if (action.kind != .toggle and action.kind != .exclusive) return null;
            var words = std.mem.splitScalar(u8, query, ' ');
            while (words.next()) |word| if (std.mem.eql(u8, word, action.token)) return true;
            return false;
        }
    };

    pub const actions = [_]Action{
        .{ .id = "modifiedSettingsSearch", .label = "Modified", .token = "@modified" },
        .{ .kind = .separator },
        .{ .id = "extSettingsSearch", .label = "Extension ID...", .token = "@ext:", .kind = .suggest },
        .{ .id = "featuresSettingsSearch", .label = "Feature...", .token = "@feature:", .kind = .suggest },
        .{ .id = "tagSettingsSearch", .label = "Tag...", .token = "@tag:", .kind = .suggest },
        .{ .id = "langSettingsSearch", .label = "Language...", .token = "@lang:", .kind = .suggest },
        .{ .id = "idSettingsSearch", .label = "Setting ID...", .token = "@id:", .kind = .append },
        .{ .kind = .separator },
        .{ .id = "onlineSettingsSearch", .label = "Online services", .token = "@tag:usesOnlineServices" },
        .{ .id = "policySettingsSearch", .label = "Organization policies", .token = "@" ++ preferences.POLICY_SETTING_TAG },
        .{ .kind = .separator },
        .{ .id = "stableSettingsSearch", .label = "Stable", .token = "@stable", .kind = .exclusive },
        .{ .id = "previewSettingsSearch", .label = "Preview", .token = "@tag:preview", .kind = .exclusive },
        .{ .id = "experimentalSettingsSearch", .label = "Experimental", .token = "@tag:experimental", .kind = .exclusive },
        .{ .kind = .separator },
        .{ .id = "advancedSettingsSearch", .label = "Advanced", .token = "@tag:advanced" },
        .{ .id = "expAssignmentSettingsSearch", .label = "ExP Assigned", .token = "@tag:" ++ EXP_ASSIGNMENT_SETTING_TAG },
    };

    pub fn getActions(self: Self) !*context.Menu {
        const menu = try context.Menu.init(self.allocator, self, run);
        errdefer menu.deinit();
        const query = self.get_value(self.widget);
        for (actions) |action| {
            if (action.kind == .separator) {
                try menu.separator();
                continue;
            }
            const checked = action.checked(query);
            try menu.add(action.id, .{ .label = action.label, .type = if (checked != null) .checkbox else .normal, .checked = checked orelse false });
        }
        return menu;
    }

    pub fn show(self: Self, service: context.IContextMenuService, anchor: context.Anchor) !void {
        const menu = try self.getActions();
        errdefer menu.deinit();
        var aligned = anchor;
        aligned.alignment = .right;
        try service.showContextMenu(menu, aligned);
    }

    fn exclusive(word: []const u8) bool {
        for (actions) |action| if (action.kind == .exclusive and std.mem.eql(u8, word, action.token)) return true;
        return false;
    }

    pub fn run(self: *Self, id: []const u8) !void {
        const action = for (actions) |item| {
            if (item.kind != .separator and std.mem.eql(u8, item.id, id)) break item;
        } else return;
        const current = self.get_value(self.widget);
        var query: std.ArrayList(u8) = .empty;
        defer query.deinit(self.allocator);
        const remove = action.checked(current) orelse false;
        var words = std.mem.splitScalar(u8, current, ' ');
        var first = true;
        while (words.next()) |word| {
            if (remove and std.mem.eql(u8, word, action.token)) continue;
            if (!remove and action.kind == .exclusive and exclusive(word)) continue;
            if (!first) try query.append(self.allocator, ' ');
            first = false;
            try query.appendSlice(self.allocator, word);
        }
        if (!remove) {
            query.shrinkRetainingCapacity(std.mem.trimEnd(u8, query.items, " \t\r\n").len);
            if (query.items.len != 0 or action.kind == .suggest or action.kind == .append) try query.append(self.allocator, ' ');
            try query.appendSlice(self.allocator, action.token);
        }
        try self.set_and_focus(self.widget, query.items, action.kind == .suggest);
    }
};
