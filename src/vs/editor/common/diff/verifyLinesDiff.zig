// Port of `src/vs/editor/common/diff/verifyLinesDiff.ts`.
//
// Zig allocation adaptation: streams the applied edits directly against
// `modified_lines` without materializing intermediate `TextEdit`s or full
// document strings, preserving exact upstream validation semantics (ordered
// non-overlapping ranges, identical byte stream or trimmed line equality).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Position = @import("../core/position.zig").Position;
const Range = @import("../core/range.zig").Range;
const LinesDiff = @import("linesDiffComputer.zig").LinesDiff;
const DetailedLineRangeMapping = @import("rangeMapping.zig").DetailedLineRangeMapping;

/// Whether a diff is correct: applying its inner changes to the original
/// reproduces the modified text. `unverified` if the diff has changes without
/// inner changes, which cannot be checked.
pub const LinesDiffValidity = enum {
    valid,
    invalid,
    unverified,
};

/// Checks that applying the inner changes of `diff` to the original reproduces
/// the modified text. When trim whitespace is ignored, lines only need to
/// agree after trimming.
pub fn verifyLinesDiff(
    allocator: Allocator,
    diff: LinesDiff,
    original_lines: []const []const u8,
    modified_lines: []const []const u8,
    ignore_trim_whitespace: bool,
) LinesDiffValidity {
    for (diff.changes) |change| {
        if (change.inner_changes == null) {
            return .unverified;
        }
    }

    return verifyInner(allocator, diff, original_lines, modified_lines, ignore_trim_whitespace) catch .invalid;
}

const ExactVerifier = struct {
    modified_lines: []const []const u8,
    line_idx: usize = 0,
    col: usize = 0,
    /// When `modified_lines.len > 0`, after consuming the final byte of line `i`,
    /// if `i + 1 < modified_lines.len` the next expected byte is `'\n'`.
    expect_newline: bool = false,

    fn consume(self: *ExactVerifier, bytes: []const u8) bool {
        if (bytes.len == 0) return true;
        if (self.modified_lines.len == 0) return false;

        var offset: usize = 0;
        while (offset < bytes.len) {
            if (self.expect_newline) {
                if (bytes[offset] != '\n') return false;
                offset += 1;
                self.expect_newline = false;
                self.line_idx += 1;
                self.col = 0;
                continue;
            }
            if (self.line_idx >= self.modified_lines.len) return false;
            const target = self.modified_lines[self.line_idx];
            const rem_target = target.len - self.col;
            if (rem_target == 0) {
                if (self.line_idx + 1 < self.modified_lines.len) {
                    self.expect_newline = true;
                    continue;
                }
                return false;
            }
            const chunk = @min(rem_target, bytes.len - offset);
            if (!std.mem.eql(u8, bytes[offset .. offset + chunk], target[self.col .. self.col + chunk])) {
                return false;
            }
            offset += chunk;
            self.col += chunk;
            if (self.col == target.len and self.line_idx + 1 < self.modified_lines.len) {
                self.expect_newline = true;
            }
        }
        return true;
    }

    fn consumeFullLine(self: *ExactVerifier, line: []const u8) bool {
        if (!self.expect_newline and self.col == 0 and self.line_idx < self.modified_lines.len) {
            const target = self.modified_lines[self.line_idx];
            if (!std.mem.eql(u8, line, target)) return false;
            self.col = target.len;
            if (self.line_idx + 1 < self.modified_lines.len) {
                self.expect_newline = true;
            }
            return true;
        }
        return self.consume(line);
    }

    fn consumeNewline(self: *ExactVerifier) bool {
        if (self.modified_lines.len == 0) return false;
        if (!self.expect_newline) {
            if (self.line_idx >= self.modified_lines.len) return false;
            if (self.col == self.modified_lines[self.line_idx].len and self.line_idx + 1 < self.modified_lines.len) {
                self.line_idx += 1;
                self.col = 0;
                return true;
            }
            return false;
        }
        self.expect_newline = false;
        self.line_idx += 1;
        self.col = 0;
        return true;
    }

    fn isFinished(self: *const ExactVerifier) bool {
        if (self.modified_lines.len == 0) return true;
        return !self.expect_newline and
            self.line_idx + 1 == self.modified_lines.len and
            self.col == self.modified_lines[self.line_idx].len;
    }
};

