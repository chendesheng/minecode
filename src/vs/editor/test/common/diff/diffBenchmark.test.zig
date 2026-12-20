// Benchmark suite for `src/vs/editor/common/diff/*`.
//
// Measures wall time (ns/op) and heap allocation activity (allocs/op, bytes/op,
// live_delta) across the diff algorithms, character/line sequences, heuristic
// sequence optimizations, moved-line detection, DefaultLinesDiffComputer,
// LegacyLinesDiffComputer, RangeMapping, verifyLinesDiff, and LineDiffProvider.
//
// Run with:
//   zig build bench-diff -Doptimize=ReleaseFast
//   zig build bench-diff -Doptimize=ReleaseFast -Ddiff-bench-filter="MovedLines"
const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const OffsetRange = @import("../../../common/core/ranges/offsetRange.zig").OffsetRange;
const LineRange = @import("../../../common/core/ranges/lineRange.zig").LineRange;
const Range = @import("../../../common/core/range.zig").Range;
const AbstractText = @import("../../../common/core/text/abstractText.zig").AbstractText;
const TextEdit = @import("../../../common/core/edits/textEdit.zig").TextEdit;
const TextReplacement = @import("../../../common/core/edits/textEdit.zig").TextReplacement;

const diff_algo = @import("../../../common/diff/defaultLinesDiffComputer/algorithms/diffAlgorithm.zig");
const SequenceDiff = diff_algo.SequenceDiff;
const ISequence = diff_algo.ISequence;
const InfiniteTimeout = diff_algo.InfiniteTimeout;
const MyersDiffAlgorithm = @import("../../../common/diff/defaultLinesDiffComputer/algorithms/myersDiffAlgorithm.zig").MyersDiffAlgorithm;
const dp_diff = @import("../../../common/diff/defaultLinesDiffComputer/algorithms/dynamicProgrammingDiffing.zig");
const DynamicProgrammingDiffing = dp_diff.DynamicProgrammingDiffing;
const EqualityScore = dp_diff.EqualityScore;
const LineSequence = @import("../../../common/diff/defaultLinesDiffComputer/lineSequence.zig").LineSequence;
const LinesSliceCharSequence = @import("../../../common/diff/defaultLinesDiffComputer/linesSliceCharSequence.zig").LinesSliceCharSequence;
const heuristics = @import("../../../common/diff/defaultLinesDiffComputer/heuristicSequenceOptimizations.zig");
const computeMovedLines = @import("../../../common/diff/defaultLinesDiffComputer/computeMovedLines.zig").computeMovedLines;
const DefaultLinesDiffComputer = @import("../../../common/diff/defaultLinesDiffComputer/defaultLinesDiffComputer.zig").DefaultLinesDiffComputer;
const legacy = @import("../../../common/diff/legacyLinesDiffComputer.zig");
const LegacyLinesDiffComputer = legacy.LegacyLinesDiffComputer;
const LegacyDiffComputer = legacy.DiffComputer;
const lines_diff = @import("../../../common/diff/linesDiffComputer.zig");
const ILinesDiffComputerOptions = lines_diff.ILinesDiffComputerOptions;
const range_mapping = @import("../../../common/diff/rangeMapping.zig");
const RangeMapping = range_mapping.RangeMapping;
const LineRangeMapping = range_mapping.LineRangeMapping;
const DetailedLineRangeMapping = range_mapping.DetailedLineRangeMapping;
const verifyLinesDiff = @import("../../../common/diff/verifyLinesDiff.zig").verifyLinesDiff;
const doc_diff = @import("../../../common/diff/documentDiffProvider.zig");
const LineDiffProvider = doc_diff.LineDiffProvider;
const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;

const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const UndoRedoService = @import("../../../../platform/undoRedo/common/undoRedoService.zig").UndoRedoService;
const LanguageService = @import("../../../common/services/languageService.zig").LanguageService;
const LanguageIdCodec = @import("../../../common/languages.zig").LanguageIdCodec;
const LanguageConfigurationService = @import("../../../common/languages/languageConfigurationRegistry.zig").LanguageConfigurationService;

fn enabled() bool {
    return build_options.bench;
}

fn nowNs(io: Io) i64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

