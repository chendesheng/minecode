// Port of `src/vs/editor/common/model/pieceTreeTextBuffer/pieceTreeTextBuffer.ts`.
//
// Adaptations:
// - Positions, offsets and serialized text changes are UTF-8 bytes.
// - Upstream `_onDidChangeContent: Emitter<void>` (consumed only by notebook
//   cell models holding a standalone `ITextBuffer`) is intentionally omitted
//   until a consumer requires it; `TextModel` emits its own content events.
const std = @import("std");
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const countEOL = @import("../../core/misc/eolCounter.zig").countEOL;
const StringEOL = @import("../../core/misc/eolCounter.zig").StringEOL;
const strings = @import("../../../../base/common/strings.zig");
const PB = @import("./pieceTreeBase.zig");
const PieceTreeBase = PB.PieceTreeBase;
const PieceTreeSnapshot = PB.PieceTreeSnapshot;
const Model = @import("../../model.zig");
const SingleEditOperationIdentifier = Model.SingleEditOperationIdentifier;
const EndOfLinePreference = Model.EndOfLinePreference;
const ValidAnnotatedEditOperation = Model.ValidAnnotatedEditOperation;
const ApplyEditsResult = Model.ApplyEditsResult;
const InternalModelContentChange = Model.InternalModelContentChange;
const SearchData = Model.SearchData;
const FindMatch = Model.FindMatch;
const EOL = @import("../../core/misc/eolCounter.zig").EOL;
const Position = @import("../../core/position.zig").Position;
const Rg = @import("../../core/range.zig");
const Range = Rg.Range;
const StringBuffer = PB.StringBuffer;
const usizeSub = @import("../../../../base/common/utils.zig").usizeSub;
const usizeAdd = @import("../../../../base/common/utils.zig").usizeAdd;
const TextChange = @import("../../core/textChange.zig").TextChange;
const replaceEOL = @import("../../core/misc/eolCounter.zig").replaceEOL;
const safeUtf8Substring = @import("../../../../base/common/strings.zig").safeUtf8Substring;
const ModelContentChange = @import("../../textModelEvents.zig").ModelContentChange;
const ValidEditOperation = @import("../../model.zig").ValidEditOperation;
const String = @import("../../../../base/common/strings.zig").String;

const ValidatedEditOperation = struct {
    sortIndex: i64,
    identifier: ?SingleEditOperationIdentifier,
    range: Range,
    rangeOffset: usize,
    rangeLength: usize,
    text: String,
    eolCount: usize,
    firstLineLength: usize,
    lastLineLength: usize,
    forceMoveMarkers: bool,
    isAutoWhitespaceEdit: bool,

    pub fn deinit(self: *ValidatedEditOperation) void {
        self.text.deinit();
    }
};

const TrimAutoWhitespaceCandidate = struct {
    lineNumber: usize,
    oldContent: String,
};

