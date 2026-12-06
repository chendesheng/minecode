// TUI adapter for upstream
// `src/vs/workbench/contrib/files/browser/editors/fileEditorInput.ts`.
//
// Restored file inputs retain a shared document until a pane mounts its editor.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../../../base/common/event.zig").Emitter;
const editor_input = @import("../../../../common/editor/editorInput.zig");
const EditorInput = editor_input.EditorInput;
const GroupIdentifier = editor_input.GroupIdentifier;
const SaveResult = editor_input.SaveResult;
const editor_factory = @import("../../../../common/editor/editorFactory.zig");
const IEditorSerializer = editor_factory.IEditorSerializer;
const EditorDocument = @import("../../../../../editor/common/services/editorDocument.zig").EditorDocument;

pub const FileEditorInput = @import("../../../../common/editor/fileEditorInput.zig").FileEditorInput;

/// Serializer for file inputs. Upstream `FileEditorInputSerializer` persists
/// the resource, preferred resource/name/description/encoding/language id; the
/// terminal editor has no separate preferred state yet, so the canonical path
/// is the serialized value. Dirty buffers are not persisted (upstream restores
/// those through working-copy backups, which are not ported).
pub const FileEditorSerializer = struct {
    undo_store: ?*@import("../../../../../editor/common/services/modelService.zig").ModelUndoRedoStore = null,
    allocator: Allocator,
    io: std.Io,
    width: usize,
    height: usize,
    resolved_documents: std.ArrayList(*EditorDocument) = .empty,

    pub fn init(allocator: Allocator, io: std.Io, width: usize, height: usize) FileEditorSerializer {
        return .{
            .allocator = allocator,
            .io = io,
            .width = @max(width, 1),
            .height = @max(height, 1),
        };
    }

    /// During group restoration, inputs in different groups and in a diff
    /// resolve the same actual workspace resource to one document. The cache
    /// holds only a reference for the restore transaction, not a pane.
    pub fn clearResolvedDocuments(self: *FileEditorSerializer) void {
        for (self.resolved_documents.items) |document| document.release();
        self.resolved_documents.clearRetainingCapacity();
    }

    pub fn deinit(self: *FileEditorSerializer) void {
        self.clearResolvedDocuments();
        self.resolved_documents.deinit(self.allocator);
    }

    pub fn interface(self: *FileEditorSerializer) IEditorSerializer {
        return .{
            .context = self,
            .canSerialize = canSerialize,
            .serialize = serialize,
            .deserialize = deserialize,
            .discard_deserialized = discardDeserialized,
        };
    }

    fn discardDeserialized(_: *anyopaque, input: *EditorInput) void {
        const file: *FileEditorInput = @ptrCast(@alignCast(input.impl.?));
        file.deinit();
    }

    fn canSerialize(_: *anyopaque, input: *EditorInput) bool {
        return std.mem.eql(u8, input.type_id, FileEditorInput.TYPE_ID);
    }

    fn serialize(_: *anyopaque, input: *EditorInput, allocator: Allocator) anyerror!?[]const u8 {
        const resource = input.resource orelse return null;
        return try allocator.dupe(u8, resource);
    }

    fn deserialize(context: *anyopaque, data: []const u8) anyerror!?*EditorInput {
        const self: *FileEditorSerializer = @ptrCast(@alignCast(context));
        const text_files = @import("../../../../services/textfile/common/textFileService.zig");
        const document_mod = @import("../../../../../editor/common/services/editorDocument.zig");
        const document = blk: {
            for (self.resolved_documents.items) |document| {
                if (text_files.samePath(self.allocator, self.io, document.path, data)) break :blk document;
            }
            var files = @import("../../../../../platform/files/common/fileService.zig").DiskFileService.init(self.allocator, self.io);
            defer files.deinit();
            var service = text_files.TextFileService.init(self.allocator, &files);
            defer service.deinit();
            var loaded = service.resolve(data, true) catch return null;
            defer loaded.deinit(self.allocator);
            const resolved: document_mod.LoadedText = .{ .text = loaded.text, .encoding_name = @tagName(loaded.encoding), .absolute_path = loaded.absolute_path, .disk_version = loaded.disk_version };
            const created = document_mod.EditorDocument.init(self.allocator, self.io, data, null, null, &resolved, null, self.undo_store) catch return null;
            errdefer created.release();
            try self.resolved_documents.append(self.allocator, created);
            break :blk created;
        };
        const input = try FileEditorInput.init(self.allocator, document);
        return &input.base;
    }
};

