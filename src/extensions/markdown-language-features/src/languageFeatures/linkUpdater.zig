// Port of `extensions/markdown-language-features/src/languageFeatures/linkUpdater.ts`
// adapted to the native workbench.
//
// Upstream registers `vscode.workspace.onDidRenameFiles`, filters the moved
// resources with the `markdown.updateLinksOnFileMove.*` settings, asks the
// Markdown language client for link edits and applies them with
// `vscode.workspace.applyEdit`. The native workbench has no extension host; the
// analogous trigger is `IWorkingCopyFileService.onDidRunWorkingCopyFileOperation`,
// which fires once per completed create/copy/move/delete group. The language
// client request stays asynchronous on the worker thread, and the result is
// applied through the shared `IBulkEditService` workspace-edit path.
//
// Native adaptations:
// - upstream batches rename events with a 50 ms `Delayer`; a native file
//   operation group already carries every move in `event.files`, so the group
//   is handled as one batch and later groups queue behind the in-flight
//   request instead of a timer;
// - `prompt` uses `IDialogService.prompt` (the ported notification dialog
//   contract) with the upstream No/Yes/Always/Never choices. `Always` and
//   `Never` update the setting at the same target upstream inspects;
// - text edits carry the target model's `version_id` so a concurrent edit is
//   rejected by the bulk-edit version guard instead of overwriting it;
// - path comparisons and URI text use the shared `std.Uri` boundary rather
//   than comparing filesystem path strings. Move URIs use the editor model's
//   `resourceKey` spelling (decoded path), matching the URI strings the client
//   and language service exchange.

const std = @import("std");
const Allocator = std.mem.Allocator;

const files = @import("../../../../vs/platform/files/common/files.zig");
const working = @import("../../../../vs/workbench/services/workingCopy/common/workingCopyFileService.zig");
const bulk = @import("../../../../vs/editor/browser/services/bulkEditService.zig");
const languages = @import("../../../../vs/editor/common/languages.zig");
const dialogs = @import("../../../../vs/platform/dialogs/common/dialogs.zig");
const configuration = @import("../../../../vs/platform/configuration/common/configuration.zig");
const model_service = @import("../../../../vs/editor/common/services/modelService.zig");
const std_uri = @import("../../../../vs/base/common/stdUri.zig");
const IDisposable = @import("../../../../vs/base/common/lifecycle.zig").IDisposable;
const Range = @import("../../../../vs/editor/common/core/range.zig").Range;
const ServiceRange = @import("markdown_language_server").range.Range;
const markdown_language = @import("../../../../vs/workbench/services/language/common/markdownLanguageClient.zig");
const file_rename = @import("markdown_language_server").fileRename;
const service_uri = @import("markdown_language_server").uri;

pub const enabled_setting = "markdown.updateLinksOnFileMove.enabled";
pub const include_setting = "markdown.updateLinksOnFileMove.include";
pub const enable_for_directories_setting = "markdown.updateLinksOnFileMove.enableForDirectories";

/// Upstream `package.json` defaults for `updateLinksOnFileMove.include`. They
/// are applied here because the native configuration schema only declares the
/// `enabled` key.
pub const default_include = [_][]const u8{
    "**/*.{md,mkd,mdwn,mdown,markdown,markdn,mdtxt,mdtext,workbook}",
    "**/*.{jpg,jpe,jpeg,png,bmp,gif,ico,webp,avif,tiff,svg,mp4}",
};

/// Workbench adapter for `MarkdownLanguageFeatures.requestFileMoveEdits`. It is
/// an interface so the settings/application lifecycle can be tested without a
/// running language worker.
pub const EditsProvider = struct {
    context: *anyopaque,
    /// Starts the request. Returning null or an error means the callback will
    /// not be invoked; a non-null disposable cancels the request.
    request: *const fn (
        *anyopaque,
        Allocator,
        []const markdown_language.FileRename,
        markdown_language.FileRenameEditsCallback,
    ) anyerror!?IDisposable,
};

pub const Services = struct {
    working_copy_file: working.IWorkingCopyFileService,
    files: files.IFileService,
    bulk_edit: bulk.IBulkEditService,
    dialogs: dialogs.IDialogService,
    configuration: configuration.IConfigurationService,
    models: model_service.IModelService,
    edits: EditsProvider,
};

