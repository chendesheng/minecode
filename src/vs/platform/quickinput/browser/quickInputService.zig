// Port of the one-shot `pick()` flow from
// `src/vs/platform/quickinput/browser/quickInputService.ts`.
//
// The browser service owns the quick-input UI and the many input box/tree
// variants. The terminal port keeps the portable part used by workbench
// selectors: a filtered quick pick, a presenter callback for the TUI widget,
// and the "hide then accept" ordering. Free input is the terminal equivalent of
// `input()` used by Go to Line/Column; buttons, validation and tree picks are
// not ported.

const std = @import("std");
const support_sort = @import("../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const contextkey = @import("../../contextkey/common/contextkey.zig");
const filters = @import("../../../base/common/filters.zig");
const comparers = @import("../../../base/common/comparers.zig");
const quick_input = @import("../common/quickInput.zig");
const QuickPickItem = quick_input.QuickPickItem;
const picker_quick_access = @import("./pickerQuickAccess.zig");
const QuickPick = @import("./quickInput.zig").QuickPick;

pub const PickHandler = *const fn (context: *anyopaque, picker: *QuickPick) anyerror!void;

pub const PickOptions = struct {
    placeholder: []const u8 = "",
    active_id: ?[]const u8 = null,
    /// Keep the picker open with an empty list and accept the typed value.
    /// This is the quick-input prompt used by Go to Line/Column.
    allow_free_input: bool = false,
    no_results_label: ?[]const u8 = null,
    /// Called after the picker hides (accept or dismiss), so callers can free
    /// labels/descriptions they handed to `showPick`.
    cleanup: ?*const fn (context: *anyopaque) void = null,
    cleanup_context: ?*anyopaque = null,
    session: ?quick_input.SessionOptions = null,
    callbacks: ?quick_input.SessionCallbacks = null,
};

pub const Presenter = struct {
    context: *anyopaque,
    show: *const fn (context: *anyopaque, picker: *QuickPick) anyerror!void,
    hide: *const fn (context: *anyopaque) void,
};

pub const QuickInputService = struct {
    allocator: Allocator,
    presenter: Presenter,
    context_key_service: ?contextkey.IContextKeyService = null,
    contexts: std.StringHashMapUnmanaged(contextkey.IContextKey) = .empty,
    picker: QuickPick,
    master: std.ArrayList(QuickPickItem),
    filtered: std.ArrayList(QuickPickItem),
    match_arena: std.heap.ArenaAllocator,
    handler: ?PickHandler = null,
    handler_context: ?*anyopaque = null,
    allow_free_input: bool = false,
    match_on_description: bool = false,
    match_on_detail: bool = false,
    sort_by_label: bool = false,
    session_callbacks: ?quick_input.SessionCallbacks = null,
    updating_session: bool = false,
    no_results: ?QuickPickItem = null,
    cleanup: ?*const fn (context: *anyopaque) void = null,
    cleanup_context: ?*anyopaque = null,
    error_context: ?*anyopaque = null,
    on_error: ?*const fn (context: *anyopaque, message: []const u8) void = null,

    pub fn init(allocator: Allocator, io: std.Io, presenter: Presenter) !*QuickInputService {
        const self = try allocator.create(QuickInputService);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .presenter = presenter,
            .picker = try QuickPick.init(allocator, io),
            .master = .empty,
            .filtered = .empty,
            .match_arena = .init(allocator),
        };
        self.picker.on_change_context = self;
        self.picker.on_change = onPickerChanged;
        self.picker.on_accept_context = self;
        self.picker.on_accept = onPickerAccepted;
        self.picker.on_hide_context = self;
        self.picker.on_hide = onPickerHidden;
        self.picker.on_active_context = self;
        self.picker.on_active = onPickerActive;
        self.picker.on_selection_context = self;
        self.picker.on_selection = onPickerSelection;
        self.picker.on_button_context = self;
        self.picker.on_button = onPickerButton;
        return self;
    }

    pub fn deinit(self: *QuickInputService) void {
        self.hide();
        self.resetContextKeys();
        var entries = self.contexts.iterator();
        while (entries.next()) |entry| {
            entry.value_ptr.dispose();
            self.allocator.free(entry.key_ptr.*);
        }
        self.contexts.deinit(self.allocator);
        self.filtered.deinit(self.allocator);
        self.match_arena.deinit();
        self.master.deinit(self.allocator);
        self.picker.deinit();
        self.allocator.destroy(self);
    }

    pub fn setContextKey(self: *QuickInputService, id: ?[]const u8) !void {
        const service = self.context_key_service orelse return;
        const name = id orelse return self.resetContextKeys();
        const key = self.contexts.get(name) orelse blk: {
            const owned = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(owned);
            const key = try service.createKey(owned, .{ .boolean = false });
            try self.contexts.put(self.allocator, owned, key);
            break :blk key;
        };
        const value = key.get();
        if (value == .boolean and value.boolean) return;
        self.resetContextKeys();
        key.set(.{ .boolean = true });
    }

    pub fn resetContextKeys(self: *QuickInputService) void {
        var contexts = self.contexts.valueIterator();
        while (contexts.next()) |key| {
            const value = key.get();
            if (value == .boolean and value.boolean) key.reset();
        }
    }

    pub fn isVisible(self: *const QuickInputService) bool {
        return self.picker.isVisible();
    }

    pub fn pickerRef(self: *QuickInputService) *QuickPick {
        return &self.picker;
    }

    const PickBridge = struct {
        allocator: Allocator,
        handler: quick_input.PickResultHandler,
        context: *anyopaque,
        accepted: bool = false,

        fn invoke(context: *anyopaque, picker: *QuickPick) anyerror!void {
            const state: *PickBridge = @ptrCast(@alignCast(context));
            state.accepted = true;
            try state.handler(state.context, picker.selectedItem());
        }

        fn cleanup(context: *anyopaque) void {
            const state: *PickBridge = @ptrCast(@alignCast(context));
            defer state.allocator.destroy(state);
            if (!state.accepted) state.handler(state.context, null) catch {};
        }
    };

    /// Service-facing pick() result, independent of the terminal picker widget.
    pub fn pick(self: *QuickInputService, items: []const QuickPickItem, options: quick_input.IPickOptions, handler: quick_input.PickResultHandler, context: *anyopaque) !void {
        const state = try self.allocator.create(PickBridge);
        errdefer self.allocator.destroy(state);
        state.* = .{ .allocator = self.allocator, .handler = handler, .context = context };
        try self.showPick(items, .{
            .placeholder = options.placeholder,
            .active_id = options.active_id,
            .cleanup = PickBridge.cleanup,
            .cleanup_context = state,
        }, PickBridge.invoke, state);
    }

    const InputBridge = struct {
        allocator: Allocator,
        handler: quick_input.InputResultHandler,
        context: *anyopaque,
        accepted: bool = false,

        fn invoke(context: *anyopaque, picker: *QuickPick) !void {
            const state: *InputBridge = @ptrCast(@alignCast(context));
            state.accepted = true;
            try state.handler(state.context, picker.value.items);
        }

        fn cleanup(context: *anyopaque) void {
            const state: *InputBridge = @ptrCast(@alignCast(context));
            defer state.allocator.destroy(state);
            if (!state.accepted) state.handler(state.context, null) catch {};
        }
    };

    pub fn input(self: *QuickInputService, placeholder: []const u8, handler: quick_input.InputResultHandler, context: *anyopaque) !void {
        const state = try self.allocator.create(InputBridge);
        errdefer self.allocator.destroy(state);
        state.* = .{ .allocator = self.allocator, .handler = handler, .context = context };
        try self.showPick(&.{}, .{ .placeholder = placeholder, .allow_free_input = true, .cleanup = InputBridge.cleanup, .cleanup_context = state }, InputBridge.invoke, state);
    }

    pub fn showSession(self: *QuickInputService, options: quick_input.SessionOptions, callbacks: quick_input.SessionCallbacks) !void {
        try self.showPick(options.items, .{
            .placeholder = options.placeholder,
            .active_id = options.active_id,
            .allow_free_input = options.free_input,
            .session = options,
            .callbacks = callbacks,
        }, sessionAccept, self);
    }

    pub fn updateSession(self: *QuickInputService, owner: *anyopaque, update: quick_input.SessionUpdate) !bool {
        const callbacks = self.session_callbacks orelse return false;
        if (!self.picker.isVisible() or callbacks.context != owner) return false;
        self.updating_session = true;
        defer self.updating_session = false;
        var refresh_items = false;
        if (update.placeholder) |text| self.picker.placeholder = text;
        if (update.title) |text| self.picker.title = text;
        if (update.buttons) |buttons| self.picker.buttons = buttons;
        if (update.prompt) |text| self.picker.prompt = text;
        if (update.validation_message) |text| self.picker.validation_message = text;
        if (update.enabled) |enabled| self.picker.enabled = enabled;
        if (update.password) |password| self.picker.password = password;
        if (update.busy) |busy| self.picker.setBusy(busy);
        if (update.ignore_focus_out) |ignore| self.picker.ignore_focus_out = ignore;
        if (update.can_select_many) |many| self.picker.can_select_many = many;
        if (update.match_on_description) |match| {
            self.match_on_description = match;
            refresh_items = true;
        }
        if (update.match_on_detail) |match| {
            self.match_on_detail = match;
            refresh_items = true;
        }
        if (update.sort_by_label) |sort| {
            self.sort_by_label = sort;
            refresh_items = true;
        }
        if (update.value) |value| {
            self.picker.value.clearRetainingCapacity();
            try self.picker.value.appendSlice(self.picker.allocator, value);
            self.picker.value_selection = null;
            refresh_items = true;
        }
        if (update.value_selection) |selection| self.picker.value_selection = selection;
        if (update.items) |items| {
            try self.master.ensureTotalCapacity(self.allocator, items.len);
            self.master.clearRetainingCapacity();
            self.master.appendSliceAssumeCapacity(items);
            refresh_items = true;
        }
        if (refresh_items) try self.refresh();
        if (update.active_id) |id| {
            if (id.len == 0) self.picker.setActiveIndex(null) else self.selectItem(id);
        }
        if (update.selected_ids) |ids| try self.picker.setCheckedIds(ids);
        self.updating_session = false;
        self.picker.notifyActive();
        return true;
    }

    pub fn hideSession(self: *QuickInputService, owner: *anyopaque) void {
        if (self.session_callbacks) |callbacks| if (callbacks.context == owner) self.hide();
    }

    fn sessionAccept(context: *anyopaque, picker: *QuickPick) !void {
        const self: *QuickInputService = @ptrCast(@alignCast(context));
        const callbacks = self.session_callbacks orelse return;
        if (picker.can_select_many) {
            callbacks.on_accept(callbacks.context, picker.value.items, picker.checked_ids.items);
        } else if (picker.selectedItem()) |item| {
            callbacks.on_accept(callbacks.context, picker.value.items, &.{item.id});
        } else if (self.allow_free_input) {
            callbacks.on_accept(callbacks.context, picker.value.items, &.{});
        }
    }

    /// Shows a one-shot picker. Items are copied into the service; labels and
    /// descriptions must stay alive until the picker is accepted or hidden.
    pub fn showPick(
        self: *QuickInputService,
        items: []const QuickPickItem,
        options: PickOptions,
        handler: PickHandler,
        context: *anyopaque,
    ) !void {
        if (self.picker.isVisible()) self.hide();
        self.picker.reset();
        self.session_callbacks = options.callbacks;
        self.updating_session = true;
        defer self.updating_session = false;
        errdefer self.session_callbacks = null;
        self.match_on_description = false;
        self.match_on_detail = false;
        self.sort_by_label = false;
        if (options.session) |session| {
            self.picker.title = session.title;
            self.picker.buttons = session.buttons;
            self.picker.prompt = session.prompt;
            self.picker.validation_message = session.validation_message;
            self.picker.enabled = session.enabled;
            self.picker.password = session.password;
            self.picker.ignore_focus_out = session.ignore_focus_out;
            self.picker.can_select_many = session.can_select_many;
            try self.picker.setCheckedIds(session.selected_ids);
            try self.picker.value.appendSlice(self.picker.allocator, session.value);
            self.picker.value_selection = session.value_selection;
            self.match_on_description = session.match_on_description;
            self.match_on_detail = session.match_on_detail;
            self.sort_by_label = session.sort_by_label;
            self.picker.setBusy(session.busy);
        }
        self.master.clearRetainingCapacity();
        try self.master.appendSlice(self.allocator, items);
        self.filtered.clearRetainingCapacity();
        self.handler = handler;
        self.handler_context = context;
        self.allow_free_input = options.allow_free_input;
        self.cleanup = options.cleanup;
        self.cleanup_context = options.cleanup_context;
        errdefer {
            self.cleanup = null;
            self.cleanup_context = null;
        }
        self.no_results = if (options.no_results_label) |label|
            .{ .item = .{ .label = label } }
        else
            null;
        self.picker.setPlaceholder(options.placeholder);

        try self.refresh();
        if (options.active_id) |id| {
            if (id.len == 0) self.picker.setActiveIndex(null) else self.selectItem(id);
        }
        self.picker.show();
        self.presenter.show(self.presenter.context, &self.picker) catch |err| {
            self.cleanup = null;
            self.cleanup_context = null;
            self.session_callbacks = null;
            self.picker.hide();
            return err;
        };
        self.updating_session = false;
        self.picker.notifyActive();
    }

    /// Complete an asynchronous pick source, retaining the filter typed while pending.
    pub fn setPickItems(self: *QuickInputService, items: []const QuickPickItem, active_id: ?[]const u8) !void {
        try self.master.ensureTotalCapacity(self.allocator, items.len);
        self.master.clearRetainingCapacity();
        self.master.appendSliceAssumeCapacity(items);
        try self.refresh();
        if (active_id) |id| self.selectItem(id);
    }

    pub fn hide(self: *QuickInputService) void {
        if (!self.picker.isVisible()) return;
        self.picker.hide();
    }

    fn refresh(self: *QuickInputService) !void {
        if (self.picker.can_select_many and self.picker.value.items.len == 0)
            self.picker.item_activation = .none;
        try picker_quick_access.refresh(
            .{ .context = self, .get_picks = pickGetPicks },
            .{ .prefix = "", .no_results_pick = self.no_results },
            &self.picker,
        );
    }

    fn selectItem(self: *QuickInputService, id: []const u8) void {
        for (self.picker.items.items, 0..) |item, index| {
            if (!std.mem.eql(u8, item.id(), id)) continue;
            self.picker.setActiveIndex(index);
            return;
        }
    }

    fn onPickerChanged(context: *anyopaque) void {
        const self: *QuickInputService = @ptrCast(@alignCast(context));
        if (self.updating_session) return;
        if (!self.allow_free_input) {
            self.updating_session = true;
            self.refresh() catch |err| self.report(err);
            self.updating_session = false;
            self.picker.notifyActive();
        }
        if (self.session_callbacks) |callbacks| if (callbacks.on_value) |callback| callback(callbacks.context, self.picker.value.items);
    }

    fn onPickerActive(context: *anyopaque) void {
        const self: *QuickInputService = @ptrCast(@alignCast(context));
        if (self.updating_session) return;
        if (self.session_callbacks) |callbacks| if (callbacks.on_active) |callback| callback(callbacks.context, if (self.picker.activeItem()) |item| item.id else null);
    }

    fn onPickerSelection(context: *anyopaque) void {
        const self: *QuickInputService = @ptrCast(@alignCast(context));
        if (self.updating_session) return;
        if (self.session_callbacks) |callbacks| if (callbacks.on_selection) |callback| {
            if (self.picker.can_select_many) callback(callbacks.context, self.picker.checked_ids.items) else if (self.picker.selectedItem()) |item| callback(callbacks.context, &.{item.id}) else callback(callbacks.context, &.{});
        };
    }

    fn onPickerButton(context: *anyopaque, id: ?[]const u8, button: quick_input.Button) void {
        const self: *QuickInputService = @ptrCast(@alignCast(context));
        if (self.session_callbacks) |callbacks| if (callbacks.on_button) |callback| callback(callbacks.context, id, button);
    }

    fn onPickerAccepted(context: *anyopaque) void {
        const self: *QuickInputService = @ptrCast(@alignCast(context));
        const handler = self.handler orelse return;
        const handler_context = self.handler_context orelse return;
        if (self.session_callbacks != null) {
            handler(handler_context, &self.picker) catch |err| self.report(err);
            return;
        }
        // Hiding the picker must leave the accepted item's data available
        // until the command finishes using it.
        const cleanup = self.cleanup;
        const cleanup_context = self.cleanup_context;
        self.cleanup = null;
        self.cleanup_context = null;
        defer if (cleanup) |callback| {
            if (cleanup_context) |value| callback(value);
        };
        if (self.picker.isVisible()) self.hide();
        handler(handler_context, &self.picker) catch |err| self.report(err);
    }

    fn onPickerHidden(context: *anyopaque) void {
        const self: *QuickInputService = @ptrCast(@alignCast(context));
        self.presenter.hide(self.presenter.context);
        if (self.session_callbacks) |callbacks| {
            self.session_callbacks = null;
            self.master.clearRetainingCapacity();
            self.filtered.clearRetainingCapacity();
            self.picker.reset();
            callbacks.on_hide(callbacks.context);
        }
        const cleanup = self.cleanup;
        const cleanup_context = self.cleanup_context;
        self.cleanup = null;
        self.cleanup_context = null;
        if (cleanup) |callback| {
            if (cleanup_context) |value| callback(value);
        }
    }

    fn pickGetPicks(
        context: *anyopaque,
        filter: []const u8,
        _: Allocator,
    ) anyerror!?[]QuickPickItem {
        const self: *QuickInputService = @ptrCast(@alignCast(context));
        self.filtered.clearRetainingCapacity();
        if (self.allow_free_input) return self.master.items;
        if (filter.len == 0) {
            try self.filtered.appendSlice(self.allocator, self.master.items);
            return self.filtered.items;
        }
        _ = self.match_arena.reset(.retain_capacity);
        const matches = self.match_arena.allocator();

        if (self.sort_by_label) {
            for (self.master.items) |item| switch (item) {
                .separator => {},
                .item => |value| {
                    var result = value;
                    const label = try filters.matchesFuzzy(matches, filter, value.label);
                    const description = if (self.match_on_description) try filters.matchesFuzzy(matches, filter, value.description) else null;
                    if (label == null and description == null and !value.always_show and
                        !(self.match_on_detail and try filters.matchesFuzzy(matches, filter, value.detail) != null)) continue;
                    result.highlights = .{ .label = label orelse &.{}, .description = description orelse &.{} };
                    try self.filtered.append(self.allocator, .{ .item = result });
                },
            };
            // Like QuickInputList.compareEntries, show label matches before
            // metadata matches. An empty query retains the original groups.
            support_sort.stable(QuickPickItem, self.filtered.items, filter, struct {
                fn less(query: []const u8, left: QuickPickItem, right: QuickPickItem) bool {
                    if (left.item.highlights.label.len == 0) return false;
                    if (right.item.highlights.label.len == 0) return true;
                    return comparers.compareAnything(left.item.label, right.item.label, query) < 0;
                }
            }.less);
            return self.filtered.items;
        }

        // `QuickInputList.filter()` reattaches an inline separator only to the
        // first visible item after it. An action-bearing separator stays a
        // visible section header of its own. This must use the original
        // predecessor, not the previous match: an unlabelled boundary must not
        // inherit the preceding named section's label.
        var pending_separator: ?QuickPickItem = null;
        for (self.master.items) |item| {
            switch (item) {
                .separator => |separator| {
                    if (separator.buttons.len > 0) {
                        try self.filtered.append(self.allocator, item);
                    } else {
                        pending_separator = item;
                    }
                },
                .item => |value| {
                    const matches_item = value.always_show or
                        filters.matchesBaseContiguousSubString(filter, value.label) != null or
                        (self.match_on_description and filters.matchesBaseContiguousSubString(filter, value.description) != null) or
                        (self.match_on_detail and filters.matchesBaseContiguousSubString(filter, value.detail) != null);
                    if (!matches_item) continue;
                    if (pending_separator) |separator| {
                        try self.filtered.append(self.allocator, separator);
                        pending_separator = null;
                    }
                    try self.filtered.append(self.allocator, item);
                },
            }
        }
        return self.filtered.items;
    }

    fn report(self: *QuickInputService, err: anyerror) void {
        if (self.on_error) |on_error| {
            on_error(self.error_context orelse undefined, @errorName(err));
        }
    }
};

