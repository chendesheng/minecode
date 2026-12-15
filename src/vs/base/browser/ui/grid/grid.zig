// Port of the portable split-tree behavior of
// `src/vs/base/browser/ui/grid/grid.ts`.
//
// The browser grid owns DOM views, drag/drop and sash elements. This port keeps
// the parts the terminal workbench needs: oriented splits with a ratio, branch
// demotion when the last view leaves a branch, and rect assignment for a
// viewport. Rendering and hit-testing stay in the TUI layer.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");

pub const Orientation = enum { horizontal, vertical };

/// The serialized form of a Grid uses alternating branch orientations.
/// `size` is the extent in the parent SplitView. A leaf's data is supplied by
/// the view serializer. The terminal measures the same extents in cells.
pub fn SerializedNode(comptime T: type) type {
    return struct {
        const Self = @This();
        size: f64,
        maximized: bool = false,
        visible: bool = true,
        data: union(enum) { leaf: T, branch: []Self },

        // Leaf payloads are owned by the caller.
        pub fn deinit(self: Self, allocator: Allocator) void {
            if (self.data == .branch) {
                for (self.data.branch) |child| child.deinit(allocator);
                allocator.free(self.data.branch);
            }
        }

        pub fn jsonStringify(self: Self, writer: *std.json.Stringify) std.json.Stringify.Error!void {
            try writer.beginObject();
            try writer.objectField("type");
            try writer.write(@tagName(self.data));
            try writer.objectField("data");
            switch (self.data) {
                .branch => |children| try writer.write(children),
                .leaf => |value| try writer.write(value),
            }
            try writer.objectField("size");
            try writer.write(self.size);
            if (!self.visible) {
                try writer.objectField("visible");
                try writer.write(false);
            } else if (self.maximized) {
                try writer.objectField("maximized");
                try writer.write(true);
            }
            try writer.endObject();
        }

        pub fn jsonParseFromValue(allocator: Allocator, value: std.json.Value, options: std.json.ParseOptions) std.json.ParseFromValueError!Self {
            const Header = struct { type: enum { leaf, branch }, size: f64, maximized: bool = false, visible: bool = true };
            var header_options = options;
            header_options.ignore_unknown_fields = true;
            const header = try std.json.innerParseFromValue(Header, allocator, value, header_options);
            if (!std.math.isFinite(header.size) or header.size < 0) return error.InvalidNumber;
            const data = value.object.get("data") orelse return error.MissingField;
            return .{
                .size = header.size,
                .maximized = header.maximized,
                .visible = header.visible,
                .data = switch (header.type) {
                    .leaf => .{ .leaf = try std.json.innerParseFromValue(T, allocator, data, options) },
                    .branch => .{ .branch = try std.json.innerParseFromValue([]Self, allocator, data, options) },
                },
            };
        }

        fn map(self: Self, comptime U: type, allocator: Allocator, context: anytype, comptime convert: anytype) !SerializedNode(U) {
            switch (self.data) {
                .leaf => |value| return .{ .size = self.size, .maximized = self.maximized, .visible = self.visible, .data = .{ .leaf = try convert(context, value) } },
                .branch => |children| {
                    const nodes = try allocator.alloc(SerializedNode(U), children.len);
                    errdefer allocator.free(nodes);
                    var count: usize = 0;
                    errdefer for (nodes[0..count]) |child| child.deinit(allocator);
                    for (children) |child| {
                        nodes[count] = try child.map(U, allocator, context, convert);
                        count += 1;
                    }
                    return .{ .size = self.size, .visible = self.visible, .data = .{ .branch = nodes } };
                },
            }
        }
    };
}

pub fn SerializedGrid(comptime T: type) type {
    return struct {
        root: SerializedNode(T),
        /// Upstream Orientation.VERTICAL = 0, HORIZONTAL = 1.
        orientation: u1,
        width: f64,
        height: f64,

        pub fn map(self: @This(), comptime U: type, allocator: Allocator, context: anytype, comptime convert: anytype) !SerializedGrid(U) {
            return .{
                .orientation = self.orientation,
                .width = self.width,
                .height = self.height,
                .root = try self.root.map(U, allocator, context, convert),
            };
        }
    };
}

