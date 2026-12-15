// Port of the two-view resize path in src/vs/base/browser/ui/splitview/splitview.ts.
// Terminal cells replace CSS pixels. The workbench branches have two views,
// with an optional snapping view on either side of the sash.

const std = @import("std");
const sash = @import("../sash/sash.zig");

pub const SashState = sash.SashState;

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
