// Port of the layout state and view callback contract in
// src/vs/base/browser/ui/splitview/splitview.ts. Terminal cells replace CSS
// pixels. DOM containers, sash widgets and scrolling stay at the host
// boundary. This file keeps the existing two-view sash helpers, the portable
// multi-view sizing state (`SplitViewState`), and the callback-facing
// `SplitView` wrapper (`IView` onDidChange, layout and setVisible callbacks
// with layout-context propagation).
// The initial `split` size and proportional rounding use whole terminal cells,
// so upstream's fractional pixel calculations are rounded or floored where a
// cell size is stored.

const std = @import("std");
const sash = @import("../sash/sash.zig");
const event = @import("../../../common/event.zig");

const Allocator = std.mem.Allocator;
const IntList = std.ArrayList(usize);

pub const SashState = sash.SashState;
pub const ChangeEmitter = event.Emitter(?usize);

/// Port of the two-view case of `SplitView.updateSashEnablement`.
pub fn sashState(views: [2]ViewSize) SashState {
    const before = views[0];
    const after = views[1];
    const collapses_before = before.size > before.minimum;
    const expands_before = before.maximum > before.size;
    const collapses_after = after.size > after.minimum;
    const expands_after = after.maximum > after.size;
    const at_min = !(collapses_before and expands_after);
    const at_max = !(expands_before and collapses_after);
    if (at_min and at_max) return .disabled;
    if (at_min) return .at_minimum;
    if (at_max) return .at_maximum;
    return .enabled;
}

pub const ViewSize = struct {
    size: usize,
    minimum: usize,
    maximum: usize,
    snap: bool = false,
};

/// SplitView.onSashStart captures the initial view sizes. Every change is
/// relative to that snapshot, including after the pointer leaves the sash.
pub const SashDragState = struct {
    start: usize,
    sizes: [2]usize,
    snap_before_limit: ?i64 = null,
    snap_after_limit: ?i64 = null,
    alt: bool = false,

    pub fn onSashStart(start: usize, views: [2]ViewSize) SashDragState {
        const before = views[0];
        var state = SashDragState{ .start = start, .sizes = .{ before.size, views[1].size } };
        if (before.snap) {
            const half: i64 = @intCast(before.minimum / 2);
            const visible = before.size != 0;
            const min_delta = @max(offset(if (visible) before.minimum else 0, before.size), offset(views[1].size, views[1].maximum));
            state.snap_before_limit = min_delta + if (visible) -half else half;
        }
        const after = views[1];
        if (after.snap) {
            const half: i64 = @intCast(after.minimum / 2);
            const visible = after.size != 0;
            const max_delta = @min(offset(after.size, if (visible) after.minimum else 0), offset(before.maximum, before.size));
            state.snap_after_limit = max_delta + if (visible) half else -half;
        }
        return state;
    }

    pub fn onSashChange(self: SashDragState, current: usize, views: [2]ViewSize) [2]usize {
        var bounds = views;
        var delta = offset(current, self.start);
        if (self.snap_before_limit) |limit| {
            // A hidden ViewItem exposes zero for both effective bounds.
            const visible = if (self.alt) self.sizes[0] != 0 else delta >= limit;
            if (!visible) {
                bounds[0].minimum = 0;
                bounds[0].maximum = 0;
            }
        }
        if (self.snap_after_limit) |limit| {
            const visible = if (self.alt) self.sizes[1] != 0 else delta < limit;
            if (!visible) {
                bounds[1].minimum = 0;
                bounds[1].maximum = 0;
            }
        }
        if (self.alt and (views[0].snap or views[1].snap)) {
            // For the last sash VS Code halves the preceding view's bounds.
            delta = std.math.clamp(delta, @divTrunc(offset(bounds[0].minimum, self.sizes[0]), 2), @divTrunc(offset(bounds[0].maximum, self.sizes[0]), 2));
        }
        return resize(delta, self.sizes, bounds);
    }
};

/// SplitView.resize for the sash at index zero. Clamp against both view
/// bounds, grow the item before the sash and shrink the item after it.
pub fn resize(delta: i64, sizes: [2]usize, views: [2]ViewSize) [2]usize {
    const min_delta = @max(offset(views[0].minimum, sizes[0]), offset(sizes[1], views[1].maximum));
    const max_delta = @min(offset(views[0].maximum, sizes[0]), offset(sizes[1], views[1].minimum));
    const clamped = std.math.clamp(delta, min_delta, max_delta);
    return .{
        if (clamped >= 0) sizes[0] + @as(usize, @intCast(clamped)) else sizes[0] - @as(usize, @intCast(-clamped)),
        if (clamped >= 0) sizes[1] - @as(usize, @intCast(clamped)) else sizes[1] + @as(usize, @intCast(-clamped)),
    };
}

fn offset(current: usize, start: usize) i64 {
    const current_signed: i64 = std.math.lossyCast(i64, current);
    const start_signed: i64 = std.math.lossyCast(i64, start);
    return current_signed - start_signed;
}

/// Port of `LayoutPriority`.
pub const LayoutPriority = enum { normal, low, high };

/// Port of the `Sizing` union. `split` and `auto` carry the reference view
/// index, `invisible` the cached visible size.
pub const Sizing = union(enum) {
    distribute,
    split: usize,
    auto: usize,
    invisible: usize,
};

/// Port of `ViewItem` state without the browser container and view object.
///
/// `cached_visible_size == null` means visible, matching upstream's use of
/// `undefined` for the cached size. `maximum == maxInt(usize)` is the
/// equivalent of `Number.POSITIVE_INFINITY`.
pub const ViewItem = struct {
    size: usize = 0,
    minimum: usize = 0,
    maximum: usize = std.math.maxInt(usize),
    priority: LayoutPriority = .normal,
    proportional_layout: bool = true,
    path_independent_layout: bool = false,
    snap: bool = false,
    cached_visible_size: ?usize = null,

    pub fn from_view_size(view: ViewSize) ViewItem {
        return .{ .size = view.size, .minimum = view.minimum, .maximum = view.maximum, .snap = view.snap };
    }

    pub fn visible(self: *const ViewItem) bool {
        return self.cached_visible_size == null;
    }

    /// Port of `ViewItem.minimumSize`: hidden views have no minimum.
    pub fn effectiveMinimum(self: *const ViewItem) usize {
        return if (self.visible()) self.minimum else 0;
    }

    /// Port of `ViewItem.maximumSize`: hidden views have no maximum.
    pub fn effectiveMaximum(self: *const ViewItem) usize {
        return if (self.visible()) self.maximum else 0;
    }

    /// Port of `ViewItem.setVisible`. The view's own `setVisible` callback is
    /// the host's responsibility.
    pub fn setVisible(self: *ViewItem, make_visible: bool, size: ?usize) void {
        if (make_visible == self.visible()) return;

        if (make_visible) {
            const cached = self.cached_visible_size.?;
            self.size = jsClamp(cached, self.minimum, self.maximum);
            self.cached_visible_size = null;
        } else {
            self.cached_visible_size = size orelse self.size;
            self.size = 0;
        }
    }
};

