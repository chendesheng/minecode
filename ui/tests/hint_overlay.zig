const std = @import("std");
const ui = @import("ui");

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
