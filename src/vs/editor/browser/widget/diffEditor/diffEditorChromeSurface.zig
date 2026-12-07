//! Retained DOM surface for the diff editor's chrome.
//!
//! Terminal adaptation for phase 5 of `docs/dom-widget-migration-plan.md`:
//! the diff gutter, gutter toolbar, moved-block connectors and the combined
//! overview ruler are DOM text/background nodes instead of `grid.put*` calls.
//! The widget owns one pane-sized `ui.Surface`; each `paint` builds the
//! bounded visible-window subtree (one node per painted cell or run), paints
//! it once, and copies only the rectangles the parts recorded as painted into
//! the host frame with `CellGrid.blitSub`. Records are cell-granular, so a
//! part that paints only a few cells does not overwrite the editor background
//! around them.
//!
//! The two editor line grids remain cell content. They are the documented
//! exceptions in the migration plan: this surface is composited next to them,
//! never over them. Rebuilding the visible chrome window per frame is a
//! bounded migration step, like the shared `domViewSurface.BodySurface`; it is
//! O(viewport cells), not O(model size), and the document arena is reused.
const std = @import("std");
const ui = @import("ui");

/// A rectangle of cells the canvas wrote. Coordinates are surface-relative.
pub const Rect = struct {
    x: usize,
    y: usize,
    w: usize,
    h: usize,
};

/// Builds absolutely positioned nodes inside one part container and records
/// the cells it painted so `Surface.blit` can copy exactly those cells.
pub const Canvas = struct {
    allocator: std.mem.Allocator,
    document: *ui.Document,
    base_root: *ui.Node,
    root: *ui.Node,
    rects: *std.ArrayList(Rect),
    origin_x: usize = 0,
    origin_y: usize = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        document: *ui.Document,
        root: *ui.Node,
        rects: *std.ArrayList(Rect),
    ) Canvas {
        return .{
            .allocator = allocator,
            .document = document,
            .base_root = root,
            .root = root,
            .rects = rects,
        };
    }

    /// Starts one clipped chrome-part container at pane-relative `x`/`y`.
    /// Following `cell`/`text`/`background` calls use part-local coordinates;
    /// the recorded blit rectangles are translated back to the pane.
    pub fn part(self: *Canvas, class_name: []const u8, x: usize, y: usize, width: usize, height: usize) !*ui.Node {
        const node = try self.document.createElement(.div);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(y) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .overflow = .hidden,
        });
        try node.setAttribute("class", class_name);
        _ = try self.base_root.appendChild(node);
        self.root = node;
        self.origin_x = x;
        self.origin_y = y;
        return node;
    }

    /// A solid cell background, recorded as one rectangle.
    pub fn background(self: *Canvas, x: usize, y: usize, width: usize, height: usize, color: ui.Color) !void {
        if (width == 0 or height == 0) return;
        const node = try self.document.createElement(.div);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(y) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .background = color,
        });
        _ = try self.root.appendChild(node);
        try self.mark(x, y, width, height);
    }

    /// One cell-sized glyph with optional background and pointer shape.
    pub fn cell(
        self: *Canvas,
        x: usize,
        y: usize,
        cp: u21,
        color: ui.Color,
        background_color: ?ui.Color,
        pointer: ui.Pointer,
    ) !void {
        var buffer: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(cp, &buffer) catch return;
        try self.text(x, y, buffer[0..@as(usize, length)], 1, color, background_color, pointer);
    }

    /// A single-line text run of `width` cells.
    pub fn text(
        self: *Canvas,
        x: usize,
        y: usize,
        value: []const u8,
        width: usize,
        color: ui.Color,
        background_color: ?ui.Color,
        pointer: ui.Pointer,
    ) !void {
        if (width == 0 or value.len == 0) return;
        const span = try self.document.createElement(.span);
        try span.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(y) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            // Preserve the single space glyph the overview lanes paint in
            // empty rows; `nowrap` would collapse whitespace.
            .white_space = .pre,
            .overflow = .hidden,
            .background = background_color,
            .pointer = pointer,
        });
        const text_node = try self.document.createText(value);
        try text_node.setStyle(.{ .color = color });
        _ = try span.appendChild(text_node);
        _ = try self.root.appendChild(span);
        try self.mark(x, y, width, 1);
    }

    /// A horizontal run of the same glyph, kept to one text node.
    pub fn run(self: *Canvas, x: usize, y: usize, cp: u21, cells: usize, color: ui.Color) !void {
        if (cells == 0) return;
        var glyph: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(cp, &glyph) catch return;
        const byte_length = @as(usize, length);
        const bytes = try self.allocator.alloc(u8, byte_length * cells);
        defer self.allocator.free(bytes);
        for (0..cells) |index| {
            @memcpy(bytes[index * byte_length ..][0..byte_length], glyph[0..byte_length]);
        }
        try self.text(x, y, bytes, cells, color, null, .default);
    }

    fn mark(self: *Canvas, x: usize, y: usize, width: usize, height: usize) !void {
        if (width == 0 or height == 0) return;
        try self.rects.append(self.allocator, .{
            .x = self.origin_x + x,
            .y = self.origin_y + y,
            .w = width,
            .h = height,
        });
    }
};

/// One retained, pane-sized surface shared by all diff chrome parts.
pub const Surface = struct {
    allocator: std.mem.Allocator,
    surface: ?ui.Surface = null,
    rects: std.ArrayList(Rect) = .empty,

    pub fn init(allocator: std.mem.Allocator) Surface {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Surface) void {
        if (self.surface) |*surface| surface.deinit();
        self.surface = null;
        self.rects.deinit(self.allocator);
    }

    /// Clears the document and installs a full-pane transparent root.
    /// Returns null for a zero-area pane.
    pub fn begin(self: *Surface, width: usize, height: usize) !?Canvas {
        if (width == 0 or height == 0) return null;
        if (self.surface) |*surface| {
            try surface.resize(width, height);
        } else {
            self.surface = try ui.Surface.init(self.allocator, .{ .cols = width, .rows = height });
        }
        const surface = &self.surface.?;
        const doc = surface.document();
        // Retain the document and its root across paints; rebuild only the
        // bounded chrome children. `doc.clear()` would recycle every node and
        // reset focus/hover even when the visible chrome is unchanged.
        const root = doc.root orelse blk: {
            const created = try doc.createElement(.div);
            doc.setRoot(created);
            break :blk created;
        };
        root.clearChildren();
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .overflow = .hidden,
        });
        self.rects.clearRetainingCapacity();
        return Canvas.init(self.allocator, doc, root, &self.rects);
    }

    /// Lays out and paints the prepared chrome tree once.
    pub fn paint(self: *Surface) !void {
        const surface = if (self.surface) |*value| value else return;
        try surface.paintFrame();
    }

    /// Copies every recorded (painted) rectangle into `grid` at the pane
    /// origin. `blitSub` handles clipping at the frame edges.
    pub fn blit(self: *Surface, grid: *ui.CellGrid, x: usize, y: usize) !void {
        const surface = if (self.surface) |*value| value else return;
        for (self.rects.items) |rect| {
            try grid.blitSub(surface.grid(), x + rect.x, y + rect.y, rect.x, rect.y, rect.w, rect.h);
        }
    }

    pub fn document(self: *Surface) ?*ui.Document {
        if (self.surface) |*value| return value.document();
        return null;
    }

    pub fn pointerAt(self: *Surface, col: usize, row: usize) !?ui.Pointer {
        const surface = if (self.surface) |*value| value else return null;
        return surface.pointerAt(col, row);
    }
};
