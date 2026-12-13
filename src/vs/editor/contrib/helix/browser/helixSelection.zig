// Deliberate Zig addition, not a port of an upstream file.
//
// Helix range/selection primitives shared by the native Helix engine and its
// reference-cassette tests. The behavior mirrors the subset of helix-core's
// `Range`/`Selection` that the engine needs:
//
// - grapheme boundaries (`helix-core/src/graphemes.rs`)
// - block-cursor semantics, `min_width_1`, `grapheme_aligned` and
//   `ensure_invariants` (`helix-core/src/selection.rs`)
// - `put_cursor` extend rules
// - sticky position mapping through one content-change batch
//   (`ChangeSet::update_positions` with `Assoc::BeforeSticky`/`AfterSticky`)
//
// Range positions are UTF-8 byte offsets into the whole document text.
// Line queries use the editor's one-based ordered selection endpoints so
// they can resolve a trailing line break without reading the document.

const std = @import("std");
const Allocator = std.mem.Allocator;
const grapheme = @import("../../../../base/common/graphemeBreak.zig");
const Position = @import("../../../common/core/position.zig").Position;
const Selection = @import("../../../common/core/selection.zig").Selection;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;

pub const LineRange = struct { first: usize, last: usize };

/// Line of Helix's prev_grapheme_boundary(range.to()). In model coordinates
/// only column 1 crosses a line boundary, for both LF and CRLF. Open below
/// uses this even at an empty point at EOF.
pub fn lineBeforeEnd(selection: Selection) usize {
    return if (selection.endColumn == 1 and selection.endLineNumber > 1)
        selection.endLineNumber - 1
    else
        selection.endLineNumber;
}

/// Helix Range::line_range, in one-based editor lines. An empty selection
/// stays on its own line. Selection's start/end are ordered in both directions.
pub fn lineRange(selection: Selection) LineRange {
    return .{
        .first = selection.startLineNumber,
        .last = @max(selection.startLineNumber, lineBeforeEnd(selection)),
    };
}

pub const Range = struct {
    anchor: usize,
    head: usize,

    pub fn point(anchor: usize) Range {
        return .{ .anchor = anchor, .head = anchor };
    }

    /// Helix `Range::from`: the lower end.
    pub fn from(self: Range) usize {
        return @min(self.anchor, self.head);
    }

    /// Helix `Range::to`: the higher end.
    pub fn upper(self: Range) usize {
        return @max(self.anchor, self.head);
    }

    /// Helix `Range::is_empty`.
    pub fn isEmpty(self: Range) bool {
        return self.anchor == self.head;
    }

    /// Helix `Range::direction` (`true` when forward).
    pub fn forward(self: Range) bool {
        return self.anchor <= self.head;
    }

    /// Helix `Range::cursor`: block-cursor position.
    pub fn cursor(self: Range, text: []const u8) usize {
        return if (self.head > self.anchor) prevGraphemeBoundary(text, self.head) else self.head;
    }
};

pub const Assoc = enum { before, after };

/// One content change in the coordinates of the document before the change.
pub const Change = struct {
    start: usize,
    end: usize,
    inserted_len: usize,

    pub fn lessThan(_: void, a: Change, b: Change) bool {
        return a.start < b.start;
    }
};

/// Helix `prev_grapheme_boundary`.
///
/// The UTF-8 cluster walk starts at `offset` and reads only the containing
/// cluster, matching the offset-started `GraphemeIterator` used by VS Code's
/// cursor movement/rendering. It never scans from byte 0, so a long minified
/// line costs O(cluster) and typical ASCII O(1).
pub fn prevGraphemeBoundary(text: []const u8, offset: usize) usize {
    return grapheme.prevBoundary(text, offset);
}

/// Helix `next_grapheme_boundary`.
pub fn nextGraphemeBoundary(text: []const u8, offset: usize) usize {
    return grapheme.nextBoundary(text, offset);
}

