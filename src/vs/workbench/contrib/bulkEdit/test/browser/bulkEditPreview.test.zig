// Port of `src/vs/workbench/contrib/bulkEdit/test/browser/bulkEditPreview.test.ts`.
const std = @import("std");
const ui = @import("ui");
const a = std.testing.allocator;
const BulkFileOperations = @import("../../browser/preview/bulkEditPreview.zig").BulkFileOperations;
const ResourceEdit = @import("../../../../../editor/common/languages.zig").WorkspaceResourceEdit;
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const FileService = @import("../../../../../platform/files/common/fileService.zig").ProviderFileService;

fn uri(value: []const u8) std.Uri {
    return std.Uri.parse(value) catch unreachable;
}

test "BulkEditPreview: one needsConfirmation unchecks all of file" {
    var files = FileService.init(a);
    defer files.deinit();
    const edits = [_]ResourceEdit{
        .{ .file = .{ .new_resource = uri("some:///uri1"), .metadata = .{ .label = "cat1", .needs_confirmation = true } } },
        .{ .file = .{ .old_resource = uri("some:///uri1"), .new_resource = uri("some:///uri2"), .metadata = .{ .label = "cat2", .needs_confirmation = false } } },
    };
    const ops = try BulkFileOperations.create(a, files.interface(), null, &edits);
    defer ops.dispose();
    try std.testing.expectEqual(@as(usize, 1), ops.file_operations.items.len);
    try std.testing.expect(!ops.checked.isChecked(0));
}

test "BulkEditPreview: has categories" {
    var files = FileService.init(a);
    defer files.deinit();
    const edits = [_]ResourceEdit{
        .{ .file = .{ .new_resource = uri("some:///uri1"), .metadata = .{ .label = "uri1", .needs_confirmation = true } } },
        .{ .file = .{ .new_resource = uri("some:///uri2"), .metadata = .{ .label = "uri2", .needs_confirmation = false } } },
    };
    const ops = try BulkFileOperations.create(a, files.interface(), null, &edits);
    defer ops.dispose();
    try std.testing.expectEqual(@as(usize, 2), ops.categories.items.len);
    try std.testing.expectEqualStrings("uri1", ops.categories.items[0].metadata.label);
    try std.testing.expectEqualStrings("uri2", ops.categories.items[1].metadata.label);
}

test "BulkEditPreview: has not categories" {
    var files = FileService.init(a);
    defer files.deinit();
    const edits = [_]ResourceEdit{
        .{ .file = .{ .new_resource = uri("some:///uri1"), .metadata = .{ .label = "uri1", .needs_confirmation = true } } },
        .{ .file = .{ .new_resource = uri("some:///uri2"), .metadata = .{ .label = "uri1", .needs_confirmation = false } } },
    };
    const ops = try BulkFileOperations.create(a, files.interface(), null, &edits);
    defer ops.dispose();
    try std.testing.expectEqual(@as(usize, 1), ops.categories.items.len);
    try std.testing.expectEqualStrings("uri1", ops.categories.items[0].metadata.label);
    try std.testing.expectEqualStrings("uri1", ops.categories.items[0].metadata.label);
}

test "BulkEditPreview: category selection" {
    var files = FileService.init(a);
    defer files.deinit();
    const edits = [_]ResourceEdit{
        .{ .file = .{ .new_resource = uri("some:///uri1"), .metadata = .{ .label = "C1", .needs_confirmation = false } } },
        .{ .text = .{ .resource = uri("some:///uri2"), .text = "foo", .range = Range.init(1, 1, 1, 1), .metadata = .{ .label = "C2", .needs_confirmation = false } } },
    };
    const ops = try BulkFileOperations.create(a, files.interface(), null, &edits);
    defer ops.dispose();
    try std.testing.expect(ops.checked.isChecked(0));
    try std.testing.expect(ops.checked.isChecked(1));
    const original = try ops.getWorkspaceEdit(a);
    try std.testing.expect(!original.owned);
    try std.testing.expect(original.edits.ptr == edits[0..].ptr);
    ops.checked.updateChecked(0, false);
    const filtered = try ops.getWorkspaceEdit(a);
    defer if (filtered.owned) a.free(filtered.edits);
    try std.testing.expect(filtered.owned and filtered.edits.ptr != edits[0..].ptr);
    try std.testing.expectEqual(@as(usize, 2), edits.len);
    try std.testing.expectEqual(@as(usize, 1), filtered.edits.len);
}

