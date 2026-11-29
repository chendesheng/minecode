// Port of `src/vs/editor/common/diff/defaultLinesDiffComputer/algorithms/dynamicProgrammingDiffing.ts`.
//
// Zig allocation adaptation: `lcs_lengths` and `lengths` only depend on the
// previous row during the forward pass and are never read during backtracking,
// so they are stored as 1D rolling rows while `directions` is stored row-major
// by `s1` (`s1 * len2 + s2`). Reusable `Scratch` buffers avoid per-call heap
// churn when invoked repeatedly during character-level refinement.
const std = @import("std");
const Allocator = std.mem.Allocator;
const OffsetRange = @import("../../../core/ranges/offsetRange.zig").OffsetRange;
const diff = @import("diffAlgorithm.zig");

pub const EqualityScore = struct {
    context: *anyopaque,
    score: *const fn (context: *anyopaque, offset1: usize, offset2: usize) isize,
};

/// A O(MN) diffing algorithm that supports a score function.
pub const DynamicProgrammingDiffing = struct {
    const Self = @This();

    pub const Scratch = struct {
        directions: std.ArrayList(u8) = .empty,
        lcs_row: std.ArrayList(isize) = .empty,
        len_row: std.ArrayList(usize) = .empty,

        pub fn deinit(self: *Scratch, allocator: Allocator) void {
            self.directions.deinit(allocator);
            self.lcs_row.deinit(allocator);
            self.len_row.deinit(allocator);
        }
    };

    pub fn compute(
        self: Self,
        allocator: Allocator,
        sequence1: diff.ISequence,
        sequence2: diff.ISequence,
        timeout: ?diff.ITimeout,
        equality_score: ?EqualityScore,
    ) !diff.DiffAlgorithmResult {
        if (sequence1.length() == 0 or sequence2.length() == 0) {
            return diff.DiffAlgorithmResult.trivial(allocator, sequence1, sequence2);
        }

        var scratch: Scratch = .{};
        defer scratch.deinit(allocator);

        var out: std.ArrayList(diff.SequenceDiff) = .empty;
        errdefer out.deinit(allocator);

        const hit_timeout = try self.computeInto(allocator, &scratch, sequence1, sequence2, timeout, equality_score, &out);
        return diff.DiffAlgorithmResult.init(try out.toOwnedSlice(allocator), hit_timeout);
    }

    /// Computes the diff into `out` reusing `scratch` buffers. Returns `true`
    /// if the timeout was hit (in which case `out` contains the trivial diff).
    pub fn computeInto(
        _: Self,
        allocator: Allocator,
        scratch: *Scratch,
        sequence1: diff.ISequence,
        sequence2: diff.ISequence,
        timeout: ?diff.ITimeout,
        equality_score: ?EqualityScore,
        out: *std.ArrayList(diff.SequenceDiff),
    ) !bool {
        out.clearRetainingCapacity();
        const len1 = sequence1.length();
        const len2 = sequence2.length();
        if (len1 == 0 or len2 == 0) {
            try out.append(allocator, diff.SequenceDiff.init(
                OffsetRange.ofLength(len1),
                OffsetRange.ofLength(len2),
            ));
            return false;
        }

        const total_cells = len1 * len2;
        if (scratch.directions.capacity < total_cells) {
            try scratch.directions.ensureTotalCapacityPrecise(allocator, total_cells);
        }
        scratch.directions.items.len = total_cells;

        if (scratch.lcs_row.capacity < len2) {
            try scratch.lcs_row.ensureTotalCapacityPrecise(allocator, len2);
        }
        scratch.lcs_row.items.len = len2;

        if (scratch.len_row.capacity < len2) {
            try scratch.len_row.ensureTotalCapacityPrecise(allocator, len2);
        }
        scratch.len_row.items.len = len2;

        const directions = scratch.directions.items;
        const lcs_row = scratch.lcs_row.items;
        const len_row = scratch.len_row.items;

        const active_timeout: ?diff.ITimeout = if (timeout) |t|
            (if (diff.InfiniteTimeout.isInfinite(t)) null else t)
        else
            null;

        // ==== Initializing lcsLengths (rolling 1D rows, row-major directions) ====
        var s1: usize = 0;
        while (s1 < len1) : (s1 += 1) {
            const elem1 = sequence1.getElement(s1);
            const row_offset = s1 * len2;
            var diag_lcs: isize = 0;
            var diag_len: usize = 0;
            var vertical_len: isize = 0;

            var s2: usize = 0;
            while (s2 < len2) : (s2 += 1) {
                if (active_timeout) |t| {
                    if (!t.isValid()) {
                        try out.append(allocator, diff.SequenceDiff.init(
                            OffsetRange.ofLength(len1),
                            OffsetRange.ofLength(len2),
                        ));
                        return true;
                    }
                }

                const horizontal_len: isize = if (s1 == 0) 0 else lcs_row[s2];
                const old_len: usize = if (s1 == 0) 0 else len_row[s2];

                var extended_seq_score: isize = undefined;
                if (elem1 == sequence2.getElement(s2)) {
                    if (s1 == 0 or s2 == 0) {
                        extended_seq_score = 0;
                    } else {
                        // `diag_len > 0` iff `directions[s1 - 1, s2 - 1] == 3`, so
                        // adding `diag_len` prefers consecutive diagonals identically.
                        extended_seq_score = diag_lcs + @as(isize, @intCast(diag_len));
                    }
                    extended_seq_score += if (equality_score) |score| score.score(score.context, s1, s2) else 1;
                } else {
                    extended_seq_score = -1;
                }

                const new_value = @max(horizontal_len, @max(vertical_len, extended_seq_score));

                var new_len: usize = 0;
                var dir: u8 = undefined;
                if (new_value == extended_seq_score) {
                    // Prefer diagonals.
                    const prev_len = if (s1 > 0 and s2 > 0) diag_len else 0;
                    new_len = prev_len + 1;
                    dir = 3;
                } else if (new_value == horizontal_len) {
                    dir = 1;
                } else {
                    dir = 2;
                }

                directions[row_offset + s2] = dir;
                diag_lcs = horizontal_len;
                diag_len = old_len;
                lcs_row[s2] = new_value;
                len_row[s2] = new_len;
                vertical_len = new_value;
            }
        }

        // ==== Backtracking ====
        var last_aligning_pos_s1: isize = @intCast(len1);
        var last_aligning_pos_s2: isize = @intCast(len2);

        const reportDecreasingAligningPositions = struct {
            fn report(
                alloc: Allocator,
                result: *std.ArrayList(diff.SequenceDiff),
                s1_value: isize,
                s2_value: isize,
                last_s1: *isize,
                last_s2: *isize,
            ) !void {
                if (s1_value + 1 != last_s1.* or s2_value + 1 != last_s2.*) {
                    try result.append(alloc, diff.SequenceDiff.init(
                        OffsetRange.init(@intCast(s1_value + 1), @intCast(last_s1.*)),
                        OffsetRange.init(@intCast(s2_value + 1), @intCast(last_s2.*)),
                    ));
                }
                last_s1.* = s1_value;
                last_s2.* = s2_value;
            }
        }.report;

        var current_s1: isize = @as(isize, @intCast(len1)) - 1;
        var current_s2: isize = @as(isize, @intCast(len2)) - 1;
        while (current_s1 >= 0 and current_s2 >= 0) {
            const dir = directions[@as(usize, @intCast(current_s1)) * len2 + @as(usize, @intCast(current_s2))];
            if (dir == 3) {
                try reportDecreasingAligningPositions(allocator, out, current_s1, current_s2, &last_aligning_pos_s1, &last_aligning_pos_s2);
                current_s1 -= 1;
                current_s2 -= 1;
            } else if (dir == 1) {
                current_s1 -= 1;
            } else {
                current_s2 -= 1;
            }
        }
        try reportDecreasingAligningPositions(allocator, out, -1, -1, &last_aligning_pos_s1, &last_aligning_pos_s2);

        std.mem.reverse(diff.SequenceDiff, out.items);
        return false;
    }
};

