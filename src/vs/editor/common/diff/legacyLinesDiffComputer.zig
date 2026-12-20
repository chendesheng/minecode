// Port of `src/vs/editor/common/diff/legacyLinesDiffComputer.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;

const diff = @import("../../../base/common/diff/diff.zig");
const strings = @import("../../../base/common/strings.zig");
const time_compat = @import("../../../base/common/timeCompat.zig");

const lines_diff_computer = @import("linesDiffComputer.zig");
const range_mapping = @import("rangeMapping.zig");
const range_module = @import("../core/range.zig");
const line_range = @import("../core/ranges/lineRange.zig");

const DiffChange = diff.DiffChange;
const LcsDiff = diff.LcsDiff;
const ISequence = diff.ISequence;
const IDiffResult = diff.IDiffResult;
const LinesDiff = lines_diff_computer.LinesDiff;
const ILinesDiffComputer = lines_diff_computer.ILinesDiffComputer;
const ILinesDiffComputerOptions = lines_diff_computer.ILinesDiffComputerOptions;
const DetailedLineRangeMapping = range_mapping.DetailedLineRangeMapping;
const RangeMapping = range_mapping.RangeMapping;
const Range = range_module.Range;
const LineRange = line_range.LineRange;

const MINIMUM_MATCHING_CHARACTER_LENGTH = 3;

const CharCodeLineFeed = 0x0A;

pub const DiffMapping = struct {
    line_range_mapping: DetailedLineRangeMapping,
};

pub fn toLegacyLineChanges(allocator: Allocator, mappings: []const DiffMapping) ![]LineChange {
    const result = try allocator.alloc(LineChange, mappings.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |*change| change.deinit(allocator);
        allocator.free(result);
    }
    for (mappings, 0..) |mapping, index| {
        const lines = mapping.line_range_mapping;
        const range = toLineChange(lines);
        const inner = if (lines.original.isEmpty() or lines.modified.isEmpty()) null else lines.inner_changes;
        const char_changes: ?[]CharChange = if (inner) |changes| blk: {
            const converted = try allocator.alloc(CharChange, changes.len);
            for (changes, 0..) |change, i| {
                converted[i] = .{
                    .originalStartLineNumber = change.originalRange.startLineNumber,
                    .originalStartColumn = change.originalRange.startColumn,
                    .originalEndLineNumber = change.originalRange.endLineNumber,
                    .originalEndColumn = change.originalRange.endColumn,
                    .modifiedStartLineNumber = change.modifiedRange.startLineNumber,
                    .modifiedStartColumn = change.modifiedRange.startColumn,
                    .modifiedEndLineNumber = change.modifiedRange.endLineNumber,
                    .modifiedEndColumn = change.modifiedRange.endColumn,
                };
            }
            break :blk converted;
        } else null;
        result[index] = .{
            .originalStartLineNumber = range.originalStartLineNumber,
            .originalEndLineNumber = range.originalEndLineNumber,
            .modifiedStartLineNumber = range.modifiedStartLineNumber,
            .modifiedEndLineNumber = range.modifiedEndLineNumber,
            .charChanges = char_changes,
        };
        initialized = index + 1;
    }
    return result;
}

/// Upstream `toLineChange`: empty original/modified ranges are encoded with
/// a zero end line and a start line one before the mapping start.
pub fn toLineChange(mapping: DetailedLineRangeMapping) lines_diff_computer.IChange {
    var original_start = mapping.original.startLineNumber;
    var original_end: usize = 0;
    if (mapping.original.isEmpty()) {
        original_start = mapping.original.startLineNumber -| 1;
    } else {
        original_end = mapping.original.endLineNumberExclusive - 1;
    }
    var modified_start = mapping.modified.startLineNumber;
    var modified_end: usize = 0;
    if (mapping.modified.isEmpty()) {
        modified_start = mapping.modified.startLineNumber -| 1;
    } else {
        modified_end = mapping.modified.endLineNumberExclusive - 1;
    }
    return .{
        .originalStartLineNumber = original_start,
        .originalEndLineNumber = original_end,
        .modifiedStartLineNumber = modified_start,
        .modifiedEndLineNumber = modified_end,
    };
}

/// A character level change.
pub const CharChange = struct {
    originalStartLineNumber: usize,
    originalStartColumn: usize,
    originalEndLineNumber: usize,
    originalEndColumn: usize,
    modifiedStartLineNumber: usize,
    modifiedStartColumn: usize,
    modifiedEndLineNumber: usize,
    modifiedEndColumn: usize,

    fn createFromDiffChange(
        diff_change: DiffChange,
        original_char_sequence: *const CharSequence,
        modified_char_sequence: *const CharSequence,
    ) !CharChange {
        const original_end_index = diff_change.originalStart + diff_change.originalLength - 1;
        const modified_end_index = diff_change.modifiedStart + diff_change.modifiedLength - 1;

        return .{
            .originalStartLineNumber = @intCast(try original_char_sequence.getStartLineNumber(diff_change.originalStart)),
            .originalStartColumn = @intCast(try original_char_sequence.getStartColumn(diff_change.originalStart)),
            .originalEndLineNumber = @intCast(try original_char_sequence.getEndLineNumber(original_end_index)),
            .originalEndColumn = @intCast(try original_char_sequence.getEndColumn(original_end_index)),
            .modifiedStartLineNumber = @intCast(try modified_char_sequence.getStartLineNumber(diff_change.modifiedStart)),
            .modifiedStartColumn = @intCast(try modified_char_sequence.getStartColumn(diff_change.modifiedStart)),
            .modifiedEndLineNumber = @intCast(try modified_char_sequence.getEndLineNumber(modified_end_index)),
            .modifiedEndColumn = @intCast(try modified_char_sequence.getEndColumn(modified_end_index)),
        };
    }
};

/// A line change.
pub const LineChange = struct {
    originalStartLineNumber: usize,
    originalEndLineNumber: usize,
    modifiedStartLineNumber: usize,
    modifiedEndLineNumber: usize,
    charChanges: ?[]CharChange,

    pub fn deinit(self: *LineChange, allocator: Allocator) void {
        if (self.charChanges) |char_changes| {
            allocator.free(char_changes);
        }
        self.charChanges = null;
    }
};

