// Port of
// `src/vs/editor/contrib/inlineCompletions/browser/model/graph.ts`.
//
// The graph stores outgoing edges by node and removes one edge per detected
// cycle during a depth-first walk, matching the upstream cycle-breaking rule.
const std = @import("std");

pub fn DirectedGraph(comptime T: type) type {
    return struct {
        const Self = @This();
        const NodeMap = std.AutoHashMapUnmanaged(T, void);
        const EdgeList = std.ArrayListUnmanaged(T);
        const Edge = struct { from: T, to: T };

        allocator: std.mem.Allocator,
        nodes: NodeMap = .empty,
        edges: std.AutoHashMapUnmanaged(T, EdgeList) = .empty,

        pub const FromOptions = struct {
            context: *anyopaque,
            get_outgoing: *const fn (*anyopaque, T, std.mem.Allocator) anyerror![]const T,
        };

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn from(allocator: std.mem.Allocator, nodes: []const T, options: FromOptions) !Self {
            var graph = Self.init(allocator);
            errdefer graph.deinit();
            for (nodes) |node| try graph.nodes.put(allocator, node, {});
            for (nodes) |node| {
                const outgoing = try options.get_outgoing(options.context, node, allocator);
                defer allocator.free(outgoing);
                if (outgoing.len == 0) continue;
                const list = try graph.edges.getOrPut(allocator, node);
                if (!list.found_existing) list.value_ptr.* = .empty;
                for (outgoing) |target| {
                    if (!contains(list.value_ptr.*.items, target)) try list.value_ptr.*.append(allocator, target);
                }
            }
            return graph;
        }

        pub fn deinit(self: *Self) void {
            var iterator = self.edges.valueIterator();
            while (iterator.next()) |edges| edges.deinit(self.allocator);
            self.edges.deinit(self.allocator);
            self.nodes.deinit(self.allocator);
            self.* = undefined;
        }

        /// Removes one edge per detected cycle and returns the nodes that
        /// closed a cycle.
        pub fn removeCycles(self: *Self) ![]const T {
            var found: std.ArrayListUnmanaged(T) = .empty;
            errdefer found.deinit(self.allocator);
            var visited: NodeMap = .empty;
            defer visited.deinit(self.allocator);
            var recursion: NodeMap = .empty;
            defer recursion.deinit(self.allocator);
            var to_remove: std.ArrayListUnmanaged(Edge) = .empty;
            defer to_remove.deinit(self.allocator);

            var iterator = self.nodes.keyIterator();
            while (iterator.next()) |node| {
                if (!visited.contains(node.*)) try self.dfs(node.*, &visited, &recursion, &to_remove, &found);
            }
            for (to_remove.items) |edge| {
                if (self.edges.getPtr(edge.from)) |edges| {
                    if (std.mem.indexOfScalar(T, edges.items, edge.to)) |index| _ = edges.orderedRemove(index);
                }
            }
            return found.toOwnedSlice(self.allocator);
        }

        pub fn getOutgoing(self: *const Self, node: T, allocator: std.mem.Allocator) ![]const T {
            const edges = self.edges.get(node) orelse return allocator.alloc(T, 0);
            return allocator.dupe(T, edges.items);
        }

        fn dfs(self: *Self, node: T, visited: *NodeMap, recursion: *NodeMap, to_remove: *std.ArrayListUnmanaged(Edge), found: *std.ArrayListUnmanaged(T)) !void {
            try visited.put(self.allocator, node, {});
            try recursion.put(self.allocator, node, {});
            const edges = self.edges.getPtr(node);
            if (edges) |list| {
                for (list.items) |neighbor| {
                    if (!visited.contains(neighbor)) {
                        try self.dfs(neighbor, visited, recursion, to_remove, found);
                    } else if (recursion.contains(neighbor)) {
                        try found.append(self.allocator, neighbor);
                        try to_remove.append(self.allocator, .{ .from = node, .to = neighbor });
                    }
                }
            }
            _ = recursion.remove(node);
        }

        fn contains(items: []const T, value: T) bool {
            return std.mem.indexOfScalar(T, items, value) != null;
        }
    };
}

test "directed graph reports outgoing edges and removes cycles" {
    const allocator = std.testing.allocator;
    const Graph = DirectedGraph(u32);
    const source = struct {
        fn get(_: *anyopaque, node: u32, arena: std.mem.Allocator) ![]const u32 {
            return switch (node) {
                1 => arena.dupe(u32, &.{ 2, 3 }),
                2 => arena.dupe(u32, &.{3}),
                3 => arena.dupe(u32, &.{1}),
                else => arena.alloc(u32, 0),
            };
        }
    };
    var graph = try Graph.from(allocator, &.{ 1, 2, 3 }, .{ .context = undefined, .get_outgoing = source.get });
    defer graph.deinit();
    const first = try graph.getOutgoing(1, allocator);
    defer allocator.free(first);
    try std.testing.expectEqual(@as(usize, 2), first.len);
    const cycles = try graph.removeCycles();
    defer allocator.free(cycles);
    try std.testing.expectEqual(@as(usize, 1), cycles.len);
    try std.testing.expectEqual(@as(u32, 1), cycles[0]);
    const after = try graph.getOutgoing(3, allocator);
    defer allocator.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "directed graph keeps acyclic edges" {
    const allocator = std.testing.allocator;
    const Graph = DirectedGraph(u32);
    const source = struct {
        fn get(_: *anyopaque, node: u32, arena: std.mem.Allocator) ![]const u32 {
            return switch (node) {
                1 => arena.dupe(u32, &.{2}),
                2 => arena.dupe(u32, &.{3}),
                else => arena.alloc(u32, 0),
            };
        }
    };
    var graph = try Graph.from(allocator, &.{ 1, 2, 3 }, .{ .context = undefined, .get_outgoing = source.get });
    defer graph.deinit();
    const cycles = try graph.removeCycles();
    defer allocator.free(cycles);
    try std.testing.expectEqual(@as(usize, 0), cycles.len);
    const edges = try graph.getOutgoing(2, allocator);
    defer allocator.free(edges);
    try std.testing.expectEqual(@as(u32, 3), edges[0]);
}