const CountingAllocator = struct {
    child: Allocator,
    allocs: usize = 0,
    resizes: usize = 0,
    remaps: usize = 0,
    frees: usize = 0,
    requested_bytes: usize = 0,
    live_bytes: usize = 0,

    const Snapshot = struct {
        allocs: usize,
        resizes: usize,
        remaps: usize,
        frees: usize,
        requested_bytes: usize,
        live_bytes: usize,
    };

    fn snapshot(self: *const CountingAllocator) Snapshot {
        return .{
            .allocs = self.allocs,
            .resizes = self.resizes,
            .remaps = self.remaps,
            .frees = self.frees,
            .requested_bytes = self.requested_bytes,
            .live_bytes = self.live_bytes,
        };
    }

    fn allocator(self: *CountingAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr);
        if (ptr != null) {
            self.allocs += 1;
            self.requested_bytes += len;
            self.live_bytes += len;
        }
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.child.rawResize(memory, alignment, new_len, ret_addr);
        if (ok) {
            self.resizes += 1;
            if (new_len > memory.len) {
                const delta = new_len - memory.len;
                self.requested_bytes += delta;
                self.live_bytes += delta;
            } else {
                self.live_bytes -|= (memory.len - new_len);
            }
        }
        return ok;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr);
        if (ptr != null) {
            self.remaps += 1;
            if (new_len > memory.len) {
                const delta = new_len - memory.len;
                self.requested_bytes += delta;
                self.live_bytes += delta;
            } else {
                self.live_bytes -|= (memory.len - new_len);
            }
        }
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.frees += 1;
        self.live_bytes -|= memory.len;
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn reportMetric(
    name: []const u8,
    ops: usize,
    elapsed_ns: i64,
    before: CountingAllocator.Snapshot,
    after: CountingAllocator.Snapshot,
    sink: usize,
) void {
    const ops_f: f64 = @floatFromInt(@max(ops, 1));
    const ns_per_op = @as(f64, @floatFromInt(elapsed_ns)) / ops_f;
    const allocs_delta = after.allocs - before.allocs;
    const allocs_per_op = @as(f64, @floatFromInt(allocs_delta)) / ops_f;
    const bytes_delta = after.requested_bytes - before.requested_bytes;
    const bytes_per_op = @as(f64, @floatFromInt(bytes_delta)) / ops_f;
    const live_delta: i64 = @as(i64, @intCast(after.live_bytes)) - @as(i64, @intCast(before.live_bytes));
    std.debug.print(
        "[diff-bench] {s:<50} ops={d:<5} {d:>10.1} ns/op  allocs/op={d:>8.2}  bytes/op={d:>11.1}  live_delta={d}  (sink={d})\n",
        .{ name, ops, ns_per_op, allocs_per_op, bytes_per_op, live_delta, sink },
    );
}

const BenchEnv = struct {
    backing: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }),
    counter: CountingAllocator,
    fixture_arena: std.heap.ArenaAllocator,

    fn initInPlace(self: *BenchEnv) void {
        self.backing = .{};
        self.counter = .{ .child = self.backing.allocator() };
        self.fixture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    }

    fn deinit(self: *BenchEnv) void {
        self.fixture_arena.deinit();
        const check = self.backing.deinit();
        std.debug.assert(check == .ok);
    }

    fn allocator(self: *BenchEnv) Allocator {
        return self.counter.allocator();
    }

    fn fixtureAllocator(self: *BenchEnv) Allocator {
        return self.fixture_arena.allocator();
    }
};

const U64Sequence = struct {
    items: []const u64,

    fn getElement(context: *anyopaque, offset: usize) u64 {
        const self: *const U64Sequence = @ptrCast(@alignCast(context));
        return self.items[offset];
    }

    fn getLength(context: *anyopaque) usize {
        const self: *const U64Sequence = @ptrCast(@alignCast(context));
        return self.items.len;
    }

    fn isStronglyEqual(context: *anyopaque, offset1: usize, offset2: usize) bool {
        const self: *const U64Sequence = @ptrCast(@alignCast(context));
        return self.items[offset1] == self.items[offset2];
    }

    fn sequence(self: *U64Sequence) ISequence {
        return ISequence.init(self, &getElement, &getLength, null, &isStronglyEqual);
    }
};

const ConstantScore = struct {
    fn score(_: *anyopaque, offset1: usize, offset2: usize) isize {
        return 1000 + @as(isize, @intCast((offset1 + offset2) % 16));
    }
};

const LinePair = struct {
    original: [][]const u8,
    modified: [][]const u8,
};

/// Generates a realistic code-like file with `line_count` lines and applies
/// scattered edits (modifications, insertions, deletions, and optional
/// whitespace-only edits) every `edit_stride` lines.
fn buildCodeDiffFixture(
    allocator: Allocator,
    line_count: usize,
    edit_stride: usize,
    include_ws_edits: bool,
) !LinePair {
    var orig: std.ArrayList([]const u8) = .empty;
    var mod: std.ArrayList([]const u8) = .empty;

    for (0..line_count) |i| {
        const indent = switch (i % 4) {
            0 => "",
            1 => "    ",
            2 => "        ",
            else => "            ",
        };
        const base = try std.fmt.allocPrint(
            allocator,
            "{s}const value_{d} = computeDelta(alpha_{d}, beta_{d}, gamma_{d}); // line {d}",
            .{ indent, i, i % 31, i % 53, i % 17, i },
        );
        try orig.append(allocator, base);

        if (edit_stride > 0 and i % edit_stride == edit_stride / 2) {
            const kind = (i / edit_stride) % 4;
            switch (kind) {
                0 => {
                    // In-line word & subword edit
                    const edited = try std.fmt.allocPrint(
                        allocator,
                        "{s}const updatedValue_{d} = computeFastDelta(alpha_{d}, betaUpdated_{d}, gamma_{d}); // line {d}",
                        .{ indent, i, i % 31, i % 53, i % 17, i },
                    );
                    try mod.append(allocator, edited);
                },
                1 => {
                    // Insertion of 2 lines
                    try mod.append(allocator, base);
                    try mod.append(allocator, try std.fmt.allocPrint(
                        allocator,
                        "{s}const extraA_{d} = validateRange(value_{d});",
                        .{ indent, i, i },
                    ));
                    try mod.append(allocator, try std.fmt.allocPrint(
                        allocator,
                        "{s}const extraB_{d} = finalizeEntry(extraA_{d});",
                        .{ indent, i, i },
                    ));
                },
                2 => {
                    // Deletion of this line (skip appending)
                },
                else => {
                    // Multi-part edit with small unchanged tokens between diffs
                    const edited = try std.fmt.allocPrint(
                        allocator,
                        "{s}var result_{d} = transform(alpha_{d}, delta_{d}, omega_{d}); // updated {d}",
                        .{ indent, i, i % 31, i % 53, i % 17, i },
                    );
                    try mod.append(allocator, edited);
                },
            }
        } else if (include_ws_edits and i % 11 == 3) {
            // Leading + trailing whitespace change only
            const ws_line = try std.fmt.allocPrint(allocator, "  {s}  ", .{base});
            try mod.append(allocator, ws_line);
        } else {
            try mod.append(allocator, base);
        }
    }

    return .{
        .original = try orig.toOwnedSlice(allocator),
        .modified = try mod.toOwnedSlice(allocator),
    };
}

