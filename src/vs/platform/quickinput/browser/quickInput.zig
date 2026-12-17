// Port of the portable `QuickPick` state from
// `src/vs/platform/quickinput/browser/quickInput.ts`.
//
// The browser class also owns the DOM list and input box. This model keeps the
// value, the items, the active/selected item and the activation/navigation
// rules; `quickInputList.zig` renders it and forwards keys. Filtering is
// intentionally absent: quick access providers hand over already filtered
// picks, exactly as `PickerQuickAccessProvider` does upstream by disabling
// `matchOnLabel`, `matchOnDescription`, `matchOnDetail` and `sortByLabel`.
//
// Items are copied into the model, but their label/description slices are
// borrowed. The provider owns those slices until its next refresh.

const std = @import("std");
const offsetClamped = @import("../../../base/common/numbers.zig").offsetClamped;
const Allocator = std.mem.Allocator;
const quick_input = @import("../common/quickInput.zig");
const QuickPickItem = quick_input.QuickPickItem;
const Item = quick_input.Item;
const ItemActivation = quick_input.ItemActivation;
const observableModule = @import("../../../base/common/observableInternal/observables/observableValue.zig");
const dispatch = @import("../../../base/common/windowDispatch.zig");
const IConfigurationService = @import("../../configuration/common/configuration.zig").IConfigurationService;

/// Mouse placement from QuickInputHoverDelegate. A window deadline replaces
/// the managed hover timeout. Keep only the row index until it fires, never
/// a borrowed provider description or a node from the virtualized list.
pub const QuickInputHoverDelegate = struct {
    configuration: ?*const IConfigurationService = null,
    deadline: dispatch.Task = .{},
    target: ?usize = null,
    x: usize = 0,
    y: usize = 0,
    visible: bool = false,

    pub fn bind(self: *QuickInputHoverDelegate, window: ?*dispatch.Queue, configuration: ?*const IConfigurationService) void {
        self.configuration = configuration;
        self.deadline = .{ .queue = window, .context = self, .run = show };
    }

    pub fn enter(self: *QuickInputHoverDelegate, index: usize, x: usize, y: usize) void {
        const queue = self.deadline.queue orelse return;
        if (self.target == index) return;
        self.hide();
        self.target = index;
        self.x = x;
        self.y = y;
        var delay: i64 = if (@import("builtin").os.tag == .macos) 1500 else 500;
        if (self.configuration) |config| {
            if (config.getValue("workbench.hover.delay")) |value| {
                if (value.* == .integer) delay = @max(0, value.integer);
            }
        }
        self.deadline.schedule(@import("../../../base/common/timeCompat.zig").milliTimestamp(queue.io) +| delay);
    }

    fn show(context: *anyopaque, _: i64, _: bool) bool {
        const self: *QuickInputHoverDelegate = @ptrCast(@alignCast(context));
        self.visible = true;
        return true;
    }

    pub fn hide(self: *QuickInputHoverDelegate) void {
        if (self.target == null) return;
        self.deadline.cancel();
        self.target = null;
        self.visible = false;
    }
};

