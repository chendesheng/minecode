// Port of `src/vs/editor/common/diff/defaultLinesDiffComputer/algorithms/myersDiffAlgorithm.ts`.
// Upstream's FastInt32Array/FastArrayNegativeIndices are combined into a paired
// compact `u32` diagonal array (matching upstream's 32-bit Int32Array bounds)
// grown once per edit-distance step `d`, and SnakePath nodes are stored in an
// index-linked flat buffer inside a reusable `Scratch` struct.
const std = @import("std");
const Allocator = std.mem.Allocator;
const OffsetRange = @import("../../../core/ranges/offsetRange.zig").OffsetRange;
const diff = @import("diffAlgorithm.zig");

const no_path: u32 = std.math.maxInt(u32);

const SnakePathNode = struct {
    prev: u32,
    x: u32,
    y: u32,
    length: u32,
};

const Diagonal = struct {
    x: u32 = 0,
    path: u32 = no_path,
};

/// Paired diagonal storage for `V[k]` and `paths[k]` using two contiguous
/// arrays (non-negative and negative indices). Negative index `-1` maps to
/// slot `0`. Preserves the growing diagonal band rather than allocating space
/// for every element up front.
const FastDiagonalArray = struct {
    const Self = @This();
    positive: std.ArrayList(Diagonal) = .empty,
    negative: std.ArrayList(Diagonal) = .empty,

    fn deinit(self: *Self, allocator: Allocator) void {
        self.positive.deinit(allocator);
        self.negative.deinit(allocator);
    }

    fn reset(self: *Self) void {
        self.positive.clearRetainingCapacity();
        self.negative.clearRetainingCapacity();
    }

    fn ensureRange(self: *Self, allocator: Allocator, min_neg_count: usize, min_pos_count: usize) !void {
        if (min_pos_count > self.positive.items.len) {
            const old_len = self.positive.items.len;
            const new_len = @max(16, @max(old_len * 2, min_pos_count));
            try self.positive.resize(allocator, new_len);
            @memset(self.positive.items[old_len..], .{});
        }
        if (min_neg_count > self.negative.items.len) {
            const old_len = self.negative.items.len;
            const new_len = @max(16, @max(old_len * 2, min_neg_count));
            try self.negative.resize(allocator, new_len);
            @memset(self.negative.items[old_len..], .{});
        }
    }

    inline fn getUnchecked(self: *const Self, idx: isize) Diagonal {
        if (idx < 0) {
            return self.negative.items[@intCast(-(idx + 1))];
        }
        return self.positive.items[@intCast(idx)];
    }

    inline fn setUnchecked(self: *Self, idx: isize, value: Diagonal) void {
        if (idx < 0) {
            self.negative.items[@intCast(-(idx + 1))] = value;
        } else {
            self.positive.items[@intCast(idx)] = value;
        }
    }

    fn get(self: *const Self, idx: isize) Diagonal {
        const arr = if (idx < 0) &self.negative else &self.positive;
        const index: usize = @intCast(if (idx < 0) -(idx + 1) else idx);
        return if (index < arr.items.len) arr.items[index] else .{};
    }

    fn set(self: *Self, allocator: Allocator, idx: isize, value: Diagonal) !void {
        const arr = if (idx < 0) &self.negative else &self.positive;
        const index: usize = @intCast(if (idx < 0) -(idx + 1) else idx);
        if (index >= arr.items.len) {
            const old_len = arr.items.len;
            const new_len = @max(16, @max(old_len * 2, index + 1));
            try arr.resize(allocator, new_len);
            @memset(arr.items[old_len..], .{});
        }
        arr.items[index] = value;
    }
};

