//! Layer test root: editor/common/core and editor/common/diff (the editor-core leaf).
//!
//! Registered by `zig build test`, `zig build test-core and test-diff` and
//! `zig build check-tests`. `src/tests.zig` re-exports every layer root for the
//! tools that still need one monolithic test binary (E2E and benchmarks).

comptime {
    _ = @import("./vs/editor/common/core/ranges/lineRange.zig");
    _ = @import("./vs/editor/common/core/ranges/offsetRange.zig");
    _ = @import("./vs/editor/common/core/editorColorRegistry.zig");
    _ = @import("./vs/editor/common/core/ranges/rangePriorityQueue.zig");
    _ = @import("./vs/editor/common/core/misc/indentation.zig");
    _ = @import("./vs/editor/common/core/ranges/columnRange.zig");
    _ = @import("./vs/editor/common/core/ranges/rangeSingleLine.zig");
    _ = @import("./vs/editor/common/core/text/textLength.zig");
    _ = @import("./vs/editor/common/core/text/positionToOffset.zig");
    _ = @import("./vs/editor/common/core/misc/rgba.zig");
    _ = @import("./vs/editor/common/core/stringBuilder.zig");
    _ = @import("./vs/editor/test/common/core/stringBuilder.test.zig");
    _ = @import("./vs/editor/common/core/2d/point.zig");
    _ = @import("./vs/editor/common/core/2d/size.zig");
    _ = @import("./vs/editor/common/core/2d/rect.zig");
    _ = @import("./vs/editor/common/core/editOperation.zig");
    _ = @import("./vs/editor/common/core/misc/textModelDefaults.zig");
    _ = @import("./vs/editor/common/core/ranges/rangeMapping.zig");
    _ = @import("./vs/editor/common/core/textChange.zig");
    _ = @import("./vs/editor/test/common/core/lineTokens.test.zig");
    _ = @import("./vs/editor/common/core/cursorColumns.zig");
    _ = @import("./vs/editor/common/core/wordHelper.zig");
    _ = @import("./vs/editor/common/core/text/abstractText.zig");
    _ = @import("./vs/editor/common/core/edits/edit.zig");
    _ = @import("./vs/editor/common/core/edits/lengthEdit.zig");
}
comptime {
    _ = @import("./vs/editor/common/core/edits/arrayEdit.zig");
    _ = @import("./vs/editor/common/core/edits/stringEdit.zig");
    _ = @import("./vs/editor/common/core/edits/textEdit.zig");
    _ = @import("./vs/editor/common/core/edits/lineEdit.zig");
    _ = @import("./vs/editor/common/diff/defaultLinesDiffComputer/algorithms/diffAlgorithm.zig");
    _ = @import("./vs/editor/common/diff/defaultLinesDiffComputer/algorithms/myersDiffAlgorithm.zig");
    _ = @import("./vs/editor/common/diff/defaultLinesDiffComputer/algorithms/dynamicProgrammingDiffing.zig");
    _ = @import("./vs/editor/common/diff/defaultLinesDiffComputer/utils.zig");
    _ = @import("./vs/editor/common/diff/defaultLinesDiffComputer/lineSequence.zig");
    _ = @import("./vs/editor/common/diff/defaultLinesDiffComputer/computeMovedLines.zig");
    _ = @import("./vs/editor/common/diff/defaultLinesDiffComputer/defaultLinesDiffComputer.zig");
    _ = @import("./vs/editor/common/diff/defaultLinesDiffComputer/heuristicSequenceOptimizations.zig");
    _ = @import("./vs/editor/common/diff/defaultLinesDiffComputer/linesSliceCharSequence.zig");
    _ = @import("./vs/editor/common/diff/rangeMapping.zig");
    _ = @import("./vs/editor/common/diff/verifyLinesDiff.zig");
    _ = @import("./vs/editor/common/diff/legacyLinesDiffComputer.zig");
    _ = @import("./vs/editor/common/diff/documentDiffProvider.zig");
    _ = @import("./vs/editor/common/diff/linesDiffComputers.zig");
    _ = @import("./vs/editor/common/diff/linesDiffWithFallback.zig");
    _ = @import("./vs/editor/test/common/diff/diffBenchmark.test.zig");
    _ = @import("./vs/editor/common/core/2d/dimension.zig");
    _ = @import("./vs/editor/common/core/text/getPositionOffsetTransformerFromTextModel.zig");
    _ = @import("./vs/editor/common/core/text/positionToOffsetImpl.zig");
}
