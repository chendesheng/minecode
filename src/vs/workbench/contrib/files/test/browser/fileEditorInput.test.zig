// Port of src/vs/workbench/contrib/files/test/browser/fileEditorInput.test.ts.
// Exercise the registered input with the native text model and disk services.
const std = @import("std");
const Allocator = std.mem.Allocator;
const editor_input = @import("../../../../common/editor/editorInput.zig");
const text_file = @import("../../../../services/textfile/common/textFileService.zig");
const EditorInput = editor_input.EditorInput;
const TextFileService = text_file.TextFileService;
const factory_mod = @import("../../../../common/editor/editorFactory.zig");

const FileEditorInput = @import("../../../../common/editor.zig").IFileEditorInput;
const FileEditorSerializer = @import("../../browser/editors/fileEditorInputTerminal.zig").FileEditorSerializer;
const TYPE_ID = FileEditorInput.TYPE_ID;
fn openFile(allocator: Allocator, files: *TextFileService, path: []const u8) !*FileEditorInput {
    var registry = factory_mod.EditorFactoryRegistry.init(allocator);
    defer registry.deinit();
    try @import("../../browser/files.contribution.zig").registerFileEditorFactory(&registry);
    const factory = try registry.getFileEditorFactory();
    var loaded = try files.resolve(path, true);
    defer loaded.deinit(allocator);
    const Document = @import("../../../../../editor/common/services/editorDocument.zig").EditorDocument;
    const document = try Document.init(allocator, std.testing.io, path, null, null, &.{ .text = loaded.text, .encoding_name = @tagName(loaded.encoding), .absolute_path = loaded.absolute_path, .disk_version = loaded.disk_version }, null, null);
    defer document.release();
    _ = try @import("../../../../services/textfile/common/textFileEditorModel.zig").TextFileEditorModel.attach(allocator, files, document, null);
    const input = try factory.createFileEditor(allocator, document);
    errdefer input.deinit();
    try std.testing.expect(factory.isFileEditor(&input.base));
    return input;
}

fn setText(input: *FileEditorInput, value: []const u8) !void {
    const model = input.document.model;
    const Edit = @import("../../../../../editor/common/model.zig").IdentifiedSingleEditOperation;
    var edits = [_]Edit{.init(model.getFullModelRange(), .initBorrowed(value))};
    _ = try model.applyEdits(&edits, false);
}

fn expectContents(expected: []const u8, input: *FileEditorInput) !void {
    const text = try input.document.model.getValue(.TextDefined, true);
    defer text.deinit();
    try std.testing.expectEqualStrings(expected, text.items);
}

test "FileEditorInput loads, edits, saves and reverts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const root = buffer[0..root_len];
    const path = try std.fs.path.join(allocator, &.{ root, "file.txt" });
    defer allocator.free(path);

    var files = @import("../../../../../platform/files/common/fileService.zig").DiskFileService.init(allocator, io);
    defer files.deinit();
    var text_files = TextFileService.init(allocator, &files);
    defer text_files.deinit();
    try text_files.write(path, "hello");

    const input = try openFile(allocator, &text_files, path);
    defer input.deinit();
    _ = input.interface();
    try expectContents("hello", input);
    try std.testing.expectEqualStrings("file.txt", input.base.getName());
    try std.testing.expectEqualStrings(path, input.base.resource.?);
    try std.testing.expect(input.document.model.getValueLength(.TextDefined, true) == 5);
    try std.testing.expectEqualStrings("file.txt", input.base.getName());
    try std.testing.expectEqualStrings(root, input.base.getDescription(.LONG).?);
    try std.testing.expectEqual(editor_input.EditorInputCapabilities.None, input.base.capabilities);
    try std.testing.expect(!input.base.isDirty());

    try setText(input, "changed");
    try std.testing.expect(input.base.isDirty());
    try expectContents("changed", input);
    _ = try input.base.save(1);
    try std.testing.expect(!input.base.isDirty());
    const saved = try text_files.read(path, allocator);
    defer allocator.free(saved);
    try std.testing.expectEqualStrings("changed", saved);

    try setText(input, "revert me");
    try input.base.revert(1);
    try expectContents("changed", input);
    try std.testing.expect(!input.base.isDirty());

    const same = try openFile(allocator, &text_files, path);
    defer same.deinit();
    _ = same.interface();
    _ = input.interface();
    const candidate = editor_input.Candidate{ .input = &same.base };
    try std.testing.expect(input.base.matches(candidate));

    const other_path = try std.fs.path.join(allocator, &.{ root, "other.txt" });
    defer allocator.free(other_path);
    const other = try openFile(allocator, &text_files, other_path);
    defer other.deinit();
    _ = other.interface();
    const other_candidate = editor_input.Candidate{ .input = &other.base };
    try std.testing.expect(!input.base.matches(other_candidate));
}

test "FileEditorSerializer round-trips the resource" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const root = buffer[0..root_len];
    const path = try std.fs.path.join(allocator, &.{ root, "serialized.txt" });
    defer allocator.free(path);

    var files = @import("../../../../../platform/files/common/fileService.zig").DiskFileService.init(allocator, io);
    defer files.deinit();
    var text_files = TextFileService.init(allocator, &files);
    defer text_files.deinit();
    const input = try openFile(allocator, &text_files, path);
    defer input.deinit();
    _ = input.interface();
    var serializer = FileEditorSerializer.init(allocator, io, 80, 24);
    defer serializer.deinit();
    const interface = serializer.interface();
    var registry = factory_mod.EditorFactoryRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerEditorSerializer(TYPE_ID, interface);
    const registered = registry.getEditorSerializer(&input.base).?;
    try std.testing.expect(registered.canSerialize(registered.context, &input.base));
    var other = EditorInput.init(allocator, "other");
    defer other.deinit();
    try std.testing.expect(!registered.canSerialize(registered.context, &other));
    const data = (try registered.serialize(registered.context, &input.base, allocator)).?;
    defer allocator.free(data);
    const restored = (try registered.deserialize(registered.context, data)).?;
    const restored_input: *FileEditorInput = @ptrCast(@alignCast(restored.impl.?));
    defer {
        restored_input.deinit();
    }
    try std.testing.expectEqualStrings(path, restored_input.document.path);
}

