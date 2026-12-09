// Port of the portable `CompositeBarModel` in
// `src/vs/workbench/browser/parts/compositeBar.ts`.
//
// The browser class also builds actions, hover feedback, overflow menus and
// drag-and-drop. The terminal model keeps the ordered item list, visibility,
// pinning and the active item; the activity bar and panel title paint it.
//
// `activityAction`/`pinnedAction`/`toggleBadgeAction` are replaced by the
// part's own pinned/active flags; badges are passed to the view separately.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const CompositeBarItem = struct {
    id: []const u8,
    name: []const u8,
    order: ?usize = null,
    pinned: bool = true,
    visible: bool = true,
};

pub const CompositeBarModel = struct {
    allocator: Allocator,
    items: std.ArrayList(CompositeBarItem),
    active_id: ?[]const u8 = null,

    pub fn init(allocator: Allocator) CompositeBarModel {
        return .{
            .allocator = allocator,
            .items = .empty,
        };
    }

    pub fn deinit(self: *CompositeBarModel) void {
        self.items.deinit(self.allocator);
    }

    /// Adds or updates an item. Existing items keep their position and become
    /// visible again; new items are inserted by `requested_index` (visible
    /// items only) or by `order`. Returns whether the model changed.
    pub fn add(self: *CompositeBarModel, id: []const u8, name: []const u8, order: ?usize, requested_index: ?usize) !bool {
        if (self.findItem(id)) |item| {
            var changed = false;
            item.name = name;
            if (order) |value| {
                changed = item.order == null or item.order.? != value;
                item.order = value;
            }
            if (!item.visible) {
                item.visible = true;
                changed = true;
            }
            return changed;
        }

        const item = CompositeBarItem{
            .id = id,
            .name = name,
            .order = order,
            .pinned = true,
            .visible = true,
        };
        if (requested_index) |wanted| {
            var index: usize = 0;
            var remaining = wanted;
            while (remaining > 0 and index < self.items.items.len) {
                if (self.items.items[index].visible) remaining -= 1;
                index += 1;
            }
            try self.items.insert(self.allocator, index, item);
        } else if (order == null) {
            try self.items.append(self.allocator, item);
        } else {
            var index: usize = 0;
            while (index < self.items.items.len) : (index += 1) {
                const existing_order = self.items.items[index].order orelse break;
                if (existing_order >= order.?) break;
            }
            try self.items.insert(self.allocator, index, item);
        }
        return true;
    }

    pub fn remove(self: *CompositeBarModel, id: []const u8) bool {
        for (self.items.items, 0..) |item, index| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            _ = self.items.orderedRemove(index);
            if (self.active_id != null and std.mem.eql(u8, self.active_id.?, id)) self.active_id = null;
            return true;
        }
        return false;
    }

    pub fn hide(self: *CompositeBarModel, id: []const u8) bool {
        for (self.items.items) |*item| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            if (!item.visible) return false;
            item.visible = false;
            return true;
        }
        return false;
    }

    /// Upstream models re-showing a composite through `add`; the bar view also
    /// needs the direct toggle for `hideIfEmpty` containers.
    pub fn show(self: *CompositeBarModel, id: []const u8) bool {
        for (self.items.items) |*item| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            if (item.visible) return false;
            item.visible = true;
            return true;
        }
        return false;
    }

    /// Moves `composite_id` in front of `to_composite_id` and pins it. The
    /// order matches upstream: remove the source first, then insert at the
    /// target's original index, so a forward move lands after the target.
    pub fn move(self: *CompositeBarModel, composite_id: []const u8, to_composite_id: []const u8) bool {
        const from_index = self.findIndex(composite_id);
        const to_index = self.findIndex(to_composite_id);
        if (from_index == null or to_index == null) return false;

        const source = self.items.orderedRemove(from_index.?);
        const insert_index = @min(to_index.?, self.items.items.len);
        self.items.insert(self.allocator, insert_index, source) catch {
            // Keep the source in the model when the insert cannot be served.
            self.items.append(self.allocator, source) catch {};
            return false;
        };
        self.items.items[insert_index].pinned = true;
        return true;
    }

    /// Port of `CompositeBar.move(compositeId, toCompositeId, before)`: the
    /// before/after adjustment happens before the model's remove-then-insert
    /// move, so a forward move lands after the target and a backward move
    /// before it, exactly like upstream.
    pub fn moveBefore(self: *CompositeBarModel, composite_id: []const u8, to_composite_id: []const u8, before: bool) bool {
        const from_index = self.findIndex(composite_id) orelse return false;
        var to_index = self.findIndex(to_composite_id) orelse return false;
        if (!before and from_index > to_index) to_index += 1;
        if (before and from_index < to_index) to_index -= 1;
        if (to_index >= self.items.items.len or to_index == from_index) return false;
        // Upstream resolves the adjusted target item id and lets the model
        // move by ids; the target's index shifts when the source is removed.
        const target_id = self.items.items[to_index].id;
        return self.move(composite_id, target_id);
    }

    /// Rebuilds the item order from stored ids, keeping unlisted items in
    /// their current order after the listed ones. Returns whether the order
    /// changed. This is the restore half of `workbench.panel.pinnedPanels`.
    pub fn reorderByIds(self: *CompositeBarModel, ids: []const []const u8) !bool {
        var reordered: std.ArrayList(CompositeBarItem) = .empty;
        errdefer reordered.deinit(self.allocator);
        for (ids) |id| {
            for (self.items.items) |item| {
                if (!std.mem.eql(u8, item.id, id)) continue;
                if (containsItem(reordered.items, id)) break;
                try reordered.append(self.allocator, item);
                break;
            }
        }
        for (self.items.items) |item| {
            if (containsItem(reordered.items, item.id)) continue;
            try reordered.append(self.allocator, item);
        }
        if (reordered.items.len != self.items.items.len) {
            reordered.deinit(self.allocator);
            return false;
        }
        var changed = false;
        for (reordered.items, self.items.items) |new, old| {
            if (std.mem.eql(u8, new.id, old.id)) continue;
            changed = true;
            break;
        }
        if (!changed) {
            reordered.deinit(self.allocator);
            return false;
        }
        self.items.deinit(self.allocator);
        self.items = reordered;
        return true;
    }

    fn containsItem(items: []const CompositeBarItem, id: []const u8) bool {
        for (items) |item| if (std.mem.eql(u8, item.id, id)) return true;
        return false;
    }

    pub fn setPinned(self: *CompositeBarModel, id: []const u8, pinned: bool) bool {
        for (self.items.items) |*item| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            if (item.pinned == pinned) return false;
            item.pinned = pinned;
            return true;
        }
        return false;
    }

    pub fn activate(self: *CompositeBarModel, id: []const u8) bool {
        if (self.active_id != null and std.mem.eql(u8, self.active_id.?, id)) return false;
        for (self.items.items) |*item| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            self.active_id = item.id;
            return true;
        }
        return false;
    }

    pub fn deactivate(self: *CompositeBarModel) bool {
        if (self.active_id == null) return false;
        self.active_id = null;
        return true;
    }

    pub fn findItem(self: *CompositeBarModel, id: []const u8) ?*CompositeBarItem {
        for (self.items.items) |*item| {
            if (std.mem.eql(u8, item.id, id)) return item;
        }
        return null;
    }

    pub fn findItemConst(self: *const CompositeBarModel, id: []const u8) ?*const CompositeBarItem {
        for (self.items.items) |*item| {
            if (std.mem.eql(u8, item.id, id)) return item;
        }
        return null;
    }

    pub fn activeItem(self: *CompositeBarModel) ?*CompositeBarItem {
        const id = self.active_id orelse return null;
        return self.findItem(id);
    }

    pub fn findIndex(self: *const CompositeBarModel, id: []const u8) ?usize {
        for (self.items.items, 0..) |item, index| {
            if (std.mem.eql(u8, item.id, id)) return index;
        }
        return null;
    }

    /// Visible items in bar order. The returned slice is owned by the caller.
    pub fn visibleItems(self: *const CompositeBarModel, allocator: Allocator) ![]CompositeBarItem {
        var result: std.ArrayList(CompositeBarItem) = .empty;
        errdefer result.deinit(allocator);
        for (self.items.items) |item| {
            if (item.visible) try result.append(allocator, item);
        }
        return result.toOwnedSlice(allocator);
    }

    /// Visible and pinned items in bar order. The returned slice is owned by
    /// the caller.
    pub fn pinnedItems(self: *const CompositeBarModel, allocator: Allocator) ![]CompositeBarItem {
        var result: std.ArrayList(CompositeBarItem) = .empty;
        errdefer result.deinit(allocator);
        for (self.items.items) |item| {
            if (item.visible and item.pinned) try result.append(allocator, item);
        }
        return result.toOwnedSlice(allocator);
    }
};

