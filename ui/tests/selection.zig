const std = @import("std");
const ui = @import("ui");
const ts = ui.text_selection;

const Row = struct {
    text: []const u8,
    join: ts.Join = .newline,
    decorative: bool = false,
};

const Source = struct {
    rows: []const Row,

    fn get(context: *const anyopaque, allocator: std.mem.Allocator, index: usize) !ts.ProjectedRow {
        const self: *const Source = @ptrCast(@alignCast(context));
        return .{
            .text = try allocator.dupe(u8, self.rows[index].text),
            .info = .{ .join = self.rows[index].join, .decorative = self.rows[index].decorative },
        };
    }

    fn source(self: *const Source) ts.RowSource {
        return .{ .context = self, .count = self.rows.len, .get = Source.get };
    }
};

fn expectRange(range: ts.TextRange, start: usize, end: usize) !void {
    try std.testing.expectEqual(start, range.start);
    try std.testing.expectEqual(end, range.end);
}

test "selection: word, sentence and paragraph byte bounds" {
    const a = std.testing.allocator;
    try expectRange(try ts.textUnitBounds(a, "alpha beta gamma", 7, .word), 6, 10);
    try expectRange(try ts.textUnitBounds(a, "one,two", 5, .word), 4, 7);
    try expectRange(try ts.textUnitBounds(a, "don't", 2, .word), 0, 5);
    try expectRange(try ts.textUnitBounds(a, "a  b", 1, .word), 1, 3);
    try expectRange(try ts.textUnitBounds(a, "word", 4, .word), 0, 4);

    try expectRange(try ts.textUnitBounds(a, "One. Two! Three?", 6, .sentence), 5, 9);
    try expectRange(try ts.textUnitBounds(a, "A. \"Go.\" Then", 5, .sentence), 3, 8);
    try expectRange(try ts.textUnitBounds(a, "No punctuation", 5, .sentence), 0, 14);
    try expectRange(try ts.textUnitBounds(a, "你好。世界。", 2, .sentence), 0, 9);

    try expectRange(try ts.textUnitBounds(a, "a\nb", 2, .paragraph), 2, 3);
    try expectRange(try ts.textUnitBounds(a, "a\nb", 0, .paragraph), 0, 1);
}

test "selection: paragraph and word spans cross soft-wrapped rows" {
    const a = std.testing.allocator;
    const rows = [_]Row{
        .{ .text = "One sentence that" },
        .{ .text = "wraps here. Second", .join = .space },
        .{ .text = "sentence!", .join = .space },
    };
    var source = Source{ .rows = &rows };

    const paragraph = (try ts.unitSelection(source.source(), a, 1, 3, .paragraph)).?;
    try std.testing.expectEqual(@as(usize, 0), paragraph.anchor.row);
    try std.testing.expectEqual(@as(usize, 0), paragraph.anchor.column);
    try std.testing.expectEqual(@as(usize, 2), paragraph.head.row);
    try std.testing.expectEqual(@as(usize, 9), paragraph.head.column);

    const sentence = (try ts.unitSelection(source.source(), a, 1, 1, .sentence)).?;
    try std.testing.expectEqual(@as(usize, 0), sentence.anchor.row);
    try std.testing.expectEqual(@as(usize, 0), sentence.anchor.column);
    try std.testing.expectEqual(@as(usize, 1), sentence.head.row);
    try std.testing.expectEqual(@as(usize, 11), sentence.head.column);

    const second = (try ts.unitSelection(source.source(), a, 1, 13, .sentence)).?;
    try std.testing.expectEqual(@as(usize, 1), second.anchor.row);
    try std.testing.expectEqual(@as(usize, 12), second.anchor.column);
    try std.testing.expectEqual(@as(usize, 2), second.head.row);
    try std.testing.expectEqual(@as(usize, 9), second.head.column);

    const word = (try ts.unitSelection(source.source(), a, 1, 6, .word)).?;
    try std.testing.expectEqual(@as(usize, 1), word.anchor.row);
    try std.testing.expectEqual(@as(usize, 6), word.anchor.column);
    try std.testing.expectEqual(@as(usize, 10), word.head.column);

    const joined = [_]Row{
        .{ .text = "hel" },
        .{ .text = "lo!", .join = .contiguous },
    };
    var joined_source = Source{ .rows = &joined };
    const split_word = (try ts.unitSelection(joined_source.source(), a, 1, 0, .word)).?;
    try std.testing.expectEqual(@as(usize, 0), split_word.anchor.row);
    try std.testing.expectEqual(@as(usize, 0), split_word.anchor.column);
    try std.testing.expectEqual(@as(usize, 1), split_word.head.row);
    try std.testing.expectEqual(@as(usize, 2), split_word.head.column);

    const hard = [_]Row{
        .{ .text = "No period" },
        .{ .text = "Still" },
    };
    var hard_source = Source{ .rows = &hard };
    const one = (try ts.unitSelection(hard_source.source(), a, 0, 0, .paragraph)).?;
    try std.testing.expectEqual(@as(usize, 0), one.anchor.row);
    try std.testing.expectEqual(@as(usize, 0), one.head.row);
    try std.testing.expectEqual(@as(usize, 9), one.head.column);
}