pub const PieceTreeTextBuffer = struct {
    _pieceTree: PieceTreeBase,
    _mightContainRTL: bool,
    _mightContainUnusualLineTerminators: bool,
    _mightContainNonBasicASCII: bool,
    _BOM: []const u8,

    pub fn init(allocator: std.mem.Allocator, chunks: []const StringBuffer, BOM: []const u8, eol: EOL, containsRTL: bool, containsUnusualLineTerminators: bool, isBasicASCII: bool, eolNormalized: bool) !PieceTreeTextBuffer {
        return PieceTreeTextBuffer{
            ._BOM = BOM,
            ._mightContainNonBasicASCII = !isBasicASCII,
            ._mightContainRTL = containsRTL,
            ._mightContainUnusualLineTerminators = containsUnusualLineTerminators,
            ._pieceTree = try PieceTreeBase.init(allocator, null, chunks, eol, eolNormalized),
        };
    }

    pub fn deinit(self: *PieceTreeTextBuffer) void {
        self._pieceTree.deinit();
    }

    pub fn equals(self: *const PieceTreeTextBuffer, other: *const PieceTreeTextBuffer) !bool {
        if (!std.mem.eql(u8, self._BOM, other._BOM)) {
            return false;
        }

        if (self.getEOL() != other.getEOL()) {
            return false;
        }

        return try self._pieceTree.equal(&other._pieceTree);
    }

    pub fn getMightContainRTL(self: *const PieceTreeTextBuffer) bool {
        return self._mightContainRTL;
    }

    pub fn getMightContainUnusualLineTerminators(self: *const PieceTreeTextBuffer) bool {
        return self._mightContainUnusualLineTerminators;
    }

    pub fn resetMightContainUnusualLineTerminators(self: *PieceTreeTextBuffer) void {
        self._mightContainUnusualLineTerminators = false;
    }

    pub fn getMightContainNonBasicASCII(self: *const PieceTreeTextBuffer) bool {
        return self._mightContainNonBasicASCII;
    }

    pub fn getBOM(self: *const PieceTreeTextBuffer) []const u8 {
        return self._BOM;
    }

    pub fn getEOL(self: *const PieceTreeTextBuffer) EOL {
        return self._pieceTree._EOL;
    }

    pub fn createSnapshot(self: *const PieceTreeTextBuffer, preserveBOM: bool) !PieceTreeSnapshot {
        return try self._pieceTree.createSnapshot(if (preserveBOM) self._BOM else "");
    }

    pub fn getOffsetAt(self: *const PieceTreeTextBuffer, line: usize, column: usize) usize {
        return self._pieceTree.getOffsetAt(line, column);
    }

    pub fn getPositionAt(self: *const PieceTreeTextBuffer, offset: usize) Position {
        return self._pieceTree.getPositionAt(offset);
    }

    pub fn getRangeAt(self: *const PieceTreeTextBuffer, start: usize, length: usize) Range {
        const end = start + length;
        const startPosition = self.getPositionAt(start);
        const endPosition = self.getPositionAt(end);
        return Range.init(startPosition.lineNumber, startPosition.column, endPosition.lineNumber, endPosition.column);
    }

    pub fn getValueInRange(self: *const PieceTreeTextBuffer, range: Range, eol: EndOfLinePreference) !String {
        if (range.isEmpty()) {
            return String.Empty;
        }

        const lineEnding = self._getEndOfLine(eol);
        return try self._pieceTree.getValueInRange(range, lineEnding);
    }

    pub fn getValueLengthInRange(self: *const PieceTreeTextBuffer, range: Range, eol: EndOfLinePreference) usize {
        if (range.isEmpty()) {
            return 0;
        }

        if (range.startLineNumber == range.endLineNumber) {
            return range.endColumn - range.startColumn;
        }

        const startOffset = self.getOffsetAt(range.startLineNumber, range.startColumn);
        const endOffset = self.getOffsetAt(range.endLineNumber, range.endColumn);

        // offsets use the text EOL, so we need to compensate for length differences
        // if the requested EOL doesn't match the text EOL
        var eolOffsetCompensation: isize = 0;
        const desiredEOL = self._getEndOfLine(eol);
        const desiredEOLLength: usize = if (desiredEOL == .CRLF) 2 else 1;
        const actualEOL = self.getEOL();
        const actualEOLLength: usize = if (actualEOL == .CRLF) 2 else 1;

        if (desiredEOLLength != actualEOLLength) {
            const delta: isize = @as(isize, @intCast(desiredEOLLength)) - @as(isize, @intCast(actualEOLLength));
            const eolCount = range.endLineNumber - range.startLineNumber;
            eolOffsetCompensation = delta * @as(isize, @intCast(eolCount));
        }

        return usizeAdd(endOffset - startOffset, eolOffsetCompensation);
    }

    pub fn getCharacterCountInRange(self: *PieceTreeTextBuffer, range: Range, eol: EndOfLinePreference) !usize {
        if (self._mightContainNonBasicASCII) {
            // Count UTF-8 codepoints (non-continuation bytes: `(b & 0xC0) != 0x80`)
            // in a single pass without failing on malformed UTF-8 sequences.
            var result: usize = 0;

            const fromLineNumber = range.startLineNumber;
            const toLineNumber = range.endLineNumber;
            for (fromLineNumber..toLineNumber + 1) |lineNumber| {
                const lineContent = try self.getLineContent(lineNumber);
                defer lineContent.deinit();

                const fromOffset = if (lineNumber == fromLineNumber) range.startColumn - 1 else 0;
                const toOffset = if (lineNumber == toLineNumber) range.endColumn - 1 else lineContent.items.len;
                const slice = safeUtf8Substring(lineContent.items, fromOffset, toOffset);
                result += countUtf8Codepoints(slice);
            }

            result += (if (self._getEndOfLine(eol) == .CRLF) @as(usize, 2) else 1) * (toLineNumber - fromLineNumber);

            return result;
        }

        return self.getValueLengthInRange(range, eol);
    }

    pub fn getNearestChunk(self: *const PieceTreeTextBuffer, offset: usize) ![]const u8 {
        return self._pieceTree.getNearestChunk(offset);
    }

    pub fn getLength(self: *const PieceTreeTextBuffer) usize {
        return self._pieceTree.getLength();
    }

    pub fn getLineCount(self: *const PieceTreeTextBuffer) usize {
        return self._pieceTree.getLineCount();
    }

    pub fn getLinesContent(self: *const PieceTreeTextBuffer) !ArrayList(String) {
        return self._pieceTree.getLinesContent();
    }

    pub fn getLineContent(self: *PieceTreeTextBuffer, lineNumber: usize) !String {
        return try self._pieceTree.getLineContent(lineNumber);
    }

    pub fn getLineCharCode(self: *const PieceTreeTextBuffer, lineNumber: usize, offset: usize) u8 {
        return self._pieceTree.getLineCharCode(lineNumber, offset);
    }

    pub fn getLineCodepoint(self: *const PieceTreeTextBuffer, lineNumber: usize, offset: usize) u21 {
        return self._pieceTree.getLineCodepoint(lineNumber, offset);
    }

    pub fn getLineCodepointRange(self: *const PieceTreeTextBuffer, lineNumber: usize, offset: usize) [2]usize {
        return self._pieceTree.getLineCodepointRange(lineNumber, offset);
    }

    pub fn getCharCode(self: *const PieceTreeTextBuffer, offset: usize) u8 {
        return self._pieceTree.getCharCode(offset);
    }

    pub fn getLineLength(self: *const PieceTreeTextBuffer, lineNumber: usize) usize {
        return self._pieceTree.getLineLength(lineNumber);
    }

    pub fn getLineMinColumn(self: *const PieceTreeTextBuffer) usize {
        _ = self;
        return 1;
    }

    pub fn getLineMaxColumn(self: *const PieceTreeTextBuffer, lineNumber: usize) usize {
        return self._pieceTree.getLineLength(lineNumber) + 1;
    }

    pub fn getLineFirstNonWhitespaceColumn(self: *PieceTreeTextBuffer, lineNumber: usize) !usize {
        const line_content = try self.getLineContent(lineNumber);
        defer line_content.deinit();
        const result = strings.firstNonWhitespaceIndex(line_content.items);
        return if (result) |i| i + 1 else 0;
    }

    pub fn getLineLastNonWhitespaceColumn(self: *PieceTreeTextBuffer, lineNumber: usize) !usize {
        const line_content = try self.getLineContent(lineNumber);
        defer line_content.deinit();
        const result = strings.lastNonWhitespaceIndex(line_content.items);
        return if (result) |i| i + 2 else 0;
    }

    fn _getEndOfLine(self: *const PieceTreeTextBuffer, eol: EndOfLinePreference) EOL {
        return switch (eol) {
            .TextDefined => self.getEOL(),
            .LF => .LF,
            .CRLF => .CRLF,
        };
    }

    pub fn setEOL(self: *PieceTreeTextBuffer, eol: EOL) !void {
        try self._pieceTree.setEOL(eol);
    }

    pub fn applyEdits(self: *PieceTreeTextBuffer, rawOperations: []ValidAnnotatedEditOperation, recordTrimAutoWhitespace: bool, computeUndoEdits: bool) !ApplyEditsResult {
        const allocator = self._pieceTree.allocator;
        var mightContainRTL = self._mightContainRTL;
        var mightContainUnusualLineTerminators = self._mightContainUnusualLineTerminators;
        var mightContainNonBasicASCII = self._mightContainNonBasicASCII;
        var canReduceOperations = true;

        var single_op_buf: [1]ValidatedEditOperation = undefined;
        var heap_operations: ArrayList(ValidatedEditOperation) = .empty;
        var operations_len: usize = 0;
        const use_stack_ops = rawOperations.len <= 1;
        if (!use_stack_ops) {
            try heap_operations.ensureTotalCapacityPrecise(allocator, rawOperations.len);
        }
        defer {
            const ops_slice = if (use_stack_ops) single_op_buf[0..operations_len] else heap_operations.items;
            for (ops_slice) |*op| op.deinit();
            heap_operations.deinit(allocator);
        }
        for (rawOperations, 0..) |*op, i| {
            if (canReduceOperations and op._isTracked) {
                canReduceOperations = false;
            }
            const validatedRange = op.range;
            if (op.text) |text| {
                var textMightContainNonBasicASCII = true;
                if (!mightContainNonBasicASCII) {
                    textMightContainNonBasicASCII = !text.isBasicASCII_();
                    mightContainNonBasicASCII = textMightContainNonBasicASCII;
                }
                if (!mightContainRTL and textMightContainNonBasicASCII) {
                    // check if the new inserted text contains RTL
                    mightContainRTL = text.containsRTL_();
                }
                if (!mightContainUnusualLineTerminators and textMightContainNonBasicASCII) {
                    // check if the new inserted text contains unusual line terminators
                    mightContainUnusualLineTerminators = text.containsUnusualLineTerminators_();
                }
            }

            var validText: String = String.Empty;
            var eolCount: usize = 0;
            var firstLineLength: usize = 0;
            var lastLineLength: usize = 0;
            if (op.text) |*text| {
                var strEOL: StringEOL = .Unknown;
                const eolResult = countEOL(text.items);
                eolCount = eolResult.eolCount;
                firstLineLength = eolResult.firstLineLength;
                lastLineLength = eolResult.lastLineLength;
                strEOL = eolResult.eol;

                const bufferEOL = self.getEOL();
                const expectedStrEOL = if (bufferEOL == .CRLF) StringEOL.CRLF else StringEOL.LF;
                if (strEOL == .Unknown or strEOL == expectedStrEOL) {
                    validText = text.move();
                } else {
                    var temp = try std.ArrayList(u8).initCapacity(allocator, text.items.len);
                    errdefer temp.deinit(allocator);
                    temp.appendSliceAssumeCapacity(text.items);
                    try replaceEOL(allocator, &temp, bufferEOL);
                    validText = String.initOwned(allocator, temp);
                    text.deinit();
                }
            }

            const rangeOffset = self.getOffsetAt(validatedRange.startLineNumber, validatedRange.startColumn);
            const rangeLength: usize = if (validatedRange.isEmpty())
                0
            else if (validatedRange.startLineNumber == validatedRange.endLineNumber)
                validatedRange.endColumn - validatedRange.startColumn
            else
                self.getOffsetAt(validatedRange.endLineNumber, validatedRange.endColumn) - rangeOffset;

            const validated_op = ValidatedEditOperation{
                .sortIndex = @intCast(i),
                .identifier = op.identifier,
                .range = validatedRange,
                .rangeOffset = rangeOffset,
                .rangeLength = rangeLength,
                .text = validText,
                .eolCount = eolCount,
                .firstLineLength = firstLineLength,
                .lastLineLength = lastLineLength,
                .forceMoveMarkers = op.forceMoveMarkers,
                .isAutoWhitespaceEdit = op.isAutoWhitespaceEdit,
            };
            if (use_stack_ops) {
                single_op_buf[operations_len] = validated_op;
                operations_len += 1;
            } else {
                heap_operations.appendAssumeCapacity(validated_op);
            }
        }

        var ops_slice = if (use_stack_ops) single_op_buf[0..operations_len] else heap_operations.items;

        var hasTouchingRanges = false;
        if (ops_slice.len > 1) {
            // Sort operations ascending
            std.sort.heap(ValidatedEditOperation, ops_slice, {}, _sortOpsAscending);

            for (ops_slice[0 .. ops_slice.len - 1], 0..) |op, i| {
                const rangeEnd = op.range.getEndPosition();
                const nextRangeStart = ops_slice[i + 1].range.getStartPosition();

                if (nextRangeStart.isBeforeOrEqual(rangeEnd)) {
                    if (nextRangeStart.isBefore(rangeEnd)) {
                        // overlapping ranges
                        return error.OverlappingRanges;
                    }
                    hasTouchingRanges = true;
                }
            }

            if (canReduceOperations) {
                try self._reduceOperations(&heap_operations);
                ops_slice = heap_operations.items;
            }
        }

        // Delta encode operations
        var single_rev_range: [1]Range = undefined;
        var heap_reverse_ranges: std.ArrayList(Range) = .empty;
        defer heap_reverse_ranges.deinit(allocator);
        var need_auto_ws = false;
        if (recordTrimAutoWhitespace) {
            for (ops_slice) |op| {
                if (op.isAutoWhitespaceEdit and op.range.isEmpty()) {
                    need_auto_ws = true;
                    break;
                }
            }
        }
        var reverse_ranges_slice: []Range = &.{};
        if (computeUndoEdits or need_auto_ws) {
            if (ops_slice.len <= 1) {
                if (ops_slice.len == 1) {
                    single_rev_range[0] = _getInverseEditRangeSingle(ops_slice[0]);
                    reverse_ranges_slice = single_rev_range[0..1];
                }
            } else {
                heap_reverse_ranges = try _getInverseEditRanges(allocator, ops_slice);
                reverse_ranges_slice = heap_reverse_ranges.items;
            }
        }

        var newTrimAutoWhitespaceCandidates: ArrayList(TrimAutoWhitespaceCandidate) = .empty;
        defer {
            for (newTrimAutoWhitespaceCandidates.items) |candidate| candidate.oldContent.deinit();
            newTrimAutoWhitespaceCandidates.deinit(allocator);
        }
        if (need_auto_ws) {
            for (ops_slice, 0..) |op, i| {
                const reverseRange = reverse_ranges_slice[i];
                if (op.isAutoWhitespaceEdit and op.range.isEmpty()) {
                    // Record already the future line numbers that might be auto whitespace removal candidates on next edit
                    for (reverseRange.startLineNumber..reverseRange.endLineNumber + 1) |lineNumber| {
                        var currentLineContent = String.Empty;
                        if (lineNumber == reverseRange.startLineNumber) {
                            currentLineContent = try self.getLineContent(op.range.startLineNumber);
                            if (strings.firstNonWhitespaceIndex(currentLineContent.items) != null) {
                                currentLineContent.deinit();
                                continue;
                            }
                        }

                        try newTrimAutoWhitespaceCandidates.append(allocator, TrimAutoWhitespaceCandidate{
                            .lineNumber = lineNumber,
                            .oldContent = currentLineContent,
                        });
                    }
                }
            }
        }

        var reverseEdits: ?ArrayList(ValidEditOperation) = null;
        errdefer if (reverseEdits) |*edits| {
            for (edits.items) |*edit| edit.deinit();
            edits.deinit(allocator);
        };
        if (computeUndoEdits) {
            var reverseRangeDeltaOffset: isize = 0;
            var reverseOperations = try ArrayList(ValidEditOperation).initCapacity(allocator, ops_slice.len);
            errdefer {
                for (reverseOperations.items) |*e| e.deinit();
                reverseOperations.deinit(allocator);
            }
            for (ops_slice, 0..) |op, i| {
                const reverseRange = reverse_ranges_slice[i];
                var bufferText = try self.getValueInRange(op.range, .TextDefined);
                errdefer bufferText.deinit();
                try bufferText.ensureOwned(allocator);
                const reverseRangeOffset = usizeAdd(op.rangeOffset, reverseRangeDeltaOffset);
                reverseRangeDeltaOffset = reverseRangeDeltaOffset + usizeSub(op.text.len(), bufferText.items.len);

                const new_text_copy = try String.dupe(allocator, op.text.items);
                reverseOperations.appendAssumeCapacity(ValidEditOperation{
                    .sortIndex = op.sortIndex,
                    .identifier = op.identifier,
                    .range = reverseRange,
                    .text = String.initBorrowed(bufferText.items),
                    .textChange = TextChange{
                        .oldPosition = op.rangeOffset,
                        .oldText = bufferText,
                        .newPosition = reverseRangeOffset,
                        .newText = new_text_copy,
                    },
                });
            }

            // Can only sort reverse operations when the order is not significant
            if (!hasTouchingRanges and reverseOperations.items.len > 1) {
                std.sort.heap(ValidEditOperation, reverseOperations.items, {}, _sortReverseOpsAscending);
            }

            reverseEdits = reverseOperations;
        }

        self._mightContainRTL = mightContainRTL;
        self._mightContainUnusualLineTerminators = mightContainUnusualLineTerminators;
        self._mightContainNonBasicASCII = mightContainNonBasicASCII;

        var contentChanges = try self._doApplyEdits(ops_slice);
        errdefer {
            for (contentChanges.items) |*change| change.modelContentChange.deinit();
            contentChanges.deinit(allocator);
        }

        var trimAutoWhitespaceLineNumbers: ?std.ArrayList(usize) = null;
        if (recordTrimAutoWhitespace and newTrimAutoWhitespaceCandidates.items.len > 0) {
            // sort line numbers auto whitespace removal candidates for next edit descending
            if (newTrimAutoWhitespaceCandidates.items.len > 1) {
                std.sort.heap(TrimAutoWhitespaceCandidate, newTrimAutoWhitespaceCandidates.items, {}, _sortTrimAutoWhitespaceCandidatesDescending);
            }

            var _trimAutoWhitespaceLineNumbers: std.ArrayList(usize) = .empty;
            errdefer _trimAutoWhitespaceLineNumbers.deinit(allocator);
            for (newTrimAutoWhitespaceCandidates.items, 0..) |candidate, i| {
                const lineNumber = candidate.lineNumber;
                if (i > 0 and newTrimAutoWhitespaceCandidates.items[i - 1].lineNumber == lineNumber) {
                    // Do not have the same line number twice
                    continue;
                }

                const prevContent = candidate.oldContent;
                const lineContent = try self.getLineContent(lineNumber);
                defer lineContent.deinit();

                if (lineContent.items.len == 0 or std.mem.eql(u8, lineContent.items, prevContent.items) or strings.firstNonWhitespaceIndex(lineContent.items) != null) {
                    continue;
                }

                try _trimAutoWhitespaceLineNumbers.append(allocator, lineNumber);
            }

            trimAutoWhitespaceLineNumbers = _trimAutoWhitespaceLineNumbers;
        }

        return ApplyEditsResult{
            .allocator = allocator,
            .reverseEdits = reverseEdits,
            .changes = contentChanges,
            .trimAutoWhitespaceLineNumbers = trimAutoWhitespaceLineNumbers,
        };
    }

    // Transform operations such that they represent the same logic edit,
    // but that they also do not cause OOM crashes.
    fn _reduceOperations(self: *PieceTreeTextBuffer, operations: *ArrayList(ValidatedEditOperation)) !void {
        if (operations.items.len < 1000) {
            // We know from empirical testing that a thousand edits work fine regardless of their shape.
            return;
        }

        // At one point, due to how events are emitted and how each operation is handled,
        // some operations can trigger a high amount of temporary string allocations,
        // that will immediately get edited again.
        // e.g. a formatter inserting ridiculous ammounts of \n on a model with a single line
        // Therefore, the strategy is to collapse all the operations into a huge single edit operation
        // (built from the full list before the original replacement strings are released).
        try operations.ensureTotalCapacity(self.getAllocator(), 1);
        const collapsed = try self._toSingleEditOperation(operations.items);
        for (operations.items) |*op| {
            op.text.deinit();
        }
        operations.shrinkRetainingCapacity(1);
        operations.items[0] = collapsed;
    }

    fn _toSingleEditOperation(self: *PieceTreeTextBuffer, operations: []ValidatedEditOperation) !ValidatedEditOperation {
        const allocator = self._pieceTree.allocator;
        var forceMoveMarkers = false;
        const firstEditRange = operations[0].range;
        const lastEditRange = operations[operations.len - 1].range;
        const entireEditRange = Range{
            .startLineNumber = firstEditRange.startLineNumber,
            .startColumn = firstEditRange.startColumn,
            .endLineNumber = lastEditRange.endLineNumber,
            .endColumn = lastEditRange.endColumn,
        };

        var lastEndLineNumber = firstEditRange.startLineNumber;
        var lastEndColumn = firstEditRange.startColumn;

        var combined: std.ArrayList(u8) = .empty;
        errdefer combined.deinit(allocator);

        for (operations) |operation| {
            const range = operation.range;
            forceMoveMarkers = forceMoveMarkers or operation.forceMoveMarkers;

            // (1) -- Push old text between the previous end and this start
            const old_text = try self.getValueInRange(Range{
                .startLineNumber = lastEndLineNumber,
                .startColumn = lastEndColumn,
                .endLineNumber = range.startLineNumber,
                .endColumn = range.startColumn,
            }, .TextDefined);
            defer old_text.deinit();
            if (old_text.items.len > 0) {
                try combined.appendSlice(allocator, old_text.items);
            }

            // (2) -- Push new text
            if (!operation.text.isEmpty()) {
                try combined.appendSlice(allocator, operation.text.items);
            }

            // (3) -- Update last end line number and column
            lastEndLineNumber = range.endLineNumber;
            lastEndColumn = range.endColumn;
        }

        const text = String.initOwned(allocator, combined);
        const eolResult = countEOL(text.items);
        const entireOffset = self.getOffsetAt(firstEditRange.startLineNumber, firstEditRange.startColumn);
        const entireLength: usize = if (entireEditRange.isEmpty())
            0
        else if (entireEditRange.startLineNumber == entireEditRange.endLineNumber)
            entireEditRange.endColumn - entireEditRange.startColumn
        else
            self.getOffsetAt(entireEditRange.endLineNumber, entireEditRange.endColumn) - entireOffset;
        return ValidatedEditOperation{
            .sortIndex = 0,
            .identifier = operations[0].identifier,
            .range = entireEditRange,
            .rangeOffset = entireOffset,
            .rangeLength = entireLength,
            .text = text,
            .eolCount = eolResult.eolCount,
            .firstLineLength = eolResult.firstLineLength,
            .lastLineLength = eolResult.lastLineLength,
            .forceMoveMarkers = forceMoveMarkers,
            .isAutoWhitespaceEdit = false,
        };
    }

    fn _doApplyEdits(self: *PieceTreeTextBuffer, operations: []ValidatedEditOperation) !std.ArrayList(InternalModelContentChange) {
        const allocator = self._pieceTree.allocator;
        const sortedOperations = operations;
        if (sortedOperations.len > 1) {
            std.sort.heap(ValidatedEditOperation, sortedOperations, {}, _sortOpDescending);
        }
        var contentChanges = try std.ArrayList(InternalModelContentChange).initCapacity(allocator, sortedOperations.len);
        errdefer {
            for (contentChanges.items) |*change| change.modelContentChange.deinit();
            contentChanges.deinit(allocator);
        }

        // operations are from bottom to top
        for (sortedOperations) |*op| {
            const startLineNumber = op.range.startLineNumber;
            const startColumn = op.range.startColumn;
            const endLineNumber = op.range.endLineNumber;
            const endColumn = op.range.endColumn;

            if (startLineNumber == endLineNumber and startColumn == endColumn and op.text.isEmpty()) {
                // no-op
                continue;
            }

            if (!op.text.isEmpty()) {
                // replacement or pure insertion
                if (op.rangeLength > 0) {
                    try self._pieceTree.delete(op.rangeOffset, op.rangeLength);
                }
                try self._pieceTree.insert(op.rangeOffset, op.text.items, true);
            } else {
                // deletion
                try self._pieceTree.delete(op.rangeOffset, op.rangeLength);
            }

            const contentChangeRange = Range{
                .startLineNumber = startLineNumber,
                .startColumn = startColumn,
                .endLineNumber = endLineNumber,
                .endColumn = endColumn,
            };
            contentChanges.appendAssumeCapacity(InternalModelContentChange{
                .modelContentChange = ModelContentChange{
                    .range = contentChangeRange,
                    .rangeOffset = op.rangeOffset,
                    .rangeLength = op.rangeLength,
                    .text = op.text.move(),
                },
                .forceMoveMarkers = op.forceMoveMarkers,
            });
        }

        return contentChanges;
    }

    pub fn findMatchesLineByLine(self: *PieceTreeTextBuffer, searchRange: Range, searchData: SearchData, captureMatches: bool, limitResultCount: usize) !std.ArrayList(FindMatch) {
        var effective_data = searchData;
        if (self._mightContainNonBasicASCII) {
            effective_data.asciiCaseInsensitiveSearch = null;
        }
        return self._pieceTree.findMatchesLineByLineWithAsciiHint(searchRange, effective_data, captureMatches, limitResultCount);
    }

    pub fn getPieceTree(self: *PieceTreeTextBuffer) *PieceTreeBase {
        return &self._pieceTree;
    }

    pub fn getAllocator(self: *const PieceTreeTextBuffer) Allocator {
        return self._pieceTree.allocator;
    }
};

