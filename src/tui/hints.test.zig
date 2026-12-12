// Terminal workbench integration coverage for the Helix gw overlay and the TUI F4 focus hints.
// This exercises the real built-in Helix host, the terminal workbench test
// window and the DOM overlay, without mocking the key path.
const std = @import("std");
const ui = @import("ui");
const time_compat = @import("../vs/base/common/timeCompat.zig");
const HelixRuntime = @import("../extensions/helix/src/helixRuntime.zig").HelixRuntime;

const TestWindow = @import("../vs/workbench/test/browser/workbenchTestServices.zig").TestWindow(
    @import("workbench.zig").TerminalWorkbench,
    @import("editorView.zig").View.createWorkbenchHandle,
);

fn finishSettings(workbench: anytype) !void {
    const service = workbench.configuration orelse return error.ConfigurationUnavailable;
    for (0..5000) |_| {
        if (service.update_group.token.load(.acquire) == null) return;
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    return error.ConfigurationUpdateTimedOut;
}

test "Helix gw and F4 hint keyboard dispatch" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(allocator);
    try content.appendSlice(allocator, "héllo 世界\n");
    var line_buffer: [64]u8 = undefined;
    for (0..120) |line| {
        const text = try std.fmt.bufPrint(&line_buffer, "line {d} alpha beta\n", .{line});
        try content.appendSlice(allocator, text);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "hints.txt", .data = content.items });
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(io, "hints.txt", &path_buffer);
    const path = path_buffer[0..path_len];
    var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const settings_len = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
    const settings_path = settings_buffer[0..settings_len];

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 30);
    defer workbench_window.deinit();
    const workbench = workbench_window.workbench;
    try workbench.setUserSettingsPaths(&.{settings_path});
    workbench.focusEditor();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try @import("workbench.zig").renderFrame(workbench, &out.writer);

    const runtime = try HelixRuntime.init(allocator, workbench.builtin_host);
    defer runtime.deinit();
    try workbench.commands.execute("helix.enable");
    defer finishSettings(workbench) catch {};
    try std.testing.expect(runtime.isEnabled());
    try std.testing.expect(runtime.host != null);

    var g = ui.KeyEvent{ .key = .{ .char = 'g' } };
    var w = ui.KeyEvent{ .key = .{ .char = 'w' } };
    try std.testing.expect(runtime.host.?.dispatchKey(&g));
    try std.testing.expect(runtime.host.?.dispatchKey(&w));

    const overlay = &(workbench.focus_hints orelse return error.TestUnexpectedResult);
    try std.testing.expect(overlay.active);
    try std.testing.expect(overlay.level.len >= 2);
    var tab = ui.KeyEvent{ .key = .tab };
    try std.testing.expect(workbench.dispatchFocusedDomKey(&tab));
    try std.testing.expect(!overlay.active);

    // gw labels are editor-only: dispatch the first word label and apply the
    // resulting word action through the workbench.
    g = .{ .key = .{ .char = 'g' } };
    w = .{ .key = .{ .char = 'w' } };
    try std.testing.expect(runtime.host.?.dispatchKey(&g));
    try std.testing.expect(runtime.host.?.dispatchKey(&w));
    try std.testing.expect(overlay.active);
    var word = overlay.level[0];
    for (overlay.level[1..]) |candidate| {
        if (candidate.rect.floatY() > word.rect.floatY() or
            (candidate.rect.floatY() == word.rect.floatY() and candidate.rect.floatX() > word.rect.floatX()))
        {
            word = candidate;
        }
    }
    try std.testing.expectEqual(@as(u8, 2), word.label_len);
    const target_line = word.action.word.getStartPosition().lineNumber;
    const before_top = workbench.activeTab().?.editor.topViewLine();
    var first_label_buffer = [1]u8{word.label[0]};
    var first_key = ui.KeyEvent{ .key = .{ .text = first_label_buffer[0..] } };
    try std.testing.expect(workbench.dispatchFocusedDomKey(&first_key));
    try std.testing.expectEqual(@as(u8, 1), word.matched_len);
    var second_label_buffer = [1]u8{word.label[1]};
    var second_key = ui.KeyEvent{ .key = .{ .text = second_label_buffer[0..] } };
    try std.testing.expect(workbench.dispatchFocusedDomKey(&second_key));
    const action = workbench.takeHintAction() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.activeTag(action) == .word);
    try workbench.applyHintAction(action, null);
    const selection = workbench.activeTab().?.editor.getSelection();
    try std.testing.expectEqual(target_line, selection.startLineNumber);
    try std.testing.expect(workbench.activeTab().?.editor.topViewLine() != before_top);

    // F4 opens the window-level overlay and owns DOM focus.
    var f4 = ui.KeyEvent{ .key = .f4 };
    try std.testing.expect(try workbench.handleFocusHintsShortcut(&f4));
    try std.testing.expect(overlay.active);
    try std.testing.expectEqual(overlay.root.?, workbench.ui_window.document().focusedElement().?);
    tab = .{ .key = .tab };
    try std.testing.expect(workbench.dispatchFocusedDomKey(&tab));
    try std.testing.expect(!overlay.active);
    try std.testing.expect(workbench.ui_window.document().focusedElement() != null);
}
