// Port of `src/vs/workbench/browser/parts/statusbar/statusbarModel.ts`.
//
// The terminal model stores a `StatusbarItem` per entry. Entry handles give
// accessors stable identity across the priority sort (ids can be shared).
// Bind profile storage once the model has a stable address for its listener.
// The shared profile storage client delivers changes from other windows.
//
// Terminal adaptation: `findEntry` takes an id instead of a DOM container, and
// focus is model state set by the terminal part rather than DOM activeElement.
// Focus navigation skips hidden and empty-text entries, which is the effective
// browser behaviour when the label container is display:none.
// The part renders synchronously on visibility events, so update the edge
// padding flags before firing instead of changing DOM classes afterward.

const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const storage_mod = @import("../../../../platform/storage/common/storage.zig");

const statusbar = @import("../../../services/statusbar/browser/statusbar.zig");
const StatusbarAlignment = statusbar.StatusbarAlignment;
const StatusbarEntry = statusbar.StatusbarEntry;
const StatusbarEntryPriority = statusbar.StatusbarEntryPriority;
const PrimaryPriority = statusbar.PrimaryPriority;
const StatusbarItem = @import("statusbarItem.zig").StatusbarItem;
const StatusbarItemTheme = @import("statusbarItem.zig").Theme;

pub const EntryHandle = u64;

pub const Entry = struct {
    handle: EntryHandle,
    id: []const u8,
    alignment: StatusbarAlignment,
    priority: StatusbarEntryPriority,
    item: StatusbarItem,
    /// Updated by `markFirstLastVisibleEntry`.
    first_visible: bool = false,
    last_visible: bool = false,

    pub fn name(self: *const Entry) []const u8 {
        return self.item.name();
    }

    pub fn hasCommand(self: *const Entry) bool {
        return self.item.hasCommand();
    }

    pub fn extensionId(self: *const Entry) ?[]const u8 {
        return self.item.entry.extension_id;
    }
};

pub const VisibilityChange = struct {
    id: []const u8,
    visible: bool,
};