pub fn Node(comptime T: type) type {
    comptime {
        if (@typeInfo(T) != .pointer) @compileError("Grid views must be pointer types");
    }
    return struct {
        const Self = @This();

        kind: union(enum) {
            leaf: T,
            split: Split,
        },
        rect: ui.Rect = .{},
        did_layout: bool = false,

        /// GridView branch constraints add along the split axis and take the
        /// largest child constraint across it.
        pub fn minimumWidth(self: *const Self, leaf_width: usize, gutter: usize) usize {
            return switch (self.kind) {
                .leaf => leaf_width,
                .split => |split| blk: {
                    const first = split.first.minimumWidth(leaf_width, gutter);
                    const second = split.second.minimumWidth(leaf_width, gutter);
                    break :blk if (split.direction == .horizontal) first + gutter + second else @max(first, second);
                },
            };
        }

        /// Same branch constraint as minimumWidth along the vertical axis.
        pub fn minimumHeight(self: *const Self, leaf_height: usize, gutter: usize) usize {
            return switch (self.kind) {
                .leaf => leaf_height,
                .split => |split| blk: {
                    const first = split.first.minimumHeight(leaf_height, gutter);
                    const second = split.second.minimumHeight(leaf_height, gutter);
                    break :blk if (split.direction == .vertical) first + gutter + second else @max(first, second);
                },
            };
        }

        /// Distribute each binary SplitView and recurse into its child branches.
        /// This is the terminal grid subset of GridView.distributeViewSizes(true).
        pub fn distributeViewSizes(self: *Self) void {
            switch (self.kind) {
                .leaf => {},
                .split => |*split| {
                    split.ratio = 0.5;
                    split.first.distributeViewSizes();
                    split.second.distributeViewSizes();
                },
            }
        }

        pub const Split = struct {
            direction: Orientation,
            ratio: f64,
            proportional_layout: bool = false,
            first: *Self,
            second: *Self,
        };
    };
}

/// GridView uses n-ary branches. Flatten consecutive binary terminal splits on
/// the same axis when saving and rebuild the equivalent SplitViews on restore.
pub const Direction = enum {
    up,
    right,
    down,
    left,

    fn opposite(direction: Direction) Direction {
        return switch (direction) {
            .up => .down,
            .right => .left,
            .down => .up,
            .left => .right,
        };
    }
};

const Boundary = struct { offset: ui.LayoutUnit, start: ui.LayoutUnit, end: ui.LayoutUnit };

fn getBoxBoundary(box: ui.Rect, direction: Direction) Boundary {
    return switch (direction) {
        .up, .down => .{ .offset = if (direction == .up) box.y else box.bottom(), .start = box.x, .end = box.right() },
        .left, .right => .{ .offset = if (direction == .left) box.x else box.right(), .start = box.y, .end = box.bottom() },
    };
}

/// Shared edge/interval test used when the grid boxes have already been
/// materialized by their layout owner.
pub fn boxesAdjacent(source: ui.Rect, target: ui.Rect, direction: Direction) bool {
    const boundary = getBoxBoundary(source, direction);
    const edge = getBoxBoundary(target, direction.opposite());
    return edge.offset.raw == boundary.offset.raw and edge.start.raw < boundary.end.raw and boundary.start.raw < edge.end.raw;
}

/// The glyph fallback reserves a cell for a sash. Extend its first child to the
/// second child's leading edge when comparing boundaries, so both share the
/// same edge as in the browser grid. Painting still uses each node's own rect.
fn childBoxes(box: ui.Rect, split: anytype) [2]ui.Rect {
    var first = box;
    var second = box;
    switch (split.direction) {
        .horizontal => {
            second.x = split.second.rect.x;
            first.w = second.x.sub(box.x);
            second.w = box.right().sub(second.x);
        },
        .vertical => {
            second.y = split.second.rect.y;
            first.h = second.y.sub(box.y);
            second.h = box.bottom().sub(second.y);
        },
    }
    return .{ first, second };
}

fn getViewBox(comptime T: type, node: *const Node(T), box: ui.Rect, view: T) ?ui.Rect {
    return switch (node.kind) {
        .leaf => |leaf| if (leaf == view) box else null,
        .split => |split| blk: {
            const boxes = childBoxes(box, split);
            break :blk getViewBox(T, split.first, boxes[0], view) orelse getViewBox(T, split.second, boxes[1], view);
        },
    };
}

