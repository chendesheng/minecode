// Port of `src/vs/editor/common/diff/defaultLinesDiffComputer/defaultLinesDiffComputer.ts`.
//
// Zig allocation adaptation: reuses scratch buffers (character sequences, DP /
// Myers work arrays, and heuristic diff lists) across all character-level
// refinements within a `computeDiff` call, pre-sizes the line-hash table, and
// runs sequence heuristics in place without changing upstream diff semantics.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const OffsetRange = @import("../../core/ranges/offsetRange.zig").OffsetRange;
const LineRange = @import("../../core/ranges/lineRange.zig").LineRange;
const Position = @import("../../core/position.zig").Position;
const Range = @import("../../core/range.zig").Range;
const AbstractText = @import("../../core/text/abstractText.zig").AbstractText;
const lines_diff = @import("../linesDiffComputer.zig");
const ILinesDiffComputer = lines_diff.ILinesDiffComputer;
const ILinesDiffComputerOptions = lines_diff.ILinesDiffComputerOptions;
const LinesDiff = lines_diff.LinesDiff;
const MovedText = lines_diff.MovedText;
const range_mapping = @import("../rangeMapping.zig");
const DetailedLineRangeMapping = range_mapping.DetailedLineRangeMapping;
const LineRangeMapping = range_mapping.LineRangeMapping;
const RangeMapping = range_mapping.RangeMapping;
const lineRangeMappingFromRangeMappings = range_mapping.lineRangeMappingFromRangeMappings;
const diff = @import("algorithms/diffAlgorithm.zig");
const DateTimeout = diff.DateTimeout;
const InfiniteTimeout = diff.InfiniteTimeout;
const ITimeout = diff.ITimeout;
const SequenceDiff = diff.SequenceDiff;
const DynamicProgrammingDiffing = @import("algorithms/dynamicProgrammingDiffing.zig").DynamicProgrammingDiffing;
const EqualityScore = @import("algorithms/dynamicProgrammingDiffing.zig").EqualityScore;
const MyersDiffAlgorithm = @import("algorithms/myersDiffAlgorithm.zig").MyersDiffAlgorithm;
const computeMovedLines = @import("computeMovedLines.zig").computeMovedLines;
const heuristics = @import("heuristicSequenceOptimizations.zig");
const LineSequence = @import("lineSequence.zig").LineSequence;
const LinesSliceCharSequence = @import("linesSliceCharSequence.zig").LinesSliceCharSequence;

const RefineScratch = struct {
    slice1: LinesSliceCharSequence,
    slice2: LinesSliceCharSequence,
    dp: DynamicProgrammingDiffing.Scratch = .{},
    myers: MyersDiffAlgorithm.Scratch = .{},
    diffs: std.ArrayList(SequenceDiff) = .empty,
    raw_diffs: std.ArrayList(SequenceDiff) = .empty,
    heuristics_scratch: heuristics.Scratch = .{},

    fn init(allocator: Allocator) RefineScratch {
        return .{
            .slice1 = LinesSliceCharSequence.initEmpty(allocator),
            .slice2 = LinesSliceCharSequence.initEmpty(allocator),
        };
    }

    fn deinit(self: *RefineScratch, allocator: Allocator) void {
        self.slice1.deinit();
        self.slice2.deinit();
        self.dp.deinit(allocator);
        self.myers.deinit(allocator);
        self.diffs.deinit(allocator);
        self.raw_diffs.deinit(allocator);
        self.heuristics_scratch.deinit(allocator);
    }
};