pub const IDiffComputerResult = struct {
    quitEarly: bool,
    allocator: Allocator,
    changes: ArrayList(LineChange),

    pub fn deinit(self: *IDiffComputerResult) void {
        for (self.changes.items) |*change| {
            change.deinit(self.allocator);
        }
        self.changes.deinit(self.allocator);
    }
};

pub const IDiffComputerOpts = struct {
    shouldComputeCharChanges: bool,
    shouldPostProcessCharChanges: bool,
    shouldIgnoreTrimWhitespace: bool,
    shouldMakePrettyDiff: bool,
    maxComputationTime: i64,
    canceled: ?*const std.atomic.Value(bool) = null,
    secondary_canceled: ?*const std.atomic.Value(bool) = null,
};

fn getFirstNonBlankColumn(text: []const u8, default_value: usize) usize {
    const result = strings.firstNonWhitespaceIndex(text);
    if (result == null) {
        return default_value;
    }
    return result.? + 1;
}

fn getLastNonBlankColumn(text: []const u8, default_value: usize) usize {
    const result = strings.lastNonWhitespaceIndex(text);
    if (result == null) {
        return default_value;
    }
    return result.? + 2;
}

/// Predicate that stops the diff when the configured maximum runtime elapsed.
const ContinueProcessingPredicate = struct {
    io: std.Io,
    maximum_runtime: i64,
    start_time: i64,
    canceled: ?*const std.atomic.Value(bool) = null,
    secondary_canceled: ?*const std.atomic.Value(bool) = null,

    fn init(io: std.Io, maximum_runtime: i64, canceled: ?*const std.atomic.Value(bool), secondary_canceled: ?*const std.atomic.Value(bool)) ContinueProcessingPredicate {
        return .{
            .io = io,
            .maximum_runtime = maximum_runtime,
            .start_time = time_compat.milliTimestamp(io),
            .canceled = canceled,
            .secondary_canceled = secondary_canceled,
        };
    }

    fn shouldContinue(self: *const ContinueProcessingPredicate) bool {
        if (self.canceled) |flag| if (flag.load(.acquire)) return false;
        if (self.secondary_canceled) |flag| if (flag.load(.acquire)) return false;
        if (self.maximum_runtime == 0) {
            return true;
        }
        return time_compat.milliTimestamp(self.io) - self.start_time < self.maximum_runtime;
    }

    fn interface(self: *ContinueProcessingPredicate) diff.IContinueProcessingPredicate {
        return .{
            .context = self,
            .predicateFn = struct {
                fn predicate(context: *anyopaque, _: isize, _: isize) bool {
                    const self_: *ContinueProcessingPredicate = @ptrCast(@alignCast(context));
                    return self_.shouldContinue();
                }
            }.predicate,
        };
    }
};

/// Sequence of (trimmed) lines used for the line-level diff.
const LineSequence = struct {
    allocator: Allocator,
    lines: []const []const u8,
    startColumns: []usize,
    endColumns: []usize,
    elements: [][]const u8,

    fn init(allocator: Allocator, lines: []const []const u8) !LineSequence {
        const start_columns = try allocator.alloc(usize, lines.len);
        errdefer allocator.free(start_columns);
        const end_columns = try allocator.alloc(usize, lines.len);
        errdefer allocator.free(end_columns);
        const elements = try allocator.alloc([]const u8, lines.len);
        errdefer allocator.free(elements);

        for (lines, 0..) |line, i| {
            start_columns[i] = getFirstNonBlankColumn(line, 1);
            end_columns[i] = getLastNonBlankColumn(line, 1);
            elements[i] = line[start_columns[i] - 1 .. end_columns[i] - 1];
        }

        return .{
            .allocator = allocator,
            .lines = lines,
            .startColumns = start_columns,
            .endColumns = end_columns,
            .elements = elements,
        };
    }

    fn deinit(self: *LineSequence) void {
        self.allocator.free(self.startColumns);
        self.allocator.free(self.endColumns);
        self.allocator.free(self.elements);
    }

    fn sequence(self: *LineSequence) ISequence {
        return .{
            .context = self,
            .getElementsFn = struct {
                fn get(context: *anyopaque) diff.Elements {
                    const self_: *LineSequence = @ptrCast(@alignCast(context));
                    return .{ .strings = self_.elements };
                }
            }.get,
            .getStrictElementFn = struct {
                fn get(context: *anyopaque, index: usize) []const u8 {
                    const self_: *LineSequence = @ptrCast(@alignCast(context));
                    return self_.lines[index];
                }
            }.get,
        };
    }

    fn getStartLineNumber(self: *const LineSequence, i: usize) usize {
        _ = self;
        return i + 1;
    }

    fn getEndLineNumber(self: *const LineSequence, i: usize) usize {
        _ = self;
        return i + 1;
    }

    fn fillCharSequence(
        self: *const LineSequence,
        allocator: Allocator,
        out: *CharSequenceScratch,
        should_ignore_trim_whitespace: bool,
        start_index: usize,
        end_index: usize,
    ) !CharSequence {
        out.clearRetainingCapacity();

        // Pre-compute exact character count to avoid repeated growth reallocs.
        var total_chars: usize = 0;
        {
            var idx = start_index;
            while (idx <= end_index) : (idx += 1) {
                const line_content = self.lines[idx];
                const start_col: usize = if (should_ignore_trim_whitespace) self.startColumns[idx] else 1;
                const end_col: usize = if (should_ignore_trim_whitespace) self.endColumns[idx] else line_content.len + 1;
                if (end_col > start_col) total_chars += end_col - start_col;
                if (!should_ignore_trim_whitespace and idx < end_index) total_chars += 1;
            }
        }
        try out.ensureTotalCapacity(allocator, total_chars);

        var index = start_index;
        while (index <= end_index) : (index += 1) {
            const line_content = self.lines[index];
            const start_column: usize = if (should_ignore_trim_whitespace) self.startColumns[index] else 1;
            const end_column: usize = if (should_ignore_trim_whitespace) self.endColumns[index] else line_content.len + 1;
            var column = start_column;
            while (column < end_column) : (column += 1) {
                out.charCodes.appendAssumeCapacity(@as(i32, line_content[column - 1]));
                out.lineNumbers.appendAssumeCapacity(index + 1);
                out.columns.appendAssumeCapacity(column);
            }
            if (!should_ignore_trim_whitespace and index < end_index) {
                // Add \n if trim whitespace is not ignored
                out.charCodes.appendAssumeCapacity(CharCodeLineFeed);
                out.lineNumbers.appendAssumeCapacity(index + 1);
                out.columns.appendAssumeCapacity(line_content.len + 1);
            }
        }

        return .{
            .charCodes = out.charCodes.items,
            .lineNumbers = out.lineNumbers.items,
            .columns = out.columns.items,
        };
    }
};

