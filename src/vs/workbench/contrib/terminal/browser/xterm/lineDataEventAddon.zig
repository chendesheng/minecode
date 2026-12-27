// Port of `src/vs/workbench/contrib/terminal/browser/xterm/lineDataEventAddon.ts`.
// Ghostty exposes its parsed VT actions rather than xterm's line-feed event;
// the terminal adapter calls this before a line feed advances the cursor.
const std = @import("std");
const Terminal = @import("../terminalVtEngine.zig").Terminal;

pub fn currentLine(terminal: *Terminal, allocator: std.mem.Allocator) ![:0]const u8 {
    const screen = terminal.screens.active;
    var end = screen.cursor.page_pin.*;
    end.x = @intCast(end.cells(.all).len - 1);
    var start = end;
    start.x = 0;
    while (start.rowAndCell().row.wrap_continuation) {
        start = switch (start.upOverflow(1)) {
            .offset => |previous| previous,
            .overflow => break,
        };
    }
    return screen.selectionString(allocator, .{ .sel = .init(start, end, false), .trim = true });
}
