//! Native overlay widgets: ContextMenu (navigation, submenu + rounded render)
//! and modal Dialog (backdrop dim, wrapped message + rounded frame render).

const std = @import("std");
const ui = @import("ui");
const harness = @import("../harness.zig");

const submenu_items = [_]ui.ContextMenuItem{
    .{ .label = "Format Document", .accelerator = "Shift+Alt+F" },
    .{ .label = "Format Selection", .accelerator = "Ctrl+K Ctrl+F" },
    .{ .type = .separator },
    .{ .label = "Organize Imports", .accelerator = "Shift+Alt+O" },
    .{ .label = "Sort Imports" },
};

const State = struct {
    allocator: std.mem.Allocator,
    base: ui.CellGrid,
    grid: ui.CellGrid,
    surface: ui.Surface,
    menu: *ui.ContextMenu,
    dialog: *ui.Dialog,

    fn init(allocator: std.mem.Allocator) !State {
        var base = try ui.CellGrid.init(allocator, 100, 40);
        errdefer base.deinit();
        var grid = try ui.CellGrid.init(allocator, 100, 40);
        errdefer grid.deinit();

        const fg = ui.cell.packColor(.{ .r = 200, .g = 205, .b = 215 });
        const bg = ui.cell.packColor(.{ .r = 22, .g = 24, .b = 30 });
        base.fillRect(0, 0, 100, 40, .{ .fg = fg, .bg = bg });

        var items: [40]ui.ContextMenuItem = undefined;
        for (0..40) |i| {
            if (i % 8 == 4) {
                items[i] = .{ .type = .separator };
            } else if (i == 6) {
                items[i] = .{ .label = "Source Action", .type = .submenu, .submenu = &submenu_items };
            } else {
                items[i] = .{
                    .label = if (i % 2 == 0) "Go to Definition" else "Find All References",
                    .accelerator = if (i % 3 == 0) "Shift+F12" else "F12",
                    .type = if (i % 7 == 0) .checkbox else .normal,
                    .checked = (i % 14 == 0),
                };
            }
        }
        const menu = try ui.contextmenu.popup(allocator, &items, .{ .x = 12, .y = 4 }, null);
        errdefer menu.deinit();

        const dialog = try ui.Dialog.init(
            allocator,
            "Do you want to save the changes you made to workbenchWindow.zig?",
            "Your changes will be lost if you don't save them. Unsaved buffers cannot be recovered after closing the window.",
            &.{ "Save", "Don't Save", "Cancel" },
        );
        errdefer dialog.deinit();

        return .{
            .allocator = allocator,
            .base = base,
            .grid = grid,
            .surface = try ui.Surface.init(allocator, .{ .cols = 100, .rows = 40 }),
            .menu = menu,
            .dialog = dialog,
        };
    }

    fn deinit(self: *State) void {
        self.dialog.deinit();
        self.menu.deinit();
        self.surface.deinit();
        self.grid.deinit();
        self.base.deinit();
    }
};

fn contextMenuStep(state: *State, index: usize) !void {
    const caps = ui.cell_border.Capabilities{
        .version = 1,
        .features = (1 << @backingInt(ui.cell_border.Feature.pen)) |
            (1 << @backingInt(ui.cell_border.Feature.round)) |
            (1 << @backingInt(ui.cell_border.Feature.radius)) |
            (1 << @backingInt(ui.cell_border.Feature.outside)),
    };
    try state.grid.blit(&state.base, 0, 0, 100, 40);
    const down = ui.KeyEvent{ .key = .down };
    const right = ui.KeyEvent{ .key = .right };
    const left = ui.KeyEvent{ .key = .left };
    _ = state.menu.handleKey(&down);
    if (index % 4 == 0) _ = state.menu.handleKey(&right);
    if (index % 4 == 2) _ = state.menu.handleKey(&left);
    const hover = ui.MouseEvent{ .kind = .move, .x = 18, .y = 6 + (index % 15) };
    _ = state.menu.handleMouse(&hover);
    try state.menu.renderDom(state.surface.document(), true);
    state.surface.border_capabilities = caps;
    try state.surface.paintInto(&state.grid);
}

fn dialogStep(state: *State, index: usize) !void {
    const caps = ui.cell_border.Capabilities{
        .version = 1,
        .features = (1 << @backingInt(ui.cell_border.Feature.pen)) |
            (1 << @backingInt(ui.cell_border.Feature.round)) |
            (1 << @backingInt(ui.cell_border.Feature.radius)) |
            (1 << @backingInt(ui.cell_border.Feature.outside)),
    };
    try state.grid.blit(&state.base, 0, 0, 100, 40);
    if (index % 2 == 0) state.dialog.focusNext() else state.dialog.focusPrevious();
    try state.dialog.renderDom(state.surface.document(), true);
    state.surface.border_capabilities = caps;
    try state.surface.paintInto(&state.grid);
}

pub const scenario = harness.Scenario{
    .name = "overlays",
    .description = "ContextMenu navigation/rendering and modal Dialog backdrop/layout/render",
    .run = run,
};

fn run(ctx: *harness.Context) !void {
    var state = try State.init(ctx.allocator);
    defer state.deinit();
    try ctx.measure("overlays: context menu navigate and render", &state, contextMenuStep);
    try ctx.measure("overlays: modal dialog layout and render", &state, dialogStep);
}
