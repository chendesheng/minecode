//! Shared `ui.Surface` body renderer for terminal views that are migrating
//! from direct cell painting to a DOM subtree.
//!
//! A view keeps its model, range map, input and selection in its ported owner;
//! only the body surface becomes DOM. `begin` clears the surface's document,
//! creates its full-body root and returns the document for the view to build
//! visible rows under. `finish` lays the tree out, paints it and blits the
//! result into the host frame grid at the body rectangle.
//!
//! This is the same path the Explorer first used. Views that own a retained
//! window (the shared `ListView` via `ui.RowHost`) do not use this helper;
//! they keep their node pool across frames. Per-frame reconstruction is a
//! migration step for view bodies whose rows still live in a cell renderer:
//! the node count is bounded by the visible window, and the document's arena
//! is reused by `Document.clear`. `Document.clear` invalidates nodes, so call
//! `begin` before building and never retain view node pointers across calls.

const std = @import("std");
const ui = @import("ui");

pub const BodySurface = struct {
    allocator: std.mem.Allocator,
    surface: ?ui.Surface = null,

    pub fn init(allocator: std.mem.Allocator) BodySurface {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *BodySurface) void {
        if (self.surface) |*surface| surface.deinit();
        self.surface = null;
    }

    pub fn document(self: *BodySurface) ?*ui.Document {
        if (self.surface) |*surface| return surface.document();
        return null;
    }

    /// Prepares a cleared full-body document. Returns null for a zero-area
    /// body, in which case the caller should not paint.
    pub fn begin(self: *BodySurface, width: usize, height: usize, background: ?ui.Color) !?*ui.Document {
        if (width == 0 or height == 0) return null;
        if (self.surface) |*surface| {
            try surface.resize(width, height);
        } else {
            self.surface = try ui.Surface.init(self.allocator, .{ .cols = width, .rows = height });
        }
        const surface = &self.surface.?;
        const doc = surface.document();
        doc.clear();
        const body_root = try doc.createElement(.div);
        try body_root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .background = background,
        });
        doc.setRoot(body_root);
        return doc;
    }

    /// The document root created by the most recent `begin`.
    pub fn root(self: *BodySurface) ?*ui.Node {
        const doc = self.document() orelse return null;
        return doc.root;
    }

    /// Paints the prepared tree and copies it into `grid` at the body rect.
    pub fn finish(self: *BodySurface, grid: *ui.CellGrid, x: usize, y: usize, width: usize, height: usize) !void {
        const surface = if (self.surface) |*value| value else return;
        if (width == 0 or height == 0) return;
        try surface.paintFrame();
        try grid.blit(surface.grid(), x, y, width, height);
    }
};
