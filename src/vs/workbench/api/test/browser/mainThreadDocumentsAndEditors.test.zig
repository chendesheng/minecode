// Regression for the model URI contract of
// `src/vs/workbench/api/test/browser/mainThreadDocumentsAndEditors.test.ts`.
const editor_all = @import("../../../../editor/editor.all.zig");
const std = @import("std");
const documents = @import("../../browser/mainThreadDocumentsAndEditors.zig");
const std_uri = @import("../../../../base/common/stdUri.zig");
const Range = @import("../../../../editor/common/core/range.zig").Range;

test "documentsAndEditors: the document resource is the model URI" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // The editor's path is a relative spelling; the model resource is the
    // canonical absolute URI language-feature requests carry.
    var editor = try editor_all.createFromText(allocator, io, "{\n  \"a\": 1\n}\n", "relative.json", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const delta = try documents.addDocumentDelta(
        arena.allocator(),
        editor.model,
        "json",
        false,
        .{ .tab_size = 2, .indent_size = 2, .insert_spaces = true },
        &.{},
    );
    const a = arena.allocator();
    const document_value = delta.object.get("addedDocuments").?.array.items[0].object.get("uri").?;
    const editor_value = delta.object.get("addedEditors").?.array.items[0].object.get("documentUri").?;
    // VS Code sends URI components, not native fsPath strings. In particular
    // Windows file URIs have /C:/... paths, not C:\\... paths.
    const document_components = try std_uri.componentsFromJson(document_value, a);
    try std.testing.expectEqualStrings("file", document_components.scheme);
    try std.testing.expect(std.mem.startsWith(u8, document_components.path, "/"));
    if (@import("builtin").os.tag == .windows) try std.testing.expect(std.mem.indexOfScalar(u8, document_components.path, '\\') == null);

    const document_uri = try std.Uri.parse(try std_uri.encodedResourceFromJson(a, document_value));
    const editor_uri = try std.Uri.parse(try std_uri.encodedResourceFromJson(a, editor_value));
    const document_path = try std_uri.fsPath(document_uri, a);
    try std.testing.expect(std.fs.path.isAbsolute(document_path));
    // The mirror must not fall back to the editor's relative path spelling:
    // that is what the extension host could not match to `model.uri()`.
    try std.testing.expect(!std.mem.eql(u8, editor.path, document_path));
    try std.testing.expectEqualStrings(try std_uri.resourceKey(a, editor.model.uri()), try std_uri.resourceKey(a, document_uri));
    try std.testing.expectEqualStrings(try std_uri.resourceKey(a, document_uri), try std_uri.resourceKey(a, editor_uri));
    try std.testing.expectEqualStrings(try std_uri.fsPath(editor.model.uri(), a), document_path);
}

test "documentsAndEditors: in-process language clients see restored and live documents until detach" {
    const Resolver = @import("../../../services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
    const Document = @import("../../../../editor/common/services/editorDocument.zig").EditorDocument;
    const Client = struct {
        seen: [2]?*Document = .{ null, null },
        count: usize = 0,

        fn attach(self: *@This(), document: *Document) void {
            if (self.count < self.seen.len) self.seen[self.count] = document;
            self.count += 1;
        }
    };
    const allocator = std.testing.allocator;
    var queue: @import("../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    var resolver = Resolver.init(allocator, std.testing.io, &queue);
    defer resolver.deinit();
    var restored = try resolver.createResolvedModelReference(try std.Uri.parse("test:/restored.json"), "restored.json", "{}", true);
    defer restored.dispose();
    const models = resolver.modelService();
    const before = models.on_model_added.listenerCount();
    var client = Client{};
    {
        const subscription = try documents.observeDocuments(models, allocator, &client, Client.attach);
        defer subscription.dispose();
        try std.testing.expectEqual(before + 1, models.on_model_added.listenerCount());
        try std.testing.expectEqual(1, client.count);
        try std.testing.expectEqual(Resolver.documentOf(restored), client.seen[0].?);
        var live = try resolver.createResolvedModelReference(try std.Uri.parse("test:/live.md"), "live.md", "# Live", true);
        defer live.dispose();
        try std.testing.expectEqual(2, client.count);
        try std.testing.expectEqual(Resolver.documentOf(live), client.seen[1].?);

        const model = live.object.textEditorModel;
        const simple = model.isForSimpleWidget;
        model.isForSimpleWidget = true;
        defer model.isForSimpleWidget = simple;
        try models.on_model_added.fire(live.object);
        try std.testing.expectEqual(2, client.count);
    }
    try std.testing.expectEqual(before, models.on_model_added.listenerCount());
    var later = try resolver.createResolvedModelReference(try std.Uri.parse("test:/after.md"), "after.md", "", true);
    defer later.dispose();
    try std.testing.expectEqual(2, client.count);
}

test "documentsAndEditors: stable editor ids, zero-based columns and real viewport ranges" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "first\nsecond\nthird\n", "visible.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try documents.editorAddData(
        a,
        "editor-7",
        editor.model,
        .{ .tab_size = 4, .indent_size = 4, .insert_spaces = true },
        &.{},
        Range.init(2, 1, 2, editor.model.getLineMaxColumn(2)),
        0,
    );
    try std.testing.expectEqualStrings("editor-7", data.object.get("id").?.string);
    try std.testing.expectEqual(@as(i64, 0), data.object.get("editorPosition").?.integer);
    const visible = data.object.get("visibleRanges").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), visible.len);
    try std.testing.expectEqual(@as(i64, 2), visible[0].object.get("startLineNumber").?.integer);
    try std.testing.expectEqual(@as(i64, 2), visible[0].object.get("endLineNumber").?.integer);

    const added = [_]std.json.Value{data};
    const removed = [_][]const u8{"editor-old"};
    const delta = try documents.editorStateDelta(a, &added, &removed, true, "editor-7");
    try std.testing.expectEqualStrings("editor-old", delta.object.get("removedEditors").?.array.items[0].string);
    try std.testing.expectEqualStrings("editor-7", delta.object.get("addedEditors").?.array.items[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("editor-7", delta.object.get("newActiveEditor").?.string);

    const only_removed = try documents.editorStateDelta(a, &.{}, &removed, true, null);
    try std.testing.expect(only_removed.object.get("newActiveEditor").? == .null);
}