test "compositeBar: order, hide, show and move" {
    const allocator = std.testing.allocator;
    var model = CompositeBarModel.init(allocator);
    defer model.deinit();

    try std.testing.expect(try model.add("problems", "Problems", 0, null));
    try std.testing.expect(try model.add("terminal", "Terminal", 3, null));
    try std.testing.expect(try model.add("output", "Output", 2, null));

    try std.testing.expectEqual(@as(usize, 3), model.items.items.len);
    try std.testing.expectEqualStrings("problems", model.items.items[0].id);
    try std.testing.expectEqualStrings("output", model.items.items[1].id);
    try std.testing.expectEqualStrings("terminal", model.items.items[2].id);

    try std.testing.expect(model.hide("output"));
    try std.testing.expect(!model.hide("output"));
    try std.testing.expect(model.show("output"));
    try std.testing.expect(!model.show("output"));

    try std.testing.expect(model.move("terminal", "problems"));
    try std.testing.expectEqualStrings("terminal", model.items.items[0].id);
    try std.testing.expect(model.setPinned("terminal", false));
    try std.testing.expect(!model.setPinned("terminal", false));

    try std.testing.expect(model.activate("terminal"));
    try std.testing.expectEqualStrings("terminal", model.activeItem().?.id);
    try std.testing.expect(!model.activate("terminal"));
    try std.testing.expect(model.deactivate());
    try std.testing.expect(model.activeItem() == null);

    const pinned = try model.pinnedItems(allocator);
    defer allocator.free(pinned);
    try std.testing.expectEqual(@as(usize, 2), pinned.len);
}

