// Port of `src/vs/editor/common/diff/defaultLinesDiffComputer/algorithms/myersDiffAlgorithm.ts`.
// Upstream's FastInt32Array/FastArrayNegativeIndices are combined into a single
// contiguous centered `u32` diagonal array (matching upstream's 32-bit bounds)
// grown once per edit-distance step `d`, with exact edit-graph diagonal bounds
// `[max(-d, d - 2*len_y), min(d, 2*len_x - d)]` (upstream's TODO), comptime
// slice specialization for `[]const u8`/`[]const u64`, and index-linked
// SnakePath nodes stored in a reusable `Scratch` struct.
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

/// Single contiguous centered array for signed diagonal indices `k`, mapped to
/// `items[center + k]`. Preserves growing diagonal bands without per-access
/// sign checks in the Myers inner loop.
const FastDiagonalArray = struct {
    const Self = @This();
    data: std.ArrayList(Diagonal) = .empty,
    center: usize = 0,

    fn deinit(self: *Self, allocator: Allocator) void {
        self.data.deinit(allocator);
    }

    fn reset(self: *Self) void {
        self.data.clearRetainingCapacity();
        self.center = 0;
    }

    fn ensureRange(self: *Self, allocator: Allocator, min_neg_count: usize, min_pos_count: usize) !void {
        const cur_len = self.data.items.len;
        const cur_neg = self.center;
        const cur_pos = cur_len - cur_neg;
        if (min_neg_count <= cur_neg and min_pos_count <= cur_pos) return;

        const new_neg = if (min_neg_count > cur_neg) @max(16, @max(cur_neg * 2, min_neg_count)) else cur_neg;
        const new_pos = if (min_pos_count > cur_pos) @max(16, @max(cur_pos * 2, min_pos_count)) else cur_pos;
        const new_len = new_neg + new_pos;

        try self.data.resize(allocator, new_len);
        const shift = new_neg - cur_neg;
        if (cur_len == 0) {
            @memset(self.data.items, .{});
        } else {
            if (shift > 0) {
                std.mem.copyBackwards(Diagonal, self.data.items[shift .. shift + cur_len], self.data.items[0..cur_len]);
                @memset(self.data.items[0..shift], .{});
            }
            if (shift + cur_len < new_len) {
                @memset(self.data.items[shift + cur_len ..], .{});
            }
        }
        self.center = new_neg;
    }

    inline fn indexOf(self: *const Self, idx: isize) usize {
        return @intCast(@as(isize, @intCast(self.center)) + idx);
    }

    inline fn getUnchecked(self: *const Self, idx: isize) Diagonal {
        return self.data.items[self.indexOf(idx)];
    }

    inline fn setUnchecked(self: *Self, idx: isize, value: Diagonal) void {
        self.data.items[self.indexOf(idx)] = value;
    }

    fn get(self: *const Self, idx: isize) Diagonal {
        const signed = @as(isize, @intCast(self.center)) + idx;
        if (signed < 0) return .{};
        const u: usize = @intCast(signed);
        return if (u < self.data.items.len) self.data.items[u] else .{};
    }

    fn set(self: *Self, allocator: Allocator, idx: isize, value: Diagonal) !void {
        if (idx < 0) {
            const need_neg: usize = @intCast(-idx);
            try self.ensureRange(allocator, need_neg, self.data.items.len - self.center);
        } else {
            const need_pos: usize = @intCast(idx + 1);
            try self.ensureRange(allocator, self.center, need_pos);
        }
        self.setUnchecked(idx, value);
    }
};

const ISequenceView = struct {
    seq: diff.ISequence,
    len_val: usize,

    inline fn len(self: ISequenceView) usize {
        return self.len_val;
    }

    inline fn snakeEnd(self: ISequenceView, other: ISequenceView, start_x: usize, start_y: usize) usize {
        var x = start_x;
        var y = start_y;
        while (x < self.len_val and y < other.len_val and self.seq.getElement(x) == other.seq.getElement(y)) {
            x += 1;
            y += 1;
        }
        return x;
    }
};