const IllegalIndexError = error{IllegalIndex};

const CharSequenceScratch = struct {
    charCodes: std.ArrayList(i32) = .empty,
    lineNumbers: std.ArrayList(usize) = .empty,
    columns: std.ArrayList(usize) = .empty,

    fn deinit(self: *CharSequenceScratch, allocator: Allocator) void {
        self.charCodes.deinit(allocator);
        self.lineNumbers.deinit(allocator);
        self.columns.deinit(allocator);
    }

    fn clearRetainingCapacity(self: *CharSequenceScratch) void {
        self.charCodes.clearRetainingCapacity();
        self.lineNumbers.clearRetainingCapacity();
        self.columns.clearRetainingCapacity();
    }

    fn ensureTotalCapacity(self: *CharSequenceScratch, allocator: Allocator, cap: usize) !void {
        try self.charCodes.ensureTotalCapacity(allocator, cap);
        try self.lineNumbers.ensureTotalCapacity(allocator, cap);
        try self.columns.ensureTotalCapacity(allocator, cap);
    }
};

/// Borrowed view over `CharSequenceScratch` with a mapping back to (line, column) positions.
const CharSequence = struct {
    charCodes: []const i32,
    lineNumbers: []const usize,
    columns: []const usize,

    fn sequence(self: *CharSequence) ISequence {
        return .{
            .context = self,
            .getElementsFn = struct {
                fn get(context: *anyopaque) diff.Elements {
                    const self_: *CharSequence = @ptrCast(@alignCast(context));
                    return .{ .ints = self_.charCodes };
                }
            }.get,
        };
    }

    fn assertIndex(self: *const CharSequence, index: isize, length: usize) IllegalIndexError!void {
        if (index < 0 or index >= @as(isize, @intCast(length))) {
            return error.IllegalIndex;
        }
        _ = self;
    }

    fn getStartLineNumber(self: *const CharSequence, i: isize) IllegalIndexError!isize {
        if (i > 0 and i == @as(isize, @intCast(self.lineNumbers.len))) {
            // the start line number of the element after the last element is
            // the end line number of the last element
            return self.getEndLineNumber(i - 1);
        }
        try self.assertIndex(i, self.lineNumbers.len);
        return @intCast(self.lineNumbers[@intCast(i)]);
    }

    fn getEndLineNumber(self: *const CharSequence, i: isize) IllegalIndexError!isize {
        if (i == -1) {
            // the end line number of the element before the first element is
            // the start line number of the first element
            return self.getStartLineNumber(0);
        }
        try self.assertIndex(i, self.lineNumbers.len);
        if (self.charCodes[@intCast(i)] == CharCodeLineFeed) {
            return @as(isize, @intCast(self.lineNumbers[@intCast(i)])) + 1;
        }
        return @intCast(self.lineNumbers[@intCast(i)]);
    }

    fn getStartColumn(self: *const CharSequence, i: isize) IllegalIndexError!isize {
        if (i > 0 and i == @as(isize, @intCast(self.columns.len))) {
            // the start column of the element after the last element is the
            // end column of the last element
            return self.getEndColumn(i - 1);
        }
        try self.assertIndex(i, self.columns.len);
        return @intCast(self.columns[@intCast(i)]);
    }

    fn getEndColumn(self: *const CharSequence, i: isize) IllegalIndexError!isize {
        if (i == -1) {
            // the end column of the element before the first element is the
            // start column of the first element
            return self.getStartColumn(0);
        }
        try self.assertIndex(i, self.columns.len);
        if (self.charCodes[@intCast(i)] == CharCodeLineFeed) {
            return 1;
        }
        return @as(isize, @intCast(self.columns[@intCast(i)])) + 1;
    }
};

fn computeDiffWithSequences(
    allocator: Allocator,
    scratch: *LcsDiff.Scratch,
    original_sequence: ISequence,
    modified_sequence: ISequence,
    continue_processing_predicate: *ContinueProcessingPredicate,
    pretty: bool,
) !IDiffResult {
    var diff_algo = try LcsDiff.init(
        allocator,
        original_sequence,
        modified_sequence,
        continue_processing_predicate.interface(),
    );
    defer diff_algo.deinit();
    return diff_algo.computeDiffBorrowed(scratch, pretty);
}

fn postProcessCharChangesInPlace(raw_changes: []DiffChange) []DiffChange {
    if (raw_changes.len <= 1) {
        return raw_changes;
    }

    var write: usize = 1;
    for (raw_changes[1..]) |curr_change| {
        const previous_change = raw_changes[write - 1];

        const original_matching_length = curr_change.originalStart - (previous_change.originalStart + previous_change.originalLength);
        const modified_matching_length = curr_change.modifiedStart - (previous_change.modifiedStart + previous_change.modifiedLength);
        // Both of the above should be equal, but the continueProcessingPredicate
        // may prevent this from being true.
        const matching_length = @min(original_matching_length, modified_matching_length);

        if (matching_length < MINIMUM_MATCHING_CHARACTER_LENGTH) {
            // Merge the current change into the previous one
            const previous = &raw_changes[write - 1];
            previous.originalLength = (curr_change.originalStart + curr_change.originalLength) - previous.originalStart;
            previous.modifiedLength = (curr_change.modifiedStart + curr_change.modifiedLength) - previous.modifiedStart;
        } else {
            // Add the current change
            raw_changes[write] = curr_change;
            write += 1;
        }
    }

    return raw_changes[0..write];
}