fn countUtf8Codepoints(bytes: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    const Vec = @Vector(16, u8);
    const mask_c0: Vec = @splat(0xC0);
    const mask_80: Vec = @splat(0x80);
    while (i + 16 <= bytes.len) : (i += 16) {
        const chunk: Vec = bytes[i..][0..16].*;
        const non_cont: u16 = @bitCast((chunk & mask_c0) != mask_80);
        count += @popCount(non_cont);
    }
    while (i < bytes.len) : (i += 1) {
        if ((bytes[i] & 0xC0) != 0x80) count += 1;
    }
    return count;
}

fn _getInverseEditRangeSingle(op: ValidatedEditOperation) Range {
    const startLineNumber = op.range.startLineNumber;
    const startColumn = op.range.startColumn;
    if (!op.text.isEmpty()) {
        const lineCount = op.eolCount + 1;
        if (lineCount == 1) {
            return Range{
                .startLineNumber = startLineNumber,
                .startColumn = startColumn,
                .endLineNumber = startLineNumber,
                .endColumn = startColumn + op.firstLineLength,
            };
        } else {
            return Range{
                .startLineNumber = startLineNumber,
                .startColumn = startColumn,
                .endLineNumber = startLineNumber + lineCount - 1,
                .endColumn = op.lastLineLength + 1,
            };
        }
    } else {
        return Range{
            .startLineNumber = startLineNumber,
            .startColumn = startColumn,
            .endLineNumber = startLineNumber,
            .endColumn = startColumn,
        };
    }
}

