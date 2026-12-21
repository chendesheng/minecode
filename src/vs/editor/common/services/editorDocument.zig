// Terminal adaptation of the shared model lifetime in `src/vs/editor/common/services/modelService.ts`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../base/common/event.zig").Emitter;
const Range = @import("../core/range.zig").Range;
const TextModel = @import("../model/textModel.zig").TextModel;
const TextModelCreationOptions = @import("../model.zig").TextModelCreationOptions;
const IdentifiedSingleEditOperation = @import("../model.zig").IdentifiedSingleEditOperation;
const UndoRedoService = @import("../../../platform/undoRedo/common/undoRedoService.zig").UndoRedoService;
const ModelUndoRedoStore = @import("modelService.zig").ModelUndoRedoStore;
const languagesAssociations = @import("languagesAssociations.zig");
const LanguageService = @import("languageService.zig").LanguageService;
const LanguageIdCodec = @import("../languages.zig").LanguageIdCodec;
const language_configuration_registry = @import("../languages/languageConfigurationRegistry.zig");
const LanguageConfigurationService = language_configuration_registry.LanguageConfigurationService;
const InternalModelContentChangeEvent = @import("../textModelEvents.zig").InternalModelContentChangeEvent;
const String = @import("../../../base/common/strings.zig").String;
const std_uri = @import("../../../base/common/stdUri.zig");

pub const DocumentViewObserver = struct {
    context: *anyopaque,
    notify: *const fn (*anyopaque, Event) void,
    apply_language: *const fn (*anyopaque, []const u8) anyerror!void,
    is_writable: *const fn (*anyopaque) bool,

    pub const Event = union(enum) {
        language_changed,
        saved,
        save_failed: anyerror,
        message: []const u8,
        clear_message_prefix: []const u8,
        dirty,
        conflict,
        conflict_cleared,
        start_tracking,
        stop_tracking,
    };
};

pub const ChangeListener = struct {
    context: *anyopaque,
    callback: *const fn (context: *anyopaque) void,
};

const language_catalog = @import("languageCatalog.zig");

pub const FileVersion = @import("../../../platform/files/common/files.zig").FileVersion;

/// Decoded file contents resolved by the workbench for a file-backed
/// document. The editor consumes text only; byte decoding, BOM detection and
/// writing belong to the workbench text-file service.
pub const LoadedText = struct {
    disk_version: ?FileVersion = null,
    text: []const u8,
    /// Workbench encoding identity (`IResourceEncoding` name, e.g. `utf8`).
    encoding_name: []const u8 = "utf8",
    /// Canonical filesystem path used as the model resource.
    absolute_path: []const u8,
};

/// Save result delivered to a workbench working copy or editor input.
pub const SaveCompletion = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!bool) void,
};

/// Workbench-supplied file lifecycle for a file-backed document. Upstream the
/// `TextFileEditorModel` owns these operations; the terminal workbench
/// implements this editor-owned contract so the editor stays independent of
/// the text-file and working-copy services.
pub const FileLifecycle = struct {
    context: *anyopaque,
    request_save: *const fn (*anyopaque, ?SaveCompletion) anyerror!void,
    save: *const fn (*anyopaque) anyerror!void,
    cancel_pending_save: *const fn (*anyopaque) void,
    has_pending_save: *const fn (*anyopaque) bool,
};

