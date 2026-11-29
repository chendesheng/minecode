// Port of `src/vs/editor/common/diff/defaultLinesDiffComputer/computeMovedLines.ts`.
//
// Zig allocation adaptation: uses `[3]u64` hash keys with a flat linked-list
// node pool instead of formatted string keys + per-key ArrayLists, reuses
// ping-pong mapping lists, LineRangeSet scratch buffers, and Myers/sequence
// scratch buffers across iterations, and filters/joins moves in place.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const utils = @import("../../../../base/common/utils.zig");
const findLastIdxMonotonous = utils.findLastIdxMonotonous;
const diff = @import("algorithms/diffAlgorithm.zig");
const ITimeout = diff.ITimeout;
const InfiniteTimeout = diff.InfiniteTimeout;
const SequenceDiff = diff.SequenceDiff;
const MyersDiffAlgorithm = @import("algorithms/myersDiffAlgorithm.zig").MyersDiffAlgorithm;
const LineRange = @import("../../core/ranges/lineRange.zig").LineRange;
const LineRangeSet = @import("../../core/ranges/lineRange.zig").LineRangeSet;
const Range = @import("../../core/range.zig").Range;
const LineRangeMapping = @import("../rangeMapping.zig").LineRangeMapping;
const DetailedLineRangeMapping = @import("../rangeMapping.zig").DetailedLineRangeMapping;
const LinesSliceCharSequence = @import("linesSliceCharSequence.zig").LinesSliceCharSequence;
const LineRangeFragment = @import("utils.zig").LineRangeFragment;
const isSpace = @import("utils.zig").isSpace;

pub fn computeMovedLines(
    allocator: Allocator,
    changes: []DetailedLineRangeMapping,
    original_lines: []const []const u8,
    modified_lines: []const []const u8,
    hashed_original_lines: []const u64,
    hashed_modified_lines: []const u64,
    timeout: ITimeout,
) ![]LineRangeMapping {
    var moves: std.ArrayList(LineRangeMapping) = .empty;
    errdefer moves.deinit(allocator);

    const excluded_changes = try computeMovesFromSimpleDeletionsToSimpleInsertions(
        allocator,
        changes,
        original_lines,
        modified_lines,
        timeout,
        &moves,
    );
    defer allocator.free(excluded_changes);

    if (!timeout.isValid()) {
        moves.deinit(allocator);
        return allocator.alloc(LineRangeMapping, 0);
    }

    var filtered_count: usize = 0;
    for (excluded_changes) |excluded| {
        if (!excluded) filtered_count += 1;
    }

    var filtered_changes = try std.ArrayList(DetailedLineRangeMapping).initCapacity(allocator, filtered_count);
    defer filtered_changes.deinit(allocator);
    for (changes, 0..) |change, i| {
        if (!excluded_changes[i]) {
            filtered_changes.appendAssumeCapacity(change);
        }
    }

    const timed_out = try computeUnchangedMoves(
        allocator,
        filtered_changes.items,
        hashed_original_lines,
        hashed_modified_lines,
        original_lines,
        modified_lines,
        timeout,
        &moves,
    );
    _ = timed_out;

    joinCloseConsecutiveMovesInPlace(&moves);

    // Ignore too short moves (in place)
    var write: usize = 0;
    for (moves.items) |current| {
        const original_offset_range = current.original.toOffsetRange();
        const lines = original_lines[original_offset_range.start..original_offset_range.endExclusive];
        var original_text_len: usize = 0;
        var long_line_count: usize = 0;
        for (lines, 0..) |line, i| {
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len >= 2) {
                long_line_count += 1;
            }
            original_text_len += trimmed.len;
            if (i + 1 < lines.len) {
                original_text_len += 1;
            }
        }
        if (original_text_len >= 15 and long_line_count >= 2) {
            moves.items[write] = current;
            write += 1;
        }
    }
    moves.items.len = write;

    removeMovesInSameDiffInPlace(changes, &moves);
    return moves.toOwnedSlice(allocator);
}

const DeletionFragment = struct {
    fragment: LineRangeFragment,
    source_index: usize,
    used: bool = false,
};