pub const DefaultLinesDiffComputer = struct {
    const Self = @This();

    pub fn init() Self {
        return .{};
    }

    pub const DiffWithRawChanges = struct {
        diff: LinesDiff,
        raw_changes: []RangeMapping,
    };

    pub fn computeDiff(
        self: *const Self,
        allocator: Allocator,
        original_lines: []const []const u8,
        modified_lines: []const []const u8,
        options: ILinesDiffComputerOptions,
    ) !LinesDiff {
        return self.computeDiffInternal(allocator, original_lines, modified_lines, options, null);
    }

    /// Also returns unweighted character changes, reusing the character diff for large slices.
    pub fn computeDiffWithRawChanges(
        self: *const Self,
        allocator: Allocator,
        original_lines: []const []const u8,
        modified_lines: []const []const u8,
        options: ILinesDiffComputerOptions,
    ) !DiffWithRawChanges {
        var raw_changes: std.ArrayList(RangeMapping) = .empty;
        errdefer raw_changes.deinit(allocator);

        const result = try self.computeDiffInternal(allocator, original_lines, modified_lines, options, &raw_changes);
        return .{
            .diff = result,
            .raw_changes = try raw_changes.toOwnedSlice(allocator),
        };
    }

    fn computeDiffInternal(
        self: *const Self,
        allocator: Allocator,
        original_lines: []const []const u8,
        modified_lines: []const []const u8,
        options: ILinesDiffComputerOptions,
        raw_changes: ?*std.ArrayList(RangeMapping),
    ) !LinesDiff {
        if (original_lines.len <= 1 and linesEqual(original_lines, modified_lines)) {
            return emptyDiff(allocator);
        }

        if ((original_lines.len == 1 and original_lines[0].len == 0) or
            (modified_lines.len == 1 and modified_lines[0].len == 0))
        {
            const original_end_line = original_lines.len;
            const original_end_column = if (original_lines.len > 0) original_lines[original_lines.len - 1].len + 1 else 1;
            const modified_end_line = modified_lines.len;
            const modified_end_column = if (modified_lines.len > 0) modified_lines[modified_lines.len - 1].len + 1 else 1;
            const range = RangeMapping.init(
                Range.init(1, 1, original_end_line, original_end_column),
                Range.init(1, 1, modified_end_line, modified_end_column),
            );
            if (raw_changes) |raw| {
                try raw.append(allocator, range);
            }

            const inner = try allocator.alloc(RangeMapping, 1);
            errdefer allocator.free(inner);
            inner[0] = range;
            const changes = try allocator.alloc(DetailedLineRangeMapping, 1);
            errdefer allocator.free(changes);
            changes[0] = DetailedLineRangeMapping.init(
                LineRange.init(1, original_lines.len + 1),
                LineRange.init(1, modified_lines.len + 1),
                inner,
            );
            errdefer changes[0].deinit(allocator);
            return LinesDiff.init(
                allocator,
                changes,
                try allocator.alloc(MovedText, 0),
                false,
            );
        }

        if (options.isCanceled()) {
            return LinesDiff.init(
                allocator,
                try allocator.alloc(DetailedLineRangeMapping, 0),
                try allocator.alloc(MovedText, 0),
                true,
            );
        }

        const has_cancel = options.canceled != null or options.secondary_canceled != null;
        var date_timeout: DateTimeout = undefined;
        const timeout: ITimeout = if (options.maxComputationTimeMs == 0 and !has_cancel)
            InfiniteTimeout.getInstance()
        else if (options.maxComputationTimeMs == 0) blk: {
            date_timeout = DateTimeout.initCancelOnly(options.io, options.canceled, options.secondary_canceled);
            break :blk date_timeout.interface();
        } else blk: {
            date_timeout = try DateTimeout.init(options.io, options.maxComputationTimeMs);
            date_timeout.canceled = options.canceled;
            date_timeout.secondary_canceled = options.secondary_canceled;
            break :blk date_timeout.interface();
        };
        const opt_timeout: ?ITimeout = if (options.maxComputationTimeMs == 0 and !has_cancel) null else timeout;
        const consider_whitespace_changes = !options.ignoreTrimWhitespace;

        var perfect_hashes: std.StringHashMapUnmanaged(usize) = .empty;
        defer perfect_hashes.deinit(allocator);
        const estimated_unique = @max(original_lines.len, modified_lines.len) + 16;
        try perfect_hashes.ensureTotalCapacity(allocator, @intCast(@min(estimated_unique, std.math.maxInt(u32))));

        const all_hashes = try allocator.alloc(u64, original_lines.len + modified_lines.len);
        defer allocator.free(all_hashes);
        const original_lines_hashes = all_hashes[0..original_lines.len];
        const modified_lines_hashes = all_hashes[original_lines.len..];

        for (original_lines, 0..) |line, i| {
            original_lines_hashes[i] = try getOrCreateHash(allocator, &perfect_hashes, std.mem.trim(u8, line, " \t\r\n"));
        }
        for (modified_lines, 0..) |line, i| {
            modified_lines_hashes[i] = try getOrCreateHash(allocator, &perfect_hashes, std.mem.trim(u8, line, " \t\r\n"));
        }

        var sequence1 = LineSequence.init(original_lines_hashes, original_lines);
        var sequence2 = LineSequence.init(modified_lines_hashes, modified_lines);

        var scratch = RefineScratch.init(allocator);
        defer scratch.deinit(allocator);

        var line_alignments: std.ArrayList(SequenceDiff) = .empty;
        defer line_alignments.deinit(allocator);

        var dynamic_programming = DynamicProgrammingDiffing{};
        var myers = MyersDiffAlgorithm{};

        var hit_timeout: bool = false;
        if (sequence1.length() + sequence2.length() < 1700) {
            // Use the improved algorithm for small files
            var score_context = ScoreContext{
                .original_lines = original_lines,
                .modified_lines = modified_lines,
            };
            hit_timeout = try dynamic_programming.computeInto(
                allocator,
                &scratch.dp,
                sequence1.sequence(),
                sequence2.sequence(),
                opt_timeout,
                EqualityScore{ .context = &score_context, .score = ScoreContext.score },
                &line_alignments,
            );
        } else {
            hit_timeout = try myers.computeInto(
                allocator,
                &scratch.myers,
                sequence1.sequence(),
                sequence2.sequence(),
                opt_timeout,
                &line_alignments,
            );
        }

        if (options.isCanceled()) {
            return LinesDiff.init(
                allocator,
                try allocator.alloc(DetailedLineRangeMapping, 0),
                try allocator.alloc(MovedText, 0),
                true,
            );
        }

        heuristics.optimizeSequenceDiffsInPlace(
            sequence1.sequence(),
            sequence2.sequence(),
            &line_alignments,
        );
        heuristics.removeVeryShortMatchingLinesBetweenDiffsInPlace(
            sequence1,
            &line_alignments,
        );

        var alignments: std.ArrayList(RangeMapping) = .empty;
        defer alignments.deinit(allocator);

        var seq1_last_start: usize = 0;
        var seq2_last_start: usize = 0;

        for (line_alignments.items) |diff_value| {
            if (options.isCanceled()) {
                return LinesDiff.init(
                    allocator,
                    try allocator.alloc(DetailedLineRangeMapping, 0),
                    try allocator.alloc(MovedText, 0),
                    true,
                );
            }
            std.debug.assert(diff_value.seq1Range.start - seq1_last_start == diff_value.seq2Range.start - seq2_last_start);

            const equal_lines_count = diff_value.seq1Range.start - seq1_last_start;
            if (try self.scanForWhitespaceChanges(
                allocator,
                &scratch,
                original_lines,
                modified_lines,
                &alignments,
                seq1_last_start,
                seq2_last_start,
                equal_lines_count,
                consider_whitespace_changes,
                opt_timeout,
                options,
                raw_changes,
            )) {
                hit_timeout = true;
            }

            seq1_last_start = diff_value.seq1Range.endExclusive;
            seq2_last_start = diff_value.seq2Range.endExclusive;

            if (try self.refineDiffInto(
                allocator,
                &scratch,
                original_lines,
                modified_lines,
                diff_value,
                opt_timeout,
                consider_whitespace_changes,
                options,
                &alignments,
                raw_changes,
            )) {
                hit_timeout = true;
            }
        }

        if (try self.scanForWhitespaceChanges(
            allocator,
            &scratch,
            original_lines,
            modified_lines,
            &alignments,
            seq1_last_start,
            seq2_last_start,
            original_lines.len - seq1_last_start,
            consider_whitespace_changes,
            opt_timeout,
            options,
            raw_changes,
        )) {
            hit_timeout = true;
        }

        var original_text = AbstractText.initArray(allocator, original_lines);
        defer original_text.deinit();
        var modified_text = AbstractText.initArray(allocator, modified_lines);
        defer modified_text.deinit();

        const changes = try lineRangeMappingFromRangeMappings(allocator, alignments.items, &original_text, &modified_text, false);
        errdefer {
            for (changes) |*change| {
                change.deinit(allocator);
            }
            allocator.free(changes);
        }

        var moves: []MovedText = undefined;
        if (options.computeMoves) {
            moves = try self.computeMoves(
                allocator,
                &scratch,
                changes,
                original_lines,
                modified_lines,
                original_lines_hashes,
                modified_lines_hashes,
                timeout,
                opt_timeout,
                consider_whitespace_changes,
                options,
            );
        } else {
            moves = try allocator.alloc(MovedText, 0);
        }

        return LinesDiff.init(allocator, changes, moves, hit_timeout);
    }

    fn computeMoves(
        self: *const Self,
        allocator: Allocator,
        scratch: *RefineScratch,
        changes: []DetailedLineRangeMapping,
        original_lines: []const []const u8,
        modified_lines: []const []const u8,
        hashed_original_lines: []const u64,
        hashed_modified_lines: []const u64,
        timeout: ITimeout,
        opt_timeout: ?ITimeout,
        consider_whitespace_changes: bool,
        options: ILinesDiffComputerOptions,
    ) ![]MovedText {
        const moves = try computeMovedLines(
            allocator,
            changes,
            original_lines,
            modified_lines,
            hashed_original_lines,
            hashed_modified_lines,
            timeout,
        );
        defer allocator.free(moves);

        if (moves.len == 0) {
            return allocator.alloc(MovedText, 0);
        }

        var original_text = AbstractText.initArray(allocator, original_lines);
        defer original_text.deinit();
        var modified_text = AbstractText.initArray(allocator, modified_lines);
        defer modified_text.deinit();

        var result = try std.ArrayList(MovedText).initCapacity(allocator, moves.len);
        errdefer {
            for (result.items) |*m| m.deinit(allocator);
            result.deinit(allocator);
        }

        var move_alignments: std.ArrayList(RangeMapping) = .empty;
        defer move_alignments.deinit(allocator);

        for (moves) |move| {
            move_alignments.clearRetainingCapacity();
            _ = try self.refineDiffInto(
                allocator,
                scratch,
                original_lines,
                modified_lines,
                SequenceDiff.init(move.original.toOffsetRange(), move.modified.toOffsetRange()),
                opt_timeout,
                consider_whitespace_changes,
                options,
                &move_alignments,
                null,
            );
            const mappings = try lineRangeMappingFromRangeMappings(allocator, move_alignments.items, &original_text, &modified_text, true);
            result.appendAssumeCapacity(MovedText.init(move, mappings));
        }

        return result.toOwnedSlice(allocator);
    }

    fn scanForWhitespaceChanges(
        self: *const Self,
        allocator: Allocator,
        scratch: *RefineScratch,
        original_lines: []const []const u8,
        modified_lines: []const []const u8,
        alignments: *std.ArrayList(RangeMapping),
        seq1_last_start: usize,
        seq2_last_start: usize,
        equal_lines_count: usize,
        consider_whitespace_changes: bool,
        timeout: ?ITimeout,
        options: ILinesDiffComputerOptions,
        raw_changes: ?*std.ArrayList(RangeMapping),
    ) !bool {
        if (!consider_whitespace_changes) {
            return false;
        }

        var hit_timeout = false;
        var i: usize = 0;
        while (i < equal_lines_count) : (i += 1) {
            const seq1_offset = seq1_last_start + i;
            const seq2_offset = seq2_last_start + i;
            if (!std.mem.eql(u8, original_lines[seq1_offset], modified_lines[seq2_offset])) {
                // This is because of whitespace changes, diff these lines
                if (try self.refineDiffInto(
                    allocator,
                    scratch,
                    original_lines,
                    modified_lines,
                    SequenceDiff.init(
                        OffsetRange.init(seq1_offset, seq1_offset + 1),
                        OffsetRange.init(seq2_offset, seq2_offset + 1),
                    ),
                    timeout,
                    consider_whitespace_changes,
                    options,
                    alignments,
                    raw_changes,
                )) {
                    hit_timeout = true;
                }
            }
        }
        return hit_timeout;
    }

    fn refineDiffInto(
        self: *const Self,
        allocator: Allocator,
        scratch: *RefineScratch,
        original_lines: []const []const u8,
        modified_lines: []const []const u8,
        diff_value: SequenceDiff,
        timeout: ?ITimeout,
        consider_whitespace_changes: bool,
        options: ILinesDiffComputerOptions,
        out_alignments: *std.ArrayList(RangeMapping),
        raw_changes: ?*std.ArrayList(RangeMapping),
    ) !bool {
        _ = self;
        const line_range_mapping = toLineRangeMapping(diff_value);
        const character_range_mapping = try line_range_mapping.toRangeMapping2(original_lines, modified_lines);

        try scratch.slice1.reset(original_lines, character_range_mapping.originalRange, consider_whitespace_changes);
        try scratch.slice2.reset(modified_lines, character_range_mapping.modifiedRange, consider_whitespace_changes);

        const use_dynamic_programming = scratch.slice1.length() + scratch.slice2.length() < 500;
        var dynamic_programming = DynamicProgrammingDiffing{};
        var myers = MyersDiffAlgorithm{};

        var hit_timeout = if (use_dynamic_programming)
            try dynamic_programming.computeInto(allocator, &scratch.dp, scratch.slice1.sequence(), scratch.slice2.sequence(), timeout, null, &scratch.diffs)
        else
            try myers.computeInto(allocator, &scratch.myers, scratch.slice1.sequence(), scratch.slice2.sequence(), timeout, &scratch.diffs);

        if (raw_changes) |raw| {
            // The small-slice display algorithm favors consecutive matches over the longest common subsequence.
            const raw_slice = if (use_dynamic_programming and !hit_timeout) blk: {
                if (try myers.computeInto(allocator, &scratch.myers, scratch.slice1.sequence(), scratch.slice2.sequence(), timeout, &scratch.raw_diffs)) {
                    hit_timeout = true;
                }
                break :blk scratch.raw_diffs.items;
            } else scratch.diffs.items;

            try raw.ensureUnusedCapacity(allocator, raw_slice.len);
            for (raw_slice) |change| {
                raw.appendAssumeCapacity(RangeMapping.init(
                    scratch.slice1.translateRange(change.seq1Range),
                    scratch.slice2.translateRange(change.seq2Range),
                ));
            }
        }

        if (options.isCanceled()) return true;

        heuristics.optimizeSequenceDiffsInPlace(scratch.slice1.sequence(), scratch.slice2.sequence(), &scratch.diffs);
        try heuristics.extendDiffsToEntireWordIfAppropriateInPlace(
            allocator,
            &scratch.heuristics_scratch,
            &scratch.slice1,
            &scratch.slice2,
            &scratch.diffs,
            findWordContainingAny,
            false,
        );

        if (options.extendToSubwords) {
            try heuristics.extendDiffsToEntireWordIfAppropriateInPlace(
                allocator,
                &scratch.heuristics_scratch,
                &scratch.slice1,
                &scratch.slice2,
                &scratch.diffs,
                findSubWordContainingAny,
                true,
            );
        }

        heuristics.removeShortMatchesInPlace(&scratch.diffs);
        try heuristics.removeVeryShortMatchingTextBetweenLongDiffsInPlace(
            allocator,
            &scratch.heuristics_scratch,
            &scratch.slice1,
            &scratch.slice2,
            &scratch.diffs,
        );

        try out_alignments.ensureUnusedCapacity(allocator, scratch.diffs.items.len);
        for (scratch.diffs.items) |current| {
            out_alignments.appendAssumeCapacity(RangeMapping.init(
                scratch.slice1.translateRange(current.seq1Range),
                scratch.slice2.translateRange(current.seq2Range),
            ));
        }

        return hit_timeout;
    }

    fn computeDiffAny(
        context: *anyopaque,
        allocator: Allocator,
        original_lines: []const []const u8,
        modified_lines: []const []const u8,
        options: ILinesDiffComputerOptions,
    ) anyerror!LinesDiff {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.computeDiff(allocator, original_lines, modified_lines, options);
    }

    pub fn asLinesDiffComputer(self: *Self) ILinesDiffComputer {
        return .{
            .context = self,
            .compute_diff = computeDiffAny,
        };
    }
};