/// Whether `offset` is a grapheme boundary.
pub fn isGraphemeBoundary(text: []const u8, offset: usize) bool {
    return grapheme.isBoundary(text, offset);
}

/// Helix `ensure_grapheme_boundary_next`: keep a boundary, otherwise move to
/// the next one.
pub fn ensureGraphemeNext(text: []const u8, offset: usize) usize {
    if (isGraphemeBoundary(text, offset)) return @min(offset, text.len);
    return nextGraphemeBoundary(text, offset);
}

/// Helix `ensure_grapheme_boundary_prev`.
pub fn ensureGraphemePrev(text: []const u8, offset: usize) usize {
    if (isGraphemeBoundary(text, offset)) return @min(offset, text.len);
    return prevGraphemeBoundary(text, offset);
}

/// Helix `Range::grapheme_aligned`.
pub fn graphemeAligned(text: []const u8, range: Range) Range {
    if (range.anchor == range.head) {
        const aligned = ensureGraphemePrev(text, range.anchor);
        return Range.point(aligned);
    }
    if (range.anchor < range.head) {
        return .{
            .anchor = ensureGraphemePrev(text, range.anchor),
            .head = ensureGraphemeNext(text, range.head),
        };
    }
    return .{
        .anchor = ensureGraphemeNext(text, range.anchor),
        .head = ensureGraphemePrev(text, range.head),
    };
}

/// Helix `Range::min_width_1`: shift an empty head forward one grapheme. A
/// point at the end of the document cannot be widened.
pub fn minWidth1(text: []const u8, range: Range) Range {
    if (range.anchor != range.head) return range;
    return .{ .anchor = range.anchor, .head = nextGraphemeBoundary(text, range.head) };
}

/// Helix `Selection::ensure_invariants` for a single range.
pub fn ensureInvariants(text: []const u8, range: Range) Range {
    const clamped = Range{
        .anchor = @min(range.anchor, text.len),
        .head = @min(range.head, text.len),
    };
    return graphemeAligned(text, minWidth1(text, clamped));
}

/// Helix `Range::merge`: merge two ranges, negotiating direction.
pub fn merge(a: Range, b: Range) Range {
    if (a.anchor > a.head and b.anchor > b.head) {
        return .{ .anchor = @max(a.anchor, b.anchor), .head = @min(a.head, b.head) };
    }
    return .{ .anchor = @min(a.from(), b.from()), .head = @max(a.upper(), b.upper()) };
}

/// Helix `Range::overlaps`.
pub fn overlaps(a: Range, b: Range) bool {
    return a.from() == b.from() or (a.upper() > b.from() and b.upper() > a.from());
}

/// Helix `Range::put_cursor`: move the head to `target`, optionally extending.
pub fn putCursor(text: []const u8, range: Range, target: usize, extend: bool) Range {
    const char_idx = @min(target, text.len);
    if (!extend) return Range.point(char_idx);

    var anchor = range.anchor;
    if (range.head >= range.anchor and char_idx < range.anchor) {
        anchor = nextGraphemeBoundary(text, range.anchor);
    } else if (range.head < range.anchor and char_idx >= range.anchor) {
        anchor = prevGraphemeBoundary(text, range.anchor);
    }
    if (anchor <= char_idx) {
        return .{ .anchor = anchor, .head = nextGraphemeBoundary(text, char_idx) };
    }
    return .{ .anchor = anchor, .head = char_idx };
}

