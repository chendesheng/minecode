// Port of `src/vs/workbench/contrib/bulkEdit/browser/bulkTextEdits.ts`.
// Model references resolve on the dispatcher; the entire text-edit group is
// validated before any model mutation. UTF-16 DTO ranges are converted only
// against their resolved models. An editor edit task keeps a detachable
// reference to its initiating editor and rechecks model identity after the
// asynchronous resource acquisition, as upstream does.
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const languages = @import("../../../../editor/common/languages.zig");
const model_types = @import("../../../../editor/common/model.zig");
const TextModel = @import("../../../../editor/common/model/textModel.zig").TextModel;
const range_mod = @import("../../../../editor/common/core/range.zig");
const Range = range_mod.Range;
const Selection = @import("../../../../editor/common/core/selection.zig").Selection;
const String = @import("../../../../base/common/strings.zig").String;
const UndoRedoGroup = @import("../../../../platform/undoRedo/common/undoRedo.zig").UndoRedoGroup;
const UndoRedoService = @import("../../../../platform/undoRedo/common/undoRedoService.zig").UndoRedoService;
const UndoRedoSource = @import("../../../../platform/undoRedo/common/undoRedo.zig").UndoRedoSource;
const edit_stack = @import("../../../../editor/common/model/editStack.zig");
const cancellation = @import("../../../../base/common/cancellation.zig");
const Disposable = cancellation.IDisposable;
const resolver = @import("../../../../editor/common/services/resolverService.zig");
const uri_util = @import("../../../../base/common/stdUri.zig");
const columns = @import("../../../../base/common/utf16Position.zig");
const bulk = @import("../../../../editor/browser/services/bulkEditService.zig");
const SnippetParser = @import("../../../../editor/contrib/snippet/browser/snippetParser.zig");
const Edit = languages.WorkspaceTextEdit;
const editor_mod = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = editor_mod.Editor;
const SnippetController2 = @import("../../../../editor/contrib/snippet/browser/snippetController2.zig").SnippetController2;
const SnippetEdit = @import("../../../../editor/contrib/snippet/browser/snippetSession.zig").SnippetEdit;