// Assumes `operations` are validated and sorted ascending
fn _getInverseEditRanges(allocator: Allocator, operators: []ValidatedEditOperation) !std.ArrayList(Range) {
    var result = try std.ArrayList(Range).initCapacity(allocator, operators.len);
    errdefer result.deinit(allocator);

    var prevOpEndLineNumber: usize = 0;
    var prevOpEndColumn: usize = 0;
    var prevOp: ?ValidatedEditOperation = null;
    for (operators) |op| {
        var startLineNumber: usize = undefined;
        var startColumn: usize = undefined;

        if (prevOp) |prev| {
            if (prev.range.endLineNumber == op.range.startLineNumber) {
                startLineNumber = prevOpEndLineNumber;
                startColumn = prevOpEndColumn + (op.range.startColumn - prev.range.endColumn);
            } else {
                startLineNumber = prevOpEndLineNumber + (op.range.startLineNumber - prev.range.endLineNumber);
                startColumn = op.range.startColumn;
            }
        } else {
            startLineNumber = op.range.startLineNumber;
            startColumn = op.range.startColumn;
        }

        var resultRange: Range = undefined;

        if (!op.text.isEmpty()) {
            // the operation inserts something
            const lineCount = op.eolCount + 1;
            if (lineCount == 1) {
                // single line insert
                resultRange = Range{
                    .startLineNumber = startLineNumber,
                    .startColumn = startColumn,
                    .endLineNumber = startLineNumber,
                    .endColumn = startColumn + op.firstLineLength,
                };
            } else {
                // multi line insert
                resultRange = Range{
                    .startLineNumber = startLineNumber,
                    .startColumn = startColumn,
                    .endLineNumber = startLineNumber + lineCount - 1,
                    .endColumn = op.lastLineLength + 1,
                };
            }
        } else {
            // There is nothing to insert
            resultRange = Range{
                .startLineNumber = startLineNumber,
                .startColumn = startColumn,
                .endLineNumber = startLineNumber,
                .endColumn = startColumn,
            };
        }

        prevOpEndLineNumber = resultRange.endLineNumber;
        prevOpEndColumn = resultRange.endColumn;
        try result.append(allocator, resultRange);
        prevOp = op;
    }

    return result;
}