fn computeMovesFromSimpleDeletionsToSimpleInsertions(
    allocator: Allocator,
    changes: []DetailedLineRangeMapping,
    original_lines: []const []const u8,
    modified_lines: []const []const u8,
    timeout: ITimeout,
    moves: *std.ArrayList(LineRangeMapping),
) ![]bool {
    const excluded_changes = try allocator.alloc(bool, changes.len);
    errdefer allocator.free(excluded_changes);
    @memset(excluded_changes, false);

    var del_count: usize = 0;
    var ins_count: usize = 0;
    for (changes) |change| {
        if (change.modified.isEmpty() and change.original.length() >= 3) del_count += 1;
        if (change.original.isEmpty() and change.modified.length() >= 3) ins_count += 1;
    }
    if (del_count == 0 or ins_count == 0) {
        return excluded_changes;
    }

    var deletions = try std.ArrayList(DeletionFragment).initCapacity(allocator, del_count);
    defer deletions.deinit(allocator);

    var insertions = try std.ArrayList(DeletionFragment).initCapacity(allocator, ins_count);
    defer insertions.deinit(allocator);

    for (changes, 0..) |change, i| {
        if (change.modified.isEmpty() and change.original.length() >= 3) {
            deletions.appendAssumeCapacity(.{
                .fragment = LineRangeFragment.init(change.original, original_lines, change),
                .source_index = i,
            });
        }
        if (change.original.isEmpty() and change.modified.length() >= 3) {
            insertions.appendAssumeCapacity(.{
                .fragment = LineRangeFragment.init(change.modified, modified_lines, change),
                .source_index = i,
            });
        }
    }

    for (deletions.items) |*deletion| {
        var highest_similarity: f64 = -1;
        var best: ?usize = null;
        for (insertions.items, 0..) |*insertion, i| {
            if (insertion.used) continue;
            const similarity = deletion.fragment.computeSimilarity(&insertion.fragment);
            if (similarity > highest_similarity) {
                highest_similarity = similarity;
                best = i;
            }
        }

        if (highest_similarity > 0.90) {
            if (best) |best_index| {
                insertions.items[best_index].used = true;
                const insertion = &insertions.items[best_index];
                try moves.append(allocator, LineRangeMapping.init(deletion.fragment.range, insertion.fragment.range));
                excluded_changes[deletion.source_index] = true;
                excluded_changes[insertion.source_index] = true;
            }
        }

        if (!timeout.isValid()) {
            return excluded_changes;
        }
    }

    return excluded_changes;
}

const PossibleMapping = struct {
    modified_line_range: LineRange,
    original_line_range: LineRange,
};

const HashTriplet = [3]u64;
const no_node: u32 = std.math.maxInt(u32);

const RangeNode = struct {
    range: LineRange,
    next: u32,
};

const RangeBucket = struct {
    head: u32,
    tail: u32,
};

const SimilarScratch = struct {
    seq1: LinesSliceCharSequence,
    seq2: LinesSliceCharSequence,
    myers: MyersDiffAlgorithm.Scratch = .{},
    diffs: std.ArrayList(SequenceDiff) = .empty,

    fn init(allocator: Allocator) SimilarScratch {
        return .{
            .seq1 = LinesSliceCharSequence.initEmpty(allocator),
            .seq2 = LinesSliceCharSequence.initEmpty(allocator),
        };
    }

    fn deinit(self: *SimilarScratch, allocator: Allocator) void {
        self.seq1.deinit();
        self.seq2.deinit();
        self.myers.deinit(allocator);
        self.diffs.deinit(allocator);
    }
};

