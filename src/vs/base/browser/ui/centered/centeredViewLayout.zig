// Port of `src/vs/base/browser/ui/centered/centeredViewLayout.ts`.
//
// `CenteredViewLayout` keeps the centered editor state, the three-view
// `SplitViewState` (left margin, editor view and right margin), its drag and
// reset behavior, and the state ratios upstream stores in `profileMemento`.
// The terminal uses whole cells: layout widths and the 60 px margin minimum
// are rounded to columns (the repository's 17 px column scale maps 60 px to
// four columns). Sash nodes and pointer capture are provided by the terminal
// `SashContainer`; the upstream DOM containers, CSS transition and scrolling
// stay at the browser boundary. `attachSashes` is the terminal counterpart of
// constructing the SplitView with its container and sash children. The
// `centeredLayoutFixedWidth` editor option is not registered by the Zig
// workbench yet; the widget's `setFixedWidth` contract is ported and tested.

const std = @import("std");
const ui = @import("ui");
const splitview = @import("../splitview/splitview.zig");
const sash = @import("../sash/sash.zig");

const Allocator = std.mem.Allocator;

/// Port of `CenteredViewState`.
pub const CenteredViewState = struct {
    target_width: usize = 900,
    left_margin_ratio: f64 = 0.1909,
    right_margin_ratio: f64 = 0.1909,
};

pub const default_state: CenteredViewState = .{};

/// `createEmptyView` uses `minimumSize: 60` in browser pixels. At the
/// terminal's 17 px column scale this is four cells.
pub const margin_minimum_width: usize = 4;

/// The view wrapped by the centered layout, mirroring the shape of upstream's
/// `IView` and the `toSplitViewView` adapter (width, height, top, left).
pub const View = struct {
    context: *anyopaque,
    get_minimum_width: *const fn (context: *anyopaque) usize,
    get_maximum_width: *const fn (context: *anyopaque) usize,
    layout: *const fn (context: *anyopaque, width: usize, height: f64, top: f64, left: f64) void,
};

pub const Sash = enum(u8) {
    left = 0,
    right = 1,
};

pub const LayoutPosition = struct {
    width: usize = 0,
    height: f64 = 0,
    top: f64 = 0,
    left: f64 = 0,
};

