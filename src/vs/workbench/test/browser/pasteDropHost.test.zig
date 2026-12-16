// Focused end-to-end tests for the terminal paste/drop host:
// `CopyPasteController`/`DropIntoEditorController` plus the Markdown providers
// registered through the shared language-feature service. These exercise the
// same host boundary the workbench installs (`PasteDropHost`), including the
// clipboard metadata round trip that `updatePastedLinks` needs, the media/file
// workspace copies (through the shared bulk file-edit path), the
// update-pasted-links workspace adapter and the quick-pick variant picker.
const ITextModel = @import("../../../editor/common/model.zig").ITextModel;
const editor_all = @import("../../../editor/editor.all.zig");
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const paste_drop_host = @import("../../../editor/contrib/dropOrPasteInto/browser/pasteDropHost.zig");
const PasteDropHost = paste_drop_host.PasteDropHost;
const ClipboardService = @import("../../../platform/clipboard/browser/clipboardService.zig").ClipboardService;
const editor_mod = @import("../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = editor_mod.Editor;
const EditorDocument = editor_mod.EditorDocument;
const TextModel = @import("../../../editor/common/model/textModel.zig").TextModel;
const model_mod = @import("../../../editor/common/model.zig");
const String = @import("../../../base/common/strings.zig").String;
const Position = @import("../../../editor/common/core/position.zig").Position;
const Range = @import("../../../editor/common/core/range.zig").Range;
const languages = @import("../../../editor/common/languages.zig");
const language_features_service = @import("../../../editor/common/services/languageFeaturesService.zig").LanguageFeaturesService;
const data_transfer = @import("../../../base/common/dataTransfer.zig");
const bulk_edit = @import("../../../editor/browser/services/bulkEditService.zig");
const std_uri = @import("../../../base/common/stdUri.zig");
const snippet_parser = @import("../../../editor/contrib/snippet/browser/snippetParser.zig");
const cancellation = @import("../../../base/common/cancellation.zig");
const IDisposable = @import("../../../base/common/lifecycle.zig").IDisposable;
const HierarchicalKind = @import("../../../base/common/hierarchicalKind.zig").HierarchicalKind;

const file_service_mod = @import("../../../platform/files/common/fileService.zig");
const memory_provider_mod = @import("../../../platform/files/common/inMemoryFilesystemProvider.zig");
const working_copy_file_service = @import("../../services/workingCopy/common/workingCopyFileService.zig");
const undo_mod = @import("../../../platform/undoRedo/common/undoRedo.zig");
const undo_service_mod = @import("../../../platform/undoRedo/common/undoRedoService.zig");
const bulk_file_edits = @import("../../contrib/bulkEdit/browser/bulkFileEdits.zig");

const quick_input_service_mod = @import("../../../platform/quickinput/browser/quickInputService.zig");
const quick_input_common = @import("../../../platform/quickinput/common/quickInput.zig");

const paste_drop_providers = @import("../../../../extensions/markdown-language-features/src/languageFeatures/pasteDropProviders.zig");
const markdown_uri = @import("../../../../extensions/markdown-language-features/src/util/uri.zig");
const copy_files = @import("../../../../extensions/markdown-language-features/src/languageFeatures/copyFiles/copyFiles.zig");
const markdown_service_config = @import("markdown_language_server").config;
const markdown_service_workspace = @import("markdown_language_server").workspace;

const markdown_selector: @import("../../../editor/common/languageSelector.zig").Selector = .{
    .list = &.{.{ .filter = .{ .language = "markdown" } }},
};

const custom_paste_yield = [_]languages.DropYieldTo{
    .{ .kind = HierarchicalKind.init("markdown.link") },
};

/// A second paste provider so the post-edit manager has more than one edit and
/// exposes the variant picker. It yields to the Markdown link edit, keeping
/// that edit as the default selection.
const CustomPasteProvider = struct {
    fn dispose(self: *@This()) void {
        _ = self;
    }

    fn provide(
        context: *anyopaque,
        alloc: Allocator,
        _: ITextModel,
        _: []const Range,
        _: *const data_transfer.VSDataTransfer,
        _: languages.DocumentPasteContext,
        _: cancellation.CancellationToken,
        callback: languages.DocumentPasteEditsCallback,
    ) anyerror!?IDisposable {
        const edits = try alloc.alloc(languages.DocumentPasteEdit, 1);
        edits[0] = .{
            .title = "Custom text",
            .kind = HierarchicalKind.init("markdown.link.custom"),
            .yield_to = &custom_paste_yield,
            .insert_text = .{ .plain = "custom" },
        };
        callback.complete(callback.context, .{
            .edits = edits,
            .disposable = IDisposable.from(CustomPasteProvider, @ptrCast(@alignCast(context)), CustomPasteProvider.dispose),
        });
        return null;
    }
};

const custom_drop_yield = [_]languages.DropYieldTo{
    .{ .kind = HierarchicalKind.init("markdown.link") },
};

/// A second drop provider that makes the post-drop variant picker reachable.
const CustomDropProvider = struct {
    fn dispose(self: *@This()) void {
        _ = self;
    }

    fn provide(
        context: *anyopaque,
        alloc: Allocator,
        _: ITextModel,
        _: Position,
        _: *const data_transfer.VSDataTransfer,
        _: cancellation.CancellationToken,
        callback: languages.DocumentDropEditsCallback,
    ) anyerror!?IDisposable {
        const edits = try alloc.alloc(languages.DocumentDropEdit, 1);
        edits[0] = .{
            .title = "Custom drop",
            .kind = HierarchicalKind.init("markdown.link.custom"),
            .yield_to = &custom_drop_yield,
            .insert_text = .{ .plain = "customdrop" },
        };
        callback.complete(callback.context, .{
            .edits = edits,
            .disposable = IDisposable.from(CustomDropProvider, @ptrCast(@alignCast(context)), CustomDropProvider.dispose),
        });
        return null;
    }
};

fn registerCustomPaste(fixture: *Fixture, provider: *CustomPasteProvider) !IDisposable {
    return fixture.features.document_paste_edit_provider.register(markdown_selector, .{
        .context = provider,
        .id = "test.custom",
        .paste_mime_types = &.{"text/plain"},
        .provided_paste_edit_kinds = &.{HierarchicalKind.init("markdown.link.custom")},
        .provide_document_paste_edits = CustomPasteProvider.provide,
    });
}

/// Applies workspace text edits to the fixture's models and file creates
/// through the shared bulk file-edit service, exactly like the workbench
/// bulk-edit owner (text first, then the contiguous file group).
const ModelBulkEdit = struct {
    allocator: Allocator,
    models: std.array_list.Managed(*TextModel),
    files: ?*FileEdits = null,

    fn init(allocator: Allocator) ModelBulkEdit {
        return .{ .allocator = allocator, .models = std.array_list.Managed(*TextModel).init(allocator) };
    }

    fn deinit(self: *ModelBulkEdit) void {
        self.models.deinit();
    }

    fn add(self: *ModelBulkEdit, model: *TextModel) !void {
        try self.models.append(model);
    }

    fn interface(self: *ModelBulkEdit) bulk_edit.IBulkEditService {
        return .{
            .context = self,
            .apply_fn = apply,
            .has_preview_handler_fn = hasPreview,
            .set_preview_handler_fn = setPreview,
        };
    }

    fn findModel(self: *ModelBulkEdit, resource: std.Uri) ?*TextModel {
        const key = std_uri.resourceKey(self.allocator, resource) catch return null;
        defer self.allocator.free(key);
        for (self.models.items) |model| {
            const candidate = std_uri.resourceKey(self.allocator, model.uri()) catch continue;
            defer self.allocator.free(candidate);
            if (std.mem.eql(u8, key, candidate)) return model;
        }
        return null;
    }

    fn apply(context: *anyopaque, edit: languages.WorkspaceEdit, options: bulk_edit.IBulkEditOptions, listener: bulk_edit.EditListener) anyerror!?IDisposable {
        _ = options;
        const self: *ModelBulkEdit = @ptrCast(@alignCast(context));
        try self.applyEdit(edit);
        listener.complete(listener.context, .{ .is_applied = true });
        return null;
    }

    fn applyEdit(self: *ModelBulkEdit, edit: languages.WorkspaceEdit) !void {
        var file_edits = std.array_list.Managed(languages.WorkspaceResourceEdit).init(self.allocator);
        defer file_edits.deinit();
        // Apply from the end of the document backwards so earlier ranges stay
        // valid. Edits produced by the providers are already document ordered.
        var index = edit.edits.len;
        while (index > 0) {
            index -= 1;
            switch (edit.edits[index]) {
                .text => |text_edit| {
                    const range = text_edit.range orelse continue;
                    const model = self.findModel(text_edit.resource) orelse continue;
                    const insert_text = if (text_edit.insert_as_snippet)
                        try snippet_parser.asInsertText(self.allocator, text_edit.text)
                    else
                        try self.allocator.dupe(u8, text_edit.text);
                    defer self.allocator.free(insert_text);
                    var operations = [_]model_mod.IdentifiedSingleEditOperation{
                        .init(range, if (insert_text.len == 0) null else String.initBorrowed(insert_text)),
                    };
                    if (try model.pushEditOperations(null, &operations, null, null)) |cursor_state| {
                        model.getAllocator().free(cursor_state);
                    }
                },
                .file => |file_edit| try file_edits.append(.{ .file = file_edit }),
            }
        }
        if (file_edits.items.len > 0) {
            const files = self.files orelse return error.NoFileService;
            try files.apply(file_edits.items);
        }
    }

    fn hasPreview(_: *anyopaque) bool {
        return false;
    }

    fn setPreview(_: *anyopaque, _: bulk_edit.IBulkEditPreviewHandler) anyerror!IDisposable {
        return error.Unsupported;
    }
};

/// The shared file-operation services used by the bulk-edit owner.
const FileEdits = struct {
    allocator: Allocator,
    service: file_service_mod.ProviderFileService,
    provider: memory_provider_mod.InMemoryFileSystemProvider,
    working: working_copy_file_service.WorkingCopyFileService,
    undo_redo: undo_service_mod.UndoRedoService,
    registration: IDisposable,

    fn init(allocator: Allocator) !*FileEdits {
        const self = try allocator.create(FileEdits);
        errdefer allocator.destroy(self);
        self.* = undefined;
        self.allocator = allocator;
        self.provider = try memory_provider_mod.InMemoryFileSystemProvider.init(allocator, testing.io);
        errdefer self.provider.deinit();
        self.service = file_service_mod.ProviderFileService.init(allocator);
        errdefer self.service.deinit();
        self.registration = try self.service.registerProvider("file", self.provider.interface());
        errdefer self.registration.dispose();
        self.working = working_copy_file_service.WorkingCopyFileService.init(allocator, self.service.interface(), null);
        errdefer self.working.deinit();
        self.undo_redo = undo_service_mod.UndoRedoService.init(allocator);
        return self;
    }

    fn deinit(self: *FileEdits) void {
        self.registration.dispose();
        self.working.deinit();
        self.service.deinit();
        self.provider.deinit();
        self.undo_redo.deinit();
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    fn apply(self: *FileEdits, edits: []const languages.WorkspaceResourceEdit) !void {
        var group = undo_mod.UndoRedoGroup.init();
        _ = try bulk_file_edits.BulkFileEdits.apply(self.allocator, .{
            .files = self.service.interface(),
            .working_copies = self.working.interface(),
            .undo_redo = &self.undo_redo,
        }, edits, .{}, &group);
    }

    fn read(self: *FileEdits, allocator: Allocator, path: []const u8) ![]u8 {
        const uri = try std.Uri.parse(path);
        return self.service.readFileUri(allocator, uri);
    }

    fn exists(self: *FileEdits, path: []const u8) bool {
        const uri = std.Uri.parse(path) catch return false;
        _ = self.service.statUri(uri) catch return false;
        return true;
    }

    fn write(self: *FileEdits, path: []const u8, contents: []const u8) !void {
        const uri = try std.Uri.parse(path);
        try self.service.writeFileUri(uri, contents, .{ .create = true, .overwrite = true });
    }
};

const Fixture = struct {
    allocator: Allocator,
    features: language_features_service,
    clipboard: ClipboardService,
    bulk: ModelBulkEdit,
    files: *FileEdits,
    bundle: *paste_drop_providers.Bundle,
    registrations: paste_drop_providers.Registrations,
    host: *PasteDropHost,
    quick_input: *quick_input_service_mod.QuickInputService,
    quick_show: @import("../../../base/common/event.zig").Emitter(void),
    quick_hide: @import("../../../base/common/event.zig").Emitter(void),

    /// Workspace/resources used by the injected Markdown workspace adapter.
    workspace_folders: []const []const u8 = &.{"/workspace"},
    destination_entries: []const copy_files.DestinationEntry = &.{},
    overwrite_behavior: copy_files.OverwriteBehavior = .name_incrementally,
    ls_config: markdown_service_config.LsConfiguration = .{},
    workspace_folder_calls: usize = 0,
    workspace_folders_calls: usize = 0,

    fn init(allocator: Allocator) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.* = undefined;
        self.allocator = allocator;
        self.workspace_folders = &.{"/workspace"};
        self.destination_entries = &.{};
        self.overwrite_behavior = .name_incrementally;
        self.ls_config = .{};
        self.workspace_folder_calls = 0;
        self.workspace_folders_calls = 0;
        self.features = language_features_service.init(allocator);
        errdefer self.features.deinit();
        self.clipboard = ClipboardService.init(allocator);
        errdefer self.clipboard.deinit();
        self.bulk = ModelBulkEdit.init(allocator);
        errdefer self.bulk.deinit();
        self.files = try FileEdits.init(allocator);
        errdefer self.files.deinit();
        self.bulk.files = self.files;
        self.quick_show = .init(allocator);
        errdefer self.quick_show.deinit();
        self.quick_hide = .init(allocator);
        errdefer self.quick_hide.deinit();
        self.quick_input = try quick_input_service_mod.QuickInputService.init(allocator, testing.io, .{
            .context = self,
            .show = quickInputShow,
            .hide = quickInputHide,
        });
        errdefer self.quick_input.deinit();
        self.bundle = try paste_drop_providers.Bundle.create(allocator, .{});
        errdefer self.bundle.destroy();
        self.bundle.workspace = .{
            .context = self,
            .get_workspace_folder = hostGetWorkspaceFolder,
            .get_workspace_folders = hostGetWorkspaceFolders,
            .is_trusted = hostIsTrusted,
            .stat = hostStat,
            .open_text_document = hostOpenTextDocument,
            .copy_files_configuration = hostCopyFileConfiguration,
            .config_for = hostConfigFor,
            .now_ms = hostNowMs,
        };
        var api = self.features.interface();
        self.registrations = try paste_drop_providers.register(self.bundle, &api, markdown_selector);
        errdefer self.registrations.dispose();
        self.host = try PasteDropHost.init(allocator, .{
            .io = testing.io,
            .clipboard = self.clipboard.interface(),
            .language_features = api,
            .bulk_edit = self.bulk.interface(),
            .quick_input = self.quickInputInterface(),
        });
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.host.deinit();
        self.allocator.destroy(self.host);
        self.registrations.dispose();
        self.bundle.destroy();
        self.quick_input.deinit();
        self.quick_show.deinit();
        self.quick_hide.deinit();
        self.files.deinit();
        self.clipboard.deinit();
        self.bulk.deinit();
        self.features.deinit();
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    fn quickInputInterface(self: *Fixture) quick_input_common.IQuickInputService {
        return .{
            .quick_access = .{ .context = undefined, .show_fn = quickAccessShow },
            .context = self.quick_input,
            .pick_fn = quickPick,
            .input_fn = quickInput,
            .show_session_fn = quickShowSession,
            .update_session_fn = quickUpdateSession,
            .hide_session_fn = quickHideSession,
            .on_show = &self.quick_show,
            .on_hide = &self.quick_hide,
        };
    }

    // ─── workspace adapter ────────────────────────────────────────────────

    fn folderUri(self: *Fixture, arena: Allocator, folder: []const u8) ?markdown_uri.URI {
        _ = self;
        const text = std.fmt.allocPrint(arena, "file://{s}", .{folder}) catch return null;
        return markdown_uri.parse(arena, text) catch null;
    }

    fn hostGetWorkspaceFolder(context: *anyopaque, arena: Allocator, uri: markdown_uri.URI) ?markdown_uri.URI {
        const self: *Fixture = @ptrCast(@alignCast(context));
        self.workspace_folder_calls += 1;
        const path = markdown_uri.fsPath(arena, uri) catch return null;
        for (self.workspace_folders) |folder| {
            if (std.mem.eql(u8, path, folder)) return self.folderUri(arena, folder);
            if (path.len > folder.len and std.mem.startsWith(u8, path, folder) and path[folder.len] == '/') {
                return self.folderUri(arena, folder);
            }
        }
        return null;
    }

    fn hostGetWorkspaceFolders(context: *anyopaque, arena: Allocator) ![]const markdown_uri.URI {
        const self: *Fixture = @ptrCast(@alignCast(context));
        self.workspace_folders_calls += 1;
        const result = try arena.alloc(markdown_uri.URI, self.workspace_folders.len);
        for (self.workspace_folders, result) |folder, *out| {
            out.* = self.folderUri(arena, folder) orelse return error.InvalidWorkspaceFolder;
        }
        return result;
    }

    fn hostIsTrusted(_: *anyopaque) bool {
        return true;
    }

    fn hostStat(context: *anyopaque, uri: markdown_uri.URI) !copy_files.FileStat {
        const self: *Fixture = @ptrCast(@alignCast(context));
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const resource = try std.Uri.parse(try uri.toString(arena_state.allocator()));
        const stat = try self.files.service.interface().stat(resource);
        return .{ .type = stat.type };
    }

    fn hostOpenTextDocument(context: *anyopaque, arena: Allocator, uri: markdown_uri.URI) !?markdown_service_workspace.OwnedTextDocument {
        const self: *Fixture = @ptrCast(@alignCast(context));
        const document_uri = try uri.toString(arena);
        const resource = try std.Uri.parse(document_uri);
        const contents = self.files.service.interface().readFile(arena, resource) catch return null;
        return try markdown_service_workspace.OwnedTextDocument.initOwned(arena, document_uri, "markdown", 0, contents);
    }

    fn hostCopyFileConfiguration(context: *anyopaque, _: Allocator, _: markdown_uri.URI) !copy_files.CopyFileConfiguration {
        const self: *Fixture = @ptrCast(@alignCast(context));
        return .{
            .destination = self.destination_entries,
            .overwrite_behavior = self.overwrite_behavior,
        };
    }

    fn hostConfigFor(context: *anyopaque, _: Allocator, _: markdown_uri.URI) markdown_service_config.LsConfiguration {
        const self: *Fixture = @ptrCast(@alignCast(context));
        return self.ls_config;
    }

    fn hostNowMs(_: *anyopaque) i64 {
        return 0;
    }
};

fn quickInputShow(context: *anyopaque, picker: *@import("../../../platform/quickinput/browser/quickInput.zig").QuickPick) !void {
    _ = context;
    _ = picker;
}

fn quickInputHide(_: *anyopaque) void {}

fn quickAccessShow(_: *anyopaque, _: []const u8) anyerror!void {
    return error.Unsupported;
}

fn quickPick(context: *anyopaque, items: []const quick_input_common.QuickPickItem, options: quick_input_common.IPickOptions, handler: quick_input_common.PickResultHandler, handler_context: *anyopaque) anyerror!void {
    const service: *quick_input_service_mod.QuickInputService = @ptrCast(@alignCast(context));
    try service.pick(items, options, handler, handler_context);
}

fn quickInput(context: *anyopaque, placeholder: []const u8, handler: quick_input_common.InputResultHandler, handler_context: *anyopaque) anyerror!void {
    const service: *quick_input_service_mod.QuickInputService = @ptrCast(@alignCast(context));
    try service.input(placeholder, handler, handler_context);
}

fn quickShowSession(context: *anyopaque, options: quick_input_common.SessionOptions, callbacks: quick_input_common.SessionCallbacks) anyerror!void {
    const service: *quick_input_service_mod.QuickInputService = @ptrCast(@alignCast(context));
    try service.showSession(options, callbacks);
}

fn quickUpdateSession(context: *anyopaque, owner: *anyopaque, update: quick_input_common.SessionUpdate) anyerror!bool {
    const service: *quick_input_service_mod.QuickInputService = @ptrCast(@alignCast(context));
    return service.updateSession(owner, update);
}

fn quickHideSession(context: *anyopaque, owner: *anyopaque) void {
    const service: *quick_input_service_mod.QuickInputService = @ptrCast(@alignCast(context));
    service.hideSession(owner);
}

/// Creates a Markdown editor view and registers its model with the fixture's
/// workspace edit applier.
fn createEditor(fixture: *Fixture, path: []const u8, text: []const u8) !*Editor {
    const document = try EditorDocument.createFromText(fixture.allocator, testing.io, path, text, null);
    errdefer document.release();
    const editor = try editor_all.createViewFromDocument(document, 80, 20, .{});
    errdefer {
        editor.deinit();
        fixture.allocator.destroy(editor);
    }
    try editor.setLanguage("markdown");
    try fixture.bulk.add(editor.model);
    try fixture.host.attach(editor);
    editor.setViewFocus(true);
    return editor;
}

fn destroyEditor(fixture: *Fixture, editor: *Editor) void {
    const document = editor.document;
    editor.deinit();
    fixture.allocator.destroy(editor);
    document.release();
}

fn expectValue(editor: *Editor, expected: []const u8) !void {
    var value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try testing.expectEqualStrings(expected, value.items);
}

const ImageBytes = struct {
    bytes: []const u8,

    fn data(context: *anyopaque, allocator: Allocator) anyerror![]u8 {
        const self: *const ImageBytes = @ptrCast(@alignCast(context));
        return allocator.dupe(u8, self.bytes);
    }
};

fn appendImage(transfer: *data_transfer.VSDataTransfer, mime_type: []const u8, name: []const u8, payload: *ImageBytes) !void {
    try transfer.append(mime_type, data_transfer.createFileDataTransferItem(
        name,
        null,
        @ptrCast(payload),
        ImageBytes.data,
        null,
    ));
}

test "paste/drop host: paste follows editor text focus" {
    const fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const editor = try createEditor(fixture, "/workspace/docs/target.md", "");
    defer destroyEditor(fixture, editor);
    try fixture.clipboard.interface().writeText("text");

    editor.setViewFocus(false);
    try testing.expect(!try fixture.host.pasteFromClipboard(editor));
    try expectValue(editor, "");
    editor.setViewFocus(true);
    try testing.expect(try fixture.host.pasteFromClipboard(editor));
    try expectValue(editor, "text");
}

test "paste/drop host: copy then paste rewrites a link for the target document" {
    const allocator = testing.allocator;
    const fixture = try Fixture.init(allocator);
    defer fixture.deinit();

    const source = try createEditor(fixture, "/workspace/docs/guide/source.md", "[other](other.md)\n");
    defer destroyEditor(fixture, source);
    const target = try createEditor(fixture, "/workspace/docs/notes/target.md", "");
    defer destroyEditor(fixture, target);

    try source.setSelection(Range.init(1, 1, 1, 20));
    try fixture.host.copy(source, false);
    const copied = fixture.clipboard.text.?;
    try testing.expectEqualStrings("[other](other.md)", copied);
    try testing.expect(fixture.clipboard.metadataFor(copied, "application/vnd.code.copymetadata") != null);
    try testing.expect(fixture.workspace_folders_calls > 0);

    try target.setPosition(Position.init(1, 1));
    try testing.expect(try fixture.host.paste(target, copied));
    try expectValue(target, "[other](../guide/other.md)");
    try testing.expectEqual(@as(?bool, true), fixture.host.finishedPaste(target));
}

test "paste/drop host: paste without metadata is byte-identical to default insertion" {
    const allocator = testing.allocator;
    const fixture = try Fixture.init(allocator);
    defer fixture.deinit();

    const payload = "plain \r\n\ttext $0 ${1:notASnippet} \\ end";

    // The model normalizes line endings to its own EOL on any insertion, so
    // compare against the editor's default insertion rather than the raw
    // payload. The controller path must not change one byte.
    const control = try createEditor(fixture, "/workspace/docs/control.md", "");
    defer destroyEditor(fixture, control);
    try control.setPosition(Position.init(1, 1));
    try control.insertPastePayload(payload);
    var expected = try control.model.getValue(.TextDefined, false);
    defer expected.deinit();

    const editor = try createEditor(fixture, "/workspace/docs/target.md", "");
    defer destroyEditor(fixture, editor);
    try editor.setPosition(Position.init(1, 1));
    _ = try fixture.host.paste(editor, payload);

    var actual = try editor.model.getValue(.TextDefined, false);
    defer actual.deinit();
    try testing.expectEqualStrings(expected.items, actual.items);
    try testing.expectEqual(@as(?bool, true), fixture.host.finishedPaste(editor));
}

test "paste/drop host: URL paste inserts the Markdown link edit" {
    const allocator = testing.allocator;
    const fixture = try Fixture.init(allocator);
    defer fixture.deinit();

    const empty = try createEditor(fixture, "/workspace/docs/notes/url.md", "");
    defer destroyEditor(fixture, empty);
    _ = try fixture.host.paste(empty, "https://www.microsoft.com/");
    try expectValue(empty, "[text](https://www.microsoft.com/)");

    const selection = try createEditor(fixture, "/workspace/docs/notes/selected.md", "hello");
    defer destroyEditor(fixture, selection);
    try selection.setSelection(Range.init(1, 1, 1, 6));
    _ = try fixture.host.paste(selection, "https://www.microsoft.com/");
    try expectValue(selection, "[hello](https://www.microsoft.com/)");
}

test "paste/drop host: closing the tab disposes the pending controller request" {
    const allocator = testing.allocator;
    const fixture = try Fixture.init(allocator);
    defer fixture.deinit();

    const Deferred = struct {
        pending: ?languages.DocumentPasteEditsCallback = null,
        disposed: usize = 0,

        fn dispose(self: *@This()) void {
            self.disposed += 1;
        }

        fn provide(
            context: *anyopaque,
            _: Allocator,
            _: ITextModel,
            _: []const Range,
            _: *const data_transfer.VSDataTransfer,
            _: languages.DocumentPasteContext,
            _: cancellation.CancellationToken,
            callback: languages.DocumentPasteEditsCallback,
        ) anyerror!?IDisposable {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.pending = callback;
            return IDisposable.from(@This(), self, @This().dispose);
        }
    };
    var deferred = Deferred{};
    const registration = try fixture.features.document_paste_edit_provider.register(markdown_selector, .{
        .context = &deferred,
        .id = "test.deferred",
        .paste_mime_types = &.{"text/plain"},
        .provided_paste_edit_kinds = &.{HierarchicalKind.init("text")},
        .provide_document_paste_edits = Deferred.provide,
    });
    defer registration.dispose();

    const editor = try createEditor(fixture, "/workspace/docs/pending.md", "");
    try editor.setPosition(Position.init(1, 1));
    try testing.expect(try fixture.host.paste(editor, "pending"));
    try testing.expect(fixture.host.finishedPaste(editor) == null);
    try testing.expect(deferred.pending != null);

    // The view owns the controller; closing it must cancel and release the
    // in-flight provider request before the callback context dies.
    destroyEditor(fixture, editor);
    try testing.expectEqual(@as(usize, 0), fixture.host.bindingCount());
    try testing.expectEqual(@as(usize, 1), deferred.disposed);
}

test "paste/drop host: synthetic uri-list drop creates a link edit" {
    const allocator = testing.allocator;
    const fixture = try Fixture.init(allocator);
    defer fixture.deinit();

    const editor = try createEditor(fixture, "/workspace/docs/notes/drop.md", "");
    defer destroyEditor(fixture, editor);

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/uri-list", data_transfer.createStringDataTransferItem("file:///workspace/docs/notes/other.md", null));
    fixture.host.dropAt(editor, Position.init(1, 1), &transfer);
    try expectValue(editor, "[text](other.md)");
    try testing.expectEqual(@as(?bool, true), fixture.host.finishedDrop(editor));

    // Text drops that are not a URL produce no edit.
    const plain = try createEditor(fixture, "/workspace/docs/notes/plain-drop.md", "keep");
    defer destroyEditor(fixture, plain);
    var text_transfer = data_transfer.VSDataTransfer.init(allocator);
    defer text_transfer.deinit();
    try text_transfer.append("text/plain", data_transfer.createStringDataTransferItem("not a url", null));
    fixture.host.dropAt(plain, Position.init(1, 1), &text_transfer);
    try expectValue(plain, "keep");
    try testing.expectEqual(@as(?bool, false), fixture.host.finishedDrop(plain));
}

test "paste/drop host: media drop creates the destination file and link edit" {
    const allocator = testing.allocator;
    const fixture = try Fixture.init(allocator);
    defer fixture.deinit();

    const editor = try createEditor(fixture, "/workspace/docs/media.md", "");
    defer destroyEditor(fixture, editor);

    var payload = ImageBytes{ .bytes = &.{ 1, 2, 3, 4 } };
    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try appendImage(&transfer, "image/png", "image.png", &payload);
    fixture.host.dropAt(editor, Position.init(1, 1), &transfer);
    try expectValue(editor, "![alt text](image.png)");

    const bytes = try fixture.files.read(allocator, "file:///workspace/docs/image.png");
    defer allocator.free(bytes);
    try testing.expectEqualSlices(u8, payload.bytes, bytes);
    try testing.expectEqual(@as(?bool, true), fixture.host.finishedDrop(editor));
}

test "paste/drop host: copyFiles.destination glob and name increments are honored" {
    const allocator = testing.allocator;
    const fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    fixture.destination_entries = &.{.{ .glob = "docs/**", .dest = "/images/${fileName}" }};

    const editor = try createEditor(fixture, "/workspace/docs/media.md", "");
    defer destroyEditor(fixture, editor);

    var payload = ImageBytes{ .bytes = &.{ 9, 8, 7 } };
    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try appendImage(&transfer, "image/png", "image.png", &payload);
    fixture.host.dropAt(editor, Position.init(1, 1), &transfer);
    try expectValue(editor, "![alt text](../images/image.png)");

    // A second transfer of the same name must not overwrite the first file.
    var second = ImageBytes{ .bytes = &.{ 6, 5 } };
    var second_transfer = data_transfer.VSDataTransfer.init(allocator);
    defer second_transfer.deinit();
    try appendImage(&second_transfer, "image/png", "image.png", &second);
    fixture.host.dropAt(editor, Position.init(1, 1), &second_transfer);
    try expectValue(editor, "![alt text](../images/image-1.png)![alt text](../images/image.png)");

    const first = try fixture.files.read(allocator, "file:///workspace/images/image.png");
    defer allocator.free(first);
    try testing.expectEqualSlices(u8, payload.bytes, first);
    const incremented = try fixture.files.read(allocator, "file:///workspace/images/image-1.png");
    defer allocator.free(incremented);
    try testing.expectEqualSlices(u8, second.bytes, incremented);

    // `overwrite` reuses the first name and replaces its contents.
    fixture.overwrite_behavior = .overwrite;
    var third = ImageBytes{ .bytes = &.{ 4, 4, 4 } };
    var third_transfer = data_transfer.VSDataTransfer.init(allocator);
    defer third_transfer.deinit();
    try appendImage(&third_transfer, "image/png", "image.png", &third);
    fixture.host.dropAt(editor, Position.init(1, 1), &third_transfer);
    const overwritten = try fixture.files.read(allocator, "file:///workspace/images/image.png");
    defer allocator.free(overwritten);
    try testing.expectEqualSlices(u8, third.bytes, overwritten);
}

test "paste/drop host: media paste creates the destination file and link edit" {
    const allocator = testing.allocator;
    const fixture = try Fixture.init(allocator);
    defer fixture.deinit();

    const editor = try createEditor(fixture, "/workspace/docs/paste.md", "text");
    defer destroyEditor(fixture, editor);
    try editor.setSelection(Range.init(1, 1, 1, 5));

    var payload = ImageBytes{ .bytes = &.{ 11, 12 } };
    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try appendImage(&transfer, "image/png", "pasted.png", &payload);
    var event = @import("../../../editor/contrib/dropOrPasteInto/browser/copyPasteController.zig").ClipboardPasteEvent{ .data_transfer = &transfer };
    try editor.on_will_paste.fire(&event);
    try testing.expect(event.handled);
    try expectValue(editor, "![alt text](pasted.png)");

    const bytes = try fixture.files.read(allocator, "file:///workspace/docs/pasted.png");
    defer allocator.free(bytes);
    try testing.expectEqualSlices(u8, payload.bytes, bytes);
}

test "paste/drop host: picker selects a non-default paste edit and cancel keeps the default" {
    const allocator = testing.allocator;
    const fixture = try Fixture.init(allocator);
    defer fixture.deinit();

    var custom = CustomPasteProvider{};
    const registration = try registerCustomPaste(fixture, &custom);
    defer registration.dispose();

    const editor = try createEditor(fixture, "/workspace/docs/picker.md", "");
    defer destroyEditor(fixture, editor);
    try editor.setPosition(Position.init(1, 1));
    try testing.expect(try fixture.host.paste(editor, "https://www.microsoft.com/"));
    try expectValue(editor, "[text](https://www.microsoft.com/)");
    const controller = editor.getContribution(@import("../../../editor/contrib/dropOrPasteInto/browser/copyPasteController.zig").CopyPasteController).?;
    try testing.expect(controller.session.?.post_manager.current != null);

    // Open the post-paste picker and pick the custom, non-default edit.
    fixture.host.changePasteType(editor);
    const picker = fixture.quick_input.pickerRef();
    try testing.expect(picker.isVisible());
    try testing.expect(picker.items.items.len >= 2);
    // The currently applied edit stays the active/default picker selection.
    try testing.expectEqualStrings("Insert Markdown Link", picker.activeItem().?.label);
    var custom_row: ?usize = null;
    for (picker.items.items, 0..) |item, index| switch (item) {
        .item => |value| if (std.mem.eql(u8, value.label, "Custom text")) {
            custom_row = index;
        },
        .separator => {},
    };
    try testing.expect(custom_row != null);
    picker.setActiveIndex(custom_row.?);
    picker.accept();
    try expectValue(editor, "custom");
    try testing.expect(!picker.isVisible());

    // Cancelling the picker keeps the already-applied default edit.
    try expectValue(editor, "custom");
    fixture.host.changePasteType(editor);
    try testing.expect(fixture.quick_input.pickerRef().isVisible());
    fixture.quick_input.hide();
    try expectValue(editor, "custom");
}

test "paste/drop host: editor button opens options below the tracked edit" {
    const ui = @import("ui");
    const View = @import("../../../editor/standalone/browser/terminalEditorView.zig").View;
    const ViewBinding = @import("../../../editor/browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
    const css = @import("../../../editor/contrib/dropOrPasteInto/browser/postEditWidget_css.zig");
    const fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    var custom = CustomPasteProvider{};
    const registration = try registerCustomPaste(fixture, &custom);
    defer registration.dispose();
    const editor = try createEditor(fixture, "/workspace/docs/picker-button.md", "");
    defer destroyEditor(fixture, editor);
    const view = try View.createHandle(testing.allocator, editor);
    defer view.deinit();
    try ViewBinding.setView(editor, view);
    defer ViewBinding.setView(editor, null) catch unreachable;
    try view.paint();
    view.focusEditor();
    try testing.expect(try fixture.host.paste(editor, "https://www.microsoft.com/"));
    try view.paint();

    const window = &View.nativeView(view).surface;
    const grid = window.grid();
    const x = editor.gutterWidth() + "[text](https://www.microsoft.com/)".len;
    const y = 1;
    const hit = try window.elementFromPoint(x, y) orelse return error.MissingPasteButton;
    const button = ui.Window.activationControl(hit) orelse return error.MissingPasteButton;
    try testing.expect(button.hasClass(css.Class.post_edit_widget));
    try testing.expectEqualStrings("Show paste options...", button.getAttribute("aria-label").?);
    try testing.expectEqual(ui.cell.packColor((css.Colors{}).background), grid.bg[grid.index(x, y)]);
    var move = ui.MouseEvent{ .kind = .move, .x = x, .y = y };
    _ = try window.dispatchMouseAt(&move);
    try testing.expect(button.hasClass(css.Class.hover));
    try view.paint();
    try testing.expectEqual(ui.cell.packColor((css.Colors{}).hover), grid.bg[grid.index(x, y)]);
    try testing.expectEqual(button, ui.Window.activationControl((try window.elementFromPoint(x, y)).?).?);
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = x, .y = y };
    _ = try window.dispatchMouseAt(&down);
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = x, .y = y };
    _ = try window.dispatchMouseAt(&up);
    const picker = fixture.quick_input.pickerRef();
    try testing.expect(picker.isVisible());
    try testing.expectEqualStrings("Insert Markdown Link", picker.activeItem().?.label);
    _ = view.setFocused(false);
    try testing.expect(!editor.hasTextFocus());
    fixture.quick_input.hide();
    try testing.expect(editor.hasTextFocus());
    try editor.setPosition(Position.init(1, 3));
    try view.paint();
    const controller = editor.getContribution(@import("../../../editor/contrib/dropOrPasteInto/browser/copyPasteController.zig").CopyPasteController).?;
    try testing.expect(controller.session.?.post_manager.current == null);
    if (try window.elementFromPoint(x, y)) |node| try testing.expect(ui.Window.activationControl(node) == null);
}

test "paste/drop host: moving the cursor dismisses the selector and pending picker" {
    const fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    var custom = CustomPasteProvider{};
    const registration = try registerCustomPaste(fixture, &custom);
    defer registration.dispose();
    const editor = try createEditor(fixture, "/workspace/docs/picker-cursor.md", "");
    defer destroyEditor(fixture, editor);

    try testing.expect(try fixture.host.paste(editor, "https://www.microsoft.com/"));
    fixture.host.changePasteType(editor);
    const picker = fixture.quick_input.pickerRef();
    try testing.expect(picker.isVisible());
    try editor.setPosition(Position.init(1, 3));
    try testing.expect(!picker.isVisible());
    fixture.host.changePasteType(editor);
    try testing.expect(!picker.isVisible());
    try expectValue(editor, "[text](https://www.microsoft.com/)");
}

test "paste/drop host: closing the editor dismisses a pending picker without leaking" {
    const allocator = testing.allocator;
    const fixture = try Fixture.init(allocator);
    defer fixture.deinit();

    const editor = try createEditor(fixture, "/workspace/docs/picker-close.md", "");
    try editor.setPosition(Position.init(1, 1));
    var custom = CustomPasteProvider{};
    const registration = try registerCustomPaste(fixture, &custom);
    defer registration.dispose();

    _ = try fixture.host.paste(editor, "https://www.microsoft.com/");
    fixture.host.changePasteType(editor);
    try testing.expect(fixture.quick_input.pickerRef().isVisible());

    destroyEditor(fixture, editor);
    try testing.expect(!fixture.quick_input.pickerRef().isVisible());
}

test "paste/drop host: update-pasted-links uses the resource-scoped config" {
    const allocator = testing.allocator;
    const fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    fixture.ls_config.preferred_md_path_extension_style = .remove_extension;

    const source = try createEditor(fixture, "/workspace/docs/guide/source.md", "[other](other.md)\n");
    defer destroyEditor(fixture, source);
    const target = try createEditor(fixture, "/workspace/docs/notes/target.md", "");
    defer destroyEditor(fixture, target);

    try source.setSelection(Range.init(1, 1, 1, 20));
    try fixture.host.copy(source, false);
    const copied = fixture.clipboard.text.?;
    try target.setPosition(Position.init(1, 1));
    try testing.expect(try fixture.host.paste(target, copied));
    // `markdown.preferredMdPathExtensionStyle` comes from the injected
    // resource-scoped configuration, not `LsConfiguration{}`.
    try expectValue(target, "[other](../guide/other)");
    try testing.expect(fixture.workspace_folders_calls > 0);
}

test "paste/drop host: drop variant picker selects a non-default drop edit" {
    const allocator = testing.allocator;
    const fixture = try Fixture.init(allocator);
    defer fixture.deinit();

    var custom = CustomDropProvider{};
    const registration = try fixture.features.document_drop_edit_provider.register(markdown_selector, .{
        .context = &custom,
        .id = "test.customDrop",
        .drop_mime_types = &.{"text/uri-list"},
        .provided_drop_edit_kinds = &.{HierarchicalKind.init("markdown.link.custom")},
        .provide_document_drop_edits = CustomDropProvider.provide,
    });
    defer registration.dispose();

    const editor = try createEditor(fixture, "/workspace/docs/drop-picker.md", "");
    defer destroyEditor(fixture, editor);

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("text/uri-list", data_transfer.createStringDataTransferItem("file:///workspace/docs/other.md", null));
    fixture.host.dropAt(editor, Position.init(1, 1), &transfer);
    try expectValue(editor, "[text](other.md)");

    fixture.host.changeDropType(editor);
    const picker = fixture.quick_input.pickerRef();
    try testing.expect(picker.isVisible());
    var custom_row: ?usize = null;
    for (picker.items.items, 0..) |item, index| switch (item) {
        .item => |value| if (std.mem.eql(u8, value.label, "Custom drop")) {
            custom_row = index;
        },
        .separator => {},
    };
    try testing.expect(custom_row != null);
    picker.setActiveIndex(custom_row.?);
    picker.accept();
    try expectValue(editor, "customdrop");
}

test "paste/drop host: editor controllers outlive the model and the native binding" {
    const fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const editor = try createEditor(fixture, "/workspace/docs/model.md", "old");
    defer destroyEditor(fixture, editor);
    const Copy = @import("../../../editor/contrib/dropOrPasteInto/browser/copyPasteController.zig").CopyPasteController;
    const Drop = @import("../../../editor/contrib/dropOrPasteInto/browser/dropIntoEditorController.zig").DropIntoEditorController;
    const copy = editor.getInstantiatedContribution(Copy).?;
    editor.onBeforeInteractionEvent();
    const drop = editor.getInstantiatedContribution(Drop).?;
    try testing.expect(copy.session != null and drop.session != null);
    const document = editor.document;
    document.retain();
    defer document.release();
    try editor.setModel(null);
    try testing.expect(copy.session == null and drop.session == null);
    try editor.setModel(document);
    try testing.expect(copy.session != null and drop.session != null);
    fixture.host.detach(editor);
    try testing.expect(copy.session == null and drop.session == null);
    try fixture.host.attach(editor);
    try testing.expect(copy == editor.getContribution(Copy).? and drop == editor.getContribution(Drop).?);
    try testing.expect(copy.session != null and drop.session != null);
}
