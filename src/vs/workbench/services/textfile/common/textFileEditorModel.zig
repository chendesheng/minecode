// Port of `src/vs/workbench/services/textfile/common/textFileEditorModel.ts`:
// the file lifecycle and working copy of an editor document.
//
// Upstream `TextFileEditorModel` owns the `TextModel` and is itself the
// resource working copy. The terminal editor owns the shared
// `EditorDocument` (text, undo, views), so this workbench model attaches to
// that document through the editor-owned `FileLifecycle` contract and owns
// everything file-related: encoding detection, save participants, the
// asynchronous save queue, reload and the `IWorkingCopy` projection. The
// editor never imports this module; the workbench attaches the lifecycle when
// it registers a file-backed document.
// The window deadline queue replaces timeout(100). The registered provider
// runs stat on the worker and resumes on the window before notifying labels.
const files = @import("../../../../platform/files/common/files.zig");
const event = @import("../../../../base/common/event.zig");
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const editor_mod = @import("../../../../editor/common/services/editorDocument.zig");
const EditorDocument = editor_mod.EditorDocument;
const FileVersion = editor_mod.FileVersion;
const text_file = @import("./textFileService.zig");
const encoding_mod = @import("./encoding.zig");
const TextFileService = text_file.TextFileService;
const working_copy = @import("../../workingCopy/common/workingCopy.zig");
const IWorkingCopy = working_copy.IWorkingCopy;
const WorkingCopyListener = working_copy.WorkingCopyListener;
const window_dispatch = @import("../../../../base/common/windowDispatch.zig");

/// Upstream `TEXT_FILE_EDITOR_MODEL_TYPE_ID`.
pub const TYPE_ID = "workbench.editors.files.textFileEditor";

