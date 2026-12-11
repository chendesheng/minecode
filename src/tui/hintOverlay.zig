// TUI-specific focus hints (F4). This is not a VS Code upstream feature: it
// traverses the terminal DOM, measures visible focusable/interactive elements
// and renders a DOM label overlay above the workbench. Editor word hints are
// built from the same overlay but collect only the active editor area.
const std = @import("std");
const ui = @import("ui");
const tree_css = @import("../vs/base/browser/ui/tree/media/tree_css.zig");

pub const Area = enum { activitybar, sidebar, editor, panel, statusbar };

pub const Action = union(enum) {
    none,
    area: Area,
    click: ui.Rect,
    dom: struct { rect: ui.Rect, focusable: bool },
    word: @import("../vs/editor/common/core/range.zig").Range,
};

pub const HintNode = struct {
    rect: ui.Rect,
    action: Action = .none,
    children: []const *HintNode = &.{},
    label: [2]u8 = undefined,
    label_len: u8 = 0,
    label_x: usize = 0,
    label_y: usize = 0,
    matched_len: u8 = 0,

    pub fn hasChildren(self: *const HintNode) bool {
        return self.children.len != 0;
    }
};

const Candidate = struct {
    node: *ui.Node,
    rect: ui.Rect,
};

fn rectIsEmpty(rect: ui.Rect) bool {
    return rect.floatW() <= 0 or rect.floatH() <= 0;
}

fn rectCenterInside(rect: ui.Rect, area: ui.Rect) bool {
    const x = rect.floatX() + rect.floatW() / 2;
    const y = rect.floatY() + rect.floatH() / 2;
    return x >= area.floatX() and x < area.floatX() + area.floatW() and y >= area.floatY() and y < area.floatY() + area.floatH();
}

fn displayVisible(doc: *ui.Document, node: *const ui.Node) bool {
    var current: ?*const ui.Node = node;
    while (current) |candidate| : (current = candidate.parent) {
        if (candidate.isElement()) {
            const style = doc.computedStyle(candidate);
            if (style.display == .none or style.visibility != .visible) return false;
        }
    }
    return true;
}

fn hasMouseListener(node: *const ui.Node) bool {
    for (node.listenerItems()) |entry| {
        if (entry.removed) continue;
        const listener = entry.listener;
        if (listener.mouse_down != null or listener.mouse_up != null or listener.click != null or listener.dblclick != null) return true;
    }
    return false;
}

fn isCandidate(doc: *ui.Document, node: *ui.Node) bool {
    if (!node.isElement()) return false;
    const element = node.asElementConst();
    if (!element.focusable and
        node.style().pointer != .pointer and
        !node.hasClass(tree_css.Class.monaco_tl_row) and
        !hasMouseListener(node))
    {
        return false;
    }
    if (!displayVisible(doc, node)) return false;
    const rect = node.boundingRect();
    return !rectIsEmpty(rect);
}

fn collectCandidates(doc: *ui.Document, allocator: std.mem.Allocator, area: ui.Rect) !std.ArrayList(Candidate) {
    var result: std.ArrayList(Candidate) = .empty;
    errdefer result.deinit(allocator);
    const root = doc.root orelse return result;
    var stack: std.ArrayList(*ui.Node) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);
    while (stack.pop()) |node| {
        if (isCandidate(doc, node)) {
            const rect = node.boundingRect();
            if (rectCenterInside(rect, area)) try result.append(allocator, .{ .node = node, .rect = rect });
        }
        var children = ui.dom.children(node);
        while (children.next()) |child| try stack.append(allocator, child);
    }
    return result;
}

fn nodeDepth(node: *const ui.Node) usize {
    var depth: usize = 0;
    var current: ?*const ui.Node = node;
    while (current) |value| : (current = value.parent) depth += 1;
    return depth;
}

fn isAncestor(ancestor: *const ui.Node, node: *const ui.Node) bool {
    var current: ?*const ui.Node = node;
    while (current) |value| : (current = value.parent) {
        if (value == ancestor) return true;
    }
    return false;
}

fn lowestCommonAncestor(a: *ui.Node, b: *ui.Node) *ui.Node {
    var left: ?*ui.Node = a;
    var right: ?*ui.Node = b;
    var left_depth = nodeDepth(a);
    var right_depth = nodeDepth(b);
    while (left_depth > right_depth) : (left_depth -= 1) left = left.?.parent;
    while (right_depth > left_depth) : (right_depth -= 1) right = right.?.parent;
    while (left != right) {
        left = left.?.parent orelse return a;
        right = right.?.parent orelse return a;
    }
    return left orelse a;
}

fn makeLeaf(allocator: std.mem.Allocator, node: *ui.Node, rect: ui.Rect) !*HintNode {
    const result = try allocator.create(HintNode);
    result.* = .{
        .rect = rect,
        .action = .{ .dom = .{ .rect = rect, .focusable = node.isFocusable() } },
    };
    return result;
}

