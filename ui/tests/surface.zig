const std = @import("std");
const ui = @import("ui");
const cell = ui.cell;
const dom = ui.dom;
const paint = ui.paint;
const style = ui.style;
const Pointer = ui.Pointer;
const Surface = ui.Window;

test "Surface: pointer capture precedes a modal backdrop and release cannot click through" {
    var window = try Surface.init(std.testing.allocator, .{ .cols = 8, .rows = 3 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const button = try doc.createElement(.button);
    try button.setStyle(.{ .width = .{ .cells = 4 }, .height = .{ .cells = 1 }, .pointer = .pointer });
    _ = try root.appendChild(button);
    var clicks: usize = 0;
    const Listener = struct {
        fn click(ctx: ?*anyopaque, _: *ui.MouseEvent) void {
            const count: *usize = @ptrCast(@alignCast(ctx.?));
            count.* += 1;
        }
        fn paintLayer(_: *anyopaque, _: Surface.OverlayTarget) !void {}
    };
    try button.addEventListener(.{ .context = &clicks, .click = Listener.click });
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 1, .y = 0 };
    _ = try window.dispatchMouseAt(&down);
    try std.testing.expectEqual(button, down.target.?);
    const layer = try window.addOverlay(.{ .context = &clicks, .paint = Listener.paintLayer, .z_index = 10, .modal = true });
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = 1, .y = 0 };
    _ = try window.dispatchMouseAt(&up);
    try std.testing.expectEqual(root, up.target.?);
    try std.testing.expectEqual(0, clicks);
    try button.setPointerCapture();
    var move = ui.MouseEvent{ .kind = .move, .x = 7, .y = 2 };
    _ = try window.dispatchMouseAt(&move);
    try std.testing.expectEqual(button, move.target.?);
    _ = try window.dispatchMouseAt(&up);
    try std.testing.expect(!button.hasPointerCapture());
    move.x = 1;
    move.y = 0;
    _ = try window.dispatchMouseAt(&move);
    try std.testing.expectEqual(root, move.target.?);
    try std.testing.expectEqual(Pointer.default, window.pointer);
    window.removeOverlay(layer);
    _ = try window.dispatchMouseAt(&move);
    try std.testing.expectEqual(button, move.target.?);
    try std.testing.expectEqual(Pointer.pointer, window.pointer);
    _ = try window.dispatchMouseAt(&down);
    _ = try window.dispatchMouseAt(&up);
    try std.testing.expectEqual(1, clicks);
}

test "Surface: cancellation targets capture before leave and never clicks" {
    var window = try Surface.init(std.testing.allocator, .{ .cols = 8, .rows = 3 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const button = try doc.createElement(.button);
    try button.setStyle(.{ .width = .{ .cells = 4 }, .height = .{ .cells = 1 } });
    _ = try root.appendChild(button);

    const Log = struct {
        order: usize = 0,
        remove: bool = false,
        fn record(ctx: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.order *= 10;
            if (event.kind == .cancel) {
                event.preventDefault();
                if (event.is_trusted and !event.default_prevented) self.order += 1;
                if (self.remove) {
                    const node = event.target.?;
                    node.parent.?.removeChild(node).release();
                }
            } else if (event.boundary == .out) {
                self.order += 2;
            } else if (event.boundary == .leave) {
                self.order += 3;
            }
        }
    };
    var log = Log{};
    try button.addEventListener(.{ .context = &log, .pointer_cancel = Log.record, .mouse_out = Log.record, .mouse_leave = Log.record, .click = Log.record });
    var move = ui.MouseEvent{ .kind = .move, .x = 1 };
    _ = try window.dispatchMouseAt(&move);
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 1 };
    _ = try window.dispatchMouseAt(&down);
    try button.setPointerCapture();
    try std.testing.expect(window.cancelPointer());
    try std.testing.expect(!window.cancelPointer());
    try std.testing.expect(!button.hasPointerCapture());
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = 1 };
    _ = try window.dispatchMouseAt(&up);
    try std.testing.expectEqual(123, log.order);

    log.remove = true;
    try button.setPointerCapture();
    try std.testing.expect(window.cancelPointer());
    try std.testing.expectEqual(1231, log.order);
    try std.testing.expect(doc.pointer_capture == null);
}

