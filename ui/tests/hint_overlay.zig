const std = @import("std");
const ui = @import("ui");

test "hint overlay skips scrollbars and keeps links when tracks are recreated" {
    const a = std.testing.allocator;
    var window = try ui.Window.init(a, .{ .cols = 20, .rows = 6 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const options = ui.ScrollViewOptions{
        .width = 20,
        .height = 6,
        .content_width = 40,
        .content_height = 20,
        .horizontal_scrollbar = true,
    };
    var view: ui.ScrollView = undefined;
    try view.init(doc, root, options);
    const link = try view.contentNode().appendChild(try doc.createElement(.div));
    try link.setStyle(.{ .pointer = .pointer, .width = .{ .cells = 4 }, .height = .{ .cells = 1 } });
    for (0..2) |pass| {
        if (pass == 1) {
            try view.reconfigure(.{ .width = 20, .height = 6, .content_height = 1 });
            try view.reconfigure(options);
        }
        try window.paintFrame();
        try std.testing.expect(!view.track.?.boundingRect().isEmpty());
        try std.testing.expect(!view.horizontal_track.?.boundingRect().isEmpty());
        const targets = try ui.hint_overlay.collectDomTargets(a, doc, ui.Rect.fromFloats(0, 0, 20, 6), null);
        defer a.free(targets);
        try std.testing.expectEqual(1, targets.len);
        try std.testing.expectEqual(link, targets[0].node);
    }

    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 19, .y = 3 };
    _ = try window.dispatchMouseAt(&down);
    try std.testing.expect(view.scrollTop() > 0);
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = 19, .y = 3 };
    _ = try window.dispatchMouseAt(&up);
    try std.testing.expect(!view.isScrollbarDragging());
}

test "hint overlay clips targets to visible cells and skips hidden descendants" {
    const a = std.testing.allocator;
    var window = try ui.Window.init(a, .{ .cols = 20, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const viewport = ui.Rect.fromFloats(0, 0, 20, 4);
    const panel = try root.appendChild(try doc.createElement(.div));
    var style = ui.Style{
        .position = .absolute,
        .left = .{ .cells = 4 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 5 },
        .height = .{ .cells = 1 },
        .overflow = .clip,
    };
    try panel.setStyle(style);
    const button = try panel.appendChild(try doc.createElement(.div));
    try button.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 3 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 8 },
        .height = .{ .cells = 1 },
        .pointer = .pointer,
    });
    try window.paintFrame();
    const targets = try ui.hint_overlay.collectDomTargets(a, doc, viewport, null);
    defer a.free(targets);
    try std.testing.expectEqual(1, targets.len);
    try std.testing.expectEqual(ui.Rect.fromFloats(7, 1, 8, 1), button.boundingRect());
    try std.testing.expectEqual(ui.Rect.fromFloats(7, 1, 2, 1), targets[0].rect);

    style.overflow = .hidden;
    style.width = .{ .cells = 0 };
    try panel.setStyle(style);
    try window.paintFrame();
    try std.testing.expect(ui.hint_overlay.visibleTargetRect(button, viewport).isEmpty());
    style.overflow = .visible;
    try panel.setStyle(style);
    try window.paintFrame();
    try std.testing.expectEqual(button.boundingRect(), ui.hint_overlay.visibleTargetRect(button, viewport));
    style.visibility = .hidden;
    try panel.setStyle(style);
    try window.paintFrame();
    try std.testing.expect(ui.hint_overlay.visibleTargetRect(button, viewport).isEmpty());
    style.visibility = .visible;
    style.display = .none;
    try panel.setStyle(style);
    try window.paintFrame();
    try std.testing.expect(ui.hint_overlay.visibleTargetRect(button, viewport).isEmpty());
}

test "hint overlay labels start single-character and stay prefix-free" {
    const Node = ui.hint_overlay.HintNode(void);
    var nodes: [27]Node = undefined;
    var pointers: [27]*Node = undefined;
    for (&nodes, 0..) |*node, index| {
        node.* = .{ .rect = ui.Rect.fromFloats(0, 0, 1, 1), .action = {} };
        pointers[index] = node;
    }
    const count = ui.hint_overlay.assignLabels(void, &pointers, 1);
    try std.testing.expectEqual(@as(usize, 27), count);
    var singles: usize = 0;
    for (nodes[0..count]) |node| {
        if (node.label_len == 1) singles += 1;
        for (nodes[0..count]) |other| {
            if (@intFromPtr(&node) == @intFromPtr(&other)) continue;
            if (other.label_len > node.label_len) {
                try std.testing.expect(!std.mem.startsWith(u8, other.label[0..other.label_len], node.label[0..node.label_len]));
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 25), singles);
}

test "hint overlay can require two-character labels" {
    const Node = ui.hint_overlay.HintNode(void);
    var nodes: [3]Node = undefined;
    var pointers: [3]*Node = undefined;
    for (&nodes, 0..) |*node, index| {
        node.* = .{ .rect = ui.Rect.fromFloats(0, 0, 1, 1), .action = {} };
        pointers[index] = node;
    }
    const count = ui.hint_overlay.assignLabels(void, &pointers, 2);
    try std.testing.expectEqual(@as(usize, 3), count);
    for (nodes[0..count]) |node| try std.testing.expectEqual(@as(u8, 2), node.label_len);
}

test "hint overlay reaches targets beyond two-letter capacity" {
    const a = std.testing.allocator;
    var window = try ui.Window.init(a, .{ .cols = 120, .rows = 20 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var overlay = ui.hint_overlay.Overlay(usize).init(a);
    defer overlay.deinit();
    try overlay.start(doc, 120, 20, .{ .r = 0, .g = 0, .b = 0 }, .{ .r = 255, .g = 255, .b = 255 });
    overlay.min_label_len = 2;
    const Node = ui.hint_overlay.HintNode(usize);
    const nodes = try overlay.allocator().alloc(*Node, 677);
    for (nodes, 0..) |*node, i| {
        node.* = try overlay.allocator().create(Node);
        node.*.* = .{ .rect = ui.Rect.fromFloats(@floatFromInt(i % 40 * 3), @floatFromInt(i / 40), 1, 1), .action = i };
    }
    try overlay.show(nodes);
    try std.testing.expectEqual(677, overlay.level.len);
    const last = overlay.level[676];
    try std.testing.expectEqual(3, last.label_len);
    for (last.label[0..last.label_len]) |ch| {
        var key = ui.KeyEvent{ .key = .{ .char = ch } };
        doc.dispatchEvent(&key);
    }
    try std.testing.expect(!overlay.active);
    try std.testing.expectEqual(676, overlay.takeAction().?);
}