const ScoreContext = struct {
    original_lines: []const []const u8,
    modified_lines: []const []const u8,

    /// The upstream implementation uses fractional scores. Scale them to
    /// integers to preserve their ordering with the integer-based DP port.
    fn score(context: *anyopaque, offset1: usize, offset2: usize) isize {
        const self: *ScoreContext = @ptrCast(@alignCast(context));
        const original = self.original_lines[offset1];
        const modified = self.modified_lines[offset2];
        if (std.mem.eql(u8, original, modified)) {
            if (modified.len == 0) {
                return 100; // 0.1
            }
            return 1000 + @as(isize, @intFromFloat(@round(1000.0 * @log(1.0 + @as(f64, @floatFromInt(modified.len))))));
        }
        return 990; // 0.99
    }
};

fn emptyDiff(allocator: Allocator) !LinesDiff {
    const changes = try allocator.alloc(DetailedLineRangeMapping, 0);
    errdefer allocator.free(changes);
    const moves = try allocator.alloc(MovedText, 0);
    return LinesDiff.init(allocator, changes, moves, false);
}

fn getOrCreateHash(allocator: Allocator, perfect_hashes: *std.StringHashMapUnmanaged(usize), text: []const u8) !u64 {
    const gop = try perfect_hashes.getOrPut(allocator, text);
    if (!gop.found_existing) {
        gop.value_ptr.* = perfect_hashes.count() - 1;
    }
    return gop.value_ptr.*;
}

