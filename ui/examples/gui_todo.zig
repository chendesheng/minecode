//! Native macOS GUI entrypoint for the TodoMVC example.
//!
//! Hosts the exact same `todo.todoGalleryExample` DOM builder as the terminal
//! example inside a native AppKit + Metal + CoreText window with IME, native
//! clipboard (`Cmd+C`/`Cmd+V`/`Cmd+X`), and cursor support. Quit with `Cmd+Q`
//! or by closing the window.
//!
//! Run with `cd ui && zig build gui-example-todo`.

const std = @import("std");
const gui_common = @import("gui_common.zig");
const todo = @import("todo.zig");

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var example = try todo.todoGalleryExample(allocator);
    try gui_common.runGuiExample(allocator, &example, .{
        .title = "Minecode UI — TodoMVC",
        .width = 900,
        .height = 640,
        .min_width = 480,
        .min_height = 360,
        .font_family = .system_ui,
        .font_size_px = 13.5,
        .clear_color = .{ .r = 18, .g = 18, .b = 22 },
    });
}