fn _sortOpsAscending(context: void, a: ValidatedEditOperation, b: ValidatedEditOperation) bool {
    _ = context;

    const r = Rg.compareRangesUsingEnds(&a.range, &b.range);
    if (r == 0) {
        return a.sortIndex < b.sortIndex;
    }
    return r < 0;
}

fn _sortOpDescending(context: void, a: ValidatedEditOperation, b: ValidatedEditOperation) bool {
    return _sortOpsAscending(context, b, a);
}

fn _sortReverseOpsAscending(context: void, a: ValidEditOperation, b: ValidEditOperation) bool {
    _ = context;

    return a.sortIndex.? < b.sortIndex.?;
}

fn _sortTrimAutoWhitespaceCandidatesDescending(context: void, a: TrimAutoWhitespaceCandidate, b: TrimAutoWhitespaceCandidate) bool {
    _ = context;

    return b.lineNumber < a.lineNumber;
}

test "init" {
    const allocator = std.testing.allocator;
    var buffer = try PieceTreeTextBuffer.init(allocator, &[_]StringBuffer{
        try StringBuffer.init(allocator, "Hello\nWorld\r\n"),
    }, "", .LF, false, false, false, false);
    defer buffer.deinit();

    try std.testing.expectEqual(3, buffer.getLineCount());
}