/// Map one position through a batch of non-overlapping changes. `changes`
/// must be sorted by `start` in ascending document order.
pub fn mapOffset(changes: []const Change, offset: usize, assoc: Assoc) usize {
    var shift: i64 = 0;
    for (changes) |change| {
        if (offset < change.start) break;
        if (change.start == change.end) {
            if (offset == change.start) {
                const at: i64 = @as(i64, @intCast(change.start)) + shift +
                    (if (assoc == .after) @as(i64, @intCast(change.inserted_len)) else 0);
                return @intCast(at);
            }
            shift += @intCast(change.inserted_len);
            continue;
        }
        const replaced: i64 = @intCast(change.end - change.start);
        const inserted: i64 = @intCast(change.inserted_len);
        if (offset < change.end) {
            return @intCast(@as(i64, @intCast(change.start)) + shift);
        }
        if (offset == change.end) {
            // Positions at the end of a replaced range land after the
            // replacement text; the end of a pure deletion collapses to the
            // deletion point.
            return @intCast(@as(i64, @intCast(change.start)) + shift + inserted);
        }
        shift += inserted - replaced;
    }
    return @intCast(@as(i64, @intCast(offset)) + shift);
}

/// Map a range through changes with Helix's sticky associations: a forward
/// range maps its anchor `AfterSticky` and its head `BeforeSticky`; a backward
/// range maps its head `AfterSticky` and its anchor `BeforeSticky`; a point
/// maps both ends `AfterSticky`.
pub fn mapRange(changes: []const Change, range: Range) Range {
    if (range.anchor == range.head) {
        const mapped = mapOffset(changes, range.anchor, .after);
        return Range.point(mapped);
    }
    if (range.anchor < range.head) {
        return .{
            .anchor = mapOffset(changes, range.anchor, .after),
            .head = mapOffset(changes, range.head, .before),
        };
    }
    return .{
        .anchor = mapOffset(changes, range.anchor, .before),
        .head = mapOffset(changes, range.head, .after),
    };
}

/// Precomputed prefix-shift index for mapping many offsets or ranges through
/// sorted non-overlapping `changes` in O(M + N log M) instead of O(N * M).
/// Matches `mapOffset`/`mapRange` identically for all inputs.
pub const OffsetMapper = struct {
    changes: []const Change,
    shifts: []i64,

    pub fn init(allocator: Allocator, changes: []const Change) !OffsetMapper {
        const shifts = try allocator.alloc(i64, changes.len + 1);
        var shift: i64 = 0;
        shifts[0] = 0;
        for (changes, 0..) |change, i| {
            const replaced: i64 = @intCast(change.end - change.start);
            const inserted: i64 = @intCast(change.inserted_len);
            shift += inserted - replaced;
            shifts[i + 1] = shift;
        }
        return .{ .changes = changes, .shifts = shifts };
    }

    pub fn deinit(self: *OffsetMapper, allocator: Allocator) void {
        allocator.free(self.shifts);
    }

    pub fn mapOffset(self: *const OffsetMapper, offset: usize, assoc: Assoc) usize {
        var low: usize = 0;
        var high: usize = self.changes.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.changes[mid].start < offset) {
                low = mid + 1;
            } else {
                high = mid;
            }
        }
        const first_ge = low;

        if (first_ge > 0) {
            const prev = self.changes[first_ge - 1];
            if (offset < prev.end) {
                return @intCast(@as(i64, @intCast(prev.start)) + self.shifts[first_ge - 1]);
            }
            if (offset == prev.end) {
                return @intCast(@as(i64, @intCast(prev.start)) + self.shifts[first_ge - 1] + @as(i64, @intCast(prev.inserted_len)));
            }
        }

        if (first_ge < self.changes.len) {
            const cur = self.changes[first_ge];
            if (cur.start == offset) {
                if (cur.start == cur.end) {
                    const at: i64 = @as(i64, @intCast(cur.start)) + self.shifts[first_ge] +
                        (if (assoc == .after) @as(i64, @intCast(cur.inserted_len)) else 0);
                    return @intCast(at);
                }
                return @intCast(@as(i64, @intCast(cur.start)) + self.shifts[first_ge]);
            }
        }

        return @intCast(@as(i64, @intCast(offset)) + self.shifts[first_ge]);
    }

    pub fn mapRange(self: *const OffsetMapper, range: Range) Range {
        if (range.anchor == range.head) {
            const mapped = self.mapOffset(range.anchor, .after);
            return Range.point(mapped);
        }
        if (range.anchor < range.head) {
            return .{
                .anchor = self.mapOffset(range.anchor, .after),
                .head = self.mapOffset(range.head, .before),
            };
        }
        return .{
            .anchor = self.mapOffset(range.anchor, .before),
            .head = self.mapOffset(range.head, .after),
        };
    }
};