pub const TextFileEditorModel = struct {
    allocator: Allocator,
    text_files: *TextFileService,
    document: *EditorDocument,
    /// Window scheduler used for asynchronous saves. Null keeps saves
    /// synchronous (tests, headless callers).
    window: ?*window_dispatch.Queue,
    preferred_encoding: ?encoding_mod.Encoding = null,
    pending_save: ?*SaveRequest = null,
    queued_save: ?QueuedSave = null,
    saving: bool = false,
    saving_participants: bool = false,
    on_did_change_orphaned: event.Emitter(*TextFileEditorModel),
    on_did_save: event.Emitter(*TextFileEditorModel),
    on_did_revert: event.Emitter(*TextFileEditorModel),
    on_did_save_error: event.Emitter(void),
    save_error_handler: ?SaveErrorHandler = null,
    file_service: ?files.IFileService = null,
    file_listener: ?event.SignalSubscription = null,
    orphan_check: window_dispatch.Task = .{},
    dispose_listener: ?usize = null,
    lifecycle: editor_mod.FileLifecycle = undefined,

    /// Attaches the workbench file lifecycle to a file-backed document.
    /// Attaching twice returns the existing model, matching the resolver's
    /// idempotent `configureDocumentSave`.
    pub fn attach(
        allocator: Allocator,
        text_files: *TextFileService,
        document: *EditorDocument,
        window: ?*window_dispatch.Queue,
    ) !*TextFileEditorModel {
        if (fromDocument(document)) |existing| return existing;
        const self = try allocator.create(TextFileEditorModel);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .text_files = text_files,
            .document = document,
            .window = window,
            .on_did_change_orphaned = .init(allocator),
            .on_did_save = .init(allocator),
            .on_did_revert = .init(allocator),
            .on_did_save_error = .init(allocator),
        };
        errdefer {
            self.on_did_change_orphaned.deinit();
            self.on_did_save.deinit();
            self.on_did_revert.deinit();
            self.on_did_save_error.deinit();
        }
        self.lifecycle = .{
            .context = self,
            .request_save = requestSaveCallback,
            .save = saveCallback,
            .cancel_pending_save = cancelPendingSaveCallback,
            .has_pending_save = hasPendingSaveCallback,
        };
        self.dispose_listener = try document.on_will_dispose.listen(self, onDocumentDispose);
        document.file_lifecycle = self.lifecycle;
        return self;
    }

    pub fn fromDocument(document: *EditorDocument) ?*TextFileEditorModel {
        const lifecycle = document.file_lifecycle orelse return null;
        return @ptrCast(@alignCast(lifecycle.context));
    }

    /// Detaches the workbench lifecycle from a document whose resolver is
    /// shutting down. The document may still be retained by other references,
    /// but file saves are no longer available, matching the old teardown that
    /// cleared the document's text-file service.
    pub fn detach(document: *EditorDocument) void {
        const self = fromDocument(document) orelse return;
        self.destroy();
    }

    pub fn destroy(self: *TextFileEditorModel) void {
        if (self.dispose_listener) |id| {
            self.document.on_will_dispose.unlisten(id);
            self.dispose_listener = null;
        }
        if (self.document.file_lifecycle) |lifecycle| {
            if (lifecycle.context == @as(*anyopaque, @ptrCast(self))) self.document.file_lifecycle = null;
        }
        if (self.file_listener) |listener| listener.dispose();
        self.orphan_check.detach();
        self.on_did_change_orphaned.deinit();
        self.on_did_save.deinit();
        self.on_did_revert.deinit();
        self.on_did_save_error.deinit();
        self.cancelPendingSave();
        self.allocator.destroy(self);
    }

    fn onDocumentDispose(_: void, self: *TextFileEditorModel) !void {
        self.dispose_listener = null;
        self.destroy();
    }

    pub fn bindFileService(self: *TextFileEditorModel, service: files.IFileService) !void {
        if (self.file_listener != null) return;
        self.file_listener = try service.on_did_files_change.listenDisposable(self, onDidFilesChange);
        self.file_service = service;
        self.orphan_check = .{ .queue = self.window, .context = self, .run = validateDeletion };
    }

    fn onDidFilesChange(change: files.FileChangesEvent, self: *TextFileEditorModel) !void {
        const relevant = if (self.isOrphaned()) change.gotAdded() else change.gotDeleted();
        if (!relevant) return;
        const resource = try @import("../../../../base/common/stdUri.zig").encodedResource(self.allocator, self.document.model.uri());
        defer self.allocator.free(resource);
        if (self.isOrphaned()) {
            if (change.contains(resource, &.{.ADDED})) self.setOrphaned(false);
        } else if (change.contains(resource, &.{.DELETED})) {
            // A replace or a spurious network share event can look like a delete.
            const queue = self.window orelse return;
            self.orphan_check.schedule(@import("../../../../base/common/timeCompat.zig").milliTimestamp(queue.workerIo()) + 100);
        }
    }

    fn validateDeletion(context: *anyopaque, _: i64, _: bool) bool {
        const self: *TextFileEditorModel = @ptrCast(@alignCast(context));
        const document = self.document;
        // stat can suspend. The resolver may detach the lifecycle meanwhile.
        document.retain();
        defer document.release();
        const exists = self.file_service.?.exists(document.model.uri());
        if (fromDocument(document) == self) self.setOrphaned(!exists);
        return false;
    }

    pub fn isOrphaned(self: *const TextFileEditorModel) bool {
        return self.document.orphaned;
    }

    pub fn setOrphaned(self: *TextFileEditorModel, orphaned: bool) void {
        if (self.document.orphaned == orphaned) return;
        self.document.orphaned = orphaned;
        self.on_did_change_orphaned.fire(self) catch {};
    }

    pub fn currentEncoding(self: *const TextFileEditorModel) encoding_mod.Encoding {
        return std.meta.stringToEnum(encoding_mod.Encoding, self.document.encodingName()) orelse .utf8;
    }

    pub const EncodingMode = enum { encode, decode };

    /// Port of setEncodingInternal. The shared document owns the encoding
    /// change event and the save queue tracks the encoding of its snapshot.
    pub fn setEncoding(self: *TextFileEditorModel, encoding: encoding_mod.Encoding, mode: EncodingMode) !void {
        if (mode == .decode) {
            if (encoding == self.currentEncoding()) return;
            if (self.isDirty()) return error.DirtyTextDocument;
            const previous = self.preferred_encoding;
            self.preferred_encoding = encoding;
            errdefer self.preferred_encoding = previous;
            return self.forceResolveFromFile();
        }
        self.preferred_encoding = encoding;
        self.document.setEncoding(@tagName(encoding));
        if (!self.isDirty()) self.setDirty(true);
        if (!self.document.conflict) try self.requestSave(null);
    }

    pub fn isDirty(self: *const TextFileEditorModel) bool {
        return self.document.isDirty();
    }

    pub fn save(self: *TextFileEditorModel) !void {
        if (self.pending_save != null) return error.SaveInProgress;
        if (!@import("builtin").is_test) {
            if (self.window) |window| {
                if (window.scheduler != null) return error.AsyncSaveRequired;
            }
        }
        return self.saveSync(.{});
    }

    fn saveSync(self: *TextFileEditorModel, options: SaveOptions) !void {
        self.saveWithIo(self.document.io, options) catch |err| {
            self.handleSaveError(err, options);
            return err;
        };
        self.on_did_save.fire(self) catch {};
    }

    fn saveWithIo(self: *TextFileEditorModel, executor: Io, options: SaveOptions) !void {
        try executor.checkCancel();
        if (self.saving) return error.SaveInProgress;
        self.saving = true;
        defer self.saving = false;
        {
            self.saving_participants = true;
            defer self.saving_participants = false;
            try self.text_files.participateInDocumentSave(self.document.model, executor);
        }
        try executor.checkCancel();
        // A save participant is allowed to modify the live model before the
        // snapshot. Edits made while the detached write is running stay dirty.
        const version = self.document.model.getAlternativeVersionId();
        const encoding = self.currentEncoding();
        if (self.pending_save) |request| {
            request.version = self.document.model.getVersionId();
            request.encoding = encoding;
        }
        const value = try self.document.model.getValue(.TextDefined, true);
        defer value.deinit();
        const path = try self.allocator.dupe(u8, self.document.path);
        defer self.allocator.free(path);
        self.document.disk_version = try window_dispatch.workerCall(executor, writeSnapshot, .{
            window_dispatch.backingIo(executor), path, value.items, encoding, self.document.disk_version, options.ignore_modified_since,
        });

        if (self.currentEncoding() == encoding) self.document.markSaved(version);
        self.setOrphaned(false);
        self.document.didSave();
        self.on_did_save.fire(self) catch {};
    }

    /// Port of `handleSaveError`: mark dirty/conflict state, delegate to the
    /// manager's `saveErrorHandler` (generic notification fallback when none
    /// is installed), then emit `onDidSaveError`.
    fn handleSaveError(self: *TextFileEditorModel, err: anyerror, options: SaveOptions) void {
        self.setDirty(true);
        if (err == error.FileModifiedSince) self.document.markConflict();
        if (self.save_error_handler) |handler| {
            handler.on_save_error(handler.context, err, self, options);
        } else if (self.text_files.notifications) |notifications| {
            const message = std.fmt.allocPrint(self.allocator, "Failed to save '{s}': {s}", .{ std.fs.path.basename(self.document.path), @errorName(err) }) catch return;
            defer self.allocator.free(message);
            notifications.err(.{ .text = message });
        }
        self.on_did_save_error.fire({}) catch {};
    }

    fn writeSnapshot(io: Io, path: []const u8, text: []const u8, encoding: encoding_mod.Encoding, expected: ?FileVersion, ignore_modified_since: bool) !FileVersion {
        const cwd = Io.Dir.cwd();
        var atomic = try cwd.createFileAtomic(io, path, .{ .replace = true });
        defer atomic.deinit(io);
        // The detached worker owns conversion of the immutable UTF-8 snapshot.
        // Hash the encoded stream as it reaches the atomic file, including BOM.
        var source = Io.Reader.fixed(text);
        var destination = atomic.file.writerStreaming(io, &.{});
        var buffer: [8192]u8 = undefined;
        var hashed = destination.interface.hashed(std.hash.Wyhash.init(0), &buffer);
        encoding_mod.toEncodeReadable(&source, &hashed.writer, encoding) catch |err| {
            if (err == error.WriteFailed) return destination.err orelse error.WriteFailed;
            return err;
        };
        hashed.writer.flush() catch return destination.err orelse error.WriteFailed;
        // Windows finalizes the modification time on close and the write-only
        // handle cannot query file attributes. A replace-capable Atomic uses a
        // named temporary file, so stat that snapshot before publishing it.
        atomic.file.close(io);
        atomic.file_open = false;
        const temporary_name = std.fmt.hex(atomic.file_basename_hex);
        const stat = try atomic.dir.statFile(io, &temporary_name, .{});
        const written: FileVersion = .{ .mtime = stat.mtime, .size = stat.size, .content_hash = hashed.hasher.final() };

        // Validate against the resolved version just before publishing. A save
        // can precede delivery of the native change event.
        const current = cwd.openFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (current) |file| {
            try validateWrite(io, file, expected, written, ignore_modified_since);
            try atomic.replace(io);
        } else {
            atomic.link(io) catch |err| switch (err) {
                error.PathAlreadyExists => return error.FileModifiedSince,
                else => return err,
            };
        }
        return written;
    }

    fn validateWrite(io: Io, file: Io.File, expected: ?FileVersion, written: FileVersion, ignore_modified_since: bool) !void {
        defer file.close(io);
        if (ignore_modified_since) return;
        const stat = try file.stat(io);
        const base = expected orelse return;
        if (base.size == stat.size and std.meta.eql(base.mtime, stat.mtime)) return;
        // An external tool may only touch the file, or write exactly what the
        // editor is saving. Compare raw bytes in those ambiguous cases.
        const could_match_base = base.mtime != null and base.size == stat.size;
        if (!could_match_base and stat.size != written.size) return error.FileModifiedSince;
        var hash = std.hash.Wyhash.init(0);
        var buffer: [8192]u8 = undefined;
        var offset: u64 = 0;
        while (offset < stat.size) {
            const count: usize = @intCast(@min(stat.size - offset, buffer.len));
            if (try file.readPositionalAll(io, buffer[0..count], offset) != count) return error.FileModifiedSince;
            hash.update(buffer[0..count]);
            offset += count;
        }
        const actual = hash.final();
        if (could_match_base and base.content_hash == actual) return;
        if (stat.size == written.size and written.content_hash == actual) return;
        return error.FileModifiedSince;
    }

    const SaveListeners = std.ArrayList(editor_mod.SaveCompletion);
    const QueuedSave = struct {
        window: *window_dispatch.Queue,
        listeners: SaveListeners = .empty,
        options: SaveOptions = .{},
    };

    const SaveRequest = struct {
        model: *TextFileEditorModel,
        document: *EditorDocument,
        window: *window_dispatch.Queue,
        listeners: SaveListeners,
        version: u32,
        encoding: encoding_mod.Encoding,
        options: SaveOptions = .{},
        future: Io.Future(anyerror!void),
        completion: window_dispatch.Task,

        fn run(self: *SaveRequest) anyerror!void {
            defer self.completion.post();
            try self.model.saveWithIo(self.window.io, self.options);
        }

        fn complete(context: *anyopaque, _: i64, _: bool) bool {
            const self: *SaveRequest = @ptrCast(@alignCast(context));
            const model = self.model;
            const document = self.document;
            const options = self.options;
            const result: anyerror!bool = if (self.future.await(self.window.io)) !document.isDirty() else |err| err;
            model.pending_save = null;
            const listeners = self.listeners;
            const allocator = document.allocator;
            allocator.destroy(self);
            // The request's retained document survives dirty-state disposal
            // and callbacks that close the final editor.
            defer document.release();
            // Handle completion on the window thread like upstream's post-await
            // continuation; the write worker only performs I/O.
            if (result) |_| {
                model.on_did_save.fire(model) catch {};
            } else |err| {
                model.handleSaveError(err, options);
                if (err != error.FileModifiedSince) document.notifyViews(.{ .save_failed = err });
            }
            const queued = model.queued_save;
            model.queued_save = null;
            var queued_result: ?anyerror!bool = null;
            if (queued) |value| {
                if (result catch false) {
                    queued_result = true;
                } else {
                    model.startSave(value.window, value.listeners, value.options) catch |err| {
                        queued_result = err;
                    };
                }
            }
            deliverSaveListeners(allocator, listeners, result);
            if (queued_result) |value| deliverSaveListeners(allocator, queued.?.listeners, value);
            return true;
        }
    };

    fn deliverSaveListeners(allocator: Allocator, listeners: SaveListeners, result: anyerror!bool) void {
        var owned = listeners;
        defer owned.deinit(allocator);
        for (owned.items) |callback| callback.complete(callback.context, result);
    }

    fn startSave(self: *TextFileEditorModel, queue: *window_dispatch.Queue, listeners: SaveListeners, options: SaveOptions) !void {
        const request = try self.allocator.create(SaveRequest);
        errdefer self.allocator.destroy(request);
        request.* = .{
            .model = self,
            .document = self.document,
            .window = queue,
            .listeners = listeners,
            .version = self.document.model.getVersionId(),
            .encoding = self.currentEncoding(),
            .options = options,
            .future = undefined,
            .completion = .{ .queue = queue, .context = request, .run = SaveRequest.complete, .progress = true },
        };
        request.future = try queue.io.concurrent(SaveRequest.run, .{request});
        self.document.retain();
        self.pending_save = request;
    }

    pub const SaveOptions = struct {
        ignore_modified_since: bool = false,
    };

    pub fn requestSave(self: *TextFileEditorModel, listener: ?editor_mod.SaveCompletion) !void {
        return self.requestSaveWithOptions(.{}, listener);
    }

    /// Port of `TextFileEditorModel.save`: coalesce a save of the current
    /// version with the pending write, queue a newer version behind it, and
    /// refuse recursive saves from a save participant. `ignore_modified_since`
    /// mirrors upstream `ITextFileSaveOptions.ignoreModifiedSince` (Overwrite).
    pub fn requestSaveWithOptions(self: *TextFileEditorModel, options: SaveOptions, listener: ?editor_mod.SaveCompletion) !void {
        if (self.saving_participants) {
            if (listener) |callback| callback.complete(callback.context, !self.isDirty());
            return;
        }
        if (self.pending_save) |request| {
            if (request.version == self.document.model.getVersionId() and request.encoding == self.currentEncoding() and (!options.ignore_modified_since or request.options.ignore_modified_since)) {
                if (listener) |callback| try request.listeners.append(self.allocator, callback);
                return;
            }
            // A changed version (or an overwrite behind a non-overwrite write)
            // is saved after the current disk write.
            if (self.queued_save == null) {
                self.queued_save = .{ .window = request.window, .options = options };
            } else if (options.ignore_modified_since) {
                self.queued_save.?.options.ignore_modified_since = true;
            }
            if (listener) |callback| try self.queued_save.?.listeners.append(self.allocator, callback);
            return;
        }
        if (self.saving) return error.SaveInProgress;
        if (self.window) |queue| {
            if (queue.scheduler != null) {
                var listeners: SaveListeners = .empty;
                errdefer listeners.deinit(self.allocator);
                if (listener) |callback| try listeners.append(self.allocator, callback);
                return self.startSave(queue, listeners, options);
            }
        }
        try self.saveSync(options);
        if (listener) |callback| callback.complete(callback.context, true);
    }

    /// Observe the last explicitly requested write without scheduling another
    /// save of edits made since its snapshot.
    pub fn joinPendingSave(self: *TextFileEditorModel, listener: editor_mod.SaveCompletion) !void {
        if (self.queued_save) |*queued| return queued.listeners.append(self.allocator, listener);
        const pending = self.pending_save orelse return error.NoPendingSave;
        try pending.listeners.append(self.allocator, listener);
    }

    pub fn cancelPendingSave(self: *TextFileEditorModel) void {
        const request = self.pending_save orelse return;
        const allocator = self.allocator;
        const queued = self.queued_save;
        self.queued_save = null;
        self.pending_save = null;
        request.completion.detach();
        request.future.cancel(request.window.io) catch {};
        const listeners = request.listeners;
        allocator.destroy(request);
        // The active save owns a document reference until every listener is
        // notified.
        defer self.document.release();
        deliverSaveListeners(allocator, listeners, error.Canceled);
        if (queued) |value| deliverSaveListeners(allocator, value.listeners, error.Canceled);
    }

    /// Upstream forceResolveFromFile: the terminal's disk service supplies
    /// decoded content. The async watcher delivers it to resolveFromContent
    /// through its existing window completion.
    fn forceResolveFromFile(self: *TextFileEditorModel) !void {
        const options = self.text_files.readEncoding(self.document.path, self.preferred_encoding);
        var content = self.text_files.readWithOptions(self.document.path, self.allocator, options) catch |err| {
            self.setOrphaned(err == error.FileNotFound);
            return err;
        };
        defer content.deinit(self.allocator);
        try self.resolveFromContent(content.text, content.encoding, content.disk_version, false);
    }

    /// Upstream resolveFromContent: the shared terminal text model already
    /// exists. Apply encoding, update it through ModelService, then set dirty
    /// independently, including when the content update is a no-op.
    pub fn resolveFromContent(self: *TextFileEditorModel, text: []const u8, encoding: encoding_mod.Encoding, disk_version: FileVersion, dirty: bool) !void {
        self.setOrphaned(false);
        if (self.preferred_encoding != null) self.preferred_encoding = encoding;
        self.document.setEncoding(@tagName(encoding));
        try self.doUpdateTextModel(text);
        self.document.disk_version = disk_version;
        self.setDirty(dirty);
    }

    fn doUpdateTextModel(self: *TextFileEditorModel, text: []const u8) !void {
        try self.document.updateTextEditorModel(text);
    }

    fn setDirty(self: *TextFileEditorModel, dirty: bool) void {
        self.document.setFileDirty(dirty);
    }

    /// Upstream revert clears flags, forces disk resolution for a hard
    /// revert, ignores a deleted file and restores dirty on other errors.
    /// At this synchronous terminal boundary we defer clearing flags until
    /// a successful read (or FileNotFound), so a failed read never changes
    /// the previous saved version or publishes a spurious dirty event.
    pub fn revert(self: *TextFileEditorModel, soft: bool) !void {
        if (soft) {
            self.setDirty(false);
            self.on_did_revert.fire(self) catch {};
            return;
        }
        self.forceResolveFromFile() catch |err| switch (err) {
            error.FileNotFound => self.setDirty(false),
            else => return err,
        };
        self.on_did_revert.fire(self) catch {};
    }

    fn requestSaveCallback(context: *anyopaque, listener: ?editor_mod.SaveCompletion) anyerror!void {
        const self: *TextFileEditorModel = @ptrCast(@alignCast(context));
        return self.requestSave(listener);
    }
    fn saveCallback(context: *anyopaque) anyerror!void {
        const self: *TextFileEditorModel = @ptrCast(@alignCast(context));
        return self.save();
    }
    fn cancelPendingSaveCallback(context: *anyopaque) void {
        const self: *TextFileEditorModel = @ptrCast(@alignCast(context));
        self.cancelPendingSave();
    }
    fn hasPendingSaveCallback(context: *anyopaque) bool {
        const self: *TextFileEditorModel = @ptrCast(@alignCast(context));
        return self.pending_save != null;
    }

    // -----------------------------------------------------------------------
    // `IWorkingCopy` projection
    // -----------------------------------------------------------------------
    pub fn interface(self: *TextFileEditorModel) IWorkingCopy {
        return workingCopyInterface(self.document);
    }
};

