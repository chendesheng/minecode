//! Native macOS GUI entrypoint for the Markdown example.
//!
//! Hosts `markdown.markdownExample` inside a native AppKit + Metal + CoreText
//! window with proportional system typography, inline SVG icons decoded via
//! LunaSVG -> Metal textures, `ScrollView`, collapsible `<details>/<summary>`,
//! GFM tables, hover-to-copy code blocks, and proportional text selection with
//! `Cmd+C` copy to `NSPasteboard`. Quit with `Cmd+Q` or by closing the window.
//!
//! Run with `cd ui && zig build gui-example-markdown`.

const std = @import("std");
const gui_common = @import("gui_common.zig");
const markdown = @import("markdown.zig");

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var example = try markdown.markdownExample(allocator);
    try gui_common.runGuiExample(allocator, &example, .{
        .title = "Minecode UI — Markdown",
        .width = 960,
        .height = 720,
        .min_width = 480,
        .min_height = 360,
        .font_family = .system_ui,
        .font_size_px = 14.0,
        .clear_color = .{ .r = 20, .g = 20, .b = 24 },
        .io = init.io,
    });
}