/// Computes the diff between two documents, producing legacy `LineChange`s.
pub const DiffComputer = struct {
    allocator: Allocator,
    shouldComputeCharChanges: bool,
    shouldPostProcessCharChanges: bool,
    shouldIgnoreTrimWhitespace: bool,
    shouldMakePrettyDiff: bool,
    originalLines: []const []const u8,
    modifiedLines: []const []const u8,
    original: LineSequence,
    modified: LineSequence,
    continueLineDiff: ContinueProcessingPredicate,
    continueCharDiff: ContinueProcessingPredicate,
    orig_char_scratch: CharSequenceScratch = .{},
    mod_char_scratch: CharSequenceScratch = .{},
    line_lcs_scratch: LcsDiff.Scratch,
    char_lcs_scratch: LcsDiff.Scratch,
    /// Open growable char-change list for the trailing trim-whitespace run in
    /// `result`, avoiding O(K^2) reallocation on consecutive whitespace lines.
    pending_ws_chars: std.ArrayList(CharChange) = .empty,
    pending_ws_change_idx: ?usize = null,

    pub fn init(
        allocator: Allocator,
        original_lines: []const []const u8,
        modified_lines: []const []const u8,
        opts: IDiffComputerOpts,
        io: std.Io,
    ) !DiffComputer {
        var original = try LineSequence.init(allocator, original_lines);
        errdefer original.deinit();
        var modified = try LineSequence.init(allocator, modified_lines);
        errdefer modified.deinit();

        return .{
            .allocator = allocator,
            .shouldComputeCharChanges = opts.shouldComputeCharChanges,
            .shouldPostProcessCharChanges = opts.shouldPostProcessCharChanges,
            .shouldIgnoreTrimWhitespace = opts.shouldIgnoreTrimWhitespace,
            .shouldMakePrettyDiff = opts.shouldMakePrettyDiff,
            .originalLines = original_lines,
            .modifiedLines = modified_lines,
            .original = original,
            .modified = modified,
            .continueLineDiff = ContinueProcessingPredicate.init(io, opts.maxComputationTime, opts.canceled, opts.secondary_canceled),
            // never run after 5s for character changes...
            .continueCharDiff = ContinueProcessingPredicate.init(io, if (opts.maxComputationTime == 0) 0 else @min(opts.maxComputationTime, 5000), opts.canceled, opts.secondary_canceled),
            .line_lcs_scratch = LcsDiff.Scratch.init(allocator),
            .char_lcs_scratch = LcsDiff.Scratch.init(allocator),
        };
    }

    pub fn deinit(self: *DiffComputer) void {
        self.orig_char_scratch.deinit(self.allocator);
        self.mod_char_scratch.deinit(self.allocator);
        self.line_lcs_scratch.deinit(self.allocator);
        self.char_lcs_scratch.deinit(self.allocator);
        self.pending_ws_chars.deinit(self.allocator);
        self.original.deinit();
        self.modified.deinit();
    }

    fn flushPendingWsChars(self: *DiffComputer, result: *ArrayList(LineChange)) !void {
        if (self.pending_ws_change_idx) |idx| {
            self.pending_ws_change_idx = null;
            result.items[idx].charChanges = try self.pending_ws_chars.toOwnedSlice(self.allocator);
        }
    }

    pub fn computeDiff(self: *DiffComputer) !IDiffComputerResult {
        if (self.original.lines.len == 1 and self.original.lines[0].len == 0) {
            // empty original => fast path
            if (self.modified.lines.len == 1 and self.modified.lines[0].len == 0) {
                return .{ .allocator = self.allocator, .quitEarly = false, .changes = .empty };
            }

            var changes: ArrayList(LineChange) = .empty;
            errdefer changes.deinit(self.allocator);
            try changes.append(self.allocator, .{
                .originalStartLineNumber = 1,
                .originalEndLineNumber = 1,
                .modifiedStartLineNumber = 1,
                .modifiedEndLineNumber = self.modified.lines.len,
                .charChanges = null,
            });
            return .{ .allocator = self.allocator, .quitEarly = false, .changes = changes };
        }

        if (self.modified.lines.len == 1 and self.modified.lines[0].len == 0) {
            // empty modified => fast path
            var changes: ArrayList(LineChange) = .empty;
            errdefer changes.deinit(self.allocator);
            try changes.append(self.allocator, .{
                .originalStartLineNumber = 1,
                .originalEndLineNumber = self.original.lines.len,
                .modifiedStartLineNumber = 1,
                .modifiedEndLineNumber = 1,
                .charChanges = null,
            });
            return .{ .allocator = self.allocator, .quitEarly = false, .changes = changes };
        }

        const diff_result = try computeDiffWithSequences(
            self.allocator,
            &self.line_lcs_scratch,
            self.original.sequence(),
            self.modified.sequence(),
            &self.continueLineDiff,
            self.shouldMakePrettyDiff,
        );
        const raw_changes = diff_result.changes;
        const quit_early = diff_result.quitEarly;

        // The diff is always computed with ignoring trim whitespace. This
        // ensures we get the prettiest diff.
        if (self.shouldIgnoreTrimWhitespace) {
            var line_changes = try ArrayList(LineChange).initCapacity(self.allocator, raw_changes.len);
            errdefer {
                for (line_changes.items) |*change| change.deinit(self.allocator);
                line_changes.deinit(self.allocator);
            }
            for (raw_changes) |raw_change| {
                line_changes.appendAssumeCapacity(try self.createLineChange(raw_change));
            }
            return .{ .allocator = self.allocator, .quitEarly = quit_early, .changes = line_changes };
        }

        // Need to post-process and introduce changes where the trim whitespace
        // is different. Note that we are looping starting at -1 to also cover
        // the lines before the first change.
        var result = try ArrayList(LineChange).initCapacity(self.allocator, raw_changes.len);
        errdefer {
            for (result.items) |*change| change.deinit(self.allocator);
            result.deinit(self.allocator);
        }
        self.pending_ws_change_idx = null;
        self.pending_ws_chars.clearRetainingCapacity();

        var original_line_index: usize = 0;
        var modified_line_index: usize = 0;
        // The final pass handles whitespace differences after the last change.
        for (0..raw_changes.len + 1) |i| {
            const next_change: ?DiffChange = if (i < raw_changes.len) raw_changes[i] else null;
            const original_stop: usize = if (next_change) |change| @intCast(change.originalStart) else self.originalLines.len;
            const modified_stop: usize = if (next_change) |change| @intCast(change.modifiedStart) else self.modifiedLines.len;

            while (original_line_index < original_stop and modified_line_index < modified_stop) {
                const original_line = self.originalLines[original_line_index];
                const modified_line = self.modifiedLines[modified_line_index];

                if (!std.mem.eql(u8, original_line, modified_line)) {
                    // These lines differ only in trim whitespace

                    // Check the leading whitespace
                    {
                        var original_start_column = self.original.startColumns[original_line_index];
                        var modified_start_column = self.modified.startColumns[modified_line_index];
                        while (original_start_column > 1 and modified_start_column > 1) {
                            const original_char = original_line[original_start_column - 2];
                            const modified_char = modified_line[modified_start_column - 2];
                            if (original_char != modified_char) {
                                break;
                            }
                            original_start_column -= 1;
                            modified_start_column -= 1;
                        }

                        if (original_start_column > 1 or modified_start_column > 1) {
                            try self.pushTrimWhitespaceCharChange(
                                &result,
                                original_line_index + 1,
                                1,
                                original_start_column,
                                modified_line_index + 1,
                                1,
                                modified_start_column,
                            );
                        }
                    }

                    // Check the trailing whitespace
                    {
                        var original_end_column = self.original.endColumns[original_line_index];
                        var modified_end_column = self.modified.endColumns[modified_line_index];
                        const original_max_column = original_line.len + 1;
                        const modified_max_column = modified_line.len + 1;
                        while (original_end_column < original_max_column and modified_end_column < modified_max_column) {
                            // NOTE: upstream compares the character of the
                            // original line in both places; ported verbatim.
                            const original_char = original_line[original_end_column - 1];
                            const modified_char = original_line[modified_end_column - 1];
                            if (original_char != modified_char) {
                                break;
                            }
                            original_end_column += 1;
                            modified_end_column += 1;
                        }

                        if (original_end_column < original_max_column or modified_end_column < modified_max_column) {
                            try self.pushTrimWhitespaceCharChange(
                                &result,
                                original_line_index + 1,
                                original_end_column,
                                original_max_column,
                                modified_line_index + 1,
                                modified_end_column,
                                modified_max_column,
                            );
                        }
                    }
                }
                original_line_index += 1;
                modified_line_index += 1;
            }

            if (next_change) |change| {
                try self.flushPendingWsChars(&result);
                // Emit the actual change
                try result.append(self.allocator, try self.createLineChange(change));

                original_line_index += @intCast(change.originalLength);
                modified_line_index += @intCast(change.modifiedLength);
            }
        }

        try self.flushPendingWsChars(&result);
        return .{ .allocator = self.allocator, .quitEarly = quit_early, .changes = result };
    }

    fn createLineChange(self: *DiffComputer, diff_change: DiffChange) !LineChange {
        var original_start_line_number: usize = undefined;
        var original_end_line_number: usize = undefined;
        var modified_start_line_number: usize = undefined;
        var modified_end_line_number: usize = undefined;
        var char_changes: ?[]CharChange = null;

        if (diff_change.originalLength == 0) {
            original_start_line_number = self.original.getStartLineNumber(@intCast(diff_change.originalStart)) - 1;
            original_end_line_number = 0;
        } else {
            original_start_line_number = self.original.getStartLineNumber(@intCast(diff_change.originalStart));
            original_end_line_number = self.original.getEndLineNumber(@intCast(diff_change.originalStart + diff_change.originalLength - 1));
        }

        if (diff_change.modifiedLength == 0) {
            modified_start_line_number = self.modified.getStartLineNumber(@intCast(diff_change.modifiedStart)) - 1;
            modified_end_line_number = 0;
        } else {
            modified_start_line_number = self.modified.getStartLineNumber(@intCast(diff_change.modifiedStart));
            modified_end_line_number = self.modified.getEndLineNumber(@intCast(diff_change.modifiedStart + diff_change.modifiedLength - 1));
        }

        if (self.shouldComputeCharChanges and
            diff_change.originalLength > 0 and diff_change.originalLength < 20 and
            diff_change.modifiedLength > 0 and diff_change.modifiedLength < 20 and
            self.continueCharDiff.shouldContinue())
        {
            // Compute character changes for diff chunks of at most 20 lines...
            var original_char_sequence = try self.original.fillCharSequence(
                self.allocator,
                &self.orig_char_scratch,
                self.shouldIgnoreTrimWhitespace,
                @intCast(diff_change.originalStart),
                @intCast(diff_change.originalStart + diff_change.originalLength - 1),
            );

            var modified_char_sequence = try self.modified.fillCharSequence(
                self.allocator,
                &self.mod_char_scratch,
                self.shouldIgnoreTrimWhitespace,
                @intCast(diff_change.modifiedStart),
                @intCast(diff_change.modifiedStart + diff_change.modifiedLength - 1),
            );

            if (original_char_sequence.charCodes.len > 0 and modified_char_sequence.charCodes.len > 0) {
                const raw_result = try computeDiffWithSequences(
                    self.allocator,
                    &self.char_lcs_scratch,
                    original_char_sequence.sequence(),
                    modified_char_sequence.sequence(),
                    &self.continueCharDiff,
                    true,
                );

                const raw_changes = if (self.shouldPostProcessCharChanges)
                    postProcessCharChangesInPlace(raw_result.changes)
                else
                    raw_result.changes;

                const mapped = try self.allocator.alloc(CharChange, raw_changes.len);
                errdefer self.allocator.free(mapped);
                for (raw_changes, 0..) |raw_change, index| {
                    mapped[index] = try CharChange.createFromDiffChange(raw_change, &original_char_sequence, &modified_char_sequence);
                }
                char_changes = mapped;
            }
        }

        return .{
            .originalStartLineNumber = original_start_line_number,
            .originalEndLineNumber = original_end_line_number,
            .modifiedStartLineNumber = modified_start_line_number,
            .modifiedEndLineNumber = modified_end_line_number,
            .charChanges = char_changes,
        };
    }

    fn pushTrimWhitespaceCharChange(
        self: *DiffComputer,
        result: *ArrayList(LineChange),
        original_line_number: usize,
        original_start_column: usize,
        original_end_column: usize,
        modified_line_number: usize,
        modified_start_column: usize,
        modified_end_column: usize,
    ) !void {
        if (try self.mergeTrimWhitespaceCharChange(
            result,
            original_line_number,
            original_start_column,
            original_end_column,
            modified_line_number,
            modified_start_column,
            modified_end_column,
        )) {
            // Merged into previous
            return;
        }

        try self.flushPendingWsChars(result);

        try result.append(self.allocator, .{
            .originalStartLineNumber = original_line_number,
            .originalEndLineNumber = original_line_number,
            .modifiedStartLineNumber = modified_line_number,
            .modifiedEndLineNumber = modified_line_number,
            .charChanges = null,
        });

        if (self.shouldComputeCharChanges) {
            self.pending_ws_change_idx = result.items.len - 1;
            self.pending_ws_chars.clearRetainingCapacity();
            try self.pending_ws_chars.append(self.allocator, .{
                .originalStartLineNumber = original_line_number,
                .originalStartColumn = original_start_column,
                .originalEndLineNumber = original_line_number,
                .originalEndColumn = original_end_column,
                .modifiedStartLineNumber = modified_line_number,
                .modifiedStartColumn = modified_start_column,
                .modifiedEndLineNumber = modified_line_number,
                .modifiedEndColumn = modified_end_column,
            });
        }
    }

    fn mergeTrimWhitespaceCharChange(
        self: *DiffComputer,
        result: *ArrayList(LineChange),
        original_line_number: usize,
        original_start_column: usize,
        original_end_column: usize,
        modified_line_number: usize,
        modified_start_column: usize,
        modified_end_column: usize,
    ) !bool {
        if (result.items.len == 0) {
            return false;
        }

        const last_idx = result.items.len - 1;
        const previous_change = &result.items[last_idx];

        if (previous_change.originalEndLineNumber == 0 or previous_change.modifiedEndLineNumber == 0) {
            // Don't merge with inserts/deletes
            return false;
        }

        const same_line = previous_change.originalEndLineNumber == original_line_number and
            previous_change.modifiedEndLineNumber == modified_line_number;
        const next_line = previous_change.originalEndLineNumber + 1 == original_line_number and
            previous_change.modifiedEndLineNumber + 1 == modified_line_number;

        if (!same_line and !next_line) {
            return false;
        }

        if (next_line) {
            previous_change.originalEndLineNumber = original_line_number;
            previous_change.modifiedEndLineNumber = modified_line_number;
        }

        if (self.shouldComputeCharChanges) {
            const new_char = CharChange{
                .originalStartLineNumber = original_line_number,
                .originalStartColumn = original_start_column,
                .originalEndLineNumber = original_line_number,
                .originalEndColumn = original_end_column,
                .modifiedStartLineNumber = modified_line_number,
                .modifiedStartColumn = modified_start_column,
                .modifiedEndLineNumber = modified_line_number,
                .modifiedEndColumn = modified_end_column,
            };
            if (self.pending_ws_change_idx != null and self.pending_ws_change_idx.? == last_idx) {
                try self.pending_ws_chars.append(self.allocator, new_char);
            } else if (previous_change.charChanges) |char_changes| {
                // Promote previous change's charChanges into `pending_ws_chars`
                // so any subsequent consecutive merges stay amortized O(1).
                try self.flushPendingWsChars(result);
                self.pending_ws_chars.clearRetainingCapacity();
                try self.pending_ws_chars.ensureTotalCapacity(self.allocator, char_changes.len + 1);
                self.pending_ws_chars.appendSliceAssumeCapacity(char_changes);
                self.pending_ws_chars.appendAssumeCapacity(new_char);
                self.allocator.free(char_changes);
                previous_change.charChanges = null;
                self.pending_ws_change_idx = last_idx;
            }
        }
        return true;
    }
};