/// Projects a document registered with the workbench through the
/// `IWorkingCopy` contract. The document is the stable identity so split views
/// and repeated registrations resolve to the same registration.
pub fn workingCopyInterface(document: *EditorDocument) IWorkingCopy {
    return .{
        .context = document,
        .resource = wcResource,
        .resource_uri = wcResourceUri,
        .type_id = wcTypeId,
        .name = wcName,
        .is_dirty = wcIsDirty,
        .is_modified = wcIsDirty,
        .backup_fn = wcBackup,
        .restore_backup_fn = wcRestoreBackup,
        .save_fn = wcSave,
        .request_save_fn = wcRequestSave,
        .revert_fn = wcRevert,
        .add_dirty_listener = wcAddDirty,
        .remove_dirty_listener = wcRemoveDirty,
        .add_content_listener = wcAddContent,
        .remove_content_listener = wcRemoveContent,
        .add_save_listener = wcAddSave,
        .remove_save_listener = wcRemoveSave,
    };
}

/// Bridges the workbench save completion used by editor inputs onto the
/// editor-owned save completion of the document's file lifecycle.
pub fn requestDocumentSave(document: *EditorDocument, completion: ?working_copy.SaveCompletion) !void {
    return wcRequestSave(document, completion);
}

fn documentOf(context: *anyopaque) *EditorDocument {
    return @ptrCast(@alignCast(context));
}