/// Port of `UpdateLinksOnFileRenameHandler`.
pub const UpdateLinksOnFileRenameHandler = struct {
    allocator: Allocator,
    services: Services,
    listener: ?usize = null,
    pending: std.ArrayList(markdown_language.FileRename) = .empty,
    request: ?*MoveRequest = null,
    prompt: ?*PromptState = null,
    disposed: bool = false,

    pub fn create(allocator: Allocator, services: Services) !*UpdateLinksOnFileRenameHandler {
        const self = try allocator.create(UpdateLinksOnFileRenameHandler);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .services = services };
        self.listener = try services.working_copy_file.on_did_run.listen(self, onDidRun);
        return self;
    }

    pub fn deinit(self: *UpdateLinksOnFileRenameHandler) void {
        self.disposed = true;
        if (self.listener) |id| self.services.working_copy_file.on_did_run.unlisten(id);
        self.listener = null;
        if (self.prompt) |prompt| {
            self.prompt = null;
            if (prompt.handle) |handle| handle.cancel();
        }
        if (self.request) |request| {
            if (request.disposable) |disposable| disposable.dispose();
            freeRenames(self.allocator, request.renames);
            self.allocator.destroy(request);
            self.request = null;
        }
        for (self.pending.items) |rename| {
            self.allocator.free(rename.old_uri);
            self.allocator.free(rename.new_uri);
        }
        self.pending.deinit(self.allocator);
        self.pending = .empty;
        self.allocator.destroy(self);
    }

    /// The listener body, exposed for focused tests and for hosts that drive
    /// the working-copy event explicitly.
    pub fn acceptEvent(self: *UpdateLinksOnFileRenameHandler, event: working.WorkingCopyFileEvent) void {
        if (self.disposed or event.operation != .MOVE) return;

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const scratch = arena_state.allocator();
        const options = self.readOptions(scratch) catch return;
        if (options.enabled == .never) return;

        for (event.files) |pair| {
            const source = pair.source orelse continue;
            const stat = self.services.files.stat(pair.target) catch continue;
            const new_uri_text = std_uri.resourceKey(scratch, pair.target) catch continue;
            const new_uri = service_uri.parse(scratch, new_uri_text) catch continue;
            if (!file_rename.shouldParticipateInLinkUpdate(
                scratch,
                options,
                new_uri,
                files.FileType.isDirectory(stat.type),
            )) continue;

            const old_uri_text = std_uri.resourceKey(scratch, source) catch continue;
            const owned_old = self.allocator.dupe(u8, old_uri_text) catch continue;
            const owned_new = self.allocator.dupe(u8, new_uri_text) catch {
                self.allocator.free(owned_old);
                continue;
            };
            self.pending.append(self.allocator, .{
                .old_uri = owned_old,
                .new_uri = owned_new,
            }) catch {
                self.allocator.free(owned_old);
                self.allocator.free(owned_new);
                continue;
            };
        }
        self.flush();
    }

    fn onDidRun(event: working.WorkingCopyFileEvent, self: *UpdateLinksOnFileRenameHandler) anyerror!void {
        self.acceptEvent(event);
    }

    fn readOptions(
        self: *UpdateLinksOnFileRenameHandler,
        arena: Allocator,
    ) !file_rename.UpdateLinksOnFileMoveOptions {
        const enabled: file_rename.UpdateLinksOnFileMoveSetting = blk: {
            const value = self.services.configuration.getString(enabled_setting) orelse break :blk .never;
            if (std.mem.eql(u8, value, "always")) break :blk .always;
            if (std.mem.eql(u8, value, "prompt")) break :blk .prompt;
            break :blk .never;
        };
        const include = (try readStringArray(arena, self.services.configuration, include_setting)) orelse &default_include;
        return .{
            .enabled = enabled,
            .include = include,
            .enable_for_directories = self.services.configuration.getBool(enable_for_directories_setting, true),
        };
    }

    fn flush(self: *UpdateLinksOnFileRenameHandler) void {
        if (self.disposed) return;
        if (self.pending.items.len == 0 or self.request != null or self.prompt != null) return;

        const renames = self.pending.toOwnedSlice(self.allocator) catch return;
        const request = self.allocator.create(MoveRequest) catch {
            freeRenames(self.allocator, renames);
            return;
        };
        request.* = .{ .owner = self, .renames = renames };
        const disposable = self.services.edits.request(
            self.services.edits.context,
            self.allocator,
            renames,
            .{ .context = request, .complete = MoveRequest.ready },
        ) catch {
            freeRenames(self.allocator, renames);
            self.allocator.destroy(request);
            return;
        };
        if (disposable) |handle| {
            request.disposable = handle;
            self.request = request;
        } else {
            // The provider could not start the request and will not invoke
            // the callback.
            freeRenames(self.allocator, renames);
            self.allocator.destroy(request);
        }
    }

    fn onEdits(
        self: *UpdateLinksOnFileRenameHandler,
        edits: anyerror!?markdown_language.FileMoveEdits,
    ) void {
        const maybe = edits catch {
            self.flush();
            return;
        };
        const owned = maybe orelse {
            self.flush();
            return;
        };
        if (owned.participating_new_uris.len == 0 or owned.edit.document_edits.len == 0) {
            var empty = owned;
            empty.deinit();
            self.flush();
            return;
        }

        switch (self.currentSetting()) {
            .always => self.apply(owned),
            .never => {
                var skipped = owned;
                skipped.deinit();
            },
            .prompt => self.ask(owned),
        }
        self.flush();
    }

    fn currentSetting(self: *UpdateLinksOnFileRenameHandler) file_rename.UpdateLinksOnFileMoveSetting {
        const value = self.services.configuration.getString(enabled_setting) orelse return .never;
        if (std.mem.eql(u8, value, "always")) return .always;
        if (std.mem.eql(u8, value, "prompt")) return .prompt;
        return .never;
    }

    /// Port of `#confirmActionWithUser`: `always` applies, `never`/dismiss
    /// skips, and `prompt` asks with the upstream four choices.
    fn ask(self: *UpdateLinksOnFileRenameHandler, edits: markdown_language.FileMoveEdits) void {
        const state = self.allocator.create(PromptState) catch {
            var skipped = edits;
            skipped.deinit();
            return;
        };
        state.* = .{ .allocator = self.allocator, .owner = self, .edits = edits };

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const scratch = arena_state.allocator();
        const args = buildPrompt(scratch, edits.participating_new_uris) catch {
            self.allocator.destroy(state);
            var skipped = edits;
            skipped.deinit();
            return;
        };

        const handle = self.services.dialogs.prompt(args, .{
            .context = state,
            .complete = PromptState.ready,
            .dispose = PromptState.dispose,
        }) catch {
            self.allocator.destroy(state);
            var skipped = edits;
            skipped.deinit();
            return;
        };
        state.handle = handle;
        self.prompt = state;
    }

    fn apply(self: *UpdateLinksOnFileRenameHandler, edits: markdown_language.FileMoveEdits) void {
        var owned = edits;
        defer owned.deinit();

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const workspace_edit = convertWorkspaceEdit(arena_state.allocator(), &owned, self.services.models) catch return;
        _ = self.services.bulk_edit.apply(workspace_edit, .{
            .label = "Update Markdown links",
            .show_preview = false,
        }, .{ .context = self, .complete = applyCompleted }) catch |err| {
            std.log.warn("markdown link update failed: {s}", .{@errorName(err)});
        };
    }

    fn applyCompleted(context: *anyopaque, result: anyerror!bulk.IBulkEditResult) void {
        _ = context;
        if (result) |_| {} else |err| std.log.warn("markdown link update failed: {s}", .{@errorName(err)});
    }

    fn updateSetting(self: *UpdateLinksOnFileRenameHandler, value: []const u8) void {
        const target = self.configurationTarget();
        self.services.configuration.requestUpdateValue(
            enabled_setting,
            .{ .string = value },
            target,
        ) catch {};
    }

    /// Port of `#getConfigTargetScope`.
    fn configurationTarget(self: *UpdateLinksOnFileRenameHandler) configuration.ConfigurationTarget {
        const inspected = self.services.configuration.inspect(enabled_setting, .{});
        if (inspected.workspace_folder != null) return .WORKSPACE_FOLDER;
        if (inspected.workspace != null) return .WORKSPACE;
        return .USER;
    }
};