test "BulkEditPreview: fix bad metadata" {
    var files = FileService.init(a);
    defer files.deinit();
    const edits = [_]ResourceEdit{
        .{ .file = .{ .new_resource = uri("some:///uri1"), .metadata = .{ .label = "C1", .needs_confirmation = true } } },
        .{ .text = .{ .resource = uri("some:///uri1"), .text = "foo", .range = Range.init(1, 1, 1, 1), .metadata = .{ .label = "C2", .needs_confirmation = false } } },
    };
    const ops = try BulkFileOperations.create(a, files.interface(), null, &edits);
    defer ops.dispose();
    try std.testing.expect(!ops.checked.isChecked(0));
    try std.testing.expect(!ops.checked.isChecked(1));
}

test "BulkEditPreview: rename groups subsequent text edits at the original URI" {
    var files = FileService.init(a);
    defer files.deinit();
    const edits = [_]ResourceEdit{
        .{ .file = .{ .old_resource = uri("some:///old"), .new_resource = uri("some:///new") } },
        .{ .text = .{ .resource = uri("some:///new"), .text = "foo", .range = Range.init(1, 1, 1, 1) } },
    };
    const ops = try BulkFileOperations.create(a, files.interface(), null, &edits);
    defer ops.dispose();
    try std.testing.expectEqual(@as(usize, 1), ops.file_operations.items.len);
    const original = ops.getUriOfEdit(1).?;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    try std.testing.expectEqualStrings("/old", try @import("../../../../../base/common/stdUri.zig").path(original, scratch.allocator()));
    const text = try ops.getFileEdits(a, original);
    defer a.free(text);
    try std.testing.expectEqual(@as(usize, 1), text.len);
    try std.testing.expectEqualStrings("foo", text[0].text);
}

