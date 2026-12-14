//! Vimium-style keyboard hint overlay widget.
//!
//! Traverses a `Document` for visible interactive/focusable elements, allocates
//! shortest-first prefix-free labels (1-2 ASCII letters, up to 676 targets),
//! places non-overlapping label spans in a `z_index = 1000` overlay root, and
//! commits the matched target's payload (`Action`) on completion.

const std = @import("std");
const dom = @import("../dom/dom.zig");
const event_mod = @import("../dom/event.zig");
const style_mod = @import("../style/style.zig");

const Document = dom.Document;
const Node = dom.Node;
const Rect = style_mod.Rect;
const Color = style_mod.Color;
const KeyEvent = event_mod.KeyEvent;
const MouseEvent = event_mod.MouseEvent;
const Modifiers = event_mod.Modifiers;

pub const DomCandidate = struct {
    node: *Node,
    rect: Rect,
    focusable: bool,
};

pub const ExtraCandidateFn = *const fn (node: *const Node) bool;

pub fn HintNode(comptime Action: type) type {
    return struct {
        rect: Rect,
        action: Action,
        label: [2]u8 = undefined,
        label_len: u8 = 0,
        label_x: usize = 0,
        label_y: usize = 0,
        matched_len: u8 = 0,
    };
}

fn rectIsEmpty(rect: Rect) bool {
    return rect.floatW() <= 0 or rect.floatH() <= 0;
}

fn rectCenterInside(rect: Rect, area: Rect) bool {
    const x = rect.floatX() + rect.floatW() / 2;
    const y = rect.floatY() + rect.floatH() / 2;
    return x >= area.floatX() and x < area.floatX() + area.floatW() and y >= area.floatY() and y < area.floatY() + area.floatH();
}

fn displayVisible(doc: *Document, node: *const Node) bool {
    var current: ?*const Node = node;
    while (current) |candidate| : (current = candidate.parent) {
        if (candidate.isElement()) {
            const style = doc.computedStyle(candidate);
            if (style.display == .none or style.visibility != .visible) return false;
        }
    }
    return true;
}

fn hasMouseListener(node: *const Node) bool {
    for (node.listenerItems()) |entry| {
        if (entry.removed) continue;
        const listener = entry.listener;
        if (listener.mouse_down != null or listener.mouse_up != null or listener.click != null or listener.dblclick != null) return true;
    }
    return false;
}

fn isCandidate(doc: *Document, node: *Node, extra: ?ExtraCandidateFn) bool {
    if (!node.isElement()) return false;
    // Only the element declaring the pointer is a target. Descendants
    // inheriting its cursor should not get duplicate hints.
    const pointer = node.style().pointer orelse doc.mergedClassStyle(node.classList()).pointer;
    const is_extra = if (extra) |predicate| predicate(node) else false;
    if (!node.isFocusableFlag() and pointer != .pointer and !is_extra and !hasMouseListener(node)) {
        return false;
    }
    if (!displayVisible(doc, node)) return false;
    const rect = node.boundingRect();
    return !rectIsEmpty(rect);
}

/// Collects visible focusable/interactive DOM nodes inside `viewport`, sorted
/// smallest-area-first and deduplicated by snapped top-left cell (up to 676).
pub fn collectDomTargets(
    allocator: std.mem.Allocator,
    doc: *Document,
    viewport: Rect,
    extra_candidate: ?ExtraCandidateFn,
) ![]DomCandidate {
    const RawCandidate = struct { node: *Node, rect: Rect };
    var candidates: std.ArrayList(RawCandidate) = .empty;
    defer candidates.deinit(allocator);
    const root = doc.root orelse return &.{};
    var stack: std.ArrayList(*Node) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);
    while (stack.pop()) |node| {
        if (isCandidate(doc, node, extra_candidate)) {
            const rect = node.boundingRect();
            if (rectCenterInside(rect, viewport)) try candidates.append(allocator, .{ .node = node, .rect = rect });
        }
        var children = dom.children(node);
        while (children.next()) |child| try stack.append(allocator, child);
    }
    if (candidates.items.len == 0) return &.{};

    // Stable insertion sort keeps traversal order for equal areas/y.
    var i: usize = 1;
    while (i < candidates.items.len) : (i += 1) {
        const key = candidates.items[i];
        const key_area = key.rect.floatW() * key.rect.floatH();
        var j = i;
        while (j > 0) : (j -= 1) {
            const prev = candidates.items[j - 1];
            const prev_area = prev.rect.floatW() * prev.rect.floatH();
            const less = if (key_area != prev_area) key_area < prev_area else key.rect.floatY() < prev.rect.floatY();
            if (!less) break;
            candidates.items[j] = prev;
        }
        candidates.items[j] = key;
    }

    var seen = std.AutoHashMap(u64, void).init(allocator);
    defer seen.deinit();
    var result: std.ArrayList(DomCandidate) = .empty;
    errdefer result.deinit(allocator);
    for (candidates.items) |candidate| {
        const x: usize = candidate.rect.x.snap();
        const y: usize = candidate.rect.y.snap();
        const key = (@as(u64, y) << 32) | @as(u32, @truncate(x));
        const entry = try seen.getOrPut(key);
        if (entry.found_existing) continue;
        try result.append(allocator, .{
            .node = candidate.node,
            .rect = candidate.rect,
            .focusable = candidate.node.isFocusable(),
        });
        if (result.items.len == 676) break;
    }
    return result.toOwnedSlice(allocator);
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
pub fn assignLabels(comptime Action: type, nodes: []const *HintNode(Action), min_label_len: u8) usize {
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
    return count;
}

