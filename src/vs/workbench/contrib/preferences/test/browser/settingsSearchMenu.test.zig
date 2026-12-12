// Port of src/vs/workbench/contrib/preferences/test/browser/settingsSearchMenu.test.ts.
const std = @import("std");
const Dropdown = @import("../../browser/settingsSearchMenu.zig").SettingsSearchFilterDropdownMenuActionViewItem;

const Input = struct {
    query: std.ArrayList(u8) = .empty,
    focused: usize = 0,
    suggest: bool = false,

    fn get(ptr: *anyopaque) []const u8 {
        const self: *Input = @ptrCast(@alignCast(ptr));
        return self.query.items;
    }

    fn set(ptr: *anyopaque, value: []const u8, suggest: bool) !void {
        const self: *Input = @ptrCast(@alignCast(ptr));
        self.query.clearRetainingCapacity();
        try self.query.appendSlice(std.testing.allocator, value);
        self.focused += 1;
        self.suggest = suggest;
    }

    fn dropdown(self: *Input) Dropdown {
        return .{ .allocator = std.testing.allocator, .widget = self, .get_value = get, .set_and_focus = set };
    }
};

test "SettingsSearchFilterDropdownMenuActionViewItem groups ExP Assigned with Advanced and preserves other filters" {
    const initial = "@modified @tag:experimental font";
    var input = Input{};
    defer input.query.deinit(std.testing.allocator);
    try input.query.appendSlice(std.testing.allocator, initial);
    var dropdown = input.dropdown();
    const menu = try dropdown.getActions();
    defer menu.deinit();
    const items = menu.items.items;
    const last = items.len - 1;
    try std.testing.expectEqual(.separator, items[last - 2].type);
    try std.testing.expectEqualStrings("Advanced", items[last - 1].label);
    try std.testing.expectEqualStrings("ExP Assigned", items[last].label);
    try std.testing.expect(!items[last].checked);
    const id = "expAssignmentSettingsSearch";
    var count: usize = 0;
    for (Dropdown.actions) |action| {
        if (std.mem.eql(u8, action.id, id)) count += 1;
    }
    try std.testing.expectEqual(1, count);
    try dropdown.run(id);
    try std.testing.expectEqualStrings(initial ++ " @tag:expassigned", input.query.items);
    const updated = try dropdown.getActions();
    defer updated.deinit();
    try std.testing.expect(updated.items.items[last].checked);
    try dropdown.run(id);
    try std.testing.expectEqualStrings(initial, input.query.items);
    try std.testing.expectEqual(2, input.focused);
}

test "SettingsSearchFilterDropdownMenuActionViewItem replaces exclusive filters and triggers suggestions for prefixes" {
    var input = Input{};
    defer input.query.deinit(std.testing.allocator);
    try input.query.appendSlice(std.testing.allocator, "font @tag:preview @tag:experimental @modified  ");
    var dropdown = input.dropdown();
    try dropdown.run("stableSettingsSearch");
    try std.testing.expectEqualStrings("font @modified @stable", input.query.items);
    try dropdown.run("previewSettingsSearch");
    try std.testing.expectEqualStrings("font @modified @tag:preview", input.query.items);
    try dropdown.run("previewSettingsSearch");
    try std.testing.expectEqualStrings("font @modified", input.query.items);
    try std.testing.expect(!input.suggest);
    try dropdown.run("featuresSettingsSearch");
    try std.testing.expectEqualStrings("font @modified @feature:", input.query.items);
    try std.testing.expect(input.suggest);
}
