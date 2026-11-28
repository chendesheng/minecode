// Port of `src/vs/workbench/contrib/terminal/test/browser/xterm/lineDataEventAddon.test.ts`.
const std = @import("std");
const Emulator = @import("../../../browser/terminalEmulator.zig").TerminalEmulator;
const Allocator = std.mem.Allocator;

const Sink = struct {
    allocator: Allocator,
    lines: std.ArrayList([]const u8) = .empty,
    fn line(context: *anyopaque, data: []const u8) void {
        const self: *Sink = @ptrCast(@alignCast(context));
        self.lines.append(self.allocator, self.allocator.dupe(u8, data) catch return) catch {};
    }
};

test "LineDataEventAddon: emits completed logical lines, not soft wraps, and flushes the last line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var sink: Sink = .{ .allocator = arena.allocator() };
    var emulator: Emulator = undefined;
    try emulator.init(std.testing.allocator, std.testing.io, .{ .cols = 4, .rows = 3, .host = .{ .context = &sink, .line_data = Sink.line } });
    defer emulator.deinit();
    emulator.line_data_enabled = true;
    emulator.feed("foo");
    try std.testing.expectEqual(@as(usize, 0), sink.lines.items.len);
    emulator.feed("\n\rbar\n\r");
    try std.testing.expectEqual(@as(usize, 2), sink.lines.items.len);
    try std.testing.expectEqualStrings("foo", sink.lines.items[0]);
    try std.testing.expectEqualStrings("bar", sink.lines.items[1]);
    emulator.feed("foo.bar.baz.");
    try std.testing.expectEqual(@as(usize, 2), sink.lines.items.len);
    emulator.feed("\n\r");
    try std.testing.expectEqualStrings("foo.bar.baz.", sink.lines.items[2]);
    emulator.feed("\x1b[31mend\x1b[0m");
    emulator.emitLineData();
    try std.testing.expectEqualStrings("end", sink.lines.items[3]);
}

test "LineDataEventAddon: Windows cursor position acts as line completion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var sink: Sink = .{ .allocator = arena.allocator() };
    var emulator: Emulator = undefined;
    try emulator.init(std.testing.allocator, std.testing.io, .{ .cols = 4, .rows = 3, .host = .{ .context = &sink, .line_data = Sink.line } });
    defer emulator.deinit();
    emulator.line_data_enabled = true;
    emulator.line_data_cursor_moves = false;
    emulator.feed("foo\x1b[H");
    try std.testing.expectEqual(@as(usize, 0), sink.lines.items.len);
    emulator.line_data_cursor_moves = true;
    emulator.feed("foo\x1b[H");
    try std.testing.expectEqual(@as(usize, 1), sink.lines.items.len);
    try std.testing.expectEqualStrings("foo", sink.lines.items[0]);
}