test "insert" {
    const allocator = std.testing.allocator;
    var buffer = try PieceTreeTextBuffer.init(allocator, &[_]StringBuffer{
        try StringBuffer.init(allocator, "Hello\nWorld\r\n"),
    }, "", .LF, false, false, false, false);
    defer buffer.deinit();

    var edits = [_]ValidAnnotatedEditOperation{
        ValidAnnotatedEditOperation{
            .identifier = null,
            .range = Range{
                .startLineNumber = 1,
                .startColumn = 1,
                .endLineNumber = 1,
                .endColumn = 1,
            },
            .text = .initBorrowed("Hello"),
            .forceMoveMarkers = false,
            .isAutoWhitespaceEdit = false,
            ._isTracked = false,
        },
    };
    var result = try buffer.applyEdits(&edits, true, true);
    defer result.deinit();

    const line = try buffer.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("HelloHello", line.items);
}

test "apply two inserts" {
    const allocator = std.testing.allocator;
    var buffer = try PieceTreeTextBuffer.init(allocator, &[_]StringBuffer{
        try StringBuffer.init(allocator, "Hello\nWorld\r\n"),
    }, "", .LF, false, false, true, false);
    defer buffer.deinit();

    var edits = [_]ValidAnnotatedEditOperation{
        ValidAnnotatedEditOperation.fromRangeAndText(Range{
            .startLineNumber = 1,
            .startColumn = 2,
            .endLineNumber = 1,
            .endColumn = 2,
        }, .initBorrowed("Hello")),
        ValidAnnotatedEditOperation.fromRangeAndText(Range{
            .startLineNumber = 2,
            .startColumn = 1,
            .endLineNumber = 2,
            .endColumn = 1,
        }, .initBorrowed("nihao")),
    };
    var result = try buffer.applyEdits(&edits, true, true);
    defer result.deinit();

    const line1 = try buffer.getLineContent(1);
    defer line1.deinit();
    try std.testing.expectEqualStrings("HHelloello", line1.items);

    const line2 = try buffer.getLineContent(2);
    defer line2.deinit();
    try std.testing.expectEqualStrings("nihaoWorld", line2.items);
}