fn buildChild(allocator: std.mem.Allocator, child: *ui.Node, candidates: []const Candidate) anyerror!?*HintNode {
    if (candidates.len == 1 and candidates[0].node == child) {
        return try makeLeaf(allocator, child, candidates[0].rect);
    }
    return try buildContainer(allocator, child, candidates);
}

fn buildContainer(allocator: std.mem.Allocator, node: *ui.Node, candidates: []const Candidate) anyerror!?*HintNode {
    if (candidates.len == 0) return null;
    if (candidates.len == 1 and candidates[0].node == node) {
        return try makeLeaf(allocator, node, candidates[0].rect);
    }

    var groups = std.AutoHashMap(*ui.Node, std.ArrayList(Candidate)).init(allocator);
    defer {
        var iterator = groups.valueIterator();
        while (iterator.next()) |list| list.deinit(allocator);
        groups.deinit();
    }
    for (candidates) |candidate| {
        var child = candidate.node;
        while (child.parent) |parent| {
            if (parent == node) break;
            child = parent;
        }
        const entry = try groups.getOrPut(child);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(allocator, candidate);
    }

    if (groups.count() == 0) return null;
    if (groups.count() == 1) {
        var iterator = groups.iterator();
        const entry = iterator.next().?;
        return try buildChild(allocator, entry.key_ptr.*, entry.value_ptr.items);
    }

    var children: std.ArrayList(*HintNode) = .empty;
    defer children.deinit(allocator);
    var iterator = groups.iterator();
    while (iterator.next()) |entry| {
        if (try buildChild(allocator, entry.key_ptr.*, entry.value_ptr.items)) |built| {
            try children.append(allocator, built);
        }
    }
    if (children.items.len == 0) return null;
    if (children.items.len == 1) return children.items[0];

    const result = try allocator.create(HintNode);
    result.* = .{
        .rect = node.boundingRect(),
        .children = try children.toOwnedSlice(allocator),
    };
    return result;
}

/// Build the direct child groups for a measured workbench area. Returns an
/// empty slice when the area has no interactive descendants.
pub fn buildAreaChildren(allocator: std.mem.Allocator, doc: *ui.Document, area: ui.Rect) ![]const *HintNode {
    var candidates = try collectCandidates(doc, allocator, area);
    defer candidates.deinit(allocator);
    if (candidates.items.len == 0) return &.{};

    var lca = candidates.items[0].node;
    for (candidates.items[1..]) |candidate| {
        lca = lowestCommonAncestor(lca, candidate.node);
    }
    if (candidates.items.len == 1) {
        const leaf = try makeLeaf(allocator, candidates.items[0].node, candidates.items[0].rect);
        const single = try allocator.alloc(*HintNode, 1);
        single[0] = leaf;
        return single;
    }
    const built = try buildContainer(allocator, lca, candidates.items) orelse return &.{};
    if (built.hasChildren()) return built.children;
    const single = try allocator.alloc(*HintNode, 1);
    single[0] = built;
    return single;
}

const alphabet = "abcdefghijklmnopqrstuvwxyz";

fn encodeLabel(index: usize, len: usize) [2]u8 {
    var label: [2]u8 = .{ 0, 0 };
    var value = index;
    var position = len;
    while (position > 0) {
        position -= 1;
        label[position] = alphabet[value % alphabet.len];
        value /= alphabet.len;
    }
    return label;
}

/// Vimium shortest-first allocation, prefix-free. One-character labels are
/// used while the level fits; above that the short tier shrinks so no label is
/// a prefix of a longer one. Levels larger than 676 targets are capped.
fn assignLabels(allocator: std.mem.Allocator, nodes: []const *HintNode, min_label_len: u8) !usize {
    const count = @min(nodes.len, 676);
    if (count == 0) return 0;
    if (min_label_len >= 2) {
        for (nodes[0..count], 0..) |node, index| {
            node.label = encodeLabel(index, 2);
            node.label_len = 2;
        }
        return count;
    }
    if (count <= 26) {
        for (nodes[0..count], 0..) |node, index| {
            node.label = encodeLabel(index, 1);
            node.label_len = 1;
        }
        return count;
    }
    const short_count = (676 - count) / (alphabet.len - 1);
    for (nodes[0..short_count], 0..) |node, index| {
        node.label = encodeLabel(index, 1);
        node.label_len = 1;
    }
    const long_offset = short_count * alphabet.len;
    for (nodes[short_count..count], 0..) |node, index| {
        node.label = encodeLabel(long_offset + index, 2);
        node.label_len = 2;
    }
    _ = allocator;
    return count;
}