fn wcResource(context: *anyopaque) []const u8 {
    return documentOf(context).path;
}
fn wcResourceUri(context: *anyopaque) std.Uri {
    return documentOf(context).model.uri();
}
fn wcTypeId(context: *anyopaque) []const u8 {
    return backupType(documentOf(context));
}
fn wcName(context: *anyopaque) []const u8 {
    return std.fs.path.basename(documentOf(context).path);
}
fn wcIsDirty(context: *anyopaque) bool {
    return documentOf(context).isDirty();
}
pub const BackupMeta = struct {
    encoding: []const u8 = "utf8",
    language: []const u8 = "plaintext",
    disk_version: ?FileVersion = null,
    orphaned: bool = false,
};

/// Port of upstream `ISaveErrorHandler` in
/// `src/vs/workbench/services/textfile/common/textfiles.ts`.
pub const SaveErrorHandler = struct {
    context: *anyopaque,
    on_save_error: *const fn (context: *anyopaque, err: anyerror, model: *TextFileEditorModel, options: TextFileEditorModel.SaveOptions) void,
};

pub const UNTITLED_BACKUP_TYPE = "untitled";

pub fn backupType(document: *const EditorDocument) []const u8 {
    return if (std.mem.eql(u8, document.model.uri().scheme, "untitled")) UNTITLED_BACKUP_TYPE else TYPE_ID;
}