fn computeUnchangedMoves(
    allocator: Allocator,
    changes: []DetailedLineRangeMapping,
    hashed_original_lines: []const u64,
    hashed_modified_lines: []const u64,
    original_lines: []const []const u8,
    modified_lines: []const []const u8,
    timeout: ITimeout,
    out_moves: *std.ArrayList(LineRangeMapping),
) !bool {
    var total_orig_windows: usize = 0;
    for (changes) |change| {
        if (change.original.length() >= 3) {
            total_orig_windows += change.original.length() - 2;
        }
    }
    if (total_orig_windows == 0) {
        return false;
    }

    var original3_line_hashes: std.AutoHashMapUnmanaged(HashTriplet, RangeBucket) = .empty;
    defer original3_line_hashes.deinit(allocator);
    try original3_line_hashes.ensureTotalCapacity(allocator, @intCast(total_orig_windows));

    var range_nodes = try std.ArrayList(RangeNode).initCapacity(allocator, total_orig_windows);
    defer range_nodes.deinit(allocator);

    for (changes) |change| {
        var i = change.original.startLineNumber;
        while (i + 2 < change.original.endLineNumberExclusive) : (i += 1) {
            const key = HashTriplet{
                hashed_original_lines[i - 1],
                hashed_original_lines[i],
                hashed_original_lines[i + 1],
            };
            const node_idx: u32 = @intCast(range_nodes.items.len);
            range_nodes.appendAssumeCapacity(.{
                .range = LineRange.init(i, i + 3),
                .next = no_node,
            });
            const gop = original3_line_hashes.getOrPutAssumeCapacity(key);
            if (gop.found_existing) {
                range_nodes.items[gop.value_ptr.tail].next = node_idx;
                gop.value_ptr.tail = node_idx;
            } else {
                gop.value_ptr.* = .{ .head = node_idx, .tail = node_idx };
            }
        }
    }

    var possible_mappings: std.ArrayList(PossibleMapping) = .empty;
    defer possible_mappings.deinit(allocator);

    std.mem.sort(DetailedLineRangeMapping, changes, {}, struct {
        fn lessThan(_: void, a: DetailedLineRangeMapping, b: DetailedLineRangeMapping) bool {
            return a.modified.startLineNumber < b.modified.startLineNumber;
        }
    }.lessThan);

    var last_mappings: std.ArrayList(usize) = .empty;
    defer last_mappings.deinit(allocator);
    var next_mappings: std.ArrayList(usize) = .empty;
    defer next_mappings.deinit(allocator);

    for (changes) |change| {
        last_mappings.clearRetainingCapacity();

        var i = change.modified.startLineNumber;
        while (i + 2 < change.modified.endLineNumberExclusive) : (i += 1) {
            const key = HashTriplet{
                hashed_modified_lines[i - 1],
                hashed_modified_lines[i],
                hashed_modified_lines[i + 1],
            };

            const current_modified_range = LineRange.init(i, i + 3);
            next_mappings.clearRetainingCapacity();

            if (original3_line_hashes.get(key)) |bucket| {
                var node_idx = bucket.head;
                while (node_idx != no_node) {
                    const node = range_nodes.items[node_idx];
                    const range = node.range;
                    node_idx = node.next;

                    var extended = false;
                    for (last_mappings.items) |last_index| {
                        const last_mapping = &possible_mappings.items[last_index];
                        // does this match extend some last match?
                        if (last_mapping.original_line_range.endLineNumberExclusive + 1 == range.endLineNumberExclusive and
                            last_mapping.modified_line_range.endLineNumberExclusive + 1 == current_modified_range.endLineNumberExclusive)
                        {
                            last_mapping.original_line_range = LineRange.init(last_mapping.original_line_range.startLineNumber, range.endLineNumberExclusive);
                            last_mapping.modified_line_range = LineRange.init(last_mapping.modified_line_range.startLineNumber, current_modified_range.endLineNumberExclusive);
                            try next_mappings.append(allocator, last_index);
                            extended = true;
                            break;
                        }
                    }
                    if (extended) {
                        continue;
                    }

                    const mapping_index = possible_mappings.items.len;
                    try possible_mappings.append(allocator, .{
                        .modified_line_range = current_modified_range,
                        .original_line_range = range,
                    });
                    try next_mappings.append(allocator, mapping_index);
                }
            }

            std.mem.swap(std.ArrayList(usize), &last_mappings, &next_mappings);
        }

        if (!timeout.isValid()) {
            return true;
        }
    }

    if (possible_mappings.items.len == 0) {
        return false;
    }

    std.mem.sort(PossibleMapping, possible_mappings.items, {}, struct {
        fn lessThan(_: void, a: PossibleMapping, b: PossibleMapping) bool {
            return a.modified_line_range.length() > b.modified_line_range.length();
        }
    }.lessThan);

    var modified_set = LineRangeSet.empty(allocator);
    defer modified_set.deinit();
    var original_set = LineRangeSet.empty(allocator);
    defer original_set.deinit();

    var mod_sections = ArrayList(LineRange).init(allocator);
    defer mod_sections.deinit();
    var orig_sections = ArrayList(LineRange).init(allocator);
    defer orig_sections.deinit();
    var intersected_sections = ArrayList(LineRange).init(allocator);
    defer intersected_sections.deinit();

    const start_move_idx = out_moves.items.len;

    for (possible_mappings.items) |mapping| {
        const diff_orig_to_mod: isize = @as(isize, @intCast(mapping.modified_line_range.startLineNumber)) -
            @as(isize, @intCast(mapping.original_line_range.startLineNumber));

        try modified_set.subtractFromInto(mapping.modified_line_range, &mod_sections);
        if (mod_sections.items.len == 0) continue;

        try original_set.subtractFromInto(mapping.original_line_range, &orig_sections);
        if (orig_sections.items.len == 0) continue;

        for (orig_sections.items) |*r| {
            r.* = r.deltaSigned(diff_orig_to_mod);
        }

        try intersectNormalizedRanges(mod_sections.items, orig_sections.items, &intersected_sections);

        for (intersected_sections.items) |s| {
            if (s.length() < 3) {
                continue;
            }
            const modified_line_range = s;
            const original_line_range = s.deltaSigned(-diff_orig_to_mod);

            try out_moves.append(allocator, LineRangeMapping.init(original_line_range, modified_line_range));

            try modified_set.addRange(modified_line_range);
            try original_set.addRange(original_line_range);
        }
    }

    const added_moves = out_moves.items[start_move_idx..];
    if (added_moves.len == 0) {
        return false;
    }

    std.mem.sort(LineRangeMapping, added_moves, {}, struct {
        fn lessThan(_: void, a: LineRangeMapping, b: LineRangeMapping) bool {
            return a.original.startLineNumber < b.original.startLineNumber;
        }
    }.lessThan);

    var similar_scratch = SimilarScratch.init(allocator);
    defer similar_scratch.deinit(allocator);

    for (added_moves, 0..) |move, move_index| {
        const first_touching_change_orig_index = findLastIdxMonotonous(
            DetailedLineRangeMapping,
            changes,
            move.original.startLineNumber,
            struct {
                fn pred(change: DetailedLineRangeMapping, line: usize) bool {
                    return change.original.startLineNumber <= line;
                }
            }.pred,
            0,
            changes.len,
        );
        const first_touching_change_mod_index = findLastIdxMonotonous(
            DetailedLineRangeMapping,
            changes,
            move.modified.startLineNumber,
            struct {
                fn pred(change: DetailedLineRangeMapping, line: usize) bool {
                    return change.modified.startLineNumber <= line;
                }
            }.pred,
            0,
            changes.len,
        );

        const first_touching_change_orig = changes[first_touching_change_orig_index orelse continue];
        const first_touching_change_mod = changes[first_touching_change_mod_index orelse continue];

        const lines_above = @max(
            move.original.startLineNumber - first_touching_change_orig.original.startLineNumber,
            move.modified.startLineNumber - first_touching_change_mod.modified.startLineNumber,
        );

        const last_touching_change_orig_index = findLastIdxMonotonous(
            DetailedLineRangeMapping,
            changes,
            move.original.endLineNumberExclusive,
            struct {
                fn pred(change: DetailedLineRangeMapping, line: usize) bool {
                    return change.original.startLineNumber < line;
                }
            }.pred,
            0,
            changes.len,
        );
        const last_touching_change_mod_index = findLastIdxMonotonous(
            DetailedLineRangeMapping,
            changes,
            move.modified.endLineNumberExclusive,
            struct {
                fn pred(change: DetailedLineRangeMapping, line: usize) bool {
                    return change.modified.startLineNumber < line;
                }
            }.pred,
            0,
            changes.len,
        );

        const last_touching_change_orig = changes[last_touching_change_orig_index orelse continue];
        const last_touching_change_mod = changes[last_touching_change_mod_index orelse continue];

        const lines_below_signed: isize = @max(
            @as(isize, @intCast(last_touching_change_orig.original.endLineNumberExclusive)) - @as(isize, @intCast(move.original.endLineNumberExclusive)),
            @as(isize, @intCast(last_touching_change_mod.modified.endLineNumberExclusive)) - @as(isize, @intCast(move.modified.endLineNumberExclusive)),
        );
        const lines_below: usize = if (lines_below_signed < 0) 0 else @intCast(lines_below_signed);

        var extend_to_top: usize = 0;
        while (extend_to_top < lines_above) : (extend_to_top += 1) {
            const orig_line = move.original.startLineNumber - extend_to_top - 1;
            const mod_line = move.modified.startLineNumber - extend_to_top - 1;
            if (orig_line < 1 or mod_line < 1) {
                break;
            }
            if (modified_set.contains(mod_line) or original_set.contains(orig_line)) {
                break;
            }
            if (!try areLinesSimilar(allocator, &similar_scratch, original_lines[orig_line - 1], modified_lines[mod_line - 1], timeout)) {
                break;
            }
        }

        if (extend_to_top > 0) {
            try original_set.addRange(LineRange.init(move.original.startLineNumber - extend_to_top, move.original.startLineNumber));
            try modified_set.addRange(LineRange.init(move.modified.startLineNumber - extend_to_top, move.modified.startLineNumber));
        }

        var extend_to_bottom: usize = 0;
        while (extend_to_bottom < lines_below) : (extend_to_bottom += 1) {
            const orig_line = move.original.endLineNumberExclusive + extend_to_bottom;
            const mod_line = move.modified.endLineNumberExclusive + extend_to_bottom;
            if (orig_line > original_lines.len or mod_line > modified_lines.len) {
                break;
            }
            if (modified_set.contains(mod_line) or original_set.contains(orig_line)) {
                break;
            }
            if (!try areLinesSimilar(allocator, &similar_scratch, original_lines[orig_line - 1], modified_lines[mod_line - 1], timeout)) {
                break;
            }
        }

        if (extend_to_bottom > 0) {
            try original_set.addRange(LineRange.init(move.original.endLineNumberExclusive, move.original.endLineNumberExclusive + extend_to_bottom));
            try modified_set.addRange(LineRange.init(move.modified.endLineNumberExclusive, move.modified.endLineNumberExclusive + extend_to_bottom));
        }

        if (extend_to_top > 0 or extend_to_bottom > 0) {
            added_moves[move_index] = LineRangeMapping.init(
                LineRange.init(move.original.startLineNumber - extend_to_top, move.original.endLineNumberExclusive + extend_to_bottom),
                LineRange.init(move.modified.startLineNumber - extend_to_top, move.modified.endLineNumberExclusive + extend_to_bottom),
            );
        }
    }

    return false;
}

