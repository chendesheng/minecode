const std = @import("std");
const ui = @import("ui");
const dom = ui.dom;

test "Overlay: stack order, modal flag and focus restore" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 10 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    const before = try doc.createElement(.div);
    before.asElement().focusable = true;
    _ = try root.appendChild(before);
    const first = try doc.createElement(.div);
    const second = try doc.createElement(.div);
    first.asElement().focusable = true;
    second.asElement().focusable = true;

    var overlay = ui.OverlayStack.init(allocator, &doc, root);
    defer overlay.deinit();

    try std.testing.expect(doc.focus(before));
    try overlay.open(second, false);
    try std.testing.expectEqual(@as(usize, 1), overlay.stack.items.len);
    try std.testing.expect(overlay.restore_focus == before);
    try std.testing.expect(!overlay.modal);

    try overlay.open(first, true);
    try std.testing.expect(overlay.modal);
    try std.testing.expect(overlay.top() == first);
    try std.testing.expect(overlay.focusScope() == first);

    const closed = overlay.close().?;
    try std.testing.expect(closed == first);
    try std.testing.expect(!overlay.modal);
    try std.testing.expect(overlay.restore_focus == before);

    const second_closed = overlay.close().?;
    try std.testing.expect(second_closed == second);
    try std.testing.expect(overlay.restore_focus == null);
    try std.testing.expect(overlay.isEmpty());
    try std.testing.expect(doc.activeElement() == before);
}
