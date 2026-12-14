//! DOM parts for the diff gutter, toolbar, moved-block connectors and overview ruler.
//! Each paint reconciles retained part and primitive nodes in place instead of
//! clearing the chrome subtree, so unchanged cells keep their DOM identity.
const std = @import("std");
const ui = @import("ui");

const Part = struct {
    node: *ui.Node,
    name: []u8,
    used: bool = false,
};

pub const Canvas = struct {
    allocator: std.mem.Allocator,
    document: *ui.Document,
    base_root: *ui.Node,
    root: *ui.Node,
    chrome: *Chrome,
    current_part: ?*Part = null,
    cursor: ?*ui.Node = null,
    finished: bool = false,

    fn init(
        allocator: std.mem.Allocator,
        document: *ui.Document,
        root: *ui.Node,
        chrome: *Chrome,
    ) Canvas {
        return .{
            .allocator = allocator,
            .document = document,
            .base_root = root,
            .root = root,
            .chrome = chrome,
        };
    }

    fn setStyleIfChanged(node: *ui.Node, style: ui.Style) !void {
        if (!std.meta.eql(node.style(), style)) try node.setStyle(style);
    }

    fn setTextColor(node: *ui.Node, color: ui.Color) !void {
        const paint = ui.style.paintStyleOf(.{ .color = color });
        if (node.paintStyle()) |current| {
            if (std.meta.eql(current.*, paint)) return;
        }
        try node.setStyle(.{ .color = color });
    }

    fn setTextValue(node: *ui.Node, value: []const u8) !void {
        if (std.mem.eql(u8, node.textData(), value)) return;
        try node.setTextContent(value);
    }

    /// Takes the next retained child when it has the requested element type,
    /// otherwise replaces only that slot. Later slots keep their identity.
    fn acquireElement(self: *Canvas, tag: ui.dom.Tag) !*ui.Node {
        if (self.cursor) |slot| {
            if (slot.kind() == .element and slot.tag() == tag) {
                self.cursor = slot.nextSibling();
                return slot;
            }
            const next = slot.nextSibling();
            const node = try self.document.createElement(tag);
            errdefer node.remove();
            _ = try self.root.insertBefore(node, slot);
            slot.remove();
            self.cursor = next;
            return node;
        }
        const node = try self.document.createElement(tag);
        errdefer node.remove();
        _ = try self.root.appendChild(node);
        return node;
    }

    fn ensureTextChild(self: *Canvas, span: *ui.Node) !*ui.Node {
        if (span.firstChild()) |first| {
            if (first.kind() == .text and first.nextSibling() == null) return first;
            span.clearChildren();
        }
        const node = try self.document.createText("");
        errdefer node.remove();
        _ = try span.appendChild(node);
        return node;
    }

    fn finishCurrentPart(self: *Canvas) void {
        if (self.current_part == null) return;
        var child = self.cursor;
        while (child) |current| {
            const next = current.nextSibling();
            current.remove();
            child = next;
        }
        self.current_part = null;
        self.cursor = null;
    }

    /// Starts one clipped chrome-part container at pane-relative `x`/`y`.
    /// Following `cell`/`text`/`background` calls use part-local coordinates;
    /// the recorded blit rectangles are translated back to the pane. Parts and
    /// their primitive children are retained and updated in place.
    pub fn part(self: *Canvas, class_name: []const u8, x: usize, y: usize, width: usize, height: usize) !*ui.Node {
        if (self.finished) return error.CanvasFinished;
        self.finishCurrentPart();
        var selected: ?*Part = null;
        for (self.chrome.parts.items) |entry| {
            if (!entry.used and std.mem.eql(u8, entry.name, class_name)) {
                selected = entry;
                break;
            }
        }
        const entry = selected orelse try self.chrome.createPart(self.base_root, class_name);
        try self.chrome.frame_parts.append(self.allocator, entry);
        entry.used = true;
        const node = entry.node;
        try setStyleIfChanged(node, .{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(y) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .overflow = .hidden,
        });
        const class_value = node.getAttribute("class");
        if (class_value == null or !std.mem.eql(u8, class_value.?, class_name)) {
            try node.setAttribute("class", class_name);
        }
        self.root = node;
        self.current_part = entry;
        self.cursor = node.firstChild();
        return node;
    }

    /// A solid cell background, recorded as one rectangle.
    pub fn background(self: *Canvas, x: usize, y: usize, width: usize, height: usize, color: ui.Color) !void {
        if (width == 0 or height == 0) return;
        const node = try self.acquireElement(.div);
        try setStyleIfChanged(node, .{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(y) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .background = color,
        });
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
        const span = try self.acquireElement(.span);
        try setStyleIfChanged(span, .{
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
        const text_node = try self.ensureTextChild(span);
        try setTextColor(text_node, color);
        try setTextValue(text_node, value);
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

    /// Commits the frame: trims children that the retained primitives did not
    /// consume, disposes removed parts, and puts the surviving parts back in
    /// paint order.
    pub fn finish(self: *Canvas) !void {
        if (self.finished) return;
        self.finishCurrentPart();
        var index: usize = 0;
        while (index < self.chrome.parts.items.len) {
            const entry = self.chrome.parts.items[index];
            if (!entry.used) {
                _ = self.chrome.parts.swapRemove(index);
                entry.node.remove();
                self.allocator.free(entry.name);
                self.allocator.destroy(entry);
            } else {
                index += 1;
            }
        }
        std.debug.assert(self.chrome.parts.items.len == self.chrome.frame_parts.items.len);
        @memcpy(self.chrome.parts.items, self.chrome.frame_parts.items);
        var child = self.base_root.firstChild();
        var same_order = true;
        for (self.chrome.frame_parts.items) |entry| {
            if (child != entry.node) {
                same_order = false;
                break;
            }
            child = child.?.nextSibling();
        }
        if (child != null) same_order = false;
        if (!same_order) {
            for (self.chrome.frame_parts.items) |entry| {
                _ = try self.base_root.appendChild(entry.node);
            }
        }
        self.chrome.frame_parts.clearRetainingCapacity();
        self.finished = true;
    }
};

pub const Chrome = struct {
    allocator: std.mem.Allocator,
    body: @import("../../../../base/browser/ui/viewBody.zig").ViewBody = .{},
    parts: std.ArrayList(*Part) = .empty,
    frame_parts: std.ArrayList(*Part) = .empty,

    pub fn init(allocator: std.mem.Allocator) Chrome {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Chrome) void {
        self.clearParts();
        self.parts.deinit(self.allocator);
        self.frame_parts.deinit(self.allocator);
        self.body.deinit();
    }

    /// Drops the retained chrome subtree without unmounting its body element.
    /// The next paint recreates its parts from the current chrome state.
    pub fn clearParts(self: *Chrome) void {
        for (self.parts.items) |entry| {
            entry.node.remove();
            self.allocator.free(entry.name);
            self.allocator.destroy(entry);
        }
        self.parts.clearRetainingCapacity();
        self.frame_parts.clearRetainingCapacity();
    }

    fn createPart(self: *Chrome, base_root: *ui.Node, class_name: []const u8) !*Part {
        const name = try self.allocator.dupe(u8, class_name);
        errdefer self.allocator.free(name);
        const node = try base_root.ownerDocument().createElement(.div);
        errdefer node.remove();
        const part = try self.allocator.create(Part);
        errdefer self.allocator.destroy(part);
        part.* = .{ .node = node, .name = name };
        try self.parts.append(self.allocator, part);
        errdefer _ = self.parts.pop();
        _ = try base_root.appendChild(node);
        return part;
    }

    pub fn begin(self: *Chrome, x: usize, y: usize, width: usize, height: usize) !?Canvas {
        if (width == 0 or height == 0) return null;
        const root = try self.body.layout(x, y, width, height, null);
        root.setPointerEvents(false);
        for (self.parts.items) |part| part.used = false;
        self.frame_parts.clearRetainingCapacity();
        return Canvas.init(self.allocator, root.ownerDocument(), root, self);
    }
};

fn collectSubtree(node: *ui.Node, allocator: std.mem.Allocator, out: *std.ArrayList(*ui.Node)) !void {
    try out.append(allocator, node);
    var child = node.firstChild();
    while (child) |current| : (child = current.nextSibling()) {
        try collectSubtree(current, allocator, out);
    }
}

const test_color_a: ui.Color = .{ .r = 10, .g = 20, .b = 30 };
const test_color_b: ui.Color = .{ .r = 40, .g = 50, .b = 60 };
const test_color_c: ui.Color = .{ .r = 70, .g = 80, .b = 90 };

fn drawStableChromeFrame(canvas: *Canvas) !void {
    _ = try canvas.part("diff-gutter", 1, 0, 2, 4);
    try canvas.background(0, 0, 2, 4, test_color_a);
    try canvas.cell(0, 1, 'A', test_color_b, test_color_c, .pointer);
    try canvas.text(0, 2, "xy", 2, test_color_b, null, .default);
    try canvas.run(0, 3, '─', 2, test_color_c);
    _ = try canvas.part("diff-overview-ruler", 10, 0, 2, 4);
    try canvas.background(0, 0, 2, 4, test_color_b);
    try canvas.cell(0, 0, ' ', test_color_a, test_color_a, .default);
    try canvas.cell(1, 0, '█', test_color_b, null, .default);
}

test "diff chrome: same-size repaint retains part and primitive nodes" {
    const allocator = std.testing.allocator;
    var win = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer win.deinit();
    const document = win.document();
    const parent = try document.createElement(.div);
    document.setRoot(parent);
    var chrome = Chrome.init(allocator);
    defer chrome.deinit();
    try chrome.body.mount(parent);

    var first = (try chrome.begin(0, 0, 20, 4)).?;
    try drawStableChromeFrame(&first);
    try first.finish();
    const chrome_root = chrome.body.element.?;
    const gutter = chrome_root.firstChild().?;
    const overview = gutter.nextSibling().?;
    try std.testing.expectEqualStrings("diff-gutter", gutter.getAttribute("class").?);
    try std.testing.expectEqualStrings("diff-overview-ruler", overview.getAttribute("class").?);

    var before: std.ArrayList(*ui.Node) = .empty;
    defer before.deinit(allocator);
    try collectSubtree(chrome_root, allocator, &before);
    const live_before = document.liveNodeCount();
    try std.testing.expect(before.items.len > 8);

    var second = (try chrome.begin(0, 0, 20, 4)).?;
    try drawStableChromeFrame(&second);
    try second.finish();

    var after: std.ArrayList(*ui.Node) = .empty;
    defer after.deinit(allocator);
    try collectSubtree(chrome_root, allocator, &after);
    try std.testing.expectEqualSlices(*ui.Node, before.items, after.items);
    try std.testing.expectEqual(live_before, document.liveNodeCount());
    try std.testing.expectEqual(gutter, chrome_root.firstChild().?);
    try std.testing.expectEqual(overview, gutter.nextSibling().?);
}

test "diff chrome: repaint updates geometry and content and disposes removed parts" {
    const allocator = std.testing.allocator;
    var win = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer win.deinit();
    const document = win.document();
    const parent = try document.createElement(.div);
    document.setRoot(parent);
    var chrome = Chrome.init(allocator);
    defer chrome.deinit();
    try chrome.body.mount(parent);

    var first = (try chrome.begin(0, 0, 20, 4)).?;
    _ = try first.part("diff-gutter", 1, 0, 3, 4);
    try first.background(0, 0, 3, 4, test_color_a);
    try first.cell(0, 1, 'A', test_color_a, test_color_b, .default);
    try first.text(0, 2, "old", 3, test_color_a, test_color_b, .default);
    try first.run(0, 3, '─', 3, test_color_b);
    _ = try first.part("diff-overview-ruler", 10, 0, 2, 4);
    try first.background(0, 0, 2, 4, test_color_b);
    try first.cell(0, 0, '█', test_color_a, null, .default);
    try first.cell(1, 0, '█', test_color_a, null, .default);
    try first.finish();

    const chrome_root = chrome.body.element.?;
    const gutter = chrome_root.firstChild().?;
    const overview = gutter.nextSibling().?;
    const gutter_background = gutter.firstChild().?;
    const gutter_cell = gutter_background.nextSibling().?;
    const gutter_text = gutter_cell.nextSibling().?;
    const gutter_run = gutter_text.nextSibling().?;
    const gutter_cell_text = gutter_cell.firstChild().?;
    const gutter_label_text = gutter_text.firstChild().?;
    const overview_background = overview.firstChild().?;
    _ = gutter_run.retain();
    defer gutter_run.release();
    _ = overview.retain();
    defer overview.release();

    var second = (try chrome.begin(2, 1, 18, 5)).?;
    _ = try second.part("diff-overview-ruler", 8, 0, 2, 5);
    try second.background(0, 0, 2, 5, test_color_c);
    try second.cell(0, 0, '▀', test_color_b, test_color_a, .pointer);
    try second.cell(1, 0, '█', test_color_b, null, .default);
    _ = try second.part("diff-gutter", 0, 1, 4, 5);
    try second.background(0, 0, 4, 5, test_color_c);
    try second.cell(0, 1, 'B', test_color_b, test_color_a, .pointer);
    try second.text(0, 2, "new", 4, test_color_b, test_color_a, .pointer);
    try second.finish();

    try std.testing.expectEqual(overview, chrome_root.firstChild().?);
    try std.testing.expectEqual(gutter, overview.nextSibling().?);
    try std.testing.expect(gutter.nextSibling() == null);
    try std.testing.expectEqual(@as(f32, 2), chrome_root.style().left.?.cells);
    try std.testing.expectEqual(@as(f32, 1), chrome_root.style().top.?.cells);
    try std.testing.expectEqual(@as(f32, 18), chrome_root.style().width.?.cells);
    try std.testing.expectEqual(@as(f32, 5), chrome_root.style().height.?.cells);
    try std.testing.expectEqual(@as(f32, 0), gutter.style().left.?.cells);
    try std.testing.expectEqual(@as(f32, 1), gutter.style().top.?.cells);
    try std.testing.expectEqual(@as(f32, 4), gutter.style().width.?.cells);
    try std.testing.expectEqual(@as(f32, 5), gutter.style().height.?.cells);
    try std.testing.expectEqual(@as(f32, 8), overview.style().left.?.cells);
    try std.testing.expectEqual(@as(f32, 5), overview.style().height.?.cells);
    try std.testing.expectEqual(gutter_background, gutter.firstChild().?);
    try std.testing.expectEqual(@as(f32, 4), gutter_background.style().width.?.cells);
    try std.testing.expectEqual(@as(f32, 5), gutter_background.style().height.?.cells);
    try std.testing.expect(std.meta.eql(gutter_background.style().background.?, test_color_c));
    try std.testing.expectEqual(gutter_cell, gutter_background.nextSibling().?);
    try std.testing.expectEqual(ui.Pointer.pointer, gutter_cell.style().pointer.?);
    try std.testing.expect(std.meta.eql(gutter_cell.style().background.?, test_color_a));
    try std.testing.expectEqual(gutter_cell_text, gutter_cell.firstChild().?);
    try std.testing.expectEqualStrings("B", gutter_cell_text.textData());
    try std.testing.expect(std.meta.eql(gutter_cell_text.paintStyle().?.color.?, test_color_b));
    try std.testing.expectEqual(gutter_text, gutter_cell.nextSibling().?);
    try std.testing.expectEqual(@as(f32, 4), gutter_text.style().width.?.cells);
    try std.testing.expectEqual(ui.Pointer.pointer, gutter_text.style().pointer.?);
    try std.testing.expect(std.meta.eql(gutter_text.style().background.?, test_color_a));
    try std.testing.expectEqual(gutter_label_text, gutter_text.firstChild().?);
    try std.testing.expectEqualStrings("new", gutter_label_text.textData());
    try std.testing.expect(std.meta.eql(gutter_label_text.paintStyle().?.color.?, test_color_b));
    try std.testing.expect(gutter_text.nextSibling() == null);
    try std.testing.expect(gutter_run.parent == null);
    try std.testing.expectEqual(overview_background, overview.firstChild().?);
    try std.testing.expectEqual(@as(f32, 5), overview_background.style().height.?.cells);
    try std.testing.expect(std.meta.eql(overview_background.style().background.?, test_color_c));

    var third = (try chrome.begin(2, 1, 18, 5)).?;
    _ = try third.part("diff-gutter", 0, 1, 4, 5);
    try third.background(0, 0, 4, 5, test_color_c);
    try third.cell(0, 1, 'B', test_color_b, test_color_a, .pointer);
    try third.text(0, 2, "new", 4, test_color_b, test_color_a, .pointer);
    try third.finish();
    try std.testing.expect(overview.parent == null);
    try std.testing.expectEqual(gutter, chrome_root.firstChild().?);
    try std.testing.expect(gutter.nextSibling() == null);
}