fn intersectNormalizedRanges(
    a: []const LineRange,
    b: []const LineRange,
    out: *ArrayList(LineRange),
) !void {
    out.clearRetainingCapacity();
    var i_1: usize = 0;
    var i_2: usize = 0;
    while (i_1 < a.len and i_2 < b.len) {
        const r1 = a[i_1];
        const r2 = b[i_2];
        if (r1.intersect(r2)) |inter| {
            if (!inter.isEmpty()) {
                try out.append(inter);
            }
        }
        if (r1.endLineNumberExclusive < r2.endLineNumberExclusive) {
            i_1 += 1;
        } else {
            i_2 += 1;
        }
    }
}

fn areLinesSimilar(
    allocator: Allocator,
    scratch: *SimilarScratch,
    line1: []const u8,
    line2: []const u8,
    timeout: ITimeout,
) !bool {
    if (std.mem.eql(u8, std.mem.trim(u8, line1, " \t\r\n"), std.mem.trim(u8, line2, " \t\r\n"))) {
        return true;
    }
    if (line1.len > 300 and line2.len > 300) {
        return false;
    }

    const lines1 = [_][]const u8{line1};
    const lines2 = [_][]const u8{line2};
    try scratch.seq1.reset(&lines1, Range.init(1, 1, 1, line1.len), false);
    try scratch.seq2.reset(&lines2, Range.init(1, 1, 1, line2.len), false);

    const algorithm = MyersDiffAlgorithm{};
    _ = try algorithm.computeInto(allocator, &scratch.myers, scratch.seq1.sequence(), scratch.seq2.sequence(), timeout, &scratch.diffs);

    // Count non-space chars in the inverted (equal) ranges of `line1` directly
    // without allocating an inverted slice.
    var common_non_space_char_count: usize = 0;
    var prev_end: usize = 0;
    for (scratch.diffs.items) |seq| {
        var idx = prev_end;
        while (idx < seq.seq1Range.start) : (idx += 1) {
            if (!isSpace(@intCast(line1[idx]))) {
                common_non_space_char_count += 1;
            }
        }
        prev_end = seq.seq1Range.endExclusive;
    }
    var tail_idx = prev_end;
    while (tail_idx < line1.len) : (tail_idx += 1) {
        if (!isSpace(@intCast(line1[tail_idx]))) {
            common_non_space_char_count += 1;
        }
    }

    const longer_line = if (line1.len > line2.len) line1 else line2;
    var longer_line_length: usize = 0;
    // Note: the original implementation iterates over `line1.length` here.
    var idx: usize = 0;
    while (idx < line1.len) : (idx += 1) {
        if (!isSpace(@intCast(longer_line[idx]))) {
            longer_line_length += 1;
        }
    }

    if (longer_line_length == 0) {
        return false;
    }

    const ratio = @as(f64, @floatFromInt(common_non_space_char_count)) / @as(f64, @floatFromInt(longer_line_length));
    return ratio > 0.6 and longer_line_length > 10;
}

