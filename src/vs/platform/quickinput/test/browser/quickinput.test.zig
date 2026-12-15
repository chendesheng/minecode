// Adapted cases from `src/vs/platform/quickinput/test/browser/quickinput.test.ts`
// for the portable quick-pick model used by quick open.

const std = @import("std");
const quick_input = @import("../../common/quickInput.zig");
const QuickPick = @import("../../browser/quickInput.zig").QuickPick;

fn items() [4]quick_input.QuickPickItem {
    return .{
        .{ .separator = .{ .label = "group" } },
        .{ .item = .{ .id = "a", .label = "Alpha" } },
        .{ .item = .{ .id = "b", .label = "Beta" } },
        .{ .item = .{ .id = "c", .label = "Gamma" } },
    };
}

test "quickinput: first and second activation are one-shot" {
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();

    const values = items();
    try picker.setItems(&values);
    try std.testing.expectEqualStrings("a", picker.activeItem().?.id);
    try std.testing.expectEqual(quick_input.ItemActivation.first, picker.item_activation);

    picker.item_activation = .second;
    try picker.setItems(&values);
    try std.testing.expectEqualStrings("b", picker.activeItem().?.id);
    try std.testing.expectEqual(quick_input.ItemActivation.first, picker.item_activation);
}

test "quickinput: navigation skips separators and wraps" {
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();
    const values = items();
    try picker.setItems(&values);

    picker.focusPrevious();
    try std.testing.expectEqualStrings("c", picker.activeItem().?.id);
    picker.focusNext();
    try std.testing.expectEqualStrings("a", picker.activeItem().?.id);
    picker.focusLast();
    try std.testing.expectEqualStrings("c", picker.activeItem().?.id);
    picker.focusFirst();
    try std.testing.expectEqualStrings("a", picker.activeItem().?.id);
}

test "quickinput: page navigation clamps to items" {
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();
    const values = items();
    try picker.setItems(&values);
    picker.page_size = 2;
    picker.focusNextPage();
    try std.testing.expectEqualStrings("c", picker.activeItem().?.id);
    picker.focusNextPage();
    try std.testing.expectEqualStrings("c", picker.activeItem().?.id);
    picker.focusPreviousPage();
    try std.testing.expectEqualStrings("a", picker.activeItem().?.id);
}

test "quickinput: accept selects the active item and hides" {
    const State = struct {
        accepts: usize = 0,
        fn accept(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.accepts += 1;
        }
    };
    var state = State{};
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();
    picker.on_accept_context = &state;
    picker.on_accept = State.accept;
    const values = items();
    try picker.setItems(&values);
    picker.show();
    picker.accept();
    try std.testing.expectEqual(@as(usize, 1), state.accepts);
    try std.testing.expectEqualStrings("a", picker.selectedItem().?.id);
    picker.hide();
    try std.testing.expect(!picker.isVisible());
}

test "QuickInputService pick resolves acceptance, cancellation and disposal exactly once" {
    const QuickInputService = @import("../../browser/quickInputService.zig").QuickInputService;
    const State = struct {
        accepted: usize = 0,
        cancelled: usize = 0,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn result(context: *anyopaque, item: ?*const quick_input.Item) !void {
            const state: *@This() = @ptrCast(@alignCast(context));
            if (item) |value| {
                try std.testing.expectEqualStrings("b", value.id);
                state.accepted += 1;
            } else state.cancelled += 1;
        }
    };
    var state = State{};
    const service = try QuickInputService.init(std.testing.allocator, std.testing.io, .{ .context = &state, .show = State.show, .hide = State.hide });
    var disposed = false;
    defer if (!disposed) service.deinit();
    const values = items();
    try service.pick(&values, .{ .active_id = "b" }, State.result, &state);
    service.pickerRef().accept();
    try std.testing.expectEqual(@as(usize, 1), state.accepted);
    try std.testing.expectEqual(@as(usize, 0), state.cancelled);

    try service.pick(&values, .{}, State.result, &state);
    service.hide();
    try std.testing.expectEqual(@as(usize, 1), state.cancelled);
    service.hide();
    try std.testing.expectEqual(@as(usize, 1), state.cancelled);

    try service.pick(&values, .{}, State.result, &state);
    service.deinit();
    disposed = true;
    try std.testing.expectEqual(@as(usize, 1), state.accepted);
    try std.testing.expectEqual(@as(usize, 2), state.cancelled);
}

test "quickinput: setting value notifies change listeners" {
    const State = struct {
        changes: usize = 0,
        fn changed(context: *anyopaque) void {
            const state: *@This() = @ptrCast(@alignCast(context));
            state.changes += 1;
        }
    };
    var state = State{};
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();
    picker.on_change_context = &state;
    picker.on_change = State.changed;
    try picker.setValue("changed");
    try std.testing.expectEqual(@as(usize, 1), state.changes);
    try std.testing.expectEqualStrings("changed", picker.value.items);
    try picker.setValue("changed");
    try std.testing.expectEqual(@as(usize, 1), state.changes);
}