test "FileEditorInput exposes path and dirty state" {
    const Editor = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const editor_a = try Editor.createFromText(allocator, io, "alpha", "a.txt", 20, 5);
    defer {
        editor_a.deinit();
        allocator.destroy(editor_a);
    }
    const input_a = try FileEditorInput.init(allocator, editor_a.document);
    defer input_a.deinit();

    const editor_b = try Editor.createFromText(allocator, io, "beta", "b.txt", 20, 5);
    defer {
        editor_b.deinit();
        allocator.destroy(editor_b);
    }
    const input_b = try FileEditorInput.init(allocator, editor_b.document);
    defer input_b.deinit();

    try std.testing.expectEqualStrings("a.txt", input_a.base.getName());
    try std.testing.expectEqualStrings("a.txt", input_a.base.resource.?);
    try std.testing.expect(!input_a.base.isDirty());

    try editor_a.insertText("!");
    try std.testing.expect(input_a.base.isDirty());
    try std.testing.expect(!input_b.base.isDirty());

    try std.testing.expect(input_a.base.matches(.{ .input = &input_b.base }) == false);
    const other_document = try EditorDocument.createFromText(allocator, io, "a.txt", "other content", null);
    defer other_document.release();
    const same_path = try FileEditorInput.init(allocator, other_document);
    defer same_path.deinit();
    try std.testing.expect(input_a.base.matches(.{ .input = &same_path.base }));
}

test "FileEditorInput drives the editor group model" {
    const Editor = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const group_mod = @import("../../../../common/editor/editorGroupModel.zig");

    var group = try group_mod.EditorGroupModel.init(allocator, .{});
    defer group.deinit();

    const editor_a = try Editor.createFromText(allocator, io, "alpha", "a.txt", 30, 6);
    defer {
        editor_a.deinit();
        allocator.destroy(editor_a);
    }
    const input_a = try FileEditorInput.init(allocator, editor_a.document);
    defer input_a.deinit();

    const editor_b = try Editor.createFromText(allocator, io, "beta", "b.txt", 30, 6);
    defer {
        editor_b.deinit();
        allocator.destroy(editor_b);
    }
    const input_b = try FileEditorInput.init(allocator, editor_b.document);
    defer input_b.deinit();

    _ = try group.openEditor(&input_a.base, .{ .pinned = true, .active = true });
    _ = try group.openEditor(&input_b.base, .{ .pinned = true, .active = true });

    try std.testing.expectEqual(@as(usize, 2), group.count());
    try std.testing.expectEqual(&input_b.base, group.activeEditor().?);
    try std.testing.expect(group.isPinned(.{ .editor = &input_a.base }));

    var dirty_events: usize = 0;
    _ = try group.on_did_model_change.listen(&dirty_events, struct {
        fn cb(event: group_mod.GroupModelChangeEvent, count: *usize) anyerror!void {
            if (event == .EDITOR_DIRTY) count.* += 1;
        }
    }.cb);

    try editor_a.insertText("!");
    try std.testing.expectEqual(@as(usize, 1), dirty_events);
    try std.testing.expect(input_a.base.isDirty());

    _ = try group.setActive(&input_a.base);
    try std.testing.expectEqual(&input_a.base, group.activeEditor().?);

    const mru = try group.getEditors(allocator, .MOST_RECENTLY_ACTIVE, false);
    defer allocator.free(mru);
    try std.testing.expectEqual(&input_a.base, mru[0]);
    try std.testing.expectEqual(&input_b.base, mru[1]);

    // Unregister the group's editor listeners before the inputs (and their
    // emitters) are destroyed by the defers below.
    _ = try group.closeEditor(&input_a.base, .UNKNOWN, true);
    _ = try group.closeEditor(&input_b.base, .UNKNOWN, true);
}

test "FileEditorSerializer round-trips a path" {
    const Editor = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var serializer = FileEditorSerializer.init(allocator, io, 20, 5);
    defer serializer.deinit();
    const ser = serializer.interface();

    const editor = try Editor.createFromText(allocator, io, "alpha", "serialized.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const input = try FileEditorInput.init(allocator, editor.document);
    defer input.deinit();

    try std.testing.expect(ser.canSerialize(ser.context, &input.base));
    const value = (try ser.serialize(ser.context, &input.base, allocator)).?;
    defer allocator.free(@constCast(value));
    try std.testing.expectEqualStrings("serialized.txt", value);

    const restored = (try ser.deserialize(ser.context, value)).?;
    const restored_file: *FileEditorInput = @ptrCast(@alignCast(restored.impl.?));
    defer restored_file.deinit();
    try std.testing.expectEqualStrings("serialized.txt", restored_file.base.resource.?);
    try std.testing.expect(!restored_file.base.isDirty());
}