/// Generates a file with several moved multi-line blocks (some exact, some
/// slightly edited at boundaries so both simple-move and unchanged-move +
/// `areLinesSimilar` extension paths are exercised).
fn buildMovedBlocksFixture(
    allocator: Allocator,
    block_count: usize,
    lines_per_block: usize,
) !LinePair {
    var orig: std.ArrayList([]const u8) = .empty;
    var mod: std.ArrayList([]const u8) = .empty;

    // Build blocks first.
    const blocks = try allocator.alloc([][]const u8, block_count);
    for (0..block_count) |b| {
        const blk_lines = try allocator.alloc([]const u8, lines_per_block);
        blk_lines[0] = try std.fmt.allocPrint(allocator, "pub fn processBlock_{d}(ctx: *Context, input: []const u8) !usize {{", .{b});
        for (1..lines_per_block - 1) |j| {
            blk_lines[j] = try std.fmt.allocPrint(
                allocator,
                "    const step_{d}_{d} = accumulateHash(ctx, input, {d}, {d});",
                .{ b, j, b * 17 + j, j * 31 },
            );
        }
        blk_lines[lines_per_block - 1] = try std.fmt.allocPrint(allocator, "    return finishBlock_{d}(ctx); }}", .{b});
        blocks[b] = blk_lines;
    }

    for (blocks) |blk_lines| {
        for (blk_lines) |line| try orig.append(allocator, line);
        try orig.append(allocator, "");
    }

    // Reorder: move several blocks across the file and tweak some lines inside
    // moved blocks so computeUnchangedMoves + areLinesSimilar + LineRangeSet run.
    const order = try allocator.alloc(usize, block_count);
    for (0..block_count) |i| {
        order[i] = i;
    }
    // Rotate first third to the end and swap pairs in the middle.
    const shift = block_count / 3;
    for (0..block_count) |i| {
        order[i] = (i + shift) % block_count;
    }
    if (block_count >= 6) {
        std.mem.swap(usize, &order[1], &order[block_count - 2]);
        std.mem.swap(usize, &order[2], &order[block_count / 2]);
    }

    for (order, 0..) |b, pos| {
        const blk_lines = blocks[b];
        for (blk_lines, 0..) |line, j| {
            if (pos % 3 == 0 and j == 0) {
                // Slightly modify header line of moved block -> exercises areLinesSimilar
                try mod.append(allocator, try std.fmt.allocPrint(
                    allocator,
                    "pub fn processBlock_{d}(ctx: *Context, payload: []const u8) !usize {{",
                    .{b},
                ));
            } else if (pos % 4 == 1 and j == lines_per_block - 1) {
                try mod.append(allocator, try std.fmt.allocPrint(allocator, "    return finishMovedBlock_{d}(ctx); }}", .{b}));
            } else {
                try mod.append(allocator, line);
            }
        }
        // Insert an extra separator change around moved blocks so some are non-simple changes
        if (pos % 2 == 0) {
            try mod.append(allocator, try std.fmt.allocPrint(allocator, "// relocated block marker {d}", .{pos}));
        } else {
            try mod.append(allocator, "");
        }
    }

    return .{
        .original = try orig.toOwnedSlice(allocator),
        .modified = try mod.toOwnedSlice(allocator),
    };
}

/// Generates a fixture with long runs of consecutive whitespace-only edits
/// to stress legacy `mergeTrimWhitespaceCharChange` and `scanForWhitespaceChanges`.
fn buildWhitespaceRunFixture(allocator: Allocator, line_count: usize) !LinePair {
    var orig = try allocator.alloc([]const u8, line_count);
    var mod = try allocator.alloc([]const u8, line_count);
    for (0..line_count) |i| {
        orig[i] = try std.fmt.allocPrint(allocator, "    const entry_{d} = computeItem({d});", .{ i, i });
        if (i % 50 == 25) {
            mod[i] = try std.fmt.allocPrint(allocator, "    const changed_{d} = computeOther({d});", .{ i, i });
        } else {
            mod[i] = try std.fmt.allocPrint(allocator, "        const entry_{d} = computeItem({d});  ", .{ i, i });
        }
    }
    return .{ .original = orig, .modified = mod };
}

