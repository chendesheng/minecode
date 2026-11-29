//! ScrollView widget: vertical wheel scrolling over 200 rows and two-axis
//! scroll + viewport resize + repaint.

const std = @import("std");
const ui = @import("ui");
const harness = @import("../harness.zig");
const fixtures = @import("../fixtures.zig");

const content_rows = 200;

const VerticalState = struct {
    allocator: std.mem.Allocator,
    surface: *ui.Surface,
    view: *ui.ScrollView,

    fn init(allocator: std.mem.Allocator) !VerticalState {
        const surface = try allocator.create(ui.Surface);
        errdefer allocator.destroy(surface);
        surface.* = try ui.Surface.init(allocator, .{ .cols = 100, .rows = 40 });
        errdefer surface.deinit();

        const view = try allocator.create(ui.ScrollView);
        errdefer allocator.destroy(view);

        const doc = surface.document();
        const root = try fixtures.fullScreenRoot(doc);
        try view.init(doc, root, .{
            .left = 2,
            .top = 1,
            .width = 96,
            .height = 38,
            .content_height = content_rows,
            .scrollbar = true,
            .background = .{ .r = 18, .g = 20, .b = 26 },
        });

        var buf: [96]u8 = undefined;
        for (0..content_rows) |index| {
            const text = fixtures.lineText(&buf, index);
            _ = try fixtures.row(doc, view.contentNode(), index, .{
                .x = 0,
                .y = index,
                .w = 95,
                .h = 1,
            }, text, fixtures.rowBackground(index), .pre);
        }

        return .{ .allocator = allocator, .surface = surface, .view = view };
    }

    fn deinit(self: *VerticalState) void {
        self.surface.deinit();
        self.allocator.destroy(self.view);
        self.allocator.destroy(self.surface);
    }
};

fn verticalWheelStep(state: *VerticalState, index: usize) !void {
    const doc = state.surface.document();
    const down = (index / 20) % 2 == 0;
    var wheel = ui.MouseEvent{
        .kind = .wheel,
        .x = 10,
        .y = 10,
        .delta_y = if (down) 3 else -3,
    };
    const target = (try state.surface.elementFromPoint(10, 10)) orelse state.view.rootNode();
    doc.dispatchMouse(target, &wheel);
    try state.surface.paintFrame();
}

const TwoAxisState = struct {
    allocator: std.mem.Allocator,
    surface: *ui.Surface,
    view: *ui.ScrollView,

    fn init(allocator: std.mem.Allocator) !TwoAxisState {
        const surface = try allocator.create(ui.Surface);
        errdefer allocator.destroy(surface);
        surface.* = try ui.Surface.init(allocator, .{ .cols = 100, .rows = 40 });
        errdefer surface.deinit();

        const view = try allocator.create(ui.ScrollView);
        errdefer allocator.destroy(view);

        const doc = surface.document();
        const root = try fixtures.fullScreenRoot(doc);
        try view.init(doc, root, .{
            .left = 0,
            .top = 0,
            .width = 80,
            .height = 24,
            .content_width = 160,
            .content_height = content_rows,
            .scrollbar = true,
            .horizontal_scrollbar = true,
            .background = .{ .r = 16, .g = 18, .b = 24 },
        });

        var buf: [160]u8 = undefined;
        for (0..content_rows) |index| {
            const text = fixtures.lineText(&buf, index);
            _ = try fixtures.row(doc, view.contentNode(), index, .{
                .x = 0,
                .y = index,
                .w = 160,
                .h = 1,
            }, text, fixtures.rowBackground(index), .pre);
        }

        return .{ .allocator = allocator, .surface = surface, .view = view };
    }

    fn deinit(self: *TwoAxisState) void {
        self.surface.deinit();
        self.allocator.destroy(self.view);
        self.allocator.destroy(self.surface);
    }
};

fn twoAxisStep(state: *TwoAxisState, index: usize) !void {
    const dir: i32 = if ((index / 10) % 2 == 0) 1 else -1;
    _ = state.view.scrollBy(dir * 3);
    _ = state.view.scrollByX(dir * 4);
    if (index % 5 == 0) {
        const w: usize = if ((index / 5) % 2 == 0) 90 else 76;
        const h: usize = if ((index / 5) % 2 == 0) 30 else 22;
        state.view.setViewportRect(0, 0, w, h);
    }
    try state.surface.paintFrame();
}

pub const scenario = harness.Scenario{
    .name = "scroll_view",
    .description = "ScrollView vertical wheel scrolling and two-axis scroll/resize/paint",
    .run = run,
};

fn run(ctx: *harness.Context) !void {
    var vertical = try VerticalState.init(ctx.allocator);
    defer vertical.deinit();
    try vertical.surface.paintFrame();
    try ctx.measure("scroll_view: vertical wheel and paint", &vertical, verticalWheelStep);

    var two_axis = try TwoAxisState.init(ctx.allocator);
    defer two_axis.deinit();
    try two_axis.surface.paintFrame();
    try ctx.measure("scroll_view: two-axis scroll, resize and paint", &two_axis, twoAxisStep);
}