pub const StatusbarModel = struct {
    const hidden_entries_key = "workbench.statusbar.hidden";
    const HiddenEntries = std.StringArrayHashMapUnmanaged(void);

    allocator: Allocator,
    entries_list: std.ArrayList(Entry),
    hidden: HiddenEntries = .empty,
    storage: ?storage_mod.IStorageService = null,
    storage_listener: ?SignalSubscription = null,
    on_did_change_entry_visibility: Emitter(VisibilityChange),
    next_handle: EntryHandle = 1,
    focused_handle: ?EntryHandle = null,
    last_focused_handle: ?EntryHandle = null,
    theme: StatusbarItemTheme = StatusbarItemTheme.dark(),

    pub fn init(allocator: Allocator) StatusbarModel {
        return .{
            .allocator = allocator,
            .entries_list = .empty,
            .on_did_change_entry_visibility = Emitter(VisibilityChange).init(allocator),
        };
    }

    pub fn deinit(self: *StatusbarModel) void {
        if (self.storage_listener) |listener| listener.dispose();
        self.freeHidden(&self.hidden);
        self.on_did_change_entry_visibility.deinit();
        self.entries_list.deinit(self.allocator);
    }

    pub fn bindStorage(self: *StatusbarModel, storage: storage_mod.IStorageService) !void {
        std.debug.assert(self.storage == null and self.entries_list.items.len == 0);
        self.storage = storage;
        const restored = try self.restoreState();
        self.freeHidden(&self.hidden);
        self.hidden = restored;
        if (storage.on_did_change_value) |changes| {
            self.storage_listener = try changes.listenDisposable(self, onDidStorageValueChange);
        }
    }

    fn addHidden(self: *StatusbarModel, hidden: *HiddenEntries, id: []const u8) !bool {
        if (hidden.contains(id)) return false;
        const owned = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(owned);
        try hidden.put(self.allocator, owned, {});
        return true;
    }

    fn freeHidden(self: *StatusbarModel, hidden: *HiddenEntries) void {
        for (hidden.keys()) |id| self.allocator.free(id);
        hidden.deinit(self.allocator);
    }

    fn restoreState(self: *StatusbarModel) !HiddenEntries {
        const raw = self.storage.?.get(hidden_entries_key, .profile, null) orelse return .empty;
        const ids = std.json.parseFromSlice([]const []const u8, self.allocator, raw, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .empty,
        };
        defer ids.deinit();
        var hidden: HiddenEntries = .empty;
        errdefer self.freeHidden(&hidden);
        for (ids.value) |id| _ = try self.addHidden(&hidden, id);
        return hidden;
    }

    fn onDidStorageValueChange(event: storage_mod.IStorageValueChangeEvent, self: *StatusbarModel) !void {
        if (event.scope != .profile or !std.mem.eql(u8, event.key, hidden_entries_key)) return;
        var previous = self.hidden;
        self.hidden = try self.restoreState();
        defer self.freeHidden(&previous);

        var changed: std.StringHashMapUnmanaged(void) = .empty;
        defer changed.deinit(self.allocator);
        for (previous.keys()) |id| {
            if (!self.hidden.contains(id)) try changed.put(self.allocator, id, {});
        }
        for (self.hidden.keys()) |id| {
            if (!previous.contains(id)) try changed.put(self.allocator, id, {});
        }
        if (changed.count() == 0) return;
        for (self.entries()) |entry| {
            if (changed.remove(entry.id)) self.updateVisibility(entry.id, true);
        }
    }

    fn saveState(self: *StatusbarModel) !void {
        const storage = self.storage orelse return;
        if (self.hidden.count() == 0) {
            storage.remove(hidden_entries_key, .profile);
            return;
        }
        const raw = try std.json.Stringify.valueAlloc(self.allocator, self.hidden.keys(), .{});
        defer self.allocator.free(raw);
        try storage.store(hidden_entries_key, .{ .string = raw }, .profile, .user);
    }

    /// Entries in display order.
    pub fn entries(self: *const StatusbarModel) []const Entry {
        return self.entries_list.items;
    }

    /// Adds an entry and returns its stable handle. The browser model accepts a
    /// fully built entry with DOM containers; the terminal model builds the
    /// `StatusbarItem` here.
    /// Applies the resolved item-kind theme to every existing and future entry.
    pub fn setTheme(self: *StatusbarModel, theme: StatusbarItemTheme) void {
        self.theme = theme;
        for (self.entries_list.items) |*entry| entry.item.setTheme(theme);
    }

    pub fn add(
        self: *StatusbarModel,
        entry: StatusbarEntry,
        id: []const u8,
        alignment: StatusbarAlignment,
        priority: StatusbarEntryPriority,
    ) !EntryHandle {
        const handle = self.next_handle;
        self.next_handle += 1;
        var item = StatusbarItem.init(entry);
        item.setTheme(self.theme);
        try self.entries_list.append(self.allocator, .{
            .handle = handle,
            .id = id,
            .alignment = alignment,
            .priority = priority,
            .item = item,
        });
        errdefer _ = self.entries_list.pop();

        self.updateVisibility(id, false);
        try self.sort();
        self.markFirstLastVisibleEntry();
        return handle;
    }

    pub fn update(self: *StatusbarModel, handle: EntryHandle, entry: StatusbarEntry) bool {
        const index = self.indexForHandle(handle) orelse return false;
        const was_empty = self.entries_list.items[index].item.text().len == 0;
        self.entries_list.items[index].item.update(entry);
        const is_empty = entry.text.len == 0;
        if (is_empty and self.focused_handle == handle) {
            self.focused_handle = null;
        }
        if (was_empty != is_empty) self.markFirstLastVisibleEntry();
        return true;
    }

    pub fn remove(self: *StatusbarModel, handle: EntryHandle) bool {
        const index = self.indexForHandle(handle) orelse return false;
        const removed_id = self.entries_list.items[index].id;
        _ = self.entries_list.orderedRemove(index);

        if (self.focused_handle == handle) self.focused_handle = null;
        if (self.last_focused_handle == handle) self.last_focused_handle = null;

        // Re-sort when another entry referenced this one.
        var referenced = false;
        for (self.entries_list.items) |other| {
            if (other.priority.primary == .location and
                std.mem.eql(u8, other.priority.primary.location.location.id, removed_id))
            {
                referenced = true;
                break;
            }
        }
        if (referenced) self.sort() catch {};
        self.markFirstLastVisibleEntry();
        return true;
    }

    pub fn isHidden(self: *const StatusbarModel, id: []const u8) bool {
        return self.hidden.contains(id);
    }

    pub fn hide(self: *StatusbarModel, id: []const u8) void {
        const added = self.addHidden(&self.hidden, id) catch return;
        if (!added) return;
        self.updateVisibility(id, true);
        self.saveState() catch {};
    }

    pub fn show(self: *StatusbarModel, id: []const u8) void {
        const removed = self.hidden.fetchOrderedRemove(id) orelse return;
        defer self.allocator.free(removed.key);
        self.updateVisibility(id, true);
        self.saveState() catch {};
    }

    pub fn findEntry(self: *const StatusbarModel, id: []const u8) ?*const Entry {
        for (self.entries_list.items) |*entry| {
            if (std.mem.eql(u8, entry.id, id)) return entry;
        }
        return null;
    }

    pub fn findByHandle(self: *StatusbarModel, handle: EntryHandle) ?*Entry {
        const index = self.indexForHandle(handle) orelse return null;
        return &self.entries_list.items[index];
    }

    pub fn findHandle(self: *const StatusbarModel, id: []const u8) ?EntryHandle {
        for (self.entries_list.items) |entry| {
            if (std.mem.eql(u8, entry.id, id)) return entry.handle;
        }
        return null;
    }

    /// Entries with the given alignment, in display order. The returned slice
    /// is allocated and owned by the caller.
    pub fn getEntries(self: *const StatusbarModel, allocator: Allocator, alignment: StatusbarAlignment) ![]Entry {
        var result: std.ArrayList(Entry) = .empty;
        errdefer result.deinit(allocator);
        for (self.entries_list.items) |entry| {
            if (entry.alignment == alignment) try result.append(allocator, entry);
        }
        return result.toOwnedSlice(allocator);
    }

    //#region Focus

    pub fn setFocused(self: *StatusbarModel, handle: ?EntryHandle) void {
        if (handle) |value| {
            const entry = self.findByHandle(value) orelse return;
            if (!self.isAvailable(entry)) return;
            self.focused_handle = value;
            self.last_focused_handle = value;
        } else {
            self.focused_handle = null;
        }
    }

    pub fn clearFocus(self: *StatusbarModel) void {
        self.focused_handle = null;
    }

    pub fn focusedEntry(self: *StatusbarModel) ?*Entry {
        const handle = self.focused_handle orelse return null;
        const entry = self.findByHandle(handle) orelse return null;
        if (!self.isAvailable(entry)) return null;
        return entry;
    }

    pub fn lastFocusedEntry(self: *StatusbarModel) ?*Entry {
        const handle = self.last_focused_handle orelse return null;
        const entry = self.findByHandle(handle) orelse return null;
        if (!self.isAvailable(entry)) return null;
        return entry;
    }

    pub fn isEntryFocused(self: *const StatusbarModel) bool {
        return self.focused_handle != null;
    }

    /// Upstream `focusNextEntry`: from the focused entry, or the first visible
    /// entry when nothing is focused.
    pub fn focusNextEntry(self: *StatusbarModel) ?*Entry {
        return self.focusRelative(1, 0);
    }

    /// Upstream `focusPreviousEntry`: from the focused entry, or the last
    /// visible entry when nothing is focused.
    pub fn focusPreviousEntry(self: *StatusbarModel) ?*Entry {
        return self.focusRelative(-1, self.entries_list.items.len -| 1);
    }

    pub fn focusFirstEntry(self: *StatusbarModel) ?*Entry {
        self.focused_handle = null;
        return self.focusRelative(1, 0);
    }

    pub fn focusLastEntry(self: *StatusbarModel) ?*Entry {
        self.focused_handle = null;
        return self.focusRelative(-1, self.entries_list.items.len -| 1);
    }

    fn focusRelative(self: *StatusbarModel, delta: isize, restart: usize) ?*Entry {
        if (self.entries_list.items.len == 0) return null;

        if (self.focusedEntry()) |focused| {
            if (self.indexForHandle(focused.handle)) |index| {
                const start: isize = @as(isize, @intCast(index)) + delta;
                if (self.visibleFrom(start, delta)) |entry| {
                    self.focused_handle = entry.handle;
                    self.last_focused_handle = entry.handle;
                    return entry;
                }
                // Upstream keeps the current focus when there is no next item.
                return null;
            }
        }

        if (self.visibleFrom(@intCast(restart), delta)) |entry| {
            self.focused_handle = entry.handle;
            self.last_focused_handle = entry.handle;
            return entry;
        }
        return null;
    }

    fn visibleFrom(self: *StatusbarModel, start: isize, delta: isize) ?*Entry {
        var index = start;
        while (index >= 0 and index < @as(isize, @intCast(self.entries_list.items.len))) : (index += delta) {
            const entry = &self.entries_list.items[@intCast(index)];
            if (self.isAvailable(entry)) return entry;
        }
        return null;
    }

    fn isAvailable(self: *const StatusbarModel, entry: *const Entry) bool {
        return !self.isHidden(entry.id) and entry.item.text().len > 0;
    }

    //#endregion

    fn indexForHandle(self: *const StatusbarModel, handle: EntryHandle) ?usize {
        for (self.entries_list.items, 0..) |entry, index| {
            if (entry.handle == handle) return index;
        }
        return null;
    }

    fn updateVisibility(self: *StatusbarModel, id: []const u8, trigger: bool) void {
        self.markFirstLastVisibleEntry();
        if (!trigger) return;
        const visible = !self.isHidden(id);
        for (self.entries()) |entry| {
            if (!std.mem.eql(u8, entry.id, id)) continue;
            if (!visible and self.focused_handle == entry.handle) self.focused_handle = null;
            self.on_did_change_entry_visibility.fire(.{ .id = entry.id, .visible = visible }) catch {};
        }
    }

    fn entryIndex(self: *const StatusbarModel, id: []const u8) ?usize {
        for (self.entries_list.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.id, id)) return index;
        }
        return null;
    }

    fn alignmentOf(entry: Entry) StatusbarAlignment {
        return entry.alignment;
    }

    fn primaryNumber(entry: Entry) f64 {
        return switch (entry.priority.primary) {
            .number => |value| value,
            .location => |location| location.location.priority,
        };
    }

    fn sort(self: *StatusbarModel) !void {
        const count = self.entries_list.items.len;
        if (count < 2) return;

        // Stable insertion order for equal priorities.
        var order: std.ArrayList(usize) = .empty;
        defer order.deinit(self.allocator);
        try order.ensureTotalCapacity(self.allocator, count);
        for (0..count) |index| order.appendAssumeCapacity(index);

        var numbered: std.ArrayList(usize) = .empty;
        defer numbered.deinit(self.allocator);
        var relative = std.StringHashMap(std.ArrayList(usize)).init(self.allocator);
        defer {
            var iterator = relative.valueIterator();
            while (iterator.next()) |list| list.deinit(self.allocator);
            relative.deinit();
        }

        for (self.entries_list.items, 0..) |entry, index| {
            const primary = entry.priority.primary;
            if (primary == .number or self.entryIndex(primary.location.location.id) == null) {
                try numbered.append(self.allocator, index);
                continue;
            }
            const root = self.resolveReferenceRoot(primary.location.location.id);
            const key = if (root) |id| id else primary.location.location.id;
            const result = try relative.getOrPut(key);
            if (!result.found_existing) result.value_ptr.* = .empty;
            try result.value_ptr.append(self.allocator, index);
        }

        const sort_context = SortContext{
            .entries = self.entries_list.items,
            .order = order.items,
        };
        support_sort.unstable(usize, numbered.items, sort_context, numberedLessThan);

        var sorted: std.ArrayList(Entry) = .empty;
        errdefer sorted.deinit(self.allocator);

        var handled = std.StringHashMap(void).init(self.allocator);
        defer handled.deinit();

        for (numbered.items) |index| {
            const entry = self.entries_list.items[index];
            if (relative.get(entry.id)) |relative_indices| {
                try self.appendRelative(&sorted, relative_indices.items, .left);
                try sorted.append(self.allocator, entry);
                try self.appendRelative(&sorted, relative_indices.items, .right);
                handled.put(entry.id, {}) catch {};
            } else {
                try sorted.append(self.allocator, entry);
            }
        }

        // Entries referencing a missing entry are appended, sorted by secondary
        // priority, matching upstream's fallback.
        var iterator = relative.iterator();
        while (iterator.next()) |pair| {
            if (handled.contains(pair.key_ptr.*)) continue;
            var remaining: std.ArrayList(usize) = .empty;
            defer remaining.deinit(self.allocator);
            for (pair.value_ptr.items) |index| {
                if (!handled.contains(self.entries_list.items[index].id)) {
                    try remaining.append(self.allocator, index);
                }
            }
            support_sort.stable(usize, remaining.items, self.entries_list.items, relativeLessThan);
            for (remaining.items) |index| try sorted.append(self.allocator, self.entries_list.items[index]);
        }

        self.entries_list.deinit(self.allocator);
        self.entries_list = sorted;
    }

    fn resolveReferenceRoot(self: *const StatusbarModel, id: []const u8) ?[]const u8 {
        var current = id;
        var steps: usize = 0;
        while (steps < self.entries_list.items.len) : (steps += 1) {
            const index = self.entryIndex(current) orelse return null;
            const primary = self.entries_list.items[index].priority.primary;
            if (primary == .number) return current;
            const next = primary.location.location.id;
            if (self.entryIndex(next) == null) return current;
            if (std.mem.eql(u8, next, current)) return current;
            current = next;
        }
        return current;
    }

    fn appendRelative(
        self: *const StatusbarModel,
        sorted: *std.ArrayList(Entry),
        indices: []const usize,
        alignment: StatusbarAlignment,
    ) !void {
        var selected: std.ArrayList(usize) = .empty;
        defer selected.deinit(self.allocator);
        for (indices) |index| {
            const entry = self.entries_list.items[index];
            if (entry.priority.primary != .location) continue;
            if (entry.priority.primary.location.alignment != alignment) continue;
            try selected.append(self.allocator, index);
        }
        support_sort.stable(usize, selected.items, self.entries_list.items, relativeLessThan);
        for (selected.items) |index| try sorted.append(self.allocator, self.entries_list.items[index]);
    }

    fn relativeLessThan(all_entries: []const Entry, a: usize, b: usize) bool {
        return all_entries[a].priority.secondary > all_entries[b].priority.secondary;
    }

    const SortContext = struct {
        entries: []const Entry,
        order: []const usize,
    };

    fn numberedLessThan(context: SortContext, a: usize, b: usize) bool {
        const entry_a = context.entries[a];
        const entry_b = context.entries[b];

        if (entry_a.alignment != entry_b.alignment) {
            return alignmentOf(entry_a) == .left;
        }

        const primary_a = primaryNumber(entry_a);
        const primary_b = primaryNumber(entry_b);
        if (primary_a != primary_b) return primary_a > primary_b;
        if (entry_a.priority.secondary != entry_b.priority.secondary) {
            return entry_a.priority.secondary > entry_b.priority.secondary;
        }
        return context.order[a] < context.order[b];
    }

    fn markFirstLastVisibleEntry(self: *StatusbarModel) void {
        for (self.entries_list.items) |*entry| {
            entry.first_visible = false;
            entry.last_visible = false;
        }
        self.markFirstLastVisible(StatusbarAlignment.left);
        self.markFirstLastVisible(StatusbarAlignment.right);
    }

    fn markFirstLastVisible(self: *StatusbarModel, alignment: StatusbarAlignment) void {
        var first: ?usize = null;
        var last: ?usize = null;
        for (self.entries_list.items, 0..) |entry, index| {
            if (entry.alignment != alignment or self.isHidden(entry.id) or entry.item.text().len == 0) continue;
            if (first == null) first = index;
            last = index;
        }
        if (first) |index| self.entries_list.items[index].first_visible = true;
        if (last) |index| self.entries_list.items[index].last_visible = true;
    }
};

