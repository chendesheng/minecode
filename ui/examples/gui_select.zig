//! Native macOS GUI entrypoint for the Select / Option example.
//!
//! Hosts `select.selectExample` inside a native AppKit + Metal + CoreText
//! window with rounded macOS dark-mode dropdown controls, SVG chevrons,
//! floating logical-pixel option popups with active blue highlights and
//! selected checkmarks, keyboard navigation, and letter jump.
//!
//! Run with `cd ui && zig build gui-example-select`.

const std = @import("std");
const gui_common = @import("gui_common.zig");
const select = @import("select.zig");

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var example = try select.selectExample(allocator);
    try gui_common.runGuiExample(allocator, &example, .{
        .title = "Minecode UI — Select",
        .width = 760,
        .height = 560,
        .min_width = 480,
        .min_height = 380,
        .font_family = .system_ui,
        .font_size_px = 14.0,
        .clear_color = .{ .r = 16, .g = 16, .b = 22 },
        .io = init.io,
    });
}
