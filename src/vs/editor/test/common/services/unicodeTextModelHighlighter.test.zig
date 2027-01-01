// Port of `src/vs/editor/test/common/services/unicodeTextModelHighlighter.test.ts`.
const std = @import("std");
const testing = std.testing;
const TestModel = @import("../port/testSupport.zig").TestModel;
const worker = @import("../../../common/services/editorWebWorker.zig");
const positions = @import("../../../../base/common/utf16Position.zig");

test "computeUnicodeHighlights (#168068)" {
    const line = "\tFor\u{a0}å\u{a0}gi\u{a0}et\u{a0}eksempel";
    var model = try TestModel.init(testing.allocator, "\n" ++ line ++ "\n", "plaintext");
    defer model.deinit();
    var result = try worker.computeUnicodeHighlights(testing.allocator, testing.io, model.model.interface(), .{
        .ambiguousCharacters = true,
        .invisibleCharacters = true,
        .includeComments = false,
        .includeStrings = false,
        .nonBasicASCII = false,
    }, null);
    defer result.deinit();

    try testing.expectEqual(0, result.ambiguousCharacterCount);
    try testing.expect(!result.hasMore);
    try testing.expectEqual(4, result.invisibleCharacterCount);
    try testing.expectEqual(0, result.nonBasicAsciiCharacterCount);
    try testing.expectEqual(4, result.ranges.len);
    for (result.ranges, [_]usize{ 5, 7, 10, 13 }) |range, column| {
        try testing.expectEqual(2, range.startLineNumber);
        try testing.expectEqual(2, range.endLineNumber);
        try testing.expectEqual(column, positions.utf16OffsetForColumn(line, range.startColumn));
        try testing.expectEqual(column + 1, positions.utf16OffsetForColumn(line, range.endColumn));
    }
}

test "computeUnicodeHighlights with no candidate code points matches nothing" {
    var model = try TestModel.init(testing.allocator, "a\u{0430}\u{200b}", "plaintext");
    defer model.deinit();
    var result = try worker.computeUnicodeHighlights(testing.allocator, testing.io, model.model.interface(), .{
        .ambiguousCharacters = false,
        .invisibleCharacters = false,
        .includeComments = false,
        .includeStrings = false,
        .nonBasicASCII = false,
    }, null);
    defer result.deinit();
    try testing.expectEqual(0, result.ranges.len);
}
