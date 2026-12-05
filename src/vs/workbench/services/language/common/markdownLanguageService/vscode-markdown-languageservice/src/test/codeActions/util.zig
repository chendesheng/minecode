// Native helpers shared by the Markdown code-action tests.
//
// Ports the edit-preview helpers from upstream `src/test/util.ts`
// (`applyActionEdit`) and `types/inMemoryDocument.ts` (`previewEdits`):
// text edits are sorted by start position and applied to the original
// document text, which is what the upstream tests assert against.

const std = @import("std");
const Allocator = std.mem.Allocator;

const text_document = @import("../../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const edit_builder = @import("../../util/editBuilder.zig");
const TextEdit = edit_builder.TextEdit;
const WorkspaceEdit = edit_builder.WorkspaceEdit;

/// Preview the text edits for `doc` on its current contents.
pub fn previewTextEdits(allocator: Allocator, doc: *const TextDocument, edits: []const TextEdit) ![]u8 {
    const order = try allocator.alloc(usize, edits.len);
    defer allocator.free(order);
    for (order, 0..) |*slot, index| slot.* = index;
    std.mem.sort(usize, order, edits, textEditLessThan);

    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var position: usize = 0;
    for (order) |index| {
        const edit = edits[index];
        const start = doc.offsetAt(edit.range.start);
        const end = doc.offsetAt(edit.range.end);
        if (start < position) return error.OverlappingEdits;
        try text.appendSlice(allocator, doc.text[position..start]);
        try text.appendSlice(allocator, edit.new_text);
        position = end;
    }
    try text.appendSlice(allocator, doc.text[position..]);
    return text.toOwnedSlice(allocator);
}

fn textEditLessThan(edits: []const TextEdit, left_index: usize, right_index: usize) bool {
    const left = edits[left_index].range.start;
    const right = edits[right_index].range.start;
    if (left.line != right.line) return left.line < right.line;
    return left.character < right.character;
}

/// Upstream `applyActionEdit`: apply the action's edits for `doc` and return
/// the previewed contents.
pub fn previewWorkspaceEdit(
    allocator: Allocator,
    doc: *const TextDocument,
    edit: *const WorkspaceEdit,
) ![]u8 {
    for (edit.document_edits) |document_edit| {
        if (!std.mem.eql(u8, document_edit.uri, doc.uri)) continue;
        return previewTextEdits(allocator, doc, document_edit.edits);
    }
    return allocator.dupe(u8, doc.text);
}

/// Upstream `joinLines`.
pub fn joinLines(allocator: Allocator, lines: []const []const u8) ![]u8 {
    return std.mem.join(allocator, "\n", lines);
}

pub const test_uri = "file:///workspace/test.md";

const testing = @import("std").testing;

test "code action test util: applies edits on original coordinates" {
    const allocator = testing.allocator;
    var doc = try TextDocument.init(allocator, test_uri, "markdown", 1, "abc\ndef\n");
    defer doc.deinit();

    const edits = [_]TextEdit{
        .{ .range = .{ .start = .{ .line = 1, .character = 0 }, .end = .{ .line = 1, .character = 3 } }, .new_text = "DEF" },
        .{ .range = .{ .start = .{ .line = 0, .character = 1 }, .end = .{ .line = 0, .character = 1 } }, .new_text = "-" },
    };
    const preview = try previewTextEdits(allocator, &doc, &edits);
    defer allocator.free(preview);
    try testing.expectEqualStrings("a-bc\nDEF\n", preview);
}
