// Port of `src/vs/editor/common/model/pieceTreeTextBuffer/rbTreeBase.ts`.
//
// Adaptations:
// - `SENTINEL` is immutable (no global mutable state): `rbDelete` tracks
//   `x_parent` explicitly so `SENTINEL.parent` is never written.
// - `calculateSubtreeMetadata` combines size and line-feed right-spine walks
//   into a single iterative pass.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Piece = @import("./pieceTreeBase.zig").Piece;
const usizeSub = @import("../../../../base/common/utils.zig").usizeSub;
const usizeAdd = @import("../../../../base/common/utils.zig").usizeAdd;

pub const NodeColor = enum(u8) {
    black = 0,
    red = 1,
};

pub const EMPTY_PIECE: Piece = .{
    .bufferIndex = 0,
    .start = .{ .line = 0, .column = 0 },
    .end = .{ .line = 0, .column = 0 },
    .length = 0,
    .lineFeedCnt = 0,
};

pub const TreeNode = struct {
    parent: *TreeNode,
    left: *TreeNode,
    right: *TreeNode,
    size_left: usize,
    lf_left: usize,
    piece: Piece,
    color: NodeColor,

    fn isLeaf(self: *const TreeNode) bool {
        return self.left == SENTINEL and self.right == SENTINEL;
    }

    fn blackHeight(self: *const TreeNode) usize {
        if (self == SENTINEL) return 0;

        var h: usize = 0;
        var current: *const TreeNode = self;
        while (current != SENTINEL) {
            if (current.color == .black) {
                h += 1;
            }
            current = current.parent;
        }
        return h;
    }

    pub fn iterator(self: *TreeNode) Iterator {
        return Iterator.create(self);
    }

    pub fn next(self: *TreeNode) *TreeNode {
        if (self.right != SENTINEL) {
            return leftest(self.right);
        }

        var node = self;
        while (node.parent != SENTINEL) {
            if (node.parent.left == node) {
                break;
            }

            node = node.parent;
        }

        if (node.parent == SENTINEL) {
            return SENTINEL;
        } else {
            return node.parent;
        }
    }

    pub fn prev(self: *TreeNode) *TreeNode {
        if (self.left != SENTINEL) {
            return rightest(self.left);
        }

        var node = self;
        while (node.parent != SENTINEL) {
            if (node.parent.right == node) {
                break;
            }

            node = node.parent;
        }

        if (node.parent == SENTINEL) {
            return SENTINEL;
        } else {
            return node.parent;
        }
    }

    pub fn initInPlace(node: *TreeNode, p: Piece) void {
        node.* = .{
            .left = SENTINEL,
            .right = SENTINEL,
            .parent = SENTINEL,
            .size_left = 0,
            .lf_left = 0,
            .piece = p,
            .color = .red,
        };
    }

    pub fn create(allocator: Allocator, p: Piece) !*TreeNode {
        const node = try allocator.create(TreeNode);
        initInPlace(node, p);
        return node;
    }

    pub fn detach(self: *TreeNode) void {
        self.parent = undefined;
        self.left = undefined;
        self.right = undefined;
    }
};

pub const Iterator = struct {
    _next: *TreeNode,

    fn create(root: *TreeNode) Iterator {
        return .{
            ._next = leftest(root),
        };
    }

    pub fn next(self: *Iterator) ?*TreeNode {
        if (self._next == SENTINEL) {
            return null;
        }

        const ret = self._next;
        self._next = ret.next();
        return ret;
    }
};

const sentinel_storage: TreeNode = .{
    .parent = @constCast(&sentinel_storage),
    .left = @constCast(&sentinel_storage),
    .right = @constCast(&sentinel_storage),
    .size_left = 0,
    .lf_left = 0,
    .piece = EMPTY_PIECE,
    .color = .black,
};
pub const SENTINEL: *TreeNode = @constCast(&sentinel_storage);

pub fn leftest(node: *TreeNode) *TreeNode {
    var current = node;
    while (current.left != SENTINEL) {
        current = current.left;
    }
    return current;
}

pub fn rightest(node: *TreeNode) *TreeNode {
    var current = node;
    while (current.right != SENTINEL) {
        current = current.right;
    }
    return current;
}

const SubtreeMetadata = struct {
    size: usize,
    lf: usize,
};

fn calculateSubtreeMetadata(start: *const TreeNode) SubtreeMetadata {
    var size: usize = 0;
    var lf: usize = 0;
    var node = start;
    while (node != SENTINEL) {
        size += node.size_left + node.piece.length;
        lf += node.lf_left + node.piece.lineFeedCnt;
        node = node.right;
    }
    return .{ .size = size, .lf = lf };
}

