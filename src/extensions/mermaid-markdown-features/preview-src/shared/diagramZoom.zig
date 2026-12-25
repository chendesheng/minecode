//! Terminal geometry for Mermaid pan/zoom.
//!
//! Ports the scale limits, zoom factors, center-preserving zoom and free pan
//! from `vscode/extensions/mermaid-markdown-features/preview-src/shared/diagramManager.ts`.
//! Upstream applies CSS transforms inside a wrapper; this terminal adaptation
//! keeps the same state and viewport-clipping contract in cell units because
//! the UI paints placed images on the cell grid.
//! The SVG is rasterized once by the UI image decoder at its intrinsic size;
//! zooming a placed bitmap cannot re-rasterize the vector (a terminal boundary
//! limitation recorded in `ui/src/image/decode.zig`).

const std = @import("std");

/// Upstream `minScale` / `maxScale` and button factors.
pub const min_scale: f64 = 0.5;
pub const max_scale: f64 = 10.0;
pub const zoom_in_factor: f64 = 1.25;
pub const zoom_out_factor: f64 = 0.8;

/// A terminal wheel event reports lines instead of browser pixels. Three
/// lines (one wheel notch) apply the same 1.25 factor as the zoom-in button.
pub const wheel_lines_per_step = 3.0;

/// The kitty Unicode-placeholder table addresses 297 rows and columns. A
/// zoomed image cannot occupy a larger grid, so its scale is bounded by both
/// axes in addition to the upstream maximum.
pub const terminal_grid_cells = 297;

pub const State = struct {
    scale: f64 = 1,
    /// Translation relative to the centered diagram position, in cell units.
    center_x: f64 = 0,
    center_y: f64 = 0,
};

pub const Size = struct {
    cols: usize,
    rows: usize,
};

pub const Placement = struct {
    cols: usize,
    rows: usize,
    left: f64,
    top: f64,
};

pub fn maxScale(base: Size) f64 {
    var limit: f64 = max_scale;
    if (base.cols > 0) {
        limit = @min(limit, @as(f64, @floatFromInt(terminal_grid_cells)) / @as(f64, @floatFromInt(base.cols)));
    }
    if (base.rows > 0) {
        limit = @min(limit, @as(f64, @floatFromInt(terminal_grid_cells)) / @as(f64, @floatFromInt(base.rows)));
    }
    return @max(1.0, limit);
}

/// Applies a zoom around `(x, y)` relative to the diagram container's
/// top-left. Returns false when the scale limit leaves the state unchanged.
pub fn zoomAt(
    state: *State,
    base: Size,
    container: Size,
    factor: f64,
    x: f64,
    y: f64,
) bool {
    const limit = maxScale(base);
    const next = std.math.clamp(state.scale * factor, min_scale, limit);
    if (@abs(next - state.scale) < 1e-9) return false;

    const ratio = next / state.scale;
    const container_w: f64 = @floatFromInt(container.cols);
    const base_w: f64 = @floatFromInt(base.cols);
    const base_h: f64 = @floatFromInt(base.rows);
    const old_left = (container_w - base_w * state.scale) / 2.0 + state.center_x;
    const old_top = (base_h - base_h * state.scale) / 2.0 + state.center_y;
    state.center_x = x - (x - old_left) * ratio - (container_w - base_w * next) / 2.0;
    state.center_y = y - (y - old_top) * ratio - (base_h - base_h * next) / 2.0;
    state.scale = next;
    return true;
}

pub fn zoomBy(state: *State, base: Size, container: Size, factor: f64) bool {
    return zoomAt(
        state,
        base,
        container,
        factor,
        @as(f64, @floatFromInt(container.cols)) / 2.0,
        @as(f64, @floatFromInt(base.rows)) / 2.0,
    );
}

/// Factor for a terminal wheel delta: wheel up (negative delta) zooms in.
pub fn wheelFactor(delta_y: i32) f64 {
    if (delta_y == 0) return 1;
    const notches = -@as(f64, @floatFromInt(delta_y)) / wheel_lines_per_step;
    return std.math.pow(f64, zoom_in_factor, notches);
}

pub fn pan(state: *State, dx: f64, dy: f64) void {
    state.center_x += dx;
    state.center_y += dy;
}

pub fn reset(state: *State) void {
    state.* = .{};
}