test "Surface: resize replaces the frame and re-solves layout" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 4, .rows = 2 });
    defer surface.deinit();

    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("x"));

    var first: std.Io.Writer.Allocating = .init(allocator);
    defer first.deinit();
    try surface.render(&first.writer, .{});
    try std.testing.expectEqual(@as(usize, 4), surface.grid().cols);
    try std.testing.expectEqual(@as(usize, 2), surface.grid().rows);
    try std.testing.expectEqual(@as(f64, 4), root.boundingRect().w.toFloat());
    try std.testing.expect(!surface.first_frame);

    // Same size is a no-op.
    try surface.resize(4, 2);
    try std.testing.expectEqual(@as(usize, 4), doc.cols);

    try surface.resize(8, 3);
    try std.testing.expectEqual(@as(usize, 8), doc.cols);
    try std.testing.expectEqual(@as(usize, 3), doc.rows);
    try std.testing.expectEqual(@as(usize, 8), surface.grid().cols);
    try std.testing.expectEqual(@as(usize, 3), surface.grid().rows);
    try std.testing.expect(surface.first_frame);

    var second: std.Io.Writer.Allocating = .init(allocator);
    defer second.deinit();
    try surface.render(&second.writer, .{});
    try std.testing.expect(std.mem.startsWith(u8, second.written(), "\x1b[2J\x1b[H"));
    try std.testing.expectEqual(@as(f64, 8), root.boundingRect().w.toFloat());
    try std.testing.expectEqual(@as(f64, 3), root.boundingRect().h.toFloat());

    const row = try surface.grid().rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("x", row);
}

test "Surface: text, diff and resize-free redraw" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 8, .rows = 2 });
    defer surface.deinit();

    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("hello"));

    var first: std.Io.Writer.Allocating = .init(allocator);
    defer first.deinit();
    try surface.render(&first.writer, .{});
    try std.testing.expect(std.mem.indexOf(u8, first.written(), "hello") != null);

    const row = try surface.grid().rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("hello", row);

    var second: std.Io.Writer.Allocating = .init(allocator);
    defer second.deinit();
    try surface.render(&second.writer, .{});
    try std.testing.expectEqual(@as(usize, 0), second.written().len);
}

test "Surface: invalidate repaints a frame the terminal lost" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 8, .rows = 2 });
    defer surface.deinit();

    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("hello"));

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try surface.render(&out.writer, .{ .synchronized = false });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "hello") != null);

    // A steady frame writes nothing because it diffs against the previous
    // grid, which is the state a terminal suspend/resume loses.
    out.clearRetainingCapacity();
    try surface.render(&out.writer, .{ .synchronized = false });
    try std.testing.expectEqual(@as(usize, 0), out.written().len);

    // The host cleared the screen while the process was stopped, so the next
    // frame must encode every cell instead of diffing.
    surface.frame().invalidate();
    out.clearRetainingCapacity();
    try surface.render(&out.writer, .{ .synchronized = false });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "hello") != null);
}

test "Surface: host overlay paints into the frame and clears on the next render" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 8, .rows = 2 });
    defer surface.deinit();

    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("base"));

    const OverlayPaint = struct {
        fn paint(_: ?*anyopaque, grid: *cell.CellGrid) void {
            grid.putCodepoint(0, 1, 'o', 1, .{});
            grid.putCodepoint(1, 1, 'v', 1, .{});
        }
    };

    var first: std.Io.Writer.Allocating = .init(allocator);
    defer first.deinit();
    try surface.renderWithOverlay(&first.writer, .{}, .{ .paint = OverlayPaint.paint });

    const with_overlay = try surface.grid().rowText(allocator, 1);
    defer allocator.free(with_overlay);
    try std.testing.expectEqualStrings("ov", with_overlay);

    var second: std.Io.Writer.Allocating = .init(allocator);
    defer second.deinit();
    try surface.render(&second.writer, .{});

    const without_overlay = try surface.grid().rowText(allocator, 1);
    defer allocator.free(without_overlay);
    try std.testing.expectEqualStrings("", without_overlay);
}

test "Surface: registered overlay layers paint in z-index order and unregister cleanly" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 6, .rows = 1 });
    defer surface.deinit();

    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("base"));

    const Layer = struct {
        ch: u21,
        fn paint(context: *anyopaque, target: Surface.OverlayTarget) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            target.grid.putCodepoint(0, 0, self.ch, 1, .{});
        }
    };

    var high = Layer{ .ch = 'H' };
    var low = Layer{ .ch = 'L' };
    var tied = Layer{ .ch = 'T' };

    try std.testing.expect(!surface.hasModalOverlay());
    const reg_high = try surface.addOverlay(.{ .context = &high, .paint = Layer.paint, .z_index = 200, .modal = true });
    const reg_low = try surface.addOverlay(.{ .context = &low, .paint = Layer.paint, .z_index = 100, .modal = true });
    const reg_tied = try surface.addOverlay(.{ .context = &tied, .paint = Layer.paint, .z_index = 100 });

    try surface.paintFrame();
    const first = try surface.grid().rowText(allocator, 0);
    defer allocator.free(first);
    try std.testing.expectEqualStrings("Hase", first);

    try std.testing.expect(surface.hasModalOverlay());
    surface.removeOverlay(reg_high);
    try std.testing.expect(surface.hasModalOverlay());
    try surface.paintFrame();
    const second = try surface.grid().rowText(allocator, 0);
    defer allocator.free(second);
    // Equal z_index preserves FIFO registration order, so `tied` paints over `low`.
    try std.testing.expectEqualStrings("Tase", second);

    surface.removeOverlay(reg_low);
    try std.testing.expect(!surface.hasModalOverlay());
    surface.removeOverlay(reg_tied);
    try surface.paintFrame();
    const third = try surface.grid().rowText(allocator, 0);
    defer allocator.free(third);
    try std.testing.expectEqualStrings("base", third);
}