/// An O(ND) diff algorithm that has a quadratic space worst-case complexity.
pub const MyersDiffAlgorithm = struct {
    const Self = @This();

    pub const Scratch = struct {
        diagonals: FastDiagonalArray = .{},
        nodes: std.ArrayList(SnakePathNode) = .empty,

        pub fn deinit(self: *Scratch, allocator: Allocator) void {
            self.diagonals.deinit(allocator);
            self.nodes.deinit(allocator);
        }

        fn reset(self: *Scratch) void {
            self.diagonals.reset();
            self.nodes.clearRetainingCapacity();
        }
    };

    pub fn compute(
        self: Self,
        allocator: Allocator,
        seq1: diff.ISequence,
        seq2: diff.ISequence,
        timeout: ?diff.ITimeout,
    ) !diff.DiffAlgorithmResult {
        // These are common special cases. The early return improves performance dramatically.
        if (seq1.length() == 0 or seq2.length() == 0) {
            return diff.DiffAlgorithmResult.trivial(allocator, seq1, seq2);
        }

        const len_x = seq1.length();
        const len_y = seq2.length();
        const initial_x = getXAfterSnake(seq1, seq2, len_x, len_y, 0, 0);
        if (initial_x == len_x and len_x == len_y) {
            return diff.DiffAlgorithmResult.init(&.{}, false);
        }

        var scratch: Scratch = .{};
        defer scratch.deinit(allocator);

        var out: std.ArrayList(diff.SequenceDiff) = .empty;
        errdefer out.deinit(allocator);

        const hit_timeout = try self.computeWithInitialSnake(allocator, &scratch, seq1, seq2, initial_x, timeout, &out);
        return diff.DiffAlgorithmResult.init(try out.toOwnedSlice(allocator), hit_timeout);
    }

    /// Computes the diff into `out` reusing `scratch` buffers. Returns `true`
    /// if the timeout was hit.
    pub fn computeInto(
        self: Self,
        allocator: Allocator,
        scratch: *Scratch,
        seq1: diff.ISequence,
        seq2: diff.ISequence,
        timeout: ?diff.ITimeout,
        out: *std.ArrayList(diff.SequenceDiff),
    ) !bool {
        out.clearRetainingCapacity();
        const len_x = seq1.length();
        const len_y = seq2.length();
        if (len_x == 0 or len_y == 0) {
            try out.append(allocator, diff.SequenceDiff.init(
                OffsetRange.ofLength(len_x),
                OffsetRange.ofLength(len_y),
            ));
            return false;
        }

        const initial_x = getXAfterSnake(seq1, seq2, len_x, len_y, 0, 0);
        if (initial_x == len_x and len_x == len_y) {
            return false;
        }

        return self.computeWithInitialSnake(allocator, scratch, seq1, seq2, initial_x, timeout, out);
    }

    fn computeWithInitialSnake(
        _: Self,
        allocator: Allocator,
        scratch: *Scratch,
        seq_x: diff.ISequence,
        seq_y: diff.ISequence,
        initial_x: usize,
        timeout: ?diff.ITimeout,
        out: *std.ArrayList(diff.SequenceDiff),
    ) !bool {
        const len_x = seq_x.length();
        const len_y = seq_y.length();

        if (initial_x == len_x or initial_x == len_y) {
            try out.append(allocator, diff.SequenceDiff.init(
                OffsetRange.init(initial_x, len_x),
                OffsetRange.init(initial_x, len_y),
            ));
            return false;
        }

        scratch.reset();
        const active_timeout: ?diff.ITimeout = if (timeout) |t|
            (if (diff.InfiniteTimeout.isInfinite(t)) null else t)
        else
            null;

        try scratch.diagonals.ensureRange(allocator, 1, 1);
        const initial_path: u32 = if (initial_x == 0)
            no_path
        else
            try appendNode(allocator, &scratch.nodes, no_path, 0, 0, @intCast(initial_x));
        scratch.diagonals.setUnchecked(0, .{ .x = @intCast(initial_x), .path = initial_path });

        var d: usize = 0;
        var k: isize = 0;
        const len_x_i: isize = @intCast(len_x);
        const len_y_i: isize = @intCast(len_y);

        loop: while (true) {
            d += 1;
            if (active_timeout) |t| {
                if (!t.isValid()) {
                    try out.append(allocator, diff.SequenceDiff.init(
                        OffsetRange.ofLength(len_x),
                        OffsetRange.ofLength(len_y),
                    ));
                    return true;
                }
            }

            const neg_extent = @min(d, len_y + (d % 2));
            const pos_extent = @min(d, len_x + (d % 2));
            const lower_bound: isize = -@as(isize, @intCast(neg_extent));
            const upper_bound: isize = @intCast(pos_extent);

            // Grow diagonal storage once per `d` iteration so the inner loop
            // indexes directly without bounds checks or error handling.
            try scratch.diagonals.ensureRange(allocator, neg_extent + 1, pos_extent + 1);

            k = lower_bound;
            while (k <= upper_bound) : (k += 2) {
                const max_x_of_d_line_top: isize = if (k == upper_bound) -1 else @intCast(scratch.diagonals.getUnchecked(k + 1).x);
                const max_x_of_d_line_left: isize = if (k == lower_bound) -1 else @as(isize, @intCast(scratch.diagonals.getUnchecked(k - 1).x)) + 1;

                const x: isize = @min(@max(max_x_of_d_line_top, max_x_of_d_line_left), len_x_i);
                const y: isize = x - k;

                if (x > len_x_i or y > len_y_i) {
                    // This diagonal is irrelevant for the result.
                    continue;
                }

                // Upstream JavaScript tolerates a negative `y`: `getElement(-1)`
                // is `undefined`, so the snake loop never advances and the
                // result is `x`. Keep that behavior instead of trapping in the
                // `usize` conversion; such a diagonal has no matching prefix.
                const ux: usize = @intCast(x);
                const new_max_x = if (y < 0)
                    ux
                else
                    getXAfterSnake(seq_x, seq_y, len_x, len_y, ux, @intCast(y));

                const last_path: u32 = if (x == max_x_of_d_line_top)
                    scratch.diagonals.getUnchecked(k + 1).path
                else
                    scratch.diagonals.getUnchecked(k - 1).path;
                const new_path: u32 = if (new_max_x != ux)
                    try appendNode(allocator, &scratch.nodes, last_path, @intCast(ux), @intCast(y), @intCast(new_max_x - ux))
                else
                    last_path;
                scratch.diagonals.setUnchecked(k, .{ .x = @intCast(new_max_x), .path = new_path });

                if (new_max_x == len_x and @as(isize, @intCast(new_max_x)) - k == len_y_i) {
                    break :loop;
                }
            }
        }

        var path = scratch.diagonals.getUnchecked(k).path;
        var last_aligning_pos_s1: usize = len_x;
        var last_aligning_pos_s2: usize = len_y;

        while (true) {
            const end_x: usize = if (path != no_path) @as(usize, scratch.nodes.items[path].x) + scratch.nodes.items[path].length else 0;
            const end_y: usize = if (path != no_path) @as(usize, scratch.nodes.items[path].y) + scratch.nodes.items[path].length else 0;

            if (end_x != last_aligning_pos_s1 or end_y != last_aligning_pos_s2) {
                try out.append(allocator, diff.SequenceDiff.init(
                    OffsetRange.init(end_x, last_aligning_pos_s1),
                    OffsetRange.init(end_y, last_aligning_pos_s2),
                ));
            }
            if (path == no_path) break;
            const current = scratch.nodes.items[path];
            last_aligning_pos_s1 = current.x;
            last_aligning_pos_s2 = current.y;
            path = current.prev;
        }

        std.mem.reverse(diff.SequenceDiff, out.items);
        return false;
    }

    fn getXAfterSnake(seq_x: diff.ISequence, seq_y: diff.ISequence, len_x: usize, len_y: usize, start_x: usize, start_y: usize) usize {
        var x = start_x;
        var y = start_y;
        while (x < len_x and y < len_y and seq_x.getElement(x) == seq_y.getElement(y)) {
            x += 1;
            y += 1;
        }
        return x;
    }

    inline fn appendNode(allocator: Allocator, nodes: *std.ArrayList(SnakePathNode), prev: u32, x: u32, y: u32, length: u32) !u32 {
        const idx: u32 = @intCast(nodes.items.len);
        try nodes.append(allocator, .{ .prev = prev, .x = x, .y = y, .length = length });
        return idx;
    }
};