const MoveRequest = struct {
    owner: *UpdateLinksOnFileRenameHandler,
    renames: []markdown_language.FileRename,
    disposable: ?IDisposable = null,

    fn ready(context: *anyopaque, result: anyerror!?markdown_language.FileMoveEdits) void {
        const self: *MoveRequest = @ptrCast(@alignCast(context));
        const owner = self.owner;
        const allocator = owner.allocator;
        owner.request = null;
        const renames = self.renames;
        allocator.destroy(self);
        freeRenames(allocator, renames);
        owner.onEdits(result);
    }
};

const PromptState = struct {
    allocator: Allocator,
    owner: ?*UpdateLinksOnFileRenameHandler,
    edits: ?markdown_language.FileMoveEdits,
    handle: ?dialogs.IDialogHandle = null,

    fn ready(context: *anyopaque, selected: ?usize) void {
        const self: *PromptState = @ptrCast(@alignCast(context));
        const owner = self.owner orelse return;
        self.owner = null;
        if (owner.prompt == self) owner.prompt = null;
        const edits = self.edits orelse return;
        self.edits = null;
        if (owner.disposed) {
            var skipped = edits;
            skipped.deinit();
            return;
        }

        // Upstream order: No, Yes, Always, Never.
        switch (selected orelse 0) {
            1 => owner.apply(edits),
            2 => {
                owner.updateSetting("always");
                owner.apply(edits);
            },
            3 => {
                owner.updateSetting("never");
                var skipped = edits;
                skipped.deinit();
            },
            else => {
                var skipped = edits;
                skipped.deinit();
            },
        }
        owner.flush();
    }

    fn dispose(context: *anyopaque) void {
        const self: *PromptState = @ptrCast(@alignCast(context));
        if (self.owner) |owner| {
            if (owner.prompt == self) owner.prompt = null;
            self.owner = null;
        }
        if (self.edits) |*edits| {
            edits.deinit();
            self.edits = null;
        }
        self.allocator.destroy(self);
    }
};

fn freeRenames(allocator: Allocator, renames: []const markdown_language.FileRename) void {
    for (renames) |rename| {
        allocator.free(rename.old_uri);
        allocator.free(rename.new_uri);
    }
    if (renames.len > 0) allocator.free(renames);
}