pub const ModelEditTask = struct {
    owner: *BulkTextEdits,
    resource: std.Uri,
    key: []const u8,
    edits: std.ArrayList(Edit) = .empty,
    reference: ?resolver.ModelReference = null,
    pending: ?resolver.ModelReferenceRequest = null,
    done: bool = false,
    operations: []model_types.IdentifiedSingleEditOperation = &.{},
    editor_edits: []editor_mod.TextEdit = &.{},
    snippet_edits: []SnippetEdit = &.{},
    eol: ?@import("../../../../editor/common/core/misc/eolCounter.zig").EOL = null,
    before_selections: ?[]Selection = null,

    fn modelReady(context: *anyopaque, result: resolver.ModelReferenceResult) void {
        const self: *ModelEditTask = @ptrCast(@alignCast(context));
        const owner = self.owner;
        self.pending = null;
        self.done = true;
        switch (result) {
            .failure => |err| owner.failure = err,
            .resolved => |reference| self.reference = reference,
        }
        owner.remaining -= 1;
        if (!owner.starting and !owner.canceled and owner.remaining == 0) owner.finish();
    }

    fn prepare(self: *ModelEditTask) !void {
        const reference = self.reference orelse return error.TextModelMissing;
        if (reference.object.isReadonly()) return error.ReadOnlyResource;
        const model = reference.object.textEditorModel;
        const a = self.owner.arena.allocator();
        if (self.getEditor()) |editor| {
            const selections = try editor.getSelections();
            defer editor.allocator.free(selections);
            self.before_selections = try a.dupe(Selection, selections);
        }
        var operations: std.ArrayList(model_types.IdentifiedSingleEditOperation) = .empty;
        var editor_edits: std.ArrayList(editor_mod.TextEdit) = .empty;
        var snippet_edits: std.ArrayList(SnippetEdit) = .empty;
        var has_snippets = false;
        for (self.edits.items) |edit| {
            if (edit.version_id) |version| if (model.getVersionId() != version) return error.ModelVersionMismatch;
            if (edit.eol) |eol| self.eol = eol;
            if (edit.range == null and edit.text.len == 0) continue;
            const range = if (edit.range) |value| if (edit.column_encoding == .utf16) try convertRange(model, value) else value else model.getFullModelRange();
            const normalized = model.validateRange(range);
            if (normalized.startLineNumber == normalized.endLineNumber and normalized.startColumn == normalized.endColumn and edit.text.len == 0) continue;
            const text = if (edit.insert_as_snippet) try SnippetParser.asInsertText(a, edit.text) else edit.text;
            try operations.append(a, .init(normalized, String.initBorrowed(text)));
            if (self.before_selections != null) {
                try editor_edits.append(a, .{ .range = normalized, .text = text });
                has_snippets = has_snippets or edit.insert_as_snippet;
                try snippet_edits.append(a, .{
                    .range = normalized,
                    .template = if (edit.insert_as_snippet) edit.text else try SnippetParser.escape(a, edit.text),
                    .keep_whitespace = edit.keep_whitespace,
                });
            }
        }
        support_sort.stable(model_types.IdentifiedSingleEditOperation, operations.items, {}, struct {
            fn less(_: void, left: model_types.IdentifiedSingleEditOperation, right: model_types.IdentifiedSingleEditOperation) bool {
                return range_mod.compareRangesUsingStarts(&left.range, &right.range) < 0;
            }
        }.less);
        for (operations.items[0..operations.items.len -| 1], operations.items[@min(operations.items.len, 1)..]) |left, right| {
            if (range_mod.areIntersecting(&left.range, &right.range)) return error.OverlappingEdits;
        }
        self.operations = operations.items;
        self.editor_edits = editor_edits.items;
        if (has_snippets) self.snippet_edits = snippet_edits.items;
    }

    fn getBeforeCursorState(self: *ModelEditTask) ?[]Selection {
        return if (self.getEditor() != null) self.before_selections else null;
    }

    fn getEditor(self: *ModelEditTask) ?*Editor {
        const editor = self.owner.editor_target.editor orelse return null;
        const model = if (self.reference) |reference| reference.object.textEditorModel else return null;
        if (editor.isReadOnly() or editor.getModel() != model) return null;
        return editor;
    }

    fn isNoOp(self: *ModelEditTask) bool {
        return self.operations.len == 0 and (self.eol == null or self.eol.? == self.reference.?.object.textEditorModel.getEOL());
    }

    fn apply(self: *ModelEditTask, group: *UndoRedoGroup) !void {
        const model = self.reference.?.object.textEditorModel;
        if (self.operations.len > 0) {
            if (self.getEditor()) |editor| {
                const snippet = editor.getContribution(SnippetController2);
                if (snippet != null and self.snippet_edits.len > 0) {
                    try snippet.?.apply(self.snippet_edits, .{ .undo_stop_before = false, .undo_stop_after = false, .undo_group = group });
                } else if (self.editor_edits.len > 0) {
                    const positions = try editor.applyTextEditsWithPositionsWithOptions(self.editor_edits, .{ .undo_stop_before = false, .undo_group = group });
                    editor.allocator.free(positions);
                } else {
                    _ = try model.pushEditOperations(null, self.operations, null, group);
                }
            } else {
                _ = try model.pushEditOperations(null, self.operations, null, group);
            }
        }
        if (self.eol) |eol| try model.pushEOLWithGroup(eol, group);
    }
};

pub fn convertRange(model: *TextModel, range: Range) !Range {
    const start_line = try model.getLineContent(range.startLineNumber);
    defer start_line.deinit();
    const end_line = try model.getLineContent(range.endLineNumber);
    defer end_line.deinit();
    return .init(range.startLineNumber, columns.columnForUtf16Offset(start_line.items, range.startColumn), range.endLineNumber, columns.columnForUtf16Offset(end_line.items, range.endColumn));
}