// ---------------------------------------------------------------------------
// Position-native Helix grapheme and selection primitives
// ---------------------------------------------------------------------------
// Because LF and CRLF are always UAX #29 grapheme breaks and TextModel splits
// lines on line endings, every grapheme boundary query stays within a single
// line or steps across one line break `(line, maxCol) <-> (line + 1, 1)`.
// Operating directly on `(lineNumber, column)` avoids PieceTree offset/position
// round-trips and works identically on LF and CRLF without flattening the text.

pub fn clampPosition(model: *TextModel, pos: Position) Position {
    const line_count = model.getLineCount();
    const line = std.math.clamp(pos.lineNumber, 1, line_count);
    const max_col = model.getLineMaxColumn(line);
    return Position.init(line, std.math.clamp(pos.column, 1, max_col));
}

/// Previous grapheme boundary from a valid `Position` in `model`.
pub fn prevGraphemePosition(model: *TextModel, pos: Position) !Position {
    if (pos.column > 1) {
        if (!model.mightContainNonBasicASCII()) {
            return Position.init(pos.lineNumber, pos.column - 1);
        }
        const content = try model.getLineContent(pos.lineNumber);
        defer content.deinit();
        const local = @min(pos.column - 1, content.items.len);
        if (local > 0) {
            return Position.init(pos.lineNumber, prevGraphemeBoundary(content.items, local) + 1);
        }
    }
    if (pos.lineNumber <= 1) return Position.init(1, 1);
    return Position.init(pos.lineNumber - 1, model.getLineMaxColumn(pos.lineNumber - 1));
}

/// Next grapheme boundary from a valid `Position` in `model`.
pub fn nextGraphemePosition(model: *TextModel, pos: Position) !Position {
    const line_count = model.getLineCount();
    const line = @min(@max(pos.lineNumber, 1), line_count);
    if (!model.mightContainNonBasicASCII()) {
        const max_col = model.getLineMaxColumn(line);
        const col = @min(@max(pos.column, 1), max_col);
        if (col < max_col) return Position.init(line, col + 1);
        if (line < line_count) return Position.init(line + 1, 1);
        return Position.init(line, max_col);
    }
    const content = try model.getLineContent(line);
    defer content.deinit();
    const local = @min(pos.column -| 1, content.items.len);
    if (local < content.items.len) {
        return Position.init(line, nextGraphemeBoundary(content.items, local) + 1);
    }
    if (line < line_count) return Position.init(line + 1, 1);
    return Position.init(line, content.items.len + 1);
}

pub fn isGraphemeBoundaryPosition(model: *TextModel, pos: Position) !bool {
    if (pos.column <= 1) return true;
    if (!model.mightContainNonBasicASCII()) return true;
    const line = std.math.clamp(pos.lineNumber, 1, model.getLineCount());
    const content = try model.getLineContent(line);
    defer content.deinit();
    const local = pos.column - 1;
    if (local >= content.items.len) return true;
    return isGraphemeBoundary(content.items, local);
}

fn alignedPosition(model: *TextModel, pos: Position, next: bool) !Position {
    if (try isGraphemeBoundaryPosition(model, pos)) return pos;
    return if (next) nextGraphemePosition(model, pos) else prevGraphemePosition(model, pos);
}

/// Helix `Range::cursor` in `(lineNumber, column)` coordinates.
pub fn cursorPosition(model: *TextModel, selection: Selection) !Position {
    const anchor = selection.getSelectionStart();
    const head = selection.getPosition();
    if (Position.compare(head, anchor) > 0) return prevGraphemePosition(model, head);
    return head;
}

