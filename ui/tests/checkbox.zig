const std = @import("std");
const ui = @import("ui");

test "checkbox input: checked defaults, activation, cancellation and disabled state" {
    var doc = try ui.Document.init(std.testing.allocator, .{ .cols = 20, .rows = 3 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const input = try doc.createElement(.input);
    _ = try root.appendChild(input);
    try input.setAttribute("type", "checkbox");
    try std.testing.expect(!input.isChecked());
    try input.setAttribute("checked", "");
    try std.testing.expect(input.isChecked());
    try std.testing.expect(doc.focus(input));

    const Log = struct {
        events: std.ArrayList(ui.UiEventKind) = .empty,
        cancel: bool = false,
        value_at_click: bool = false,
        fn click(ctx: ?*anyopaque, e: *ui.MouseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.value_at_click = e.target.?.isChecked();
            if (self.cancel) e.preventDefault();
        }
        fn record(ctx: ?*anyopaque, e: *ui.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.events.append(std.testing.allocator, e.kind) catch unreachable;
        }
    };
    var log = Log{};
    defer log.events.deinit(std.testing.allocator);
    try root.addEventListener(.{ .context = &log, .input = Log.record, .change = Log.record, .click = Log.click });
    _ = doc.dispatchKey(.{ .char = ' ' }, .{});
    try std.testing.expect(!input.isChecked());
    try std.testing.expectEqualStrings("☐", input.firstChild().?.textData());
    try std.testing.expectEqualSlices(ui.UiEventKind, &.{ .input, .change }, log.events.items);
    log.events.clearRetainingCapacity();
    log.cancel = true;
    var click = ui.MouseEvent{ .kind = .click, .button = .left };
    doc.dispatchMouse(input, &click);
    try std.testing.expect(log.value_at_click);
    try std.testing.expect(!input.isChecked());
    input.setChecked(true);
    input.removeAttribute("checked");
    try std.testing.expect(input.isChecked());
    try input.setDisabled(true);
    log.cancel = false;
    doc.dispatchMouse(input, &click);
    try std.testing.expect(input.isChecked());
    try std.testing.expectEqual(@as(usize, 0), log.events.items.len);
}

test "checkbox control: Nerd Font artwork defaults and shared options" {
    var doc = try ui.Document.init(std.testing.allocator, .{ .cols = 20, .rows = 2 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    const input = try ui.Checkbox.create(root, .{ .checked = true });
    try std.testing.expect(input.parent == root);
    try std.testing.expect(input.isCheckbox() and input.isChecked());
    try std.testing.expectEqualStrings("\u{f0135}", input.firstChild().?.textData());
    input.setChecked(false);
    try std.testing.expectEqualStrings("\u{f0131}", input.firstChild().?.textData());

    const plain = try ui.Checkbox.create(root, .{
        .checked = true,
        .disabled = true,
        .theme = ui.Checkbox.plain_theme,
        .title = "Done",
    });
    try std.testing.expect(plain.isCheckbox() and plain.isChecked() and plain.isDisabled());
    try std.testing.expectEqualStrings("☑", plain.firstChild().?.textData());
    try std.testing.expectEqualStrings("Done", plain.getAttribute("title").?);
    try std.testing.expectEqualStrings("Done", plain.getAttribute("aria-label").?);
}