fn readStringArray(
    arena: Allocator,
    service: configuration.IConfigurationService,
    key: []const u8,
) !?[]const []const u8 {
    const value = service.getValue(key) orelse return null;
    if (value.* != .array) return null;
    const result = try arena.alloc([]const u8, value.array.items.len);
    var count: usize = 0;
    for (value.array.items) |item| {
        if (item != .string) continue;
        result[count] = item.string;
        count += 1;
    }
    return result[0..count];
}

/// Port of `#promptUser`'s message and detail. The caller owns the prompt args
/// through the dialog service's queue copy.
fn buildPrompt(
    arena: Allocator,
    new_resources: []const []const u8,
) !dialogs.DialogPrompt {
    const message = if (new_resources.len == 1)
        try std.fmt.allocPrint(arena, "Update Markdown links for '{s}'?", .{
            try basenameOf(arena, new_resources[0]),
        })
    else
        try std.fmt.allocPrint(
            arena,
            "Update Markdown links for the following {d} files?",
            .{new_resources.len},
        );

    var detail: std.ArrayList(u8) = .empty;
    if (new_resources.len > 1) {
        const shown = @min(new_resources.len, dialogs.max_confirm_files);
        for (new_resources[0..shown]) |resource| {
            try detail.appendSlice(arena, try basenameOf(arena, resource));
            try detail.append(arena, '\n');
        }
        if (new_resources.len > dialogs.max_confirm_files) {
            const hidden = new_resources.len - dialogs.max_confirm_files;
            if (hidden == 1) {
                try detail.appendSlice(arena, "...1 additional file not shown\n");
            } else {
                try detail.print(arena, "...{d} additional files not shown\n", .{hidden});
            }
        }
        try detail.append(arena, '\n');
    }

    return .{
        .message = message,
        .detail = detail.items,
        .buttons = &.{ "No", "Yes", "Always", "Never" },
        .initial_focus = 0,
        .severity = .Info,
    };
}

/// Upstream `Utils.basename` over the URI path.
fn basenameOf(arena: Allocator, resource: []const u8) ![]const u8 {
    const uri = try service_uri.parse(arena, resource);
    return service_uri.basename(uri.path);
}

fn convertWorkspaceEdit(
    arena: Allocator,
    source: *const markdown_language.FileMoveEdits,
    models: model_service.IModelService,
) !languages.WorkspaceEdit {
    var edits: std.ArrayList(languages.WorkspaceResourceEdit) = .empty;
    errdefer edits.deinit(arena);
    for (source.edit.document_edits) |document| {
        const resource = try parseEditorUri(arena, document.uri);
        const version: ?u32 = if (models.getModel(resource)) |model|
            model.textEditorModel.getVersionId()
        else
            null;
        for (document.edits) |text_edit| {
            try edits.append(arena, .{ .text = .{
                .resource = resource,
                .range = rangeToEditor(text_edit.range),
                .text = try arena.dupe(u8, text_edit.new_text),
                .column_encoding = .utf8,
                .version_id = version,
            } });
        }
    }
    for (source.edit.file_renames) |rename| {
        try edits.append(arena, .{ .file = .{
            .old_resource = try parseEditorUri(arena, rename.old_uri),
            .new_resource = try parseEditorUri(arena, rename.new_uri),
        } });
    }
    return .{ .edits = try edits.toOwnedSlice(arena) };
}

fn parseEditorUri(arena: Allocator, text: []const u8) !std.Uri {
    const parsed = service_uri.parse(arena, text) catch return error.InvalidUri;
    return .{
        .scheme = parsed.scheme,
        .host = if (parsed.authority.len > 0) .{ .raw = parsed.authority } else null,
        .path = .{ .raw = parsed.path },
        .query = if (parsed.query.len > 0) .{ .raw = parsed.query } else null,
        .fragment = if (parsed.fragment.len > 0) .{ .raw = parsed.fragment } else null,
    };
}

fn rangeToEditor(range: ServiceRange) Range {
    return Range.init(
        range.start.line + 1,
        range.start.character + 1,
        range.end.line + 1,
        range.end.character + 1,
    );
}

/// Adapts `MarkdownLanguageFeatures` to `EditsProvider`.
pub const FeaturesEditsProvider = struct {
    features: *@import("../../../../vs/workbench/services/language/common/markdownLanguageFeatures.zig").MarkdownLanguageFeatures,

    pub fn interface(self: *FeaturesEditsProvider) EditsProvider {
        return .{ .context = self, .request = request };
    }

    fn request(
        context: *anyopaque,
        allocator: Allocator,
        renames: []const markdown_language.FileRename,
        callback: markdown_language.FileRenameEditsCallback,
    ) anyerror!?IDisposable {
        const self: *FeaturesEditsProvider = @ptrCast(@alignCast(context));
        return self.features.requestFileMoveEdits(allocator, renames, callback);
    }
};

// ─── Focused lifecycle tests ────────────────────────────────────────────────