test "Side-by-side serializer round-trips file inputs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const root = buffer[0..root_len];
    const primary_path = try std.fs.path.join(allocator, &.{ root, "primary.txt" });
    defer allocator.free(primary_path);
    const secondary_path = try std.fs.path.join(allocator, &.{ root, "secondary.txt" });
    defer allocator.free(secondary_path);

    var files = @import("../../../../../platform/files/common/fileService.zig").DiskFileService.init(allocator, io);
    defer files.deinit();
    var text_files = TextFileService.init(allocator, &files);
    defer text_files.deinit();
    const primary = try openFile(allocator, &text_files, primary_path);
    defer primary.deinit();
    _ = primary.interface();
    const secondary = try openFile(allocator, &text_files, secondary_path);
    defer secondary.deinit();
    _ = secondary.interface();

    var file_serializer = FileEditorSerializer.init(allocator, io, 80, 24);
    defer file_serializer.deinit();
    var registry = factory_mod.EditorFactoryRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerEditorSerializer(TYPE_ID, file_serializer.interface());
    var side_serializer = @import("../../../../common/editor/sideBySideEditorInput.zig").SideBySideEditorSerializer.init(allocator, &registry);
    const serializer = side_serializer.interface();

    const composite = try @import("../../../../common/editor/sideBySideEditorInput.zig").SideBySideEditorInput.init(allocator, "custom", "desc", &secondary.base, &primary.base);
    defer composite.destroy();
    try setText(primary, "saved");
    _ = try composite.base.save(1);
    const saved_text = try text_files.read(primary_path, allocator);
    defer allocator.free(saved_text);
    try std.testing.expectEqualStrings("saved", saved_text);
    try setText(primary, "temporary");
    try composite.base.revert(1);
    try expectContents("saved", primary);
    const data = (try serializer.serialize(serializer.context, &composite.base, allocator)).?;
    defer allocator.free(data);
    const restored = (try serializer.deserialize(serializer.context, data)).?;
    const restored_composite = @import("../../../../common/editor/sideBySideEditorInput.zig").is(restored) orelse return error.TestUnexpectedResult;
    const restored_primary: *FileEditorInput = @ptrCast(@alignCast(restored_composite.primary.impl.?));
    const restored_secondary: *FileEditorInput = @ptrCast(@alignCast(restored_composite.secondary.impl.?));
    defer {
        restored_composite.destroy();
        restored_primary.deinit();
        restored_secondary.deinit();
    }
    try std.testing.expectEqualStrings(primary_path, restored_primary.document.path);
    try std.testing.expectEqualStrings(secondary_path, restored_secondary.document.path);
    try std.testing.expectEqualStrings("custom", restored_composite.base.getName());
    try std.testing.expectEqualStrings("desc", restored_composite.base.getDescription(.LONG).?);
}

test "Diff editor serializer round-trips file inputs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const root = buffer[0..root_len];
    const original_path = try std.fs.path.join(allocator, &.{ root, "original.txt" });
    defer allocator.free(original_path);
    const modified_path = try std.fs.path.join(allocator, &.{ root, "modified.txt" });
    defer allocator.free(modified_path);

    var files = @import("../../../../../platform/files/common/fileService.zig").DiskFileService.init(allocator, io);
    defer files.deinit();
    var text_files = TextFileService.init(allocator, &files);
    defer text_files.deinit();
    const original = try openFile(allocator, &text_files, original_path);
    defer original.deinit();
    _ = original.interface();
    const modified = try openFile(allocator, &text_files, modified_path);
    defer modified.deinit();
    _ = modified.interface();

    var file_serializer = FileEditorSerializer.init(allocator, io, 80, 24);
    defer file_serializer.deinit();
    var registry = factory_mod.EditorFactoryRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerEditorSerializer(TYPE_ID, file_serializer.interface());
    const diff_mod = @import("../../../../common/editor/diffEditorInput.zig");
    var serializer = diff_mod.DiffEditorSerializer.init(allocator, &registry);
    const serializer_interface = serializer.interface();

    const diff = try diff_mod.DiffEditorInput.init(allocator, "custom diff", "diff desc", &original.base, &modified.base);
    defer diff.destroy();
    const data = (try serializer_interface.serialize(serializer_interface.context, &diff.base, allocator)).?;
    defer allocator.free(data);
    const restored = (try serializer_interface.deserialize(serializer_interface.context, data)).?;
    const restored_diff = diff_mod.is(restored) orelse return error.TestUnexpectedResult;
    const restored_original: *FileEditorInput = @ptrCast(@alignCast(restored_diff.original.impl.?));
    const restored_modified: *FileEditorInput = @ptrCast(@alignCast(restored_diff.modified.impl.?));
    defer {
        restored_diff.destroy();
        restored_original.deinit();
        restored_modified.deinit();
    }
    try std.testing.expectEqualStrings(original_path, restored_original.document.path);
    try std.testing.expectEqualStrings(modified_path, restored_modified.document.path);
    try std.testing.expectEqualStrings("custom diff", restored_diff.base.getName());
    try std.testing.expectEqualStrings("diff desc", restored_diff.base.getDescription(.LONG).?);
}
