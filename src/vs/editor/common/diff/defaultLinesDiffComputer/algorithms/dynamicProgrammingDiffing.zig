// Port of `src/vs/editor/common/diff/defaultLinesDiffComputer/algorithms/dynamicProgrammingDiffing.ts`.
//
// Zig allocation and codegen adaptation: `lcs_lengths` and `lengths` only
// depend on the previous row during the forward pass and are never read during
// backtracking, so they are stored as 1D rolling rows while `directions` is
// stored row-major by `s1` (`s1 * len2 + s2`). Reusable `Scratch` buffers avoid
// per-call heap churn, comptime slice entry points avoid `ISequence` vtable
// calls in the O(MN) inner loop with hoisted row-0/col-0 boundaries, and
// timeout validity is checked per row (and every 1024 columns) rather than per
// cell to avoid clock syscall overhead.
const std = @import("std");
const Allocator = std.mem.Allocator;
const OffsetRange = @import("../../../core/ranges/offsetRange.zig").OffsetRange;
const diff = @import("diffAlgorithm.zig");

pub const EqualityScore = struct {
    context: *anyopaque,
    score: *const fn (context: *anyopaque, offset1: usize, offset2: usize) isize,
};

const ISequenceView = struct {
    seq: diff.ISequence,
    len_val: usize,

    inline fn len(self: ISequenceView) usize {
        return self.len_val;
    }

    inline fn at(self: ISequenceView, idx: usize) u64 {
        return self.seq.getElement(idx);
    }
};

fn SliceView(comptime T: type) type {
    return struct {
        const Self = @This();
        items: []const T,

        inline fn len(self: Self) usize {
            return self.items.len;
        }

        inline fn at(self: Self, idx: usize) T {
            return self.items[idx];
        }
    };
}

const UnitScore = struct {
    inline fn get(_: UnitScore, _: usize, _: usize) isize {
        return 1;
    }
};

const CallbackScore = struct {
    cb: EqualityScore,

    inline fn get(self: CallbackScore, s1: usize, s2: usize) isize {
        return self.cb.score(self.cb.context, s1, s2);
    }
};