test "Surface: text and style mutations repaint" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 8, .rows = 2 });
    defer surface.deinit();

    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const text = try doc.createText("a");
    const red = style.Color{ .r = 255, .g = 0, .b = 0 };
    const blue = style.Color{ .r = 0, .g = 0, .b = 255 };
    try text.setStyle(.{ .color = red });
    _ = try root.appendChild(text);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try surface.render(&out.writer, .{});

    const first_row = try surface.grid().rowText(allocator, 0);
    defer allocator.free(first_row);
    try std.testing.expectEqualStrings("a", first_row);
    try std.testing.expectEqual(cell.packColor(red), surface.grid().fg[surface.grid().index(0, 0)]);

    try text.setTextContent("b");
    try surface.render(&out.writer, .{});
    const second_row = try surface.grid().rowText(allocator, 0);
    defer allocator.free(second_row);
    try std.testing.expectEqualStrings("b", second_row);

    try text.setStyle(.{ .color = blue });
    try surface.render(&out.writer, .{});
    try std.testing.expectEqual(cell.packColor(blue), surface.grid().fg[surface.grid().index(0, 0)]);
}

test "Surface: elementFromPoint hits the topmost box and retargets text" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 10, .rows = 4 });
    defer surface.deinit();

    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .overflow = .hidden,
    });
    doc.setRoot(root);

    const under = try doc.createElement(.div);
    try under.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 6 },
        .height = .{ .cells = 1 },
    });
    _ = try under.appendChild(try doc.createText("under"));
    _ = try root.appendChild(under);

    const over = try doc.createElement(.div);
    try over.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 6 },
        .height = .{ .cells = 1 },
    });
    _ = try over.appendChild(try doc.createText("over"));
    _ = try root.appendChild(over);

    // No render needed: hit testing solves the pending layout itself.
    try std.testing.expectEqual(over, (try surface.elementFromPoint(2, 0)).?);
    try std.testing.expectEqual(over, (try surface.elementFromPoint(0, 0)).?);
    // Outside both children the root covers the viewport.
    try std.testing.expectEqual(root, (try surface.elementFromPoint(8, 2)).?);
    try std.testing.expectEqual(@as(?*dom.Node, null), try surface.elementFromPoint(20, 20));
}

test "Surface: elementFromPoint clips and lets visible overflow through" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 12, .rows = 4 });
    defer surface.deinit();

    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .overflow = .hidden,
    });
    doc.setRoot(root);

    const under = try doc.createElement(.div);
    try under.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 3 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
    });
    _ = try root.appendChild(under);

    const clipping = try doc.createElement(.div);
    try clipping.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    });
    const spill = try doc.createElement(.div);
    try spill.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 5 },
        .height = .{ .cells = 1 },
    });
    _ = try clipping.appendChild(spill);
    _ = try root.appendChild(clipping);

    // The spill reaches the row but is clipped by its parent, so the sibling
    // under that part of the row wins.
    try std.testing.expectEqual(under, (try surface.elementFromPoint(4, 0)).?);
    // The visible part of the spill still hits the spill itself.
    try std.testing.expectEqual(spill, (try surface.elementFromPoint(2, 0)).?);

    // A non-clipping parent lets the pointer reach a child outside its rect.
    try clipping.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .overflow = .visible,
    });
    try std.testing.expectEqual(spill, (try surface.elementFromPoint(5, 0)).?);
}

test "Surface: cell borders paint edges and fall back to glyphs" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{
        .cols = 6,
        .rows = 3,
        .cell_borders = true,
    });
    defer surface.deinit();

    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .border = style.EdgeDecl.all(1),
        .border_color = .{ .r = 9, .g = 8, .b = 7 },
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("abc"));

    try surface.paintFrame();
    const grid = surface.grid();
    // The border contributes no layout cells, so the text starts at the edge.
    try std.testing.expectEqual(@as(u32, 'a'), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, 'c'), grid.cluster[2]);
    const set = grid.borderSetAt(0, 0);
    try std.testing.expect(set.count > 0);
    try std.testing.expect(grid.borderIdAt(2, 0) != 0);

    // Disabling the protocol puts the glyph fallback back into the layout.
    surface.setCellBorders(false);
    try std.testing.expect(!surface.cellBorders());
    try surface.paintFrame();
    try std.testing.expectEqual(@as(u32, '┌'), surface.grid().cluster[0]);
    try std.testing.expectEqual(@as(u32, 0), surface.grid().borderIdAt(0, 0));
}