/// Helix `Selection::ensure_invariants` directly in `(lineNumber, column)` space.
pub fn ensureSelectionInvariants(model: *TextModel, selection: Selection) !Selection {
    const anchor = clampPosition(model, selection.getSelectionStart());
    var head = clampPosition(model, selection.getPosition());
    if (anchor.equals(head)) {
        head = try nextGraphemePosition(model, head);
    }
    if (!model.mightContainNonBasicASCII()) {
        return Selection.init(anchor.lineNumber, anchor.column, head.lineNumber, head.column);
    }
    if (anchor.equals(head)) {
        const aligned = try alignedPosition(model, anchor, false);
        return Selection.init(aligned.lineNumber, aligned.column, aligned.lineNumber, aligned.column);
    }
    const cmp = Position.compare(anchor, head);
    const aligned_anchor = try alignedPosition(model, anchor, cmp > 0);
    const aligned_head = try alignedPosition(model, head, cmp < 0);
    return Selection.init(aligned_anchor.lineNumber, aligned_anchor.column, aligned_head.lineNumber, aligned_head.column);
}

/// Helix `Range::put_cursor` directly in `(lineNumber, column)` space.
pub fn putCursorPosition(model: *TextModel, selection: Selection, target: Position, extend: bool) !Selection {
    const clamped = clampPosition(model, target);
    if (!extend) return Selection.init(clamped.lineNumber, clamped.column, clamped.lineNumber, clamped.column);
    var anchor = clampPosition(model, selection.getSelectionStart());
    const head = clampPosition(model, selection.getPosition());
    if (Position.compare(head, anchor) >= 0 and Position.compare(clamped, anchor) < 0) {
        anchor = try nextGraphemePosition(model, anchor);
    } else if (Position.compare(head, anchor) < 0 and Position.compare(clamped, anchor) >= 0) {
        anchor = try prevGraphemePosition(model, anchor);
    }
    if (Position.compare(anchor, clamped) <= 0) {
        const next_head = try nextGraphemePosition(model, clamped);
        return Selection.init(anchor.lineNumber, anchor.column, next_head.lineNumber, next_head.column);
    }
    return Selection.init(anchor.lineNumber, anchor.column, clamped.lineNumber, clamped.column);
}

/// Helix `Range::overlaps` on `Selection` endpoints without offset conversion.
pub fn selectionOverlaps(a: Selection, b: Selection) bool {
    const a_from = a.getStartPosition();
    const a_to = a.getEndPosition();
    const b_from = b.getStartPosition();
    const b_to = b.getEndPosition();
    return a_from.equals(b_from) or (Position.compare(a_to, b_from) > 0 and Position.compare(b_to, a_from) > 0);
}

/// Helix `Range::merge` on `Selection` endpoints without offset conversion.
pub fn selectionMerge(a: Selection, b: Selection) Selection {
    const a_rtl = Position.compare(a.getSelectionStart(), a.getPosition()) > 0;
    const b_rtl = Position.compare(b.getSelectionStart(), b.getPosition()) > 0;
    const a_from = a.getStartPosition();
    const b_from = b.getStartPosition();
    const a_to = a.getEndPosition();
    const b_to = b.getEndPosition();
    const min_from = if (Position.compare(a_from, b_from) <= 0) a_from else b_from;
    const max_to = if (Position.compare(a_to, b_to) >= 0) a_to else b_to;
    if (a_rtl and b_rtl) {
        return Selection.init(max_to.lineNumber, max_to.column, min_from.lineNumber, min_from.column);
    }
    return Selection.init(min_from.lineNumber, min_from.column, max_to.lineNumber, max_to.column);
}

