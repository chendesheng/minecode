// Benchmark suite for `src/vs/editor/common/model/textModel.zig` interface methods.
//
// Measures wall time (ns/op) and heap allocation activity (allocs/op, bytes/op,
// live_delta) across the public `TextModel` API on both clean (single-piece) and
// fragmented (multi-piece edited) documents.
//
// Run with:
//   zig build bench-model -Doptimize=ReleaseFast
//   zig build bench-model -Doptimize=ReleaseFast -Dmodel-bench-filter="getLineContent"
const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ArrayList = std.ArrayList;

const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const Model = @import("../../../common/model.zig");
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;
const IdentifiedSingleEditOperation = Model.IdentifiedSingleEditOperation;
const ModelDeltaDecoration = Model.ModelDeltaDecoration;
const ModelDecorationOptions = Model.ModelDecorationOptions;
const UndoRedoService = @import("../../../../platform/undoRedo/common/undoRedoService.zig").UndoRedoService;
const LanguageService = @import("../../../common/services/languageService.zig").LanguageService;
const LanguageIdCodec = @import("../../../common/languages.zig").LanguageIdCodec;
const LanguageConfigurationService = @import("../../../common/languages/languageConfigurationRegistry.zig").LanguageConfigurationService;
const language_config = @import("../../../common/languages/languageConfiguration.zig");
const PrefixSumComputer = @import("../../../common/model/prefixSumComputer.zig").PrefixSumComputer;
const ConstantTimePrefixSumComputer = @import("../../../common/model/prefixSumComputer.zig").ConstantTimePrefixSumComputer;
const BracketGuideOptions = @import("../../../common/textModelGuides.zig").BracketGuideOptions;
const String = @import("../../../../base/common/strings.zig").String;
const re = @import("regexp");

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
        "[textModel-bench] {s:<44} ops={d:<6} {d:>9.1} ns/op  allocs/op={d:>7.2}  bytes/op={d:>9.1}  live_delta={d}  (sink={d})\n",
        .{ name, ops, ns_per_op, allocs_per_op, bytes_per_op, live_delta, sink },
    );
}

const BenchEnv = struct {
    backing: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }),
    counter: CountingAllocator,
    service_arena: std.heap.ArenaAllocator,
    undo_redo: UndoRedoService,
    codec: *LanguageIdCodec,
    language_service: LanguageService,
    language_config_service: LanguageConfigurationService,

    fn initInPlace(self: *BenchEnv) !void {
        self.backing = .{};
        self.counter = .{ .child = self.backing.allocator() };
        self.service_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const sa = self.service_arena.allocator();
        self.codec = try sa.create(LanguageIdCodec);
        self.codec.* = try LanguageIdCodec.init(sa);
        self.language_service = LanguageService.init(sa, self.codec);
        self.language_config_service = try LanguageConfigurationService.init(sa, &self.language_service);
        self.undo_redo = UndoRedoService.init(sa);
    }

    fn deinit(self: *BenchEnv) void {
        self.undo_redo.deinit();
        self.service_arena.deinit();
        _ = self.backing.deinit();
    }

    fn allocator(self: *BenchEnv) Allocator {
        return self.counter.allocator();
    }

    fn createModelWithLanguage(self: *BenchEnv, text: []const u8, language_id: []const u8, detect_indentation: bool, bracket_colorization: bool) !*TextModel {
        var reader = Io.Reader.fixed(text);
        return try TextModel.init(
            self.allocator(),
            std.testing.io,
            &reader,
            language_id,
            .{
                .tabSize = 4,
                .indentSize = .{ .number = 4 },
                .insertSpaces = true,
                .detectIndentation = detect_indentation,
                .trimAutoWhitespace = true,
                .defaultEOL = .LF,
                .isForSimpleWidget = false,
                .largeFileOptimizations = false,
                .bracketPairColorizationOptions = .{
                    .enabled = bracket_colorization,
                    .independentColorPoolPerBracketType = false,
                },
            },
            null,
            &self.undo_redo,
            &self.language_service,
            &self.language_config_service,
        );
    }

    fn createModel(self: *BenchEnv, text: []const u8, detect_indentation: bool) !*TextModel {
        return self.createModelWithLanguage(text, "", detect_indentation, false);
    }

    fn registerBracketLanguage(self: *BenchEnv, language_id: []const u8) !void {
        const sa = self.service_arena.allocator();
        const pairs = try sa.dupe(language_config.CharacterPair, &[_]language_config.CharacterPair{
            .{ "{", "}" },
            .{ "[", "]" },
            .{ "(", ")" },
        });
        var cfg = language_config.empty();
        cfg.brackets = pairs;
        cfg.colorizedBracketPairs = pairs;
        try self.language_service.registerLanguageConfiguration(language_id, cfg);
    }
};