pub const QuickPick = struct {
    io: std.Io,
    allocator: Allocator,
    value: std.ArrayList(u8),
    placeholder: []const u8 = "",
    title: []const u8 = "",
    buttons: []const quick_input.Button = &.{},
    on_button_context: ?*anyopaque = null,
    on_button: ?*const fn (*anyopaque, ?[]const u8, quick_input.Button) void = null,
    context_key: ?[]const u8 = null,
    prompt: []const u8 = "",
    validation_message: []const u8 = "",
    enabled: bool = true,
    password: bool = false,
    ignore_focus_out: bool = false,
    can_select_many: bool = false,
    checked_ids: std.ArrayList([]u8),
    value_selection: ?quick_input.ValueSelection = null,
    on_active_context: ?*anyopaque = null,
    on_active: ?*const fn (*anyopaque) void = null,
    on_selection_context: ?*anyopaque = null,
    on_selection: ?*const fn (*anyopaque) void = null,
    items: std.ArrayList(QuickPickItem),
    /// Visible rows exclude inline group separators. Values index the provider items.
    rows: std.ArrayList(usize),
    active_index: ?usize = null,
    selected_index: ?usize = null,
    scroll_top: usize = 0,
    /// Number of list rows the widget can show; page navigation uses it.
    page_size: usize = 10,
    /// Upstream `QuickPick.keepScrollPosition`: when set, replacing the items
    /// or changing the active item must not reveal it.
    keep_scroll_position: bool = false,
    busy: bool = false,
    busy_since_ms: i64 = 0,
    visible_observable: *observableModule.ObservableValue(bool, void),
    item_activation: ItemActivation = .first,

    on_change_context: ?*anyopaque = null,
    on_change: ?*const fn (context: *anyopaque) void = null,
    on_accept_context: ?*anyopaque = null,
    on_accept: ?*const fn (context: *anyopaque) void = null,
    on_hide_context: ?*anyopaque = null,
    on_hide: ?*const fn (context: *anyopaque) void = null,

    pub fn init(allocator: Allocator, io: std.Io) !QuickPick {
        const visible = try observableModule.observableValue(bool, void, allocator, "QuickPick.isVisible()", false, null);
        errdefer visible.destroy();
        return .{
            .allocator = allocator,
            .io = io,
            .value = .empty,
            .items = .empty,
            .rows = .empty,
            .checked_ids = .empty,
            .visible_observable = visible,
        };
    }

    pub fn deinit(self: *QuickPick) void {
        self.visible_observable.destroy();
        self.clearChecked();
        self.checked_ids.deinit(self.allocator);
        self.rows.deinit(self.allocator);
        self.items.deinit(self.allocator);
        if (self.password) std.crypto.secureZero(u8, self.value.allocatedSlice());
        self.value.deinit(self.allocator);
    }

    pub fn reset(self: *QuickPick) void {
        if (self.password) std.crypto.secureZero(u8, self.value.allocatedSlice());
        self.value.clearRetainingCapacity();
        self.rows.clearRetainingCapacity();
        self.items.clearRetainingCapacity();
        self.active_index = null;
        self.selected_index = null;
        self.scroll_top = 0;
        self.busy = false;
        self.item_activation = .first;
        self.placeholder = "";
        self.title = "";
        self.buttons = &.{};
        self.context_key = null;
        self.prompt = "";
        self.validation_message = "";
        self.enabled = true;
        self.password = false;
        self.ignore_focus_out = false;
        self.can_select_many = false;
        self.keep_scroll_position = false;
        self.value_selection = null;
        self.clearChecked();
    }

    pub fn setValue(self: *QuickPick, value: []const u8) !void {
        if (std.mem.eql(u8, self.value.items, value)) return;
        self.value.clearRetainingCapacity();
        try self.value.appendSlice(self.allocator, value);
        self.value_selection = null;
        if (self.on_change) |callback| callback(self.on_change_context.?);
    }

    fn clearChecked(self: *QuickPick) void {
        for (self.checked_ids.items) |id| self.allocator.free(id);
        self.checked_ids.clearRetainingCapacity();
    }

    pub fn isChecked(self: *const QuickPick, id: []const u8) bool {
        for (self.checked_ids.items) |checked| if (std.mem.eql(u8, id, checked)) return true;
        return false;
    }

    pub fn setCheckedIds(self: *QuickPick, ids: []const []const u8) !void {
        var next: std.ArrayList([]u8) = .empty;
        errdefer {
            for (next.items) |id| self.allocator.free(id);
            next.deinit(self.allocator);
        }
        for (ids) |id| {
            if (id.len == 0) continue;
            if (for (next.items) |existing| {
                if (std.mem.eql(u8, id, existing)) break true;
            } else false) continue;
            const owned = try self.allocator.dupe(u8, id);
            errdefer self.allocator.free(owned);
            try next.append(self.allocator, owned);
        }
        self.clearChecked();
        self.checked_ids.deinit(self.allocator);
        self.checked_ids = next;
        self.notifySelection();
    }

    pub fn toggleActiveChecked(self: *QuickPick) !void {
        if (!self.can_select_many or !self.enabled) return;
        const item = self.activeItem() orelse return;
        for (self.checked_ids.items, 0..) |id, index| {
            if (std.mem.eql(u8, id, item.id)) {
                self.allocator.free(self.checked_ids.orderedRemove(index));
                self.notifySelection();
                return;
            }
        }
        const owned = try self.allocator.dupe(u8, item.id);
        errdefer self.allocator.free(owned);
        try self.checked_ids.append(self.allocator, owned);
        self.notifySelection();
    }

    pub fn notifyActive(self: *QuickPick) void {
        if (self.on_active) |callback| callback(self.on_active_context.?);
    }

    pub fn notifySelection(self: *QuickPick) void {
        if (self.on_selection) |callback| callback(self.on_selection_context.?);
    }

    pub fn triggerButton(self: *QuickPick, id: ?[]const u8, button: quick_input.Button) void {
        if (!self.enabled) return;
        var triggered = button;
        if (button.checked) |checked| triggered.checked = !checked;
        if (self.on_button) |callback| callback(self.on_button_context.?, id, triggered);
    }

    pub fn setPlaceholder(self: *QuickPick, placeholder: []const u8) void {
        self.placeholder = placeholder;
    }

    pub fn setBusy(self: *QuickPick, busy: bool) void {
        if (busy and !self.busy) self.busy_since_ms = @import("../../../base/common/timeCompat.zig").milliTimestamp(self.io);
        self.busy = busy;
    }

    /// Replaces the items and applies the one-shot activation mode. Providers
    /// may restore the previous active item afterwards (see
    /// `pickerQuickAccess.zig`).
    pub fn setItems(self: *QuickPick, items: []const QuickPickItem) !void {
        self.rows.clearRetainingCapacity();
        self.items.clearRetainingCapacity();
        try self.rows.ensureTotalCapacity(self.allocator, items.len);
        try self.items.appendSlice(self.allocator, items);
        for (items, 0..) |item, index| {
            if (item == .item) self.rows.appendAssumeCapacity(index);
        }
        if (!self.keep_scroll_position) self.scroll_top = 0;

        const mode = self.item_activation;
        self.item_activation = .first;
        self.active_index = switch (mode) {
            .none => null,
            .first => self.firstItemIndex(),
            .second => self.secondItemIndex(),
            .last => self.lastItemIndex(),
        };
        self.selected_index = null;
        self.notifyActive();
    }

    pub fn removeItem(self: *QuickPick, index: usize) void {
        const row = std.mem.indexOfScalar(usize, self.rows.items, index) orelse return;
        const active = self.activeRow() orelse row;
        _ = self.items.orderedRemove(index);
        if (index > 0 and self.items.items[index - 1] == .separator and
            (index == self.items.items.len or self.items.items[index] == .separator))
            _ = self.items.orderedRemove(index - 1);
        self.rows.clearRetainingCapacity();
        for (self.items.items, 0..) |item, i| {
            if (item == .item) self.rows.appendAssumeCapacity(i);
        }
        self.selected_index = null;
        if (self.rows.items.len == 0) {
            self.active_index = null;
            self.scroll_top = 0;
            return;
        }
        const next_row = if (active > row) active - 1 else @min(active, self.rows.items.len - 1);
        self.setActiveIndex(self.rows.items[next_row]);
    }

    pub fn clearItems(self: *QuickPick) void {
        self.rows.clearRetainingCapacity();
        self.items.clearRetainingCapacity();
        self.active_index = null;
        self.selected_index = null;
        self.scroll_top = 0;
        self.busy = false;
    }

    pub fn activeItem(self: *const QuickPick) ?*const Item {
        const index = self.active_index orelse return null;
        if (index >= self.items.items.len) return null;
        const slot = &self.items.items[index];
        return switch (slot.*) {
            .item => &slot.item,
            .separator => null,
        };
    }

    pub fn selectedItem(self: *const QuickPick) ?*const Item {
        const index = self.selected_index orelse return null;
        if (index >= self.items.items.len) return null;
        const slot = &self.items.items[index];
        return switch (slot.*) {
            .item => &slot.item,
            .separator => null,
        };
    }

    pub fn setActiveIndex(self: *QuickPick, index: ?usize) void {
        const previous = self.active_index;
        self.active_index = index;
        if (index) |value| {
            if (value >= self.items.items.len) {
                self.active_index = null;
            } else switch (self.items.items[value]) {
                .item => {},
                // Upstream action-bearing separators are standalone
                // `QuickPickSeparatorElement` rows in the list tree. They are
                // not active items, but section navigation needs their focus
                // position to treat the header as a section boundary.
                .separator => |separator| if (separator.buttons.len == 0) {
                    self.active_index = null;
                },
            }
            if (!self.keep_scroll_position) self.revealActive();
        }
        if (previous != self.active_index) self.notifyActive();
    }

    pub fn focusNext(self: *QuickPick) void {
        self.move(1);
    }

    pub fn focusPrevious(self: *QuickPick) void {
        self.move(-1);
    }

    pub fn focusFirst(self: *QuickPick) void {
        self.setActiveIndex(self.firstItemIndex());
        self.scroll_top = 0;
    }

    pub fn focusLast(self: *QuickPick) void {
        self.setActiveIndex(self.lastItemIndex());
    }

    pub fn focusNextPage(self: *QuickPick) void {
        self.movePage(@intCast(@max(self.page_size, 1)));
    }

    pub fn focusPreviousPage(self: *QuickPick) void {
        self.movePage(-@as(isize, @intCast(@max(self.page_size, 1))));
    }

    /// Port of `QuickPickFocus.NextSeparator`: move to the first item of the
    /// next visible section, wrapping at the end.
    pub fn focusNextSeparator(self: *QuickPick) void {
        self.focusSection(true);
    }

    /// Port of `QuickPickFocus.PreviousSeparator`: from a section interior
    /// move to that section's first item, otherwise move to the previous
    /// section's first item and wrap at the start.
    pub fn focusPreviousSeparator(self: *QuickPick) void {
        self.focusSection(false);
    }

    /// Portable equivalent of clicking an action-bearing separator header.
    /// Browser clicks target `.quick-input-list-separator-as-item` and reach
    /// `QuickInputList`'s tree selection handler, which focuses the first
    /// visible item after that separator. The DOM selector and mouse dispatch
    /// remain browser-only.
    pub fn clickSeparator(self: *QuickPick, index: usize) void {
        if (index >= self.items.items.len) return;
        switch (self.items.items[index]) {
            .item => return,
            .separator => |separator| if (separator.buttons.len == 0) return,
        }
        for (self.items.items[index + 1 ..], 0..) |entry, offset| {
            if (entry == .item) {
                self.setActiveIndex(index + 1 + offset);
                return;
            }
        }
    }

    pub fn accept(self: *QuickPick) void {
        if (!self.enabled) return;
        self.selected_index = self.active_index;
        // Upstream clears `_selectedItems` on accept in multi-select mode
        // when the list has no checked items, then emits the empty selection.
        if (!self.can_select_many) self.notifySelection() else if (self.checked_ids.items.len == 0) self.notifySelection();
        if (self.on_accept) |callback| callback(self.on_accept_context.?);
    }

    pub fn show(self: *QuickPick) void {
        self.visible_observable.set(true, null, null);
    }

    pub fn isVisible(self: *const QuickPick) bool {
        return self.visible_observable.get();
    }

    pub fn visibleObservable(self: *QuickPick) @import("../../../base/common/observableInternal/base.zig").Observable(bool) {
        return self.visible_observable.observable();
    }

    pub fn hide(self: *QuickPick) void {
        if (!self.isVisible()) return;
        self.visible_observable.set(false, null, null);
        self.busy = false;
        if (self.on_hide) |callback| callback(self.on_hide_context.?);
    }

    fn move(self: *QuickPick, delta: isize) void {
        if (self.rows.items.len == 0) return;
        const row = self.activeRow() orelse {
            if (delta > 0) self.focusFirst() else self.focusLast();
            return;
        };
        const next = if (self.can_select_many)
            offsetClamped(row, delta, self.rows.items.len - 1)
        else
            @as(usize, @intCast(@mod(@as(isize, @intCast(row)) + delta, @as(isize, @intCast(self.rows.items.len)))));
        self.setActiveIndex(self.rows.items[next]);
    }

    fn movePage(self: *QuickPick, delta: isize) void {
        const row = self.activeRow() orelse return self.focusFirst();
        const next = offsetClamped(row, delta, self.rows.items.len - 1);
        self.setActiveIndex(self.rows.items[next]);
    }

    fn focusSection(self: *QuickPick, next: bool) void {
        var section_count: usize = 0;
        var current_section: isize = -1;
        var at_section_start = false;
        var pending_separator = false;

        // `QuickInputList.focus()` builds a section for the first visible
        // item after an action separator or an item carrying an inline
        // separator. In this model separators are entries in the visible
        // filtered list, so a pending separator marks the next item as a
        // section start.
        for (self.items.items, 0..) |item, index| {
            switch (item) {
                .separator => |separator| {
                    pending_separator = true;
                    if (separator.buttons.len > 0 and self.active_index == index) {
                        current_section = @intCast(section_count);
                        at_section_start = true;
                    }
                },
                .item => {
                    const starts_section = pending_separator or section_count == 0;
                    if (starts_section) {
                        if (self.active_index == index) {
                            current_section = @intCast(section_count);
                            at_section_start = true;
                        }
                        section_count += 1;
                    } else if (self.active_index == index) {
                        current_section = @intCast(section_count - 1);
                        at_section_start = false;
                    }
                    pending_separator = false;
                },
            }
        }
        if (section_count == 0) return;

        const delta: isize = if (next) 1 else if (at_section_start) -1 else 0;
        const target_section: usize = @intCast(@mod(
            current_section + delta,
            @as(isize, @intCast(section_count)),
        ));

        var target_index: ?usize = null;
        var seen_sections: usize = 0;
        pending_separator = false;
        for (self.items.items, 0..) |item, index| {
            switch (item) {
                .separator => pending_separator = true,
                .item => {
                    const starts_section = pending_separator or seen_sections == 0;
                    if (starts_section) {
                        if (seen_sections == target_section) {
                            target_index = index;
                            break;
                        }
                        seen_sections += 1;
                    }
                    pending_separator = false;
                },
            }
        }
        const target = target_index orelse return;
        if (next and self.active_index == target) {
            // Upstream jumps to the last item so a one-section list's next
            // boundary does not get stuck on its first item.
            self.focusLast();
        } else {
            self.setActiveIndex(target);
        }
    }

    fn activeRow(self: *const QuickPick) ?usize {
        return std.mem.indexOfScalar(usize, self.rows.items, self.active_index orelse return null);
    }

    fn revealActive(self: *QuickPick) void {
        const row = self.activeRow() orelse return;
        if (row < self.scroll_top) self.scroll_top = row;
        if (row >= self.scroll_top + self.page_size) self.scroll_top = row + 1 - self.page_size;
    }

    fn firstItemIndex(self: *const QuickPick) ?usize {
        return if (self.rows.items.len == 0) null else self.rows.items[0];
    }

    fn secondItemIndex(self: *const QuickPick) ?usize {
        return if (self.rows.items.len >= 2) self.rows.items[1] else self.firstItemIndex();
    }

    fn lastItemIndex(self: *const QuickPick) ?usize {
        return self.rows.getLastOrNull();
    }
};