/// Precomputed exact-line score provider for `DefaultLinesDiffComputer`,
/// avoiding per-match `@log` and vtable calls inside the O(MN) DP loop.
pub const LineMatchScore = struct {
    original_lines: []const []const u8,
    modified_lines: []const []const u8,
    /// Precomputed score for an exact match at `modified_lines[s2]`.
    modified_exact_scores: []const isize,

    pub inline fn get(self: LineMatchScore, s1: usize, s2: usize) isize {
        const orig = self.original_lines[s1];
        const mod = self.modified_lines[s2];
        if (orig.len == mod.len and std.mem.eql(u8, orig, mod)) {
            return self.modified_exact_scores[s2];
        }
        return 990; // 0.99
    }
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
        self: Self,
        allocator: Allocator,
        scratch: *Scratch,
        sequence1: diff.ISequence,
        sequence2: diff.ISequence,
        timeout: ?diff.ITimeout,
        equality_score: ?EqualityScore,
        out: *std.ArrayList(diff.SequenceDiff),
    ) !bool {
        const view1 = ISequenceView{ .seq = sequence1, .len_val = sequence1.length() };
        const view2 = ISequenceView{ .seq = sequence2, .len_val = sequence2.length() };
        if (equality_score) |score| {
            return self.computeGeneric(ISequenceView, CallbackScore, allocator, scratch, view1, view2, timeout, .{ .cb = score }, out);
        }
        return self.computeGeneric(ISequenceView, UnitScore, allocator, scratch, view1, view2, timeout, .{}, out);
    }

    /// Specialized slice entry point without equality score (character-level diff).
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
        return self.computeGeneric(View, UnitScore, allocator, scratch, .{ .items = seq1 }, .{ .items = seq2 }, timeout, .{}, out);
    }

    /// Specialized line-level entry point with precomputed exact-match scores.
    pub fn computeLinesInto(
        self: Self,
        allocator: Allocator,
        scratch: *Scratch,
        seq1_hashes: []const u64,
        seq2_hashes: []const u64,
        timeout: ?diff.ITimeout,
        line_score: LineMatchScore,
        out: *std.ArrayList(diff.SequenceDiff),
    ) !bool {
        const View = SliceView(u64);
        return self.computeGeneric(View, LineMatchScore, allocator, scratch, .{ .items = seq1_hashes }, .{ .items = seq2_hashes }, timeout, line_score, out);
    }

    fn computeGeneric(
        _: Self,
        comptime View: type,
        comptime Score: type,
        allocator: Allocator,
        scratch: *Scratch,
        sequence1: View,
        sequence2: View,
        timeout: ?diff.ITimeout,
        score: Score,
        out: *std.ArrayList(diff.SequenceDiff),
    ) !bool {
        out.clearRetainingCapacity();
        const len1 = sequence1.len();
        const len2 = sequence2.len();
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

        // ==== Row s1 == 0 (hoisted out of main loop) ====
        {
            if (active_timeout) |t| {
                if (!t.isValid()) {
                    try out.append(allocator, diff.SequenceDiff.init(
                        OffsetRange.ofLength(len1),
                        OffsetRange.ofLength(len2),
                    ));
                    return true;
                }
            }
            const elem1 = sequence1.at(0);
            var vertical_len: isize = 0;
            var s2: usize = 0;
            while (s2 < len2) : (s2 += 1) {
                if (active_timeout) |t| {
                    if ((s2 & 1023) == 1023 and !t.isValid()) {
                        try out.append(allocator, diff.SequenceDiff.init(
                            OffsetRange.ofLength(len1),
                            OffsetRange.ofLength(len2),
                        ));
                        return true;
                    }
                }
                const extended_seq_score: isize = if (elem1 == sequence2.at(s2))
                    score.get(0, s2)
                else
                    -1;

                const new_value = @max(@as(isize, 0), @max(vertical_len, extended_seq_score));
                var new_len: usize = 0;
                var dir: u8 = undefined;
                if (new_value == extended_seq_score) {
                    new_len = 1;
                    dir = 3;
                } else if (new_value == 0) {
                    dir = 1;
                } else {
                    dir = 2;
                }
                directions[s2] = dir;
                lcs_row[s2] = new_value;
                len_row[s2] = new_len;
                vertical_len = new_value;
            }
        }

        // ==== Rows s1 == 1 .. len1 - 1 ====
        var s1: usize = 1;
        while (s1 < len1) : (s1 += 1) {
            if (active_timeout) |t| {
                if (!t.isValid()) {
                    try out.append(allocator, diff.SequenceDiff.init(
                        OffsetRange.ofLength(len1),
                        OffsetRange.ofLength(len2),
                    ));
                    return true;
                }
            }

            const elem1 = sequence1.at(s1);
            const row_dirs = directions[s1 * len2 ..][0..len2];

            // Column s2 == 0 (hoisted out of inner loop)
            var diag_lcs: isize = lcs_row[0];
            var diag_len: usize = len_row[0];
            var vertical_len: isize = undefined;
            {
                const extended_seq_score: isize = if (elem1 == sequence2.at(0))
                    score.get(s1, 0)
                else
                    -1;
                const new_value = @max(diag_lcs, @max(@as(isize, 0), extended_seq_score));
                var new_len: usize = 0;
                var dir: u8 = undefined;
                if (new_value == extended_seq_score) {
                    new_len = 1;
                    dir = 3;
                } else if (new_value == diag_lcs) {
                    dir = 1;
                } else {
                    dir = 2;
                }
                row_dirs[0] = dir;
                lcs_row[0] = new_value;
                len_row[0] = new_len;
                vertical_len = new_value;
            }

            // Columns s2 == 1 .. len2 - 1 (no s1 == 0 / s2 == 0 branches)
            var s2: usize = 1;
            while (s2 < len2) : (s2 += 1) {
                if (active_timeout) |t| {
                    if ((s2 & 1023) == 0 and !t.isValid()) {
                        try out.append(allocator, diff.SequenceDiff.init(
                            OffsetRange.ofLength(len1),
                            OffsetRange.ofLength(len2),
                        ));
                        return true;
                    }
                }

                const horizontal_len = lcs_row[s2];
                const old_len = len_row[s2];

                const extended_seq_score: isize = if (elem1 == sequence2.at(s2))
                    diag_lcs + @as(isize, @intCast(diag_len)) + score.get(s1, s2)
                else
                    -1;

                const new_value = @max(horizontal_len, @max(vertical_len, extended_seq_score));

                var new_len: usize = 0;
                var dir: u8 = undefined;
                if (new_value == extended_seq_score) {
                    new_len = diag_len + 1;
                    dir = 3;
                } else if (new_value == horizontal_len) {
                    dir = 1;
                } else {
                    dir = 2;
                }

                row_dirs[s2] = dir;
                diag_lcs = horizontal_len;
                diag_len = old_len;
                lcs_row[s2] = new_value;
                len_row[s2] = new_len;
                vertical_len = new_value;
            }
        }

        // ==== Backtracking ====
        var end1 = len1;
        var end2 = len2;
        var remaining1 = len1;
        var remaining2 = len2;
        while (remaining1 > 0 and remaining2 > 0) {
            const dir = directions[(remaining1 - 1) * len2 + remaining2 - 1];
            if (dir == 3) {
                if (remaining1 != end1 or remaining2 != end2) {
                    try out.append(allocator, diff.SequenceDiff.init(
                        OffsetRange.init(remaining1, end1),
                        OffsetRange.init(remaining2, end2),
                    ));
                }
                remaining1 -= 1;
                remaining2 -= 1;
                end1 = remaining1;
                end2 = remaining2;
            } else if (dir == 1) {
                remaining1 -= 1;
            } else {
                remaining2 -= 1;
            }
        }
        if (end1 != 0 or end2 != 0) {
            try out.append(allocator, diff.SequenceDiff.init(OffsetRange.ofLength(end1), OffsetRange.ofLength(end2)));
        }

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

test "DynamicProgrammingDiffing: computeSliceInto and computeLinesInto match computeInto" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xdeadbeef);
    const rand = prng.random();

    var scratch1: DynamicProgrammingDiffing.Scratch = .{};
    defer scratch1.deinit(allocator);
    var scratch2: DynamicProgrammingDiffing.Scratch = .{};
    defer scratch2.deinit(allocator);
    var out1: std.ArrayList(diff.SequenceDiff) = .empty;
    defer out1.deinit(allocator);
    var out2: std.ArrayList(diff.SequenceDiff) = .empty;
    defer out2.deinit(allocator);

    var a_u8: [80]u8 = undefined;
    var b_u8: [80]u8 = undefined;
    var a_u64: [80]u64 = undefined;
    var b_u64: [80]u64 = undefined;

    const shapes = [_][2]usize{ .{ 0, 0 }, .{ 0, 5 }, .{ 5, 0 }, .{ 1, 1 }, .{ 1, 20 }, .{ 20, 1 }, .{ 40, 35 }, .{ 60, 60 } };
    for (shapes) |shape| {
        const la = shape[0];
        const lb = shape[1];
        for (0..la) |i| {
            a_u8[i] = rand.uintLessThan(u8, 6);
            a_u64[i] = a_u8[i];
        }
        for (0..lb) |i| {
            b_u8[i] = rand.uintLessThan(u8, 6);
            b_u64[i] = b_u8[i];
        }
        var seq_a = TestSequence.init(a_u64[0..la]);
        var seq_b = TestSequence.init(b_u64[0..lb]);

        const hit1 = try DynamicProgrammingDiffing.computeInto(.{}, allocator, &scratch1, seq_a.sequence(), seq_b.sequence(), null, null, &out1);
        const hit2 = try DynamicProgrammingDiffing.computeSliceInto(.{}, u8, allocator, &scratch2, a_u8[0..la], b_u8[0..lb], null, &out2);
        try std.testing.expectEqual(hit1, hit2);
        try std.testing.expectEqualSlices(diff.SequenceDiff, out1.items, out2.items);
    }

    // Scored lines equivalence test
    const orig_lines = [_][]const u8{ "", "  alpha", "beta", "gamma  ", "delta" };
    const mod_lines = [_][]const u8{ "", "alpha", "  beta  ", "gamma  ", "epsilon" };
    const orig_hashes = [_]u64{ 0, 1, 2, 3, 4 };
    const mod_hashes = [_]u64{ 0, 1, 2, 3, 5 };
    var mod_scores: [mod_lines.len]isize = undefined;
    for (mod_lines, 0..) |line, i| {
        mod_scores[i] = if (line.len == 0)
            100
        else
            1000 + @as(isize, @intFromFloat(@round(1000.0 * @log(1.0 + @as(f64, @floatFromInt(line.len))))));
    }

    const RefCtx = struct {
        orig: []const []const u8,
        mod: []const []const u8,
        fn score(ctx: *anyopaque, o1: usize, o2: usize) isize {
            const self_: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, self_.orig[o1], self_.mod[o2])) {
                if (self_.mod[o2].len == 0) return 100;
                return 1000 + @as(isize, @intFromFloat(@round(1000.0 * @log(1.0 + @as(f64, @floatFromInt(self_.mod[o2].len))))));
            }
            return 990;
        }
    };
    var ref_ctx = RefCtx{ .orig = &orig_lines, .mod = &mod_lines };
    var seq_o = TestSequence.init(&orig_hashes);
    var seq_m = TestSequence.init(&mod_hashes);
    _ = try DynamicProgrammingDiffing.computeInto(
        .{},
        allocator,
        &scratch1,
        seq_o.sequence(),
        seq_m.sequence(),
        null,
        EqualityScore{ .context = &ref_ctx, .score = RefCtx.score },
        &out1,
    );
    _ = try DynamicProgrammingDiffing.computeLinesInto(
        .{},
        allocator,
        &scratch2,
        &orig_hashes,
        &mod_hashes,
        null,
        LineMatchScore{
            .original_lines = &orig_lines,
            .modified_lines = &mod_lines,
            .modified_exact_scores = &mod_scores,
        },
        &out2,
    );
    try std.testing.expectEqualSlices(diff.SequenceDiff, out1.items, out2.items);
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
