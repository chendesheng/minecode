// Adapted cases from `src/vs/platform/quickinput/test/browser/quickinput.test.ts`
// for the portable quick-pick model used by quick open.

const std = @import("std");
const quick_input = @import("../../common/quickInput.zig");
const QuickPick = @import("../../browser/quickInput.zig").QuickPick;
const QuickInputService = @import("../../browser/quickInputService.zig").QuickInputService;

const section_buttons = [_]quick_input.Button{
    .{ .handle = 1, .tooltip = "Add" },
};

const PickProbe = struct {
    accepted: []const u8 = "",
    accepts: usize = 0,

    fn show(_: *anyopaque, _: *QuickPick) anyerror!void {}
    fn hide(_: *anyopaque) void {}
    fn accept(context: *anyopaque, picker: *QuickPick) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.accepts += 1;
        self.accepted = if (picker.selectedItem()) |item| item.label else "";
    }
};

fn itemIndexByLabel(picker: *const QuickPick, label: []const u8) ?usize {
    for (picker.items.items, 0..) |entry, index| {
        if (entry == .item and std.mem.eql(u8, entry.item.label, label)) return index;
    }
    return null;
}

fn separatorIndexByLabel(picker: *const QuickPick, label: []const u8) ?usize {
    for (picker.items.items, 0..) |entry, index| {
        if (entry == .separator and std.mem.eql(u8, entry.separator.label, label)) return index;
    }
    return null;
}

// The browser test asserts the visible `.quick-input-list-separator` DOM
// nodes. The model equivalent is the inline label preceding each visible
// item: empty/unlabelled separators do not render a section label.
fn expectSectionLabels(picker: *const QuickPick, expected: []const []const u8) !void {
    var actual_index: usize = 0;
    for (picker.items.items, 0..) |entry, index| {
        if (entry != .item or index == 0) continue;
        const previous = picker.items.items[index - 1];
        if (previous != .separator) continue;
        const label = previous.separator.label;
        if (label.len == 0) continue;
        try std.testing.expect(actual_index < expected.len);
        try std.testing.expectEqualStrings(expected[actual_index], label);
        actual_index += 1;
    }
    try std.testing.expectEqual(expected.len, actual_index);
}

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