pub const Overlay = struct {
    base_allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    doc: ?*ui.Document = null,
    root: ?*ui.Node = null,
    roots: []const *HintNode = &.{},
    path: std.ArrayList(*HintNode) = .empty,
    level: []const *HintNode = &.{},
    typed: [2]u8 = .{ 0, 0 },
    typed_len: u8 = 0,
    cols: usize = 0,
    rows: usize = 0,
    foreground: ui.Color = .{ .r = 0, .g = 0, .b = 0 },
    background: ui.Color = .{ .r = 240, .g = 200, .b = 60 },
    pending_action: Action = .none,
    min_label_len: u8 = 1,
    on_close_context: ?*anyopaque = null,
    on_close: ?*const fn (context: *anyopaque) void = null,
    active: bool = false,

    pub fn init(base_allocator: std.mem.Allocator) Overlay {
        return .{
            .base_allocator = base_allocator,
            .arena = std.heap.ArenaAllocator.init(base_allocator),
        };
    }

    pub fn deinit(self: *Overlay) void {
        self.on_close = null;
        self.on_close_context = null;
        self.close();
        self.path.deinit(self.base_allocator);
        self.arena.deinit();
    }

    pub fn allocator(self: *Overlay) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn start(self: *Overlay, doc: *ui.Document, cols: usize, rows: usize, foreground: ui.Color, background: ui.Color) !void {
        self.close();
        _ = self.arena.reset(.retain_capacity);
        self.doc = doc;
        self.cols = cols;
        self.rows = rows;
        self.foreground = foreground;
        self.background = background;
        self.roots = &.{};
        self.level = &.{};
        self.path.clearRetainingCapacity();
        self.typed_len = 0;
        self.pending_action = .none;
        self.min_label_len = 1;

        const root = try doc.createElement(.div);
        errdefer root.remove();
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .z_index = 1000,
        });
        root.asElement().focusable = true;
        root.asElement().tab_index = -1;
        root.setPointerEvents(true);
        try root.addEventListener(.{ .context = self, .key_down = onKeyDown, .mouse_down = onMouseDown });
        if (doc.root) |viewport| _ = try viewport.appendChild(root);
        self.root = root;
        self.active = true;
        _ = root.focus();
    }

    pub fn show(self: *Overlay, roots: []const *HintNode) !void {
        self.roots = roots;
        self.path.clearRetainingCapacity();
        self.typed_len = 0;
        try self.renderLevel();
    }

    pub fn close(self: *Overlay) void {
        const was_active = self.active;
        if (self.root) |root| {
            root.remove();
            self.root = null;
        }
        if (self.doc) |doc| doc.blur();
        self.active = false;
        self.level = &.{};
        self.roots = &.{};
        self.path.clearRetainingCapacity();
        self.typed_len = 0;
        if (was_active) {
            if (self.on_close) |close_fn| close_fn(self.on_close_context orelse return);
        }
    }

    pub fn setCloseListener(self: *Overlay, context: *anyopaque, callback: *const fn (context: *anyopaque) void) void {
        self.on_close_context = context;
        self.on_close = callback;
    }

    pub fn takeAction(self: *Overlay) ?Action {
        if (self.pending_action == .none) return null;
        const action = self.pending_action;
        self.pending_action = .none;
        return action;
    }

    fn onMouseDown(context: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *Overlay = @ptrCast(@alignCast(context.?));
        self.close();
    }

    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *Overlay = @ptrCast(@alignCast(context.?));
        event.preventDefault();
        event.stopPropagation();
        switch (event.key) {
            .tab, .backtab, .escape, .f4, .page_up, .page_down => {
                self.close();
                return;
            },
            .backspace => {
                if (self.typed_len > 0) {
                    self.typed_len -= 1;
                    self.renderLevel() catch self.close();
                    return;
                }
                if (self.path.items.len > 0) {
                    _ = self.path.pop();
                    self.renderLevel() catch self.close();
                } else {
                    self.close();
                }
                return;
            },
            .char => |codepoint| {
                if (codepoint < 0x80) self.pushCharacter(@intCast(codepoint), event.mods);
            },
            .text => |text| {
                if (text.len == 1) self.pushCharacter(text[0], event.mods);
            },
            else => {},
        }
    }

    fn pushCharacter(self: *Overlay, byte: u8, mods: ui.Modifiers) void {
        if (mods.ctrl or mods.alt or mods.shift) return;
        if (byte < 'a' or byte > 'z') return;
        if (self.typed_len >= 2) return;
        self.typed[self.typed_len] = byte;
        self.typed_len += 1;
        self.matchPrefix();
    }

    fn matchPrefix(self: *Overlay) void {
        for (self.level) |node| {
            if (node.label_len != self.typed_len) continue;
            if (std.mem.eql(u8, node.label[0..node.label_len], self.typed[0..self.typed_len])) {
                self.commit(node);
                return;
            }
        }
        if (self.typed_len == 1) {
            for (self.level) |node| {
                if (node.label_len > 1 and node.label[0] == self.typed[0]) {
                    self.renderLevel() catch self.close();
                    return;
                }
            }
        }
        self.close();
    }

    fn commit(self: *Overlay, node: *HintNode) void {
        if (node.hasChildren()) {
            self.path.append(self.base_allocator, node) catch {
                self.close();
                return;
            };
            self.typed_len = 0;
            self.renderLevel() catch self.close();
            return;
        }
        self.pending_action = node.action;
        self.close();
    }

    fn renderLevel(self: *Overlay) !void {
        const root = self.root orelse return;
        root.clearChildren();
        const nodes = if (self.path.getLastOrNull()) |parent| parent.children else self.roots;
        if (nodes.len == 0) {
            self.close();
            return;
        }
        const occupied = try self.base_allocator.alloc(bool, self.cols * self.rows);
        defer self.base_allocator.free(occupied);
        @memset(occupied, false);

        var placed: std.ArrayList(*HintNode) = .empty;
        defer placed.deinit(self.base_allocator);
        for (nodes) |node| {
            const rect = node.rect;
            if (rectIsEmpty(rect)) continue;
            var x: usize = rect.x.snap();
            const y: usize = rect.y.snap();
            if (x >= self.cols or y >= self.rows) continue;
            const width: usize = 2;
            while (x + width > self.cols and x > 0) x -= 1;
            var offset: usize = 0;
            while (offset + width <= self.cols - x and occupied[y * self.cols + x + offset]) offset += 1;
            if (offset + width > self.cols - x) continue;
            x += offset;
            for (x..x + width) |cell| occupied[y * self.cols + cell] = true;
            node.label_x = x;
            node.label_y = y;
            try placed.append(self.base_allocator, node);
            if (placed.items.len == 676) break;
        }
        const count = try assignLabels(self.base_allocator, placed.items, self.min_label_len);
        placed.shrinkRetainingCapacity(count);
        self.level = try self.allocator().dupe(*HintNode, placed.items);

        for (self.level) |node| {
            var matched: u8 = 0;
            if (self.typed_len > 0 and node.label_len >= self.typed_len and
                std.mem.eql(u8, node.label[0..self.typed_len], self.typed[0..self.typed_len]))
            {
                matched = self.typed_len;
            }
            node.matched_len = matched;
            const span = try root.document.createElement(.span);
            try span.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(node.label_x) },
                .top = .{ .cells = @floatFromInt(node.label_y) },
                .width = .{ .cells = @floatFromInt(node.label_len) },
                .height = .{ .cells = 1 },
                .background = self.background,
                .color = self.foreground,
                .bold = true,
                .white_space = .nowrap,
                .dim = self.typed_len > 0 and matched == 0,
            });
            if (matched > 0) {
                const prefix = try span.appendText(node.label[0..matched]);
                try prefix.setStyle(.{
                    .background = self.foreground,
                    .color = self.background,
                    .bold = true,
                });
                if (matched < node.label_len) {
                    _ = try span.appendText(node.label[matched..node.label_len]);
                }
            } else {
                _ = try span.appendText(node.label[0..node.label_len]);
            }
            _ = try root.appendChild(span);
        }
    }
};

