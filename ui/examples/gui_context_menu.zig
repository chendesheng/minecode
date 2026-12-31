//! Native macOS GUI entrypoint for the Context Menu example.
//!
//! Hosts `context_menu.contextMenuExample` inside a native AppKit + Metal +
//! CoreText window with right-click or button-triggered floating rounded menus,
//! cascading submenus, checkboxes, dimmed accelerators, and keyboard/pointer
//! navigation.
//!
//! Run with `cd ui && zig build gui-example-context-menu`.

const std = @import("std");
const gui_common = @import("gui_common.zig");
const context_menu = @import("context_menu.zig");

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var example = try context_menu.contextMenuExample(allocator);
    try gui_common.runGuiExample(allocator, &example, .{
        .title = "Minecode UI — Context Menu",
        .width = 780,
        .height = 560,
        .min_width = 480,
        .min_height = 360,
        .font_family = .system_ui,
        .font_size_px = 13.5,
        .clear_color = .{ .r = 18, .g = 18, .b = 22 },
        .io = init.io,
    });
}