fn wcBackup(context: *anyopaque, a: Allocator) !working_copy.BackupContent {
    const document = documentOf(context);
    const value = try document.model.getValue(.TextDefined, true);
    defer value.deinit();
    const content = try a.dupe(u8, value.items);
    errdefer a.free(content);
    const meta = try std.json.Stringify.valueAlloc(a, BackupMeta{
        .encoding = document.encoding_name,
        .language = document.model.getLanguageId(),
        .disk_version = document.disk_version,
        .orphaned = document.orphaned,
    }, .{});
    return .{ .content = content, .meta = meta };
}

fn wcRestoreBackup(context: *anyopaque, value: @import("../../workingCopy/common/workingCopyBackup.zig").WorkingCopyBackup) !void {
    try restoreBackup(documentOf(context), value);
}

pub fn restoreBackup(document: *EditorDocument, backup: @import("../../workingCopy/common/workingCopyBackup.zig").WorkingCopyBackup) !void {
    // Upstream `IBackupMetaData` has no `conflict` flag: conflict mode is only
    // set by a failed save, never persisted or restored from backups. Older
    // terminal backups may still carry `conflict`; ignore unknown fields.
    const parsed = if (backup.meta) |meta| try std.json.parseFromSlice(BackupMeta, document.allocator, meta, .{ .ignore_unknown_fields = true }) else null;
    defer if (parsed) |metadata| metadata.deinit();
    try document.updateTextEditorModel(backup.content);
    if (parsed) |metadata| {
        const value = metadata.value;
        document.setEncoding(@tagName(std.meta.stringToEnum(encoding_mod.Encoding, value.encoding) orelse .utf8));
        try document.setLanguage(value.language);
        document.disk_version = value.disk_version;
        if (value.orphaned) {
            if (TextFileEditorModel.fromDocument(document)) |model| {
                model.setOrphaned(true);
            } else {
                // FileEditorSerializer restores the document before registration.
                document.orphaned = true;
            }
        }
    }
    document.setFileDirty(true);
}