test "MyersDiffAlgorithm: dense diagonal arrays preserve signed indices and growth" {
    const allocator = std.testing.allocator;
    var v: FastDiagonalArray = .{};
    defer v.deinit(allocator);
    try v.set(allocator, 0, .{ .x = 7, .path = 1 });
    try v.set(allocator, -1, .{ .x = 9, .path = 2 });
    try v.set(allocator, 40, .{ .x = 11, .path = 3 });
    try v.set(allocator, -42, .{ .x = 13, .path = 4 });
    try std.testing.expectEqual(@as(u32, 7), v.get(0).x);
    try std.testing.expectEqual(@as(u32, 9), v.get(-1).x);
    try std.testing.expectEqual(@as(u32, 11), v.get(40).x);
    try std.testing.expectEqual(@as(u32, 13), v.get(-42).x);
    try std.testing.expectEqual(@as(u32, 0), v.get(39).x);
    try std.testing.expectEqual(@as(u32, 0), v.get(-41).x);
    try std.testing.expectEqual(@as(u32, 0), v.get(-1000).x);
    try std.testing.expectEqual(no_path, v.get(-1000).path);
}

test "MyersDiffAlgorithm: many separated edits retain exact ranges after diagonal growth" {
    const allocator = std.testing.allocator;
    var original: [128]u64 = undefined;
    var modified: [128]u64 = undefined;
    for (&original, &modified, 0..) |*before, *after, i| {
        before.* = i;
        after.* = if (i % 4 == 2) i + original.len else i;
    }
    var seq1 = TestSequence.init(&original);
    var seq2 = TestSequence.init(&modified);
    var result = try MyersDiffAlgorithm.compute(.{}, allocator, seq1.sequence(), seq2.sequence(), null);
    defer result.deinit(allocator);
    try std.testing.expect(!result.hit_timeout);
    try std.testing.expectEqual(@as(usize, 32), result.diffs.len);
    for (result.diffs, 0..) |change, i| {
        const offset = i * 4 + 2;
        try std.testing.expectEqual(OffsetRange.init(offset, offset + 1), change.seq1Range);
        try std.testing.expectEqual(OffsetRange.init(offset, offset + 1), change.seq2Range);
    }
}