const TrimVerifier = struct {
    allocator: Allocator,
    modified_lines: []const []const u8,
    line_idx: usize = 0,
    stack_buf: [4096]u8 = undefined,
    stack_len: usize = 0,
    heap_buf: std.ArrayList(u8) = .empty,
    using_heap: bool = false,
    pending_cr: bool = false,

    fn deinit(self: *TrimVerifier) void {
        self.heap_buf.deinit(self.allocator);
    }

    fn appendBytes(self: *TrimVerifier, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        if (!self.using_heap) {
            if (self.stack_len + bytes.len <= self.stack_buf.len) {
                @memcpy(self.stack_buf[self.stack_len .. self.stack_len + bytes.len], bytes);
                self.stack_len += bytes.len;
                return;
            }
            try self.heap_buf.ensureTotalCapacity(self.allocator, self.stack_len + bytes.len);
            self.heap_buf.appendSliceAssumeCapacity(self.stack_buf[0..self.stack_len]);
            self.using_heap = true;
        }
        try self.heap_buf.appendSlice(self.allocator, bytes);
    }

    fn currentLineSlice(self: *const TrimVerifier) []const u8 {
        return if (self.using_heap) self.heap_buf.items else self.stack_buf[0..self.stack_len];
    }

    fn resetLine(self: *TrimVerifier) void {
        self.stack_len = 0;
        self.heap_buf.clearRetainingCapacity();
        self.using_heap = false;
    }

    fn flushLine(self: *TrimVerifier) bool {
        if (self.line_idx >= self.modified_lines.len) return false;
        const actual = std.mem.trim(u8, self.currentLineSlice(), " \t\r\n");
        const expected = std.mem.trim(u8, self.modified_lines[self.line_idx], " \t\r\n");
        self.line_idx += 1;
        self.resetLine();
        return std.mem.eql(u8, actual, expected);
    }

    fn consume(self: *TrimVerifier, bytes: []const u8) !bool {
        var i: usize = 0;
        if (self.pending_cr) {
            self.pending_cr = false;
            if (!self.flushLine()) return false;
            if (bytes.len > 0 and bytes[0] == '\n') {
                i = 1;
            }
        }
        var seg_start = i;
        while (i < bytes.len) : (i += 1) {
            const b = bytes[i];
            if (b == '\n' or b == '\r') {
                if (i > seg_start) {
                    try self.appendBytes(bytes[seg_start..i]);
                }
                if (b == '\r') {
                    if (i + 1 < bytes.len) {
                        if (!self.flushLine()) return false;
                        if (bytes[i + 1] == '\n') i += 1;
                    } else {
                        self.pending_cr = true;
                    }
                } else {
                    if (!self.flushLine()) return false;
                }
                seg_start = i + 1;
            }
        }
        if (seg_start < bytes.len) {
            try self.appendBytes(bytes[seg_start..]);
        }
        return true;
    }

    /// Fast path when emitting an entire line from `lines[idx]` with no buffered prefix.
    fn consumeFullLine(self: *TrimVerifier, line: []const u8) !bool {
        if (!self.pending_cr and self.stack_len == 0 and !self.using_heap and std.mem.indexOfAny(u8, line, "\r\n") == null) {
            if (self.line_idx >= self.modified_lines.len) return false;
            const actual = std.mem.trim(u8, line, " \t\r\n");
            const expected = std.mem.trim(u8, self.modified_lines[self.line_idx], " \t\r\n");
            if (!std.mem.eql(u8, actual, expected)) return false;
            self.line_idx += 1;
            return true;
        }
        return self.consume(line);
    }

    fn consumeNewline(self: *TrimVerifier) !bool {
        if (self.pending_cr) {
            self.pending_cr = false;
            return self.flushLine();
        }
        return self.flushLine();
    }

    fn finish(self: *TrimVerifier) bool {
        if (self.pending_cr) {
            self.pending_cr = false;
            if (!self.flushLine()) return false;
        }
        if (!self.flushLine()) return false;
        return self.line_idx == self.modified_lines.len;
    }
};