/// The legacy line diff computer, exposed through the modern interface.
pub const LegacyLinesDiffComputer = struct {
    const Self = @This();

    pub fn computeDiff(
        self: *Self,
        allocator: Allocator,
        original_lines: []const []const u8,
        modified_lines: []const []const u8,
        options: ILinesDiffComputerOptions,
    ) !LinesDiff {
        _ = self;
        var diff_computer = try DiffComputer.init(allocator, original_lines, modified_lines, .{
            .maxComputationTime = options.maxComputationTimeMs,
            .shouldIgnoreTrimWhitespace = options.ignoreTrimWhitespace,
            .shouldComputeCharChanges = true,
            .shouldMakePrettyDiff = true,
            .shouldPostProcessCharChanges = true,
            .canceled = options.canceled,
            .secondary_canceled = options.secondary_canceled,
        }, options.io);
        defer diff_computer.deinit();
        var result = try diff_computer.computeDiff();
        defer result.deinit();

        var changes = try std.ArrayList(DetailedLineRangeMapping).initCapacity(allocator, result.changes.items.len);
        errdefer {
            for (changes.items) |*change| {
                change.deinit(allocator);
            }
            changes.deinit(allocator);
        }

        for (result.changes.items) |line_change| {
            const original_range = if (line_change.originalEndLineNumber == 0)
                // Insertion
                LineRange.init(line_change.originalStartLineNumber + 1, line_change.originalStartLineNumber + 1)
            else
                LineRange.init(line_change.originalStartLineNumber, line_change.originalEndLineNumber + 1);

            const modified_range = if (line_change.modifiedEndLineNumber == 0)
                // Deletion
                LineRange.init(line_change.modifiedStartLineNumber + 1, line_change.modifiedStartLineNumber + 1)
            else
                LineRange.init(line_change.modifiedStartLineNumber, line_change.modifiedEndLineNumber + 1);

            if (changes.items.len > 0) {
                const last_change = &changes.items[changes.items.len - 1];
                if (last_change.modified.endLineNumberExclusive == modified_range.startLineNumber or
                    last_change.original.endLineNumberExclusive == original_range.startLineNumber)
                {
                    // Join touching diffs directly without allocating an intermediate
                    // slice for the current change's charChanges.
                    const joined_inner: ?[]RangeMapping = blk: {
                        const previous_inner = last_change.inner_changes orelse break :blk null;
                        const cur_chars = line_change.charChanges orelse break :blk null;
                        const combined = try allocator.alloc(RangeMapping, previous_inner.len + cur_chars.len);
                        @memcpy(combined[0..previous_inner.len], previous_inner);
                        for (cur_chars, 0..) |char_change, index| {
                            combined[previous_inner.len + index] = RangeMapping.init(
                                Range.init(
                                    char_change.originalStartLineNumber,
                                    char_change.originalStartColumn,
                                    char_change.originalEndLineNumber,
                                    char_change.originalEndColumn,
                                ),
                                Range.init(
                                    char_change.modifiedStartLineNumber,
                                    char_change.modifiedStartColumn,
                                    char_change.modifiedEndLineNumber,
                                    char_change.modifiedEndColumn,
                                ),
                            );
                        }
                        break :blk combined;
                    };
                    if (last_change.inner_changes) |inner| {
                        allocator.free(inner);
                    }
                    last_change.* = DetailedLineRangeMapping.init(
                        last_change.original.join(original_range),
                        last_change.modified.join(modified_range),
                        joined_inner,
                    );
                    continue;
                }
            }

            var inner_changes: ?[]RangeMapping = null;
            if (line_change.charChanges) |char_changes| {
                const mapped = try allocator.alloc(RangeMapping, char_changes.len);
                for (char_changes, 0..) |char_change, index| {
                    mapped[index] = RangeMapping.init(
                        Range.init(
                            char_change.originalStartLineNumber,
                            char_change.originalStartColumn,
                            char_change.originalEndLineNumber,
                            char_change.originalEndColumn,
                        ),
                        Range.init(
                            char_change.modifiedStartLineNumber,
                            char_change.modifiedStartColumn,
                            char_change.modifiedEndLineNumber,
                            char_change.modifiedEndColumn,
                        ),
                    );
                }
                inner_changes = mapped;
            }

            changes.appendAssumeCapacity(DetailedLineRangeMapping.init(original_range, modified_range, inner_changes));
        }

        const moves = try allocator.alloc(lines_diff_computer.MovedText, 0);
        return LinesDiff.init(allocator, try changes.toOwnedSlice(allocator), moves, result.quitEarly);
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
        return .{ .context = self, .compute_diff = computeDiffAny };
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn runDiffComputer(
    allocator: Allocator,
    original: []const []const u8,
    modified: []const []const u8,
    opts: IDiffComputerOpts,
) !IDiffComputerResult {
    var computer = try DiffComputer.init(allocator, original, modified, opts, std.testing.io);
    defer computer.deinit();
    return computer.computeDiff();
}

const default_opts = IDiffComputerOpts{
    .shouldComputeCharChanges = true,
    .shouldPostProcessCharChanges = true,
    .shouldIgnoreTrimWhitespace = false,
    .shouldMakePrettyDiff = true,
    .maxComputationTime = 0,
};

test "DiffComputer identical documents" {
    const allocator = std.testing.allocator;
    const lines = [_][]const u8{ "a", "b", "c" };
    var result = try runDiffComputer(allocator, &lines, &lines, default_opts);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 0), result.changes.items.len);
    try std.testing.expect(!result.quitEarly);
}

