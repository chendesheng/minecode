const std = @import("std");
const ui = @import("ui");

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