test "MyersDiffAlgorithm: simple diff" {
    const allocator = std.testing.allocator;

    var seq1 = TestSequence.init(&.{ 1, 2, 3, 4 });
    var seq2 = TestSequence.init(&.{ 1, 3, 4, 5 });

    var result = try MyersDiffAlgorithm.compute(.{}, allocator, seq1.sequence(), seq2.sequence(), null);
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), result.diffs.len);
    try std.testing.expectEqual(OffsetRange.init(1, 2), result.diffs[0].seq1Range);
    try std.testing.expectEqual(OffsetRange.init(1, 1), result.diffs[0].seq2Range);
    try std.testing.expectEqual(OffsetRange.init(4, 4), result.diffs[1].seq1Range);
    try std.testing.expectEqual(OffsetRange.init(3, 4), result.diffs[1].seq2Range);
}

test "MyersDiffAlgorithm: identical sequences" {
    const allocator = std.testing.allocator;

    var seq1 = TestSequence.init(&.{ 1, 2, 3 });
    var result = try MyersDiffAlgorithm.compute(.{}, allocator, seq1.sequence(), seq1.sequence(), null);
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), result.diffs.len);
}

test "MyersDiffAlgorithm: unequal lengths with an unmatched tail" {
    const allocator = std.testing.allocator;

    // This reaches d=3, k=2 with x=1 and y=-1: the diagonal is past the end of
    // the x sequence, so it has no snake and the old port trapped in @intCast.
    var seq1 = TestSequence.init(&.{1});
    var seq2 = TestSequence.init(&.{ 2, 3 });

    var result = try MyersDiffAlgorithm.compute(.{}, allocator, seq1.sequence(), seq2.sequence(), null);
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), result.diffs.len);
    try std.testing.expectEqual(OffsetRange.init(0, 1), result.diffs[0].seq1Range);
    try std.testing.expectEqual(OffsetRange.init(0, 2), result.diffs[0].seq2Range);
}

