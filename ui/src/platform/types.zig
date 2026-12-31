//! Shared value types for the comptime-checked GUI platform abstraction.

const std = @import("std");
const dom = @import("../dom/dom.zig");
const event = @import("../dom/event.zig");
const style_mod = @import("../style/style.zig");

pub const WindowConfig = struct {
    title: []const u8 = "ui",
    width: f32 = 960.0,
    height: f32 = 640.0,
    min_width: f32 = 240.0,
    min_height: f32 = 160.0,
    resizable: bool = true,
    cell_width_px: f32 = 8.0,
    cell_height_px: f32 = 16.0,
};

pub const AtlasKind = enum { alpha8, bgra8 };

pub const RasterizedGlyph = struct {
    width: u32,
    height: u32,
    bearing_x: i32,
    bearing_y: i32,
    is_color: bool,
    pixels: []u8,

    pub fn deinit(self: *RasterizedGlyph, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.* = undefined;
    }
};

pub const OsEvent = union(enum) {
    resize: style_mod.ViewportMetrics,
    close_requested,
    focus_changed: bool,
    key: event.KeyEvent,
    mouse: event.MouseEvent,
    composition: event.CompositionEvent,
    menu_command: u32,
    redraw,
    wake,
};

pub const AppCallbacks = struct {
    context: *anyopaque,
    /// Dispatches an OS event into the host. Returns true when the event was
    /// consumed (for example `preventDefault()` on a key press).
    on_event: *const fn (context: *anyopaque, os_event: OsEvent) bool,
};