test "QuickPick: items, separator skipping and wrapping" {
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();

    try picker.setItems(&.{
        .{ .separator = .{ .label = "group" } },
        .{ .item = .{ .id = "a", .label = "Alpha" } },
        .{ .item = .{ .id = "b", .label = "Beta" } },
    });
    try std.testing.expectEqualStrings("a", picker.activeItem().?.id);

    picker.focusNext();
    try std.testing.expectEqualStrings("b", picker.activeItem().?.id);
    picker.focusNext();
    try std.testing.expectEqualStrings("a", picker.activeItem().?.id);
    picker.focusPrevious();
    try std.testing.expectEqualStrings("b", picker.activeItem().?.id);
    picker.focusFirst();
    try std.testing.expectEqualStrings("a", picker.activeItem().?.id);
    picker.focusLast();
    try std.testing.expectEqualStrings("b", picker.activeItem().?.id);
}

test "QuickPick: activation modes and accept" {
    const State = struct {
        accepts: usize = 0,
        hides: usize = 0,
        changes: usize = 0,
        fn onChange(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.changes += 1;
        }
        fn onAccept(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.accepts += 1;
        }
        fn onHide(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.hides += 1;
        }
    };

    var state = State{};
    var picker = try QuickPick.init(std.testing.allocator, std.testing.io);
    defer picker.deinit();
    picker.on_change_context = &state;
    picker.on_change = State.onChange;
    picker.on_accept_context = &state;
    picker.on_accept = State.onAccept;
    picker.on_hide_context = &state;
    picker.on_hide = State.onHide;

    picker.item_activation = .second;
    try picker.setItems(&.{
        .{ .item = .{ .id = "a", .label = "Alpha" } },
        .{ .item = .{ .id = "b", .label = "Beta" } },
    });
    try std.testing.expectEqualStrings("b", picker.activeItem().?.id);
    // The activation mode is one-shot.
    picker.item_activation = .first;
    try picker.setItems(&.{
        .{ .item = .{ .id = "a", .label = "Alpha" } },
        .{ .item = .{ .id = "b", .label = "Beta" } },
    });
    try std.testing.expectEqualStrings("a", picker.activeItem().?.id);

    try picker.setValue("a");
    try std.testing.expectEqual(@as(usize, 1), state.changes);
    picker.show();
    picker.accept();
    try std.testing.expectEqual(@as(usize, 1), state.accepts);
    try std.testing.expectEqualStrings("a", picker.selectedItem().?.id);
    picker.hide();
    try std.testing.expectEqual(@as(usize, 1), state.hides);
}