/// Port of `ISplitViewDescriptor.views[]` without the browser `view` object.
pub const ViewDescriptor = struct {
    view: ViewItem,
    size: usize,
    visible: bool = true,
};

/// Portable state and algorithm of `SplitView`.
pub const SplitViewState = struct {
    /// Host hook called whenever the upstream `layoutViews` step runs. The
    /// browser-free state has no view callbacks of its own.
    pub const LayoutObserver = struct {
        context: *anyopaque,
        notify: *const fn (context: *anyopaque, state: *SplitViewState) anyerror!void,
    };

    /// Host hook for `ViewItem.setVisible` calling the wrapped view.
    pub const VisibilityObserver = struct {
        context: *anyopaque,
        notify: *const fn (context: *anyopaque, index: usize, visible: bool) anyerror!void,
    };

    allocator: Allocator,
    view_items: IntListView,
    proportions: ?std.ArrayList(?f64) = null,
    size: usize = 0,
    content_size: usize = 0,
    proportional_layout: bool = true,
    inverse_alt_behavior: bool = false,
    start_snapping_enabled: bool = true,
    end_snapping_enabled: bool = true,
    layout_observer: ?LayoutObserver = null,
    visibility_observer: ?VisibilityObserver = null,
    sash_drag: ?DragState = null,

    const IntListView = std.ArrayList(ViewItem);
    const DragState = struct {
        index: usize,
        start: usize,
        current: usize,
        sizes: []usize,
        min_delta: i128,
        max_delta: i128,
        alt: bool,
        raw_alt: bool,
    };

    pub fn init(allocator: Allocator) SplitViewState {
        return .{ .allocator = allocator, .view_items = .empty };
    }

    /// Port of the `descriptor` constructor branch. Views are inserted without
    /// intermediate layouts, then content size and proportions are seeded.
    pub fn initWithDescriptor(allocator: Allocator, size: usize, views: []const ViewDescriptor) !SplitViewState {
        var self = init(allocator);
        errdefer self.deinit();

        self.size = size;
        for (views, 0..) |descriptor, index| {
            var item = descriptor.view;
            item.size = descriptor.size;
            const sizing: ?Sizing = if (descriptor.visible) null else .{ .invisible = descriptor.size };
            try self.addView(item, sizing, index, true);
        }

        self.content_size = self.sumSizes();
        try self.saveProportions();
        return self;
    }

    pub fn deinit(self: *SplitViewState) void {
        if (self.sash_drag) |drag| self.allocator.free(drag.sizes);
        if (self.proportions) |*proportions| proportions.deinit(self.allocator);
        self.view_items.deinit(self.allocator);
    }

    pub fn length(self: *const SplitViewState) usize {
        return self.view_items.items.len;
    }

    /// Port of `SplitView.minimumSize` using effective (visibility-aware)
    /// minimum sizes.
    pub fn minimumSize(self: *const SplitViewState) usize {
        var total: usize = 0;
        for (self.view_items.items) |item| total +|= item.effectiveMinimum();
        return total;
    }

    /// Port of `SplitView.maximumSize`. Empty split views have no upper bound.
    pub fn maximumSize(self: *const SplitViewState) usize {
        if (self.view_items.items.len == 0) return std.math.maxInt(usize);
        var total: usize = 0;
        for (self.view_items.items) |item| total +|= item.effectiveMaximum();
        return total;
    }

    /// Port of `SplitView.getViewSize`, which returns `-1` for invalid indexes
    /// upstream; `null` carries the same "no view" result.
    pub fn getViewSize(self: *const SplitViewState, index: usize) ?usize {
        if (index >= self.view_items.items.len) return null;
        return self.view_items.items[index].size;
    }

    /// Offset of a view from the start of the split view, in cells.
    pub fn getViewOffset(self: *const SplitViewState, index: usize) ?usize {
        if (index >= self.view_items.items.len) return null;
        var total: usize = 0;
        for (self.view_items.items[0..index]) |item| total +|= item.size;
        return total;
    }

    pub const ViewLayout = struct { offset: usize, size: usize };

    /// Fills `out` with the offset and size of each view and returns the number
    /// written.
    pub fn layoutRects(self: *const SplitViewState, out: []ViewLayout) usize {
        var range_offset: usize = 0;
        const count = @min(out.len, self.view_items.items.len);
        for (0..count) |index| {
            const size = self.view_items.items[index].size;
            out[index] = .{ .offset = range_offset, .size = size };
            range_offset +|= size;
        }
        return count;
    }

    pub fn isViewVisible(self: *const SplitViewState, index: usize) !bool {
        if (index >= self.view_items.items.len) return error.OutOfBounds;
        return self.view_items.items[index].visible();
    }

    pub fn getViewCachedVisibleSize(self: *const SplitViewState, index: usize) !?usize {
        if (index >= self.view_items.items.len) return error.OutOfBounds;
        return self.view_items.items[index].cached_visible_size;
    }

    /// Port of `SplitView.setViewVisible`. The caller is responsible for
    /// forwarding the visibility change to the actual view.
    pub fn setViewVisible(self: *SplitViewState, index: usize, visible: bool) !void {
        if (index >= self.view_items.items.len) return error.OutOfBounds;

        try self.setItemVisible(index, visible, null);
        try self.distributeEmptySpace(index);
        try self.layoutViews();
        try self.saveProportions();
    }

    /// Port of `SplitView.isViewExpanded`.
    pub fn isViewExpanded(self: *const SplitViewState, index: usize) bool {
        if (index >= self.view_items.items.len) return false;
        for (self.view_items.items, 0..) |item, item_index| {
            if (item_index != index and item.size > item.effectiveMinimum()) return false;
        }
        return true;
    }

    /// Port of `SplitView.layout`. Layout callbacks for the individual views
    /// are not part of this pure state; call `layoutRects` afterwards to read
    /// the resulting offsets and sizes.
    pub fn layout(self: *SplitViewState, size: usize) !void {
        const previous_size = @max(self.size, self.content_size);
        self.size = size;

        if (self.proportions == null) {
            var low: IntList = .empty;
            defer low.deinit(self.allocator);
            var high: IntList = .empty;
            defer high.deinit(self.allocator);
            try self.appendPriorityIndexes(&low, .low, null);
            try self.appendPriorityIndexes(&high, .high, null);

            if (self.view_items.items.len > 0) {
                const delta: i64 = @intCast(@as(i128, @intCast(size)) - @as(i128, @intCast(previous_size)));
                _ = try self.resize(self.view_items.items.len - 1, delta, null, low.items, high.items, std.math.minInt(i128), std.math.maxInt(i128), null, null);
            }
        } else {
            var total: f64 = 0;
            var remaining: i128 = @intCast(size);

            for (self.view_items.items, 0..) |*item, index| {
                const proportion = self.proportionAt(index);
                if (proportion == null) {
                    item.size = jsClamp(item.size, item.effectiveMinimum(), item.effectiveMaximum());
                    remaining -= @intCast(item.size);
                } else {
                    total += proportion.?;
                }
            }

            if (total > 0) {
                for (self.view_items.items, 0..) |*item, index| {
                    if (self.proportionAt(index)) |proportion| {
                        const value = @round(proportion * @as(f64, @floatFromInt(remaining)) / total);
                        item.size = clampFloatToSize(value, item.effectiveMinimum(), item.effectiveMaximum());
                    }
                }
            }
        }

        try self.distributeEmptySpace(null);
        try self.layoutViews();
    }

    /// Port of `SplitView.onViewChange`. Update a view's `ViewItem` constraints
    /// first, then call this to relayout with its (optional) preferred size.
    pub fn onViewChange(self: *SplitViewState, index: usize, preferred_size: ?usize) !void {
        if (index >= self.view_items.items.len) return;

        const item = &self.view_items.items[index];
        const size = jsClamp(preferred_size orelse item.size, item.effectiveMinimum(), item.effectiveMaximum());

        if (self.inverse_alt_behavior and index > 0) {
            const difference: i128 = @as(i128, @intCast(item.size)) - @as(i128, @intCast(size));
            const delta: i64 = @intCast(@divFloor(difference, 2));
            _ = try self.resize(index - 1, delta, null, null, null, std.math.minInt(i128), std.math.maxInt(i128), null, null);
            try self.distributeEmptySpace(null);
            try self.layoutViews();
        } else {
            item.size = size;
            var low: IntList = .empty;
            defer low.deinit(self.allocator);
            var high: IntList = .empty;
            defer high.deinit(self.allocator);
            try self.appendChangePriorities(index, &low, &high);
            try self.relayout(low.items, high.items, false);
        }
    }

    /// Port of `SplitView.resizeView`. Out-of-bounds indexes are ignored like
    /// upstream. Sizes are integral cells; callers round before calling.
    pub fn resizeView(self: *SplitViewState, index: usize, size: usize) !void {
        if (index >= self.view_items.items.len) return;

        var low: IntList = .empty;
        defer low.deinit(self.allocator);
        var high: IntList = .empty;
        defer high.deinit(self.allocator);
        try self.appendChangePriorities(index, &low, &high);

        const item = &self.view_items.items[index];
        item.size = jsClamp(size, item.effectiveMinimum(), @min(item.effectiveMaximum(), self.size));

        try self.relayout(low.items, high.items, false);
    }

    /// Port of the sash drag sequence in `SplitView.onSashStart`,
    /// `onSashChange` and `onSashEnd` for the portable state. The centered
    /// layout uses non-snap margins; snap-bearing views are rejected instead of
    /// silently ignoring their snap limits.
    pub fn startSashDrag(self: *SplitViewState, index: usize, start: usize, alt: bool) !void {
        if (index + 1 >= self.view_items.items.len) return error.InvalidSash;
        if (self.sash_drag != null) return error.SashDragActive;
        for (self.view_items.items) |item| if (item.snap) return error.SnapNotSupported;
        try self.resetSashDragState(index, start, alt);
    }

    /// Index of the sash currently being dragged, if any.
    pub fn sashDragIndex(self: *const SplitViewState) ?usize {
        return if (self.sash_drag) |drag| drag.index else null;
    }

    /// Port of `SplitView.onSashChange`. The pointer coordinate is compared
    /// with the snapshot taken at drag start, like upstream. The terminal
    /// reports Alt modifier changes with the next mouse move, so a change
    /// recreates the snapshot at the current position.
    pub fn changeSashDrag(self: *SplitViewState, current: usize, alt: bool) !void {
        const initial = self.sash_drag orelse return error.NoSashDrag;
        if (initial.raw_alt != alt) {
            try self.resetSashDragState(initial.index, initial.current, alt);
        }

        const drag = &self.sash_drag.?;
        drag.current = current;
        const new_delta = try self.resize(
            drag.index,
            offset(current, drag.start),
            drag.sizes,
            null,
            null,
            drag.min_delta,
            drag.max_delta,
            null,
            null,
        );

        if (drag.alt) {
            const is_last = drag.index == self.view_items.items.len - 2;
            const new_sizes = try self.allocator.alloc(usize, self.view_items.items.len);
            defer self.allocator.free(new_sizes);
            for (self.view_items.items, 0..) |item, index| new_sizes[index] = item.size;

            const view_index = if (is_last) drag.index else drag.index + 1;
            const item = self.view_items.items[view_index];
            const new_min = @as(i128, @intCast(item.size)) - @as(i128, @intCast(item.effectiveMaximum()));
            const new_max = @as(i128, @intCast(item.size)) - @as(i128, @intCast(item.effectiveMinimum()));
            const resize_index: ?usize = if (is_last)
                if (drag.index == 0) null else drag.index - 1
            else
                drag.index + 1;
            if (resize_index) |index| {
                _ = try self.resize(index, -new_delta, new_sizes, null, null, new_min, new_max, null, null);
            }
        }

        try self.distributeEmptySpace(null);
        try self.layoutViews();
    }

    /// Port of `SplitView.onSashEnd`'s callback boundary. Returns the sash
    /// index so the host can fire its change event.
    pub fn endSashDrag(self: *SplitViewState) !?usize {
        const drag = self.sash_drag orelse return null;
        self.sash_drag = null;
        self.allocator.free(drag.sizes);
        try self.saveProportions();
        return drag.index;
    }

    /// Cancel pointer ownership without invoking the change callback. Already
    /// applied sizes remain in place, as with the workbench grid's cancel.
    pub fn cancelSashDrag(self: *SplitViewState) void {
        const drag = self.sash_drag orelse return;
        self.sash_drag = null;
        self.allocator.free(drag.sizes);
    }

    fn resetSashDragState(self: *SplitViewState, index: usize, start: usize, raw_alt: bool) !void {
        const count = self.view_items.items.len;
        const sizes = try self.allocator.alloc(usize, count);
        errdefer self.allocator.free(sizes);
        for (self.view_items.items, 0..) |item, item_index| sizes[item_index] = item.size;

        var alt = raw_alt;
        if (self.inverse_alt_behavior) alt = !alt;
        var min_delta: i128 = std.math.minInt(i128);
        var max_delta: i128 = std.math.maxInt(i128);

        if (alt) {
            const is_last = index == count - 2;
            if (is_last) {
                const item = self.view_items.items[index];
                min_delta = @divTrunc(@as(i128, @intCast(item.effectiveMinimum())) - @as(i128, @intCast(item.size)), 2);
                max_delta = @divTrunc(@as(i128, @intCast(item.effectiveMaximum())) - @as(i128, @intCast(item.size)), 2);
            } else {
                const item = self.view_items.items[index + 1];
                min_delta = @divTrunc(@as(i128, @intCast(item.size)) - @as(i128, @intCast(item.effectiveMaximum())), 2);
                max_delta = @divTrunc(@as(i128, @intCast(item.size)) - @as(i128, @intCast(item.effectiveMinimum())), 2);
            }
        } else {
            var min_delta_up: i128 = 0;
            var max_delta_up: i128 = 0;
            var cursor = index + 1;
            while (cursor > 0) {
                cursor -= 1;
                const item = self.view_items.items[cursor];
                const old: i128 = @intCast(sizes[cursor]);
                min_delta_up += @as(i128, @intCast(item.effectiveMinimum())) - old;
                max_delta_up += @as(i128, @intCast(item.effectiveMaximum())) - old;
            }

            var min_delta_down: i128 = std.math.minInt(i128);
            var max_delta_down: i128 = std.math.maxInt(i128);
            if (index + 1 < count) {
                min_delta_down = 0;
                max_delta_down = 0;
                for (self.view_items.items[index + 1 ..], index + 1..) |item, item_index| {
                    const old: i128 = @intCast(sizes[item_index]);
                    max_delta_down += old - @as(i128, @intCast(item.effectiveMinimum()));
                    min_delta_down += old - @as(i128, @intCast(item.effectiveMaximum()));
                }
            }

            min_delta = @max(min_delta_up, min_delta_down);
            max_delta = @min(max_delta_down, max_delta_up);
        }

        if (self.sash_drag) |old| self.allocator.free(old.sizes);
        self.sash_drag = .{
            .index = index,
            .start = start,
            .current = start,
            .sizes = sizes,
            .min_delta = min_delta,
            .max_delta = max_delta,
            .alt = alt,
            .raw_alt = raw_alt,
        };
    }

    /// Port of `SplitView.distributeViewSizes`.
    pub fn distributeViewSizes(self: *SplitViewState) !void {
        var flexible: IntList = .empty;
        defer flexible.deinit(self.allocator);
        var flexible_size: usize = 0;

        for (self.view_items.items, 0..) |item, index| {
            if (item.effectiveMaximum() > item.effectiveMinimum()) {
                try flexible.append(self.allocator, index);
                flexible_size +|= item.size;
            }
        }

        if (flexible.items.len > 0) {
            const size = flexible_size / flexible.items.len;
            for (flexible.items) |index| {
                const item = &self.view_items.items[index];
                item.size = jsClamp(size, item.effectiveMinimum(), item.effectiveMaximum());
            }
        }

        var low: IntList = .empty;
        defer low.deinit(self.allocator);
        var high: IntList = .empty;
        defer high.deinit(self.allocator);
        try self.appendPriorityIndexes(&low, .low, null);
        try self.appendPriorityIndexes(&high, .high, null);

        try self.relayout(low.items, high.items, false);
    }

    /// Port of `SplitView.addView` / `doAddView`.
    ///
    /// `sizing == null` is the upstream numeric size parameter and uses
    /// `view.size`. The parsed `Sizing` variants behave like their upstream
    /// counterparts. `index == null` appends; an out-of-range index is clamped
    /// to the end, matching `Array.splice`.
    pub fn addView(self: *SplitViewState, view: ViewItem, sizing: ?Sizing, index: ?usize, skip_layout: bool) !void {
        var item = view;
        var resolved = sizing;

        if (resolved) |current| {
            switch (current) {
                .auto => |reference| {
                    resolved = if (self.areViewsDistributed()) Sizing.distribute else Sizing{ .split = reference };
                },
                else => {},
            }
        }

        var high_reference: ?usize = null;
        if (resolved) |current| {
            switch (current) {
                .distribute => {
                    item.size = item.minimum;
                    item.cached_visible_size = null;
                },
                .split => |reference| {
                    if (reference >= self.view_items.items.len) return error.OutOfBounds;
                    item.size = self.view_items.items[reference].size / 2;
                    item.cached_visible_size = null;
                    high_reference = reference;
                },
                .invisible => |cached_visible_size| {
                    item.size = 0;
                    item.cached_visible_size = cached_visible_size;
                },
                .auto => unreachable,
            }
        } else {
            item.cached_visible_size = null;
        }

        const insertion_index = @min(index orelse self.view_items.items.len, self.view_items.items.len);
        try self.view_items.insert(self.allocator, insertion_index, item);

        if (skip_layout) return;

        const distribute = if (resolved) |current| switch (current) {
            .distribute => true,
            else => false,
        } else false;

        var low = [_]usize{insertion_index};
        var high: [1]usize = undefined;
        var high_slice: ?[]const usize = null;
        if (high_reference) |reference| {
            high[0] = reference;
            high_slice = high[0..1];
        }

        try self.relayout(low[0..1], high_slice, distribute);
        if (distribute) try self.distributeViewSizes();
    }

    /// Port of `SplitView.removeView`.
    pub fn removeView(self: *SplitViewState, index: usize, sizing: ?Sizing) !ViewItem {
        if (index >= self.view_items.items.len) return error.OutOfBounds;

        var resolved = sizing;
        if (resolved) |current| {
            switch (current) {
                .auto => |reference| {
                    resolved = if (self.areViewsDistributed()) Sizing.distribute else Sizing{ .split = reference };
                },
                else => {},
            }
        }

        var reference_index: ?usize = null;
        if (resolved) |current| {
            switch (current) {
                .split => |reference| {
                    if (reference >= self.view_items.items.len) return error.OutOfBounds;
                    reference_index = reference;
                },
                .distribute, .invisible => {},
                .auto => unreachable,
            }
        }

        const removed = self.view_items.orderedRemove(index);
        if (reference_index) |reference| {
            if (reference != index) {
                const adjusted_reference = if (reference > index) reference - 1 else reference;
                const reference_item = &self.view_items.items[adjusted_reference];
                reference_item.size +|= removed.size;
            }
        }

        const distribute = if (resolved) |current| switch (current) {
            .distribute => true,
            else => false,
        } else false;
        try self.relayout(null, null, distribute);
        if (distribute) try self.distributeViewSizes();

        return removed;
    }

    /// Port of `SplitView.removeAllViews`.
    pub fn removeAllViews(self: *SplitViewState) !void {
        self.view_items.clearRetainingCapacity();
        try self.relayout(null, null, false);
    }

    /// Port of `SplitView.moveView`.
    pub fn moveView(self: *SplitViewState, from: usize, to: usize) !void {
        if (from >= self.view_items.items.len) return error.OutOfBounds;

        const cached_visible_size = self.view_items.items[from].cached_visible_size;
        const sizing: ?Sizing = if (cached_visible_size) |cached| Sizing{ .invisible = cached } else null;
        const view = try self.removeView(from, null);
        try self.addView(view, sizing, to, false);
    }

    /// Port of `SplitView.swapViews`. As upstream, swapping a view with itself
    /// leaves no second view to remove and fails with `error.OutOfBounds`.
    pub fn swapViews(self: *SplitViewState, from: usize, to: usize) !void {
        if (from >= self.view_items.items.len or to >= self.view_items.items.len) return error.OutOfBounds;
        if (from > to) return self.swapViews(to, from);

        const from_size = self.view_items.items[from].size;
        const to_size = self.view_items.items[to].size;
        var to_view = try self.removeView(to, null);
        var from_view = try self.removeView(from, null);

        to_view.size = from_size;
        to_view.cached_visible_size = null;
        from_view.size = to_size;
        from_view.cached_visible_size = null;

        try self.addView(to_view, null, from, false);
        try self.addView(from_view, null, to, false);
    }

    /// Port of the private `SplitView.distributeEmptySpace`. Exposed because the
    /// operation is part of the portable layout contract.
    pub fn distributeEmptySpace(self: *SplitViewState, low_priority_index: ?usize) !void {
        const content_size = self.sumSizes();
        var empty_delta: i128 = @as(i128, @intCast(self.size)) - @as(i128, @intCast(content_size));

        var indexes: IntList = .empty;
        defer indexes.deinit(self.allocator);
        var index = self.view_items.items.len;
        while (index > 0) {
            index -= 1;
            try indexes.append(self.allocator, index);
        }

        var low: IntList = .empty;
        defer low.deinit(self.allocator);
        var high: IntList = .empty;
        defer high.deinit(self.allocator);
        for (indexes.items) |view_index| {
            switch (self.view_items.items[view_index].priority) {
                .low => try low.append(self.allocator, view_index),
                .high => try high.append(self.allocator, view_index),
                .normal => {},
            }
        }

        for (high.items) |high_index| try pushToStart(self.allocator, &indexes, high_index);
        for (low.items) |low_index| try pushToEnd(self.allocator, &indexes, low_index);
        if (low_priority_index) |low_index| try pushToEnd(self.allocator, &indexes, low_index);

        var cursor: usize = 0;
        while (empty_delta != 0 and cursor < indexes.items.len) : (cursor += 1) {
            const item = &self.view_items.items[indexes.items[cursor]];
            const old_size: i128 = @intCast(item.size);
            const size = jsClamp(
                old_size + empty_delta,
                @as(i128, @intCast(item.effectiveMinimum())),
                @as(i128, @intCast(item.effectiveMaximum())),
            );
            const view_delta = size - old_size;
            empty_delta -= view_delta;
            item.size = @intCast(size);
        }
    }

    /// Port of `SplitView.updateSashEnablement` for one sash. The sash at
    /// `index` separates view `index` and `index + 1`. Returns `null` when no
    /// such sash exists.
    pub fn sashStateAt(self: *const SplitViewState, index: usize) ?SashState {
        if (index + 1 >= self.view_items.items.len) return null;

        const collapses_down = self.hasCollapsibleUpTo(index);
        const expands_up = self.hasExpandableFrom(index + 1);
        const expands_down = self.hasExpandableUpTo(index);
        const collapses_up = self.hasCollapsibleFrom(index + 1);

        const at_min = !(collapses_down and expands_up);
        const at_max = !(expands_down and collapses_up);

        if (at_min and at_max) {
            var position: usize = 0;
            for (self.view_items.items[0 .. index + 1]) |item| position +|= item.size;

            const snap_before_index = self.findFirstSnapIndexUp(index);
            const snap_after_index = self.findFirstSnapIndexDown(index + 1);

            const snapped_before = if (snap_before_index) |snap_index| !self.view_items.items[snap_index].visible() else false;
            const snapped_after = if (snap_after_index) |snap_index| !self.view_items.items[snap_index].visible() else false;

            if (snapped_before and self.hasCollapsibleFrom(index) and (position > 0 or self.start_snapping_enabled)) {
                return .at_minimum;
            } else if (snapped_after and self.hasCollapsibleUpTo(index) and (position < self.content_size or self.end_snapping_enabled)) {
                return .at_maximum;
            }
            return .disabled;
        }
        if (at_min) return .at_minimum;
        if (at_max) return .at_maximum;
        return .enabled;
    }

    fn relayout(self: *SplitViewState, low_priority_indexes: ?[]const usize, high_priority_indexes: ?[]const usize, skip_layout: bool) !void {
        const content_size = self.sumSizes();
        if (self.view_items.items.len > 0) {
            const delta: i64 = @intCast(@as(i128, @intCast(self.size)) - @as(i128, @intCast(content_size)));
            _ = try self.resize(self.view_items.items.len - 1, delta, null, low_priority_indexes, high_priority_indexes, std.math.minInt(i128), std.math.maxInt(i128), null, null);
        }
        try self.distributeEmptySpace(null);
        if (!skip_layout or !self.allViewsPathIndependent()) {
            try self.layoutViews();
            try self.saveProportions();
        }
    }

    fn layoutViews(self: *SplitViewState) !void {
        self.content_size = self.sumSizes();
        if (self.layout_observer) |observer| try observer.notify(observer.context, self);
    }

    fn allViewsPathIndependent(self: *const SplitViewState) bool {
        for (self.view_items.items) |item| {
            if (!item.path_independent_layout) return false;
        }
        return true;
    }

    fn setItemVisible(self: *SplitViewState, index: usize, visible: bool, size: ?usize) !void {
        const item = &self.view_items.items[index];
        const was_visible = item.visible();
        item.setVisible(visible, size);
        if (was_visible != item.visible()) {
            if (self.visibility_observer) |observer| {
                try observer.notify(observer.context, index, item.visible());
            }
        }
    }

    fn saveProportions(self: *SplitViewState) !void {
        if (!self.proportional_layout or self.content_size == 0) return;

        if (self.proportions == null) {
            self.proportions = .empty;
        }
        const proportions = &self.proportions.?;
        proportions.clearRetainingCapacity();
        try proportions.ensureTotalCapacity(self.allocator, self.view_items.items.len);

        const total: f64 = @floatFromInt(self.content_size);
        for (self.view_items.items) |item| {
            const proportion: ?f64 = if (item.proportional_layout and item.visible())
                @as(f64, @floatFromInt(item.size)) / total
            else
                null;
            try proportions.append(self.allocator, proportion);
        }
    }

    fn proportionAt(self: *const SplitViewState, index: usize) ?f64 {
        const proportions = self.proportions orelse return null;
        if (index >= proportions.items.len) return null;
        return proportions.items[index];
    }

    const SnapState = struct {
        index: usize,
        limit_delta: i128,
        size: usize,
    };

    /// Port of `SplitView.resize`. `delta` can be negative. Indexes are
    /// reordered so high-priority views resize first and low-priority views
    /// last; hidden views have effective minimum and maximum of zero.
    fn resize(
        self: *SplitViewState,
        index: usize,
        delta: i64,
        sizes: ?[]const usize,
        low_priority_indexes: ?[]const usize,
        high_priority_indexes: ?[]const usize,
        overload_min_delta: i128,
        overload_max_delta: i128,
        snap_before: ?SnapState,
        snap_after: ?SnapState,
    ) !i64 {
        if (index >= self.view_items.items.len) return 0;

        var sizes_buffer: ?[]usize = null;
        defer if (sizes_buffer) |buffer| self.allocator.free(buffer);
        const sizes_snapshot: []const usize = if (sizes) |provided| provided else blk: {
            const buffer = try self.allocator.alloc(usize, self.view_items.items.len);
            for (self.view_items.items, 0..) |item, item_index| buffer[item_index] = item.size;
            sizes_buffer = buffer;
            break :blk buffer;
        };

        var up_indexes: IntList = .empty;
        defer up_indexes.deinit(self.allocator);
        var cursor: usize = index + 1;
        while (cursor > 0) {
            cursor -= 1;
            try up_indexes.append(self.allocator, cursor);
        }
        var down_indexes: IntList = .empty;
        defer down_indexes.deinit(self.allocator);
        cursor = index + 1;
        while (cursor < self.view_items.items.len) : (cursor += 1) {
            try down_indexes.append(self.allocator, cursor);
        }

        if (high_priority_indexes) |priority_indexes| {
            for (priority_indexes) |priority_index| {
                try pushToStart(self.allocator, &up_indexes, priority_index);
                try pushToStart(self.allocator, &down_indexes, priority_index);
            }
        }
        if (low_priority_indexes) |priority_indexes| {
            for (priority_indexes) |priority_index| {
                try pushToEnd(self.allocator, &up_indexes, priority_index);
                try pushToEnd(self.allocator, &down_indexes, priority_index);
            }
        }

        var min_delta_up: i128 = 0;
        var max_delta_up: i128 = 0;
        for (up_indexes.items) |view_index| {
            const item = &self.view_items.items[view_index];
            const old_size: i128 = @intCast(sizes_snapshot[view_index]);
            min_delta_up += @as(i128, @intCast(item.effectiveMinimum())) - old_size;
            max_delta_up += @as(i128, @intCast(item.effectiveMaximum())) - old_size;
        }

        var max_delta_down: i128 = std.math.maxInt(i128);
        var min_delta_down: i128 = std.math.minInt(i128);
        if (down_indexes.items.len > 0) {
            max_delta_down = 0;
            min_delta_down = 0;
            for (down_indexes.items) |view_index| {
                const item = &self.view_items.items[view_index];
                const old_size: i128 = @intCast(sizes_snapshot[view_index]);
                max_delta_down += old_size - @as(i128, @intCast(item.effectiveMinimum()));
                min_delta_down += old_size - @as(i128, @intCast(item.effectiveMaximum()));
            }
        }

        const min_delta = @max(@max(min_delta_up, min_delta_down), overload_min_delta);
        const max_delta = @min(@min(max_delta_down, max_delta_up), overload_max_delta);
        const requested_delta: i128 = @intCast(delta);

        var snapped = false;
        if (snap_before) |snap| {
            const snap_item = &self.view_items.items[snap.index];
            const visible = requested_delta >= snap.limit_delta;
            snapped = visible != snap_item.visible();
            try self.setItemVisible(snap.index, visible, snap.size);
        }
        if (!snapped) {
            if (snap_after) |snap| {
                const snap_item = &self.view_items.items[snap.index];
                const visible = requested_delta < snap.limit_delta;
                snapped = visible != snap_item.visible();
                try self.setItemVisible(snap.index, visible, snap.size);
            }
        }
        if (snapped) {
            return self.resize(index, delta, sizes_snapshot, low_priority_indexes, high_priority_indexes, overload_min_delta, overload_max_delta, null, null);
        }

        const clamped_delta = jsClamp(requested_delta, min_delta, max_delta);

        var delta_up = clamped_delta;
        for (up_indexes.items) |view_index| {
            const item = &self.view_items.items[view_index];
            const old_size: i128 = @intCast(sizes_snapshot[view_index]);
            const size = jsClamp(
                old_size + delta_up,
                @as(i128, @intCast(item.effectiveMinimum())),
                @as(i128, @intCast(item.effectiveMaximum())),
            );
            const view_delta = size - old_size;
            delta_up -= view_delta;
            item.size = @intCast(size);
        }

        var delta_down = clamped_delta;
        for (down_indexes.items) |view_index| {
            const item = &self.view_items.items[view_index];
            const old_size: i128 = @intCast(sizes_snapshot[view_index]);
            const size = jsClamp(
                old_size - delta_down,
                @as(i128, @intCast(item.effectiveMinimum())),
                @as(i128, @intCast(item.effectiveMaximum())),
            );
            const view_delta = size - old_size;
            delta_down += view_delta;
            item.size = @intCast(size);
        }

        return @intCast(clamped_delta);
    }

    fn appendPriorityIndexes(self: *const SplitViewState, out: *IntList, priority: LayoutPriority, exclude: ?usize) !void {
        for (self.view_items.items, 0..) |item, index| {
            if (exclude != null and exclude.? == index) continue;
            if (item.priority == priority) try out.append(self.allocator, index);
        }
    }

    fn appendChangePriorities(self: *const SplitViewState, index: usize, low: *IntList, high: *IntList) !void {
        try self.appendPriorityIndexes(low, .low, index);
        try self.appendPriorityIndexes(high, .high, index);
        try low.append(self.allocator, index);
    }

    fn sumSizes(self: *const SplitViewState) usize {
        var total: usize = 0;
        for (self.view_items.items) |item| total +|= item.size;
        return total;
    }

    fn areViewsDistributed(self: *const SplitViewState) bool {
        var minimum: ?usize = null;
        var maximum: ?usize = null;
        for (self.view_items.items) |item| {
            minimum = if (minimum) |current| @min(current, item.size) else item.size;
            maximum = if (maximum) |current| @max(current, item.size) else item.size;
            if (maximum.? - minimum.? > 2) return false;
        }
        return true;
    }

    fn hasCollapsibleUpTo(self: *const SplitViewState, index: usize) bool {
        for (self.view_items.items[0 .. index + 1]) |item| {
            if (item.size > item.effectiveMinimum()) return true;
        }
        return false;
    }

    fn hasExpandableUpTo(self: *const SplitViewState, index: usize) bool {
        for (self.view_items.items[0 .. index + 1]) |item| {
            if (item.effectiveMaximum() > item.size) return true;
        }
        return false;
    }

    fn hasCollapsibleFrom(self: *const SplitViewState, index: usize) bool {
        for (self.view_items.items[index..]) |item| {
            if (item.size > item.effectiveMinimum()) return true;
        }
        return false;
    }

    fn hasExpandableFrom(self: *const SplitViewState, index: usize) bool {
        for (self.view_items.items[index..]) |item| {
            if (item.effectiveMaximum() > item.size) return true;
        }
        return false;
    }

    fn findFirstSnapIndexUp(self: *const SplitViewState, index: usize) ?usize {
        var cursor = index + 1;
        while (cursor > 0) {
            cursor -= 1;
            const item = &self.view_items.items[cursor];
            if (item.visible() and item.snap) return cursor;
        }
        cursor = index + 1;
        while (cursor > 0) {
            cursor -= 1;
            const item = &self.view_items.items[cursor];
            if (item.visible() and item.effectiveMaximum() > item.effectiveMinimum()) return null;
            if (!item.visible() and item.snap) return cursor;
        }
        return null;
    }

    fn findFirstSnapIndexDown(self: *const SplitViewState, start: usize) ?usize {
        var cursor = start;
        while (cursor < self.view_items.items.len) : (cursor += 1) {
            const item = &self.view_items.items[cursor];
            if (item.visible() and item.snap) return cursor;
        }
        cursor = start;
        while (cursor < self.view_items.items.len) : (cursor += 1) {
            const item = &self.view_items.items[cursor];
            if (item.visible() and item.effectiveMaximum() > item.effectiveMinimum()) return null;
            if (!item.visible() and item.snap) return cursor;
        }
        return null;
    }
};

