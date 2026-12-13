//! DOM parts for the diff gutter, toolbar, moved-block connectors and overview ruler.
const std = @import("std");
const ui = @import("ui");

pub const Canvas = struct {
    allocator: std.mem.Allocator,
    document: *ui.Document,
    base_root: *ui.Node,
    root: *ui.Node,

    pub fn init(
        allocator: std.mem.Allocator,
        document: *ui.Document,
        root: *ui.Node,
    ) Canvas {
        return .{
            .allocator = allocator,
            .document = document,
            .base_root = root,
            .root = root,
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
};

pub const Chrome = struct {
    allocator: std.mem.Allocator,
    body: @import("../../../../base/browser/ui/viewBody.zig").ViewBody = .{},

    pub fn init(allocator: std.mem.Allocator) Chrome {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Chrome) void {
        self.body.deinit();
    }

    pub fn begin(self: *Chrome, x: usize, y: usize, width: usize, height: usize) !?Canvas {
        if (width == 0 or height == 0) return null;
        const root = try self.body.update(x, y, width, height, null);
        root.setPointerEvents(false);
        return Canvas.init(self.allocator, root.ownerDocument(), root);
    }
};