fn linesEqual(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) {
        return false;
    }
    for (a, b) |line_a, line_b| {
        if (!std.mem.eql(u8, line_a, line_b)) {
            return false;
        }
    }
    return true;
}

fn findWordContainingAny(sequence: *const LinesSliceCharSequence, index: usize) ?OffsetRange {
    return sequence.findWordContaining(index);
}

fn findSubWordContainingAny(sequence: *const LinesSliceCharSequence, index: usize) ?OffsetRange {
    return sequence.findSubWordContaining(index);
}

fn toLineRangeMapping(sequence_diff: SequenceDiff) LineRangeMapping {
    return LineRangeMapping.init(
        LineRange.init(sequence_diff.seq1Range.start + 1, sequence_diff.seq1Range.endExclusive + 1),
        LineRange.init(sequence_diff.seq2Range.start + 1, sequence_diff.seq2Range.endExclusive + 1),
    );
}

test "DefaultLinesDiffComputer: simple change" {
    const allocator = std.testing.allocator;

    const original = [_][]const u8{ "aaa", "bbb", "ccc" };
    const modified = [_][]const u8{ "aaa", "xxx", "ccc" };

    var computer = DefaultLinesDiffComputer.init();
    const options = ILinesDiffComputerOptions{
        .ignoreTrimWhitespace = false,
        .io = std.testing.io,
        .maxComputationTimeMs = 0,
        .computeMoves = false,
        .extendToSubwords = false,
    };
    var result = try computer.computeDiff(allocator, &original, &modified, options);
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.changes.len);
    try std.testing.expectEqual(LineRange.init(2, 3), result.changes[0].original);
    try std.testing.expectEqual(LineRange.init(2, 3), result.changes[0].modified);
    try std.testing.expect(!result.hit_timeout);
    try std.testing.expectEqual(@as(usize, 0), result.moves.len);
    try std.testing.expectEqual(@as(usize, 1), result.changes[0].inner_changes.?.len);
}