/// The shared document behind one or more editor views.
///
/// Upstream splits `TextModel`, the working copy and the editor pane: a split
/// editor opens the same `EditorInput` in two groups and each group creates
/// its own `CodeEditorWidget`/`ViewModel`, while both share the model, undo
/// stack and language services. This port used to fold all of those into
/// `Editor`, so splitting could only move the single editor. `EditorDocument`
/// is the shared half: it owns the model and everything the model references,
/// and each `Editor` is a view over it.
///
/// File inputs, mounted views and model references retain the document. The
/// final release disposes the model, its undo history and file lifecycle.
pub const EditorDocument = struct {
    allocator: Allocator,
    io: Io,
    path: []u8,
    model: *TextModel,
    undo_redo: *UndoRedoService,
    undo_store: ?*ModelUndoRedoStore = null,
    codec: *LanguageIdCodec,
    language_service: *LanguageService,
    language_config_service: *LanguageConfigurationService,
    /// Owns the strings of the configured `files.associations` patterns; the
    /// language service stores slices into this arena.
    associations_arena: std.heap.ArenaAllocator,
    /// Owns language IDs and the language-configuration strings the workbench
    /// catalog loads for this document.
    language_arena: std.heap.ArenaAllocator,
    /// Non-path URI components borrowed by TextModel for virtual resources.
    resource_arena: std.heap.ArenaAllocator,
    /// Workbench-owned bundled and contributed language catalog. Editor-only
    /// documents leave it null and use the model's plaintext defaults.
    catalog: ?*const language_catalog.LanguageCatalog = null,
    catalog_listener: ?@import("../../../base/common/event.zig").SignalSubscription = null,
    catalog_dispose_listener: ?@import("../../../base/common/event.zig").SignalSubscription = null,
    /// Encoding identity of the loaded text. The workbench file lifecycle
    /// detects it while resolving the file and applies it when saving; the
    /// document only exposes it to the editor and workbench status adapter.
    encoding_name: []const u8 = "utf8",
    on_did_change_encoding: Emitter(void),
    on_will_dispose: Emitter(void),
    /// Document-level change notifications. They belong to the shared
    /// document, not any particular editor view that happens to be mounted;
    /// the workbench working copy forwards them to its service. The editor
    /// owns the lists so it never references the workbench working-copy types.
    on_did_change_dirty: Emitter(void),
    dirty_listeners: std.ArrayList(ChangeListener),
    content_listeners: std.ArrayList(ChangeListener),
    save_listeners: std.ArrayList(ChangeListener),
    /// Save/reload owner for a file-backed document, supplied by the
    /// workbench. Null for editor-only and generated documents.
    file_lifecycle: ?FileLifecycle = null,
    /// Platform label service used by snippet variable resolution. It is a
    /// platform contract, not a workbench dependency.
    label_service: ?@import("../../../platform/label/common/label.zig").ILabelService = null,
    dirty_state: bool = false,
    /// Terminal bridge for TextFileEditorModel.doUpdateTextModel: a model
    /// update during resolution must not publish an intermediate dirty state.
    ignore_dirty_on_model_content_change: bool = false,
    /// Alternative version id at the last successful save. Shared by every
    /// view so both split panes flip clean together.
    saved_version: u32,
    disk_version: ?FileVersion = null,
    /// True when the file changed on disk while it had unsaved edits.
    conflict: bool = false,
    /// File backup metadata can arrive before the workbench attaches the
    /// file lifecycle. TextFileEditorModel owns changes and notifications.
    orphaned: bool = false,
    refs: usize,
    views: std.ArrayList(DocumentViewObserver),

    pub fn init(
        allocator: Allocator,
        io: Io,
        path: []const u8,
        text: ?[]const u8,
        catalog: ?*const language_catalog.LanguageCatalog,
        loaded: ?*const LoadedText,
        resource: ?std.Uri,
        undo_store: ?*ModelUndoRedoStore,
    ) !*EditorDocument {
        const path_copy = try allocator.dupe(u8, path);
        errdefer allocator.free(path_copy);

        const codec = try allocator.create(LanguageIdCodec);
        errdefer allocator.destroy(codec);
        codec.* = try LanguageIdCodec.init(allocator);
        errdefer codec.deinit();

        const language_service = try allocator.create(LanguageService);
        errdefer allocator.destroy(language_service);
        language_service.* = LanguageService.init(allocator, codec);
        errdefer language_service.deinit();
        if (catalog) |value| try value.register_languages(value.context, language_service);

        // Path matching goes through the ported language associations, which the
        // service derives from the registered language contributions.
        const path_language = language_service.guessLanguageIdByFilepathOrFirstLine(path, null);
        const language_id = path_language orelse "plaintext";
        try codec.register(language_id);

        var language_arena = std.heap.ArenaAllocator.init(allocator);
        errdefer language_arena.deinit();

        const language_config_service = try allocator.create(LanguageConfigurationService);
        errdefer allocator.destroy(language_config_service);
        language_config_service.* = try LanguageConfigurationService.init(allocator, language_service);
        errdefer language_config_service.deinit();

        const undo_redo = if (undo_store) |store| &store.service else blk: {
            const service = try allocator.create(UndoRedoService);
            service.* = UndoRedoService.init(allocator);
            break :blk service;
        };
        errdefer if (undo_store == null) {
            undo_redo.deinit();
            allocator.destroy(undo_redo);
        };

        var resource_arena = std.heap.ArenaAllocator.init(allocator);
        errdefer resource_arena.deinit();
        var encoding_name: []const u8 = "utf8";
        const model = try createModel(allocator, io, path, language_id, undo_redo, language_service, language_config_service, text, loaded, &encoding_name, resource, resource_arena.allocator());
        errdefer {
            model.deinit();
            allocator.destroy(model);
        }
        const detected = path_language orelse (try guessFromFirstLine(language_service, model)) orelse "plaintext";
        try registerLanguageConfigurationFromCatalog(catalog, language_arena.allocator(), language_service, detected);
        if (!std.mem.eql(u8, language_id, detected)) {
            try codec.register(detected);
            model.setLanguage(detected);
        }
        const self = try allocator.create(EditorDocument);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .path = path_copy,
            .model = model,
            .undo_redo = undo_redo,
            .undo_store = undo_store,
            .codec = codec,
            .language_service = language_service,
            .language_config_service = language_config_service,
            .associations_arena = std.heap.ArenaAllocator.init(allocator),
            .language_arena = language_arena,
            .resource_arena = resource_arena,
            .catalog = catalog,
            .encoding_name = encoding_name,
            .on_did_change_encoding = Emitter(void).init(allocator),
            .on_will_dispose = .init(allocator),
            .on_did_change_dirty = .init(allocator),
            .dirty_listeners = .empty,
            .content_listeners = .empty,
            .save_listeners = .empty,
            .saved_version = model.getAlternativeVersionId(),
            .disk_version = if (loaded) |value| value.disk_version else null,
            .refs = 1,
            .views = .empty,
        };
        try model.onDidChangeLanguage(self, languageChanged);
        try model.onDidChangeContentWithContext(self, contentChanged);
        try self.listenCatalog();
        if (undo_store) |store| {
            store.retain();
            store.onModelCreated(model) catch {};
            self.saved_version = model.getAlternativeVersionId();
        }
        return self;
    }

    fn languageChanged(_: @import("../textModelEvents.zig").ModelLanguageChangedEvent, self: *EditorDocument) anyerror!void {
        self.notifyViews(.language_changed);
    }

    fn contentChanged(_: InternalModelContentChangeEvent, self: *EditorDocument) anyerror!void {
        self.publishDirtyState();
        for (self.content_listeners.items) |listener| listener.callback(listener.context);
    }

    /// Resolve a virtual text resource independently of any mounted editor.
    pub fn createFromText(allocator: Allocator, io: Io, path: []const u8, text: []const u8, resource: ?std.Uri) !*EditorDocument {
        return init(allocator, io, path, text, null, null, resource, null);
    }

    pub fn createFromTextWithUndoStore(allocator: Allocator, io: Io, path: []const u8, text: []const u8, resource: ?std.Uri, store: *ModelUndoRedoStore) !*EditorDocument {
        return init(allocator, io, path, text, null, null, resource, store);
    }

    pub fn setEncoding(self: *EditorDocument, name: []const u8) void {
        if (std.mem.eql(u8, self.encoding_name, name)) return;
        self.encoding_name = name;
        self.on_did_change_encoding.fire({}) catch {};
    }

    pub fn encodingName(self: *const EditorDocument) []const u8 {
        return self.encoding_name;
    }

    pub fn retain(self: *EditorDocument) void {
        self.refs += 1;
    }

    pub fn release(self: *EditorDocument) void {
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        if (self.refs == 0) self.deinit();
    }

    fn deinit(self: *EditorDocument) void {
        std.debug.assert(self.views.items.len == 0);
        // A pending save retains the document, so no file lifecycle job can
        // still reference it here. The workbench file model detaches from
        // `on_will_dispose`.
        self.on_will_dispose.fire({}) catch {};
        self.unlistenCatalog();
        self.on_will_dispose.deinit();
        self.views.deinit(self.allocator);
        self.on_did_change_encoding.deinit();
        self.on_did_change_dirty.deinit();
        self.dirty_listeners.deinit(self.allocator);
        self.content_listeners.deinit(self.allocator);
        self.save_listeners.deinit(self.allocator);
        // Mirror the old single-owner teardown order: registry/arena data
        // before the model, then undo, then the language service and codec.
        self.language_config_service.deinit();
        self.allocator.destroy(self.language_config_service);
        self.language_arena.deinit();
        if (self.undo_store) |store| store.onWillDisposeModel(self.model);
        self.model.deinit();
        self.allocator.destroy(self.model);
        if (self.undo_store) |store| store.release() else {
            self.undo_redo.deinit();
            self.allocator.destroy(self.undo_redo);
        }
        self.resource_arena.deinit();
        self.associations_arena.deinit();
        self.language_service.deinit();
        self.allocator.destroy(self.language_service);
        self.codec.deinit();
        self.allocator.destroy(self.codec);
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    /// Applies configured `files.associations` patterns and re-detects the
    /// shared language when the detected id changes. The association strings
    /// are copied into a document-owned arena because the language service keeps
    /// slices into them.
    pub fn applyFileAssociations(self: *EditorDocument, associations: []const languagesAssociations.ILanguageAssociation) !void {
        _ = self.associations_arena.reset(.retain_capacity);
        const arena = self.associations_arena.allocator();
        self.language_service.clearConfiguredLanguageAssociations();
        for (associations) |association| {
            try self.language_service.registerConfiguredLanguageAssociation(.{
                .id = try arena.dupe(u8, association.id),
                .mime = if (association.mime.len > 0) try arena.dupe(u8, association.mime) else self.language_service.getMimeType(association.id) orelse try std.fmt.allocPrint(arena, "text/x-{s}", .{association.id}),
                .filename = if (association.filename) |value| try arena.dupe(u8, value) else null,
                .extension = if (association.extension) |value| try arena.dupe(u8, value) else null,
                .filepattern = if (association.filepattern) |value| try arena.dupe(u8, value) else null,
                .firstline = association.firstline,
            });
        }

        self.language_service.notifyLanguageChange();
        const language_id = self.language_service.guessLanguageIdByFilepathOrFirstLine(self.path, null) orelse (try guessFromFirstLine(self.language_service, self.model)) orelse "plaintext";
        try self.setLanguage(language_id);
    }

    /// Language belongs to the shared document, including unmounted virtual
    /// models. Mounted code editors consume the same model language change.
    pub fn setLanguage(self: *EditorDocument, language_id: []const u8) !void {
        if (std.mem.eql(u8, language_id, self.model.getLanguageId())) return;
        // The model tokenization part and language codec borrow language IDs.
        // Extension RPC arguments may be released before an untitled model is
        // mounted, so keep the ID in the shared document's lifetime arena.
        const owned = try self.language_arena.allocator().dupe(u8, language_id);
        try registerLanguageConfigurationFromCatalog(self.catalog, self.language_arena.allocator(), self.language_service, owned);
        try self.codec.register(owned);
        self.model.setLanguage(owned);
        try self.applyLanguageToViews(owned);
    }

    /// Applies the catalog configuration for `language_id` to the shared
    /// document language service.
    pub fn applyLanguageConfiguration(self: *EditorDocument, language_id: []const u8) !void {
        try registerLanguageConfigurationFromCatalog(self.catalog, self.language_arena.allocator(), self.language_service, language_id);
    }

    fn listenCatalog(self: *EditorDocument) !void {
        const catalog = self.catalog orelse return;
        errdefer self.unlistenCatalog();
        if (catalog.on_did_change) |event| self.catalog_listener = try event.listenSignal(self, reloadLanguageCatalog);
        if (catalog.on_will_dispose) |event| self.catalog_dispose_listener = try event.listenSignal(self, catalogWillDispose);
    }

    fn unlistenCatalog(self: *EditorDocument) void {
        if (self.catalog_listener) |listener| listener.dispose();
        self.catalog_listener = null;
        if (self.catalog_dispose_listener) |listener| listener.dispose();
        self.catalog_dispose_listener = null;
    }

    fn catalogWillDispose(self: *EditorDocument) !void {
        self.unlistenCatalog();
        self.catalog = null;
    }

    pub fn setLanguageCatalog(self: *EditorDocument, catalog: *const language_catalog.LanguageCatalog) !void {
        if (self.catalog != catalog) {
            self.unlistenCatalog();
            self.catalog = catalog;
            try self.listenCatalog();
        }
        try self.reloadLanguageCatalog();
    }

    fn reloadLanguageCatalog(self: *EditorDocument) !void {
        const catalog = self.catalog orelse return;
        try catalog.register_languages(catalog.context, self.language_service);
        const current = self.model.getLanguageId();
        const guessed = self.language_service.guessLanguageIdByFilepathOrFirstLine(self.path, null) orelse
            (try guessFromFirstLine(self.language_service, self.model)) orelse
            if (self.language_service.isRegisteredLanguageId(current)) current else "plaintext";
        if (std.mem.eql(u8, guessed, current)) {
            try self.applyLanguageConfiguration(guessed);
            try self.applyLanguageToViews(guessed);
        } else try self.setLanguage(guessed);
    }

    pub fn isDirty(self: *const EditorDocument) bool {
        if (self.ignore_dirty_on_model_content_change) return self.dirty_state;
        return self.model.getAlternativeVersionId() != self.saved_version;
    }

    pub fn save(self: *EditorDocument) !void {
        const lifecycle = self.file_lifecycle orelse return error.SaveUnsupported;
        return lifecycle.save(lifecycle.context);
    }

    /// Save/listener ordering stays with the workbench `TextFileEditorModel`;
    /// the document only forwards to its attached file lifecycle.
    pub fn requestSave(self: *EditorDocument, listener: ?SaveCompletion) !void {
        const lifecycle = self.file_lifecycle orelse {
            if (listener) |callback| callback.complete(callback.context, !self.isDirty());
            return;
        };
        return lifecycle.request_save(lifecycle.context, listener);
    }

    pub fn cancelPendingSave(self: *EditorDocument) void {
        const lifecycle = self.file_lifecycle orelse return;
        lifecycle.cancel_pending_save(lifecycle.context);
    }

    pub fn hasPendingSave(self: *const EditorDocument) bool {
        const lifecycle = self.file_lifecycle orelse return false;
        return lifecycle.has_pending_save(lifecycle.context);
    }

    /// Records the alternative version id a completed save wrote and publishes
    /// the clean state to every view and working-copy listener.
    pub fn markSaved(self: *EditorDocument, version: u32) void {
        self.saved_version = version;
        self.clearConflict();
        self.refreshDirtyState();
    }

    /// Notifies save participants that the workbench finished writing this
    /// document, matching `TextFileEditorModel`'s save events.
    pub fn didSave(self: *EditorDocument) void {
        for (self.save_listeners.items) |listener| listener.callback(listener.context);
        self.notifyViews(.saved);
    }

    /// The working-copy owner sets dirty independently of updating the model.
    /// As in TextFileEditorModel.doSetDirty, always record the saved version
    /// and clear conflict flags when setting a clean state.
    pub fn setFileDirty(self: *EditorDocument, dirty: bool) void {
        if (!dirty) {
            self.markSaved(self.model.getAlternativeVersionId());
            return;
        }
        if (!self.isDirty()) self.saved_version = 0;
        self.refreshDirtyState();
    }

    /// Upstream TextFileEditorModel.doUpdateTextModel suppresses dirty tracking
    /// during resolve, then independently sets dirty after updateModel. This
    /// bridge lives here because the terminal document owns that tracking.
    pub fn updateTextEditorModel(self: *EditorDocument, text: []const u8) !void {
        const previous = self.ignore_dirty_on_model_content_change;
        self.ignore_dirty_on_model_content_change = true;
        defer self.ignore_dirty_on_model_content_change = previous;
        @import("modelService.zig").updateModel(self.model, text) catch |err| {
            self.ignore_dirty_on_model_content_change = previous;
            self.refreshDirtyState();
            return err;
        };
    }

    /// A working-copy file-operation result replaces the resolved contents
    /// without clearing the workspace file undo element that caused it.
    pub fn applyFileOperationContents(self: *EditorDocument, text: []const u8, dirty: bool) !void {
        var current = try self.model.getValue(.TextDefined, true);
        defer current.deinit();
        if (!std.mem.eql(u8, current.items, text)) {
            var operations = [_]IdentifiedSingleEditOperation{.init(self.model.getFullModelRange(), if (text.len == 0) null else String.initBorrowed(text))};
            _ = try self.model.applyEdits(&operations, false);
        }
        self.setFileDirty(dirty);
        self.clearConflict();
        self.refreshDirtyState();
    }

    /// Update a generated or virtual resource without replacing the shared
    /// document. All retained editor views observe the model's content event.
    pub fn replaceGeneratedContents(self: *EditorDocument, text: []const u8) !bool {
        var current = try self.model.getValue(.TextDefined, true);
        defer current.deinit();
        if (std.mem.eql(u8, current.items, text)) return false;
        var operations = [_]IdentifiedSingleEditOperation{.init(self.model.getFullModelRange(), if (text.len == 0) null else String.initBorrowed(text))};
        _ = try self.model.applyEdits(&operations, false);
        self.model.clearUndoRedo();
        self.saved_version = self.model.getAlternativeVersionId();
        self.clearConflict();
        self.refreshDirtyState();
        return true;
    }

    /// Apply the worker's minimal changes to the live generated model so
    /// retained decorations and selections outside the edited ranges survive.
    pub fn applyGeneratedEdits(self: *EditorDocument, result: @import("editorWebWorker.zig").MinimalEdits) !bool {
        if (result.changes.len == 0) return false;
        const operations = try self.allocator.alloc(IdentifiedSingleEditOperation, result.changes.len);
        defer self.allocator.free(operations);
        for (result.changes, operations) |change, *operation| {
            const start_offset: usize = @intCast(change.originalStart);
            const end_offset: usize = @intCast(change.getOriginalEnd());
            const start = self.model.getPositionAt(start_offset);
            const end = self.model.getPositionAt(end_offset);
            if (self.model.getOffsetAt(start) != start_offset or self.model.getOffsetAt(end) != end_offset) return self.replaceGeneratedContents(result.text);
            const text = result.text[@intCast(change.modifiedStart)..@intCast(change.getModifiedEnd())];
            operation.* = .init(Range.init(start.lineNumber, start.column, end.lineNumber, end.column), if (text.len == 0) null else String.initBorrowed(text));
        }
        _ = try self.model.applyEdits(operations, false);
        self.model.clearUndoRedo();
        self.saved_version = self.model.getAlternativeVersionId();
        self.clearConflict();
        self.refreshDirtyState();
        return true;
    }

    /// Append to a generated read-only document using the normal content
    /// change event, without replacing previous lines or their selections.
    pub fn appendGeneratedContents(self: *EditorDocument, text: []const u8) !void {
        if (text.len == 0) return;
        const end = self.model.getPositionAt(self.model.getValueLength(.TextDefined, false));
        var operations = [_]IdentifiedSingleEditOperation{.init(Range.init(end.lineNumber, end.column, end.lineNumber, end.column), String.initBorrowed(text))};
        _ = try self.model.applyEdits(&operations, false);
        self.model.clearUndoRedo();
        self.saved_version = self.model.getAlternativeVersionId();
        self.clearConflict();
        self.refreshDirtyState();
    }

    pub fn clearConflict(self: *EditorDocument) void {
        self.conflict = false;
        self.notifyViews(.conflict_cleared);
    }

    pub fn markConflict(self: *EditorDocument) void {
        self.conflict = true;
        self.notifyViews(.conflict);
    }

    pub fn notifyViews(self: *EditorDocument, event: DocumentViewObserver.Event) void {
        for (self.views.items) |view| view.notify(view.context, event);
    }

    pub fn applyLanguageToViews(self: *EditorDocument, language_id: []const u8) !void {
        for (self.views.items) |view| try view.apply_language(view.context, language_id);
    }

    pub fn hasWritableView(self: *const EditorDocument) bool {
        for (self.views.items) |view| if (view.is_writable(view.context)) return true;
        return false;
    }

    pub fn addView(self: *EditorDocument, view: DocumentViewObserver) !void {
        try self.views.append(self.allocator, view);
        if (self.views.items.len >= 2) self.notifyViews(.start_tracking);
    }

    pub fn removeView(self: *EditorDocument, context: *anyopaque) void {
        for (self.views.items, 0..) |candidate, index| {
            if (candidate.context != context) continue;
            _ = self.views.orderedRemove(index);
            break;
        }
        if (self.views.items.len == 1) self.notifyViews(.stop_tracking);
    }

    /// Notifies every view of a shared dirty/save/conflict transition. The
    /// per-editor emitter stays view-local, matching `IWorkingCopy` listeners
    /// that observe the same document through different editor panes.
    fn publishDirtyState(self: *EditorDocument) void {
        const dirty = self.isDirty();
        if (dirty == self.dirty_state) return;
        self.dirty_state = dirty;
        self.on_did_change_dirty.fire({}) catch {};
        for (self.dirty_listeners.items) |listener| listener.callback(listener.context);
    }

    fn refreshDirtyState(self: *EditorDocument) void {
        self.publishDirtyState();
        self.notifyViews(.dirty);
    }
};

