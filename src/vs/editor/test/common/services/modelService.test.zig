// Port of `src/vs/editor/test/common/services/modelService.test.ts`.
// Native EditorDocument uses the same shared ModelUndoRedoStore as the
// workbench's resource model collection, without mounting an editor view.
const std = @import("std");
const model_service = @import("../../../common/services/modelService.zig");
const ModelUndoRedoStore = model_service.ModelUndoRedoStore;
const EditorDocument = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
const Edit = @import("../../../common/model.zig").IdentifiedSingleEditOperation;
const Range = @import("../../../common/core/range.zig").Range;
const String = @import("../../../../base/common/strings.zig").String;
const UndoRedoGroup = @import("../../../../platform/undoRedo/common/undoRedo.zig").UndoRedoGroup;

fn create(store: *ModelUndoRedoStore, uri: std.Uri, text: []const u8) !*EditorDocument {
    return EditorDocument.createFromTextWithUndoStore(std.testing.allocator, std.testing.io, "test.txt", text, uri, store);
}
fn expectLine(model: anytype, line: usize, expected: []const u8) !void {
    const content = try model.getLineContent(line);
    defer content.deinit();
    try std.testing.expectEqualStrings(expected, content.items);
}
fn edit(document: *EditorDocument, group: ?*UndoRedoGroup) !void {
    var edits = [_]Edit{.init(Range.init(1, 5, 1, 5), String.initBorrowed("1"))};
    _ = try document.model.pushEditOperations(null, &edits, null, group);
    try expectLine(document.model, 1, "text1");
}

test "ModelService: upstream computeEdits cases" {
    const original = "This is line one\nand this is line number two\nit is followed by #3\nand finished with the fourth.";
    const cases = [_]struct {
        old: []const u8,
        new: []const u8,
        range: ?Range,
        text: []const u8 = "",
    }{
        .{ .old = original, .new = original, .range = null },
        .{ .old = original, .new = "This is line One\nand this is line number two\nit is followed by #3\nand finished with the fourth.", .range = Range.init(1, 1, 2, 1), .text = "This is line One\n" },
        .{ .old = original, .new = "This is line one\r\nand this is line number two\r\nit is followed by #3\r\nand finished with the fourth.", .range = null },
        .{ .old = original, .new = "This is line One\r\nand this is line number two\r\nIt is followed by #3\r\nand finished with the fourth.", .range = Range.init(1, 1, 4, 1), .text = "This is line One\r\nand this is line number two\r\nIt is followed by #3\r\n" },
        .{ .old = "package main\nfunc foo() {\n}", .new = "package main\r\nfunc foo() {\r\n}\r\n", .range = Range.init(3, 2, 3, 2), .text = "\r\n" },
    };
    const store = try ModelUndoRedoStore.create(std.testing.allocator);
    defer store.releaseOwner();
    for (cases) |case| {
        const document = try create(store, try std.Uri.parse("file:///compute-edits.txt"), case.old);
        defer document.release();
        var reader = std.Io.Reader.fixed(case.new);
        var buffer = try @import("../../../common/model/textModel.zig").createTextBuffer(std.testing.allocator, &reader, .LF);
        defer buffer.deinit();
        if (try model_service.computeEdits(document.model, &buffer)) |operation| {
            defer if (operation.text) |text| text.deinit();
            try std.testing.expectEqual(case.range.?, operation.range);
            try std.testing.expect(operation.forceMoveMarkers);
            try std.testing.expectEqualStrings(case.text, operation.text.?.items);
        } else try std.testing.expect(case.range == null);
    }
}