test "Surface: cell-border render uses the pen and drops box glyphs" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{
        .cols = 6,
        .rows = 3,
        .cell_borders = true,
    });
    defer surface.deinit();

    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .border = style.EdgeDecl.all(1),
        .border_color = .{ .r = 0x7a, .g = 0xa2, .b = 0xf7 },
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("abc"));

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try surface.render(&out.writer, .{ .synchronized = false });
    const rendered = out.written();
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\x1bP1+bcell-border;pen;") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "7aa2f7") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "┌") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "a") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "c") != null);

    // The fallback path still reserves cells and writes glyphs.
    var fallback = try Surface.init(allocator, .{ .cols = 6, .rows = 3 });
    defer fallback.deinit();
    const fallback_doc = fallback.document();
    const fallback_root = try fallback_doc.createElement(.div);
    try fallback_root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .border = style.EdgeDecl.all(1),
    });
    fallback_doc.setRoot(fallback_root);
    _ = try fallback_root.appendChild(try fallback_doc.createText("abc"));

    var fallback_out: std.Io.Writer.Allocating = .init(allocator);
    defer fallback_out.deinit();
    try fallback.render(&fallback_out.writer, .{ .synchronized = false });
    try std.testing.expect(std.mem.indexOf(u8, fallback_out.written(), "┌") != null);
    try std.testing.expect(std.mem.indexOf(u8, fallback_out.written(), "cell-border") == null);
}

test "Surface: pointerAt resolves inherited styles and hit clipping" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 10, .rows = 3 });
    defer surface.deinit();

    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .pointer = .text,
    });
    doc.setRoot(root);

    const link = try doc.createElement(.div);
    try link.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .pointer = .pointer,
    });
    _ = try root.appendChild(link);
    _ = try link.appendChild(try doc.createText("abc"));

    // The link overrides the root's inherited text shape; text itself reports
    // the container's shape; empty root area falls back to the inherited one.
    try std.testing.expectEqual(Pointer.pointer, (try surface.pointerAt(2, 0)).?);
    try std.testing.expectEqual(Pointer.text, (try surface.pointerAt(6, 1)).?);

    // A clipping parent keeps the pointer out of the clipped area.
    try link.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
        .pointer = .pointer,
    });
    const spill = try doc.createElement(.div);
    try spill.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 3 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 5 },
        .height = .{ .cells = 1 },
    });
    _ = try link.appendChild(spill);
    try std.testing.expectEqual(Pointer.text, (try surface.pointerAt(6, 0)).?);
}

test "Surface: render emits OSC 22 only when the pointer shape changes" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{
        .cols = 8,
        .rows = 2,
        .pointer_shapes = true,
    });
    defer surface.deinit();

    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .pointer = .text,
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("hello"));

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    // Frames keep their exact cell output; the default pointer adds no bytes.
    try surface.render(&out.writer, .{ .synchronized = false });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b]22;") == null);

    out.clearRetainingCapacity();
    try std.testing.expect(surface.setPointer(.text));
    try surface.render(&out.writer, .{ .synchronized = false });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b]22;text\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "hello") == null);

    out.clearRetainingCapacity();
    try surface.render(&out.writer, .{ .synchronized = false });
    try std.testing.expectEqual(@as(usize, 0), out.written().len);

    out.clearRetainingCapacity();
    try std.testing.expect(surface.setPointer(.pointer));
    try surface.render(&out.writer, .{ .synchronized = false });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b]22;pointer\x1b\\") != null);

    out.clearRetainingCapacity();
    surface.setPointerShapes(false);
    try std.testing.expect(surface.setPointer(.default));
    try surface.render(&out.writer, .{ .synchronized = false });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b]22;") == null);
}

