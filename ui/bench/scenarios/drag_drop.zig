//! Drag and drop: full DragSession lifecycle across multi-pane drop targets,
//! plus floating drag-image capture, drop-zone tinting, compositing and ANSI
//! encoding.

const std = @import("std");
const ui = @import("ui");
const harness = @import("../harness.zig");

const cols = 120;
const rows = 36;

const Session = ui.DragSession(usize, usize, usize);

const MockHost = struct {
    events: usize = 0,
    drops: usize = 0,

    pub fn dragTarget(_: *MockHost, _: usize, mouse: ui.MouseEvent) ?usize {
        if (mouse.x >= cols or mouse.y >= rows) return null;
        // 4 vertical split zones x 2 horizontal halves = 8 drop zones.
        const col_zone = mouse.x / 30;
        const row_zone = mouse.y / 18;
        return row_zone * 4 + col_zone;
    }

    pub fn dispatchDrag(self: *MockHost, event: *Session.Event) void {
        self.events += 1;
        switch (event.kind) {
            .dragstart => event.data_transfer.payload = event.source,
            .dragover => {
                event.preventDefault();
                event.data_transfer.drop_effect = if (event.mouse.mods.alt) .copy else .move;
            },
            .drop => self.drops += 1,
            else => {},
        }
    }
};

const State = struct {
    allocator: std.mem.Allocator,
    base: ui.CellGrid,
    frame: ui.CellGrid,
    prev: ui.CellGrid,

    fn init(allocator: std.mem.Allocator) !State {
        var base = try ui.CellGrid.init(allocator, cols, rows);
        errdefer base.deinit();
        var frame = try ui.CellGrid.init(allocator, cols, rows);
        errdefer frame.deinit();
        var prev = try ui.CellGrid.init(allocator, cols, rows);
        errdefer prev.deinit();

        const bg = ui.cell.packColor(.{ .r = 24, .g = 26, .b = 34 });
        const fg = ui.cell.packColor(.{ .r = 210, .g = 215, .b = 225 });
        const tab_bg = ui.cell.packColor(.{ .r = 44, .g = 50, .b = 66 });
        base.fillRect(0, 0, cols, rows, .{ .fg = fg, .bg = bg });
        base.fillRect(0, 0, cols, 1, .{ .fg = fg, .bg = tab_bg });
        for (0..rows) |r| {
            for (0..cols) |c| {
                const ch: u21 = @intCast('a' + ((c + r) % 26));
                base.putCodepoint(c, r, ch, 1, .{ .fg = fg, .bg = if (r == 0) tab_bg else bg });
            }
        }
        try frame.blit(&base, 0, 0, cols, rows);
        try prev.blit(&base, 0, 0, cols, rows);
        return .{ .allocator = allocator, .base = base, .frame = frame, .prev = prev };
    }

    fn deinit(self: *State) void {
        self.base.deinit();
        self.frame.deinit();
        self.prev.deinit();
    }
};

fn lifecycleStep(_: *State, index: usize) !void {
    var session: Session = .{};
    var host = MockHost{};
    const start_x = 4 + (index % 10);
    session.arm(index, .{ .kind = .down, .x = start_x, .y = 0, .button = .left });

    for (0..40) |step_i| {
        const x = (start_x + step_i * 3) % cols;
        const y = (step_i * 2) % rows;
        _ = session.handleMouse(&host, .{
            .kind = .move,
            .x = x,
            .y = y,
            .button = .left,
            .mods = .{ .alt = step_i % 5 == 0 },
        });
    }
    const dropped = session.handleMouse(&host, .{
        .kind = .up,
        .x = 65,
        .y = 20,
        .button = .left,
    });
    if (!dropped or host.drops != 1) return error.DragDropFailed;
}

fn visualStep(state: *State, index: usize) !void {
    var session: Session = .{};
    var host = MockHost{};
    const tab_x = (index * 7) % (cols - 20);
    session.arm(1, .{ .kind = .down, .x = tab_x, .y = 0, .button = .left });
    const image = try state.base.captureRow(state.allocator, tab_x, 0, 18);
    session.data_transfer.setDragImageFromGrid(image, 2, 0);
    defer session.cancel(&host);

    const drop_tint = ui.Color{ .r = 80, .g = 120, .b = 200 };
    const defaults = ui.cell.PaintStyle{
        .fg = ui.cell.packColor(.{ .r = 210, .g = 215, .b = 225 }),
        .bg = ui.cell.packColor(.{ .r = 24, .g = 26, .b = 34 }),
    };

    for (0..10) |step_i| {
        const x = (10 + index * 3 + step_i * 9) % cols;
        const y = (4 + step_i * 3) % rows;
        _ = session.handleMouse(&host, .{ .kind = .move, .x = x, .y = y, .button = .left });

        try state.frame.blit(&state.base, 0, 0, cols, rows);
        const zone_x: f64 = @floatFromInt((x / 30) * 30);
        const zone_y: f64 = @floatFromInt((y / 18) * 18);
        state.frame.tintRect(ui.Rect.fromFloats(zone_x, zone_y, 30, 18), drop_tint, 0.35, defaults);
        try session.paintImage(&state.frame, true);

        const encoded = try ui.ansi.encode(state.allocator, &state.prev, &state.frame, .{});
        state.allocator.free(encoded);
        try state.prev.blit(&state.frame, 0, 0, cols, rows);
    }
}

pub const scenario = harness.Scenario{
    .name = "drag_drop",
    .description = "DragSession target transitions plus drag-image capture, tinting and compositing",
    .run = run,
};

fn run(ctx: *harness.Context) !void {
    var state = try State.init(ctx.allocator);
    defer state.deinit();
    try ctx.measure("drag_drop: arm, move over targets and drop", &state, lifecycleStep);
    try ctx.measure("drag_drop: capture image, tint target and paint", &state, visualStep);
}