fn joinCloseConsecutiveMovesInPlace(moves: *std.ArrayList(LineRangeMapping)) void {
    if (moves.items.len <= 1) {
        return;
    }

    std.mem.sort(LineRangeMapping, moves.items, {}, struct {
        fn lessThan(_: void, a: LineRangeMapping, b: LineRangeMapping) bool {
            return a.original.startLineNumber < b.original.startLineNumber;
        }
    }.lessThan);

    var write: usize = 1;
    for (moves.items[1..]) |current| {
        const last = moves.items[write - 1];

        const original_dist: isize = @as(isize, @intCast(current.original.startLineNumber)) - @as(isize, @intCast(last.original.endLineNumberExclusive));
        const modified_dist: isize = @as(isize, @intCast(current.modified.startLineNumber)) - @as(isize, @intCast(last.modified.endLineNumberExclusive));
        const current_move_after_last = original_dist >= 0 and modified_dist >= 0;

        if (current_move_after_last and original_dist + modified_dist <= 2) {
            moves.items[write - 1] = last.join(current);
            continue;
        }

        moves.items[write] = current;
        write += 1;
    }
    moves.items.len = write;
}

fn removeMovesInSameDiffInPlace(
    changes: []DetailedLineRangeMapping,
    moves: *std.ArrayList(LineRangeMapping),
) void {
    var write: usize = 0;
    for (moves.items) |move| {
        const diff_before_end_of_move_original = findLastIdxMonotonous(
            DetailedLineRangeMapping,
            changes,
            move.original.endLineNumberExclusive,
            struct {
                fn pred(change: DetailedLineRangeMapping, line: usize) bool {
                    return change.original.startLineNumber < line;
                }
            }.pred,
            0,
            changes.len,
        );
        const diff_before_end_of_move_modified = findLastIdxMonotonous(
            DetailedLineRangeMapping,
            changes,
            move.modified.endLineNumberExclusive,
            struct {
                fn pred(change: DetailedLineRangeMapping, line: usize) bool {
                    return change.modified.startLineNumber < line;
                }
            }.pred,
            0,
            changes.len,
        );

        const different_diffs = !std.meta.eql(diff_before_end_of_move_original, diff_before_end_of_move_modified);
        if (different_diffs) {
            moves.items[write] = move;
            write += 1;
        }
    }
    moves.items.len = write;
}

