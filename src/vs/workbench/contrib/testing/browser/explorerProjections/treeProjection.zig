// Port of the hierarchical test explorer projection in
// src/vs/workbench/contrib/testing/browser/explorerProjections/treeProjection.ts.
// Stable per-test identities are projected into the shared ObjectTree on
// collection diff events. As in index.ts, a lone populated controller contributes
// its children directly. List mode reuses the ID map and tree diff, projecting
// only leaves underneath their controller (listProjection.ts).
const std = @import("std");
const test_id = @import("../../common/testId.zig");
const Collection = @import("../../common/mainThreadTestCollection.zig").MainThreadTestCollection;
const Allocator = std.mem.Allocator;

pub const Element = struct { id: []const u8 };
pub const Tree = @import("../../../../../base/browser/ui/tree/objectTree.zig").ObjectTree(*Element);

pub const TreeProjection = struct {
    allocator: Allocator,
    flat: bool = false,
    nodes: std.StringHashMapUnmanaged(*Element) = .empty,

    pub fn deinit(self: *TreeProjection) void {
        var iterator = self.nodes.valueIterator();
        while (iterator.next()) |node| self.destroy(node.*);
        self.nodes.deinit(self.allocator);
    }

    fn destroy(self: *TreeProjection, node: *Element) void {
        self.allocator.free(node.id);
        self.allocator.destroy(node);
    }

    pub fn identity(_: *anyopaque, node: *Element) []const u8 {
        return node.id;
    }

    pub fn apply(self: *TreeProjection, tree: *Tree, collection: *Collection) !void {
        for (collection.items.keys()) |id| {
            if (self.nodes.contains(id)) continue;
            const node = try self.allocator.create(Element);
            errdefer self.allocator.destroy(node);
            const owned = try self.allocator.dupe(u8, id);
            errdefer self.allocator.free(owned);
            node.* = .{ .id = owned };
            try self.nodes.put(self.allocator, node.id, node);
        }

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var children: std.StringArrayHashMapUnmanaged(std.ArrayList(*Element)) = .empty;
        var roots: std.ArrayList(*Element) = .empty;
        for (collection.items.keys()) |id| {
            const node = self.nodes.get(id).?;
            if (test_id.parent(id)) |parent_id| {
                const list = try children.getOrPut(a, parent_id);
                if (!list.found_existing) list.value_ptr.* = .empty;
                try list.value_ptr.append(a, node);
            } else try roots.append(a, node);
        }
        if (self.flat) {
            var leaves: @TypeOf(children) = .empty;
            for (collection.items.keys()) |id| {
                if (test_id.parent(id) == null or children.contains(id)) continue;
                const list = try leaves.getOrPut(a, test_id.root(id));
                if (!list.found_existing) list.value_ptr.* = .empty;
                try list.value_ptr.append(a, self.nodes.get(id).?);
            }
            children = leaves;
        }
        var populated: usize = 0;
        for (roots.items) |root| {
            if (!children.contains(root.id)) continue;
            roots.items[populated] = root;
            populated += 1;
        }
        const top = if (populated == 1) children.get(roots.items[0].id).?.items else roots.items[0..populated];
        const projected = try elements(a, top, &children, collection);
        try tree.model.setChildrenWithOptions(null, projected, .{
            .diff_identity_provider = .{ .context = self, .get_id = identity },
            .diff_depth = std.math.maxInt(usize),
        });
        try tree.view.refresh();
        // The tree has detached removed nodes before their ids are freed.
        var removed: std.ArrayList([]const u8) = .empty;
        var iterator = self.nodes.iterator();
        while (iterator.next()) |entry| {
            if (!collection.items.contains(entry.key_ptr.*)) try removed.append(a, entry.key_ptr.*);
        }
        for (removed.items) |id| {
            const node = self.nodes.fetchRemove(id).?.value;
            self.destroy(node);
        }
    }

    fn elements(a: Allocator, nodes: []const *Element, children: *const std.StringArrayHashMapUnmanaged(std.ArrayList(*Element)), collection: *Collection) ![]const Tree.Element {
        const result = try a.alloc(Tree.Element, nodes.len);
        for (nodes, result) |node, *element| {
            const item = collection.getItem(node.id).?;
            const descendants = if (children.get(node.id)) |value| value.items else &.{};
            element.* = .{
                .element = node,
                .children = try elements(a, descendants, children, collection),
                .collapsible = descendants.len > 0 or item.expand != .not_expandable,
                .collapse_state = if (test_id.parent(node.id) == null or @import("../../common/testTypes.zig").field(item.item(), "error") != .null)
                    .preserve_or_expanded
                else
                    .preserve_or_collapsed,
            };
        }
        return result;
    }
};
