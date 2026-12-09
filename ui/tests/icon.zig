const std = @import("std");
const ui = @import("ui");
const testing = std.testing;

fn rootFrame(surface: *ui.Window) !*ui.Node {
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 8 },
        .height = .{ .cells = 2 },
    });
    doc.setRoot(root);
    return root;
}

test "icon: sizes from the library policy and keeps caller paint" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 8, .rows = 2 });
    defer surface.deinit();
    const root = try rootFrame(&surface);

    const plain = try ui.Icon.create(root, "Aa", .{ .background = .{ .r = 10, .g = 20, .b = 30 } });
    try testing.expectEqual(@as(f32, 2), plain.style().width.?.cells);
    try testing.expectEqual(ui.Display.inline_block, plain.computedStyle().display);
    try testing.expectEqual(@as(f32, 1), plain.style().height.?.cells);

    // A Nerd Font private-use glyph measures two cells even though libwcwidth
    // reports the ambiguous codepoint as narrow.
    const glyph = try ui.Icon.create(root, "\u{eab1}", .{ .background = .{ .r = 40, .g = 50, .b = 60 } });
    try testing.expectEqual(@as(f32, 2), glyph.style().width.?.cells);

    try surface.paintFrame();
    const grid = surface.grid();
    const first_bg = ui.cell.packColor(.{ .r = 10, .g = 20, .b = 30 });
    const second_bg = ui.cell.packColor(.{ .r = 40, .g = 50, .b = 60 });
    try testing.expectEqual(@as(u32, 'A'), grid.cluster[grid.index(0, 0)]);
    try testing.expectEqual(first_bg, grid.bg[grid.index(0, 0)]);
    try testing.expectEqual(first_bg, grid.bg[grid.index(1, 0)]);
    try testing.expectEqual(@as(u32, 0xeab1), grid.cluster[grid.index(2, 0)]);
    try testing.expectEqual(second_bg, grid.bg[grid.index(2, 0)]);
    try testing.expectEqual(second_bg, grid.bg[grid.index(3, 0)]);
}

test "icon: a plain button makes the icon clickable" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 8, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try rootFrame(&surface);

    var activations: usize = 0;
    const Action = struct {
        fn run(context: ?*anyopaque, _: *ui.MouseEvent) void {
            const count: *usize = @ptrCast(@alignCast(context.?));
            count.* += 1;
        }
    };

    const button = try doc.createElement(.button);
    try button.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .pointer = .pointer,
    });
    _ = try root.appendChild(button);
    try button.addEventListener(.{ .context = &activations, .click = Action.run });
    const icon = try ui.Icon.create(button, "\u{eab1}", .{ .background = .{ .r = 40, .g = 50, .b = 60 } });
    try testing.expectEqual(@as(f32, 2), icon.style().width.?.cells);

    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 0, .y = 0 };
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = 0, .y = 0 };
    _ = try surface.dispatchMouseAt(&down);
    _ = try surface.dispatchMouseAt(&up);
    try testing.expectEqual(@as(usize, 1), activations);
}

test "icon: display block gives the div-like box and setStyleField keeps the width" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 8, .rows = 2 });
    defer surface.deinit();
    const root = try rootFrame(&surface);

    const block = try ui.Icon.create(root, "x", .{ .display = .block });
    try testing.expectEqual(ui.Display.block, block.computedStyle().display);
    try testing.expectEqual(@as(f32, 1), block.style().width.?.cells);

    try block.setStyleField(.background, .{ .r = 9, .g = 8, .b = 7 });
    try testing.expectEqual(@as(f32, 1), block.style().width.?.cells);
}

test "icon: a flex row lays out the icon followed by bare text runs" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 32, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 32 },
        .height = .{ .cells = 2 },
    });
    doc.setRoot(root);

    const row = try doc.createElement(.div);
    try row.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 32 },
        .height = .{ .cells = 1 },
        .display = .flex,
        .align_items = .center,
        .background = .{ .r = 10, .g = 10, .b = 10 },
        .overflow = .hidden,
    });
    _ = try root.appendChild(row);

    _ = try ui.Icon.create(row, "\u{eab1}", .{ .margin = .{ .right = .{ .cells = 1 } } });
    // Two adjacent bare text runs form one anonymous flex item; its
    // max-content width must be the sum, not the widest run.
    const star = try doc.createText("\u{2605} ");
    try star.setStyle(.{ .color = .{ .r = 200, .g = 180, .b = 80 }, .white_space = .pre });
    _ = try row.appendChild(star);
    const label = try doc.createText("repo");
    try label.setStyle(.{ .color = .{ .r = 250, .g = 250, .b = 250 }, .white_space = .pre });
    _ = try row.appendChild(label);

    try surface.paintFrame();
    const line = try surface.grid().rowText(testing.allocator, 0);
    defer testing.allocator.free(line);
    try testing.expect(std.mem.indexOf(u8, line, "\u{2605}") != null);
    try testing.expect(std.mem.indexOf(u8, line, "repo") != null);
}