const testing = std.testing;
const Emitter = @import("../../../../vs/base/common/event.zig").Emitter;
const cancellation = @import("../../../../vs/base/common/cancellation.zig");
const edit_builder = @import("markdown_language_server").editBuilder;
const service_uri_mod = @import("markdown_language_server").uri;

const FakeWorkingCopyFile = struct {
    on_will: Emitter(working.WorkingCopyFileEvent),
    on_did: Emitter(working.WorkingCopyFileEvent),
    on_fail: Emitter(working.WorkingCopyFileEvent),

    fn init(allocator: Allocator) FakeWorkingCopyFile {
        return .{
            .on_will = .init(allocator),
            .on_did = .init(allocator),
            .on_fail = .init(allocator),
        };
    }
    fn deinit(self: *FakeWorkingCopyFile) void {
        self.on_will.deinit();
        self.on_did.deinit();
        self.on_fail.deinit();
    }
    fn interface(self: *FakeWorkingCopyFile) working.IWorkingCopyFileService {
        return .{
            .context = self,
            .run = run,
            .get_dirty_fn = getDirty,
            .on_will_run = &self.on_will,
            .on_did_run = &self.on_did,
            .on_did_fail = &self.on_fail,
        };
    }
    fn run(_: *anyopaque, _: working.Operations, _: cancellation.CancellationToken, _: working.IFileOperationUndoRedoInfo) anyerror!void {
        return error.Unsupported;
    }
    fn getDirty(_: *anyopaque, allocator: Allocator, _: std.Uri) anyerror![]const *const @import("../../../../vs/workbench/services/workingCopy/common/workingCopy.zig").IWorkingCopy {
        return allocator.alloc(*const @import("../../../../vs/workbench/services/workingCopy/common/workingCopy.zig").IWorkingCopy, 0);
    }
};

const FakeFileService = struct {
    directory: bool = false,
    changes: Emitter(files.FileChangesEvent),
    errors: Emitter([]const u8),

    fn init(allocator: Allocator) FakeFileService {
        return .{ .changes = .init(allocator), .errors = .init(allocator) };
    }
    fn deinit(self: *FakeFileService) void {
        self.changes.deinit();
        self.errors.deinit();
    }
    fn interface(self: *FakeFileService) files.IFileService {
        return .{
            .context = self,
            .register_provider = unsupportedProvider,
            .has_provider = hasProvider,
            .capture_read = captureRead,
            .stat_uri = stat,
            .read_uri = read,
            .write_uri = write,
            .create_folder_uri = createFolder,
            .delete_uri = delete,
            .move_uri = move,
            .copy_uri = copy,
            .on_did_files_change = &self.changes,
            .on_did_watch_error = &self.errors,
            .watch_uri = struct {
                fn watch(_: *anyopaque, _: std.Uri, _: files.IWatchOptions, _: bool) anyerror!files.FileWatch {
                    return error.Unsupported;
                }
            }.watch,
        };
    }
    fn unsupportedProvider(_: *anyopaque, _: []const u8, _: files.IFileSystemProvider) anyerror!IDisposable {
        return error.Unsupported;
    }
    fn hasProvider(_: *anyopaque, _: std.Uri) bool {
        return true;
    }
    fn captureRead(_: *anyopaque, _: std.Uri) anyerror!?files.FileReadRequest {
        return null;
    }
    fn stat(context: *anyopaque, _: std.Uri) anyerror!files.IStat {
        const self: *FakeFileService = @ptrCast(@alignCast(context));
        return .{
            .type = if (self.directory) files.FileType.Directory else files.FileType.File,
            .mtime = 0,
            .ctime = 0,
            .size = 0,
        };
    }
    fn read(_: *anyopaque, _: Allocator, _: std.Uri) anyerror![]u8 {
        return error.Unsupported;
    }
    fn write(_: *anyopaque, _: std.Uri, _: []const u8, _: files.IFileWriteOptions) anyerror!void {
        return error.Unsupported;
    }
    fn createFolder(_: *anyopaque, _: std.Uri) anyerror!void {
        return error.Unsupported;
    }
    fn delete(_: *anyopaque, _: std.Uri, _: files.IFileDeleteOptions) anyerror!void {
        return error.Unsupported;
    }
    fn move(_: *anyopaque, _: std.Uri, _: std.Uri, _: bool) anyerror!void {
        return error.Unsupported;
    }
    fn copy(_: *anyopaque, _: std.Uri, _: std.Uri, _: bool) anyerror!void {
        return error.Unsupported;
    }
};