fn joinLines(allocator: Allocator, lines: []const []const u8) ![]u8 {
    var total: usize = 0;
    for (lines, 0..) |line, i| {
        if (i > 0) total += 1;
        total += line.len;
    }
    const out = try allocator.alloc(u8, total);
    var pos: usize = 0;
    for (lines, 0..) |line, i| {
        if (i > 0) {
            out[pos] = '\n';
            pos += 1;
        }
        @memcpy(out[pos .. pos + line.len], line);
        pos += line.len;
    }
    return out;
}

fn findWordContainingAny(sequence: *const LinesSliceCharSequence, index: usize) ?OffsetRange {
    return sequence.findWordContaining(index);
}

fn findSubWordContainingAny(sequence: *const LinesSliceCharSequence, index: usize) ?OffsetRange {
    return sequence.findSubWordContaining(index);
}

test "benchmark: Diff Algorithms (Myers, DynamicProgramming, SequenceDiff)" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const fa = env.fixtureAllocator();

    // 1. Myers: identical 2000 elements
    {
        const seq_data = try fa.alloc(u64, 2000);
        for (0..seq_data.len) |i| seq_data[i] = i;
        var s1 = U64Sequence{ .items = seq_data };
        var s2 = U64Sequence{ .items = seq_data };

        const ops: usize = 200;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try MyersDiffAlgorithm.compute(.{}, env.allocator(), s1.sequence(), s2.sequence(), null);
            sink +%= res.diffs.len;
            res.deinit(env.allocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("Myers.compute(identical 2000)", ops, elapsed, before, after, sink);
    }

    // 2. Myers: 2000 elements with 5% scattered changes (D ~ 200)
    {
        const orig = try fa.alloc(u64, 2000);
        const mod = try fa.alloc(u64, 2000);
        for (0..2000) |i| {
            orig[i] = i;
            mod[i] = if (i % 20 == 10) i + 100_000 else i;
        }
        var s1 = U64Sequence{ .items = orig };
        var s2 = U64Sequence{ .items = mod };

        const ops: usize = 30;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try MyersDiffAlgorithm.compute(.{}, env.allocator(), s1.sequence(), s2.sequence(), null);
            sink +%= res.diffs.len;
            res.deinit(env.allocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("Myers.compute(2000 elems, 5% diff)", ops, elapsed, before, after, sink);
    }

    // 3. Myers: 1000 elements with 20% changes (D ~ 400)
    {
        const orig = try fa.alloc(u64, 1000);
        const mod = try fa.alloc(u64, 1000);
        for (0..1000) |i| {
            orig[i] = i;
            mod[i] = if (i % 5 == 2) i + 100_000 else i;
        }
        var s1 = U64Sequence{ .items = orig };
        var s2 = U64Sequence{ .items = mod };

        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try MyersDiffAlgorithm.compute(.{}, env.allocator(), s1.sequence(), s2.sequence(), null);
            sink +%= res.diffs.len;
            res.deinit(env.allocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("Myers.compute(1000 elems, 20% diff)", ops, elapsed, before, after, sink);
    }

    // 3b. Myers: asymmetric 10000 vs 50 (e.g., large deleted/inserted block next to edited line)
    {
        const orig = try fa.alloc(u64, 10000);
        const mod = try fa.alloc(u64, 50);
        for (0..10000) |i| orig[i] = i % 97;
        for (0..50) |i| mod[i] = (i + 7) % 97;
        var s1 = U64Sequence{ .items = orig };
        var s2 = U64Sequence{ .items = mod };

        const ops: usize = 5;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try MyersDiffAlgorithm.compute(.{}, env.allocator(), s1.sequence(), s2.sequence(), null);
            sink +%= res.diffs.len;
            res.deinit(env.allocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("Myers.compute(asymmetric 10000x50)", ops, elapsed, before, after, sink);
    }

    // 4. DynamicProgrammingDiffing: 120x120 char-sized (typical refineDiff)
    {
        const orig = try fa.alloc(u64, 120);
        const mod = try fa.alloc(u64, 120);
        for (0..120) |i| {
            orig[i] = i % 32;
            mod[i] = if (i % 15 == 7) 999 else i % 32;
        }
        var s1 = U64Sequence{ .items = orig };
        var s2 = U64Sequence{ .items = mod };

        const ops: usize = 50;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try DynamicProgrammingDiffing.compute(.{}, env.allocator(), s1.sequence(), s2.sequence(), null, null);
            sink +%= res.diffs.len;
            res.deinit(env.allocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("DynamicProgramming.compute(120x120)", ops, elapsed, before, after, sink);
    }

    // 5. DynamicProgrammingDiffing: 500x500 line-sized with EqualityScore
    {
        const orig = try fa.alloc(u64, 500);
        const mod = try fa.alloc(u64, 500);
        for (0..500) |i| {
            orig[i] = i;
            mod[i] = if (i % 25 == 12) i + 50_000 else i;
        }
        var s1 = U64Sequence{ .items = orig };
        var s2 = U64Sequence{ .items = mod };
        var score_ctx: u8 = 0;
        const eq_score = EqualityScore{ .context = &score_ctx, .score = ConstantScore.score };

        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try DynamicProgrammingDiffing.compute(.{}, env.allocator(), s1.sequence(), s2.sequence(), null, eq_score);
            sink +%= res.diffs.len;
            res.deinit(env.allocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("DynamicProgramming.compute(500x500, scored)", ops, elapsed, before, after, sink);
    }

    // 6. SequenceDiff.invert
    {
        const diffs = try fa.alloc(SequenceDiff, 100);
        for (0..100) |i| {
            diffs[i] = SequenceDiff.init(OffsetRange.init(i * 10 + 2, i * 10 + 5), OffsetRange.init(i * 10 + 2, i * 10 + 6));
        }

        const ops: usize = 500;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            const inv = try SequenceDiff.invert(env.allocator(), diffs, 1000);
            sink +%= inv.len;
            env.allocator().free(inv);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("SequenceDiff.invert(100 diffs)", ops, elapsed, before, after, sink);
    }
}

test "benchmark: Diff Sequences and Heuristics" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const fa = env.fixtureAllocator();

    const fixture = try buildCodeDiffFixture(fa, 600, 12, false);

    // 1. LinesSliceCharSequence.init (20 lines)
    {
        const ops: usize = 400;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var seq = try LinesSliceCharSequence.init(env.allocator(), fixture.original, Range.init(1, 1, 20, 40), true);
            sink +%= seq.length();
            seq.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("LinesSliceCharSequence.init(20 lines)", ops, elapsed, before, after, sink);
    }

    // Prepare char sequences + initial diffs for heuristic benchmarks
    var char_seq1 = try LinesSliceCharSequence.init(fa, fixture.original, Range.init(1, 1, 30, 50), true);
    var char_seq2 = try LinesSliceCharSequence.init(fa, fixture.modified, Range.init(1, 1, 30, 50), true);
    const char_diff_res = try MyersDiffAlgorithm.compute(.{}, fa, char_seq1.sequence(), char_seq2.sequence(), null);

    // 2. optimizeSequenceDiffs (char-level)
    {
        const ops: usize = 300;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            const opt = try heuristics.optimizeSequenceDiffs(env.allocator(), char_seq1.sequence(), char_seq2.sequence(), char_diff_res.diffs);
            sink +%= opt.len;
            env.allocator().free(opt);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("heuristics.optimizeSequenceDiffs(char)", ops, elapsed, before, after, sink);
    }

    // 3. extendDiffsToEntireWordIfAppropriate (word + subword)
    {
        const ops: usize = 200;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            const w = try heuristics.extendDiffsToEntireWordIfAppropriate(env.allocator(), &char_seq1, &char_seq2, char_diff_res.diffs, findWordContainingAny, false);
            defer env.allocator().free(w);
            const sw = try heuristics.extendDiffsToEntireWordIfAppropriate(env.allocator(), &char_seq1, &char_seq2, w, findSubWordContainingAny, true);
            defer env.allocator().free(sw);
            sink +%= sw.len;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("heuristics.extendDiffsToWord+Subword", ops, elapsed, before, after, sink);
    }

    // 4. removeVeryShortMatchingTextBetweenLongDiffs
    {
        const ops: usize = 300;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            const cleaned = try heuristics.removeVeryShortMatchingTextBetweenLongDiffs(env.allocator(), &char_seq1, &char_seq2, char_diff_res.diffs);
            sink +%= cleaned.len;
            env.allocator().free(cleaned);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("heuristics.removeVeryShortMatchingText", ops, elapsed, before, after, sink);
    }

    // 5. removeVeryShortMatchingLinesBetweenDiffs (line-level on 600 lines)
    {
        const orig_hashes = try fa.alloc(u64, fixture.original.len);
        const mod_hashes = try fa.alloc(u64, fixture.modified.len);
        var map = std.StringHashMap(usize).init(fa);
        for (fixture.original, 0..) |line, i| {
            const gop = try map.getOrPut(std.mem.trim(u8, line, " \t\r\n"));
            if (!gop.found_existing) gop.value_ptr.* = map.count() - 1;
            orig_hashes[i] = gop.value_ptr.*;
        }
        for (fixture.modified, 0..) |line, i| {
            const gop = try map.getOrPut(std.mem.trim(u8, line, " \t\r\n"));
            if (!gop.found_existing) gop.value_ptr.* = map.count() - 1;
            mod_hashes[i] = gop.value_ptr.*;
        }
        var lseq1 = LineSequence.init(orig_hashes, fixture.original);
        var lseq2 = LineSequence.init(mod_hashes, fixture.modified);
        const line_res = try MyersDiffAlgorithm.compute(.{}, fa, lseq1.sequence(), lseq2.sequence(), null);

        const ops: usize = 300;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            const cleaned = try heuristics.removeVeryShortMatchingLinesBetweenDiffs(env.allocator(), lseq1, lseq2, line_res.diffs);
            sink +%= cleaned.len;
            env.allocator().free(cleaned);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("heuristics.removeVeryShortMatchingLines(600)", ops, elapsed, before, after, sink);
    }
}

test "benchmark: Diff DefaultLinesDiffComputer" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const fa = env.fixtureAllocator();

    const small_fix = try buildCodeDiffFixture(fa, 250, 15, true);
    const medium_fix = try buildCodeDiffFixture(fa, 600, 20, true);
    const large_fix = try buildCodeDiffFixture(fa, 2000, 40, false);
    const large_ws_fix = try buildCodeDiffFixture(fa, 2000, 40, true);
    const identical_fix = try buildCodeDiffFixture(fa, 2000, 0, false);

    const computer = DefaultLinesDiffComputer.init();
    const base_opts = ILinesDiffComputerOptions{
        .io = std.testing.io,
        .ignoreTrimWhitespace = false,
        .maxComputationTimeMs = 0,
        .computeMoves = false,
        .extendToSubwords = false,
    };

    // 1. Small file (250 lines -> DP line diff + DP char refinement)
    {
        const ops: usize = 30;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try computer.computeDiff(env.allocator(), small_fix.original, small_fix.modified, base_opts);
            sink +%= res.changes.len;
            res.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("DefaultDiff(250 lines, DP, ws=on)", ops, elapsed, before, after, sink);
    }

    // 2. Medium file (600 lines -> DP line diff near 1700 threshold)
    {
        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try computer.computeDiff(env.allocator(), medium_fix.original, medium_fix.modified, base_opts);
            sink +%= res.changes.len;
            res.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("DefaultDiff(600 lines, DP, ws=on)", ops, elapsed, before, after, sink);
    }

    // 2b. Medium file with realistic production timeout (5000ms)
    {
        var opts = base_opts;
        opts.maxComputationTimeMs = 5000;
        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try computer.computeDiff(env.allocator(), medium_fix.original, medium_fix.modified, opts);
            sink +%= res.changes.len;
            res.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("DefaultDiff(600 lines, DP, timeout=5000ms)", ops, elapsed, before, after, sink);
    }

    // 3. Large file (2000 lines -> Myers line diff, ignoreTrimWhitespace=true)
    {
        var opts = base_opts;
        opts.ignoreTrimWhitespace = true;
        const ops: usize = 25;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try computer.computeDiff(env.allocator(), large_fix.original, large_fix.modified, opts);
            sink +%= res.changes.len;
            res.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("DefaultDiff(2000 lines, Myers, ws=ignore)", ops, elapsed, before, after, sink);
    }

    // 4. Large file (2000 lines -> Myers line diff, ws=on + subwords)
    {
        var opts = base_opts;
        opts.extendToSubwords = true;
        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try computer.computeDiff(env.allocator(), large_ws_fix.original, large_ws_fix.modified, opts);
            sink +%= res.changes.len;
            res.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("DefaultDiff(2000 lines, Myers, ws+subwords)", ops, elapsed, before, after, sink);
    }

    // 5. Large file computeDiffWithRawChanges
    {
        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try computer.computeDiffWithRawChanges(env.allocator(), large_fix.original, large_fix.modified, base_opts);
            sink +%= res.diff.changes.len +% res.raw_changes.len;
            res.diff.deinit();
            env.allocator().free(res.raw_changes);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("DefaultDiff.computeDiffWithRawChanges(2000)", ops, elapsed, before, after, sink);
    }

    // 6. Identical large file (2000 lines)
    {
        const ops: usize = 40;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try computer.computeDiff(env.allocator(), identical_fix.original, identical_fix.modified, base_opts);
            sink +%= res.changes.len;
            res.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("DefaultDiff(2000 lines, identical)", ops, elapsed, before, after, sink);
    }
}

test "benchmark: Diff MovedLines" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const fa = env.fixtureAllocator();

    // 30 blocks x 12 lines = ~390 lines with moved blocks (exact + edited headers)
    const moved_small = try buildMovedBlocksFixture(fa, 30, 12);
    // 100 blocks x 12 lines = ~1300 lines with moved blocks (Myers line diff + heavy computeMovedLines)
    const moved_large = try buildMovedBlocksFixture(fa, 100, 12);

    const computer = DefaultLinesDiffComputer.init();
    const opts = ILinesDiffComputerOptions{
        .io = std.testing.io,
        .ignoreTrimWhitespace = false,
        .maxComputationTimeMs = 0,
        .computeMoves = true,
        .extendToSubwords = false,
    };

    // 1. Full DefaultLinesDiffComputer with computeMoves=true (390 lines)
    {
        const ops: usize = 15;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try computer.computeDiff(env.allocator(), moved_small.original, moved_small.modified, opts);
            sink +%= res.changes.len +% res.moves.len;
            res.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("DefaultDiff+computeMoves(390 lines, 30 blks)", ops, elapsed, before, after, sink);
    }

    // 2. Full DefaultLinesDiffComputer with computeMoves=true (1300 lines)
    {
        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try computer.computeDiff(env.allocator(), moved_large.original, moved_large.modified, opts);
            sink +%= res.changes.len +% res.moves.len;
            res.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("DefaultDiff+computeMoves(1300 lines, 100 blks)", ops, elapsed, before, after, sink);
    }

    // 3. Isolated computeMovedLines on precomputed large diff changes
    {
        var pre_opts = opts;
        pre_opts.computeMoves = false;
        const pre_diff = try computer.computeDiff(fa, moved_large.original, moved_large.modified, pre_opts);

        var hash_map = std.StringHashMap(usize).init(fa);
        const orig_hashes = try fa.alloc(u64, moved_large.original.len);
        const mod_hashes = try fa.alloc(u64, moved_large.modified.len);
        for (moved_large.original, 0..) |line, i| {
            const gop = try hash_map.getOrPut(std.mem.trim(u8, line, " \t\r\n"));
            if (!gop.found_existing) gop.value_ptr.* = hash_map.count() - 1;
            orig_hashes[i] = gop.value_ptr.*;
        }
        for (moved_large.modified, 0..) |line, i| {
            const gop = try hash_map.getOrPut(std.mem.trim(u8, line, " \t\r\n"));
            if (!gop.found_existing) gop.value_ptr.* = hash_map.count() - 1;
            mod_hashes[i] = gop.value_ptr.*;
        }

        // computeMovedLines sorts changes in place, so copy from template each iter (using fa)
        const work_changes = try fa.alloc(DetailedLineRangeMapping, pre_diff.changes.len);

        const ops: usize = 40;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            @memcpy(work_changes, pre_diff.changes);
            const moves = try computeMovedLines(
                env.allocator(),
                work_changes,
                moved_large.original,
                moved_large.modified,
                orig_hashes,
                mod_hashes,
                InfiniteTimeout.getInstance(),
            );
            sink +%= moves.len;
            env.allocator().free(moves);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("computeMovedLines(1300 lines, 100 blks)", ops, elapsed, before, after, sink);
    }
}

test "benchmark: Diff LegacyLinesDiffComputer" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const fa = env.fixtureAllocator();

    const small_fix = try buildCodeDiffFixture(fa, 300, 15, true);
    const large_fix = try buildCodeDiffFixture(fa, 2000, 40, false);
    const ws_run_fix = try buildWhitespaceRunFixture(fa, 500);

    var legacy_computer = LegacyLinesDiffComputer{};
    const base_opts = ILinesDiffComputerOptions{
        .io = std.testing.io,
        .ignoreTrimWhitespace = false,
        .maxComputationTimeMs = 0,
        .computeMoves = false,
    };

    // 1. LegacyLinesDiffComputer (300 lines, ws=on)
    {
        const ops: usize = 50;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try legacy_computer.computeDiff(env.allocator(), small_fix.original, small_fix.modified, base_opts);
            sink +%= res.changes.len;
            res.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("LegacyDiff(300 lines, ws=on)", ops, elapsed, before, after, sink);
    }

    // 2. LegacyLinesDiffComputer (2000 lines, ws=ignore)
    {
        var opts = base_opts;
        opts.ignoreTrimWhitespace = true;
        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var res = try legacy_computer.computeDiff(env.allocator(), large_fix.original, large_fix.modified, opts);
            sink +%= res.changes.len;
            res.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("LegacyDiff(2000 lines, ws=ignore)", ops, elapsed, before, after, sink);
    }

    // 3. LegacyDiffComputer on consecutive trim-whitespace runs (500 lines)
    {
        const ops: usize = 30;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var dc = try LegacyDiffComputer.init(env.allocator(), ws_run_fix.original, ws_run_fix.modified, .{
                .shouldComputeCharChanges = true,
                .shouldPostProcessCharChanges = true,
                .shouldIgnoreTrimWhitespace = false,
                .shouldMakePrettyDiff = true,
                .maxComputationTime = 0,
            }, std.testing.io);
            defer dc.deinit();
            var res = try dc.computeDiff();
            sink +%= res.changes.items.len;
            res.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("LegacyDiffComputer(500 lines, ws runs)", ops, elapsed, before, after, sink);
    }
}

test "benchmark: Diff RangeMapping, VerifyLinesDiff, and DocumentDiffProvider" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const fa = env.fixtureAllocator();

    const large_fix = try buildCodeDiffFixture(fa, 2000, 40, true);
    const computer = DefaultLinesDiffComputer.init();
    const opts = ILinesDiffComputerOptions{
        .io = std.testing.io,
        .ignoreTrimWhitespace = false,
        .maxComputationTimeMs = 0,
        .computeMoves = false,
    };
    const pre_diff = try computer.computeDiff(fa, large_fix.original, large_fix.modified, opts);

    // Collect flat alignments for lineRangeMappingFromRangeMappings
    var flat_alignments: std.ArrayList(RangeMapping) = .empty;
    defer flat_alignments.deinit(env.allocator());
    for (pre_diff.changes) |change| {
        if (change.inner_changes) |inner| {
            try flat_alignments.appendSlice(env.allocator(), inner);
        }
    }

    // 1. lineRangeMappingFromRangeMappings
    {
        const ops: usize = 300;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var orig_text = AbstractText.initArray(env.allocator(), large_fix.original);
            defer orig_text.deinit();
            var mod_text = AbstractText.initArray(env.allocator(), large_fix.modified);
            defer mod_text.deinit();
            const mapped = try range_mapping.lineRangeMappingFromRangeMappings(
                env.allocator(),
                flat_alignments.items,
                &orig_text,
                &mod_text,
                false,
            );
            sink +%= mapped.len;
            for (mapped) |*m| m.deinit(env.allocator());
            env.allocator().free(mapped);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("lineRangeMappingFromRangeMappings(2000)", ops, elapsed, before, after, sink);
    }

    // 2. DetailedLineRangeMapping.fromRangeMappings
    {
        const ops: usize = 500;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var m = try DetailedLineRangeMapping.fromRangeMappings(env.allocator(), flat_alignments.items);
            sink +%= m.original.length();
            m.deinit(env.allocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("DetailedLineRangeMapping.fromRangeMappings", ops, elapsed, before, after, sink);
    }

    // 3. LineRangeMapping.inverse + clip
    {
        const line_mappings = try fa.alloc(LineRangeMapping, pre_diff.changes.len);
        for (pre_diff.changes, 0..) |c, i| line_mappings[i] = c.toLineRangeMapping();

        const ops: usize = 1000;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            const inv = try LineRangeMapping.inverse(env.allocator(), line_mappings, large_fix.original.len, large_fix.modified.len);
            defer env.allocator().free(inv);
            const clipped = try LineRangeMapping.clip(env.allocator(), inv, LineRange.init(200, 1800), LineRange.init(200, 1800));
            defer env.allocator().free(clipped);
            sink +%= inv.len +% clipped.len;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("LineRangeMapping.inverse + clip", ops, elapsed, before, after, sink);
    }

    // 4. RangeMapping.fromEditJoin
    {
        var reps = try fa.alloc(TextReplacement, 50);
        for (0..50) |i| {
            reps[i] = TextReplacement.init(Range.init(i + 1, 2, i + 1, 5), "replacement");
        }
        var edit = try TextEdit.create(fa, reps);
        defer edit.deinit();

        const ops: usize = 1000;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            const joined = try RangeMapping.fromEditJoin(env.allocator(), &edit);
            sink +%= joined.modifiedRange.endLineNumber;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("RangeMapping.fromEditJoin(50 edits)", ops, elapsed, before, after, sink);
    }

    // 5. verifyLinesDiff (ignore_trim_whitespace=false and true)
    {
        const ops: usize = 30;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            const v = verifyLinesDiff(env.allocator(), pre_diff, large_fix.original, large_fix.modified, false);
            if (v == .valid) sink += 1;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("verifyLinesDiff(2000 lines, exact)", ops, elapsed, before, after, sink);

        sink = 0;
        const before_ws = env.counter.snapshot();
        const t_ws = nowNs(std.testing.io);
        for (0..ops) |_| {
            const v = verifyLinesDiff(env.allocator(), pre_diff, large_fix.original, large_fix.modified, true);
            if (v == .valid) sink += 1;
        }
        const elapsed_ws = nowNs(std.testing.io) - t_ws;
        const after_ws = env.counter.snapshot();
        reportMetric("verifyLinesDiff(2000 lines, ignoreTrimWs)", ops, elapsed_ws, before_ws, after_ws, sink);
    }

    // 6. LineDiffProvider.computeDiff over TextModels (2000 lines)
    {
        const orig_text = try joinLines(fa, large_fix.original);
        const mod_text = try joinLines(fa, large_fix.modified);

        const codec = try fa.create(LanguageIdCodec);
        codec.* = try LanguageIdCodec.init(fa);
        var lang_svc = LanguageService.init(fa, codec);
        var lang_cfg_svc = try LanguageConfigurationService.init(fa, &lang_svc);
        var undo_redo = UndoRedoService.init(fa);

        var orig_reader = Io.Reader.fixed(orig_text);
        const orig_model = try TextModel.init(fa, std.testing.io, &orig_reader, "", .{
            .tabSize = 4,
            .indentSize = .{ .number = 4 },
            .insertSpaces = true,
            .detectIndentation = false,
            .trimAutoWhitespace = true,
            .defaultEOL = .LF,
            .isForSimpleWidget = false,
            .largeFileOptimizations = false,
            .bracketPairColorizationOptions = .{
                .enabled = false,
                .independentColorPoolPerBracketType = false,
            },
        }, null, &undo_redo, &lang_svc, &lang_cfg_svc);
        defer orig_model.deinit();
        var mod_reader = Io.Reader.fixed(mod_text);
        const mod_model = try TextModel.init(fa, std.testing.io, &mod_reader, "", .{
            .tabSize = 4,
            .indentSize = .{ .number = 4 },
            .insertSpaces = true,
            .detectIndentation = false,
            .trimAutoWhitespace = true,
            .defaultEOL = .LF,
            .isForSimpleWidget = false,
            .largeFileOptimizations = false,
            .bracketPairColorizationOptions = .{
                .enabled = false,
                .independentColorPoolPerBracketType = false,
            },
        }, null, &undo_redo, &lang_svc, &lang_cfg_svc);
        defer mod_model.deinit();

        var provider = LineDiffProvider.init(.advanced);
        const iface = provider.interface();

        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var d = try iface.computeDiff(env.allocator(), orig_model, mod_model, opts, CancellationToken.None);
            sink +%= d.changes.len;
            doc_diff.deinitDiff(env.allocator(), &d);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("LineDiffProvider.computeDiff(TextModel 2000)", ops, elapsed, before, after, sink);
    }
}