fn createModel(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    language_id: []const u8,
    undo_redo: *UndoRedoService,
    language_service: *LanguageService,
    language_configuration_service: *LanguageConfigurationService,
    text: ?[]const u8,
    loaded: ?*const LoadedText,
    encoding_out: *[]const u8,
    resource: ?std.Uri,
    resource_allocator: Allocator,
) !*TextModel {
    const options = TextModelCreationOptions{
        .tabSize = 4,
        .indentSize = .{ .number = 4 },
        .insertSpaces = true,
        .detectIndentation = true,
        .trimAutoWhitespace = true,
        .defaultEOL = .LF,
        .isForSimpleWidget = false,
        .largeFileOptimizations = true,
        // Upstream default: bracket-pair colorization is on unless a setting
        // disables it. `View.rebuild` prepares the AST before decorations and
        // defers the initial build for large documents.
        .bracketPairColorizationOptions = .{ .enabled = true, .independentColorPoolPerBracketType = false },
    };

    // The workbench resolves and decodes files before constructing a
    // document (`LoadedText`). A caller that supplies `text` provides already
    // decoded contents; no disk read or BOM detection happens in the editor.
    var owned_path: ?[]u8 = null;
    defer if (owned_path) |value| allocator.free(value);
    const encoding_name = if (loaded) |value| value.encoding_name else "utf8";
    const absolute_path = if (loaded) |value|
        value.absolute_path
    else blk: {
        owned_path = try modelResourcePath(allocator, io, path);
        break :blk owned_path.?;
    };
    const contents = if (loaded) |value| value.text else text orelse "";
    encoding_out.* = encoding_name;
    var fixed = Io.Reader.fixed(contents);
    const associated = if (resource) |uri| std.Uri{
        .scheme = try resource_allocator.dupe(u8, uri.scheme),
        .user = null,
        .password = null,
        .host = if (uri.host) |host| .{ .raw = try resource_allocator.dupe(u8, try host.toRawMaybeAlloc(resource_allocator)) } else null,
        .port = uri.port,
        .path = .{ .raw = try allocator.dupe(u8, try std_uri.path(uri, resource_allocator)) },
        .query = if (uri.query) |query| .{ .raw = try resource_allocator.dupe(u8, try query.toRawMaybeAlloc(resource_allocator)) } else null,
        .fragment = if (uri.fragment) |fragment| .{ .raw = try resource_allocator.dupe(u8, try fragment.toRawMaybeAlloc(resource_allocator)) } else null,
    } else std.Uri{
        .scheme = "file",
        .user = null,
        .password = null,
        .host = .{ .raw = "" },
        .port = null,
        .path = .{ .raw = try allocator.dupe(u8, absolute_path) },
        .query = null,
        .fragment = null,
    };
    return try TextModel.init(allocator, io, &fixed, language_id, options, associated, undo_redo, language_service, language_configuration_service);
}