/// Integer cell geometry inside the clipped container.
pub fn placementFor(state: State, base: Size, container: Size) Placement {
    const cols = @max(1, @as(usize, @intFromFloat(@round(@as(f64, @floatFromInt(base.cols)) * state.scale))));
    const rows = @max(1, @as(usize, @intFromFloat(@round(@as(f64, @floatFromInt(base.rows)) * state.scale))));
    const container_w: f64 = @floatFromInt(container.cols);
    const base_h: f64 = @floatFromInt(base.rows);
    return .{
        .cols = @min(cols, terminal_grid_cells),
        .rows = @min(rows, terminal_grid_cells),
        .left = @round((container_w - @as(f64, @floatFromInt(cols))) / 2.0 + state.center_x),
        .top = @round((base_h - @as(f64, @floatFromInt(rows))) / 2.0 + state.center_y),
    };
}

test "diagramZoom: button zoom stays centered and resets to identity" {
    const base = Size{ .cols = 80, .rows = 20 };
    const container = Size{ .cols = 100, .rows = 20 };
    var state = State{};

    try std.testing.expect(zoomBy(&state, base, container, zoom_in_factor));
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), state.scale, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0), state.center_x, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0), state.center_y, 1e-9);
    try std.testing.expect(zoomBy(&state, base, container, zoom_out_factor));
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), state.scale, 1e-9);

    reset(&state);
    try std.testing.expectEqual(State{}, state);
    const placement = placementFor(state, base, container);
    try std.testing.expectEqual(@as(usize, 80), placement.cols);
    try std.testing.expectEqual(@as(usize, 20), placement.rows);
    try std.testing.expectEqual(@as(f64, 10), placement.left);
    try std.testing.expectEqual(@as(f64, 0), placement.top);
}

test "diagramZoom: zoom keeps the pointer anchored and clamps to scale limits" {
    const base = Size{ .cols = 80, .rows = 20 };
    const container = Size{ .cols = 100, .rows = 20 };
    var state = State{};
    const point_x: f64 = 20;
    const point_y: f64 = 5;
    const before_left = (100.0 - 80.0) / 2.0;
    const before_top = 0.0;
    try std.testing.expect(zoomAt(&state, base, container, 1.5, point_x, point_y));
    const after_left = (100.0 - 80.0 * state.scale) / 2.0 + state.center_x;
    const after_top = (20.0 - 20.0 * state.scale) / 2.0 + state.center_y;
    try std.testing.expectApproxEqAbs(point_x - (point_x - before_left) * 1.5, after_left, 1e-9);
    try std.testing.expectApproxEqAbs(point_y - (point_y - before_top) * 1.5, after_top, 1e-9);

    try std.testing.expect(zoomBy(&state, base, container, 100));
    try std.testing.expectApproxEqAbs(maxScale(base), state.scale, 1e-9);
    try std.testing.expect(!zoomBy(&state, base, container, 100));
    try std.testing.expect(zoomBy(&state, base, container, 0.0001));
    try std.testing.expectApproxEqAbs(min_scale, state.scale, 1e-9);
    try std.testing.expect(!zoomBy(&state, base, container, 0.0001));
}

test "diagramZoom: placeholder grid bounds limit large diagrams" {
    try std.testing.expectApproxEqAbs(@as(f64, 10), maxScale(.{ .cols = 20, .rows = 20 }), 1e-9);
    try std.testing.expectApproxEqAbs(297.0 / 200.0, maxScale(.{ .cols = 200, .rows = 20 }), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1), maxScale(.{ .cols = 297, .rows = 297 }), 1e-9);
    const p = placementFor(.{ .scale = 1.0 }, .{ .cols = 200, .rows = 20 }, .{ .cols = 300, .rows = 20 });
    try std.testing.expect(p.cols <= terminal_grid_cells);
    try std.testing.expect(p.rows <= terminal_grid_cells);
}

test "diagramZoom: pan moves the centered placement and wheel delta uses one-notch steps" {
    const base = Size{ .cols = 80, .rows = 20 };
    const container = Size{ .cols = 100, .rows = 20 };
    var state = State{ .scale = 2 };
    pan(&state, 3, -2);
    const placement = placementFor(state, base, container);
    try std.testing.expectEqual(@as(usize, 160), placement.cols);
    try std.testing.expectEqual(@as(usize, 40), placement.rows);
    try std.testing.expectEqual(@as(f64, -27), placement.left);
    try std.testing.expectEqual(@as(f64, -12), placement.top);
    try std.testing.expectApproxEqAbs(zoom_in_factor, wheelFactor(-3), 1e-9);
    try std.testing.expectApproxEqAbs(zoom_out_factor, wheelFactor(3), 1e-9);
    try std.testing.expectEqual(@as(f64, 1), wheelFactor(0));
}