test "DefaultLinesDiffComputer: empty line diff" {
    const allocator = std.testing.allocator;

    const original = [_][]const u8{"hello"};
    const modified = [_][]const u8{""};

    var computer = DefaultLinesDiffComputer.init();
    const options = ILinesDiffComputerOptions{
        .ignoreTrimWhitespace = false,
        .io = std.testing.io,
        .maxComputationTimeMs = 0,
        .computeMoves = false,
        .extendToSubwords = false,
    };
    var result = try computer.computeDiff(allocator, &original, &modified, options);
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.changes.len);
    try std.testing.expectEqual(LineRange.init(1, 2), result.changes[0].original);
    try std.testing.expectEqual(LineRange.init(1, 2), result.changes[0].modified);
}

test "DefaultLinesDiffComputer: whitespace only change" {
    const allocator = std.testing.allocator;

    const original = [_][]const u8{"aaa  "};
    const modified = [_][]const u8{"aaa"};

    var computer = DefaultLinesDiffComputer.init();

    const ignore_options = ILinesDiffComputerOptions{
        .ignoreTrimWhitespace = true,
        .io = std.testing.io,
        .maxComputationTimeMs = 0,
        .computeMoves = false,
        .extendToSubwords = false,
    };
    var ignored = try computer.computeDiff(allocator, &original, &modified, ignore_options);
    defer ignored.deinit();
    try std.testing.expectEqual(@as(usize, 0), ignored.changes.len);

    const consider_options = ILinesDiffComputerOptions{
        .ignoreTrimWhitespace = false,
        .io = std.testing.io,
        .maxComputationTimeMs = 0,
        .computeMoves = false,
        .extendToSubwords = false,
    };
    var considered = try computer.computeDiff(allocator, &original, &modified, consider_options);
    defer considered.deinit();
    try std.testing.expectEqual(@as(usize, 1), considered.changes.len);
}