test "BulkEditPreview: model version and content conflicts are recorded without waiting for paint" {
    const Resolver = @import("../../../../services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
    const Queue = @import("../../../../../base/common/windowDispatch.zig").Queue;
    const model_types = @import("../../../../../editor/common/model.zig");
    const String = @import("../../../../../base/common/strings.zig").String;
    var files = FileService.init(a);
    defer files.deinit();
    var queue: Queue = .{ .io = std.testing.io };
    defer queue.deinitWindowEvents();
    var model_resolver = Resolver.init(a, std.testing.io, &queue);
    defer model_resolver.deinit();
    const target = uri("inmemory:/preview.txt");
    var reference = try model_resolver.createResolvedModelReference(target, "preview.txt", "old", false);
    defer reference.dispose();
    const model = reference.object.textEditorModel;
    const edits = [_]ResourceEdit{.{ .text = .{ .resource = target, .range = Range.init(1, 1, 1, 1), .text = "new", .version_id = model.getVersionId() } }};
    const ops = try BulkFileOperations.create(a, files.interface(), model_resolver.modelService(), &edits);
    defer ops.dispose();
    try std.testing.expect(!ops.conflicts.?.hasConflicts());
    var changes = [_]model_types.IdentifiedSingleEditOperation{.init(Range.init(1, 1, 1, 2), String.initBorrowed("n"))};
    _ = try model.applyEdits(&changes, false);
    try std.testing.expect(ops.conflicts.?.hasConflicts());
    try std.testing.expectEqual(@as(usize, 1), ops.conflicts.?.list().len);
    const stale = try BulkFileOperations.create(a, files.interface(), model_resolver.modelService(), &edits);
    defer stale.dispose();
    try std.testing.expect(stale.conflicts.?.hasConflicts());
}

test "BulkEditPreview: file changes conflict only for resources without a live model" {
    const Resolver = @import("../../../../services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
    const Queue = @import("../../../../../base/common/windowDispatch.zig").Queue;
    const MemoryProvider = @import("../../../../../platform/files/common/inMemoryFilesystemProvider.zig").InMemoryFileSystemProvider;
    var memory = try MemoryProvider.init(a, std.testing.io);
    defer memory.deinit();
    var files = FileService.init(a);
    defer files.deinit();
    _ = try files.registerProvider("inmemory", memory.interface());
    var queue: Queue = .{ .io = std.testing.io };
    defer queue.deinitWindowEvents();
    var model_resolver = Resolver.init(a, std.testing.io, &queue);
    defer model_resolver.deinit();
    const target = uri("inmemory:/before%20file.txt");
    const edits = [_]ResourceEdit{.{ .text = .{ .resource = target, .range = Range.init(1, 1, 1, 1), .text = "new" } }};
    const ops = try BulkFileOperations.create(a, files.interface(), model_resolver.modelService(), &edits);
    defer ops.dispose();
    var reference = try model_resolver.createResolvedModelReference(target, "before file.txt", "old", false);
    try files.interface().writeFile(target, "disk", .{ .create = true, .overwrite = true });
    try std.testing.expect(!ops.conflicts.?.hasConflicts());
    reference.dispose();
    for (0..8) |_| _ = queue.dispatch(std.math.maxInt(i64));
    try std.testing.expect(model_resolver.modelService().getModel(target) == null);
    try files.interface().writeFile(target, "disk2", .{ .create = true, .overwrite = true });
    try std.testing.expect(ops.conflicts.?.hasConflicts());
}

test "BulkEditPreview: the registered preview handler owns acceptance before applying workspace text edits" {
    const Resolver = @import("../../../../services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
    const Queue = @import("../../../../../base/common/windowDispatch.zig").Queue;
    const bulk = @import("../../../../../editor/browser/services/bulkEditService.zig");
    const BulkService = @import("../../browser/bulkEditService.zig").BulkEditService;
    const Disposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;
    const Probe = struct {
        callback: ?bulk.PreviewListener = null,
        edits: []const ResourceEdit = &.{},
        result: ?bulk.IBulkEditResult = null,
        failure: ?anyerror = null,
        canceled: bool = false,
        fn preview(context: *anyopaque, edits: []const ResourceEdit, _: bulk.IBulkEditOptions, listener: bulk.PreviewListener) !?Disposable {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.edits = edits;
            self.callback = listener;
            return Disposable.from(@This(), self, cancel);
        }
        fn cancel(self: *@This()) void {
            self.canceled = true;
            self.callback = null;
        }
        fn applied(context: *anyopaque, result: anyerror!bulk.IBulkEditResult) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (result) |value| self.result = value else |err| self.failure = err;
        }
        fn accept(self: *@This(), selected: []const ResourceEdit) void {
            const callback = self.callback.?;
            self.callback = null;
            callback.complete(callback.context, selected);
        }
    };
    var queue: Queue = .{ .io = std.testing.io };
    defer queue.deinitWindowEvents();
    var model_resolver = Resolver.init(a, std.testing.io, &queue);
    defer model_resolver.deinit();
    const target = uri("inmemory:/preview.txt");
    var reference = try model_resolver.createResolvedModelReference(target, "preview.txt", "old", false);
    defer reference.dispose();
    const model = reference.object.textEditorModel;
    var service: BulkService = .{ .allocator = a, .resolver_service = model_resolver.interface(), .undo_redo_service = &(try model_resolver.undoRedoStore()).service };
    const api = service.interface();
    var probe: Probe = .{};
    const first = try api.setPreviewHandler(.{ .context = &probe, .preview = Probe.preview });
    const second = try api.setPreviewHandler(.{ .context = &probe, .preview = Probe.preview });
    defer second.dispose();
    first.dispose();
    try std.testing.expect(api.hasPreviewHandler());
    const edits = [_]ResourceEdit{
        .{ .text = .{ .resource = target, .range = Range.init(1, 1, 1, 2), .text = "b", .metadata = .{ .label = "confirm", .needs_confirmation = true } } },
        .{ .text = .{ .resource = target, .range = Range.init(1, 2, 1, 3), .text = "a" } },
    };
    const listener: bulk.EditListener = .{ .context = &probe, .complete = Probe.applied };
    const pending = try api.apply(.{ .edits = &edits }, .{}, listener);
    try std.testing.expect(pending != null and probe.callback != null);
    {
        const line = try model.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("old", line.items);
    }
    probe.accept(edits[0..1]);
    for (0..8) |_| _ = queue.dispatch(std.math.maxInt(i64));
    try std.testing.expect(probe.result.?.is_applied);
    {
        const line = try model.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("bld", line.items);
    }
    try std.testing.expectEqual(@as(usize, 1), probe.result.?.edit_count);
    probe.result = null;
    const discarded = try api.apply(.{ .edits = &edits }, .{ .show_preview = true }, listener);
    try std.testing.expect(discarded != null);
    probe.accept(&.{});
    try std.testing.expect(!probe.result.?.is_applied);
    {
        const line = try model.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("bld", line.items);
    }
    probe.result = null;
    const canceled = (try api.apply(.{ .edits = &edits }, .{ .show_preview = true }, listener)).?;
    canceled.dispose();
    try std.testing.expect(probe.canceled and probe.callback == null);
    try std.testing.expect(probe.result == null and probe.failure == null);
}

test "BulkEditPreview: checked changes update the same real preview model and leave the original intact" {
    const Resolver = @import("../../../../services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
    const Queue = @import("../../../../../base/common/windowDispatch.zig").Queue;
    const Provider = @import("../../browser/preview/bulkEditPreview.zig").BulkEditPreviewProvider;
    var files = FileService.init(a);
    defer files.deinit();
    var queue: Queue = .{ .io = std.testing.io };
    defer queue.deinitWindowEvents();
    var model_resolver = Resolver.init(a, std.testing.io, &queue);
    defer model_resolver.deinit();
    const target = uri("inmemory:/preview.txt");
    var reference = try model_resolver.createResolvedModelReference(target, "preview.txt", "old", false);
    defer reference.dispose();
    const model = reference.object.textEditorModel;
    const edits = [_]ResourceEdit{
        .{ .text = .{ .resource = target, .range = Range.init(1, 1, 1, 2), .text = "b" } },
        .{ .text = .{ .resource = target, .range = Range.init(1, 2, 1, 3), .text = "a" } },
    };
    const operations = try BulkFileOperations.create(a, files.interface(), model_resolver.modelService(), &edits);
    defer operations.dispose();
    const provider = try Provider.create(a, operations, model_resolver.interface(), model_resolver.modelService(), &queue);
    defer provider.dispose();
    // Drive-letter and UNC paths must remain URI paths after switching the
    // scheme and authority, even when the test runs on a POSIX machine.
    const uri_util = @import("../../../../../base/common/stdUri.zig");
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const arena = scratch.allocator();
    for ([_]struct { native: []const u8, expected: []const u8, key_path: []const u8 }{
        .{ .native = "C:\\Users\\me\\preview.txt", .expected = "/C:/Users/me/preview.txt", .key_path = "/c:/Users/me/preview.txt" },
        .{ .native = "\\\\server\\share\\preview.txt", .expected = "/share/preview.txt", .key_path = "/share/preview.txt" },
    }) |fixture| {
        const original: std.Uri = .{ .scheme = "file", .path = .{ .raw = fixture.native } };
        const preview_uri = try provider.asPreviewUri(original);
        try std.testing.expectEqualStrings(fixture.expected, try uri_util.path(preview_uri, arena));
        const key = try uri_util.resourceKey(arena, preview_uri);
        const parsed = try std.Uri.parse(key);
        try std.testing.expectEqualStrings(try uri_util.authority(preview_uri, arena), try uri_util.authority(parsed, arena));
        // Raw URI components retain the spelling; URI.toString() and the
        // serialized resource key canonicalize drive letters.
        try std.testing.expectEqualStrings(fixture.key_path, try uri_util.path(parsed, arena));
        try std.testing.expectEqualStrings(try uri_util.encodedResource(arena, original), try uri_util.query(preview_uri, arena));
    }
    for (0..16) |_| _ = queue.dispatch(std.math.maxInt(i64));
    try std.testing.expect(provider.ready);
    const resources = try provider.resources(a);
    defer a.free(resources);
    try std.testing.expectEqual(@as(usize, 1), resources.len);
    const preview = model_resolver.modelService().getModel(resources[0].modified.?).?;
    try std.testing.expect(preview.isReadonly());
    {
        const line = try preview.textEditorModel.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("bad", line.items);
    }
    {
        const line = try model.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("old", line.items);
    }
    operations.checked.updateChecked(1, false);
    for (0..16) |_| _ = queue.dispatch(std.math.maxInt(i64));
    try std.testing.expectEqual(preview.textEditorModel, model_resolver.modelService().getModel(resources[0].modified.?).?.textEditorModel);
    {
        const line = try preview.textEditorModel.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("bld", line.items);
    }
    operations.checked.updateChecked(0, false);
    for (0..16) |_| _ = queue.dispatch(std.math.maxInt(i64));
    {
        const line = try preview.textEditorModel.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("old", line.items);
    }
    try std.testing.expect(!operations.conflicts.?.hasConflicts());
}

test "BulkEditPreview: shared tree enforces file/category check state and token-context rows" {
    const Resolver = @import("../../../../services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
    const Queue = @import("../../../../../base/common/windowDispatch.zig").Queue;
    const BulkTree = @import("../../browser/preview/bulkEditTree.zig").BulkEditTree;
    var files = FileService.init(a);
    defer files.deinit();
    var queue: Queue = .{ .io = std.testing.io };
    defer queue.deinitWindowEvents();
    var model_resolver = Resolver.init(a, std.testing.io, &queue);
    defer model_resolver.deinit();
    const target = uri("inmemory:/preview.txt");
    var reference = try model_resolver.createResolvedModelReference(target, "preview.txt", "alpha beta gamma", false);
    defer reference.dispose();
    const edits = [_]ResourceEdit{
        .{ .file = .{ .new_resource = target, .metadata = .{ .label = "Create", .needs_confirmation = true } } },
        .{ .text = .{ .resource = target, .range = Range.init(1, 7, 1, 11), .text = "new", .metadata = .{ .label = "Change" } } },
    };
    const operations = try BulkFileOperations.create(a, files.interface(), model_resolver.modelService(), &edits);
    defer operations.dispose();
    const tree = try BulkTree.create(a, operations, model_resolver.modelService(), false);
    defer tree.dispose();
    var text_element: ?*@import("../../browser/preview/bulkEditTree.zig").Element = null;
    for (tree.tree.view.rendered.items) |node| if (node.element) |element| {
        if (element.* == .text) text_element = element;
    };
    const text = text_element orelse return error.MissingTextEdit;
    try std.testing.expectEqualStrings("alpha ", text.text.prefix);
    try std.testing.expectEqualStrings("beta", text.text.selecting);
    try std.testing.expectEqualStrings("new", text.text.inserting);
    try std.testing.expect(text.isDisabled(operations));
    text.setChecked(operations, true);
    try std.testing.expect(!operations.checked.isChecked(1));
    for (tree.tree.view.rendered.items) |node| if (node.element) |element| {
        if (element.* == .file and element.file.operation.type_mask != 1) {
            element.setChecked(operations, true);
            break;
        }
    };
    try std.testing.expect(operations.checked.isChecked(0));
    try std.testing.expect(operations.checked.isChecked(1));
    try std.testing.expect(!text.isDisabled(operations));
    try tree.setGrouping(true, null);
    try std.testing.expectEqual(@as(usize, 2), tree.tree.count());
    tree.toggleChecked();
    try std.testing.expectEqual(@as(usize, 0), operations.checked.checked_count);
}

test "BulkEditPreview: DOM tree paints checked rows, token context, focus and hover" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 80, .rows = 10 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const Resolver = @import("../../../../services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
    const Queue = @import("../../../../../base/common/windowDispatch.zig").Queue;
    const BulkTree = @import("../../browser/preview/bulkEditTree.zig").BulkEditTree;
    var files = FileService.init(a);
    defer files.deinit();
    var queue: Queue = .{ .io = std.testing.io };
    defer queue.deinitWindowEvents();
    var model_resolver = Resolver.init(a, std.testing.io, &queue);
    defer model_resolver.deinit();
    const target = uri("inmemory:/preview.txt");
    var reference = try model_resolver.createResolvedModelReference(target, "preview.txt", "alpha beta gamma", false);
    defer reference.dispose();
    const edits = [_]ResourceEdit{
        .{ .file = .{ .new_resource = target, .metadata = .{ .label = "Create", .needs_confirmation = true } } },
        .{ .text = .{ .resource = target, .range = Range.init(1, 7, 1, 11), .text = "new", .metadata = .{ .label = "Change" } } },
    };
    const operations = try BulkFileOperations.create(a, files.interface(), model_resolver.modelService(), &edits);
    defer operations.dispose();
    const tree = try BulkTree.create(a, operations, model_resolver.modelService(), true);
    defer tree.dispose();
    try std.testing.expectEqual(@as(usize, 2), tree.tree.count());
    for (tree.tree.view.rendered.items) |node| if (node.element) |element| {
        if (element.* == .file) {
            element.setChecked(operations, true);
            break;
        }
    };
    tree.setFocus(true);
    try tree.body.mount(parent);
    try tree.render(ui.Rect.fromFloats(0, 0, 80, 10), true, null);
    try ui_window.paintFrame();

    const file_row = try ui_window.grid().rowText(a, 0);
    defer a.free(file_row);
    try std.testing.expect(std.mem.indexOf(u8, file_row, "▾") != null);
    try std.testing.expect(std.mem.indexOf(u8, file_row, "☑") != null);
    try std.testing.expect(std.mem.indexOf(u8, file_row, "preview.txt") != null);
    // The first row is selected and the tree is focused, so it paints the
    // active-selection background.
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 55, .g = 55, .b = 61 }), ui_window.grid().bg[ui_window.grid().index(0, 0)]);

    const text_row = try ui_window.grid().rowText(a, 1);
    defer a.free(text_row);
    try std.testing.expect(std.mem.indexOf(u8, text_row, "alpha ") != null);
    const beta_index = std.mem.indexOf(u8, text_row, "beta") orelse return error.MissingSelectingText;
    try std.testing.expect(std.mem.indexOf(u8, text_row, "new") != null);
    // `rowText` covers the full row width, so the glyph index is the cell
    // column of the selecting span.
    try std.testing.expect(ui_window.grid().attrs[ui_window.grid().index(beta_index, 1)] & ui.cell.Attr.strikethrough != 0);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 245, .g = 120, .b = 120 }), ui_window.grid().fg[ui_window.grid().index(beta_index, 1)]);

    // Hover stays in the list model and repaints the token row background.
    try std.testing.expect(tree.handleMouse(&.{ .kind = .move, .x = 5, .y = 1 }));
    try tree.render(ui.Rect.fromFloats(0, 0, 80, 10), true, null);
    try ui_window.paintFrame();
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 42, .g = 45, .b = 46 }), ui_window.grid().bg[ui_window.grid().index(0, 1)]);

    // A narrow row is one inline line: the edit runs keep their paint and the
    // tail ends in the shared text ellipsis instead of a hard cut.
    try ui_window.resize(20, 10);
    try tree.render(ui.Rect.fromFloats(0, 0, 20, 10), true, null);
    try ui_window.paintFrame();
    const narrow_row = try ui_window.grid().rowText(a, 1);
    defer a.free(narrow_row);
    try std.testing.expect(std.mem.indexOf(u8, narrow_row, "beta") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow_row, "\u{2026}") != null);
}