fn emitRangeExact(verifier: *ExactVerifier, lines: []const []const u8, r: Range) bool {
    const line_count = lines.len;
    if (line_count == 0) return true;

    const start_line = @min(@max(r.startLineNumber, 1), line_count);
    const end_line = @min(@max(r.endLineNumber, start_line), line_count);

    if (start_line == end_line) {
        const line = lines[start_line - 1];
        const start_col = @min(@max(r.startColumn, 1), line.len + 1);
        const end_col = @min(@max(r.endColumn, start_col), line.len + 1);
        return verifier.consume(line[start_col - 1 .. end_col - 1]);
    }

    const first_line = lines[start_line - 1];
    const first_start = @min(@max(r.startColumn, 1), first_line.len + 1);
    if (!verifier.consume(first_line[first_start - 1 ..])) return false;

    var line_number = start_line + 1;
    while (line_number < end_line) : (line_number += 1) {
        if (!verifier.consumeNewline()) return false;
        if (!verifier.consumeFullLine(lines[line_number - 1])) return false;
    }

    if (!verifier.consumeNewline()) return false;
    const last_line = lines[end_line - 1];
    const last_end = @min(@max(r.endColumn, 1), last_line.len + 1);
    return verifier.consume(last_line[0 .. last_end - 1]);
}

fn emitRangeTrim(verifier: *TrimVerifier, lines: []const []const u8, r: Range) !bool {
    const line_count = lines.len;
    if (line_count == 0) return true;

    const start_line = @min(@max(r.startLineNumber, 1), line_count);
    const end_line = @min(@max(r.endLineNumber, start_line), line_count);

    if (start_line == end_line) {
        const line = lines[start_line - 1];
        const start_col = @min(@max(r.startColumn, 1), line.len + 1);
        const end_col = @min(@max(r.endColumn, start_col), line.len + 1);
        return verifier.consume(line[start_col - 1 .. end_col - 1]);
    }

    const first_line = lines[start_line - 1];
    const first_start = @min(@max(r.startColumn, 1), first_line.len + 1);
    if (!try verifier.consume(first_line[first_start - 1 ..])) return false;
    if (!try verifier.consumeNewline()) return false;

    var line_number = start_line + 1;
    while (line_number < end_line) : (line_number += 1) {
        const mid = lines[line_number - 1];
        if (!verifier.pending_cr and verifier.stack_len == 0 and !verifier.using_heap and std.mem.indexOfAny(u8, mid, "\r\n") == null) {
            if (verifier.line_idx >= verifier.modified_lines.len) return false;
            const actual = std.mem.trim(u8, mid, " \t\r\n");
            const expected = std.mem.trim(u8, verifier.modified_lines[verifier.line_idx], " \t\r\n");
            if (!std.mem.eql(u8, actual, expected)) return false;
            verifier.line_idx += 1;
        } else {
            if (!try verifier.consume(mid)) return false;
            if (!try verifier.consumeNewline()) return false;
        }
    }

    const last_line = lines[end_line - 1];
    const last_end = @min(@max(r.endColumn, 1), last_line.len + 1);
    return verifier.consume(last_line[0 .. last_end - 1]);
}

fn rangeFromPositions(start: Position, end: Position) Range {
    if (start.lineNumber == end.lineNumber and start.column == std.math.maxInt(usize)) {
        return Range.init(end.lineNumber, end.column, end.lineNumber, end.column);
    }
    return Range.init(start.lineNumber, start.column, end.lineNumber, end.column);
}

