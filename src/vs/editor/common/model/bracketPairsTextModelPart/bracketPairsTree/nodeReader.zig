// Port of `src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/nodeReader.ts`.
const std = @import("std");
const ArrayList = std.ArrayList;
const tree = @import("./bracketPairsTree.zig");

/// Finds the longest reusable child at monotonically increasing offsets.
pub const NodeReader = struct {
    allocator: std.mem.Allocator,
    nextNodes: ArrayList(*tree.AstNode),
    offsets: ArrayList(tree.Length),
    idxs: std.ArrayList(usize),
    lastOffset: tree.Length = 0,

    pub fn init(allocator: std.mem.Allocator, root: *tree.AstNode) NodeReader {
        var nextNodes: ArrayList(*tree.AstNode) = .empty;
        nextNodes.append(allocator, root) catch unreachable;
        var offsets: ArrayList(tree.Length) = .empty;
        offsets.append(allocator, 0) catch unreachable;
        return .{
            .allocator = allocator,
            .nextNodes = nextNodes,
            .offsets = offsets,
            .idxs = .empty,
        };
    }

    pub fn deinit(self: *NodeReader) void {
        self.idxs.deinit(self.allocator);
        self.offsets.deinit(self.allocator);
        self.nextNodes.deinit(self.allocator);
    }

    pub fn readLongestNodeAt(self: *NodeReader, offset: tree.Length, opened: tree.SmallImmutableSet, maxCacheableLength: ?tree.Length) ?*tree.AstNode {
        self.lastOffset = offset;
        while (true) {
            const curNode = last(self.nextNodes) orelse return null;
            const curNodeOffset = last(self.offsets).?;
            if (tree.lengthLessThan(offset, curNodeOffset)) return null;
            if (tree.lengthLessThan(curNodeOffset, offset)) {
                if (tree.lengthLessThanEqual(tree.lengthAdd(curNodeOffset, curNode.length), offset)) {
                    self.nextNodeAfterCurrent();
                } else if (getNextChildIdx(curNode, null)) |childIdx| {
                    self.nextNodes.append(self.allocator, curNode.child(childIdx).?) catch unreachable;
                    self.offsets.append(self.allocator, curNodeOffset) catch unreachable;
                    self.idxs.append(self.allocator, childIdx) catch unreachable;
                } else {
                    self.nextNodeAfterCurrent();
                }
            } else {
                const valid = if (maxCacheableLength) |maxLen| tree.lengthLessThan(curNode.length, maxLen) and curNode.canBeReused(opened) else curNode.canBeReused(opened);
                if (valid) {
                    self.nextNodeAfterCurrent();
                    return curNode;
                }
                if (getNextChildIdx(curNode, null)) |childIdx| {
                    self.nextNodes.append(self.allocator, curNode.child(childIdx).?) catch unreachable;
                    self.offsets.append(self.allocator, curNodeOffset) catch unreachable;
                    self.idxs.append(self.allocator, childIdx) catch unreachable;
                } else {
                    self.nextNodeAfterCurrent();
                    return null;
                }
            }
        }
    }

    fn nextNodeAfterCurrent(self: *NodeReader) void {
        while (true) {
            const currentOffset = last(self.offsets);
            const currentNode = last(self.nextNodes);
            _ = self.nextNodes.pop();
            _ = self.offsets.pop();
            if (self.idxs.items.len == 0) break;
            const parent = last(self.nextNodes).?;
            const currentIdx = self.idxs.items[self.idxs.items.len - 1];
            if (getNextChildIdx(parent, currentIdx)) |nextIdx| {
                self.nextNodes.append(self.allocator, parent.child(nextIdx).?) catch unreachable;
                self.offsets.append(self.allocator, tree.lengthAdd(currentOffset.?, currentNode.?.length)) catch unreachable;
                self.idxs.items[self.idxs.items.len - 1] = nextIdx;
                break;
            } else {
                _ = self.idxs.pop();
            }
        }
    }
};

fn last(list: anytype) ?@TypeOf(list.items[0]) {
    if (list.items.len == 0) return null;
    return list.items[list.items.len - 1];
}

fn getNextChildIdx(node: *tree.AstNode, curIdx: ?usize) ?usize {
    var index: usize = if (curIdx) |i| i + 1 else 0;
    while (index < node.childrenLength()) : (index += 1) {
        if (node.child(index) != null) return index;
    }
    return null;
}