test "hint overlay labels start single-character and stay prefix-free" {
    var nodes: [27]HintNode = undefined;
    var pointers: [27]*HintNode = undefined;
    for (&nodes, 0..) |*node, index| {
        node.* = .{ .rect = ui.Rect.fromFloats(0, 0, 1, 1) };
        pointers[index] = node;
    }
    const count = try assignLabels(std.testing.allocator, &pointers, 1);
    try std.testing.expectEqual(@as(usize, 27), count);
    var singles: usize = 0;
    for (nodes[0..count]) |node| {
        if (node.label_len == 1) singles += 1;
        for (nodes[0..count]) |other| {
            if (@intFromPtr(&node) == @intFromPtr(&other)) continue;
            if (other.label_len > node.label_len) {
                try std.testing.expect(!std.mem.startsWith(u8, other.label[0..other.label_len], node.label[0..node.label_len]));
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 25), singles);
}

test "hint overlay can require two-character labels" {
    var nodes: [3]HintNode = undefined;
    var pointers: [3]*HintNode = undefined;
    for (&nodes, 0..) |*node, index| {
        node.* = .{ .rect = ui.Rect.fromFloats(0, 0, 1, 1) };
        pointers[index] = node;
    }
    const count = try assignLabels(std.testing.allocator, &pointers, 2);
    try std.testing.expectEqual(@as(usize, 3), count);
    for (nodes[0..count]) |node| try std.testing.expectEqual(@as(u8, 2), node.label_len);
}