fn buildBracketDocument(allocator: Allocator, blocks: usize) ![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    for (0..blocks) |b| {
        try w.print("pub fn block_{d}(a: usize, b: []const u8) !void {{\n", .{b});
        try w.writeAll("    if (a > 0 and (b.len > 1)) {\n");
        try w.writeAll("        const items = [_]usize{ (a + 1), (a + 2), (a + 3) };\n");
        try w.writeAll("        for (items, 0..) |v, idx| {\n");
        try w.writeAll("            if (v > idx) {\n");
        try w.print("                process(items[idx], .{{ .x = v, .y = {d} }});\n", .{b});
        try w.writeAll("            }\n");
        try w.writeAll("        }\n");
        try w.writeAll("    }\n");
        try w.writeAll("}\n");
    }
    return out.toOwnedSlice();
}

fn buildDocument(allocator: Allocator, line_count: usize, include_unicode: bool) ![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    for (0..line_count) |i| {
        const indent_level = i % 4;
        for (0..indent_level) |_| try w.writeAll("    ");
        if (include_unicode and i % 10 == 0) {
            try w.print("const item_{d} = computeValue(alpha, beta_{d}); // 你好世界 café line {d}\n", .{ i, i % 97, i });
        } else {
            try w.print("const item_{d} = computeValue(alpha, beta_{d}); // sample line {d}\n", .{ i, i % 97, i });
        }
    }
    return out.toOwnedSlice();
}

/// Inserts small mid-line edits every `step` lines so the piece tree contains
/// many pieces and multi-piece lines.
fn fragmentModel(model: *TextModel, step: usize) !void {
    const line_count = model.getLineCount();
    var line: usize = 1;
    while (line < line_count) : (line += step) {
        const col = @min(@as(usize, 15), model.getLineMaxColumn(line));
        var ops = [_]IdentifiedSingleEditOperation{
            .init(Range.init(line, col, line, col), String.initBorrowed("_edited_")),
        };
        _ = try model.applyEdits(&ops, false);
    }
}

test "benchmark: TextModel init and construction" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    try env.initInPlace();
    defer env.deinit();

    const doc = try buildDocument(std.heap.page_allocator, 2000, false);
    defer std.heap.page_allocator.free(doc);

    for ([_]bool{ false, true }) |detect_indent| {
        const iters: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..iters) |_| {
            const model = try env.createModel(doc, detect_indent);
            sink +%= model.getLineCount() +% model.getOptions().tabSize;
            model.deinit();
            env.allocator().destroy(model);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric(
            if (detect_indent) "init(2000 lines, detectIndentation=true)" else "init(2000 lines, detectIndentation=false)",
            iters,
            elapsed,
            before,
            after,
            sink,
        );
    }
}