test "compositeBar: moveBefore matches CompositeBar.move index adjustment" {
    const allocator = std.testing.allocator;
    var model = CompositeBarModel.init(allocator);
    defer model.deinit();

    _ = try model.add("a", "A", 0, null);
    _ = try model.add("b", "B", 1, null);
    _ = try model.add("c", "C", 2, null);
    _ = try model.add("d", "D", 3, null);

    // Drag A to the right half of B: the forward move lands after B.
    try std.testing.expect(model.moveBefore("a", "b", false));
    try std.testing.expectEqualStrings("b", model.items.items[0].id);
    try std.testing.expectEqualStrings("a", model.items.items[1].id);
    try std.testing.expectEqualStrings("c", model.items.items[2].id);
    try std.testing.expectEqualStrings("d", model.items.items[3].id);

    // Drag D to the left half of B: insert before B.
    try std.testing.expect(model.moveBefore("d", "b", true));
    try std.testing.expectEqualStrings("d", model.items.items[0].id);
    try std.testing.expectEqualStrings("b", model.items.items[1].id);
    try std.testing.expectEqualStrings("a", model.items.items[2].id);
    try std.testing.expectEqualStrings("c", model.items.items[3].id);

    // Drag B to the right half of C: the forward move lands after C.
    try std.testing.expect(model.moveBefore("b", "c", false));
    try std.testing.expectEqualStrings("d", model.items.items[0].id);
    try std.testing.expectEqualStrings("a", model.items.items[1].id);
    try std.testing.expectEqualStrings("c", model.items.items[2].id);
    try std.testing.expectEqualStrings("b", model.items.items[3].id);

    // Drag C before A: insert before A.
    try std.testing.expect(model.moveBefore("c", "a", true));
    try std.testing.expectEqualStrings("d", model.items.items[0].id);
    try std.testing.expectEqualStrings("c", model.items.items[1].id);
    try std.testing.expectEqualStrings("a", model.items.items[2].id);
    try std.testing.expectEqualStrings("b", model.items.items[3].id);

    // A no-op move leaves the order unchanged; moving pins the source.
    try std.testing.expect(!model.moveBefore("a", "b", true));
    try std.testing.expect(!model.moveBefore("a", "a", true));
    try std.testing.expect(model.findItemConst("a").?.pinned);
}

test "compositeBar: reorderByIds restores stored order and keeps unknown items" {
    const allocator = std.testing.allocator;
    var model = CompositeBarModel.init(allocator);
    defer model.deinit();

    _ = try model.add("problems", "Problems", 0, null);
    _ = try model.add("output", "Output", 1, null);
    _ = try model.add("debug", "Debug Console", 2, null);
    _ = try model.add("terminal", "Terminal", 3, null);

    try std.testing.expect(try model.reorderByIds(&.{ "terminal", "debug", "missing", "problems" }));
    try std.testing.expectEqualStrings("terminal", model.items.items[0].id);
    try std.testing.expectEqualStrings("debug", model.items.items[1].id);
    try std.testing.expectEqualStrings("problems", model.items.items[2].id);
    // The unlisted container keeps its relative order at the tail.
    try std.testing.expectEqualStrings("output", model.items.items[3].id);
    try std.testing.expect(!try model.reorderByIds(&.{ "terminal", "debug", "problems", "output" }));
}

test "compositeBar: add updates an existing item in place" {
    const allocator = std.testing.allocator;
    var model = CompositeBarModel.init(allocator);
    defer model.deinit();

    _ = try model.add("terminal", "Terminal", 3, null);
    _ = try model.add("problems", "Problems", 0, null);
    try std.testing.expect(model.hide("terminal"));
    try std.testing.expect(try model.add("terminal", "Terminal (renamed)", 4, null));
    try std.testing.expectEqualStrings("problems", model.items.items[0].id);
    try std.testing.expectEqualStrings("terminal", model.items.items[1].id);
    try std.testing.expect(model.items.items[1].visible);
    try std.testing.expectEqualStrings("Terminal (renamed)", model.items.items[1].name);
    try std.testing.expect(!try model.add("terminal", "Terminal (renamed)", 4, null));
}