fn findAdjacentBoxLeafNodes(comptime T: type, node: *const Node(T), box: ui.Rect, direction: Direction, boundary: Boundary, allocator: Allocator, result: *std.ArrayList(T)) !void {
    switch (node.kind) {
        .split => |split| {
            const boxes = childBoxes(box, split);
            try findAdjacentBoxLeafNodes(T, split.first, boxes[0], direction, boundary, allocator, result);
            try findAdjacentBoxLeafNodes(T, split.second, boxes[1], direction, boundary, allocator, result);
        },
        .leaf => |view| {
            const edge = getBoxBoundary(box, direction);
            if (edge.offset.raw == boundary.offset.raw and edge.start.raw < boundary.end.raw and boundary.start.raw < edge.end.raw)
                try result.append(allocator, view);
        },
    }
}

pub fn getNeighborViews(comptime T: type, allocator: Allocator, root: *const Node(T), view: T, direction: Direction, wrap: bool) ![]T {
    if (!root.did_layout) return error.GridNotLaidOut;
    const box = getViewBox(T, root, root.rect, view) orelse return error.ViewNotFound;
    var boundary = getBoxBoundary(box, direction);
    if (wrap and boundary.offset.raw == getBoxBoundary(root.rect, direction).offset.raw)
        boundary.offset = getBoxBoundary(root.rect, direction.opposite()).offset;

    var result: std.ArrayList(T) = .empty;
    defer result.deinit(allocator);
    try findAdjacentBoxLeafNodes(T, root, root.rect, direction.opposite(), boundary, allocator, &result);
    return result.toOwnedSlice(allocator);
}

pub fn SerializableGrid(comptime View: type, comptime Data: type) type {
    return struct {
        const Tree = Node(View);
        const Saved = SerializedNode(Data);

        pub fn serialize(allocator: Allocator, root: *const Tree, maximized: ?View, context: anytype, comptime toJSON: anytype) !SerializedGrid(Data) {
            const orientation = if (root.kind == .split) root.kind.split.direction else .vertical;
            return .{
                .width = root.rect.floatW(),
                .height = root.rect.floatH(),
                .orientation = @intFromBool(orientation == .horizontal),
                .root = try serializeBranch(allocator, root, orientation, maximized, context, toJSON),
            };
        }

        fn serializeBranch(allocator: Allocator, root: *const Tree, axis: Orientation, maximized: ?View, context: anytype, comptime toJSON: anytype) anyerror!Saved {
            var children: std.ArrayList(Saved) = .empty;
            errdefer {
                for (children.items) |child| child.deinit(allocator);
                children.deinit(allocator);
            }
            try appendChild(allocator, &children, root, axis, maximized, context, toJSON);
            const visible = for (children.items) |child| {
                if (child.visible) break true;
            } else false;
            return .{ .size = extent(root.rect, orthogonal(axis)), .visible = visible, .data = .{ .branch = try children.toOwnedSlice(allocator) } };
        }

        fn appendChild(allocator: Allocator, children: *std.ArrayList(Saved), node: *const Tree, axis: Orientation, maximized: ?View, context: anytype, comptime toJSON: anytype) anyerror!void {
            switch (node.kind) {
                .leaf => |view| try children.append(allocator, .{
                    .size = extent(node.rect, axis),
                    .maximized = view == maximized,
                    .data = .{ .leaf = try toJSON(context, view) },
                }),
                .split => |split| {
                    if (split.direction == axis) {
                        try appendChild(allocator, children, split.first, axis, maximized, context, toJSON);
                        try appendChild(allocator, children, split.second, axis, maximized, context, toJSON);
                    } else {
                        const child = try serializeBranch(allocator, node, split.direction, maximized, context, toJSON);
                        errdefer child.deinit(allocator);
                        try children.append(allocator, child);
                    }
                },
            }
        }

        pub fn deserialize(allocator: Allocator, saved: SerializedGrid(Data), context: anytype, comptime fromJSON: anytype) !*Tree {
            if (saved.root.data != .branch or !std.math.isFinite(saved.width) or !std.math.isFinite(saved.height) or saved.width < 0 or saved.height < 0)
                return error.InvalidGrid;
            const rect: ui.Rect = ui.Rect.fromFloats(0, 0, saved.width, saved.height);
            return restoreNode(allocator, saved.root, if (saved.orientation == 1) .horizontal else .vertical, rect, context, fromJSON);
        }

        fn restoreNode(allocator: Allocator, saved: Saved, axis: Orientation, rect: ui.Rect, context: anytype, comptime fromJSON: anytype) anyerror!*Tree {
            switch (saved.data) {
                .leaf => |value| return initNode(View, allocator, try fromJSON(context, value, saved.maximized)),
                .branch => |children| {
                    if (children.len == 0) return error.InvalidGrid;
                    var total: f64 = 0;
                    for (children) |child| {
                        if (!std.math.isFinite(child.size) or child.size < 0) return error.InvalidGrid;
                        total += child.size;
                    }
                    const gap = if (children.len == 1) 0 else @max(0, extent(rect, axis) - total) / @as(f64, @floatFromInt(children.len - 1));
                    var prefix_size = children[0].size;
                    var prefix = try restoreNode(allocator, children[0], orthogonal(axis), resized(rect, axis, prefix_size), context, fromJSON);
                    errdefer deinitRoot(View, allocator, prefix);
                    for (children[1..], 1..) |child, index| {
                        const next = try restoreNode(allocator, child, orthogonal(axis), resized(rect, axis, child.size), context, fromJSON);
                        errdefer deinitRoot(View, allocator, next);
                        const parent = try allocator.create(Tree);
                        const available = prefix_size + child.size;
                        const ratio = if (available == 0) @as(f64, @floatFromInt(index)) / @as(f64, @floatFromInt(index + 1)) else prefix_size / available;
                        parent.* = .{ .kind = .{ .split = .{ .first = prefix, .second = next, .direction = axis, .ratio = ratio, .proportional_layout = true } } };
                        prefix_size = available + gap;
                        prefix = parent;
                    }
                    return prefix;
                },
            }
        }

        fn extent(rect: ui.Rect, axis: Orientation) f64 {
            return if (axis == .horizontal) rect.floatW() else rect.floatH();
        }

        fn resized(rect: ui.Rect, axis: Orientation, size: f64) ui.Rect {
            return if (axis == .horizontal) ui.Rect.fromFloats(0, 0, size, rect.floatH()) else ui.Rect.fromFloats(0, 0, rect.floatW(), size);
        }

        fn orthogonal(axis: Orientation) Orientation {
            return if (axis == .horizontal) .vertical else .horizontal;
        }
    };
}