pub fn leftRotate(root: *TreeNode, x: *TreeNode) *TreeNode {
    var newRoot = root;

    const y = x.right;

    // fix size_left
    y.size_left += x.size_left + x.piece.length;
    y.lf_left += x.lf_left + x.piece.lineFeedCnt;
    x.right = y.left;

    if (y.left != SENTINEL) {
        y.left.parent = x;
    }
    y.parent = x.parent;
    if (x.parent == SENTINEL) {
        newRoot = y;
    } else if (x.parent.left == x) {
        x.parent.left = y;
    } else {
        x.parent.right = y;
    }
    y.left = x;
    x.parent = y;

    return newRoot;
}

pub fn rightRotate(root: *TreeNode, y: *TreeNode) *TreeNode {
    var newRoot = root;

    const x = y.left;
    y.left = x.right;
    if (x.right != SENTINEL) {
        x.right.parent = y;
    }
    x.parent = y.parent;

    // fix size_left
    y.size_left -= x.size_left + x.piece.length;
    y.lf_left -= x.lf_left + x.piece.lineFeedCnt;

    if (y.parent == SENTINEL) {
        newRoot = x;
    } else if (y == y.parent.right) {
        y.parent.right = x;
    } else {
        y.parent.left = x;
    }

    x.right = y;
    y.parent = x;

    return newRoot;
}

pub fn rbDelete(root: *TreeNode, z: *TreeNode) *TreeNode {
    var newRoot = root;
    var x: *TreeNode = undefined;
    var y: *TreeNode = undefined;

    if (z.left == SENTINEL) {
        y = z;
        x = y.right;
    } else if (z.right == SENTINEL) {
        y = z;
        x = y.left;
    } else {
        y = leftest(z.right);
        x = y.right;
    }

    if (y == newRoot) {
        newRoot = x;

        // if x is SENTINEL, we are removing the only node
        if (x != SENTINEL) {
            x.color = .black;
            x.parent = SENTINEL;
        }
        z.detach();

        return newRoot;
    }

    const yWasRed = y.color == .red;

    if (y == y.parent.left) {
        y.parent.left = x;
    } else {
        y.parent.right = x;
    }

    var x_parent: *TreeNode = undefined;
    if (y == z) {
        x_parent = y.parent;
        if (x != SENTINEL) {
            x.parent = x_parent;
        }
        recomputeTreeMetadataWithParent(newRoot, x, x_parent);
    } else {
        if (y.parent == z) {
            x_parent = y;
        } else {
            x_parent = y.parent;
        }
        if (x != SENTINEL) {
            x.parent = x_parent;
        }

        // as we make changes to x's hierarchy, update size_left of subtree first
        recomputeTreeMetadataWithParent(newRoot, x, x_parent);

        y.left = z.left;
        y.right = z.right;
        y.parent = z.parent;
        y.color = z.color;

        if (z == newRoot) {
            newRoot = y;
        } else {
            if (z == z.parent.left) {
                z.parent.left = y;
            } else {
                z.parent.right = y;
            }
        }

        if (y.left != SENTINEL) {
            y.left.parent = y;
        }
        if (y.right != SENTINEL) {
            y.right.parent = y;
        }

        // update metadata
        // we replace z with y, so in this sub tree, the length change is z.item.length
        y.size_left = z.size_left;
        y.lf_left = z.lf_left;
        recomputeTreeMetadata(newRoot, y);
    }

    z.detach();

    if (x_parent.left == x) {
        const sub = calculateSubtreeMetadata(x);
        if (sub.size != x_parent.size_left or sub.lf != x_parent.lf_left) {
            const delta = usizeSub(sub.size, x_parent.size_left);
            const lf_delta = usizeSub(sub.lf, x_parent.lf_left);
            x_parent.size_left = sub.size;
            x_parent.lf_left = sub.lf;
            updateTreeMetadata(newRoot, x_parent, delta, lf_delta);
        }
    }

    recomputeTreeMetadata(newRoot, x_parent);

    if (yWasRed) {
        return newRoot;
    }

    var w: *TreeNode = undefined;
    while (x != newRoot and x.color == .black) {
        if (x == x_parent.left) {
            w = x_parent.right;

            if (w.color == .red) {
                w.color = .black;
                x_parent.color = .red;
                newRoot = leftRotate(newRoot, x_parent);
                w = x_parent.right;
            }

            if (w.left.color == .black and w.right.color == .black) {
                w.color = .red;
                x = x_parent;
                x_parent = x.parent;
            } else {
                if (w.right.color == .black) {
                    w.left.color = .black;
                    w.color = .red;
                    newRoot = rightRotate(newRoot, w);
                    w = x_parent.right;
                }

                w.color = x_parent.color;
                x_parent.color = .black;
                w.right.color = .black;
                newRoot = leftRotate(newRoot, x_parent);
                x = newRoot;
            }
        } else {
            w = x_parent.left;

            if (w.color == .red) {
                w.color = .black;
                x_parent.color = .red;
                newRoot = rightRotate(newRoot, x_parent);
                w = x_parent.left;
            }

            if (w.left.color == .black and w.right.color == .black) {
                w.color = .red;
                x = x_parent;
                x_parent = x.parent;
            } else {
                if (w.left.color == .black) {
                    w.right.color = .black;
                    w.color = .red;
                    newRoot = leftRotate(newRoot, w);
                    w = x_parent.left;
                }

                w.color = x_parent.color;
                x_parent.color = .black;
                w.left.color = .black;
                newRoot = rightRotate(newRoot, x_parent);
                x = newRoot;
            }
        }
    }

    if (x != SENTINEL) {
        x.color = .black;
    }

    return newRoot;
}