fn SliceView(comptime T: type) type {
    return struct {
        const Self = @This();
        items: []const T,

        inline fn len(self: Self) usize {
            return self.items.len;
        }

        inline fn snakeEnd(self: Self, other: Self, start_x: usize, start_y: usize) usize {
            var x = start_x;
            var y = start_y;
            if (x >= self.items.len or y >= other.items.len or self.items[x] != other.items[y]) return x;
            x += 1;
            y += 1;
            const rem = @min(self.items.len - x, other.items.len - y);
            if (rem >= 16) {
                if (std.mem.indexOfDiff(T, self.items[x .. x + rem], other.items[y .. y + rem])) |diff_idx| {
                    return x + diff_idx;
                }
                return x + rem;
            }
            while (x < self.items.len and y < other.items.len and self.items[x] == other.items[y]) {
                x += 1;
                y += 1;
            }
            return x;
        }
    };
}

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
        const len_x = seq1.length();
        const len_y = seq2.length();
        // These are common special cases. The early return improves performance dramatically.
        if (len_x == 0 or len_y == 0) {
            return diff.DiffAlgorithmResult.trivial(allocator, seq1, seq2);
        }

        const view1 = ISequenceView{ .seq = seq1, .len_val = len_x };
        const view2 = ISequenceView{ .seq = seq2, .len_val = len_y };
        const initial_x = view1.snakeEnd(view2, 0, 0);
        if (initial_x == len_x and len_x == len_y) {
            return diff.DiffAlgorithmResult.init(&.{}, false);
        }

        var scratch: Scratch = .{};
        defer scratch.deinit(allocator);

        var out: std.ArrayList(diff.SequenceDiff) = .empty;
        errdefer out.deinit(allocator);

        const hit_timeout = try self.computeWithInitialSnakeGeneric(ISequenceView, allocator, &scratch, view1, view2, initial_x, timeout, &out);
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
        const view1 = ISequenceView{ .seq = seq1, .len_val = seq1.length() };
        const view2 = ISequenceView{ .seq = seq2, .len_val = seq2.length() };
        return self.computeIntoGeneric(ISequenceView, allocator, scratch, view1, view2, timeout, out);
    }

    /// Specialized slice entry point avoiding `ISequence` vtable calls in the
    /// snake inner loop.
    pub fn computeSliceInto(
        self: Self,
        comptime T: type,
        allocator: Allocator,
        scratch: *Scratch,
        seq1: []const T,
        seq2: []const T,
        timeout: ?diff.ITimeout,
        out: *std.ArrayList(diff.SequenceDiff),
    ) !bool {
        const View = SliceView(T);
        return self.computeIntoGeneric(View, allocator, scratch, .{ .items = seq1 }, .{ .items = seq2 }, timeout, out);
    }

    fn computeIntoGeneric(
        self: Self,
        comptime View: type,
        allocator: Allocator,
        scratch: *Scratch,
        seq1: View,
        seq2: View,
        timeout: ?diff.ITimeout,
        out: *std.ArrayList(diff.SequenceDiff),
    ) !bool {
        out.clearRetainingCapacity();
        const len_x = seq1.len();
        const len_y = seq2.len();
        if (len_x == 0 or len_y == 0) {
            try out.append(allocator, diff.SequenceDiff.init(
                OffsetRange.ofLength(len_x),
                OffsetRange.ofLength(len_y),
            ));
            return false;
        }

        const initial_x = seq1.snakeEnd(seq2, 0, 0);
        if (initial_x == len_x and len_x == len_y) {
            return false;
        }

        return self.computeWithInitialSnakeGeneric(View, allocator, scratch, seq1, seq2, initial_x, timeout, out);
    }

    fn computeWithInitialSnakeGeneric(
        _: Self,
        comptime View: type,
        allocator: Allocator,
        scratch: *Scratch,
        seq_x: View,
        seq_y: View,
        initial_x: usize,
        timeout: ?diff.ITimeout,
        out: *std.ArrayList(diff.SequenceDiff),
    ) !bool {
        const len_x = seq_x.len();
        const len_y = seq_y.len();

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

            const d_i: isize = @intCast(d);
            // Any point (x, y) reached at edit distance `d` on diagonal `k = x - y`
            // satisfies `x >= (d + k) / 2` and `y >= (d - k) / 2`. Diagonals with
            // `k < d - 2*len_y` always have `y > len_y`, and `k > 2*len_x - d`
            // exceed `len_x`. Bounding `k` to this exact box preserves output
            // identically while avoiding O(D^2) sweeps on asymmetric sequences.
            const lower_bound: isize = @max(-d_i, d_i - 2 * len_y_i);
            const upper_bound: isize = @min(d_i, 2 * len_x_i - d_i);

            // Ensure indices `[lower_bound - 1 .. upper_bound + 1]` fit in the
            // centered diagonal buffer so the inner loop has no bounds or sign checks.
            const min_k_needed = lower_bound - 1;
            const max_k_needed = upper_bound + 1;
            const need_neg: usize = if (min_k_needed < 0) @intCast(-min_k_needed) else 0;
            const need_pos: usize = if (max_k_needed >= 0) @intCast(max_k_needed + 1) else 0;
            try scratch.diagonals.ensureRange(allocator, need_neg, need_pos);

            const diags = scratch.diagonals.data.items;
            var idx: usize = @intCast(@as(isize, @intCast(scratch.diagonals.center)) + lower_bound);

            k = lower_bound;
            var prev_diag: Diagonal = if (k == -d_i) .{} else diags[idx - 1];
            while (k <= upper_bound) : ({
                k += 2;
                idx += 2;
            }) {
                const next_diag: Diagonal = if (k == d_i) .{} else diags[idx + 1];
                const max_x_of_d_line_top: isize = if (k == d_i) -1 else @intCast(next_diag.x);
                const max_x_of_d_line_left: isize = if (k == -d_i) -1 else @as(isize, @intCast(prev_diag.x)) + 1;

                const take_top = max_x_of_d_line_top >= max_x_of_d_line_left;
                const raw_x = if (take_top) max_x_of_d_line_top else max_x_of_d_line_left;
                const x: isize = @min(raw_x, len_x_i);
                const y: isize = x - k;

                const last_path: u32 = if (x == max_x_of_d_line_top) next_diag.path else prev_diag.path;
                prev_diag = next_diag;

                if (x > len_x_i or y > len_y_i) {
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
                    seq_x.snakeEnd(seq_y, ux, @intCast(y));

                const new_path: u32 = if (new_max_x != ux)
                    try appendNode(allocator, &scratch.nodes, last_path, @intCast(ux), @intCast(y), @intCast(new_max_x - ux))
                else
                    last_path;
                diags[idx] = .{ .x = @intCast(new_max_x), .path = new_path };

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

test "MyersDiffAlgorithm: bounded computeSliceInto matches ISequence and reconstructs target across asymmetric inputs" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed1234);
    const rand = prng.random();

    var scratch_slice: MyersDiffAlgorithm.Scratch = .{};
    defer scratch_slice.deinit(allocator);
    var scratch_seq: MyersDiffAlgorithm.Scratch = .{};
    defer scratch_seq.deinit(allocator);
    var out_slice: std.ArrayList(diff.SequenceDiff) = .empty;
    defer out_slice.deinit(allocator);
    var out_seq: std.ArrayList(diff.SequenceDiff) = .empty;
    defer out_seq.deinit(allocator);

    const shapes = [_][2]usize{
        .{ 0, 0 },
        .{ 0, 17 },
        .{ 17, 0 },
        .{ 1, 1 },
        .{ 1, 80 },
        .{ 80, 1 },
        .{ 200, 7 },
        .{ 7, 200 },
        .{ 64, 64 },
        .{ 120, 45 },
        .{ 45, 120 },
    };

    var a_u8: [256]u8 = undefined;
    var b_u8: [256]u8 = undefined;
    var a_u64: [256]u64 = undefined;
    var b_u64: [256]u64 = undefined;

    for (shapes) |shape| {
        const la = shape[0];
        const lb = shape[1];
        for (0..4) |trial| {
            const alphabet: u8 = switch (trial) {
                0 => 2,
                1 => 4,
                2 => 16,
                else => 64,
            };
            for (0..la) |i| {
                a_u8[i] = rand.uintLessThan(u8, alphabet);
                a_u64[i] = a_u8[i];
            }
            for (0..lb) |i| {
                b_u8[i] = rand.uintLessThan(u8, alphabet);
                b_u64[i] = b_u8[i];
            }
            // Also inject a >= 20 byte matching run on trial 2 to exercise indexOfDiff snake path.
            if (trial == 2 and la >= 40 and lb >= 40) {
                @memcpy(b_u8[10..34], a_u8[10..34]);
                for (10..34) |i| b_u64[i] = b_u8[i];
            }

            var seq_a = TestSequence.init(a_u64[0..la]);
            var seq_b = TestSequence.init(b_u64[0..lb]);

            const hit_seq = try MyersDiffAlgorithm.computeInto(.{}, allocator, &scratch_seq, seq_a.sequence(), seq_b.sequence(), null, &out_seq);
            const hit_u8 = try MyersDiffAlgorithm.computeSliceInto(.{}, u8, allocator, &scratch_slice, a_u8[0..la], b_u8[0..lb], null, &out_slice);
            try std.testing.expectEqual(hit_seq, hit_u8);
            try std.testing.expectEqualSlices(diff.SequenceDiff, out_seq.items, out_slice.items);

            // Verify reconstruction of b from a using out_slice.
            var rebuilt: std.ArrayList(u8) = .empty;
            defer rebuilt.deinit(allocator);
            var pos1: usize = 0;
            for (out_slice.items) |d| {
                try rebuilt.appendSlice(allocator, a_u8[pos1..d.seq1Range.start]);
                try rebuilt.appendSlice(allocator, b_u8[d.seq2Range.start..d.seq2Range.endExclusive]);
                pos1 = d.seq1Range.endExclusive;
            }
            try rebuilt.appendSlice(allocator, a_u8[pos1..la]);
            try std.testing.expectEqualSlices(u8, b_u8[0..lb], rebuilt.items);

            const hit_u64 = try MyersDiffAlgorithm.computeSliceInto(.{}, u64, allocator, &scratch_slice, a_u64[0..la], b_u64[0..lb], null, &out_slice);
            try std.testing.expectEqual(hit_seq, hit_u64);
            try std.testing.expectEqualSlices(diff.SequenceDiff, out_seq.items, out_slice.items);
        }
    }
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