test "quickinput: setting items notifies the active-item listener" {
    const State = struct {
        changes: usize = 0,
        fn changed(context: *anyopaque) void {
            const state: *@This() = @ptrCast(@alignCast(context));
            state.changes += 1;
        }
    };
    var state = State{};
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();
    picker.on_active_context = &state;
    picker.on_active = State.changed;
    const values = items();
    try picker.setItems(&values);
    try std.testing.expectEqual(@as(usize, 1), state.changes);
    try std.testing.expectEqualStrings("a", picker.activeItem().?.id);
}

test "quickinput: selected items do not carry over to the next set of items" {
    const State = struct {
        picker: *QuickPick,
        next_items: []const quick_input.QuickPickItem,
        accepted: usize = 0,
        selections: usize = 0,

        fn selected(context: *anyopaque) void {
            const state: *@This() = @ptrCast(@alignCast(context));
            state.selections += 1;
        }
        fn accept(context: *anyopaque) void {
            const state: *@This() = @ptrCast(@alignCast(context));
            state.accepted += 1;
            if (state.accepted == 1) {
                state.picker.can_select_many = true;
                state.picker.setItems(state.next_items) catch {};
            }
        }
    };
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();
    const first = [_]quick_input.QuickPickItem{.{ .item = .{ .label = "step 1" } }};
    const next = [_]quick_input.QuickPickItem{
        .{ .item = .{ .label = "a" } },
        .{ .item = .{ .label = "b" } },
        .{ .item = .{ .label = "c" } },
    };
    try picker.setItems(&first);
    picker.show();
    var state = State{ .picker = &picker, .next_items = &next };
    picker.on_selection_context = &state;
    picker.on_selection = State.selected;
    picker.on_accept_context = &state;
    picker.on_accept = State.accept;
    picker.accept();
    picker.accept();
    try std.testing.expectEqual(@as(usize, 2), state.accepted);
    try std.testing.expectEqual(@as(usize, 2), state.selections);
    try std.testing.expectEqual(@as(usize, 0), picker.checked_ids.items.len);
}

test "quickinput: itemActivation none leaves no active item after setting items" {
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();
    const values = items();
    try picker.setItems(&values);
    try std.testing.expectEqualStrings("a", picker.activeItem().?.id);
    picker.item_activation = .none;
    try picker.setItems(&values);
    try std.testing.expect(picker.activeItem() == null);
    try std.testing.expect(picker.active_index == null);
    try std.testing.expectEqual(quick_input.ItemActivation.first, picker.item_activation);
}

test "quickinput: isKeyModified returns false when no modifiers are pressed" {
    try std.testing.expect(!quick_input.isKeyModified(quick_input.no_key_mods));
    try std.testing.expect(!quick_input.isKeyModified(.{ .ctrl_cmd = false, .alt = false, .shift = false }));
}

test "quickinput: isKeyModified returns true when any modifier is pressed" {
    try std.testing.expect(quick_input.isKeyModified(.{ .ctrl_cmd = true, .alt = false, .shift = false }));
    try std.testing.expect(quick_input.isKeyModified(.{ .ctrl_cmd = false, .alt = true, .shift = false }));
    try std.testing.expect(quick_input.isKeyModified(.{ .ctrl_cmd = false, .alt = false, .shift = true }));
    try std.testing.expect(quick_input.isKeyModified(.{ .ctrl_cmd = true, .alt = true, .shift = true }));
}

test "quickinput: input service resolves the typed value on accept" {
    const QuickInputService = @import("../../browser/quickInputService.zig").QuickInputService;
    const State = struct {
        accepted: usize = 0,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn result(context: *anyopaque, value: ?[]const u8) !void {
            const state: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectEqualStrings("foo", value.?);
            state.accepted += 1;
        }
    };
    var state = State{};
    const service = try QuickInputService.init(std.testing.allocator, std.testing.io, .{ .context = &state, .show = State.show, .hide = State.hide });
    defer service.deinit();
    try service.input("", State.result, &state);
    try service.pickerRef().setValue("foo");
    service.pickerRef().accept();
    try std.testing.expectEqual(@as(usize, 1), state.accepted);
}

test "quickinput: keepScrollPosition works with active items" {
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();
    var values: [1000]quick_input.QuickPickItem = undefined;
    for (&values) |*value| value.* = .{ .item = .{ .label = "item" } };
    try picker.setItems(&values);
    picker.setActiveIndex(values.len - 1);
    const cursor_top = picker.scroll_top;
    try std.testing.expect(cursor_top != 0);

    picker.keep_scroll_position = true;
    picker.setActiveIndex(0);
    try std.testing.expectEqual(cursor_top, picker.scroll_top);
    picker.keep_scroll_position = false;
    picker.setActiveIndex(0);
    try std.testing.expectEqual(@as(usize, 0), picker.scroll_top);
}

test "quickinput: keepScrollPosition works with items" {
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();
    var values: [1000]quick_input.QuickPickItem = undefined;
    for (&values) |*value| value.* = .{ .item = .{ .label = "item" } };
    try picker.setItems(&values);
    picker.setActiveIndex(values.len - 1);
    const cursor_top = picker.scroll_top;
    try std.testing.expect(cursor_top != 0);

    picker.keep_scroll_position = true;
    try picker.setItems(&values);
    try std.testing.expectEqual(cursor_top, picker.scroll_top);
    picker.keep_scroll_position = false;
    try picker.setItems(&values);
    try std.testing.expectEqual(@as(usize, 0), picker.scroll_top);
}