test "computeMovedLines: detects a moved block" {
    const allocator = std.testing.allocator;

    const original_lines = [_][]const u8{ "aaaaaa", "bbbbbb", "cccccc", "x", "y" };
    const modified_lines = [_][]const u8{ "x", "y", "aaaaaa", "bbbbbb", "cccccc" };

    const changes = [_]DetailedLineRangeMapping{
        DetailedLineRangeMapping.init(LineRange.init(1, 4), LineRange.init(1, 1), null),
        DetailedLineRangeMapping.init(LineRange.init(5, 5), LineRange.init(3, 6), null),
    };

    const hashes = [_]u64{};
    const timeout = InfiniteTimeout.getInstance();
    const moves = try computeMovedLines(allocator, @constCast(&changes), &original_lines, &modified_lines, &hashes, &hashes, timeout);
    defer allocator.free(moves);

    try std.testing.expectEqual(@as(usize, 1), moves.len);
    try std.testing.expectEqual(LineRange.init(1, 4), moves[0].original);
    try std.testing.expectEqual(LineRange.init(3, 6), moves[0].modified);
}

test "computeMovedLines: ignores short moves" {
    const allocator = std.testing.allocator;

    const original_lines = [_][]const u8{ "a", "b", "c", "x", "y" };
    const modified_lines = [_][]const u8{ "x", "y", "a", "b", "c" };

    const changes = [_]DetailedLineRangeMapping{
        DetailedLineRangeMapping.init(LineRange.init(1, 4), LineRange.init(1, 1), null),
        DetailedLineRangeMapping.init(LineRange.init(5, 5), LineRange.init(3, 6), null),
    };

    const hashes = [_]u64{};
    const timeout = InfiniteTimeout.getInstance();
    const moves = try computeMovedLines(allocator, @constCast(&changes), &original_lines, &modified_lines, &hashes, &hashes, timeout);
    defer allocator.free(moves);

    try std.testing.expectEqual(@as(usize, 0), moves.len);
}