//      node              node
//     /  \              /  \
//    a   b     ---->   a    b
//                       \
//                        z
//
pub fn insertLeft(root: *TreeNode, node: ?*TreeNode, z: *TreeNode) *TreeNode {
    var newRoot = root;
    const x = newRoot;
    if (x == SENTINEL) {
        newRoot = z;
        z.color = .black;
    } else if (node.?.left == SENTINEL) {
        node.?.left = z;
        z.parent = node.?;
    } else {
        const prevNode = rightest(node.?.left);
        prevNode.right = z;
        z.parent = prevNode;
    }

    return fixInsert(newRoot, z);
}

//
//     node              node
//    /  \              /  \
//   a   b    <----   a    b
//                        /
//                       z
//
pub fn insertRight(root: *TreeNode, node: ?*TreeNode, z: *TreeNode) *TreeNode {
    var newRoot = root;
    const x = newRoot;
    if (x == SENTINEL) {
        newRoot = z;
        z.color = .black;
    } else if (node.?.right == SENTINEL) {
        node.?.right = z;
        z.parent = node.?;
    } else {
        const nextNode = leftest(node.?.right);
        nextNode.left = z;
        z.parent = nextNode;
    }

    return fixInsert(newRoot, z);
}

fn fixInsert(root: *TreeNode, node: *TreeNode) *TreeNode {
    var x = node;
    var newRoot = root;
    recomputeTreeMetadata(newRoot, x);

    while (x != newRoot and x.parent.color == .red) {
        if (x.parent == x.parent.parent.left) {
            const y = x.parent.parent.right;

            if (y.color == .red) {
                x.parent.color = .black;
                y.color = .black;
                x.parent.parent.color = .red;
                x = x.parent.parent;
            } else {
                if (x == x.parent.right) {
                    x = x.parent;
                    newRoot = leftRotate(newRoot, x);
                }

                x.parent.color = .black;
                x.parent.parent.color = .red;
                newRoot = rightRotate(newRoot, x.parent.parent);
            }
        } else {
            const y = x.parent.parent.left;

            if (y.color == .red) {
                x.parent.color = .black;
                y.color = .black;
                x.parent.parent.color = .red;
                x = x.parent.parent;
            } else {
                if (x == x.parent.left) {
                    x = x.parent;
                    newRoot = rightRotate(newRoot, x);
                }
                x.parent.color = .black;
                x.parent.parent.color = .red;
                newRoot = leftRotate(newRoot, x.parent.parent);
            }
        }
    }

    newRoot.color = .black;
    return newRoot;
}

pub fn updateTreeMetadata(root: *TreeNode, node: *TreeNode, delta: isize, lineFeedCntDelta: isize) void {
    var x = node;
    // node length change or line feed count change
    while (x != root and x != SENTINEL) {
        if (x.parent.left == x) {
            x.parent.size_left = usizeAdd(x.parent.size_left, delta);
            x.parent.lf_left = usizeAdd(x.parent.lf_left, lineFeedCntDelta);
        }

        x = x.parent;
    }
}

fn recomputeTreeMetadata(root: *TreeNode, node: *TreeNode) void {
    if (node == root or node == SENTINEL) {
        return;
    }
    recomputeTreeMetadataWithParent(root, node, node.parent);
}