test "grapheme boundaries walk ASCII, multibyte and combining text" {
    const ascii = "abc\n";
    try std.testing.expectEqual(@as(usize, 0), prevGraphemeBoundary(ascii, 0));
    try std.testing.expectEqual(@as(usize, 1), prevGraphemeBoundary(ascii, 2));
    try std.testing.expectEqual(@as(usize, 3), prevGraphemeBoundary(ascii, 4));
    try std.testing.expectEqual(@as(usize, 4), nextGraphemeBoundary(ascii, 3));
    try std.testing.expectEqual(@as(usize, 4), nextGraphemeBoundary(ascii, 4));

    const wide = "a\u{0301}b"; // "á" (a + combining acute) then b
    try std.testing.expectEqual(@as(usize, 0), prevGraphemeBoundary(wide, 3));
    try std.testing.expectEqual(@as(usize, 3), nextGraphemeBoundary(wide, 0));
}

test "Range cursor uses the previous grapheme of a forward head" {
    const text = "one two\n";
    try std.testing.expectEqual(@as(usize, 3), (Range{ .anchor = 0, .head = 4 }).cursor(text));
    try std.testing.expectEqual(@as(usize, 1), (Range{ .anchor = 2, .head = 1 }).cursor(text));
    try std.testing.expectEqual(@as(usize, 2), (Range{ .anchor = 2, .head = 2 }).cursor(text));
}

test "min_width_1 widens an interior point but not end of document" {
    const text = "abc\n";
    try std.testing.expectEqual(Range{ .anchor = 1, .head = 2 }, minWidth1(text, Range.point(1)));
    try std.testing.expectEqual(Range{ .anchor = 3, .head = 4 }, minWidth1(text, Range.point(3)));
    try std.testing.expectEqual(Range{ .anchor = 4, .head = 4 }, minWidth1(text, Range.point(4)));
}

test "ensure_invariants aligns and widens" {
    const text = "one two\n";
    try std.testing.expectEqual(Range{ .anchor = 0, .head = 1 }, ensureInvariants(text, Range{ .anchor = 0, .head = 1 }));
    try std.testing.expectEqual(Range{ .anchor = 0, .head = 1 }, ensureInvariants(text, Range.point(0)));
    try std.testing.expectEqual(Range{ .anchor = 1, .head = 0 }, ensureInvariants(text, Range{ .anchor = 1, .head = 0 }));
    try std.testing.expectEqual(Range{ .anchor = 8, .head = 8 }, ensureInvariants(text, Range.point(8)));
}

test "put_cursor builds Helix extension ranges" {
    const text = "one two\n";
    // Non-extend collapses to a point.
    try std.testing.expectEqual(Range.point(4), putCursor(text, Range{ .anchor = 0, .head = 1 }, 4, false));
    // Forward extension from a one-grapheme selection.
    try std.testing.expectEqual(Range{ .anchor = 0, .head = 5 }, putCursor(text, Range{ .anchor = 0, .head = 1 }, 4, true));
    // Forward extension keeps the anchor and extends the head one grapheme.
    try std.testing.expectEqual(Range{ .anchor = 0, .head = 4 }, putCursor(text, Range{ .anchor = 0, .head = 1 }, 3, true));
}

test "mapOffset keeps insert points sticky" {
    const insert = [_]Change{.{ .start = 3, .end = 3, .inserted_len = 2 }};
    try std.testing.expectEqual(@as(usize, 3), mapOffset(&insert, 3, .before));
    try std.testing.expectEqual(@as(usize, 5), mapOffset(&insert, 3, .after));
    try std.testing.expectEqual(@as(usize, 2), mapOffset(&insert, 2, .after));
    try std.testing.expectEqual(@as(usize, 7), mapOffset(&insert, 5, .after));

    const replace = [_]Change{.{ .start = 0, .end = 1, .inserted_len = 1 }};
    // A sticky position at the start of a replacement stays before the new
    // text; the end of the replaced range lands after it.
    try std.testing.expectEqual(@as(usize, 0), mapOffset(&replace, 0, .after));
    try std.testing.expectEqual(@as(usize, 0), mapOffset(&replace, 0, .before));
    try std.testing.expectEqual(@as(usize, 1), mapOffset(&replace, 1, .before));
    try std.testing.expectEqual(@as(usize, 1), mapOffset(&replace, 1, .after));
    try std.testing.expectEqual(@as(usize, 2), mapOffset(&replace, 2, .before));

    // The end of a pure deletion collapses to the deletion point.
    const deletion = [_]Change{.{ .start = 0, .end = 1, .inserted_len = 0 }};
    try std.testing.expectEqual(@as(usize, 0), mapOffset(&deletion, 0, .after));
    try std.testing.expectEqual(@as(usize, 0), mapOffset(&deletion, 1, .before));
    try std.testing.expectEqual(@as(usize, 1), mapOffset(&deletion, 2, .before));
}