fn endPositionExclusive(lines: []const []const u8) Position {
    if (lines.len == 0) return Position.init(1, 1);
    return Position.init(lines.len, lines[lines.len - 1].len + 1);
}

fn verifyInner(
    allocator: Allocator,
    diff: LinesDiff,
    original_lines: []const []const u8,
    modified_lines: []const []const u8,
    ignore_trim_whitespace: bool,
) !LinesDiffValidity {
    // Validate ordering of all inner changes (matches `TextEdit.create`).
    var previous_end: ?Position = null;
    for (diff.changes) |change| {
        const inner = change.inner_changes.?;
        for (inner) |mapping| {
            const edit_start = mapping.originalRange.getStartPosition();
            if (previous_end) |end| {
                if (!end.isBeforeOrEqual(edit_start)) {
                    return .invalid;
                }
            }
            previous_end = mapping.originalRange.getEndPosition();
        }
    }

    const orig_end_pos = endPositionExclusive(original_lines);

    if (!ignore_trim_whitespace) {
        var verifier = ExactVerifier{ .modified_lines = modified_lines };
        var last_edit_end = Position.init(1, 1);
        for (diff.changes) |change| {
            for (change.inner_changes.?) |mapping| {
                const edit_start = mapping.originalRange.getStartPosition();
                const gap = rangeFromPositions(last_edit_end, edit_start);
                if (!gap.isEmpty()) {
                    if (!emitRangeExact(&verifier, original_lines, gap)) return .invalid;
                }
                if (!emitRangeExact(&verifier, modified_lines, mapping.modifiedRange)) return .invalid;
                last_edit_end = mapping.originalRange.getEndPosition();
            }
        }
        const tail = rangeFromPositions(last_edit_end, orig_end_pos);
        if (!tail.isEmpty()) {
            if (!emitRangeExact(&verifier, original_lines, tail)) return .invalid;
        }
        return if (verifier.isFinished()) .valid else .invalid;
    }

    var verifier = TrimVerifier{
        .allocator = allocator,
        .modified_lines = modified_lines,
    };
    defer verifier.deinit();

    var last_edit_end = Position.init(1, 1);
    for (diff.changes) |change| {
        for (change.inner_changes.?) |mapping| {
            const edit_start = mapping.originalRange.getStartPosition();
            const gap = rangeFromPositions(last_edit_end, edit_start);
            if (!gap.isEmpty()) {
                if (!try emitRangeTrim(&verifier, original_lines, gap)) return .invalid;
            }
            if (!try emitRangeTrim(&verifier, modified_lines, mapping.modifiedRange)) return .invalid;
            last_edit_end = mapping.originalRange.getEndPosition();
        }
    }
    const tail = rangeFromPositions(last_edit_end, orig_end_pos);
    if (!tail.isEmpty()) {
        if (!try emitRangeTrim(&verifier, original_lines, tail)) return .invalid;
    }
    return if (verifier.finish()) .valid else .invalid;
}