fn pushToStart(allocator: std.mem.Allocator, list: *IntList, value: usize) !void {
    const index = std.mem.indexOfScalar(usize, list.items, value) orelse return;
    _ = list.orderedRemove(index);
    try list.insert(allocator, 0, value);
}

fn pushToEnd(allocator: std.mem.Allocator, list: *IntList, value: usize) !void {
    const index = std.mem.indexOfScalar(usize, list.items, value) orelse return;
    _ = list.orderedRemove(index);
    try list.append(allocator, value);
}

fn jsClamp(value: anytype, minimum: @TypeOf(value), maximum: @TypeOf(value)) @TypeOf(value) {
    return @min(@max(value, minimum), maximum);
}

fn clampFloatToSize(value: f64, minimum: usize, maximum: usize) usize {
    const min_value: f64 = @floatFromInt(minimum);
    const max_value: f64 = @floatFromInt(maximum);
    const clamped = @min(@max(value, min_value), max_value);
    if (clamped >= max_value) return maximum;
    if (clamped <= min_value) return minimum;
    return @intFromFloat(clamped);
}

/// Port of `IView<TLayoutContext>` as a Zig vtable interface. The layout
/// context is the generic parameter because upstream passes it through to
/// every view's callbacks.
pub fn IView(comptime LayoutContext: type) type {
    return struct {
        const Self = @This();

        context: *anyopaque,
        get_minimum_size: *const fn (context: *anyopaque) usize,
        get_maximum_size: *const fn (context: *anyopaque) usize,
        get_on_did_change: *const fn (context: *anyopaque) *ChangeEmitter,
        layout_fn: *const fn (context: *anyopaque, size: usize, offset: usize, layout_context: ?LayoutContext) void,
        get_priority: ?*const fn (context: *anyopaque) LayoutPriority = null,
        get_proportional_layout: ?*const fn (context: *anyopaque) bool = null,
        get_path_independent_layout: ?*const fn (context: *anyopaque) bool = null,
        get_snap: ?*const fn (context: *anyopaque) bool = null,
        set_visible: ?*const fn (context: *anyopaque, visible: bool) void = null,

        pub fn minimumSize(self: Self) usize {
            return self.get_minimum_size(self.context);
        }

        pub fn maximumSize(self: Self) usize {
            return self.get_maximum_size(self.context);
        }

        pub fn priority(self: Self) LayoutPriority {
            const callback = self.get_priority orelse return .normal;
            return callback(self.context);
        }

        pub fn proportionalLayout(self: Self) bool {
            const callback = self.get_proportional_layout orelse return true;
            return callback(self.context);
        }

        pub fn pathIndependentLayout(self: Self) bool {
            const callback = self.get_path_independent_layout orelse return false;
            return callback(self.context);
        }

        pub fn snap(self: Self) bool {
            const callback = self.get_snap orelse return false;
            return callback(self.context);
        }

        pub fn onDidChange(self: Self) *ChangeEmitter {
            return self.get_on_did_change(self.context);
        }

        pub fn layout(self: Self, size: usize, view_offset: usize, layout_context: ?LayoutContext) void {
            self.layout_fn(self.context, size, view_offset, layout_context);
        }

        pub fn setVisible(self: Self, visible: bool) void {
            if (self.set_visible) |callback| callback(self.context, visible);
        }
    };
}