test "benchmark: TextModel line reading methods" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    try env.initInPlace();
    defer env.deinit();

    const doc = try buildDocument(std.heap.page_allocator, 2000, false);
    defer std.heap.page_allocator.free(doc);

    const model = try env.createModel(doc, false);
    defer {
        model.deinit();
        env.allocator().destroy(model);
    }
    const line_count = model.getLineCount();

    // 1. Sequential getLineContent (clean single-piece lines)
    {
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (1..line_count + 1) |line_no| {
            const line = try model.getLineContent(line_no);
            defer line.deinit();
            sink +%= line.items.len;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getLineContent(sequential, clean)", line_count, elapsed, before, after, sink);
    }

    // 2. Random getLineContent (clean single-piece lines)
    {
        const ops: usize = 2000;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const line_no = ((i * 7919) % line_count) + 1;
            const line = try model.getLineContent(line_no);
            defer line.deinit();
            sink +%= line.items.len;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getLineContent(random, clean)", ops, elapsed, before, after, sink);
    }

    // 3. Repeated same-line getLineContent (last-visited cache hit)
    {
        const ops: usize = 5000;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            const line = try model.getLineContent(1000);
            defer line.deinit();
            sink +%= line.items.len;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getLineContent(same-line cache hit)", ops, elapsed, before, after, sink);
    }

    // 4. getLinesContent (clean)
    {
        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var lines = try model.getLinesContent();
            for (lines.items) |line| {
                sink +%= line.items.len;
                line.deinit();
            }
            lines.deinit(model.getAllocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getLinesContent(2000 lines, clean)", ops, elapsed, before, after, sink);
    }

    // 5. getLineFirstNonWhitespaceColumn & getLineLastNonWhitespaceColumn
    {
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (1..line_count + 1) |line_no| {
            sink +%= try model.getLineFirstNonWhitespaceColumn(line_no);
            sink +%= try model.getLineLastNonWhitespaceColumn(line_no);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getLineFirst/LastNonWhitespaceCol", line_count * 2, elapsed, before, after, sink);
    }

    // 6. getLineLength & getLineMaxColumn
    {
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (1..line_count + 1) |line_no| {
            sink +%= model.getLineLength(line_no);
            sink +%= model.getLineMaxColumn(line_no);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getLineLength + getLineMaxColumn", line_count * 2, elapsed, before, after, sink);
    }

    // Fragment the model so lines span multiple pieces
    try fragmentModel(model, 5);

    // 7. Sequential getLineContent (fragmented: 20% multi-piece, 80% single-piece)
    {
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (1..line_count + 1) |line_no| {
            const line = try model.getLineContent(line_no);
            defer line.deinit();
            sink +%= line.items.len;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getLineContent(sequential, fragmented)", line_count, elapsed, before, after, sink);
    }

    // 8. getLinesContent (fragmented)
    {
        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var lines = try model.getLinesContent();
            for (lines.items) |line| {
                sink +%= line.items.len;
                line.deinit();
            }
            lines.deinit(model.getAllocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getLinesContent(2000 lines, fragmented)", ops, elapsed, before, after, sink);
    }

    // 9. getLineLength + getLineMaxColumn (fragmented)
    {
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (1..line_count + 1) |line_no| {
            sink +%= model.getLineLength(line_no);
            sink +%= model.getLineMaxColumn(line_no);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getLineLength + getLineMaxColumn (frag)", line_count * 2, elapsed, before, after, sink);
    }
}

test "benchmark: TextModel value, range, and coordinate methods" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    try env.initInPlace();
    defer env.deinit();

    const small_doc = try buildDocument(std.heap.page_allocator, 400, false); // ~26KB (single chunk)
    defer std.heap.page_allocator.free(small_doc);
    const large_doc = try buildDocument(std.heap.page_allocator, 2000, true); // ~140KB (multi-chunk, unicode)
    defer std.heap.page_allocator.free(large_doc);

    const small_model = try env.createModel(small_doc, false);
    defer {
        small_model.deinit();
        env.allocator().destroy(small_model);
    }
    const large_model = try env.createModel(large_doc, false);
    defer {
        large_model.deinit();
        env.allocator().destroy(large_model);
    }

    // 1. getValue (single-chunk, TextDefined)
    {
        const ops: usize = 100;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            const val = try small_model.getValue(.TextDefined, false);
            defer val.deinit();
            sink +%= val.items.len;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getValue(single-chunk 26KB, TextDefined)", ops, elapsed, before, after, sink);
    }

    // 2. getValue (multi-chunk 140KB, TextDefined)
    {
        const ops: usize = 50;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            const val = try large_model.getValue(.TextDefined, false);
            defer val.deinit();
            sink +%= val.items.len;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getValue(multi-chunk 140KB, TextDefined)", ops, elapsed, before, after, sink);
    }

    // 3. getValueInRange (single-line, single-piece)
    {
        const ops: usize = 2000;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (1..ops + 1) |line_no| {
            const val = try large_model.getValueInRange(Range.init(line_no, 1, line_no, 30), .TextDefined);
            defer val.deinit();
            sink +%= val.items.len;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getValueInRange(single-line)", ops, elapsed, before, after, sink);
    }

    // 4. getValueInRange (multi-line 10 lines, same piece)
    {
        const ops: usize = 500;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const start = (i % 400) + 1;
            const val = try large_model.getValueInRange(Range.init(start, 1, start + 10, 20), .TextDefined);
            defer val.deinit();
            sink +%= val.items.len;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getValueInRange(10-line, single-piece)", ops, elapsed, before, after, sink);
    }

    // 5. getValueLengthInRange & getCharacterCountInRange (unicode)
    {
        const ops: usize = 200;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const start = (i * 7 % 1900) + 1;
            const r = Range.init(start, 1, start + 20, 10);
            sink +%= large_model.getValueLengthInRange(r, .TextDefined);
            sink +%= large_model.getCharacterCountInRange(r, .TextDefined);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getValueLength+CharCountInRange(unicode)", ops, elapsed, before, after, sink);
    }

    // 6. getOffsetAt & getPositionAt & validatePosition & validateRange
    {
        const ops: usize = 2000;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const line_no = ((i * 7919) % 2000) + 1;
            const pos = Position.init(line_no, 10);
            const vp = large_model.validatePosition(pos);
            const off = large_model.getOffsetAt(vp);
            const p2 = large_model.getPositionAt(off);
            const vr = large_model.validateRange(Range.init(line_no, 1, line_no, 25));
            sink +%= off +% p2.lineNumber +% vr.endColumn;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("validatePos+OffsetAt+PosAt+validateRange", ops, elapsed, before, after, sink);
    }

    // 7. equalsTextBuffer
    {
        const other_model = try env.createModel(small_doc, false);
        defer {
            other_model.deinit();
            env.allocator().destroy(other_model);
        }
        const ops: usize = 200;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            if (try small_model.equalsTextBuffer(&other_model._buffer)) sink += 1;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("equalsTextBuffer(26KB equal)", ops, elapsed, before, after, sink);
    }

    // 8. detectIndentation
    {
        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            large_model.detectIndentation(true, 4);
            sink +%= large_model.getOptions().tabSize;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("detectIndentation(2000 lines)", ops, elapsed, before, after, sink);
    }
}

test "benchmark: TextModel search methods" {
    if (!enabled()) return error.SkipZigTest;
    try re.initialize(null);
    defer re.uninitialize();

    var env: BenchEnv = undefined;
    try env.initInPlace();
    defer env.deinit();
    // Search can populate model-owned caches. Check the allocator after
    // model teardown so outstanding result buffers are visible.
    defer std.debug.assert(env.counter.live_bytes == 0);

    const doc = try buildDocument(std.heap.page_allocator, 2000, false);
    defer std.heap.page_allocator.free(doc);

    const model = try env.createModel(doc, false);
    defer {
        model.deinit();
        env.allocator().destroy(model);
    }
    try fragmentModel(model, 25);

    // 1. findMatches (literal simple search, case-sensitive)
    {
        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var matches = try model.findMatches("computeValue", null, false, true, null, false, 1000);
            sink +%= matches.items.len;
            matches.deinit(model.getAllocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("findMatches(literal, 2000 lines)", ops, elapsed, before, after, sink);
    }

    // 2. findMatches (regex)
    {
        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var matches = try model.findMatches("beta_[0-9]+", null, true, true, null, false, 1000);
            sink +%= matches.items.len;
            matches.deinit(model.getAllocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("findMatches(regex, 2000 lines)", ops, elapsed, before, after, sink);
    }

    // 3. findNextMatch & findPreviousMatch
    {
        const ops: usize = 50;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const line_no = (i * 37 % 1900) + 1;
            if (try model.findNextMatch("beta_42", Position.init(line_no, 1), false, true, null, false)) |m| {
                sink +%= m.range.startLineNumber;
            }
            if (try model.findPreviousMatch("beta_42", Position.init(line_no, 1), false, true, null, false)) |m| {
                sink +%= m.range.startLineNumber;
            }
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("findNextMatch + findPreviousMatch", ops * 2, elapsed, before, after, sink);
    }
}

test "benchmark: TextModel editing, undo/redo, and EOL" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    try env.initInPlace();
    defer env.deinit();

    const doc = try buildDocument(std.heap.page_allocator, 1000, false);
    defer std.heap.page_allocator.free(doc);

    // 1. Sequential typing via applyEdits (no undo)
    {
        const model = try env.createModel(doc, false);
        defer {
            model.deinit();
            env.allocator().destroy(model);
        }
        const ops: usize = 1000;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const col = 1 + i;
            var edits = [_]IdentifiedSingleEditOperation{
                .init(Range.init(500, col, 500, col), String.initBorrowed("a")),
            };
            _ = try model.applyEdits(&edits, false);
            sink +%= model.getVersionId();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("applyEdits(sequential 1-char typing)", ops, elapsed, before, after, sink);
    }

    // 2. Scattered mid-line edits via applyEdits (no undo)
    {
        const model = try env.createModel(doc, false);
        defer {
            model.deinit();
            env.allocator().destroy(model);
        }
        const ops: usize = 500;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const line_no = ((i * 7919) % 990) + 1;
            var edits = [_]IdentifiedSingleEditOperation{
                .init(Range.init(line_no, 10, line_no, 15), String.initBorrowed("hello")),
            };
            _ = try model.applyEdits(&edits, false);
            sink +%= model.getVersionId();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("applyEdits(scattered 5-char replace)", ops, elapsed, before, after, sink);
    }

    // 3. pushEditOperations + undo + redo
    {
        const model = try env.createModel(doc, false);
        defer {
            model.deinit();
            env.allocator().destroy(model);
        }
        const ops: usize = 200;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const line_no = (i % 900) + 1;
            var edits = [_]IdentifiedSingleEditOperation{
                .init(Range.init(line_no, 5, line_no, 10), String.initBorrowed("world")),
            };
            _ = try model.pushEditOperations(null, &edits, null, null);
            model.pushStackElement();
            try model.undo();
            try model.redo();
            sink +%= model.getVersionId();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("pushEditOperations + undo + redo", ops, elapsed, before, after, sink);
    }

    // 4. setEOL toggle
    {
        const model = try env.createModel(doc, false);
        defer {
            model.deinit();
            env.allocator().destroy(model);
        }
        const ops: usize = 10;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            try model.setEOL(if (i % 2 == 0) .CRLF else .LF);
            sink +%= model.getVersionId();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("setEOL(1000 lines LF<->CRLF)", ops, elapsed, before, after, sink);
    }
}

test "benchmark: TextModel decorations and tracked ranges" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    try env.initInPlace();
    defer env.deinit();

    const doc = try buildDocument(std.heap.page_allocator, 1000, false);
    defer std.heap.page_allocator.free(doc);

    const model = try env.createModel(doc, false);
    defer {
        model.deinit();
        env.allocator().destroy(model);
    }

    var opts = ModelDecorationOptions.init("bench-deco", .AlwaysGrowsWhenTypingAtEdges);
    opts.inlineClassName = "bench-inline";

    // 1. Empty decoration queries (common hot path on viewport render)
    {
        const ops: usize = 1000;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const start = (i % 900) + 1;
            const decos = try model.getLinesDecorations(start, start + 40, 0, false, false);
            sink +%= decos.len;
            env.allocator().free(decos);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getLinesDecorations(empty, 40 lines)", ops, elapsed, before, after, sink);
    }

    // 2. deltaDecorations: add 500 decorations, query ranges, then remove
    var new_decos = try std.heap.page_allocator.alloc(ModelDeltaDecoration, 500);
    defer std.heap.page_allocator.free(new_decos);
    for (0..500) |i| {
        const line_no = (i * 2) + 1;
        new_decos[i] = .{
            .range = Range.init(line_no, 1, line_no, 20),
            .options = &opts,
        };
    }

    var ids: []u64 = &.{};
    {
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        ids = try model.deltaDecorations(&.{}, new_decos, 0);
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("deltaDecorations(add 500)", 500, elapsed, before, after, ids.len);
    }
    defer env.allocator().free(ids);

    // 3. getLinesDecorations with 500 decorations present
    {
        const ops: usize = 1000;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const start = (i % 900) + 1;
            const decos = try model.getLinesDecorations(start, start + 40, 0, false, false);
            sink +%= decos.len;
            env.allocator().free(decos);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getLinesDecorations(500 decos, 40 lines)", ops, elapsed, before, after, sink);
    }

    // 4. getDecorationRange & getDecorationOptions
    {
        const ops: usize = ids.len;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (ids) |id| {
            if (model.getDecorationRange(id)) |r| sink +%= r.startLineNumber;
            if (model.getDecorationOptions(id)) |o| sink +%= o.description.len;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getDecorationRange + Options", ops, elapsed, before, after, sink);
    }

    // 5. deltaDecorations replace (node reuse)
    {
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        const next_ids = try model.deltaDecorations(ids, new_decos, 0);
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        env.allocator().free(ids);
        ids = next_ids;
        reportMetric("deltaDecorations(replace 500)", 500, elapsed, before, after, ids.len);
    }

    // 6. getInjectedTextInLine (no injected text)
    {
        const ops: usize = 1000;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (1..ops + 1) |line_no| {
            const injected = try model.getInjectedTextInLine(line_no);
            sink +%= injected.len;
            env.allocator().free(injected);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getInjectedTextInLine(empty)", ops, elapsed, before, after, sink);
    }

    // 7. deltaDecorations remove 500 + re-add 500 churn
    {
        const iters: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..iters) |_| {
            const empty_ids = try model.deltaDecorations(ids, &.{}, 0);
            env.allocator().free(ids);
            env.allocator().free(empty_ids);
            ids = try model.deltaDecorations(&.{}, new_decos, 0);
            sink +%= ids.len;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("deltaDecorations(remove+readd 500)", iters, elapsed, before, after, sink);
    }

    // 8. applyEdits with 500 active decorations (exercises IntervalTree.acceptReplace)
    {
        const ops: usize = 500;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const line_no = ((i * 2) % 990) + 1;
            var edits = [_]IdentifiedSingleEditOperation{
                .init(Range.init(line_no, 5, line_no, 8), String.initBorrowed("xyz")),
            };
            _ = try model.applyEdits(&edits, false);
            sink +%= model.getVersionId();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("applyEdits(with 500 decorations)", ops, elapsed, before, after, sink);
    }

    // 9. getInjectedTextInLine (populated: 200 injected-text decorations)
    {
        var injected_opts = ModelDecorationOptions.init("bench-injected", .NeverGrowsWhenTypingAtEdges);
        injected_opts.after = .{
            .content = ": usize",
            .inlineClassName = null,
            .inlineClassNameAffectsLetterSpacing = false,
            .attachedData = null,
            .cursorStops = null,
        };
        var inj_decos = try std.heap.page_allocator.alloc(ModelDeltaDecoration, 200);
        defer std.heap.page_allocator.free(inj_decos);
        for (0..200) |i| {
            const line_no = (i * 4) + 1;
            inj_decos[i] = .{
                .range = Range.init(line_no, 10, line_no, 15),
                .options = &injected_opts,
            };
        }
        const inj_ids = try model.deltaDecorations(&.{}, inj_decos, 0);
        defer {
            const removed = model.deltaDecorations(inj_ids, &.{}, 0) catch &.{};
            env.allocator().free(removed);
            env.allocator().free(inj_ids);
        }

        const ops: usize = 1000;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const line_no = ((i % 200) * 4) + 1;
            const injected = try model.getInjectedTextInLine(line_no);
            sink +%= injected.len;
            env.allocator().free(injected);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getInjectedTextInLine(populated)", ops, elapsed, before, after, sink);
    }
}

test "benchmark: TextModel BracketPairsTree, BracketPairs, and Guides" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    try env.initInPlace();
    defer env.deinit();
    try env.registerBracketLanguage("bench-zig");

    // 200 blocks * 10 lines = 2000 lines with nested (), {}, []
    const doc = try buildBracketDocument(std.heap.page_allocator, 200);
    defer std.heap.page_allocator.free(doc);

    // 1. Initial BracketPairsTree build (2000 lines)
    {
        const iters: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..iters) |_| {
            const model = try env.createModelWithLanguage(doc, "bench-zig", false, true);
            try model.bracketPairs().updateNow();
            sink +%= if (model.bracketPairs().hasDocument()) 1 else 0;
            model.deinit();
            env.allocator().destroy(model);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("BracketPairsTree init+parse(2000 lines)", iters, elapsed, before, after, sink);
    }

    const model = try env.createModelWithLanguage(doc, "bench-zig", false, true);
    defer {
        model.deinit();
        env.allocator().destroy(model);
    }
    try model.bracketPairs().updateNow();

    // 2. getBracketPairsInRange (40-line viewport)
    {
        const ops: usize = 500;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const start = (i * 3 % 1900) + 1;
            var pairs = try model.getBracketPairsInRange(Range.init(start, 1, start + 40, 1));
            sink +%= pairs.items.len;
            pairs.deinit(model.getAllocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getBracketPairsInRange(40 lines)", ops, elapsed, before, after, sink);
    }

    // 3. getBracketPairsInRangeWithMinIndentation (40-line viewport)
    {
        const ops: usize = 500;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const start = (i * 3 % 1900) + 1;
            var pairs = try model.getBracketPairsInRangeWithMinIndentation(Range.init(start, 1, start + 40, 1));
            sink +%= pairs.items.len;
            pairs.deinit(model.getAllocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getBracketPairsWithMinIndent(40 lines)", ops, elapsed, before, after, sink);
    }

    // 4. getBracketsInRange (40-line viewport, colorized)
    {
        const ops: usize = 500;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const start = (i * 3 % 1900) + 1;
            var brackets = try model.getBracketsInRange(Range.init(start, 1, start + 40, 1), true);
            sink +%= brackets.items.len;
            brackets.deinit(model.getAllocator());
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getBracketsInRange(40 lines, colorized)", ops, elapsed, before, after, sink);
    }

    // 5. getLinesDecorations with bracket colorization enabled (40-line viewport)
    {
        const ops: usize = 500;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const start = (i * 3 % 1900) + 1;
            const decos = try model.getLinesDecorations(start, start + 40, 0, false, false);
            sink +%= decos.len;
            env.allocator().free(decos);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("getLinesDecorations(40L, bracket color)", ops, elapsed, before, after, sink);
    }

    // 6. matchBracket + findEnclosingBrackets + findMatchingBracketUp (cursor movement hot path)
    {
        const ops: usize = 1000;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const block_start = (i % 200) * 10 + 1;
            // Line block_start+5 is inside 3 nested blocks: `                process(items[idx], .{ .x = v, .y = N });`
            const pos = Position.init(block_start + 5, 25);
            if (model.bracketPairs().matchBracket(Position.init(block_start + 1, 8), null)) |m| sink +%= m[0].startLineNumber;
            if (model.bracketPairs().findEnclosingBrackets(pos, null)) |e| sink +%= e[1].endLineNumber;
            if (model.bracketPairs().findMatchingBracketUp("}", pos, null)) |r| sink +%= r.startLineNumber;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("match+enclosing+matchingUp(cursor path)", ops, elapsed, before, after, sink);
    }

    // 7. findPrevBracket + findNextBracket
    {
        const ops: usize = 1000;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const line_no = (i % 1990) + 5;
            const pos = Position.init(line_no, 10);
            if (model.bracketPairs().findPrevBracket(pos)) |b| sink +%= b.range.startLineNumber;
            if (model.bracketPairs().findNextBracket(pos)) |b| sink +%= b.range.startLineNumber;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("findPrevBracket + findNextBracket", ops, elapsed, before, after, sink);
    }

    // 8. Incremental BracketPairsTree edit + flushQueue (typing inside a nested block)
    {
        const ops: usize = 200;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const line_no = ((i * 10) % 1990) + 6;
            var edits = [_]IdentifiedSingleEditOperation{
                .init(Range.init(line_no, 24, line_no, 24), String.initBorrowed("x")),
            };
            _ = try model.applyEdits(&edits, false);
            try model.bracketPairs().updateNow();
            sink +%= model.getVersionId();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("BracketPairsTree incremental edit+flush", ops, elapsed, before, after, sink);
    }

    // 9. GuidesTextModelPart: getLinesIndentGuides (40-line viewport)
    {
        const ops: usize = 500;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const start = (i * 3 % 1900) + 1;
            const guides = try model.guides().getLinesIndentGuides(env.allocator(), start, start + 39);
            sink +%= guides[0];
            env.allocator().free(guides);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("Guides.getLinesIndentGuides(40 lines)", ops, elapsed, before, after, sink);
    }

    // 10. GuidesTextModelPart: getActiveIndentGuide
    {
        const ops: usize = 500;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const line_no = (i % 190) * 10 + 6;
            const active = try model.guides().getActiveIndentGuide(line_no, 1, model.getLineCount());
            sink +%= active.startLineNumber +% active.endLineNumber;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("Guides.getActiveIndentGuide", ops, elapsed, before, after, sink);
    }

    // 11. GuidesTextModelPart: getLinesBracketGuides (40-line viewport)
    {
        const ops: usize = 500;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const start = (i * 3 % 1900) + 1;
            const guides = try model.guides().getLinesBracketGuides(
                env.allocator(),
                start,
                start + 39,
                Position.init(start + 5, 25),
                .{ .highlightActive = true, .horizontalGuides = .EnabledForActive, .includeInactive = true },
            );
            for (guides) |*line_guides| {
                sink +%= line_guides.items.len;
                line_guides.deinit(env.allocator());
            }
            env.allocator().free(guides);
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("Guides.getLinesBracketGuides(40 lines)", ops, elapsed, before, after, sink);
    }
}

test "benchmark: TextModel PrefixSumComputer and ConstantTimePrefixSumComputer" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    try env.initInPlace();
    defer env.deinit();

    var initial: [2000]usize = undefined;
    for (&initial, 0..) |*v, i| {
        v.* = (i % 4) + 1;
    }

    // 1. PrefixSumComputer: init + getIndexOf + setValue
    {
        const iters: usize = 100;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..iters) |_| {
            var psc = try PrefixSumComputer.init(env.allocator(), &initial);
            defer psc.deinit();
            const total = psc.getTotalSum();
            for (0..100) |q| {
                const res = psc.getIndexOf((q * 47) % total);
                sink +%= res.index +% res.remainder;
            }
            _ = psc.setValue(500, 3);
            sink +%= psc.getTotalSum();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("PrefixSumComputer(2000 items)", iters, elapsed, before, after, sink);
    }

    // 2. ConstantTimePrefixSumComputer: init + ensureValid + getIndexOf
    {
        const iters: usize = 100;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..iters) |_| {
            var ct = try ConstantTimePrefixSumComputer.init(env.allocator(), &initial);
            defer ct.deinit();
            const total = ct.getTotalSum();
            for (0..100) |q| {
                const res = ct.getIndexOf((q * 47) % total);
                sink +%= res.index +% res.remainder;
            }
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("ConstantTimePrefixSum(2000 init+valid)", iters, elapsed, before, after, sink);
    }

    // 3. ConstantTimePrefixSumComputer: repeated setValue + getIndexOf
    {
        var ct = try ConstantTimePrefixSumComputer.init(env.allocator(), &initial);
        defer ct.deinit();
        _ = ct.getTotalSum();

        const ops: usize = 200;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const idx = (i * 19) % 2000;
            ct.setValue(idx, (i % 5) + 1);
            const total = ct.getTotalSum();
            const res = ct.getIndexOf((i * 47) % total);
            sink +%= res.index +% res.remainder;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("ConstantTimePrefixSum(setValue+valid)", ops, elapsed, before, after, sink);
    }
}