test "DefaultLinesDiffComputer: computes moves and raw changes" {
    const allocator = std.testing.allocator;

    const original = [_][]const u8{ "aaaaaa", "bbbbbb", "cccccc", "xxxxxx", "yyyyyy", "zzzzzz" };
    const modified = [_][]const u8{ "xxxxxx", "yyyyyy", "zzzzzz", "aaaaaa", "bbbbbb", "cccccc" };

    var computer = DefaultLinesDiffComputer.init();
    const options = ILinesDiffComputerOptions{
        .ignoreTrimWhitespace = false,
        .io = std.testing.io,
        .maxComputationTimeMs = 0,
        .computeMoves = true,
        .extendToSubwords = false,
    };
    var result = try computer.computeDiffWithRawChanges(allocator, &original, &modified, options);
    defer result.diff.deinit();
    defer allocator.free(result.raw_changes);

    try std.testing.expectEqual(@as(usize, 1), result.diff.moves.len);
    try std.testing.expectEqual(@as(usize, 3), result.diff.moves[0].lineRangeMapping.original.length());
    try std.testing.expectEqual(@as(usize, 3), result.diff.moves[0].lineRangeMapping.modified.length());
    try std.testing.expect(result.raw_changes.len > 0);
}

test "DefaultLinesDiffComputer: interface adapter" {
    const allocator = std.testing.allocator;

    const original = [_][]const u8{ "a", "b" };
    const modified = [_][]const u8{ "a", "c" };

    var computer = DefaultLinesDiffComputer.init();
    const computer_interface = computer.asLinesDiffComputer();
    const options = ILinesDiffComputerOptions{
        .ignoreTrimWhitespace = false,
        .io = std.testing.io,
        .maxComputationTimeMs = 0,
        .computeMoves = false,
        .extendToSubwords = false,
    };
    var result = try computer_interface.computeDiff(allocator, &original, &modified, options);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.changes.len);
}