pub fn Grid(comptime T: type) type {
    const View = Node(T);
    return struct {
        const Self = @This();

        allocator: Allocator,
        root: *View,

        pub fn init(allocator: Allocator, first: T) !Self {
            return .{ .allocator = allocator, .root = try initLeaf(T, allocator, first) };
        }

        pub fn deinit(self: *Self) void {
            deinitNode(T, self.allocator, self.root);
        }

        /// Replaces the leaf holding `target` with a split containing the old
        /// leaf and a new leaf for `new_view`.
        pub fn split(self: *Self, target: T, direction: Orientation, new_view: T) !void {
            const leaf = findLeafIn(T, self.root, target) orelse return error.ViewNotFound;
            const new_leaf = try initLeaf(T, self.allocator, new_view);
            errdefer deinitNode(T, self.allocator, new_leaf);

            const split_node = try self.allocator.create(View);
            errdefer self.allocator.destroy(split_node);
            split_node.* = .{
                .kind = .{ .split = .{
                    .direction = direction,
                    .ratio = 0.5,
                    .first = leaf,
                    .second = new_leaf,
                } },
                .rect = leaf.rect,
            };

            if (self.root == leaf) {
                self.root = split_node;
            } else if (!replaceChild(T, self.root, leaf, split_node)) {
                return error.ViewNotFound;
            }
        }

        pub fn findLeaf(self: *Self, target: T) ?*View {
            return findLeafIn(T, self.root, target);
        }

        /// Removes a leaf and promotes its sibling, mirroring Grid's branch
        /// demotion. The root leaf is kept.
        pub fn remove(self: *Self, target: T) bool {
            if (self.root.kind == .leaf) return false;
            return removeFrom(T, self.allocator, self.root, target);
        }

        /// Assigns a rectangle to every leaf. `gap_context`/`gap` decide the
        /// gutter between the two sides of a split.
        pub fn layout(
            self: *Self,
            rect: ui.Rect,
            gap_context: anytype,
            comptime gap: fn (@TypeOf(gap_context), Orientation, ui.Rect) f64,
        ) void {
            layoutNode(T, self.root, rect, gap_context, gap, 0);
        }
    };
}

pub fn initNode(comptime T: type, allocator: Allocator, value: T) !*Node(T) {
    return initLeaf(T, allocator, value);
}

pub fn deinitRoot(comptime T: type, allocator: Allocator, root: *Node(T)) void {
    deinitNode(T, allocator, root);
}

