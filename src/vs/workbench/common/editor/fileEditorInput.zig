// Port of `src/vs/workbench/contrib/files/browser/editors/fileEditorInput.ts`.
//
// Terminal adaptation: the input owns the ported `Editor` (model, undo stack
// and view state) directly, so the workbench editor service, the diff pane and
// the tab shell can depend on a common editor-input contract instead of the
// files contribution. The serializer remains with the contribution in
// `contrib/files/browser/editors/fileEditorInputTerminal.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../base/common/event.zig").Emitter;
const editor_input = @import("./editorInput.zig");
const EditorInput = editor_input.EditorInput;
const GroupIdentifier = editor_input.GroupIdentifier;
const SaveResult = editor_input.SaveResult;
const Editor = @import("../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

pub const FileEditorInput = struct {
    allocator: Allocator,
    base: EditorInput,
    editor: *Editor,
    refs: usize = 1,
    dirty_listener: Emitter(void).ListenerId,

    /// Upstream `FILE_EDITOR_INPUT_ID`.
    pub const TYPE_ID = "workbench.editors.files.fileEditorInput";

    pub fn init(allocator: Allocator, editor: *Editor) !*FileEditorInput {
        const self = try allocator.create(FileEditorInput);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .base = EditorInput.init(allocator, TYPE_ID),
            .editor = editor,
            .dirty_listener = undefined,
        };

        self.base.impl = self;
        self.base.editor_id = "default";
        self.base.resource = editor.path;
        self.base.name = std.fs.path.basename(editor.path);
        // File inputs are editable by default; upstream returns `None` here,
        // not `Readonly`.
        self.base.capabilities = 0;
        self.base.is_dirty_fn = isDirty;
        self.base.save_fn = save;
        self.base.request_save_fn = requestSave;
        self.base.revert_fn = revert;
        self.base.rename_fn = rename;
        self.base.matches_fn = matches;

        self.dirty_listener = try editor.on_did_change_dirty.listen(self, onEditorDirty);
        return self;
    }

    /// A Markdown panel can keep its source document and scroll event source
    /// alive after the file's tab closes.
    pub fn retain(self: *FileEditorInput) *FileEditorInput {
        self.refs += 1;
        return self;
    }

    /// Closes the input and destroys the owned editor. The caller must close
    /// the editor from the group and detach any view first.
    pub fn deinit(self: *FileEditorInput) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        self.editor.on_did_change_dirty.unlisten(self.dirty_listener);
        self.base.dispose();
        self.base.deinit();
        self.editor.deinit();
        self.allocator.destroy(self.editor);
        self.allocator.destroy(self);
    }

    /// Terminal adaptation of upstream `EditorInput.copy()`. Upstream returns
    /// the same input because a `TextFileEditorInput` does not own the editor
    /// pane; here the input owns a text-editor view, so a split copy needs a
    /// new view over the shared `EditorDocument`.
    pub fn copyInput(self: *FileEditorInput) !*FileEditorInput {
        const editor = try Editor.createViewFromEditor(
            self.editor,
            self.editor.screen_width,
            self.editor.screen_height,
        );
        errdefer {
            editor.deinit();
            self.allocator.destroy(editor);
        }
        return FileEditorInput.init(self.allocator, editor);
    }

    pub fn interface(self: *FileEditorInput) *EditorInput {
        return &self.base;
    }

    fn isDirty(base: *const EditorInput) bool {
        const self: *const FileEditorInput = @ptrCast(@alignCast(base.impl.?));
        return self.editor.isDirty();
    }

    fn requestSave(base: *EditorInput, _: GroupIdentifier, completion: ?editor_input.SaveCompletion) !void {
        const self: *FileEditorInput = @ptrCast(@alignCast(base.impl.?));
        const text_file_model = @import("../../services/textfile/common/textFileEditorModel.zig");
        return text_file_model.requestEditorSave(self.editor, completion);
    }

    fn save(base: *EditorInput, group: GroupIdentifier) anyerror!SaveResult {
        _ = group;
        const self: *FileEditorInput = @ptrCast(@alignCast(base.impl.?));
        try self.editor.save();
        return base;
    }

    fn revert(base: *EditorInput, group: GroupIdentifier) anyerror!void {
        _ = group;
        const self: *FileEditorInput = @ptrCast(@alignCast(base.impl.?));
        const TextFileEditorModel = @import("../../services/textfile/common/textFileEditorModel.zig").TextFileEditorModel;
        const model = TextFileEditorModel.fromDocument(self.editor.document) orelse return error.RevertUnsupported;
        try model.revert(false);
    }

    fn rename(_: *EditorInput, _: GroupIdentifier, target: std.Uri) !?@import("./editorInput.zig").MoveResult {
        return .{ .resource = target };
    }

    fn matches(base: *EditorInput, other: *EditorInput) bool {
        if (base == other) return true;
        if (!std.mem.eql(u8, base.type_id, other.type_id)) return false;

        const left = base.resource orelse return false;
        const right = other.resource orelse return false;
        return std.mem.eql(u8, left, right);
    }

    fn onEditorDirty(_: void, self: *FileEditorInput) anyerror!void {
        try self.base.fireDirty();
    }
};