test "DiffComputer simple insertion" {
    const allocator = std.testing.allocator;
    const original = [_][]const u8{ "a", "b", "c" };
    const modified = [_][]const u8{ "a", "x", "b", "c" };
    var result = try runDiffComputer(allocator, &original, &modified, default_opts);
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.changes.items.len);
    const change = result.changes.items[0];
    // Insertions report the index of the line *before* which they insert.
    try std.testing.expectEqual(@as(usize, 1), change.originalStartLineNumber);
    try std.testing.expectEqual(@as(usize, 0), change.originalEndLineNumber);
    try std.testing.expectEqual(@as(usize, 2), change.modifiedStartLineNumber);
    try std.testing.expectEqual(@as(usize, 2), change.modifiedEndLineNumber);
}

test "DiffComputer computes character changes" {
    const allocator = std.testing.allocator;
    const original = [_][]const u8{"hello world"};
    const modified = [_][]const u8{"hello brave world"};
    var result = try runDiffComputer(allocator, &original, &modified, default_opts);
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.changes.items.len);
    const change = result.changes.items[0];
    try std.testing.expectEqual(@as(usize, 1), change.originalStartLineNumber);
    try std.testing.expectEqual(@as(usize, 1), change.originalEndLineNumber);
    try std.testing.expectEqual(@as(usize, 1), change.modifiedStartLineNumber);
    try std.testing.expectEqual(@as(usize, 1), change.modifiedEndLineNumber);

    const char_changes = change.charChanges.?;
    try std.testing.expectEqual(@as(usize, 1), char_changes.len);
    // "brave " is inserted after "hello ".
    try std.testing.expectEqual(@as(usize, 1), char_changes[0].originalStartLineNumber);
    try std.testing.expectEqual(@as(usize, 7), char_changes[0].originalStartColumn);
    try std.testing.expectEqual(@as(usize, 7), char_changes[0].originalEndColumn);
    try std.testing.expectEqual(@as(usize, 1), char_changes[0].modifiedStartLineNumber);
    try std.testing.expectEqual(@as(usize, 7), char_changes[0].modifiedStartColumn);
    try std.testing.expectEqual(@as(usize, 13), char_changes[0].modifiedEndColumn);
}