pub fn splitRoot(
    comptime T: type,
    allocator: Allocator,
    root: **Node(T),
    target: T,
    direction: Orientation,
    new_view: T,
    new_first: bool,
) !void {
    const leaf = findLeafIn(T, root.*, target) orelse return error.ViewNotFound;
    const new_leaf = try initLeaf(T, allocator, new_view);
    errdefer deinitNode(T, allocator, new_leaf);

    const split_node = try allocator.create(Node(T));
    errdefer allocator.destroy(split_node);
    split_node.* = .{
        .kind = .{ .split = .{
            .direction = direction,
            .ratio = 0.5,
            .first = if (new_first) new_leaf else leaf,
            .second = if (new_first) leaf else new_leaf,
        } },
        .rect = leaf.rect,
    };

    if (root.* == leaf) {
        root.* = split_node;
    } else if (!replaceChild(T, root.*, leaf, split_node)) {
        return error.ViewNotFound;
    }
}

pub fn findLeaf(comptime T: type, root: *Node(T), target: T) ?*Node(T) {
    return findLeafIn(T, root, target);
}

pub fn removeRoot(comptime T: type, allocator: Allocator, root: **Node(T), target: T) bool {
    if (root.*.kind == .leaf) return false;
    return removeFrom(T, allocator, root.*, target);
}

/// Moves an existing leaf next to another leaf without destroying either.
/// `direction` is the split orientation; `new_first` places the moved leaf
/// before the target. Mirrors the part of `Grid.moveView` the terminal's
/// binary tree needs.
pub fn moveRoot(
    comptime T: type,
    allocator: Allocator,
    root: **Node(T),
    source: T,
    target: T,
    direction: Orientation,
    new_first: bool,
) !void {
    if (source == target) return error.ViewNotFound;
    const source_leaf = findLeafIn(T, root.*, source) orelse return error.ViewNotFound;
    const target_leaf = findLeafIn(T, root.*, target) orelse return error.ViewNotFound;
    if (source_leaf == target_leaf) return error.ViewNotFound;
    if (root.* == source_leaf) return error.LastView;

    const split_node = try allocator.create(Node(T));
    errdefer allocator.destroy(split_node);
    if (!detachFrom(T, allocator, root.*, source)) return error.ViewNotFound;

    // Detaching can promote the target's parent into another node, so re-find
    // its live leaf before building the new split.
    const current_target = findLeafIn(T, root.*, target) orelse return error.ViewNotFound;
    split_node.* = .{
        .kind = .{ .split = .{
            .direction = direction,
            .ratio = 0.5,
            .first = if (new_first) source_leaf else current_target,
            .second = if (new_first) current_target else source_leaf,
        } },
        .rect = current_target.rect,
    };

    if (root.* == current_target) {
        root.* = split_node;
    } else if (!replaceChild(T, root.*, current_target, split_node)) {
        return error.ViewNotFound;
    }
}

/// Like `removeFrom`, but keeps the removed leaf alive for re-insertion.
fn detachFrom(comptime T: type, allocator: Allocator, node: *Node(T), target: T) bool {
    switch (node.kind) {
        .leaf => return false,
        .split => |*split| {
            const first_matches = split.first.kind == .leaf and split.first.kind.leaf == target;
            const second_matches = split.second.kind == .leaf and split.second.kind.leaf == target;
            if (first_matches or second_matches) {
                const keep = if (first_matches) split.second else split.first;
                node.* = keep.*;
                allocator.destroy(keep);
                return true;
            }
            return detachFrom(T, allocator, split.first, target) or
                detachFrom(T, allocator, split.second, target);
        },
    }
}

pub fn layoutRoot(
    comptime T: type,
    root: *Node(T),
    rect: ui.Rect,
    gap_context: anytype,
    comptime gap: fn (@TypeOf(gap_context), Orientation, ui.Rect) f64,
) void {
    layoutNode(T, root, rect, gap_context, gap, 0);
}

fn initLeaf(comptime T: type, allocator: Allocator, value: T) !*Node(T) {
    const node = try allocator.create(Node(T));
    node.* = .{ .kind = .{ .leaf = value } };
    return node;
}

fn deinitNode(comptime T: type, allocator: Allocator, node: *Node(T)) void {
    switch (node.kind) {
        .leaf => {},
        .split => |split| {
            deinitNode(T, allocator, split.first);
            deinitNode(T, allocator, split.second);
        },
    }
    allocator.destroy(node);
}