fn recomputeTreeMetadataWithParent(root: *TreeNode, node: *TreeNode, initial_parent: *TreeNode) void {
    var x = node;
    var x_parent = initial_parent;
    if (x == root) {
        return;
    }

    // go upwards till the node whose left subtree is changed.
    while (x != root and x == x_parent.right) {
        x = x_parent;
        x_parent = x.parent;
    }

    if (x == root) {
        // well, it means we add a node to the end (inorder)
        return;
    }

    // x is the node whose left subtree is changed.
    x = x_parent;

    const sub = calculateSubtreeMetadata(x.left);
    const delta = usizeSub(sub.size, x.size_left);
    const lf_delta = usizeSub(sub.lf, x.lf_left);
    x.size_left = sub.size;
    x.lf_left = sub.lf;

    // go upwards till root. O(logN)
    while (x != root and (delta != 0 or lf_delta != 0)) {
        if (x.parent.left == x) {
            x.parent.size_left = usizeAdd(x.parent.size_left, delta);
            x.parent.lf_left = usizeAdd(x.parent.lf_left, lf_delta);
        }

        x = x.parent;
    }
}

pub fn freeTree(allocator: Allocator, root: *TreeNode) void {
    if (root == SENTINEL) return;

    freeTree(allocator, root.left);
    freeTree(allocator, root.right);

    allocator.destroy(root);
}

fn mockPiece(length: u32, lineFeedCnt: u32) Piece {
    return .{
        .bufferIndex = 0,
        .start = .{ .line = 0, .column = 0 },
        .end = .{ .line = 0, .column = 0 },
        .length = length,
        .lineFeedCnt = lineFeedCnt,
    };
}

fn expectAllRedNodesChildrenAreBlack(root: *TreeNode) !void {
    var iter = root.iterator();
    while (iter.next()) |node| {
        if (node.color == .red) {
            try std.testing.expectEqual(node.left.color, .black);
            try std.testing.expectEqual(node.right.color, .black);
        }
    }
}

fn expectBlackHeightsAreEqual(root: *TreeNode) !void {
    var iter = root.iterator();
    var blackHeight: ?usize = null;
    while (iter.next()) |node| {
        if (node.isLeaf()) {
            if (blackHeight == null) {
                blackHeight = node.blackHeight();
            } else {
                try std.testing.expectEqual(blackHeight, node.blackHeight());
            }
        }
    }
}

test "total size" {
    const allocator = std.testing.allocator;
    const p = mockPiece(100, 10);
    var root = SENTINEL;
    defer freeTree(allocator, root);

    const n = 10;

    for (0..n) |_| {
        const node = try TreeNode.create(allocator, p);
        root = insertLeft(root, root, node);
    }

    const total = calculateSubtreeMetadata(root).size;

    try std.testing.expectEqual(n * @as(usize, p.length), total);
}

test "total lf" {
    const allocator = std.testing.allocator;
    const p = mockPiece(100, 10);
    var root = SENTINEL;
    defer freeTree(allocator, root);

    const n = 10;

    for (0..n) |_| {
        const node = try TreeNode.create(allocator, p);
        root = insertRight(root, root, node);
    }

    const total = calculateSubtreeMetadata(root).lf;

    try std.testing.expectEqual(n * @as(usize, p.lineFeedCnt), total);
}

test "children of red nodes are black" {
    const allocator = std.testing.allocator;
    var root = SENTINEL;
    defer freeTree(allocator, root);

    const n = 100;

    for (0..n) |_| {
        const node = try TreeNode.create(allocator, EMPTY_PIECE);
        root = insertLeft(root, root, node);
    }

    try expectAllRedNodesChildrenAreBlack(root);
}

test "black heights are equal" {
    const allocator = std.testing.allocator;
    var root = SENTINEL;
    defer freeTree(allocator, root);

    const n = 100;

    for (0..n) |_| {
        const node = try TreeNode.create(allocator, EMPTY_PIECE);
        root = insertRight(root, root, node);
    }

    try expectBlackHeightsAreEqual(root);
}

test "delete node" {
    const allocator = std.testing.allocator;
    var root = SENTINEL;
    defer freeTree(allocator, root);

    const n = 10;
    const p = mockPiece(100, 10);

    for (0..n) |_| {
        const node = try TreeNode.create(allocator, p);
        root = insertRight(root, root, node);
    }

    const nodeToDelete = root.right;
    root = rbDelete(root, nodeToDelete);
    defer allocator.destroy(nodeToDelete);

    const sub = calculateSubtreeMetadata(root);
    try std.testing.expectEqual((n - 1) * @as(usize, p.length), sub.size);
    try std.testing.expectEqual((n - 1) * @as(usize, p.lineFeedCnt), sub.lf);
}