/// Port of the `size: number | Sizing` argument of `SplitView.addView`.
pub const AddSizing = union(enum) {
    fixed: usize,
    distribute,
    split: usize,
    auto: usize,
    invisible: usize,
};

/// Port of the callback-facing `SplitView` surface around `SplitViewState`.
/// Views are `IView` vtables; their `onDidChange` emitters are subscribed on
/// add and released on remove, and every state layout pass invokes each view's
/// `layout(size, offset, context)` callback in index order.
pub fn SplitView(comptime LayoutContext: type) type {
    return struct {
        const Self = @This();
        pub const View = IView(LayoutContext);

        const Binding = struct {
            owner: *Self,

            fn onDidChange(preferred_size: ?usize, binding: *Binding) anyerror!void {
                const self = binding.owner;
                const index = self.indexOfBinding(binding) orelse return;
                self.syncItemFromView(index);
                const previous = self.installHooks();
                defer self.restoreHooks(previous);
                try self.state.onViewChange(index, preferred_size);
            }
        };

        const Entry = struct {
            view: View,
            binding: *Binding,
            change_source: *ChangeEmitter,
            listener_id: ChangeEmitter.ListenerId,
        };

        const HookState = struct {
            layout: ?SplitViewState.LayoutObserver,
            visibility: ?SplitViewState.VisibilityObserver,
        };

        allocator: Allocator,
        state: SplitViewState,
        views: std.ArrayList(Entry),
        layout_context: ?LayoutContext = null,

        pub fn init(allocator: Allocator) Self {
            return .{
                .allocator = allocator,
                .state = SplitViewState.init(allocator),
                .views = .empty,
            };
        }

        pub fn deinit(self: *Self) void {
            for (self.views.items) |entry| {
                entry.change_source.unlisten(entry.listener_id);
                self.allocator.destroy(entry.binding);
            }
            self.views.deinit(self.allocator);
            self.state.layout_observer = null;
            self.state.visibility_observer = null;
            self.state.deinit();
        }

        pub fn length(self: *const Self) usize {
            return self.state.length();
        }

        pub fn minimumSize(self: *const Self) usize {
            return self.state.minimumSize();
        }

        pub fn maximumSize(self: *const Self) usize {
            return self.state.maximumSize();
        }

        pub fn contentSize(self: *const Self) usize {
            return self.state.content_size;
        }

        pub fn getViewSize(self: *const Self, index: usize) ?usize {
            return self.state.getViewSize(index);
        }

        pub fn getViewOffset(self: *const Self, index: usize) ?usize {
            return self.state.getViewOffset(index);
        }

        pub fn isViewVisible(self: *const Self, index: usize) !bool {
            return self.state.isViewVisible(index);
        }

        pub fn getViewCachedVisibleSize(self: *const Self, index: usize) !?usize {
            return self.state.getViewCachedVisibleSize(index);
        }

        pub fn isViewExpanded(self: *const Self, index: usize) bool {
            return self.state.isViewExpanded(index);
        }

        pub fn sashStateAt(self: *const Self, index: usize) ?SashState {
            return self.state.sashStateAt(index);
        }

        pub fn viewAt(self: *const Self, index: usize) ?View {
            if (index >= self.views.items.len) return null;
            return self.views.items[index].view;
        }

        /// Port of `SplitView.addView` / `doAddView`.
        pub fn addView(self: *Self, view: View, size: AddSizing, index: ?usize, skip_layout: bool) !void {
            var item = Self.itemFromView(view);
            var state_sizing: ?Sizing = null;
            switch (size) {
                .fixed => |fixed_size| item.size = fixed_size,
                .distribute => state_sizing = .distribute,
                .split => |reference| state_sizing = .{ .split = reference },
                .auto => |reference| state_sizing = .{ .auto = reference },
                .invisible => |cached_visible_size| state_sizing = .{ .invisible = cached_visible_size },
            }

            const insertion_index = @min(index orelse self.views.items.len, self.views.items.len);

            const binding = try self.allocator.create(Binding);
            errdefer self.allocator.destroy(binding);
            binding.* = .{ .owner = self };
            const change_source = view.onDidChange();
            const listener_id = try change_source.listen(binding, Binding.onDidChange);
            errdefer change_source.unlisten(listener_id);

            try self.views.insert(self.allocator, insertion_index, .{
                .view = view,
                .binding = binding,
                .change_source = change_source,
                .listener_id = listener_id,
            });
            errdefer _ = self.views.orderedRemove(insertion_index);

            const previous_hooks = self.installHooks();
            defer self.restoreHooks(previous_hooks);
            try self.state.addView(item, state_sizing, index, skip_layout);
        }

        /// Port of `SplitView.removeView`. The removed view's change
        /// subscription is disposed after the remaining views are laid out.
        pub fn removeView(self: *Self, index: usize, sizing: ?Sizing) !View {
            if (index >= self.views.items.len) return error.OutOfBounds;

            const entry = self.views.orderedRemove(index);
            const previous_hooks = self.installHooks();
            defer self.restoreHooks(previous_hooks);
            _ = self.state.removeView(index, sizing) catch |err| {
                self.views.insert(self.allocator, index, entry) catch {};
                return err;
            };
            self.releaseEntry(entry);
            return entry.view;
        }

        /// Port of `SplitView.removeAllViews`.
        pub fn removeAllViews(self: *Self) !void {
            for (self.views.items) |entry| self.releaseEntry(entry);
            self.views.clearRetainingCapacity();

            const previous_hooks = self.installHooks();
            defer self.restoreHooks(previous_hooks);
            try self.state.removeAllViews();
        }

        /// Port of `SplitView.moveView`.
        pub fn moveView(self: *Self, from: usize, to: usize) !void {
            if (from >= self.views.items.len) return error.OutOfBounds;

            const cached_visible_size = try self.state.getViewCachedVisibleSize(from);
            const sizing: AddSizing = if (cached_visible_size) |cached|
                .{ .invisible = cached }
            else
                .{ .fixed = self.state.getViewSize(from).? };
            const view = try self.removeView(from, null);
            try self.addView(view, sizing, to, false);
        }

        /// Port of `SplitView.swapViews`.
        pub fn swapViews(self: *Self, from: usize, to: usize) !void {
            if (from >= self.views.items.len or to >= self.views.items.len) return error.OutOfBounds;
            if (from > to) return self.swapViews(to, from);

            const from_size = self.state.getViewSize(from).?;
            const to_size = self.state.getViewSize(to).?;
            const to_view = try self.removeView(to, null);
            const from_view = try self.removeView(from, null);
            try self.addView(to_view, .{ .fixed = from_size }, from, false);
            try self.addView(from_view, .{ .fixed = to_size }, to, false);
        }

        /// Port of `SplitView.layout`. `layout_context` is stored and passed
        /// to every subsequent view layout callback.
        pub fn layout(self: *Self, size: usize, layout_context: ?LayoutContext) !void {
            self.layout_context = layout_context;
            const previous_hooks = self.installHooks();
            defer self.restoreHooks(previous_hooks);
            try self.state.layout(size);
        }

        /// Port of `SplitView.resizeView`.
        pub fn resizeView(self: *Self, index: usize, size: usize) !void {
            const previous_hooks = self.installHooks();
            defer self.restoreHooks(previous_hooks);
            try self.state.resizeView(index, size);
        }

        /// Port of `SplitView.distributeViewSizes`.
        pub fn distributeViewSizes(self: *Self) !void {
            const previous_hooks = self.installHooks();
            defer self.restoreHooks(previous_hooks);
            try self.state.distributeViewSizes();
        }

        /// Port of `SplitView.setViewVisible`; forwards the visibility change
        /// to the view's optional `setVisible` callback.
        pub fn setViewVisible(self: *Self, index: usize, visible: bool) !void {
            const previous_hooks = self.installHooks();
            defer self.restoreHooks(previous_hooks);
            try self.state.setViewVisible(index, visible);
        }

        fn itemFromView(view: View) ViewItem {
            return .{
                .minimum = view.minimumSize(),
                .maximum = view.maximumSize(),
                .priority = view.priority(),
                .proportional_layout = view.proportionalLayout(),
                .path_independent_layout = view.pathIndependentLayout(),
                .snap = view.snap(),
            };
        }

        fn syncItemFromView(self: *Self, index: usize) void {
            const view = self.views.items[index].view;
            const item = &self.state.view_items.items[index];
            item.minimum = view.minimumSize();
            item.maximum = view.maximumSize();
            item.priority = view.priority();
            item.proportional_layout = view.proportionalLayout();
            item.path_independent_layout = view.pathIndependentLayout();
            item.snap = view.snap();
        }

        fn indexOfBinding(self: *const Self, binding: *Binding) ?usize {
            for (self.views.items, 0..) |entry, index| {
                if (entry.binding == binding) return index;
            }
            return null;
        }

        fn releaseEntry(self: *Self, entry: Entry) void {
            entry.change_source.unlisten(entry.listener_id);
            self.allocator.destroy(entry.binding);
        }

        fn installHooks(self: *Self) HookState {
            const previous = HookState{
                .layout = self.state.layout_observer,
                .visibility = self.state.visibility_observer,
            };
            self.state.layout_observer = .{ .context = self, .notify = layoutViewsCallback };
            self.state.visibility_observer = .{ .context = self, .notify = visibilityCallback };
            return previous;
        }

        fn restoreHooks(self: *Self, previous: HookState) void {
            self.state.layout_observer = previous.layout;
            self.state.visibility_observer = previous.visibility;
        }

        fn layoutViewsCallback(context: *anyopaque, state: *SplitViewState) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            var view_offset: usize = 0;
            const count = @min(self.views.items.len, state.view_items.items.len);
            for (0..count) |index| {
                const entry = self.views.items[index];
                const size = state.view_items.items[index].size;
                entry.view.layout(size, view_offset, self.layout_context);
                view_offset +|= state.view_items.items[index].size;
            }
        }

        fn visibilityCallback(context: *anyopaque, index: usize, visible: bool) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (index >= self.views.items.len) return;
            self.views.items[index].view.setVisible(visible);
        }
    };
}
