// Port of `src/vs/workbench/contrib/files/browser/editors/fileEditorInput.ts`.
//
// Each input retains the shared text document. Editor panes own the mounted views.

const std = @import("std");
const Allocator = std.mem.Allocator;

const editor_input = @import("../../../../common/editor/editorInput.zig");
const EditorInput = editor_input.EditorInput;
const GroupIdentifier = editor_input.GroupIdentifier;
const SaveResult = editor_input.SaveResult;
const EditorDocument = @import("../../../../../editor/common/services/editorDocument.zig").EditorDocument;

const IFileEditorInput = @import("../../../../common/editor.zig").IFileEditorInput;
pub const FileEditorInput = struct {
    input: IFileEditorInput,
    dirty_listener: usize,
    pub const TYPE_ID = IFileEditorInput.TYPE_ID;

    pub fn init(allocator: Allocator, document: *EditorDocument) !*IFileEditorInput {
        const owner = try allocator.create(FileEditorInput);
        errdefer allocator.destroy(owner);
        const self = &owner.input;
        self.* = .{ .base = EditorInput.init(allocator, TYPE_ID), .document = document, .destroy = destroy, .create = init };
        errdefer self.base.deinit();
        owner.dirty_listener = try document.on_did_change_dirty.listen(self, onDocumentDirty);
        self.base.description = std.fs.path.dirname(document.path);
        self.base.impl = self;
        self.base.editor_id = "default";
        self.base.resource = document.path;
        self.base.name = std.fs.path.basename(document.path);
        // File inputs are editable by default; upstream returns `None` here,
        // not `Readonly`.
        self.base.capabilities = 0;
        self.base.is_dirty_fn = isDirty;
        self.base.save_fn = save;
        self.base.request_save_fn = requestSave;
        self.base.revert_fn = revert;
        self.base.rename_fn = rename;
        self.base.matches_fn = matches;

        document.retain();
        return self;
    }

    fn destroy(self: *IFileEditorInput) void {
        const owner: *FileEditorInput = @fieldParentPtr("input", self);
        const allocator = self.base.allocator;
        self.document.on_did_change_dirty.unlisten(owner.dirty_listener);
        self.base.dispose();
        self.base.deinit();
        self.document.release();
        allocator.destroy(owner);
    }

    pub fn isFileEditor(input: *const EditorInput) bool {
        return std.mem.eql(u8, input.type_id, TYPE_ID) and input.impl != null;
    }

    fn isDirty(base: *const EditorInput) bool {
        const self: *const IFileEditorInput = @ptrCast(@alignCast(base.impl.?));
        return self.document.isDirty();
    }

    fn requestSave(base: *EditorInput, _: GroupIdentifier, completion: ?editor_input.SaveCompletion) !void {
        const self: *IFileEditorInput = @ptrCast(@alignCast(base.impl.?));
        const text_file_model = @import("../../../../services/textfile/common/textFileEditorModel.zig");
        return text_file_model.requestDocumentSave(self.document, completion);
    }

    fn save(base: *EditorInput, group: GroupIdentifier) anyerror!SaveResult {
        _ = group;
        const self: *IFileEditorInput = @ptrCast(@alignCast(base.impl.?));
        try self.document.save();
        return base;
    }

    fn revert(base: *EditorInput, group: GroupIdentifier) anyerror!void {
        _ = group;
        const self: *IFileEditorInput = @ptrCast(@alignCast(base.impl.?));
        const TextFileEditorModel = @import("../../../../services/textfile/common/textFileEditorModel.zig").TextFileEditorModel;
        const model = TextFileEditorModel.fromDocument(self.document) orelse return error.RevertUnsupported;
        try model.revert(false);
    }

    fn rename(_: *EditorInput, _: GroupIdentifier, target: std.Uri) !?@import("../../../../common/editor/editorInput.zig").MoveResult {
        return .{ .resource = target };
    }

    fn matches(base: *EditorInput, other: *EditorInput) bool {
        if (base == other) return true;
        if (!std.mem.eql(u8, base.type_id, other.type_id)) return false;

        const left = base.resource orelse return false;
        const right = other.resource orelse return false;
        return std.mem.eql(u8, left, right);
    }

    fn onDocumentDirty(_: void, self: *IFileEditorInput) !void {
        _ = self.retain();
        defer self.deinit();
        self.base.fireDirty() catch {};
    }
};