test "quickinput: itemActivation none triggers the active listener with an empty payload #207832" {
    const ActiveProbe = struct {
        picker: *QuickPick,
        events: usize = 0,
        empty_payloads: usize = 0,
        nonempty_payloads: usize = 0,

        fn changed(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.events += 1;
            if (self.picker.activeItem() == null) {
                self.empty_payloads += 1;
            } else {
                self.nonempty_payloads += 1;
            }
        }
    };
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();
    const values = items();
    try picker.setItems(&values);
    try std.testing.expectEqualStrings("a", picker.activeItem().?.id);
    // Upstream `onDidChangeActive(items)` supplies an empty array here. This
    // model's listener has no argument, so sample `activeItem()` when called.
    var state: ActiveProbe = .{ .picker = &picker };
    picker.on_active_context = &state;
    picker.on_active = ActiveProbe.changed;
    picker.item_activation = .none;
    try picker.setItems(&values);
    try std.testing.expect(picker.activeItem() == null);
    try std.testing.expect(picker.active_index == null);
    try std.testing.expectEqual(quick_input.ItemActivation.first, picker.item_activation);
    try std.testing.expectEqual(@as(usize, 1), state.events);
    try std.testing.expectEqual(@as(usize, 1), state.empty_payloads);
    try std.testing.expectEqual(@as(usize, 0), state.nonempty_payloads);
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

test "quickinput: filtered action headers focus the first visible command" {
    // Adapted from upstream's click/next/previous cases. Browser clicks target
    // `.quick-input-list-separator-as-item` and reach the list's selection
    // handler; the portable model exposes that transition as `clickSeparator`.
    const Action = enum { next, previous, click };
    for ([_]Action{ .next, .previous, .click }) |action| {
        var state: PickProbe = .{};
        const service = try QuickInputService.init(std.testing.allocator, std.testing.io, .{
            .context = &state,
            .show = PickProbe.show,
            .hide = PickProbe.hide,
        });
        defer service.deinit();
        const entries = [_]quick_input.QuickPickItem{
            .{ .separator = .{ .label = "Commands", .buttons = &section_buttons } },
            .{ .item = .{ .label = "hidden command" } },
            .{ .item = .{ .label = "hit one" } },
            .{ .separator = .{ .label = "Other commands", .buttons = &section_buttons } },
            .{ .item = .{ .label = "hit two" } },
        };
        try service.showPick(&entries, .{}, PickProbe.accept, &state);
        try service.picker.setValue("hit");
        service.picker.setActiveIndex(itemIndexByLabel(&service.picker, "hit two").?);
        switch (action) {
            .next => service.picker.focusNextSeparator(),
            .previous => service.picker.focusPreviousSeparator(),
            .click => service.picker.clickSeparator(separatorIndexByLabel(&service.picker, "Commands").?),
        }
        try std.testing.expectEqualStrings("hit one", service.picker.activeItem().?.label);
        service.picker.accept();
        try std.testing.expectEqualStrings("hit one", state.accepted);
        try std.testing.expectEqual(@as(usize, 1), state.accepts);
    }
}

test "quickinput: labelled separators stay inline while navigating rows" {
    // Display-only assertions from upstream (separator height and divider
    // elements) are not portable; keep the active-item and row assertions.
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();
    const entries = [_]quick_input.QuickPickItem{
        .{ .separator = .{ .label = "Inline section" } },
        .{ .item = .{ .label = "First item" } },
        .{ .separator = .{ .label = "Section with actions", .buttons = &section_buttons } },
        .{ .item = .{ .label = "Second item" } },
    };
    try picker.setItems(&entries);
    picker.focusNext();
    try std.testing.expectEqualStrings("Second item", picker.activeItem().?.label);
    try std.testing.expectEqual(@as(usize, 2), picker.rows.items.len);
}

test "quickinput: previous section targets visible matches instead of hidden first children" {
    var state: PickProbe = .{};
    const service = try QuickInputService.init(std.testing.allocator, std.testing.io, .{
        .context = &state,
        .show = PickProbe.show,
        .hide = PickProbe.hide,
    });
    defer service.deinit();
    const entries = [_]quick_input.QuickPickItem{
        .{ .item = .{ .label = "apple" } },
        .{ .separator = .{} },
        .{ .item = .{ .label = "berry" } },
        .{ .item = .{ .label = "apricot" } },
    };
    try service.showPick(&entries, .{}, PickProbe.accept, &state);
    try service.picker.setValue("a");
    service.picker.focusPreviousSeparator();
    try std.testing.expectEqualStrings("apricot", service.picker.activeItem().?.label);
    service.picker.accept();
    try std.testing.expectEqualStrings("apricot", state.accepted);
}

test "quickinput: previous section moves to the current section start before the preceding section" {
    var state: PickProbe = .{};
    const service = try QuickInputService.init(std.testing.allocator, std.testing.io, .{
        .context = &state,
        .show = PickProbe.show,
        .hide = PickProbe.hide,
    });
    defer service.deinit();
    const entries = [_]quick_input.QuickPickItem{
        .{ .item = .{ .label = "A1" } },
        .{ .item = .{ .label = "A2" } },
        .{ .separator = .{} },
        .{ .item = .{ .label = "B1" } },
        .{ .item = .{ .label = "B2" } },
    };
    try service.showPick(&entries, .{}, PickProbe.accept, &state);
    service.picker.focusLast();
    try std.testing.expectEqualStrings("B2", service.picker.activeItem().?.label);
    var active: [3][]const u8 = undefined;
    for (&active) |*label| {
        service.picker.focusPreviousSeparator();
        label.* = service.picker.activeItem().?.label;
    }
    try std.testing.expectEqualStrings("B1", active[0]);
    try std.testing.expectEqualStrings("A1", active[1]);
    try std.testing.expectEqualStrings("B1", active[2]);
}

test "quickinput: next section wraps to the first visible item when filtering hides the original first item" {
    var state: PickProbe = .{};
    const service = try QuickInputService.init(std.testing.allocator, std.testing.io, .{
        .context = &state,
        .show = PickProbe.show,
        .hide = PickProbe.hide,
    });
    defer service.deinit();
    const entries = [_]quick_input.QuickPickItem{
        .{ .item = .{ .label = "hidden" } },
        .{ .item = .{ .label = "hit one" } },
        .{ .separator = .{} },
        .{ .item = .{ .label = "hit two" } },
    };
    try service.showPick(&entries, .{}, PickProbe.accept, &state);
    try service.picker.setValue("hit");
    service.picker.setActiveIndex(itemIndexByLabel(&service.picker, "hit two").?);
    var active: [3][]const u8 = undefined;
    for (&active) |*label| {
        service.picker.focusNextSeparator();
        label.* = service.picker.activeItem().?.label;
    }
    try std.testing.expectEqualStrings("hit one", active[0]);
    try std.testing.expectEqualStrings("hit two", active[1]);
    try std.testing.expectEqualStrings("hit one", active[2]);
}

test "quickinput: previous section distinguishes an action section interior, first item, and header" {
    var state: PickProbe = .{};
    const service = try QuickInputService.init(std.testing.allocator, std.testing.io, .{
        .context = &state,
        .show = PickProbe.show,
        .hide = PickProbe.hide,
    });
    defer service.deinit();
    const entries = [_]quick_input.QuickPickItem{
        .{ .separator = .{ .label = "A", .buttons = &section_buttons } },
        .{ .item = .{ .label = "A1" } },
        .{ .item = .{ .label = "A2" } },
        .{ .separator = .{ .label = "B", .buttons = &section_buttons } },
        .{ .item = .{ .label = "B1" } },
        .{ .item = .{ .label = "B2" } },
    };
    try service.showPick(&entries, .{}, PickProbe.accept, &state);
    service.picker.setActiveIndex(itemIndexByLabel(&service.picker, "B2").?);
    service.picker.focusPreviousSeparator();
    const from_interior = service.picker.activeItem().?.label;
    service.picker.focusPreviousSeparator();
    const from_first_item = service.picker.activeItem().?.label;
    const header = separatorIndexByLabel(&service.picker, "B").?;
    service.picker.setActiveIndex(header);
    try std.testing.expect(service.picker.activeItem() == null);
    service.picker.focusPreviousSeparator();
    const from_header = service.picker.activeItem().?.label;
    try std.testing.expectEqualStrings("B1", from_interior);
    try std.testing.expectEqualStrings("A1", from_first_item);
    try std.testing.expectEqualStrings("A1", from_header);
}

test "quickinput: section navigation starts at the correct boundary with no active item" {
    const Kind = enum { labelled, action, unlabelled };
    for ([_]Kind{ .labelled, .action, .unlabelled }) |kind| {
        var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
        defer picker.deinit();
        const headings = [_][]const u8{ "A", "B", "C" };
        const item_labels = [_][]const u8{ "A1", "B1", "C1" };
        var values: [6]quick_input.QuickPickItem = undefined;
        for (headings, 0..) |heading, index| {
            const buttons: []const quick_input.Button = if (kind == .action) &section_buttons else &.{};
            values[index * 2] = .{ .separator = .{
                .label = if (kind == .unlabelled) "" else heading,
                .buttons = buttons,
            } };
            values[index * 2 + 1] = .{ .item = .{ .label = item_labels[index] } };
        }
        picker.item_activation = .none;
        try picker.setItems(&values);
        try std.testing.expect(picker.activeItem() == null);
        picker.focusPreviousSeparator();
        try std.testing.expectEqualStrings("C1", picker.activeItem().?.label);
        picker.setActiveIndex(null);
        picker.focusNextSeparator();
        try std.testing.expectEqualStrings("A1", picker.activeItem().?.label);
    }
}

test "quickinput: filtering does not carry a section label across an unlabelled boundary" {
    var state: PickProbe = .{};
    const service = try QuickInputService.init(std.testing.allocator, std.testing.io, .{
        .context = &state,
        .show = PickProbe.show,
        .hide = PickProbe.hide,
    });
    defer service.deinit();
    const entries = [_]quick_input.QuickPickItem{
        .{ .separator = .{ .label = "A" } },
        .{ .item = .{ .label = "apple" } },
        .{ .separator = .{} },
        .{ .item = .{ .label = "berry" } },
    };
    try service.showPick(&entries, .{}, PickProbe.accept, &state);
    const queries = [_][]const u8{ "berry", "apple", "" };
    const active_labels = [_][]const u8{ "berry", "apple", "apple" };
    const sections: [3][]const []const u8 = .{
        &.{},
        &.{"A"},
        &.{"A"},
    };
    for (queries, 0..) |query, index| {
        try service.picker.setValue(query);
        try std.testing.expectEqualStrings(active_labels[index], service.picker.activeItem().?.label);
        try expectSectionLabels(&service.picker, sections[index]);
    }
}