test "QuickInputService: one-shot picker filters, scrolls and accepts" {
    const State = struct {
        hidden: usize = 0,
        accepted: usize = 0,
        accepted_id: [16]u8 = std.mem.zeroes([16]u8),
        accepted_len: usize = 0,
        cleaned_after_accept: bool = false,
        fn show(_: *anyopaque, _: *QuickPick) anyerror!void {}
        fn hide(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.hidden += 1;
        }
        fn accept(context: *anyopaque, picker: *QuickPick) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.accepted += 1;
            if (picker.selectedItem()) |item| {
                const length = @min(item.id.len, self.accepted_id.len);
                @memcpy(self.accepted_id[0..length], item.id[0..length]);
                self.accepted_len = length;
            }
        }
        fn clean(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.cleaned_after_accept = self.accepted == 1;
        }
    };

    var state = State{};
    const service = try QuickInputService.init(std.testing.allocator, std.testing.io, .{
        .context = &state,
        .show = State.show,
        .hide = State.hide,
    });
    defer service.deinit();

    const items = [_]QuickPickItem{
        .{ .item = .{ .id = "spaces", .label = "Indent Using Spaces" } },
        .{ .item = .{ .id = "tabs", .label = "Indent Using Tabs" } },
    };
    try service.showPick(&items, .{
        .placeholder = "Select Action",
        .cleanup = State.clean,
        .cleanup_context = &state,
    }, State.accept, &state);
    try std.testing.expect(service.isVisible());
    try std.testing.expectEqualStrings("Indent Using Spaces", service.picker.activeItem().?.label);

    try service.picker.setValue("tabs");
    try std.testing.expectEqual(@as(usize, 1), service.picker.items.items.len);
    try std.testing.expectEqualStrings("tabs", service.picker.activeItem().?.id);

    service.picker.accept();
    try std.testing.expect(!service.isVisible());
    try std.testing.expectEqual(@as(usize, 1), state.accepted);
    try std.testing.expectEqualStrings("tabs", state.accepted_id[0..state.accepted_len]);
    try std.testing.expectEqual(@as(usize, 1), state.hidden);
    try std.testing.expect(state.cleaned_after_accept);
}

test "QuickInputService: input accepts the typed value and dismisses with null" {
    const State = struct {
        accepted: bool = false,
        dismissed: bool = false,
        fn show(_: *anyopaque, _: *QuickPick) !void {}
        fn hide(_: *anyopaque) void {}
        fn result(context: *anyopaque, value: ?[]const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (value) |text| {
                try std.testing.expectEqualStrings("package.vsix", text);
                self.accepted = true;
            } else self.dismissed = true;
        }
    };
    var state: State = .{};
    const service = try QuickInputService.init(std.testing.allocator, std.testing.io, .{ .context = &state, .show = State.show, .hide = State.hide });
    defer service.deinit();
    try service.input("Path", State.result, &state);
    try service.picker.setValue("package.vsix");
    service.picker.accept();
    try std.testing.expect(state.accepted);
    try service.input("Path", State.result, &state);
    service.hide();
    try std.testing.expect(state.dismissed);
}