test "ModelService: upstream generated and insertion replacement deletion cases" {
    const cases = [_]struct { old: []const u8, new: []const u8 }{
        .{ .old = "pram\nokctibad\npjuwtemued\nknnnm\nu\n", .new = "tcnr\nrxwlicro\nvnzy\n\n\npjzcogzur\nptmxyp\ndfyshia\npee\nygg" },
        .{ .old = "\nitls\nhrilyhesv\n", .new = "vdl\n\ntchgz\nbhx\nnyl" },
        .{ .old = "ubrbrcv\nwv\nxodspybszt\ns\nwednjxm\nfklajt\nfyfc\nlvejgge\nrtpjlodmmk\narivtgmjdm", .new = "s\nqj\ntu\nur\nqerhjjhyvx\nt" },
        .{ .old = "ig\nkh\nhxegci\nsmvker\npkdmjjdqnv\nvgkkqqx\n\njrzeb", .new = "yk\n" },
        .{ .old = "line 1\nline 2\nline 3", .new = "line 1\nline 2\nline 5\nline 3" },
        .{ .old = "line 1\nline 2\nline 3", .new = "line 1\nline 2\nline 3\nline 4" },
        .{ .old = "line 1\nline 2\nline 3", .new = "line 0\nline 1\nline 2\nline 3" },
        .{ .old = "line 1\nline 2\nline 3", .new = "line 1\nline 7\nline 3" },
        .{ .old = "line 1\nline 2\nline 3", .new = "line 1\nline 3" },
        .{ .old = "line 1\nline 2\nline 3\nline 4\nline 5", .new = "line 0\nline 1\nreplace line 2\nline 3\nline 5" },
    };
    const store = try ModelUndoRedoStore.create(std.testing.allocator);
    defer store.releaseOwner();
    for (cases) |case| {
        const document = try create(store, try std.Uri.parse("file:///update-model.txt"), case.old);
        defer document.release();
        try model_service.updateModel(document.model, case.new);
        const value = try document.model.getValue(.TextDefined, false);
        defer value.deinit();
        try std.testing.expectEqualStrings(case.new, value.items);
        try document.model.undo();
        const previous = try document.model.getValue(.TextDefined, false);
        defer previous.deinit();
        try std.testing.expectEqualStrings(case.old, previous.items);
    }
}

test "ModelService: maintains undo for same resource and same content" {
    const store = try ModelUndoRedoStore.create(std.testing.allocator);
    defer store.releaseOwner();
    const uri = try std.Uri.parse("file:///test.txt");
    {
        const first = try create(store, uri, "text");
        defer first.release();
        try edit(first, null);
    }
    const second = try create(store, uri, "text1");
    defer second.release();
    try second.model.undo();
    try expectLine(second.model, 1, "text");
}

test "ModelService: maintains version id and alternative version id for same resource and same content" {
    const store = try ModelUndoRedoStore.create(std.testing.allocator);
    defer store.releaseOwner();
    const uri = try std.Uri.parse("file:///test.txt");
    var version: u32 = undefined;
    var alternative: u32 = undefined;
    {
        const first = try create(store, uri, "text");
        defer first.release();
        try edit(first, null);
        version = first.model.getVersionId();
        alternative = first.model.getAlternativeVersionId();
    }
    const second = try create(store, uri, "text1");
    defer second.release();
    try std.testing.expectEqual(version, second.model.getVersionId());
    try std.testing.expectEqual(alternative, second.model.getAlternativeVersionId());
}

test "ModelService: does not maintain undo for same resource and different content" {
    const store = try ModelUndoRedoStore.create(std.testing.allocator);
    defer store.releaseOwner();
    const uri = try std.Uri.parse("file:///test.txt");
    {
        const first = try create(store, uri, "text");
        defer first.release();
        try edit(first, null);
    }
    const second = try create(store, uri, "text2");
    defer second.release();
    try second.model.undo();
    try expectLine(second.model, 1, "text2");
}

test "ModelService: model edits from distinct resources share the undo group" {
    const store = try ModelUndoRedoStore.create(std.testing.allocator);
    defer store.releaseOwner();
    const one = try create(store, try std.Uri.parse("file:///first.txt"), "text");
    defer one.release();
    const two = try create(store, try std.Uri.parse("file:///second.txt"), "text");
    defer two.release();
    var group = UndoRedoGroup.init();
    try edit(one, &group);
    try edit(two, &group);
    try one.model.undo();
    try expectLine(one.model, 1, "text");
    try expectLine(two.model, 1, "text");
    try two.model.redo();
    try expectLine(one.model, 1, "text1");
    try expectLine(two.model, 1, "text1");
}