pub const EditorEditTarget = struct {
    editor: ?*Editor = null,
    dispose_listener: ?usize = null,

    pub fn attach(self: *EditorEditTarget, editor: ?*Editor) !void {
        const target = editor orelse return;
        if (target.isReadOnly()) return;
        self.dispose_listener = try target.on_will_dispose.listen(self, onDisposed);
        self.editor = target;
    }

    pub fn deinit(self: *EditorEditTarget) void {
        if (self.editor) |editor| if (self.dispose_listener) |id| editor.on_will_dispose.unlisten(id);
        self.editor = null;
        self.dispose_listener = null;
    }

    fn onDisposed(_: void, self: *EditorEditTarget) !void {
        self.deinit();
    }
};

pub const BulkTextEdits = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    resolver_service: resolver.ITextModelService,
    tasks: std.ArrayList(*ModelEditTask) = .empty,
    listener: bulk.EditListener,
    reporter: bulk.ResourceReporter,
    undo_group: *UndoRedoGroup,
    undo_service: *UndoRedoService,
    undo_source: ?*UndoRedoSource,
    label: []const u8,
    code: []const u8,
    editor_target: *EditorEditTarget,
    remaining: usize = 0,
    edit_count: usize = 0,
    starting: bool = true,
    canceled: bool = false,
    finished: bool = false,
    parent_listener: ?Disposable = null,
    failure: ?anyerror = null,
    cancel_notify: bool = false,
    detached: bool = false,

    pub fn start(allocator: Allocator, service: resolver.ITextModelService, undo_service: *UndoRedoService, edits: []const bulk.ResourceEdit, options: bulk.IBulkEditOptions, group: *UndoRedoGroup, editor_target: *EditorEditTarget, reporter: bulk.ResourceReporter, listener: bulk.EditListener) !?Disposable {
        try options.token.throwIfCancellationRequested();
        const self = try allocator.create(BulkTextEdits);
        self.* = .{ .allocator = allocator, .arena = .init(allocator), .resolver_service = service, .listener = listener, .reporter = reporter, .undo_group = group, .undo_service = undo_service, .undo_source = options.undo_redo_source, .label = options.label orelse "Workspace Edit", .code = options.code orelse "undoredo.workspaceEdit", .editor_target = editor_target };
        errdefer self.destroy();
        const a = self.arena.allocator();
        var groups: std.StringHashMapUnmanaged(*ModelEditTask) = .empty;
        for (edits) |resource_edit| {
            const edit = switch (resource_edit) {
                .text => |edit| edit,
                .file => return error.UnsupportedResourceEdit,
            };
            const key = try uri_util.resourceKey(a, edit.resource);
            const entry = try groups.getOrPut(a, key);
            if (!entry.found_existing) {
                const task = try a.create(ModelEditTask);
                task.* = .{ .owner = self, .key = key, .resource = try std.Uri.parse(try uri_util.encodedResource(a, edit.resource)) };
                entry.value_ptr.* = task;
                try self.tasks.append(a, task);
            }
            var owned = edit;
            owned.resource = entry.value_ptr.*.resource;
            owned.text = try a.dupe(u8, edit.text);
            try entry.value_ptr.*.edits.append(a, owned);
            self.edit_count += 1;
        }
        self.remaining = self.tasks.items.len;
        self.parent_listener = try options.token.onCancellationRequested(.{ .context = self, .callbackFn = onCanceled });
        for (self.tasks.items) |task| {
            if (self.canceled) break;
            const pending = self.resolver_service.createModelReference(task.resource, .{ .context = task, .complete = ModelEditTask.modelReady }) catch |err| {
                ModelEditTask.modelReady(task, .{ .failure = err });
                continue;
            };
            if (self.canceled) pending.cancel() else if (!task.done) task.pending = pending;
        }
        self.starting = false;
        if (self.canceled or self.remaining == 0) {
            self.finish();
            return null;
        }
        return Disposable.from(BulkTextEdits, self, dispose);
    }

    fn onCanceled(context: *anyopaque) void {
        const self: *BulkTextEdits = @ptrCast(@alignCast(context));
        self.cancel(true);
    }

    fn dispose(self: *BulkTextEdits) void {
        self.cancel(false);
    }
    fn cancel(self: *BulkTextEdits, notify: bool) void {
        if (self.finished) {
            if (!notify) self.detached = true;
            return;
        }
        if (self.canceled) return;
        self.canceled = true;
        self.cancel_notify = notify;
        for (self.tasks.items) |task| if (task.pending) |pending| {
            pending.cancel();
            task.pending = null;
        };
        if (!self.starting) self.finish();
    }

    fn execute(self: *BulkTextEdits) !bulk.IBulkEditResult {
        if (self.failure) |err| return err;
        if (self.tasks.items.len == 0) return .{ .is_applied = false };
        for (self.tasks.items) |task| try task.prepare();
        if (self.tasks.items.len == 1 and self.tasks.items[0].isNoOp()) return .{ .is_applied = true };
        const a = self.allocator;
        var singles = std.ArrayList(edit_stack.SingleModelEditStackElement).empty;
        defer singles.deinit(a);
        var singles_owned = true;
        defer if (singles_owned) for (singles.items) |*element| element.deinit();
        try singles.ensureTotalCapacity(a, self.tasks.items.len);
        for (self.tasks.items) |task| {
            const model = task.reference.?.object.textEditorModel;
            if (model.getUndoRedoService() != self.undo_service) return error.MismatchedUndoRedoService;
            model.pushStackElement();
            try model.ensureInitialUndoRedoSnapshot();
            singles.appendAssumeCapacity(try edit_stack.SingleModelEditStackElement.init(a, self.label, self.code, model, task.getBeforeCursorState()));
        }
        const element: edit_stack.EditStackElement = if (singles.items.len == 1) blk: {
            const single = try a.create(edit_stack.SingleModelEditStackElement);
            errdefer a.destroy(single);
            single.* = singles.items[0];
            break :blk .{ .single_model = single };
        } else blk: {
            const multi = try a.create(edit_stack.MultiModelEditStackElement);
            errdefer a.destroy(multi);
            multi.* = try edit_stack.MultiModelEditStackElement.init(a, self.label, self.code, singles.items);
            break :blk .{ .multi_model = multi };
        };
        singles_owned = false;
        // The service takes ownership of the element, including on failure.
        try self.undo_service.pushElement(element.platform(), self.undo_group, self.undo_source);
        // ModelEditTask appends to the pre-installed shared undo element;
        // close it only after every model belongs to the same operation.
        defer element.close() catch {};
        for (self.tasks.items) |task| try task.apply(self.undo_group);
        for (self.tasks.items) |task| self.reporter.report(self.reporter.context, &.{task.reference.?.object.textEditorModel.uri()});
        return .{ .is_applied = true, .edited_resources = self.tasks.items.len, .edit_count = self.edit_count };
    }

    fn finish(self: *BulkTextEdits) void {
        self.finished = true;
        const listener = self.listener;
        const result: anyerror!bulk.IBulkEditResult = if (self.canceled) error.CancellationError else self.execute();
        const notify = !self.detached and (!self.canceled or self.cancel_notify);
        self.destroy();
        if (notify) listener.complete(listener.context, result);
    }

    fn destroy(self: *BulkTextEdits) void {
        if (self.parent_listener) |listener| listener.dispose();
        for (self.tasks.items) |task| {
            if (task.pending) |pending| pending.cancel();
            if (task.reference) |*reference| reference.dispose();
        }
        self.arena.deinit();
        self.allocator.destroy(self);
    }
};