test "Surface: hover paints the pointer element and reverts on leave" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 10, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();

    const base_bg = style.Color{ .r = 10, .g = 10, .b = 10 };
    const hover_bg = style.Color{ .r = 40, .g = 50, .b = 60 };
    const base_fg = style.Color{ .r = 200, .g = 200, .b = 200 };
    const hover_fg = style.Color{ .r = 255, .g = 255, .b = 255 };

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = base_bg,
        .color = base_fg,
    });
    doc.setRoot(root);

    const row = try doc.createElement(.div);
    try row.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
        .color = base_fg,
    });
    try row.setHoverStyle(.{ .background = hover_bg, .color = hover_fg, .bold = true });
    _ = try row.appendChild(try doc.createText("ab"));
    _ = try root.appendChild(row);

    const other = try doc.createElement(.div);
    try other.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 5 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .color = base_fg,
    });
    try other.setHoverStyle(.{ .background = hover_bg });
    _ = try other.appendChild(try doc.createText("cd"));
    _ = try root.appendChild(other);

    try surface.paintFrame();
    var grid = surface.grid();
    try std.testing.expectEqual(cell.packColor(base_bg), grid.bg[grid.index(0, 0)]);
    try std.testing.expectEqual(cell.packColor(base_fg), grid.fg[grid.index(0, 0)]);
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(0, 0)] & cell.Attr.bold);

    // A text cell retargets to its row element.
    try std.testing.expect(try surface.updateHoverAt(1, 0));
    try std.testing.expectEqual(row, doc.hoverTarget().?);
    try std.testing.expect(!try surface.updateHoverAt(1, 0));
    try surface.paintFrame();
    grid = surface.grid();
    try std.testing.expectEqual(cell.packColor(hover_bg), grid.bg[grid.index(0, 0)]);
    try std.testing.expectEqual(cell.packColor(hover_bg), grid.bg[grid.index(3, 0)]);
    try std.testing.expectEqual(cell.packColor(hover_fg), grid.fg[grid.index(0, 0)]);
    try std.testing.expect((grid.attrs[grid.index(0, 0)] & cell.Attr.bold) != 0);
    // The sibling keeps its base paint.
    try std.testing.expectEqual(cell.packColor(base_bg), grid.bg[grid.index(5, 0)]);
    try std.testing.expectEqual(cell.packColor(base_fg), grid.fg[grid.index(5, 0)]);

    // Moving to the sibling moves the highlight.
    try std.testing.expect(try surface.updateHoverAt(5, 0));
    try surface.paintFrame();
    grid = surface.grid();
    try std.testing.expectEqual(cell.packColor(base_bg), grid.bg[grid.index(0, 0)]);
    try std.testing.expectEqual(cell.packColor(base_fg), grid.fg[grid.index(0, 0)]);
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(0, 0)] & cell.Attr.bold);
    try std.testing.expectEqual(cell.packColor(hover_bg), grid.bg[grid.index(5, 0)]);

    // Leaving the surface clears it.
    try std.testing.expect(surface.clearHover());
    try surface.paintFrame();
    grid = surface.grid();
    try std.testing.expectEqual(cell.packColor(base_bg), grid.bg[grid.index(5, 0)]);
    try std.testing.expect(doc.hoverTarget() == null);
    try std.testing.expect(!row.isHovered());
}

test "Surface: hover applies to the pointer's ancestor chain" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 12, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();

    const base_bg = style.Color{ .r = 5, .g = 5, .b = 5 };
    const hover_bg = style.Color{ .r = 30, .g = 40, .b = 50 };
    const base_fg = style.Color{ .r = 180, .g = 180, .b = 180 };
    const hover_fg = style.Color{ .r = 250, .g = 250, .b = 250 };

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = base_bg,
    });
    doc.setRoot(root);

    const parent = try doc.createElement(.div);
    try parent.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 6 },
        .height = .{ .cells = 1 },
        .color = base_fg,
    });
    try parent.setHoverStyle(.{ .background = hover_bg, .color = hover_fg });
    const child = try doc.createElement(.div);
    try child.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
    });
    _ = try child.appendChild(try doc.createText("ab"));
    _ = try parent.appendChild(child);
    _ = try root.appendChild(parent);

    try std.testing.expect(try surface.updateHoverAt(2, 0));
    try std.testing.expectEqual(child, doc.hoverTarget().?);
    try std.testing.expect(child.isHovered());
    try std.testing.expect(parent.isHovered());
    try surface.paintFrame();

    const grid = surface.grid();
    // The parent's hover background fills behind the child, and its hover
    // color is inherited by the child's text.
    try std.testing.expectEqual(cell.packColor(hover_bg), grid.bg[grid.index(2, 0)]);
    try std.testing.expectEqual(cell.packColor(hover_fg), grid.fg[grid.index(2, 0)]);
    try std.testing.expectEqual(cell.packColor(base_bg), grid.bg[grid.index(8, 0)]);
}