test "selection: controller double and triple click select units" {
    const a = std.testing.allocator;
    var surface = try ui.Window.init(a, .{ .cols = 40, .rows = 4 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .user_select = .text });
    root.setFocusable(true);
    doc.setRoot(root);
    const row = try doc.createElement(.div);
    try row.setStyle(.{ .display = .block, .height = .{ .cells = 1 }, .white_space = .pre });
    try ts.markRow(row);
    _ = try root.appendChild(row);
    _ = try row.appendText("alpha beta gamma");
    try surface.paintFrame();

    const rect = row.boundingRect();
    const y = rect.y.snap();
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = rect.x.snap() + 7, .y = y, .detail = 2 };
    var up = down;
    up.kind = .up;
    doc.dispatchMouse(row, &down);
    doc.dispatchMouse(row, &up);
    const word = try ts.copy(root, doc.text_selection.selection, a);
    defer a.free(word);
    try std.testing.expectEqualStrings("beta", word);

    // Blink keeps an existing range when another double-click starts.
    var other = down;
    other.x = rect.x.snap() + 1;
    var other_up = other;
    other_up.kind = .up;
    doc.dispatchMouse(row, &other);
    doc.dispatchMouse(row, &other_up);
    const kept = try ts.copy(root, doc.text_selection.selection, a);
    defer a.free(kept);
    try std.testing.expectEqualStrings("beta", kept);

    down = .{ .kind = .down, .button = .left, .x = rect.x.snap() + 7, .y = y, .detail = 3 };
    up = down;
    up.kind = .up;
    doc.dispatchMouse(row, &down);
    doc.dispatchMouse(row, &up);
    const paragraph = try ts.copy(root, doc.text_selection.selection, a);
    defer a.free(paragraph);
    try std.testing.expectEqualStrings("alpha beta gamma", paragraph);

    // A unit drag extends a whole word at a time.
    down = .{ .kind = .down, .button = .left, .x = rect.x.snap() + 7, .y = y, .detail = 1 };
    doc.dispatchMouse(row, &down);
    down.detail = 2;
    doc.dispatchMouse(row, &down);
    var move = ui.MouseEvent{ .kind = .move, .button = .left, .x = rect.x.snap() + 13, .y = y, .detail = 0 };
    doc.dispatchMouse(row, &move);
    up = down;
    up.kind = .up;
    up.x = move.x;
    doc.dispatchMouse(row, &up);
    const dragged = try ts.copy(root, doc.text_selection.selection, a);
    defer a.free(dragged);
    try std.testing.expectEqualStrings("beta gamma", dragged);
}

test "selection: projection double and triple click select units" {
    const a = std.testing.allocator;
    const rows = [_]Row{
        .{ .text = "alpha beta gamma" },
    };
    var source = Source{ .rows = &rows };
    var projection = ts.Projection{};
    const viewport = ts.Viewport{ .left = 0, .top = 0, .width = 20, .height = 2, .first_row = 0 };

    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 7, .y = 0, .detail = 2 };
    var up = down;
    up.kind = .up;
    try std.testing.expectEqual(ts.MouseResult.changed, try projection.handleMouse(source.source(), a, viewport, &down));
    try std.testing.expectEqual(ts.MouseResult.changed, try projection.handleMouse(source.source(), a, viewport, &up));
    const word = try projection.copyText(source.source(), a);
    defer a.free(word);
    try std.testing.expectEqualStrings("beta", word);

    down.detail = 3;
    up.detail = 3;
    try std.testing.expectEqual(ts.MouseResult.changed, try projection.handleMouse(source.source(), a, viewport, &down));
    try std.testing.expectEqual(ts.MouseResult.changed, try projection.handleMouse(source.source(), a, viewport, &up));
    const paragraph = try projection.copyText(source.source(), a);
    defer a.free(paragraph);
    try std.testing.expectEqualStrings("alpha beta gamma", paragraph);
}