const FakeBulkEdit = struct {
    calls: usize = 0,
    text: [256]u8 = undefined,
    text_len: usize = 0,
    version_id: ?u32 = null,

    fn interface(self: *FakeBulkEdit) bulk.IBulkEditService {
        return .{
            .context = self,
            .apply_fn = apply,
            .has_preview_handler_fn = hasPreview,
            .set_preview_handler_fn = setPreview,
        };
    }
    fn apply(context: *anyopaque, edit: languages.WorkspaceEdit, _: bulk.IBulkEditOptions, listener: bulk.EditListener) anyerror!?cancellation.IDisposable {
        const self: *FakeBulkEdit = @ptrCast(@alignCast(context));
        self.calls += 1;
        for (edit.edits) |resource| switch (resource) {
            .text => |text| {
                self.text_len = @min(text.text.len, self.text.len);
                @memcpy(self.text[0..self.text_len], text.text[0..self.text_len]);
                self.version_id = text.version_id;
            },
            .file => {},
        };
        listener.complete(listener.context, .{ .is_applied = true });
        return null;
    }
    fn hasPreview(_: *anyopaque) bool {
        return false;
    }
    fn setPreview(_: *anyopaque, _: bulk.IBulkEditPreviewHandler) anyerror!cancellation.IDisposable {
        return cancellation.IDisposable.none;
    }
};

const FakeConfiguration = struct {
    enabled: []const u8 = "never",
    directories: ?bool = null,
    include_list: ?std.json.Array = null,
    value: std.json.Value = .null,
    array: std.json.Value = .null,

    fn interface(self: *FakeConfiguration) configuration.IConfigurationService {
        return .{ .context = self, .get_value = getValue };
    }
    fn deinit(self: *FakeConfiguration) void {
        if (self.include_list) |*list| list.deinit();
        self.include_list = null;
    }
    fn setInclude(self: *FakeConfiguration, allocator: Allocator, items: []const []const u8) !void {
        if (self.include_list) |*list| list.deinit();
        self.include_list = std.json.Array.init(allocator);
        for (items) |item| try self.include_list.?.append(.{ .string = item });
    }
    fn getValue(context: *anyopaque, key: []const u8) ?*const std.json.Value {
        const self: *FakeConfiguration = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, key, enabled_setting)) {
            self.value = .{ .string = self.enabled };
            return &self.value;
        }
        if (std.mem.eql(u8, key, include_setting)) {
            if (self.include_list) |list| {
                self.array = .{ .array = list };
                return &self.array;
            }
        }
        if (std.mem.eql(u8, key, enable_for_directories_setting)) {
            if (self.directories) |flag| {
                self.value = .{ .bool = flag };
                return &self.value;
            }
        }
        return null;
    }
};

const FakeDialogs = struct {
    will_show: Emitter(void),
    did_show: Emitter(void),
    last_message: [128]u8 = undefined,
    last_message_len: usize = 0,
    pending: ?dialogs.PromptHandler = null,

    fn init(allocator: Allocator) FakeDialogs {
        return .{ .will_show = .init(allocator), .did_show = .init(allocator) };
    }
    fn deinit(self: *FakeDialogs) void {
        if (self.pending) |handler| {
            self.pending = null;
            if (handler.dispose) |cleanup| cleanup(handler.context);
        }
        self.will_show.deinit();
        self.did_show.deinit();
    }
    fn interface(self: *FakeDialogs) dialogs.IDialogService {
        return .{
            .context = self,
            .has_dialog = hasDialog,
            .prompt_fn = prompt,
            .confirm_fn = confirm,
            .on_will_show_dialog = &self.will_show,
            .on_did_show_dialog = &self.did_show,
        };
    }
    fn hasDialog(_: *anyopaque) bool {
        return false;
    }
    fn cancelPrompt(context: *anyopaque, _: usize) void {
        const self: *FakeDialogs = @ptrCast(@alignCast(context));
        if (self.pending) |handler| {
            self.pending = null;
            handler.complete(handler.context, null);
            if (handler.dispose) |cleanup| cleanup(handler.context);
        }
    }
    fn prompt(context: *anyopaque, args: dialogs.DialogPrompt, handler: dialogs.PromptHandler) anyerror!dialogs.IDialogHandle {
        const self: *FakeDialogs = @ptrCast(@alignCast(context));
        self.last_message_len = @min(args.message.len, self.last_message.len);
        @memcpy(self.last_message[0..self.last_message_len], args.message[0..self.last_message_len]);
        self.pending = handler;
        return .{ .context = self, .id = 0, .cancel_fn = cancelPrompt };
    }
    fn confirm(_: *anyopaque, _: dialogs.IConfirmation, _: dialogs.ConfirmationHandler) anyerror!dialogs.IDialogHandle {
        return error.Unsupported;
    }
};