pub fn Overlay(comptime Action: type) type {
    const NodeType = HintNode(Action);
    return struct {
        const Self = @This();

        base_allocator: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        doc: ?*Document = null,
        root: ?*Node = null,
        roots: []const *NodeType = &.{},
        level: []const *NodeType = &.{},
        typed: [2]u8 = .{ 0, 0 },
        typed_len: u8 = 0,
        cols: usize = 0,
        rows: usize = 0,
        foreground: Color = .{ .r = 0, .g = 0, .b = 0 },
        background: Color = .{ .r = 240, .g = 200, .b = 60 },
        pending_action: ?Action = null,
        min_label_len: u8 = 1,
        on_close_context: ?*anyopaque = null,
        on_close: ?*const fn (context: *anyopaque) void = null,
        active: bool = false,

        pub fn init(base_allocator: std.mem.Allocator) Self {
            return .{
                .base_allocator = base_allocator,
                .arena = std.heap.ArenaAllocator.init(base_allocator),
            };
        }

        pub fn deinit(self: *Self) void {
            self.on_close = null;
            self.on_close_context = null;
            self.close();
            self.arena.deinit();
        }

        pub fn allocator(self: *Self) std.mem.Allocator {
            return self.arena.allocator();
        }

        pub fn start(self: *Self, doc: *Document, cols: usize, rows: usize, foreground: Color, background: Color) !void {
            self.close();
            _ = self.arena.reset(.retain_capacity);
            self.doc = doc;
            self.cols = cols;
            self.rows = rows;
            self.foreground = foreground;
            self.background = background;
            self.roots = &.{};
            self.level = &.{};
            self.typed_len = 0;
            self.pending_action = null;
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
            root.setFocusable(true);
            try root.setTabIndex(-1);
            root.setPointerEvents(true);
            try root.addEventListener(.{ .context = self, .key_down = onKeyDown, .mouse_down = onMouseDown });
            if (doc.root) |viewport| _ = try viewport.appendChild(root);
            self.root = root;
            self.active = true;
            _ = root.focus();
        }

        pub fn show(self: *Self, roots: []const *NodeType) !void {
            self.roots = roots;
            self.typed_len = 0;
            try self.renderLevel();
        }

        pub fn close(self: *Self) void {
            const was_active = self.active;
            if (self.root) |root| {
                root.remove();
                self.root = null;
            }
            if (self.doc) |doc| doc.blur();
            self.active = false;
            self.level = &.{};
            self.roots = &.{};
            self.typed_len = 0;
            if (was_active) {
                if (self.on_close) |close_fn| close_fn(self.on_close_context orelse return);
            }
        }

        pub fn setCloseListener(self: *Self, context: *anyopaque, callback: *const fn (context: *anyopaque) void) void {
            self.on_close_context = context;
            self.on_close = callback;
        }

        pub fn takeAction(self: *Self) ?Action {
            const action = self.pending_action orelse return null;
            self.pending_action = null;
            return action;
        }

        fn onMouseDown(context: ?*anyopaque, _: *MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            self.close();
        }

        fn onKeyDown(context: ?*anyopaque, event: *KeyEvent) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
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
                    self.close();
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

        fn pushCharacter(self: *Self, byte: u8, mods: Modifiers) void {
            if (mods.ctrl or mods.alt or mods.shift) return;
            if (byte < 'a' or byte > 'z') return;
            if (self.typed_len >= 2) return;
            self.typed[self.typed_len] = byte;
            self.typed_len += 1;
            self.matchPrefix();
        }

        fn matchPrefix(self: *Self) void {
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

        fn commit(self: *Self, node: *NodeType) void {
            self.pending_action = node.action;
            self.close();
        }

        fn renderLevel(self: *Self) !void {
            const root = self.root orelse return;
            root.clearChildren();
            const nodes = self.roots;
            if (nodes.len == 0) {
                self.close();
                return;
            }
            const occupied = try self.base_allocator.alloc(bool, self.cols * self.rows);
            defer self.base_allocator.free(occupied);
            @memset(occupied, false);

            var placed: std.ArrayList(*NodeType) = .empty;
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
                while (offset + width <= self.cols - x) {
                    const at = y * self.cols + x + offset;
                    if (!occupied[at] and !occupied[at + 1]) break;
                    offset += 1;
                }
                if (offset + width > self.cols - x) continue;
                x += offset;
                for (x..x + width) |cell| occupied[y * self.cols + cell] = true;
                node.label_x = x;
                node.label_y = y;
                try placed.append(self.base_allocator, node);
                if (placed.items.len == 676) break;
            }
            const count = assignLabels(Action, placed.items, self.min_label_len);
            placed.shrinkRetainingCapacity(count);
            self.level = try self.allocator().dupe(*NodeType, placed.items);

            for (self.level) |node| {
                var matched: u8 = 0;
                if (self.typed_len > 0 and node.label_len >= self.typed_len and
                    std.mem.eql(u8, node.label[0..self.typed_len], self.typed[0..self.typed_len]))
                {
                    matched = self.typed_len;
                }
                node.matched_len = matched;
                const span = try root.ownerDocument().createElement(.span);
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
}