pub const CenteredViewLayout = struct {
    allocator: Allocator,
    view: View,
    state: CenteredViewState = default_state,
    centered_layout_fixed_width: bool = false,
    split_view: ?splitview.SplitViewState = null,
    last_layout_position: LayoutPosition = .{},
    did_layout: bool = false,
    sashes: sash.SashContainer(Sash) = .{},
    sash_parent: ?*ui.Node = null,
    active_sash_index: ?usize = null,
    /// Port of `CenteredViewLayout.boundarySashes`. The terminal SplitView
    /// has no orthogonal corner sashes; the contract is retained and forwarded
    /// by EditorPart.setBoundarySashes.
    boundary_sashes: sash.IBoundarySashes = .{},

    pub fn init(allocator: Allocator, view: View, state: ?CenteredViewState) CenteredViewLayout {
        return .{
            .allocator = allocator,
            .view = view,
            .state = state orelse default_state,
        };
    }

    pub fn deinit(self: *CenteredViewLayout) void {
        self.sashes.deinit(self.allocator);
        if (self.split_view) |*split| split.deinit();
        self.split_view = null;
    }

    /// Terminal adaptation of the constructor's container: sashes become
    /// children of the editor part's grid container. They are created lazily
    /// by `layoutSashes`.
    pub fn attachSashes(self: *CenteredViewLayout, parent: *ui.Node) void {
        if (self.sash_parent == parent) return;
        self.clearSashes();
        self.sash_parent = parent;
        if (self.split_view) |*split| self.layoutSashes(split) catch {};
    }

    pub fn isActive(self: *const CenteredViewLayout) bool {
        return self.split_view != null;
    }

    pub fn minimumWidth(self: *const CenteredViewLayout) usize {
        if (self.split_view) |*split| return split.minimumSize();
        return self.view.get_minimum_width(self.view.context);
    }

    pub fn maximumWidth(self: *const CenteredViewLayout) usize {
        if (self.split_view) |*split| return split.maximumSize();
        return self.view.get_maximum_width(self.view.context);
    }

    /// Port of `CenteredViewLayout.layout`.
    pub fn layout(self: *CenteredViewLayout, width: f64, height: f64, top: f64, left: f64) !void {
        self.last_layout_position = .{
            .width = ui.cell.snap(width),
            .height = height,
            .top = top,
            .left = left,
        };
        if (self.split_view) |*split| {
            self.syncViewConstraints(split);
            try split.layout(self.last_layout_position.width);
            if (!self.did_layout or self.centered_layout_fixed_width) try self.resizeSplitViews();
        } else {
            self.clearSashes();
            self.view.layout(self.view.context, self.last_layout_position.width, height, top, left);
        }
        self.did_layout = true;
    }

    /// Port of `CenteredViewLayout.resizeSplitViews`.
    fn resizeSplitViews(self: *CenteredViewLayout) !void {
        const split = &(self.split_view orelse return);
        const width = self.last_layout_position.width;

        if (self.centered_layout_fixed_width) {
            const center_view_width = @min(width, self.state.target_width);
            const margin_width_float: f64 = @as(f64, @floatFromInt(width - center_view_width)) / 2.0;
            try split.resizeView(0, roundedSize(@floor(margin_width_float)));
            try split.resizeView(1, center_view_width);
            try split.resizeView(2, roundedSize(@ceil(margin_width_float)));
        } else {
            const left_margin = self.state.left_margin_ratio * @as(f64, @floatFromInt(width));
            const right_margin = self.state.right_margin_ratio * @as(f64, @floatFromInt(width));
            const center = @as(f64, @floatFromInt(width)) - left_margin - right_margin;
            try split.resizeView(0, roundedSize(left_margin));
            try split.resizeView(1, roundedSize(center));
            try split.resizeView(2, roundedSize(right_margin));
        }
    }

    fn roundedSize(value: f64) usize {
        if (!(value > 0)) return 0;
        if (value >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) return std.math.maxInt(usize);
        return @intFromFloat(@round(value));
    }

    /// Port of `CenteredViewLayout.updateState`.
    fn updateState(self: *CenteredViewLayout) void {
        const split = &(self.split_view orelse return);
        const width = self.last_layout_position.width;
        if (width == 0) return;
        self.state.target_width = split.getViewSize(1) orelse return;
        self.state.left_margin_ratio = @as(f64, @floatFromInt(split.getViewSize(0) orelse return)) /
            @as(f64, @floatFromInt(width));
        self.state.right_margin_ratio = @as(f64, @floatFromInt(split.getViewSize(2) orelse return)) /
            @as(f64, @floatFromInt(width));
    }

    /// Port of `CenteredViewLayout.setFixedWidth`.
    pub fn setFixedWidth(self: *CenteredViewLayout, option: bool) !void {
        self.centered_layout_fixed_width = option;
        if (self.split_view != null) {
            self.updateState();
            try self.resizeSplitViews();
        }
    }

    /// Port of `CenteredViewLayout.styles`'s state effect. The terminal editor
    /// part paints the `editorPane.background` itself, so there are no
    /// separate margin nodes whose background needs repainting.
    pub fn isDefault(self: *const CenteredViewLayout, state: CenteredViewState) bool {
        if (self.centered_layout_fixed_width) {
            return state.target_width == default_state.target_width;
        }
        return state.left_margin_ratio == default_state.left_margin_ratio and
            state.right_margin_ratio == default_state.right_margin_ratio;
    }

    /// Port of `CenteredViewLayout.activate`.
    pub fn activate(self: *CenteredViewLayout, active: bool) !void {
        if (active == self.isActive()) return;
        if (active) {
            self.split_view = splitview.SplitViewState.init(self.allocator);
            errdefer {
                self.split_view.?.deinit();
                self.split_view = null;
            }
            const split = &self.split_view.?;
            split.inverse_alt_behavior = true;
            split.layout_observer = .{ .context = self, .notify = onSplitLayout };
            try split.layout(self.last_layout_position.width);

            const margin = splitview.ViewItem{
                .minimum = margin_minimum_width,
                .maximum = std.math.maxInt(usize),
            };
            try split.addView(margin, .distribute, 0, false);
            try split.addView(splitview.ViewItem{
                .minimum = self.view.get_minimum_width(self.view.context),
                .maximum = self.view.get_maximum_width(self.view.context),
            }, .distribute, 1, false);
            try split.addView(margin, .distribute, 2, false);
            try self.resizeSplitViews();
        } else {
            if (self.split_view) |*split| split.deinit();
            self.split_view = null;
            self.active_sash_index = null;
            self.clearSashes();
            self.view.layout(
                self.view.context,
                self.last_layout_position.width,
                self.last_layout_position.height,
                self.last_layout_position.top,
                self.last_layout_position.left,
            );
        }
    }

    fn syncViewConstraints(self: *CenteredViewLayout, split: *splitview.SplitViewState) void {
        if (split.view_items.items.len != 3) return;
        split.view_items.items[1].minimum = self.view.get_minimum_width(self.view.context);
        split.view_items.items[1].maximum = self.view.get_maximum_width(self.view.context);
    }

    fn onSplitLayout(context: *anyopaque, split: *splitview.SplitViewState) anyerror!void {
        const self: *CenteredViewLayout = @ptrCast(@alignCast(context));
        self.layoutFromSplit(split);
    }

    fn layoutFromSplit(self: *CenteredViewLayout, split: *const splitview.SplitViewState) void {
        const offset = split.getViewOffset(1) orelse return;
        const size = split.getViewSize(1) orelse return;
        self.view.layout(
            self.view.context,
            size,
            self.last_layout_position.height,
            self.last_layout_position.top,
            self.last_layout_position.left + @as(f64, @floatFromInt(offset)),
        );
        self.layoutSashes(split) catch {};
    }

    fn layoutSashes(self: *CenteredViewLayout, split: *const splitview.SplitViewState) !void {
        const parent = self.sash_parent orelse {
            self.sashes.cancel();
            return;
        };
        self.sashes.beginLayout(self, onSashMouse);
        defer self.sashes.endLayout();

        const width = self.last_layout_position.width;
        const height = @max(@as(usize, 1), ui.cell.snap(self.last_layout_position.height));
        if (width < 2) return;
        const left_size = split.getViewSize(0) orelse return;
        const center_size = split.getViewSize(1) orelse return;
        const seams = [_]usize{ left_size, left_size + center_size };
        for (seams, 0..) |seam, index| {
            const x = if (seam == 0) 0 else seam - 1;
            const sash_width = @min(@as(usize, 2), width -| x);
            if (sash_width == 0) continue;
            try self.sashes.layout(
                self.allocator,
                parent,
                @fromBackingInt(@intCast(index)),
                ui.Rect.fromFloats(@floatFromInt(x), 0, @floatFromInt(sash_width), @floatFromInt(height)),
                .vertical,
                split.sashStateAt(index) orelse .disabled,
            );
        }
    }

    fn clearSashes(self: *CenteredViewLayout) void {
        self.sashes.cancel();
        self.sashes.beginLayout(self, onSashMouse);
        self.sashes.endLayout();
    }

    fn onSashMouse(context: *anyopaque, edge: Sash, event: *ui.MouseEvent) void {
        const self: *CenteredViewLayout = @ptrCast(@alignCast(context));
        const index: usize = @backingInt(edge);
        switch (event.kind) {
            .dblclick => self.resetSash(edge) catch {},
            .down => if (event.button == .left) self.beginSashDrag(edge, event.x, event.mods.alt) catch {},
            .cancel => {
                if (self.active_sash_index == index) self.endSashDrag() catch {};
            },
            .move, .up => {
                if (self.active_sash_index != index) return;
                self.updateSashDrag(event.x, event.mods.alt) catch {};
                if (event.kind == .up) self.endSashDrag() catch {};
            },
            else => {},
        }
    }

    /// Port of the SplitView sash start used by the centered margins.
    pub fn beginSashDrag(self: *CenteredViewLayout, edge: Sash, start: usize, alt: bool) !void {
        const split = &(self.split_view orelse return error.CenteredViewInactive);
        self.syncViewConstraints(split);
        try split.startSashDrag(@backingInt(edge), start, alt);
        self.active_sash_index = @backingInt(edge);
    }

    /// Port of the SplitView sash change used by the centered margins.
    pub fn updateSashDrag(self: *CenteredViewLayout, current: usize, alt: bool) !void {
        const split = &(self.split_view orelse return error.CenteredViewInactive);
        try split.changeSashDrag(current, alt);
    }

    /// Port of the SplitView sash end used by the centered margins. The
    /// upstream `onDidSashChange` handler updates the persisted ratios here.
    pub fn endSashDrag(self: *CenteredViewLayout) !void {
        const split = &(self.split_view orelse return);
        _ = try split.endSashDrag();
        self.active_sash_index = null;
        self.updateState();
    }

    /// Port of the `onDidSashReset` handler: double-clicking a sash restores
    /// the default centered view state and resizes all three views.
    pub fn resetSash(self: *CenteredViewLayout, edge: Sash) !void {
        _ = edge;
        if (self.split_view == null) return;
        self.state = default_state;
        try self.resizeSplitViews();
    }

    /// Cancel a pointer drag that was interrupted by another editor action.
    pub fn cancelSashDrag(self: *CenteredViewLayout) void {
        if (self.split_view) |*split| {
            if (split.sashDragIndex() != null) {
                split.cancelSashDrag();
                self.updateState();
            }
        }
        self.active_sash_index = null;
        self.sashes.cancel();
    }

    pub fn isSashHighlighted(self: *const CenteredViewLayout, edge: Sash) bool {
        if (self.active_sash_index == @backingInt(edge)) return true;
        if (self.sashes.active == edge or self.sashes.hovered == edge) return true;
        return false;
    }
};