test "mapRange preserves direction and sticky ends" {
    // Helix append typing: selection [0,2), insert one char at 1.
    const insert = [_]Change{.{ .start = 1, .end = 1, .inserted_len = 1 }};
    try std.testing.expectEqual(Range{ .anchor = 0, .head = 3 }, mapRange(&insert, Range{ .anchor = 0, .head = 2 }));
    // Helix insert typing: backward selection (anchor 1, head 0), insert at 0.
    const insert_at_zero = [_]Change{.{ .start = 0, .end = 0, .inserted_len = 1 }};
    try std.testing.expectEqual(Range{ .anchor = 2, .head = 1 }, mapRange(&insert_at_zero, Range{ .anchor = 1, .head = 0 }));
}

// Read-only model-backed equivalents of the slice operations above. LF is a
// grapheme break, so only the affected line needs grapheme segmentation.
// CRLF models use the existing normalized flat-text semantics in TextReader.
const TextReader = @import("../../modal/common/textReader.zig").TextReader;

pub fn readerPrevBoundary(text: *TextReader, offset: usize) !usize {
    if (offset == 0) return 0;
    const bound = @min(offset, text.len);
    if (bound == 0) return 0;
    const line = try text.lineAt(bound - 1);
    const local = bound - line.start;
    if (local > line.bytes.len) return bound - 1; // LF
    return line.start + prevGraphemeBoundary(line.bytes, local);
}

pub fn readerNextBoundary(text: *TextReader, offset: usize) !usize {
    if (offset >= text.len) return text.len;
    const line = try text.lineAt(offset);
    const local = offset - line.start;
    if (local == line.bytes.len) return offset + 1; // LF
    return line.start + nextGraphemeBoundary(line.bytes, local);
}

fn readerIsBoundary(text: *TextReader, offset: usize) !bool {
    if (offset == 0 or offset >= text.len) return true;
    const line = try text.lineAt(offset);
    return isGraphemeBoundary(line.bytes, offset - line.start);
}

fn readerAligned(text: *TextReader, offset: usize, next: bool) !usize {
    if (try readerIsBoundary(text, offset)) return @min(offset, text.len);
    return if (next) readerNextBoundary(text, offset) else readerPrevBoundary(text, offset);
}

pub fn readerCursor(text: *TextReader, range: Range) !usize {
    return if (range.head > range.anchor) readerPrevBoundary(text, range.head) else range.head;
}

pub fn ensureReaderInvariants(text: *TextReader, range: Range) !Range {
    const anchor = @min(range.anchor, text.len);
    var head = @min(range.head, text.len);
    if (anchor == head) head = try readerNextBoundary(text, head);
    if (anchor == head) return Range.point(try readerAligned(text, anchor, false));
    return .{
        .anchor = try readerAligned(text, anchor, anchor > head),
        .head = try readerAligned(text, head, anchor < head),
    };
}