test "Surface: hover can clear base attributes and repaint the border" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 8, .rows = 3 });
    defer surface.deinit();
    const doc = surface.document();

    const base_fg = style.Color{ .r = 180, .g = 180, .b = 180 };
    const hover_fg = style.Color{ .r = 255, .g = 255, .b = 255 };
    const base_border = style.Color{ .r = 60, .g = 60, .b = 60 };
    const hover_border = style.Color{ .r = 200, .g = 120, .b = 20 };

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const bordered = try doc.createElement(.div);
    try bordered.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 4 },
        .height = .{ .cells = 3 },
        .border = style.EdgeDecl.all(1),
        .border_color = base_border,
        .color = base_fg,
        .bold = true,
    });
    try bordered.setHoverStyle(.{
        .border_color = hover_border,
        .color = hover_fg,
        .bold = false,
        .dim = true,
    });
    _ = try bordered.appendChild(try doc.createText("x"));
    _ = try root.appendChild(bordered);

    try surface.paintFrame();
    var grid = surface.grid();
    try std.testing.expectEqual(cell.packColor(base_border), grid.fg[grid.index(0, 0)]);
    try std.testing.expect((grid.attrs[grid.index(1, 1)] & cell.Attr.bold) != 0);

    try std.testing.expect(try surface.updateHoverAt(1, 1));
    try surface.paintFrame();
    grid = surface.grid();
    try std.testing.expectEqual(cell.packColor(hover_border), grid.fg[grid.index(0, 0)]);
    try std.testing.expectEqual(cell.packColor(hover_fg), grid.fg[grid.index(1, 1)]);
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(1, 1)] & cell.Attr.bold);
    try std.testing.expect((grid.attrs[grid.index(1, 1)] & cell.Attr.dim) != 0);
}

test "Surface: hover re-resolves from the stored pointer after a rebuild" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 6, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();

    const base_bg = style.Color{ .r = 10, .g = 10, .b = 10 };
    const hover_bg = style.Color{ .r = 70, .g = 80, .b = 90 };

    const build = struct {
        fn run(d: *dom.Document, background: style.Color, hover: style.Color) !*dom.Node {
            const root = try d.createElement(.div);
            try root.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .percent = 100 },
                .background = background,
            });
            const row = try d.createElement(.div);
            try row.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = 4 },
                .height = .{ .cells = 1 },
            });
            try row.setHoverStyle(.{ .background = hover });
            _ = try row.appendChild(try d.createText("ab"));
            _ = try root.appendChild(row);
            d.setRoot(root);
            return row;
        }
    }.run;

    const first_row = try build(doc, base_bg, hover_bg);
    try std.testing.expect(try surface.updateHoverAt(1, 0));
    try std.testing.expectEqual(first_row, doc.hoverTarget().?);
    try surface.paintFrame();
    try std.testing.expectEqual(cell.packColor(hover_bg), surface.grid().bg[surface.grid().index(0, 0)]);

    // Rebuilding the tree drops the old target; the next paint re-resolves the
    // stored pointer against the new nodes.
    doc.clear();
    const second_row = try build(doc, base_bg, hover_bg);
    try surface.paintFrame();
    try std.testing.expectEqual(second_row, doc.hoverTarget().?);
    try std.testing.expect(second_row.isHovered());
    try std.testing.expectEqual(cell.packColor(hover_bg), surface.grid().bg[surface.grid().index(0, 0)]);

    // Once the pointer leaves, a rebuild does not resurrect hover.
    try std.testing.expect(surface.clearHover());
    doc.clear();
    _ = try build(doc, base_bg, hover_bg);
    try surface.paintFrame();
    try std.testing.expect(doc.hoverTarget() == null);
    try std.testing.expectEqual(cell.packColor(base_bg), surface.grid().bg[surface.grid().index(0, 0)]);
}

test "Surface: hover updates are paint-only" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 6, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    const row = try doc.createElement(.div);
    try row.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
    });
    try row.setHoverStyle(.{ .background = .{ .r = 1, .g = 2, .b = 3 } });
    _ = try row.appendChild(try doc.createText("ab"));
    _ = try root.appendChild(row);
    doc.setRoot(root);

    try surface.paintFrame();
    try std.testing.expect(!surface.box_tree.needs_rebuild);
    try std.testing.expect(!surface.box_tree.needs_layout);

    _ = try surface.updateHoverAt(1, 0);
    try std.testing.expect(!surface.box_tree.needs_rebuild);
    try std.testing.expect(!surface.box_tree.needs_layout);

    _ = surface.clearHover();
    try std.testing.expect(!surface.box_tree.needs_rebuild);
    try std.testing.expect(!surface.box_tree.needs_layout);
}