test "selection: class-based user-select cascade, dynamic opt-out and copy flash without rebuild" {
    const a = std.testing.allocator;
    var runtime = try ui.WorkerIo.init(a, std.testing.io, .{});
    defer runtime.deinit();
    var surface = try ui.Window.init(a, .{ .cols = 20, .rows = 4 });
    defer surface.deinit();
    const doc = surface.document();

    const Class = enum(u16) { sel_text, sel_none };
    _ = try doc.registerSheet(.{ .styles = &.{
        .{ .user_select = .text },
        .{ .user_select = .none },
    } });

    const root = try doc.createElement(.div);
    try root.addClass(Class.sel_text);
    root.setFocusable(true);
    doc.setRoot(root);

    const row = try root.appendChild(try doc.createElement(.div));
    try row.setStyle(.{ .display = .block, .height = .{ .cells = 1 }, .white_space = .pre });
    _ = try row.appendText("hello ");
    const opted_out = try row.appendChild(try doc.createElement(.span));
    try opted_out.setClasses(&.{ Class.sel_text, Class.sel_none });
    _ = try opted_out.appendText("BTN");
    const opted_back = try row.appendChild(try doc.createElement(.span));
    try opted_back.setClasses(&.{ Class.sel_none, Class.sel_text });
    _ = try opted_back.appendText(" world");
    try surface.paintFrame();

    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 0, .y = 0 };
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = 15, .y = 0 };
    doc.dispatchMouse(row, &down);
    doc.dispatchMouse(row, &up);
    try std.testing.expect(root.hasTextSelection());

    const Copy = struct {
        text: ?[]u8 = null,
        alloc: std.mem.Allocator,
        fn write(ctx: *anyopaque, value: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.text) |old| self.alloc.free(old);
            self.text = try self.alloc.dupe(u8, value);
        }
    };
    var clipboard = Copy{ .alloc = a };
    defer if (clipboard.text) |t| a.free(t);
    doc.selection_clipboard = .{ .context = &clipboard, .write = Copy.write };

    const support: ui.text_selection.CopySupport = .{ .feedback = .{
        .host = .{ .scheduler = &runtime, .repaint = .{ .context = &clipboard, .notify = struct {
            fn repaint(_: *anyopaque) void {}
        }.repaint } },
    } };
    doc.copy_support = &support;

    // Copy triggers flash without any DOM/layout mutation; next paintFrame must show flash.
    const ev = doc.dispatchKey(.{ .char = 'c' }, .{ .ctrl = true });
    try std.testing.expect(ev.default_prevented);
    try std.testing.expectEqualStrings("hello  world", clipboard.text.?);
    try surface.paintFrame();
    const flashed = ui.cell.packColor(support.feedback.?.colors.background);
    try std.testing.expectEqual(flashed, surface.grid().bg[surface.grid().index(0, 0)]);

    // Dynamically switching scope user_select to none clears selection on next layout.
    try root.setStyle(.{ .user_select = .none });
    try surface.paintFrame();
    try std.testing.expect(!root.hasTextSelection());
    try std.testing.expectEqual(@as(usize, 0), doc.selected_text_rows);
}

test "selection: decorative table rows are skipped without blank copied lines" {
    const a = std.testing.allocator;
    const rows = [_]Row{
        .{ .text = "", .decorative = true },
        .{ .text = " A  B " },
        .{ .text = "", .decorative = true },
        .{ .text = " 1  2 " },
        .{ .text = "", .decorative = true },
    };
    var source = Source{ .rows = &rows };
    var projection = ts.Projection{};
    projection.selection.begin(.{ .row = 0, .column = 0 }, false);
    projection.selection.update(.{ .row = 4, .column = 9 });
    const projected = try projection.copyText(source.source(), a);
    defer a.free(projected);
    try std.testing.expectEqualStrings(" A  B \n 1  2 ", projected);
}

test "selection: table border paint fragments stay outside selection" {
    const a = std.testing.allocator;
    var surface = try ui.Window.init(a, .{ .cols = 12, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .user_select = .text });
    root.setFocusable(true);
    doc.setRoot(root);
    const table = try root.appendChild(try doc.createElement(.table));
    try table.setStyle(.{ .display = .contents });
    const row = try table.appendChild(try doc.createElement(.tr));
    try row.setStyle(.{ .height = .{ .cells = 1 }, .white_space = .pre });
    try row.setTableRow(.{ .kind = .body, .widths = &.{ 2, 2 } });
    const first = try row.appendChild(try doc.createElement(.td));
    _ = try first.appendText("A");
    const second = try row.appendChild(try doc.createElement(.td));
    _ = try second.appendText("B");
    try ts.markRow(row);
    try surface.paintFrame();

    var selection = ts.Selection{};
    selection.begin(.{ .row = 0, .column = 0 }, false);
    selection.update(.{ .row = 0, .column = 11 });
    ts.apply(root, selection);
    try surface.paintFrame();
    const selected = ui.cell.packColor(.{ .r = 38, .g = 79, .b = 120 });
    const grid = surface.grid();
    for ([_]usize{ 0, 5, 10 }) |column| {
        try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(column, 0)]);
        try std.testing.expect(grid.bg[grid.index(column, 0)] != selected);
    }
    try std.testing.expectEqual(selected, grid.bg[grid.index(2, 0)]);
    try std.testing.expectEqual(selected, grid.bg[grid.index(7, 0)]);
}