test "StatusbarModel: handles, focus and visibility" {
    var model = StatusbarModel.init(std.testing.allocator);
    defer model.deinit();

    const a = try model.add(.{ .name = "a", .text = "A" }, "a", .left, .{
        .primary = .{ .number = 3 },
        .secondary = 1,
    });
    const b = try model.add(.{ .name = "b", .text = "B" }, "b", .left, .{
        .primary = .{ .number = 2 },
        .secondary = 1,
    });
    const c = try model.add(.{ .name = "c", .text = "C" }, "c", .right, .{
        .primary = .{ .number = 1 },
        .secondary = 1,
    });
    try std.testing.expectEqual(@as(usize, 3), model.entries().len);
    try std.testing.expectEqualStrings("a", model.entries()[0].id);

    const first = model.focusNextEntry().?;
    try std.testing.expectEqual(a, first.handle);
    const second = model.focusNextEntry().?;
    try std.testing.expectEqual(b, second.handle);
    const third = model.focusNextEntry().?;
    try std.testing.expectEqual(c, third.handle);

    model.setFocused(c);
    const previous = model.focusPreviousEntry().?;
    try std.testing.expectEqual(b, previous.handle);

    model.hide("b");
    const next = model.focusNextEntry().?;
    try std.testing.expectEqual(a, next.handle);

    try std.testing.expect(model.remove(a));
    try std.testing.expectEqual(@as(usize, 2), model.entries().len);
}

test "StatusbarModel: empty text is not focusable" {
    var model = StatusbarModel.init(std.testing.allocator);
    defer model.deinit();
    _ = try model.add(.{ .name = "empty", .text = "" }, "empty", .left, .{
        .primary = .{ .number = 2 },
        .secondary = 0,
    });
    const visible = try model.add(.{ .name = "visible", .text = "v" }, "visible", .left, .{
        .primary = .{ .number = 1 },
        .secondary = 0,
    });
    const focused = model.focusNextEntry().?;
    try std.testing.expectEqual(visible, focused.handle);
}

test "hidden statusbar ids outlive the action and entry that supplied them" {
    var model = StatusbarModel.init(std.testing.allocator);
    defer model.deinit();
    var transient = "example".*;
    model.hide(&transient);
    transient[0] = 'X';
    try std.testing.expect(model.isHidden("example"));
    model.show("example");
    try std.testing.expect(!model.isHidden("example"));
}