test "DynamicProgrammingDiffing: simple diff" {
    const allocator = std.testing.allocator;

    var seq1 = TestSequence.init(&.{ 1, 2, 3, 4 });
    var seq2 = TestSequence.init(&.{ 1, 3, 4, 5 });

    var result = try DynamicProgrammingDiffing.compute(.{}, allocator, seq1.sequence(), seq2.sequence(), null, null);
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), result.diffs.len);
    try std.testing.expectEqual(OffsetRange.init(1, 2), result.diffs[0].seq1Range);
    try std.testing.expectEqual(OffsetRange.init(1, 1), result.diffs[0].seq2Range);
    try std.testing.expectEqual(OffsetRange.init(4, 4), result.diffs[1].seq1Range);
    try std.testing.expectEqual(OffsetRange.init(3, 4), result.diffs[1].seq2Range);
}

test "DynamicProgrammingDiffing: identical sequences" {
    const allocator = std.testing.allocator;

    var seq1 = TestSequence.init(&.{ 1, 2, 3 });
    var result = try DynamicProgrammingDiffing.compute(.{}, allocator, seq1.sequence(), seq1.sequence(), null, null);
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), result.diffs.len);
}

test "DynamicProgrammingDiffing: scratch reuse across different sizes" {
    const allocator = std.testing.allocator;

    var scratch: DynamicProgrammingDiffing.Scratch = .{};
    defer scratch.deinit(allocator);
    var out: std.ArrayList(diff.SequenceDiff) = .empty;
    defer out.deinit(allocator);

    var seq1 = TestSequence.init(&.{ 1, 2, 3, 4, 5, 6 });
    var seq2 = TestSequence.init(&.{ 1, 9, 3, 4, 8, 6 });
    const hit1 = try DynamicProgrammingDiffing.computeInto(.{}, allocator, &scratch, seq1.sequence(), seq2.sequence(), null, null, &out);
    try std.testing.expect(!hit1);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);

    var seq3 = TestSequence.init(&.{ 10, 20, 30 });
    var seq4 = TestSequence.init(&.{ 10, 30 });
    const hit2 = try DynamicProgrammingDiffing.computeInto(.{}, allocator, &scratch, seq3.sequence(), seq4.sequence(), null, null, &out);
    try std.testing.expect(!hit2);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqual(OffsetRange.init(1, 2), out.items[0].seq1Range);
    try std.testing.expectEqual(OffsetRange.init(1, 1), out.items[0].seq2Range);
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