pub fn readerPutCursor(text: *TextReader, range: Range, target: usize, extend: bool) !Range {
    const char_idx = @min(target, text.len);
    if (!extend) return Range.point(char_idx);
    var anchor = range.anchor;
    if (range.head >= range.anchor and char_idx < range.anchor) {
        anchor = try readerNextBoundary(text, range.anchor);
    } else if (range.head < range.anchor and char_idx >= range.anchor) {
        anchor = try readerPrevBoundary(text, range.anchor);
    }
    return .{ .anchor = anchor, .head = if (anchor <= char_idx) try readerNextBoundary(text, char_idx) else char_idx };
}

test "OffsetMapper matches linear mapOffset and mapRange across edge cases" {
    const allocator = std.testing.allocator;
    const cases = [_][]const Change{
        &.{},
        &.{.{ .start = 3, .end = 3, .inserted_len = 2 }},
        &.{.{ .start = 0, .end = 1, .inserted_len = 1 }},
        &.{.{ .start = 0, .end = 1, .inserted_len = 0 }},
        &.{
            .{ .start = 0, .end = 2, .inserted_len = 1 },
            .{ .start = 2, .end = 2, .inserted_len = 3 },
            .{ .start = 5, .end = 8, .inserted_len = 0 },
            .{ .start = 10, .end = 10, .inserted_len = 4 },
            .{ .start = 12, .end = 15, .inserted_len = 7 },
        },
        &.{
            .{ .start = 2, .end = 2, .inserted_len = 3 },
            .{ .start = 2, .end = 4, .inserted_len = 0 },
        },
    };
    for (cases) |changes| {
        var mapper = try OffsetMapper.init(allocator, changes);
        defer mapper.deinit(allocator);
        for (0..20) |offset| {
            try std.testing.expectEqual(mapOffset(changes, offset, .before), mapper.mapOffset(offset, .before));
            try std.testing.expectEqual(mapOffset(changes, offset, .after), mapper.mapOffset(offset, .after));
        }
        for (0..18) |anchor| {
            for (0..18) |head| {
                const r = Range{ .anchor = anchor, .head = head };
                try std.testing.expectEqual(mapRange(changes, r), mapper.mapRange(r));
            }
        }
    }
}

test "Position-native grapheme primitives match offset primitives on LF, CRLF, and UTF-8" {
    const allocator = std.testing.allocator;
    const test_support = @import("../../../test/common/port/testSupport.zig");
    const texts = [_][]const u8{
        "",
        "abc\n",
        "abc\r\ndef\r\n",
        "a\u{0301}b\n\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}x\r\n",
    };
    for (texts) |raw| {
        var tm = try test_support.TestModel.init(allocator, raw, "plaintext");
        defer tm.deinit();
        const model = tm.model;
        var native = try model.getValue(null, false);
        defer native.deinit();
        const bytes = native.items;

        var line: usize = 1;
        while (line <= model.getLineCount()) : (line += 1) {
            const max_col = model.getLineMaxColumn(line);
            var col: usize = 1;
            while (col <= max_col) : (col += 1) {
                const pos = Position.init(line, col);
                const off = model.getOffsetAt(pos);
                try std.testing.expectEqual(
                    isGraphemeBoundary(bytes, off),
                    try isGraphemeBoundaryPosition(model, pos),
                );
                try std.testing.expectEqual(
                    model.getPositionAt(prevGraphemeBoundary(bytes, off)),
                    try prevGraphemePosition(model, pos),
                );
                try std.testing.expectEqual(
                    model.getPositionAt(nextGraphemeBoundary(bytes, off)),
                    try nextGraphemePosition(model, pos),
                );
                const ensured_off = ensureInvariants(bytes, Range.point(off));
                const expected_sel = Selection.init(
                    model.getPositionAt(ensured_off.anchor).lineNumber,
                    model.getPositionAt(ensured_off.anchor).column,
                    model.getPositionAt(ensured_off.head).lineNumber,
                    model.getPositionAt(ensured_off.head).column,
                );
                try std.testing.expectEqual(
                    expected_sel,
                    try ensureSelectionInvariants(model, Selection.init(line, col, line, col)),
                );
            }
        }
    }
}