test "verifyLinesDiff: valid, invalid and unverified" {
    const allocator = std.testing.allocator;
    const LineRange = @import("../core/ranges/lineRange.zig").LineRange;
    const RangeMapping = @import("rangeMapping.zig").RangeMapping;

    const original = [_][]const u8{ "a", "b" };
    const modified = [_][]const u8{ "a", "c" };

    const inner = try allocator.alloc(RangeMapping, 1);
    defer allocator.free(inner);
    inner[0] = RangeMapping.init(Range.init(2, 1, 2, 2), Range.init(2, 1, 2, 2));

    const changes = try allocator.alloc(DetailedLineRangeMapping, 1);
    defer allocator.free(changes);
    changes[0] = DetailedLineRangeMapping.init(LineRange.init(2, 3), LineRange.init(2, 3), inner);

    const valid_diff = LinesDiff.init(allocator, changes, &.{}, false);
    try std.testing.expectEqual(LinesDiffValidity.valid, verifyLinesDiff(allocator, valid_diff, &original, &modified, false));

    const invalid_inner = try allocator.alloc(RangeMapping, 1);
    defer allocator.free(invalid_inner);
    invalid_inner[0] = RangeMapping.init(Range.init(2, 1, 2, 2), Range.init(2, 2, 2, 2));
    const invalid_changes = try allocator.alloc(DetailedLineRangeMapping, 1);
    defer allocator.free(invalid_changes);
    invalid_changes[0] = DetailedLineRangeMapping.init(LineRange.init(2, 3), LineRange.init(2, 3), invalid_inner);
    const invalid_diff = LinesDiff.init(allocator, invalid_changes, &.{}, false);
    try std.testing.expectEqual(LinesDiffValidity.invalid, verifyLinesDiff(allocator, invalid_diff, &original, &modified, false));

    const unverified_changes = try allocator.alloc(DetailedLineRangeMapping, 1);
    defer allocator.free(unverified_changes);
    unverified_changes[0] = DetailedLineRangeMapping.init(LineRange.init(2, 3), LineRange.init(2, 3), null);
    const unverified_diff = LinesDiff.init(allocator, unverified_changes, &.{}, false);
    try std.testing.expectEqual(LinesDiffValidity.unverified, verifyLinesDiff(allocator, unverified_diff, &original, &modified, false));
}

test "verifyLinesDiff: ignoreTrimWhitespace, multiline edits, and out-of-order ranges" {
    const allocator = std.testing.allocator;
    const LineRange = @import("../core/ranges/lineRange.zig").LineRange;
    const RangeMapping = @import("rangeMapping.zig").RangeMapping;
    const DefaultLinesDiffComputer = @import("defaultLinesDiffComputer/defaultLinesDiffComputer.zig").DefaultLinesDiffComputer;

    const original = [_][]const u8{
        "  alpha  ",
        "beta one",
        "gamma",
        "  delta",
        "epsilon",
    };
    const modified = [_][]const u8{
        "alpha",
        "beta two",
        "inserted line",
        "gamma",
        "delta   ",
        "epsilon",
    };

    const computer = DefaultLinesDiffComputer.init();
    var diff_ignore = try computer.computeDiff(allocator, &original, &modified, .{
        .io = std.testing.io,
        .ignoreTrimWhitespace = true,
        .maxComputationTimeMs = 0,
        .computeMoves = false,
    });
    defer diff_ignore.deinit();
    try std.testing.expectEqual(LinesDiffValidity.valid, verifyLinesDiff(allocator, diff_ignore, &original, &modified, true));
    try std.testing.expectEqual(LinesDiffValidity.invalid, verifyLinesDiff(allocator, diff_ignore, &original, &modified, false));

    var diff_exact = try computer.computeDiff(allocator, &original, &modified, .{
        .io = std.testing.io,
        .ignoreTrimWhitespace = false,
        .maxComputationTimeMs = 0,
        .computeMoves = false,
    });
    defer diff_exact.deinit();
    try std.testing.expectEqual(LinesDiffValidity.valid, verifyLinesDiff(allocator, diff_exact, &original, &modified, false));
    try std.testing.expectEqual(LinesDiffValidity.valid, verifyLinesDiff(allocator, diff_exact, &original, &modified, true));

    // Overlapping/out-of-order inner changes must be rejected as invalid.
    const bad_inner = [_]RangeMapping{
        RangeMapping.init(Range.init(2, 1, 2, 5), Range.init(2, 1, 2, 5)),
        RangeMapping.init(Range.init(2, 3, 2, 6), Range.init(2, 3, 2, 6)),
    };
    const bad_changes = [_]DetailedLineRangeMapping{
        DetailedLineRangeMapping.init(LineRange.init(2, 3), LineRange.init(2, 3), &bad_inner),
    };
    const bad_diff = LinesDiff.init(allocator, &bad_changes, &.{}, false);
    try std.testing.expectEqual(LinesDiffValidity.invalid, verifyLinesDiff(allocator, bad_diff, &original, &modified, false));
}