const FakeModels = struct {
    added: Emitter(@import("../../../../vs/editor/common/services/resolverService.zig").IResolvedTextEditorModel),
    removed: Emitter(@import("../../../../vs/editor/common/services/resolverService.zig").IResolvedTextEditorModel),

    fn init(allocator: Allocator) FakeModels {
        return .{ .added = .init(allocator), .removed = .init(allocator) };
    }
    fn deinit(self: *FakeModels) void {
        self.added.deinit();
        self.removed.deinit();
    }
    fn interface(self: *FakeModels) model_service.IModelService {
        return .{
            .context = self,
            .get_model = getModel,
            .get_models = getModels,
            .on_model_added = &self.added,
            .on_model_removed = &self.removed,
        };
    }
    fn getModel(_: *anyopaque, _: std.Uri) ?@import("../../../../vs/editor/common/services/resolverService.zig").IResolvedTextEditorModel {
        return null;
    }
    fn getModels(_: *anyopaque, allocator: Allocator) anyerror![]@import("../../../../vs/editor/common/services/resolverService.zig").IResolvedTextEditorModel {
        return allocator.alloc(@import("../../../../vs/editor/common/services/resolverService.zig").IResolvedTextEditorModel, 0);
    }
};

const FakeEditsProvider = struct {
    requests: usize = 0,
    pending: ?markdown_language.FileRenameEditsCallback = null,

    fn interface(self: *FakeEditsProvider) EditsProvider {
        return .{ .context = self, .request = request };
    }
    fn request(context: *anyopaque, _: Allocator, _: []const markdown_language.FileRename, callback: markdown_language.FileRenameEditsCallback) anyerror!?IDisposable {
        const self: *FakeEditsProvider = @ptrCast(@alignCast(context));
        self.requests += 1;
        self.pending = callback;
        return IDisposable.none;
    }
};

fn serviceEdit(allocator: Allocator, text: []const u8) !markdown_language.FileMoveEdits {
    var builder = edit_builder.Builder.init(allocator);
    defer builder.deinit();
    var document_uri = try service_uri_mod.parse(allocator, "file:///workspace/notes.md");
    defer document_uri.deinit(allocator);
    try builder.replace(document_uri, .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 0, .character = 15 },
    }, text);
    const participating = try allocator.alloc([]const u8, 1);
    errdefer allocator.free(participating);
    participating[0] = try allocator.dupe(u8, "file:///workspace/renamed.md");
    return .{
        .allocator = allocator,
        .edit = try builder.finish(),
        .participating_new_uris = participating,
    };
}

test "markdown link updater: always setting applies the computed move edits" {
    const allocator = testing.allocator;
    var working_copy = FakeWorkingCopyFile.init(allocator);
    defer working_copy.deinit();
    var file_service = FakeFileService.init(allocator);
    defer file_service.deinit();
    var bulk_edit = FakeBulkEdit{};
    var config = FakeConfiguration{ .enabled = "always" };
    var dialogs_fake = FakeDialogs.init(allocator);
    defer dialogs_fake.deinit();
    var models = FakeModels.init(allocator);
    defer models.deinit();
    var edits = FakeEditsProvider{};

    const handler = try UpdateLinksOnFileRenameHandler.create(allocator, .{
        .working_copy_file = working_copy.interface(),
        .files = file_service.interface(),
        .bulk_edit = bulk_edit.interface(),
        .dialogs = dialogs_fake.interface(),
        .configuration = config.interface(),
        .models = models.interface(),
        .edits = edits.interface(),
    });
    defer handler.deinit();

    const source = try std.Uri.parse("file:///workspace/target.md");
    const target = try std.Uri.parse("file:///workspace/renamed.md");
    const pairs = [_]working.SourceTargetPair{.{ .source = source, .target = target }};
    working_copy.on_did.fire(.{
        .correlation_id = 1,
        .operation = .MOVE,
        .files = &pairs,
        .undo_info = .{},
    }) catch return error.TestUnexpectedError;

    try testing.expectEqual(@as(usize, 1), edits.requests);
    const pending = edits.pending.?;
    pending.complete(pending.context, try serviceEdit(allocator, "./renamed.md"));

    try testing.expectEqual(@as(usize, 1), bulk_edit.calls);
    try testing.expectEqualStrings("./renamed.md", bulk_edit.text[0..bulk_edit.text_len]);
}

test "markdown link updater: never setting ignores the move" {
    const allocator = testing.allocator;
    var working_copy = FakeWorkingCopyFile.init(allocator);
    defer working_copy.deinit();
    var file_service = FakeFileService.init(allocator);
    defer file_service.deinit();
    var bulk_edit = FakeBulkEdit{};
    var config = FakeConfiguration{ .enabled = "never" };
    var dialogs_fake = FakeDialogs.init(allocator);
    defer dialogs_fake.deinit();
    var models = FakeModels.init(allocator);
    defer models.deinit();
    var edits = FakeEditsProvider{};

    const handler = try UpdateLinksOnFileRenameHandler.create(allocator, .{
        .working_copy_file = working_copy.interface(),
        .files = file_service.interface(),
        .bulk_edit = bulk_edit.interface(),
        .dialogs = dialogs_fake.interface(),
        .configuration = config.interface(),
        .models = models.interface(),
        .edits = edits.interface(),
    });
    defer handler.deinit();

    const source = try std.Uri.parse("file:///workspace/target.md");
    const target = try std.Uri.parse("file:///workspace/renamed.md");
    const pairs = [_]working.SourceTargetPair{.{ .source = source, .target = target }};
    working_copy.on_did.fire(.{
        .correlation_id = 1,
        .operation = .MOVE,
        .files = &pairs,
        .undo_info = .{},
    }) catch return error.TestUnexpectedError;

    try testing.expectEqual(@as(usize, 0), edits.requests);
    try testing.expectEqual(@as(usize, 0), bulk_edit.calls);
}