test "MyersDiffAlgorithm: unequal lengths keep ranges in bounds" {
    const allocator = std.testing.allocator;

    var len_a: usize = 1;
    while (len_a <= 5) : (len_a += 1) {
        var len_b: usize = 1;
        while (len_b <= 5) : (len_b += 1) {
            var items_a: [5]u64 = undefined;
            var items_b: [5]u64 = undefined;
            for (0..len_a) |index| items_a[index] = index + 1;
            for (0..len_b) |index| items_b[index] = index + 100;

            var seq_a = TestSequence.init(items_a[0..len_a]);
            var seq_b = TestSequence.init(items_b[0..len_b]);
            var result = try MyersDiffAlgorithm.compute(.{}, allocator, seq_a.sequence(), seq_b.sequence(), null);
            defer result.deinit(allocator);

            for (result.diffs) |change| {
                try std.testing.expect(change.seq1Range.start <= change.seq1Range.endExclusive);
                try std.testing.expect(change.seq1Range.endExclusive <= len_a);
                try std.testing.expect(change.seq2Range.start <= change.seq2Range.endExclusive);
                try std.testing.expect(change.seq2Range.endExclusive <= len_b);
            }
        }
    }
}

test "MyersDiffAlgorithm: scratch reuse across diffs" {
    const allocator = std.testing.allocator;
    var scratch: MyersDiffAlgorithm.Scratch = .{};
    defer scratch.deinit(allocator);
    var out: std.ArrayList(diff.SequenceDiff) = .empty;
    defer out.deinit(allocator);

    var seq1 = TestSequence.init(&.{ 1, 2, 3, 4 });
    var seq2 = TestSequence.init(&.{ 1, 3, 4, 5 });
    const hit1 = try MyersDiffAlgorithm.computeInto(.{}, allocator, &scratch, seq1.sequence(), seq2.sequence(), null, &out);
    try std.testing.expect(!hit1);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);

    var seq3 = TestSequence.init(&.{ 1, 2, 3 });
    var seq4 = TestSequence.init(&.{ 1, 2, 3, 4, 5 });
    const hit2 = try MyersDiffAlgorithm.computeInto(.{}, allocator, &scratch, seq3.sequence(), seq4.sequence(), null, &out);
    try std.testing.expect(!hit2);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqual(OffsetRange.init(3, 3), out.items[0].seq1Range);
    try std.testing.expectEqual(OffsetRange.init(3, 5), out.items[0].seq2Range);
}

const TestSequence = struct {
    items: []const u64,

    fn init(items: []const u64) TestSequence {
        return .{ .items = items };
    }

    fn getElement(context: *anyopaque, offset: usize) u64 {
        const self: *TestSequence = @ptrCast(@alignCast(context));
        return self.items[offset];
    }

    fn getLength(context: *anyopaque) usize {
        const self: *TestSequence = @ptrCast(@alignCast(context));
        return self.items.len;
    }

    fn isStronglyEqual(context: *anyopaque, offset1: usize, offset2: usize) bool {
        const self: *TestSequence = @ptrCast(@alignCast(context));
        return self.items[offset1] == self.items[offset2];
    }

    fn sequence(self: *TestSequence) diff.ISequence {
        return diff.ISequence.init(self, &getElement, &getLength, null, &isStronglyEqual);
    }
};