test "delete" {
    const allocator = std.testing.allocator;
    var buffer = try PieceTreeTextBuffer.init(allocator, &[_]StringBuffer{
        try StringBuffer.init(allocator, "Hello\nWorld\r\n"),
    }, "", .LF, false, false, true, false);
    defer buffer.deinit();

    var edits = [_]ValidAnnotatedEditOperation{
        ValidAnnotatedEditOperation.fromRange(Range{
            .startLineNumber = 1,
            .startColumn = 1,
            .endLineNumber = 1,
            .endColumn = 5,
        }),
    };
    var result = try buffer.applyEdits(&edits, true, true);
    defer result.deinit();

    const line = try buffer.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("o", line.items);
}

test "delete cross line" {
    const allocator = std.testing.allocator;
    var buffer = try PieceTreeTextBuffer.init(allocator, &[_]StringBuffer{
        try StringBuffer.init(allocator, "Hello\nWorld\r\n"),
    }, "", .LF, false, false, true, false);
    defer buffer.deinit();

    var edits = [_]ValidAnnotatedEditOperation{
        ValidAnnotatedEditOperation.fromRange(Range{
            .startLineNumber = 1,
            .startColumn = 2,
            .endLineNumber = 2,
            .endColumn = 4,
        }),
    };
    var result = try buffer.applyEdits(&edits, true, true);
    defer result.deinit();

    const line = try buffer.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("Hld", line.items);
}