fn wcSave(context: *anyopaque) !void {
    try documentOf(context).save();
}
fn wcRequestSave(context: *anyopaque, listener: ?working_copy.SaveCompletion) !void {
    const document = documentOf(context);
    const completion = listener orelse return document.requestSave(null);
    const Wrapper = struct {
        allocator: Allocator,
        completion: working_copy.SaveCompletion,

        fn complete(raw_context: *anyopaque, result: anyerror!bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw_context));
            const allocator = self.allocator;
            const callback = self.completion;
            allocator.destroy(self);
            callback.complete(callback.context, result);
        }
    };
    const wrapper = try document.allocator.create(Wrapper);
    wrapper.* = .{ .allocator = document.allocator, .completion = completion };
    errdefer document.allocator.destroy(wrapper);
    return document.requestSave(.{ .context = wrapper, .complete = Wrapper.complete });
}
fn wcRevert(context: *anyopaque, soft: bool) !void {
    const document = documentOf(context);
    if (TextFileEditorModel.fromDocument(document)) |model| return model.revert(soft);
    if (soft) {
        document.setFileDirty(false);
        return;
    }
    return error.RevertUnsupported;
}
fn wcAddDirty(context: *anyopaque, listener: WorkingCopyListener) void {
    documentOf(context).dirty_listeners.append(documentOf(context).allocator, .{ .context = listener.context, .callback = listener.callback }) catch {};
}
fn wcRemoveDirty(context: *anyopaque, listener: WorkingCopyListener) void {
    const document = documentOf(context);
    var index: usize = 0;
    while (index < document.dirty_listeners.items.len) : (index += 1) {
        const current = document.dirty_listeners.items[index];
        if (current.context == listener.context and current.callback == listener.callback) {
            _ = document.dirty_listeners.orderedRemove(index);
            return;
        }
    }
}
fn wcAddContent(context: *anyopaque, listener: WorkingCopyListener) void {
    documentOf(context).content_listeners.append(documentOf(context).allocator, .{ .context = listener.context, .callback = listener.callback }) catch {};
}
fn wcRemoveContent(context: *anyopaque, listener: WorkingCopyListener) void {
    const document = documentOf(context);
    var index: usize = 0;
    while (index < document.content_listeners.items.len) : (index += 1) {
        const current = document.content_listeners.items[index];
        if (current.context == listener.context and current.callback == listener.callback) {
            _ = document.content_listeners.orderedRemove(index);
            return;
        }
    }
}
fn wcAddSave(context: *anyopaque, listener: WorkingCopyListener) void {
    documentOf(context).save_listeners.append(documentOf(context).allocator, .{ .context = listener.context, .callback = listener.callback }) catch {};
}
fn wcRemoveSave(context: *anyopaque, listener: WorkingCopyListener) void {
    const document = documentOf(context);
    var index: usize = 0;
    while (index < document.save_listeners.items.len) : (index += 1) {
        const current = document.save_listeners.items[index];
        if (current.context == listener.context and current.callback == listener.callback) {
            _ = document.save_listeners.orderedRemove(index);
            return;
        }
    }
}