/// Canonical path used as the model resource when the caller supplies text
/// instead of a workbench-resolved file. Terminal adaptation: the workbench
/// canonicalizes real files, so this only mirrors that identity for editors
/// constructed directly from text.
pub fn modelResourcePath(allocator: Allocator, io: Io, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolve(allocator, &.{path});
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    if (Io.Dir.cwd().realPathFile(io, path, &buffer)) |length| {
        return allocator.dupe(u8, buffer[0..length]);
    } else |_| {}
    var cwd_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_length = try Io.Dir.cwd().realPathFile(io, ".", &cwd_buffer);
    return std.fs.path.resolve(allocator, &.{ cwd_buffer[0..cwd_length], path });
}

pub fn guessFromFirstLine(service: *LanguageService, model: *TextModel) !?[]const u8 {
    const end = @min(1001, model.getLineMaxColumn(1));
    var line = try model.getValueInRange(Range.init(1, 1, 1, end), null);
    defer line.deinit();
    return service.guessLanguageIdByFilepathOrFirstLine(null, line.items);
}

/// Applies the workbench catalog's configuration for one language. The
/// catalog owns JSONC parsing and grammar registration; the document owns the
/// resulting `ILanguageService` entry and the configuration's regex lifetime.
fn registerLanguageConfigurationFromCatalog(
    catalog: ?*const language_catalog.LanguageCatalog,
    arena: Allocator,
    service: *LanguageService,
    language_id: []const u8,
) !void {
    const value = catalog orelse return;
    const config = (try value.configure_language(value.context, arena, language_id)) orelse {
        service.unregisterLanguageConfiguration(language_id);
        return;
    };
    var owned = config;
    errdefer owned.deinit();
    try service.registerLanguageConfiguration(language_id, owned);
}