test "Surface: bounding geometry follows attached box lifetime" {
    var surface = try Surface.init(std.testing.allocator, .{ .cols = 10, .rows = 4 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const child = try doc.createElement(.div);
    try child.setStyle(.{ .width = .{ .cells = 3 }, .height = .{ .cells = 1 } });
    _ = try root.appendChild(child);
    const label = try child.appendText("hi");

    try std.testing.expectEqual(ui.Rect{}, child.boundingRect());
    try surface.ensureLayout();
    try std.testing.expectEqual(@as(f64, 3), child.boundingRect().w.toFloat());
    try std.testing.expectEqual(@as(f64, 2), label.boundingRect().w.toFloat());

    try child.setStyle(.{ .display = .none });
    try surface.ensureLayout();
    try std.testing.expectEqual(ui.Rect{}, child.boundingRect());
    try std.testing.expectEqual(ui.Rect{}, label.boundingRect());

    try child.setStyle(.{ .width = .{ .cells = 3 }, .height = .{ .cells = 1 } });
    try surface.ensureLayout();
    const detached = root.removeChild(child);
    defer detached.release();
    try std.testing.expectEqual(ui.Rect{}, detached.boundingRect());
    try std.testing.expectEqual(ui.Rect{}, label.boundingRect());

    _ = try root.appendChild(child);
    try surface.ensureLayout();
    try std.testing.expect(surface.box_tree.translateSubtree(child, ui.LayoutUnit.fromInt(2), ui.LayoutUnit.one));
    try std.testing.expectEqual(@as(f64, 2), child.boundingRect().x.toFloat());
    try std.testing.expectEqual(@as(f64, 1), label.boundingRect().y.toFloat());
}

test "Surface: bounding geometry does not survive document reset or provider removal" {
    var surface = try Surface.init(std.testing.allocator, .{ .cols = 8, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();
    doc.setRoot(try doc.createElement(.div));
    try surface.ensureLayout();
    doc.clear();
    const replacement = try doc.createElement(.div);
    doc.setRoot(replacement);
    try std.testing.expectEqual(ui.Rect{}, replacement.boundingRect());
    try surface.ensureLayout();
    try std.testing.expectEqual(@as(f64, 8), replacement.boundingRect().w.toFloat());
    doc.setGeometryProvider(null);
    try std.testing.expectEqual(ui.Rect{}, replacement.boundingRect());
}

test "Surface: before-paint hooks run in order before layout and paint" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 10, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .width = .{ .cells = 10 }, .height = .{ .cells = 1 } });
    doc.setRoot(root);
    const text = try root.appendText("init");

    const State = struct {
        log: std.ArrayList(u8) = .empty,
        allocator: std.mem.Allocator,
        text_node: *dom.Node,
        fn first(context: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try self.log.append(self.allocator, 'A');
            try self.text_node.setTextContent("first");
        }
        fn second(context: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try self.log.append(self.allocator, 'B');
            try self.text_node.setTextContent("second");
        }
    };
    var state = State{ .allocator = allocator, .text_node = text };
    defer state.log.deinit(allocator);

    // Register higher order first to verify ascending sort.
    const reg_b = try surface.addBeforePaint(.{ .context = &state, .run = State.second, .order = 20 });
    const reg_a = try surface.addBeforePaint(.{ .context = &state, .run = State.first, .order = 10 });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try surface.render(&out.writer, .{});
    try std.testing.expectEqualStrings("AB", state.log.items);
    const row1 = try surface.grid().rowText(allocator, 0);
    defer allocator.free(row1);
    try std.testing.expectEqualStrings("second", row1);

    // Removing the second hook leaves only the first running.
    surface.removeBeforePaint(reg_b);
    state.log.clearRetainingCapacity();
    out.clearRetainingCapacity();
    try surface.render(&out.writer, .{});
    try std.testing.expectEqualStrings("A", state.log.items);
    const row2 = try surface.grid().rowText(allocator, 0);
    defer allocator.free(row2);
    try std.testing.expectEqualStrings("first", row2);
    surface.removeBeforePaint(reg_a);
}

test "Surface: before-paint removal skips cancelled hooks and defers additions" {
    var surface = try Surface.init(std.testing.allocator, .{ .cols = 10, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();
    doc.setRoot(try doc.createElement(.div));

    const State = struct {
        window: *Surface,
        current: Surface.BeforePaintRegistration = undefined,
        pending: Surface.BeforePaintRegistration = undefined,
        log: std.ArrayList(u8) = .empty,

        fn first(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try self.log.append(std.testing.allocator, 'A');
            self.window.removeBeforePaint(self.current);
            self.window.removeBeforePaint(self.pending);
            _ = try self.window.addBeforePaint(.{ .context = self, .run = added, .order = 5 });
            _ = try self.window.addBeforePaint(.{ .context = self, .run = added, .order = 40 });
        }
        fn cancelled(_: *anyopaque) !void {
            return error.CancelledCallbackInvoked;
        }
        fn remaining(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try self.log.append(std.testing.allocator, 'B');
        }
        fn added(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try self.log.append(std.testing.allocator, 'C');
        }
    };
    var state = State{ .window = &surface };
    defer state.log.deinit(std.testing.allocator);
    state.current = try surface.addBeforePaint(.{ .context = &state, .run = State.first, .order = 10 });
    state.pending = try surface.addBeforePaint(.{ .context = &state, .run = State.cancelled, .order = 20 });
    _ = try surface.addBeforePaint(.{ .context = &state, .run = State.remaining, .order = 30 });
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try surface.render(&out.writer, .{});
    try std.testing.expectEqualStrings("AB", state.log.items);
    try surface.render(&out.writer, .{});
    try std.testing.expectEqualStrings("ABCBC", state.log.items);
}

test "Surface: testIdRects reports visible clipped rectangles and disabled creates none" {
    const allocator = std.testing.allocator;
    var window = try Surface.init(allocator, .{ .cols = 10, .rows = 4, .test_ids = true });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);

    const panel = try doc.createElement(.div);
    try panel.setStyle(.{ .position = .absolute, .left = .{ .cells = 2 }, .top = .{ .cells = 1 }, .width = .{ .cells = 5 }, .height = .{ .cells = 2 } });
    _ = try root.appendChild(panel);
    try panel.setTestId("picker");

    // A second node sharing the id produces a second raw entry.
    const other = try doc.createElement(.div);
    try other.setStyle(.{ .position = .absolute, .left = .{ .cells = 8 }, .top = .{ .cells = 0 }, .width = .{ .cells = 4 }, .height = .{ .cells = 1 } });
    _ = try root.appendChild(other);
    try other.setTestId("picker");

    // Clipped by its parent and the viewport.
    const clip = try doc.createElement(.div);
    try clip.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .cells = 4 }, .height = .{ .cells = 2 }, .overflow = .hidden });
    _ = try root.appendChild(clip);
    const beyond = try doc.createElement(.div);
    try beyond.setStyle(.{ .position = .absolute, .left = .{ .cells = 2 }, .top = .{ .cells = 0 }, .width = .{ .cells = 5 }, .height = .{ .cells = 1 } });
    _ = try clip.appendChild(beyond);
    try beyond.setTestId("clipped");

    const hidden = try doc.createElement(.div);
    try hidden.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .cells = 3 }, .height = .{ .cells = 1 }, .display = .none });
    _ = try root.appendChild(hidden);
    try hidden.setTestId("hidden");

    const rects = try window.testIdRects(allocator);
    defer allocator.free(rects);
    try std.testing.expectEqual(@as(usize, 3), rects.len);
    try std.testing.expectEqualStrings("picker", rects[0].test_id);
    try std.testing.expectEqual(ui.CellRect{ .x = 2, .y = 1, .right = 7, .bottom = 3 }, rects[0].rect);
    try std.testing.expectEqualStrings("picker", rects[1].test_id);
    try std.testing.expectEqual(ui.CellRect{ .x = 8, .y = 0, .right = 10, .bottom = 1 }, rects[1].rect);
    try std.testing.expectEqualStrings("clipped", rects[2].test_id);
    try std.testing.expectEqual(ui.CellRect{ .x = 2, .y = 0, .right = 4, .bottom = 1 }, rects[2].rect);

    var disabled = try Surface.init(allocator, .{ .cols = 10, .rows = 4 });
    defer disabled.deinit();
    const ddoc = disabled.document();
    const droot = try ddoc.createElement(.div);
    ddoc.setRoot(droot);
    try droot.setTestId("editor");
    try std.testing.expect(!disabled.testIdsEnabled());
    const none = try disabled.testIdRects(allocator);
    defer allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "Surface: after_layout hook runs after layout and can write metadata" {
    const allocator = std.testing.allocator;
    var window = try Surface.init(allocator, .{ .cols = 8, .rows = 2, .test_ids = true });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .left = .{ .cells = 1 }, .top = .{ .cells = 0 }, .width = .{ .cells = 3 }, .height = .{ .cells = 1 } });
    doc.setRoot(root);
    try root.setTestId("panel");

    const Hook = struct {
        calls: usize = 0,
        fn run(context: ?*anyopaque, win: *Surface, writer: *std.Io.Writer) !void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            const rects = try win.testIdRects(std.testing.allocator);
            defer std.testing.allocator.free(rects);
            try std.testing.expectEqual(@as(usize, 1), rects.len);
            try std.testing.expectEqualStrings("panel", rects[0].test_id);
            try writer.writeAll("meta:");
        }
    };
    var hook = Hook{};
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try window.render(&out.writer, .{ .after_layout = .{ .context = &hook, .run = Hook.run } });
    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "meta:") != null);
}