test "BulkEditPreview: pane renders its empty message as DOM" {
    const Pane = @import("../../browser/preview/bulkEditPane.zig").BulkEditPane;
    const Noop = struct {
        fn changed(_: *anyopaque) void {}
        fn finished(_: *anyopaque) void {}
    };
    // Rendering the empty state only touches the pane's own DOM state; the
    // service interfaces are never resolved on this path.
    var ui_window = try ui.Window.init(a, .{ .cols = 48, .rows = 6 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var pane = Pane.init(a, .{
        .files = undefined,
        .models = undefined,
        .text = undefined,
        .editors = undefined,
        .window = undefined,
        .dialogs = undefined,
        .menus = undefined,
        .context_menu = undefined,
    }, .{ .context = undefined, .changed = Noop.changed, .finished = Noop.finished });
    defer pane.deinit();
    try pane.body.mount(parent);
    pane.render(ui.Rect.fromFloats(0, 0, 48, 6), false, null);
    try ui_window.paintFrame();
    const row = try ui_window.grid().rowText(a, 0);
    defer a.free(row);
    try std.testing.expectEqualStrings("Invoke a refactoring to preview changes.", std.mem.trim(u8, row, " "));
    try std.testing.expect(std.mem.indexOf(u8, row, "Apply") == null);
    try std.testing.expect(std.mem.indexOf(u8, row, "Discard") == null);
}

test "BulkEditPreview: mounted Apply and Discard cancel on mismatched release" {
    const BulkEditPane = @import("../../browser/preview/bulkEditPane.zig").BulkEditPane;
    const Resolver = @import("../../../../services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
    const Queue = @import("../../../../../base/common/windowDispatch.zig").Queue;
    const bulk = @import("../../../../../editor/browser/services/bulkEditService.zig");
    const Completion = struct {
        calls: usize = 0,
        edit_count: usize = 0,
        failure: ?anyerror = null,

        fn complete(context: *anyopaque, reply: anyerror![]const ResourceEdit) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            if (reply) |edits| {
                self.edit_count = edits.len;
            } else |err| {
                self.failure = err;
            }
        }
    };
    const Host = struct {
        finished_count: usize = 0,

        fn onFinished(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.finished_count += 1;
        }
        fn onChanged(_: *anyopaque) void {}
    };

    var queue: Queue = .{ .io = std.testing.io };
    defer queue.deinitWindowEvents();
    var files = FileService.init(a);
    defer files.deinit();
    var resolver = Resolver.init(a, std.testing.io, &queue);
    defer resolver.deinit();
    const target = uri("inmemory:/preview.txt");
    var reference = try resolver.createResolvedModelReference(target, "preview.txt", "old", false);
    defer reference.dispose();
    const edits = [_]ResourceEdit{
        .{ .text = .{ .resource = target, .range = Range.init(1, 1, 1, 2), .text = "b" } },
        .{ .text = .{ .resource = target, .range = Range.init(1, 2, 1, 3), .text = "a" } },
    };

    var ui_window = try ui.Window.init(a, .{ .cols = 48, .rows = 8 });
    defer ui_window.deinit();
    const root = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(root);
    var completion: Completion = .{};
    var host: Host = .{};
    var pane = BulkEditPane.init(a, .{
        .files = files.interface(),
        .models = resolver.modelService(),
        .text = resolver.interface(),
        .editors = undefined,
        .window = &queue,
        .dialogs = undefined,
        .menus = undefined,
        .context_menu = undefined,
    }, .{ .context = &host, .changed = Host.onChanged, .finished = Host.onFinished });
    defer pane.deinit();
    const listener: bulk.PreviewListener = .{ .context = &completion, .complete = Completion.complete };

    try pane.mount(root);
    const rect = ui.Rect.fromFloats(0, 0, 48, 8);

    _ = try pane.setInput(&edits, listener);
    for (0..64) |_| _ = queue.dispatch(std.math.maxInt(i64));
    try std.testing.expect(pane.hasInput());
    try std.testing.expect(pane.session.?.tree_view != null);
    pane.render(rect, true, null);
    try ui_window.paintFrame();

    const apply = domElementById(root, "refactorPreview.apply") orelse return error.ExpectedApplyButton;
    const discard = domElementById(root, "refactorPreview.discard") orelse return error.ExpectedDiscardButton;
    const apply_bounds = apply.boundingRect();
    const discard_bounds = discard.boundingRect();
    const y = apply_bounds.y.snap();
    const apply_x = apply_bounds.x.snap() + 1;
    const discard_x = discard_bounds.x.snap() + 1;
    const hit = (try ui_window.elementFromPoint(apply_x, y)) orelse return error.ExpectedMountedButtonText;
    try std.testing.expectEqual(@as(?*ui.Node, apply), hit);
    try std.testing.expect(apply.firstChild() != null and !apply.firstChild().?.isElement());

    // Press Apply and release over Discard. The redraw between the two events
    // replaces the button nodes, but the reserved activation id still cancels.
    var press: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = apply_x, .y = y };
    _ = try ui_window.dispatchMouseAt(&press);
    pane.render(rect, true, null);
    try ui_window.paintFrame();
    try std.testing.expect(pane.hasInput());
    var release_other: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = discard_x, .y = y };
    _ = try ui_window.dispatchMouseAt(&release_other);
    try std.testing.expect(pane.hasInput());
    try std.testing.expectEqual(@as(usize, 0), completion.calls);

    // A complete matching click on Discard discards the still-live session.
    var discard_down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = discard_x, .y = y };
    _ = try ui_window.dispatchMouseAt(&discard_down);
    var discard_up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = discard_x, .y = y };
    _ = try ui_window.dispatchMouseAt(&discard_up);
    try std.testing.expect(!pane.hasInput());
    try std.testing.expectEqual(@as(usize, 1), completion.calls);
    try std.testing.expectEqual(@as(usize, 0), completion.edit_count);
    try std.testing.expect(completion.failure == null);

    completion = .{};
    _ = try pane.setInput(&edits, listener);
    for (0..64) |_| _ = queue.dispatch(std.math.maxInt(i64));
    try std.testing.expect(pane.session.?.tree_view != null);
    pane.render(rect, true, null);
    try ui_window.paintFrame();
    const apply_again = domElementById(root, "refactorPreview.apply") orelse return error.ExpectedApplyButton;
    const discard_again = domElementById(root, "refactorPreview.discard") orelse return error.ExpectedDiscardButton;
    const apply_again_bounds = apply_again.boundingRect();
    const discard_again_bounds = discard_again.boundingRect();
    const row_y = apply_again_bounds.y.snap();
    const apply_again_x = apply_again_bounds.x.snap() + 1;
    const discard_again_x = discard_again_bounds.x.snap() + 1;

    // The reverse mismatch: press Discard and release over Apply.
    var discard_press: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = discard_again_x, .y = row_y };
    _ = try ui_window.dispatchMouseAt(&discard_press);
    var apply_release: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = apply_again_x, .y = row_y };
    _ = try ui_window.dispatchMouseAt(&apply_release);
    try std.testing.expect(pane.hasInput());
    try std.testing.expectEqual(@as(usize, 0), completion.calls);

    // Only the complete matching Apply down/up pair accepts the session.
    var apply_down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = apply_again_x, .y = row_y };
    _ = try ui_window.dispatchMouseAt(&apply_down);
    var apply_up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = apply_again_x, .y = row_y };
    _ = try ui_window.dispatchMouseAt(&apply_up);
    try std.testing.expect(!pane.hasInput());
    try std.testing.expectEqual(@as(usize, 1), completion.calls);
    try std.testing.expectEqual(@as(usize, 2), completion.edit_count);
    try std.testing.expect(completion.failure == null);
    try std.testing.expectEqual(@as(usize, 2), host.finished_count);
}