fn findLeafIn(comptime T: type, node: *Node(T), target: T) ?*Node(T) {
    switch (node.kind) {
        .leaf => |value| return if (value == target) node else null,
        .split => |split| {
            if (findLeafIn(T, split.first, target)) |found| return found;
            return findLeafIn(T, split.second, target);
        },
    }
}

fn replaceChild(comptime T: type, node: *Node(T), target: *Node(T), replacement: *Node(T)) bool {
    switch (node.kind) {
        .leaf => return false,
        .split => |*split| {
            if (split.first == target) {
                split.first = replacement;
                return true;
            }
            if (split.second == target) {
                split.second = replacement;
                return true;
            }
            return replaceChild(T, split.first, target, replacement) or
                replaceChild(T, split.second, target, replacement);
        },
    }
}

fn removeFrom(comptime T: type, allocator: Allocator, node: *Node(T), target: T) bool {
    switch (node.kind) {
        .leaf => return false,
        .split => |*split| {
            const first_matches = split.first.kind == .leaf and split.first.kind.leaf == target;
            const second_matches = split.second.kind == .leaf and split.second.kind.leaf == target;
            if (first_matches or second_matches) {
                const keep = if (first_matches) split.second else split.first;
                const removed = if (first_matches) split.first else split.second;
                // Promote the sibling's contents into this node, then release
                // only the sibling container.
                node.* = keep.*;
                allocator.destroy(keep);
                allocator.destroy(removed);
                return true;
            }
            return removeFrom(T, allocator, split.first, target) or
                removeFrom(T, allocator, split.second, target);
        },
    }
}

const SplitRects = struct { first: ui.Rect, second: ui.Rect };

pub fn splitRects(rect: ui.Rect, direction: Orientation, ratio: f64, gutter: f64) SplitRects {
    const extent = if (direction == .horizontal) rect.floatW() else rect.floatH();
    return splitRectsAt(rect, direction, @floor(@max(extent - gutter, 0) * ratio), gutter);
}

/// Assigns the two adjacent grid views using the first view's SplitView size.
pub fn splitRectsAt(rect: ui.Rect, direction: Orientation, first_size: f64, gutter: f64) SplitRects {
    const Unit = ui.LayoutUnit;
    const gap = Unit.fromFloat(gutter);
    const requested = Unit.fromFloat(first_size);
    switch (direction) {
        .horizontal => {
            const available = rect.w.sub(gap).max(Unit.zero);
            const first_width = requested.clamp(Unit.zero, available);
            return .{
                .first = .{ .x = rect.x, .y = rect.y, .w = first_width, .h = rect.h },
                .second = .{ .x = rect.x.add(first_width).add(gap), .y = rect.y, .w = available.sub(first_width), .h = rect.h },
            };
        },
        .vertical => {
            const available = rect.h.sub(gap).max(Unit.zero);
            const first_height = requested.clamp(Unit.zero, available);
            return .{
                .first = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = first_height },
                .second = .{ .x = rect.x, .y = rect.y.add(first_height).add(gap), .w = rect.w, .h = available.sub(first_height) },
            };
        },
    }
}

pub fn layoutNode(
    comptime T: type,
    node: *Node(T),
    rect: ui.Rect,
    gap_context: anytype,
    comptime gap: fn (@TypeOf(gap_context), Orientation, ui.Rect) f64,
    leaf_minimum_width: usize,
) void {
    node.did_layout = true;
    node.rect = rect;
    switch (node.kind) {
        .leaf => {},
        .split => |split| {
            const gutter = gap(gap_context, split.direction, rect);
            const extent = if (split.direction == .horizontal) rect.floatW() else rect.floatH();
            const share = @max(extent - gutter, 0) * split.ratio;
            var positions = splitRectsAt(rect, split.direction, if (split.proportional_layout) @round(share) else @floor(share), gutter);
            if (leaf_minimum_width != 0 and split.direction == .horizontal) {
                const first: f64 = @floatFromInt(split.first.minimumWidth(leaf_minimum_width, @intFromFloat(gutter)));
                const second: f64 = @floatFromInt(split.second.minimumWidth(leaf_minimum_width, @intFromFloat(gutter)));
                if (rect.floatW() >= first + gutter + second) {
                    positions = splitRectsAt(rect, .horizontal, std.math.clamp(positions.first.floatW(), first, rect.floatW() - gutter - second), gutter);
                }
            }
            layoutNode(T, split.first, positions.first, gap_context, gap, leaf_minimum_width);
            layoutNode(T, split.second, positions.second, gap_context, gap, leaf_minimum_width);
        },
    }
}