test "replace" {
    const allocator = std.testing.allocator;
    var buffer = try PieceTreeTextBuffer.init(allocator, &[_]StringBuffer{
        try StringBuffer.init(allocator, "Hello\nWorld\r\n"),
    }, "", .LF, false, false, true, false);
    defer buffer.deinit();

    var edits = [_]ValidAnnotatedEditOperation{
        ValidAnnotatedEditOperation.fromRangeAndText(Range{
            .startLineNumber = 1,
            .startColumn = 1,
            .endLineNumber = 1,
            .endColumn = 6,
        }, .initBorrowed("nihao")),
    };
    var result = try buffer.applyEdits(&edits, true, true);
    defer result.deinit();

    const line = try buffer.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("nihao", line.items);
}

test "getCharacterCountInRange" {
    const allocator = std.testing.allocator;
    var buffer = try PieceTreeTextBuffer.init(allocator, &[_]StringBuffer{
        try StringBuffer.init(allocator, "你好Hello\nWorld\r\n"),
    }, "", .LF, false, false, false, false);
    defer buffer.deinit();

    try std.testing.expectEqual(5, try buffer.getCharacterCountInRange(Range{
        .startLineNumber = 1,
        .startColumn = 1,
        .endLineNumber = 1,
        .endColumn = 10,
    }, .TextDefined));
}

test "applyEdits: collapses 1000+ operations without losing text" {
    const allocator = std.testing.allocator;
    const TestModel = @import("../../../test/common/port/testSupport.zig").TestModel;

    var source: [2000]u8 = undefined;
    @memset(&source, 'a');
    var test_model = try TestModel.init(allocator, &source, "plaintext");
    defer test_model.deinit();

    var operations: std.ArrayList(Model.IdentifiedSingleEditOperation) = .empty;
    defer operations.deinit(allocator);
    for (0..1000) |i| {
        const column = i * 2 + 1;
        try operations.append(allocator, Model.IdentifiedSingleEditOperation.init(
            Range.init(1, column, 1, column + 1),
            String.initBorrowed("b"),
        ));
    }
    _ = try test_model.model.applyEdits(operations.items, false);

    var content = try test_model.model.getLineContent(1);
    defer content.deinit();
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(allocator);
    for (0..2000) |i| {
        try expected.append(allocator, if (i % 2 == 0) 'b' else 'a');
    }
    try std.testing.expectEqualStrings(expected.items, content.items);
}

test "getValueLengthInRange compensates EOL length in both directions" {
    const allocator = std.testing.allocator;
    var crlf_buffers = [_]StringBuffer{try StringBuffer.init(allocator, "a\r\nb\r\nc")};
    var crlf = try PieceTreeTextBuffer.init(allocator, &crlf_buffers, "", .CRLF, false, false, true, true);
    defer crlf.deinit();
    const full = Range.init(1, 1, 3, 2);
    try std.testing.expectEqual(@as(usize, 7), crlf.getValueLengthInRange(full, .CRLF));
    try std.testing.expectEqual(@as(usize, 5), crlf.getValueLengthInRange(full, .LF));

    var lf_buffers = [_]StringBuffer{try StringBuffer.init(allocator, "a\nb\nc")};
    var lf = try PieceTreeTextBuffer.init(allocator, &lf_buffers, "", .LF, false, false, true, true);
    defer lf.deinit();
    try std.testing.expectEqual(@as(usize, 7), lf.getValueLengthInRange(full, .CRLF));
    try std.testing.expectEqual(@as(usize, 5), lf.getValueLengthInRange(full, .LF));
}

test "createSnapshot: immutable, BOM on first read, empty snapshot reads BOM once" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{try StringBuffer.init(allocator, "abc")};
    var buffer = try PieceTreeTextBuffer.init(allocator, &buffers, "", .LF, false, false, true, true);
    defer buffer.deinit();

    var snapshot = try buffer.createSnapshot(true);
    defer snapshot.deinit();

    try std.testing.expectEqualStrings("abc", snapshot.read().?);
    try std.testing.expect(snapshot.read() == null);
}

test "createSnapshot: prepends the BOM to the first piece" {
    const allocator = std.testing.allocator;
    const bom = "\xEF\xBB\xBF";
    var buffers = [_]StringBuffer{try StringBuffer.init(allocator, "abc")};
    var buffer = try PieceTreeTextBuffer.init(allocator, &buffers, bom, .LF, false, false, true, true);
    defer buffer.deinit();

    var snapshot = try buffer.createSnapshot(true);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings("\xEF\xBB\xBFabc", snapshot.read().?);
    try std.testing.expect(snapshot.read() == null);
}

test "createSnapshot: empty text reads the BOM once" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{try StringBuffer.init(allocator, "")};
    var buffer = try PieceTreeTextBuffer.init(allocator, &buffers, "", .LF, false, false, true, true);
    defer buffer.deinit();

    var snapshot = try buffer.createSnapshot(true);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings("", snapshot.read().?);
    try std.testing.expect(snapshot.read() == null);
}