test "Refactor Preview icon resolves through the registry in both font modes" {
    const views = @import("../../../../common/views.zig");
    const bulk_edit_contribution = @import("../../browser/preview/bulkEdit.contribution.zig");
    const BulkEditPane = @import("../../browser/preview/bulkEditPane.zig").BulkEditPane;
    const icon_registry = @import("../../../../../platform/theme/common/iconRegistry.zig");
    const product = @import("../../../../../workbench/services/themes/browser/productIconThemeData.zig");
    const presentation_mod = @import("../../../../../workbench/services/themes/browser/iconPresentation.zig");
    const codicons = @import("../../../../../base/common/codicons.zig");

    var icon_registry_data = icon_registry.IconRegistry.init(a);
    defer icon_registry_data.deinit();
    try icon_registry_data.seedCatalog();
    var containers = views.ViewContainersRegistry.init(a);
    defer containers.deinit();
    try bulk_edit_contribution.registerViewContainer(&containers, &icon_registry_data);

    const container = containers.get(BulkEditPane.ID).?;
    const refactor_preview = container.icon.?;
    // The contribution carries the registered feature ID, not the raw codicon.
    try std.testing.expectEqualStrings("refactor-preview-view-icon", refactor_preview.theme_icon.id);

    var product_theme = product.ProductIconThemeData.init(a);
    defer product_theme.deinit();
    var presentation = presentation_mod.IconPresentation{ .registry = &icon_registry_data, .product_theme = &product_theme };

    try std.testing.expectEqualStrings("\u{ea61}", presentation.resolve(refactor_preview));
    presentation.font_mode = .plain;
    try std.testing.expectEqualStrings("≋", presentation.resolve(refactor_preview));
    presentation.font_mode = .nerd;

    // A direct product theme override for the feature ID only affects the
    // Refactor Preview panel, not another lightbulb use.
    try product_theme.setIconDefinition("refactor-preview-view-icon", .{ .font_character = "\\eb13" });
    try std.testing.expectEqualStrings("\u{eb13}", presentation.resolve(refactor_preview));

    const code_action_lightbulb = try icon_registry_data.registerIcon(
        "test.code-action-lightbulb",
        .{ .theme_icon = codicons.Codicon.lightbulb },
        null,
    );
    try std.testing.expectEqualStrings("\u{ea61}", presentation.resolve(presentation_mod.Icon.init(code_action_lightbulb, "◉")));
}

fn domElementById(root: *ui.Node, id: []const u8) ?*ui.Node {
    if (root.isElement()) {
        if (root.getAttribute("id")) |value| if (std.mem.eql(u8, value, id)) return root;
    }
    var children = ui.dom.children(root);
    while (children.next()) |child| {
        if (domElementById(child, id)) |found| return found;
    }
    return null;
}