test "computeMovedLines: detects unchanged 3-line hash moves and extends similar boundary lines" {
    const allocator = std.testing.allocator;

    const original_lines = [_][]const u8{
        "fn handleRequest(ctx, payload_v1) {",
        "    const step1 = parseHeader(ctx);",
        "    const step2 = validateBody(step1);",
        "    const step3 = dispatch(step2);",
        "    return finish(step3);",
        "}",
        "const unrelatedA = 1;",
        "const unrelatedB = 2;",
    };
    const modified_lines = [_][]const u8{
        "const unrelatedA = 1;",
        "const unrelatedB = 2;",
        "// moved below",
        "fn handleRequest(ctx, payload_v2) {",
        "    const step1 = parseHeader(ctx);",
        "    const step2 = validateBody(step1);",
        "    const step3 = dispatch(step2);",
        "    return finish(step3);",
        "}",
    };

    const orig_hashes = [_]u64{ 10, 1, 2, 3, 4, 5, 6, 7 };
    const mod_hashes = [_]u64{ 6, 7, 20, 11, 1, 2, 3, 4, 5 };

    // Non-simple deletion/insertion changes so computeUnchangedMoves runs.
    var changes = [_]DetailedLineRangeMapping{
        DetailedLineRangeMapping.init(LineRange.init(1, 7), LineRange.init(1, 1), null),
        DetailedLineRangeMapping.init(LineRange.init(9, 9), LineRange.init(3, 10), null),
    };
    // Mark first change as non-empty modified (or make similarity <= 0.90) by
    // testing computeUnchangedMoves via a modified block containing the move.
    changes[0] = DetailedLineRangeMapping.init(LineRange.init(1, 7), LineRange.init(1, 1), null);
    changes[1] = DetailedLineRangeMapping.init(LineRange.init(8, 9), LineRange.init(2, 10), null);

    const moves = try computeMovedLines(
        allocator,
        &changes,
        &original_lines,
        &modified_lines,
        &orig_hashes,
        &mod_hashes,
        InfiniteTimeout.getInstance(),
    );
    defer allocator.free(moves);

    try std.testing.expectEqual(@as(usize, 1), moves.len);
    // Extended upward to include the similar `fn handleRequest(...)` header line!
    try std.testing.expectEqual(LineRange.init(1, 7), moves[0].original);
    try std.testing.expectEqual(LineRange.init(4, 10), moves[0].modified);
}