test "DiffComputer reports trim whitespace changes" {
    const allocator = std.testing.allocator;
    const original = [_][]const u8{"a  "};
    const modified = [_][]const u8{"a"};
    var result = try runDiffComputer(allocator, &original, &modified, default_opts);
    defer result.deinit();

    try std.testing.expect(result.changes.items.len >= 1);
    const change = result.changes.items[0];
    try std.testing.expectEqual(@as(usize, 1), change.originalStartLineNumber);
    const char_changes = change.charChanges.?;
    try std.testing.expectEqual(@as(usize, 1), char_changes.len);
    // The trailing whitespace is reported as a character change.
    try std.testing.expectEqual(@as(usize, 2), char_changes[0].originalStartColumn);
    try std.testing.expectEqual(@as(usize, 4), char_changes[0].originalEndColumn);
}

test "DiffComputer empty documents" {
    const allocator = std.testing.allocator;

    const empty = [_][]const u8{""};
    var both_empty = try runDiffComputer(allocator, &empty, &empty, default_opts);
    defer both_empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), both_empty.changes.items.len);

    const content = [_][]const u8{ "a", "b" };
    var insert = try runDiffComputer(allocator, &empty, &content, default_opts);
    defer insert.deinit();
    try std.testing.expectEqual(@as(usize, 1), insert.changes.items.len);
    try std.testing.expectEqual(@as(usize, 1), insert.changes.items[0].originalStartLineNumber);
    try std.testing.expectEqual(@as(usize, 1), insert.changes.items[0].originalEndLineNumber);
    try std.testing.expectEqual(@as(usize, 2), insert.changes.items[0].modifiedEndLineNumber);
}