test "markdown link updater: directories participate by default and include globs narrow files" {
    const allocator = testing.allocator;
    var working_copy = FakeWorkingCopyFile.init(allocator);
    defer working_copy.deinit();
    var file_service = FakeFileService.init(allocator);
    defer file_service.deinit();
    var bulk_edit = FakeBulkEdit{};
    var config = FakeConfiguration{ .enabled = "always" };
    defer config.deinit();
    var dialogs_fake = FakeDialogs.init(allocator);
    defer dialogs_fake.deinit();
    var models = FakeModels.init(allocator);
    defer models.deinit();
    var edits = FakeEditsProvider{};

    const directory_handler = try UpdateLinksOnFileRenameHandler.create(allocator, .{
        .working_copy_file = working_copy.interface(),
        .files = file_service.interface(),
        .bulk_edit = bulk_edit.interface(),
        .dialogs = dialogs_fake.interface(),
        .configuration = config.interface(),
        .models = models.interface(),
        .edits = edits.interface(),
    });
    defer directory_handler.deinit();

    file_service.directory = true;
    const source = try std.Uri.parse("file:///workspace/docs");
    const target = try std.Uri.parse("file:///workspace/notes");
    const pairs = [_]working.SourceTargetPair{.{ .source = source, .target = target }};
    working_copy.on_did.fire(.{
        .correlation_id = 1,
        .operation = .MOVE,
        .files = &pairs,
        .undo_info = .{},
    }) catch return error.TestUnexpectedError;
    try testing.expectEqual(@as(usize, 1), edits.requests);
    const pending = edits.pending.?;
    pending.complete(pending.context, try serviceEdit(allocator, "moved"));

    // A file move outside the include globs does not start a request.
    file_service.directory = false;
    try config.setInclude(allocator, &.{"**/*.md"});
    const file_source = try std.Uri.parse("file:///workspace/notes.txt");
    const file_target = try std.Uri.parse("file:///workspace/renamed.txt");
    const file_pairs = [_]working.SourceTargetPair{.{ .source = file_source, .target = file_target }};
    working_copy.on_did.fire(.{
        .correlation_id = 2,
        .operation = .MOVE,
        .files = &file_pairs,
        .undo_info = .{},
    }) catch return error.TestUnexpectedError;
    try testing.expectEqual(@as(usize, 1), edits.requests);
}

test "markdown link updater: prompt setting asks before applying" {
    const allocator = testing.allocator;
    var working_copy = FakeWorkingCopyFile.init(allocator);
    defer working_copy.deinit();
    var file_service = FakeFileService.init(allocator);
    defer file_service.deinit();
    var bulk_edit = FakeBulkEdit{};
    var config = FakeConfiguration{ .enabled = "prompt" };
    var dialogs_fake = FakeDialogs.init(allocator);
    defer dialogs_fake.deinit();
    var models = FakeModels.init(allocator);
    defer models.deinit();
    var edits = FakeEditsProvider{};

    const handler = try UpdateLinksOnFileRenameHandler.create(allocator, .{
        .working_copy_file = working_copy.interface(),
        .files = file_service.interface(),
        .bulk_edit = bulk_edit.interface(),
        .dialogs = dialogs_fake.interface(),
        .configuration = config.interface(),
        .models = models.interface(),
        .edits = edits.interface(),
    });
    defer handler.deinit();

    const source = try std.Uri.parse("file:///workspace/target.md");
    const target = try std.Uri.parse("file:///workspace/renamed.md");
    const pairs = [_]working.SourceTargetPair{.{ .source = source, .target = target }};
    working_copy.on_did.fire(.{
        .correlation_id = 1,
        .operation = .MOVE,
        .files = &pairs,
        .undo_info = .{},
    }) catch return error.TestUnexpectedError;

    const request = edits.pending.?;
    request.complete(request.context, try serviceEdit(allocator, "./renamed.md"));

    // The dialog is asked with upstream's wording and choices.
    try testing.expectEqualStrings(
        "Update Markdown links for 'renamed.md'?",
        dialogs_fake.last_message[0..dialogs_fake.last_message_len],
    );
    try testing.expectEqual(@as(usize, 0), bulk_edit.calls);

    // "Yes" (index 1) applies the edit.
    const prompt = dialogs_fake.pending.?;
    dialogs_fake.pending = null;
    prompt.complete(prompt.context, 1);
    if (prompt.dispose) |cleanup| cleanup(prompt.context);
    try testing.expectEqual(@as(usize, 1), bulk_edit.calls);
    try testing.expectEqualStrings("./renamed.md", bulk_edit.text[0..bulk_edit.text_len]);
}