test "LegacyLinesDiffComputer produces line range mappings" {
    const allocator = std.testing.allocator;
    const original = [_][]const u8{ "a", "b", "c", "d" };
    const modified = [_][]const u8{ "a", "b", "x", "c", "d" };

    var computer = LegacyLinesDiffComputer{};
    const interface = computer.asLinesDiffComputer();
    var result = try interface.computeDiff(allocator, &original, &modified, .{
        .ignoreTrimWhitespace = false,
        .io = std.testing.io,
        .maxComputationTimeMs = 0,
        .computeMoves = false,
    });
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.changes.len);
    const change = result.changes[0];
    try std.testing.expectEqual(@as(usize, 3), change.original.startLineNumber);
    try std.testing.expectEqual(@as(usize, 3), change.original.endLineNumberExclusive);
    try std.testing.expectEqual(@as(usize, 3), change.modified.startLineNumber);
    try std.testing.expectEqual(@as(usize, 4), change.modified.endLineNumberExclusive);
    // A whole line was inserted, so there are no character changes.
    try std.testing.expectEqual(@as(?[]const RangeMapping, null), change.inner_changes);
    try std.testing.expect(!result.hit_timeout);
}

test "LegacyLinesDiffComputer computes inner changes for modified lines" {
    const allocator = std.testing.allocator;
    const original = [_][]const u8{ "a", "b", "c", "d" };
    const modified = [_][]const u8{ "a", "b2", "c", "d" };

    var computer = LegacyLinesDiffComputer{};
    const interface = computer.asLinesDiffComputer();
    var result = try interface.computeDiff(allocator, &original, &modified, .{
        .ignoreTrimWhitespace = false,
        .io = std.testing.io,
        .maxComputationTimeMs = 0,
        .computeMoves = false,
    });
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.changes.len);
    const change = result.changes[0];
    try std.testing.expectEqual(@as(usize, 2), change.original.startLineNumber);
    try std.testing.expectEqual(@as(usize, 3), change.original.endLineNumberExclusive);
    const inner = change.inner_changes.?;
    try std.testing.expectEqual(@as(usize, 1), inner.len);
    try std.testing.expectEqual(@as(usize, 2), inner[0].originalRange.startLineNumber);
    try std.testing.expectEqual(@as(usize, 2), inner[0].modifiedRange.startLineNumber);
    // "b" -> "b2" appends a character at column 2.
    try std.testing.expectEqual(@as(usize, 2), inner[0].originalRange.startColumn);
    try std.testing.expectEqual(@as(usize, 3), inner[0].modifiedRange.endColumn);
}

test "LegacyLinesDiffComputer joins touching diffs" {
    const allocator = std.testing.allocator;
    const original = [_][]const u8{ "a", "b", "c" };
    const modified = [_][]const u8{ "x", "b", "y" };

    var computer = LegacyLinesDiffComputer{};
    const interface = computer.asLinesDiffComputer();
    var result = try interface.computeDiff(allocator, &original, &modified, .{
        .ignoreTrimWhitespace = false,
        .io = std.testing.io,
        .maxComputationTimeMs = 0,
        .computeMoves = false,
    });
    defer result.deinit();

    // The two changed regions are separated by an unchanged line, so they stay
    // separate.
    try std.testing.expectEqual(@as(usize, 2), result.changes.len);
}

test "DiffComputer merges consecutive trim whitespace runs accurately" {
    const allocator = std.testing.allocator;
    const original = [_][]const u8{ "  a", "  b", "  c", "d", "  e" };
    const modified = [_][]const u8{ "    a  ", "    b", "    c  ", "x", "    e" };
    var result = try runDiffComputer(allocator, &original, &modified, default_opts);
    defer result.deinit();

    // Lines 1-3 merge into one whitespace run, line 4 is a content change,
    // line 5 is a separate whitespace change merged onto line 4.
    try std.testing.expectEqual(@as(usize, 2), result.changes.items.len);
    try std.testing.expectEqual(@as(usize, 1), result.changes.items[0].originalStartLineNumber);
    try std.testing.expectEqual(@as(usize, 3), result.changes.items[0].originalEndLineNumber);
    // Line 1: lead + trail (2), Line 2: lead (1), Line 3: lead + trail (2) => 5 charChanges
    try std.testing.expectEqual(@as(usize, 5), result.changes.items[0].charChanges.?.len);
    // Line 4 content change + Line 5 leading whitespace change merged into lines 4-5
    try std.testing.expectEqual(@as(usize, 4), result.changes.items[1].originalStartLineNumber);
    try std.testing.expectEqual(@as(usize, 5), result.changes.items[1].originalEndLineNumber);
    try std.testing.expectEqual(@as(usize, 2), result.changes.items[1].charChanges.?.len);
}
