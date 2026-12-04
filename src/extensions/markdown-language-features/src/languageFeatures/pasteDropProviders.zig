// Native adapters for the Markdown paste/drop providers in
// `extensions/markdown-language-features/src/languageFeatures/`.
//
// Upstream registers three `vscode` providers:
// - `updateLinksOnPaste.ts` (client-backed source-link metadata and edits),
// - `copyFiles/pasteUrlProvider.ts` (`text/plain` URL -> Markdown link),
// - `copyFiles/dropOrPasteResource.ts` (`text/uri-list`/media drop edits).
//
// This module keeps the same provider decisions and hands the pure payloads
// (`updatePastedLinks.zig`, `pasteUrlProvider.zig`, `copyFiles/*`) to the
// editor's `DocumentPasteEditProvider`/`DocumentDropEditProvider` contracts.
// The workbench `MarkdownLanguageFeatures` registers them with the shared
// language-feature registry, exactly where it registers the other Markdown
// providers.
//
// Terminal adaptations:
// - there is no `vscode` DataTransfer; the editor contract's portable
//   `VSDataTransfer` is used and provider payloads are borrowed strings;
// - the source-link metadata provider is synchronous: the pure
//   `MdUpdatePastedLinksProvider` computes links in-process instead of asking
//   the language client;
// - the upstream `DocumentPasteEdit` title/label split does not exist in the
//   native contract, so the user-visible label is stored in `title`;
// - media/file transfers (`files`, `image/*`, `audio/*`, `video/*`) use the
//   `dropOrPasteResource` port: the provider returns the destination file
//   creates as `WorkspaceFileEdit.options.contents` plus the Markdown snippet,
//   and the shared bulk-edit/file-service path performs the actual creation.
//   No file is written by this module. The workspace folder/trust/stat and
//   `markdown.copyFiles.*` settings are injected through `Workspace`;
// - the update-pasted-links provider uses the document's real workspace
//   folders, open/stat callbacks and resource-scoped `markdown.*` settings
//   instead of `empty_workspace`/default configuration;
// - text/plain drops reuse the URL provider (the upstream resource provider
//   only handles uri-list and media files); a non-URL text drop returns no
//   edit.
const std = @import("std");
const Allocator = std.mem.Allocator;

const data_transfer = @import("../../../../vs/base/common/dataTransfer.zig");
const mimes = @import("../../../../vs/base/common/mime.zig");
const cancellation = @import("../../../../vs/base/common/cancellation.zig");
const CancellationToken = cancellation.CancellationToken;
const IDisposable = @import("../../../../vs/base/common/lifecycle.zig").IDisposable;
const HierarchicalKind = @import("../../../../vs/base/common/hierarchicalKind.zig").HierarchicalKind;
const std_uri = @import("../../../../vs/base/common/stdUri.zig");
const languages = @import("../../../../vs/editor/common/languages.zig");
const TextModel = @import("../../../../vs/editor/common/model/textModel.zig").TextModel;
const Position = @import("../../../../vs/editor/common/core/position.zig").Position;
const Range = @import("../../../../vs/editor/common/core/range.zig").Range;
const features = @import("../../../../vs/editor/common/services/languageFeatures.zig");

const service_text_document = @import("../../../../vs/workbench/services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/types/textDocument.zig");
const ServiceTextDocument = service_text_document.TextDocument;
const service_position = @import("../../../../vs/workbench/services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/types/position.zig");
const service_range = @import("../../../../vs/workbench/services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/types/range.zig");
const service_config = @import("../../../../vs/workbench/services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/config.zig");
const LsConfiguration = service_config.LsConfiguration;
const service_workspace = @import("../../../../vs/workbench/services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/workspace.zig");
const IWorkspace = service_workspace.IWorkspace;
const update_pasted = @import("../../../../vs/workbench/services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/languageFeatures/updatePastedLinks.zig");
const service_edit = @import("../../../../vs/workbench/services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/util/editBuilder.zig");
const service_path = @import("../../../../vs/workbench/services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/util/path.zig");
const service_uri = @import("../../../../vs/workbench/services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/util/uri.zig");

const markdown_engine = @import("../markdownEngine.zig");
const MarkdownEngine = markdown_engine.MarkdownEngine;
const smart = @import("copyFiles/smartDropOrPaste.zig");
const shared = @import("copyFiles/shared.zig");
const copy_files = @import("copyFiles/copyFiles.zig");
const drop_resource = @import("copyFiles/dropOrPasteResource.zig");
const paste_url = @import("copyFiles/pasteUrlProvider.zig");
const uri_list = @import("../util/uriList.zig");
const extension_cancellation = @import("../util/cancellation.zig");
const extension_uri = @import("../util/uri.zig");
const URI = extension_uri.URI;
const extension_text_document = @import("../types/textDocument.zig");
const ExtensionTextDocument = extension_text_document.ITextDocument;

const resource_mime_types = [_][]const u8{
    mimes.Mimes.uriList,
    "files",
    "image/*",
    "audio/*",
    "video/*",
};
const drop_mime_types = resource_mime_types ++ [_][]const u8{mimes.Mimes.text};
const resource_edit_kinds = [_]HierarchicalKind{
    HierarchicalKind.init(shared.EditKind.base_link.value()),
    HierarchicalKind.init(shared.EditKind.link.value()),
    HierarchicalKind.init(shared.EditKind.image.value()),
    HierarchicalKind.init(shared.EditKind.audio.value()),
    HierarchicalKind.init(shared.EditKind.video.value()),
};

/// Upstream `UpdatePastedLinksEditProvider.metadataMime`.
pub const update_links_metadata_mime = "application/vnd.vscode.markdown.updatelinks.metadata";
/// Upstream `UpdatePastedLinksEditProvider.kind` (`text.updateLinks.markdown`).
pub const update_links_kind = "text.updateLinks.markdown";

pub const paste_url_setting = "markdown.editor.pasteUrlAsFormattedLink.enabled";
pub const update_links_setting = "markdown.editor.updateLinksOnPaste.enabled";
pub const paste_enabled_setting = "markdown.editor.paste.enabled";
pub const drop_enabled_setting = "markdown.editor.drop.enabled";

/// Maps a resolved `markdown.editor.*` setting string to the enum the pure
/// `smartDropOrPaste` checks use. Unknown/absent values keep the caller's
/// default, mirroring `workspace.getConfiguration(...).get(key, default)`.
pub fn insertMarkdownLinkFromSetting(value: ?[]const u8, default: smart.InsertMarkdownLink) smart.InsertMarkdownLink {
    const text = value orelse return default;
    if (std.mem.eql(u8, text, "always")) return .always;
    if (std.mem.eql(u8, text, "smartWithSelection")) return .smartWithSelection;
    if (std.mem.eql(u8, text, "smart")) return .smart;
    if (std.mem.eql(u8, text, "never")) return .never;
    return default;
}

/// Resolved Markdown settings the providers read. Defaults match the upstream
/// `package.json` defaults. The workbench replaces the callbacks with reads from
/// its configuration service.
pub const Settings = struct {
    context: *anyopaque = undefined,
    update_links_on_paste: ?*const fn (context: *anyopaque) bool = null,
    paste_url: ?*const fn (context: *anyopaque) smart.InsertMarkdownLink = null,
    paste_enabled: ?*const fn (context: *anyopaque) smart.InsertMarkdownLink = null,
    drop_enabled: ?*const fn (context: *anyopaque) smart.InsertMarkdownLink = null,
    /// `markdown.editor.drop.copyIntoWorkspace` / `.paste.copyIntoWorkspace`.
    drop_copy_into_workspace: ?*const fn (context: *anyopaque) drop_resource.CopyFilesSettings = null,
    paste_copy_into_workspace: ?*const fn (context: *anyopaque) drop_resource.CopyFilesSettings = null,

    fn updateLinksEnabled(self: Settings) bool {
        return if (self.update_links_on_paste) |callback| callback(self.context) else true;
    }

    fn pasteUrl(self: Settings) smart.InsertMarkdownLink {
        return if (self.paste_url) |callback| callback(self.context) else .smartWithSelection;
    }

    fn pasteEnabled(self: Settings) smart.InsertMarkdownLink {
        return if (self.paste_enabled) |callback| callback(self.context) else .smart;
    }

    fn dropEnabled(self: Settings) smart.InsertMarkdownLink {
        return if (self.drop_enabled) |callback| callback(self.context) else .smart;
    }

    fn dropCopyIntoWorkspace(self: Settings) drop_resource.CopyFilesSettings {
        return if (self.drop_copy_into_workspace) |callback| callback(self.context) else .media_files;
    }

    fn pasteCopyIntoWorkspace(self: Settings) drop_resource.CopyFilesSettings {
        return if (self.paste_copy_into_workspace) |callback| callback(self.context) else .media_files;
    }
};

/// Resolved `markdown.editor.filePaste.videoSnippet`/`audioSnippet` values.
/// `null` keeps `shared.createUriListSnippet`'s upstream fallback string.
/// Slices are borrowed for the provider call.
pub const MediaSnippets = struct {
    video: ?[]const u8 = null,
    audio: ?[]const u8 = null,
};

/// Host seams for the document workspace and the resource-scoped `markdown.*`
/// settings. The workbench backs them with its workspace context service,
/// file service and configuration service; a bare test host may omit them, in
/// which case the providers keep the previous no-workspace behavior.
pub const Workspace = struct {
    context: *anyopaque = undefined,
    /// `vscode.workspace.getWorkspaceFolder(uri)?.uri`; the returned URI is
    /// allocated from the supplied arena.
    get_workspace_folder: ?*const fn (*anyopaque, Allocator, URI) ?URI = null,
    /// All workspace folders, allocated from the supplied arena.
    get_workspace_folders: ?*const fn (*anyopaque, Allocator) anyerror![]const URI = null,
    /// `vscode.workspace.isTrusted`.
    is_trusted: ?*const fn (*anyopaque) bool = null,
    /// `vscode.workspace.fs.stat`.
    stat: ?*const fn (*anyopaque, URI) anyerror!copy_files.FileStat = null,
    /// `vscode.workspace.openTextDocument(uri)` used by the update-links
    /// provider. The document allocation is owned by the supplied arena.
    open_text_document: ?*const fn (*anyopaque, Allocator, URI) anyerror!?service_workspace.OwnedTextDocument = null,
    /// `vscode.workspace.getConfiguration('markdown', document)` projected to
    /// `copyFiles.destination`/`copyFiles.overwriteBehavior`.
    copy_files_configuration: ?*const fn (*anyopaque, Allocator, URI) anyerror!copy_files.CopyFileConfiguration = null,
    /// Resource-scoped `markdown.*` settings shared with the language service.
    config_for: ?*const fn (*anyopaque, Allocator, URI) LsConfiguration = null,
    /// `vscode.workspace.getConfiguration('markdown', document)` projected to
    /// `editor.filePaste.videoSnippet`/`audioSnippet`.
    media_snippets: ?*const fn (*anyopaque, Allocator, URI) MediaSnippets = null,
    /// `Date.now()` for `${unixTime}`/`${isoTime}` destination variables.
    now_ms: ?*const fn (*anyopaque) i64 = null,
};

/// Owns the four provider contexts and the parser they share. Allocated once
/// by `MarkdownLanguageFeatures` (stable address) for the workbench lifetime.
pub const Bundle = struct {
    allocator: Allocator,
    settings: Settings,
    /// Fallback configuration and workspace for hosts that do not inject
    /// resource-scoped settings; the workbench replaces both.
    config: LsConfiguration,
    workspace: Workspace = .{},
    engine: MarkdownEngine,
    update_links: UpdateLinksContext,
    paste_url: PasteUrlContext,
    resource_paste: ResourcePasteContext,
    drop: DropContext,

    pub fn create(allocator: Allocator, settings: Settings) !*Bundle {
        const self = try allocator.create(Bundle);
        self.* = .{
            .allocator = allocator,
            .settings = settings,
            .config = .{},
            .workspace = .{},
            .engine = markdown_engine.createNewMarkdownEngine(),
            .update_links = undefined,
            .paste_url = undefined,
            .resource_paste = undefined,
            .drop = undefined,
        };
        self.update_links = .{ .bundle = self };
        self.paste_url = .{ .bundle = self };
        self.resource_paste = .{ .bundle = self };
        self.drop = .{ .bundle = self };
        return self;
    }

    pub fn destroy(self: *Bundle) void {
        const allocator = self.allocator;
        self.update_links.deinit();
        allocator.destroy(self);
    }

    /// Resource-scoped `markdown.*` configuration for one document.
    fn configFor(self: *const Bundle, arena: Allocator, document_uri: URI) LsConfiguration {
        const callback = self.workspace.config_for orelse return self.config;
        return callback(self.workspace.context, arena, document_uri);
    }

    /// Resource-scoped media snippets for one document.
    fn mediaSnippets(self: *const Bundle, arena: Allocator, document_uri: URI) MediaSnippets {
        const callback = self.workspace.media_snippets orelse return .{};
        return callback(self.workspace.context, arena, document_uri);
    }

    /// Builds the `IWorkspace` the update-pasted-links provider evaluates
    /// links against. The folder slice and any opened document belong to
    /// `arena`; `context` stays the stable bundle address.
    fn resolveWorkspace(self: *Bundle, arena: Allocator) IWorkspace {
        const folders: []const URI = if (self.workspace.get_workspace_folders) |callback|
            callback(self.workspace.context, arena) catch &.{}
        else
            &.{};
        return .{
            .context = self,
            .workspace_folders = folders,
            .open_markdown_document = openWorkspaceDocument,
            .stat = statWorkspaceResource,
        };
    }

    fn openWorkspaceDocument(context: *anyopaque, arena: Allocator, uri: URI) anyerror!?service_workspace.OwnedTextDocument {
        const self: *Bundle = @ptrCast(@alignCast(context));
        const callback = self.workspace.open_text_document orelse return null;
        return callback(self.workspace.context, arena, uri);
    }

    fn statWorkspaceResource(context: *anyopaque, arena: Allocator, uri: URI) anyerror!?service_workspace.FileStat {
        _ = arena;
        const self: *Bundle = @ptrCast(@alignCast(context));
        const callback = self.workspace.stat orelse return null;
        const stat = callback(self.workspace.context, uri) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return .{ .is_directory = (stat.type & copy_files.FileType.directory) != 0 };
    }

    fn getWorkspaceFolderThunk(context: *const anyopaque, arena: Allocator, uri: URI) ?URI {
        const self: *const Bundle = @ptrCast(@alignCast(context));
        const callback = self.workspace.get_workspace_folder orelse return null;
        return callback(self.workspace.context, arena, uri);
    }

    fn noWorkspaceFolder(_: *const anyopaque, _: Allocator, _: URI) ?URI {
        return null;
    }

    fn statThunk(context: *const anyopaque, uri: URI) anyerror!copy_files.FileStat {
        const self: *const Bundle = @ptrCast(@alignCast(context));
        const callback = self.workspace.stat orelse return error.FileNotFound;
        return callback(self.workspace.context, uri);
    }

    fn workspaceFolders(self: *const Bundle, arena: Allocator) []const URI {
        const callback = self.workspace.get_workspace_folders orelse return &.{};
        return callback(self.workspace.context, arena) catch &.{};
    }

    /// Options for `createEditForMediaFiles`, resolved for one document and
    /// request arena.
    fn resourceOptions(self: *Bundle, arena: Allocator, document_uri: URI, copy_into_workspace: drop_resource.CopyFilesSettings) !drop_resource.Options {
        const config = if (self.workspace.copy_files_configuration) |callback|
            callback(self.workspace.context, arena, document_uri) catch copy_files.getCopyFileConfiguration(&.{}, null)
        else
            copy_files.getCopyFileConfiguration(&.{}, null);
        const get_workspace_folder = if (self.workspace.get_workspace_folder != null)
            copy_files.GetWorkspaceFolder{ .context = self, .get_fn = getWorkspaceFolderThunk }
        else
            copy_files.GetWorkspaceFolder{ .context = undefined, .get_fn = noWorkspaceFolder };
        const stat: ?copy_files.FileSystem = if (self.workspace.stat != null)
            .{ .context = self, .stat_fn = statThunk }
        else
            null;
        const snippets = self.mediaSnippets(arena, document_uri);
        return .{
            .copy_into_workspace = copy_into_workspace,
            .config = config,
            .get_workspace_folder = get_workspace_folder,
            .workspace_folders = self.workspaceFolders(arena),
            .is_trusted = if (self.workspace.is_trusted) |callback| callback(self.workspace.context) else true,
            .stat = stat,
            .now_ms = if (self.workspace.now_ms) |callback| callback(self.workspace.context) else 0,
            .video_snippet = snippets.video,
            .audio_snippet = snippets.audio,
        };
    }

    pub fn updateLinksProvider(self: *Bundle) languages.DocumentPasteEditProvider {
        return .{
            .context = &self.update_links,
            .id = "markdown.updatePastedLinks",
            .copy_mime_types = &.{update_links_metadata_mime},
            .paste_mime_types = &.{update_links_metadata_mime},
            .provided_paste_edit_kinds = &.{HierarchicalKind.init(update_links_kind)},
            .prepare_document_paste = prepareUpdateLinks,
            .provide_document_paste_edits = provideUpdateLinks,
        };
    }

    pub fn pasteUrlProvider(self: *Bundle) languages.DocumentPasteEditProvider {
        return .{
            .context = &self.paste_url,
            .id = "markdown.pasteUrl",
            .paste_mime_types = &.{mimes.Mimes.text},
            .provided_paste_edit_kinds = &.{
                HierarchicalKind.init(shared.EditKind.base_link.value()),
                HierarchicalKind.init(shared.EditKind.link.value()),
                HierarchicalKind.init(shared.EditKind.image.value()),
                HierarchicalKind.init(shared.EditKind.audio.value()),
                HierarchicalKind.init(shared.EditKind.video.value()),
            },
            .provide_document_paste_edits = providePasteUrl,
        };
    }

    pub fn resourcePasteProvider(self: *Bundle) languages.DocumentPasteEditProvider {
        return .{
            .context = &self.resource_paste,
            .id = "markdown.pasteResource",
            .paste_mime_types = &resource_mime_types,
            .provided_paste_edit_kinds = &resource_edit_kinds,
            .provide_document_paste_edits = providePasteResource,
        };
    }

    pub fn dropProvider(self: *Bundle) languages.DocumentDropEditProvider {
        return .{
            .context = &self.drop,
            .id = "markdown.dropResource",
            .drop_mime_types = &drop_mime_types,
            .provided_drop_edit_kinds = &resource_edit_kinds,
            .provide_document_drop_edits = provideDrop,
        };
    }
};

// ─── Shared conversion helpers ──────────────────────────────────────────────

fn editorRangeToService(range: Range) service_range.Range {
    return .{
        .start = .{ .line = range.startLineNumber - 1, .character = range.startColumn - 1 },
        .end = .{ .line = range.endLineNumber - 1, .character = range.endColumn - 1 },
    };
}

fn editorPositionToService(position: Position) service_position.Position {
    return .{ .line = position.lineNumber - 1, .character = position.column - 1 };
}

fn serviceRangeToEditor(range: service_range.Range) Range {
    return Range.init(
        range.start.line + 1,
        range.start.character + 1,
        range.end.line + 1,
        range.end.character + 1,
    );
}

/// Builds the service's borrowed-text document for one editor model. The text
/// and URI are copied into `arena`.
fn modelDocument(arena: Allocator, model: *TextModel) !ServiceTextDocument {
    const uri = try std_uri.resourceKey(arena, model.uri());
    var value = try model.getValue(.TextDefined, false);
    defer value.deinit();
    return ServiceTextDocument.init(
        arena,
        uri,
        model.getLanguageId(),
        @intCast(model.getVersionId()),
        try arena.dupe(u8, value.items),
    );
}

/// One workspace text edit per `SnippetTextEdit`/service edit, owned by
/// `allocator`.
fn workspaceEditFromSnippets(
    allocator: Allocator,
    model: *TextModel,
    snippets: []const shared.SnippetTextEdit,
) !languages.WorkspaceEdit {
    const edits = try allocator.alloc(languages.WorkspaceResourceEdit, snippets.len);
    errdefer allocator.free(edits);
    var initialized: usize = 0;
    errdefer for (edits[0..initialized]) |entry| switch (entry) {
        .text => |text| allocator.free(text.text),
        .file => {},
    };
    for (snippets, edits) |snippet, *out| {
        out.* = .{ .text = .{
            .resource = model.uri(),
            .range = serviceRangeToEditor(snippet.range),
            .text = try allocator.dupe(u8, snippet.snippet.value),
            .insert_as_snippet = true,
        } };
        initialized += 1;
    }
    return .{ .edits = edits };
}

fn workspaceEditFromServiceEdits(
    allocator: Allocator,
    model: *TextModel,
    edits: []const service_edit.TextEdit,
) !languages.WorkspaceEdit {
    const resource_edits = try allocator.alloc(languages.WorkspaceResourceEdit, edits.len);
    errdefer allocator.free(resource_edits);
    var initialized: usize = 0;
    errdefer for (resource_edits[0..initialized]) |entry| switch (entry) {
        .text => |text| allocator.free(text.text),
        .file => {},
    };
    for (edits, resource_edits) |edit, *out| {
        out.* = .{ .text = .{
            .resource = model.uri(),
            .range = serviceRangeToEditor(edit.range),
            .text = try allocator.dupe(u8, edit.new_text),
        } };
        initialized += 1;
    }
    return .{ .edits = resource_edits };
}

/// One file-create edit per new media file. The URI and byte slices stay owned
/// by the `dropOrPasteResource.Edit` the request keeps alive.
fn workspaceEditFromFiles(
    allocator: Allocator,
    files: []const drop_resource.NewFile,
) !languages.WorkspaceEdit {
    const edits = try allocator.alloc(languages.WorkspaceResourceEdit, files.len);
    errdefer allocator.free(edits);
    for (files, edits) |file, *out| {
        out.* = .{ .file = .{
            .new_resource = file.uri,
            .options = .{
                .overwrite = file.overwrite,
                .contents = file.contents,
            },
        } };
    }
    return .{ .edits = edits };
}

fn freeWorkspaceEdit(allocator: Allocator, edit: languages.WorkspaceEdit) void {
    for (edit.edits) |entry| switch (entry) {
        .text => |text| allocator.free(text.text),
        .file => {},
    };
    allocator.free(edit.edits);
}

// Upstream `UpdatePastedLinksEditProvider` yields to `Text`.
const text_yield = [_]languages.DropYieldTo{.{ .kind = HierarchicalKind.init(shared.EditKind.text.value()) }};
// Upstream `ResourcePasteOrDropProvider.#yieldTo`: `Text` plus notebook
// attachment edits, with `uri` appended when the Markdown link is not the
// default insertion.
const attachment_yield = [_]languages.DropYieldTo{
    .{ .kind = HierarchicalKind.init(shared.EditKind.text.value()) },
    .{ .kind = HierarchicalKind.init("markdown.link.image.attachment") },
};
const attachment_and_uri_yield = [_]languages.DropYieldTo{
    .{ .kind = HierarchicalKind.init(shared.EditKind.text.value()) },
    .{ .kind = HierarchicalKind.init("markdown.link.image.attachment") },
    .{ .kind = HierarchicalKind.init("uri") },
};

fn serviceKindToEditKind(kind: HierarchicalKind) ?shared.EditKind {
    if (kind.value.len == 0 or std.mem.eql(u8, kind.value, "markdown")) return .base_link;
    for ([_]shared.EditKind{ .base_link, .link, .image, .audio, .video, .text, .uri }) |candidate| {
        if (std.mem.eql(u8, candidate.value(), kind.value)) return candidate;
    }
    if (std.mem.startsWith(u8, kind.value, "markdown.link.")) return .base_link;
    return null;
}

/// Owns one provider's returned `DocumentPasteEdit` array, workspace edit and
/// (for media edits) the snippet/file payload the strings point into.
const OwnedPasteEdit = struct {
    allocator: Allocator,
    edits: []languages.DocumentPasteEdit,
    workspace_edit: ?languages.WorkspaceEdit = null,
    resource_edit: ?*drop_resource.Edit = null,
    owned_yield_to: ?[]languages.DropYieldTo = null,

    fn dispose(self: *OwnedPasteEdit) void {
        if (self.workspace_edit) |edit| freeWorkspaceEdit(self.allocator, edit);
        if (self.owned_yield_to) |yield_to| self.allocator.free(yield_to);
        self.allocator.free(self.edits);
        if (self.resource_edit) |edit| {
            edit.deinit();
            self.allocator.destroy(edit);
        }
        self.allocator.destroy(self);
    }
};

const PasteSessionEdit = struct {
    title: []const u8,
    kind: HierarchicalKind,
    insert_text: languages.DocumentInsertText = .{ .plain = "" },
    workspace_edit: ?languages.WorkspaceEdit = null,
    yield_to: ?[]const languages.DropYieldTo = null,
    owned_yield_to: ?[]languages.DropYieldTo = null,
    resource_edit: ?*drop_resource.Edit = null,
};

fn makePasteSession(allocator: Allocator, value: PasteSessionEdit) !languages.DocumentPasteEditsSession {
    const edits = try allocator.alloc(languages.DocumentPasteEdit, 1);
    errdefer allocator.free(edits);
    edits[0] = .{
        .title = value.title,
        .kind = value.kind,
        .insert_text = value.insert_text,
        .additional_edit = value.workspace_edit,
        .yield_to = value.yield_to orelse if (value.owned_yield_to) |owned| owned else null,
    };
    const holder = try allocator.create(OwnedPasteEdit);
    holder.* = .{
        .allocator = allocator,
        .edits = edits,
        .workspace_edit = value.workspace_edit,
        .resource_edit = value.resource_edit,
        .owned_yield_to = value.owned_yield_to,
    };
    return .{
        .edits = edits,
        .disposable = IDisposable.from(OwnedPasteEdit, holder, OwnedPasteEdit.dispose),
    };
}

/// Moves a media edit into provider-owned storage, returning null on OOM.
fn ownResourceEdit(allocator: Allocator, edit: drop_resource.Edit) !*drop_resource.Edit {
    const owned = try allocator.create(drop_resource.Edit);
    owned.* = edit;
    return owned;
}

// ─── updatePastedLinks ──────────────────────────────────────────────────────

const UpdateLinksContext = struct {
    bundle: *Bundle,
    /// The copy metadata JSON is a borrowed payload of the controller's current
    /// copy operation. `handleCopy` clears the previous operation before
    /// asking providers to prepare, so only the latest payload can be live.
    last_metadata: ?[]u8 = null,

    fn deinit(self: *UpdateLinksContext) void {
        if (self.last_metadata) |value| self.bundle.allocator.free(value);
        self.last_metadata = null;
    }
};

fn prepareUpdateLinks(
    context: *anyopaque,
    allocator: Allocator,
    model: *TextModel,
    ranges: []const Range,
    transfer: *const data_transfer.VSDataTransfer,
    token: CancellationToken,
    callback: languages.PrepareDocumentPasteCallback,
) anyerror!?IDisposable {
    _ = ranges;
    _ = transfer;
    if (token.isCancellationRequested()) {
        callback.complete(callback.context, null);
        return null;
    }
    const self: *UpdateLinksContext = @ptrCast(@alignCast(context));
    const bundle = self.bundle;
    if (!bundle.settings.updateLinksEnabled()) {
        callback.complete(callback.context, null);
        return null;
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var document = try modelDocument(arena, model);
    const document_uri = service_uri.parse(arena, document.uri) catch {
        callback.complete(callback.context, null);
        return null;
    };
    const config = bundle.configFor(arena, document_uri);
    var provider = update_pasted.MdUpdatePastedLinksProvider.init(&config, bundle.resolveWorkspace(arena));
    const json = provider.prepareDocumentPaste(bundle.allocator, &document) catch {
        callback.complete(callback.context, null);
        return null;
    };
    if (self.last_metadata) |old| bundle.allocator.free(old);
    self.last_metadata = json;

    var prepared = data_transfer.VSDataTransfer.init(allocator);
    prepared.append(
        update_links_metadata_mime,
        data_transfer.createStringDataTransferItem(json, null),
    ) catch {
        prepared.deinit();
        callback.complete(callback.context, null);
        return null;
    };
    callback.complete(callback.context, prepared);
    return null;
}

fn provideUpdateLinks(
    context: *anyopaque,
    allocator: Allocator,
    model: *TextModel,
    ranges: []const Range,
    transfer: *const data_transfer.VSDataTransfer,
    paste_context: languages.DocumentPasteContext,
    token: CancellationToken,
    callback: languages.DocumentPasteEditsCallback,
) anyerror!?IDisposable {
    const self: *UpdateLinksContext = @ptrCast(@alignCast(context));
    const bundle = self.bundle;
    if (!bundle.settings.updateLinksEnabled() or token.isCancellationRequested()) {
        callback.complete(callback.context, null);
        return null;
    }
    const metadata_item = transfer.get(update_links_metadata_mime) orelse {
        callback.complete(callback.context, null);
        return null;
    };
    const text_item = transfer.get(mimes.Mimes.text) orelse {
        callback.complete(callback.context, null);
        return null;
    };

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const metadata = metadata_item.asString(arena) catch {
        callback.complete(callback.context, null);
        return null;
    };
    const text = text_item.asString(arena) catch {
        callback.complete(callback.context, null);
        return null;
    };
    if (text.len == 0) {
        callback.complete(callback.context, null);
        return null;
    }

    var target_document = modelDocument(arena, model) catch {
        callback.complete(callback.context, null);
        return null;
    };
    const pastes = arena.alloc(service_edit.TextEdit, ranges.len) catch {
        callback.complete(callback.context, null);
        return null;
    };
    for (ranges, pastes) |range, *paste| {
        paste.* = .{ .range = editorRangeToService(range), .new_text = text };
    }

    const target_uri = service_uri.parse(arena, target_document.uri) catch {
        callback.complete(callback.context, null);
        return null;
    };
    const config = bundle.configFor(arena, target_uri);
    var provider = update_pasted.MdUpdatePastedLinksProvider.init(&config, bundle.resolveWorkspace(arena));
    const edits = provider.provideDocumentPasteEdits(allocator, &target_document, pastes, metadata) catch {
        callback.complete(callback.context, null);
        return null;
    };
    const service_edits = edits orelse {
        callback.complete(callback.context, null);
        return null;
    };
    defer update_pasted.deinitEdits(allocator, service_edits);
    if (service_edits.len == 0) {
        callback.complete(callback.context, null);
        return null;
    }

    const workspace_edit = workspaceEditFromServiceEdits(allocator, model, service_edits) catch {
        callback.complete(callback.context, null);
        return null;
    };
    const yield_to: ?[]const languages.DropYieldTo = blk: {
        if (paste_context.only) |only| {
            if (HierarchicalKind.init(update_links_kind).contains(only)) break :blk null;
        }
        break :blk &text_yield;
    };
    const session = makePasteSession(allocator, .{
        .title = "Paste and update pasted links",
        .kind = HierarchicalKind.init(update_links_kind),
        .workspace_edit = workspace_edit,
        .yield_to = yield_to,
    }) catch {
        freeWorkspaceEdit(allocator, workspace_edit);
        callback.complete(callback.context, null);
        return null;
    };
    callback.complete(callback.context, session);
    return null;
}

// ─── pasteUrl ───────────────────────────────────────────────────────────────

const PasteUrlContext = struct {
    bundle: *Bundle,
};

fn providePasteUrl(
    context: *anyopaque,
    allocator: Allocator,
    model: *TextModel,
    ranges: []const Range,
    transfer: *const data_transfer.VSDataTransfer,
    paste_context: languages.DocumentPasteContext,
    token: CancellationToken,
    callback: languages.DocumentPasteEditsCallback,
) anyerror!?IDisposable {
    const self: *PasteUrlContext = @ptrCast(@alignCast(context));
    const bundle = self.bundle;
    if (token.isCancellationRequested()) {
        callback.complete(callback.context, null);
        return null;
    }
    const setting = bundle.settings.pasteUrl();
    if (setting == .never) {
        callback.complete(callback.context, null);
        return null;
    }
    const text_item = transfer.get(mimes.Mimes.text) orelse {
        callback.complete(callback.context, null);
        return null;
    };

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = text_item.asString(arena) catch {
        callback.complete(callback.context, null);
        return null;
    };
    if (text.len == 0) {
        callback.complete(callback.context, null);
        return null;
    }
    const document = modelDocument(arena, model) catch {
        callback.complete(callback.context, null);
        return null;
    };
    const document_uri = extension_uri.parse(arena, document.uri) catch {
        callback.complete(callback.context, null);
        return null;
    };
    var extension_doc = ExtensionTextDocument.create(arena, document_uri, document.text) catch {
        callback.complete(callback.context, null);
        return null;
    };
    defer extension_doc.deinit();

    const service_ranges = arena.alloc(extension_text_document.Range, ranges.len) catch {
        callback.complete(callback.context, null);
        return null;
    };
    for (ranges, service_ranges) |range, *out| out.* = editorRangeToService(range);

    const parser = bundle.engine.parser();
    const context_only = if (paste_context.only) |only| serviceKindToEditKind(only) else null;
    const media_snippets = bundle.mediaSnippets(arena, document_uri);
    const edit = paste_url.provideDocumentPasteEdits(
        allocator,
        parser,
        &extension_doc,
        service_ranges,
        text,
        context_only,
        setting,
        media_snippets.video,
        media_snippets.audio,
    ) catch {
        callback.complete(callback.context, null);
        return null;
    };
    var paste_edit = edit orelse {
        callback.complete(callback.context, null);
        return null;
    };
    defer paste_edit.deinit();
    const workspace_edit = workspaceEditFromSnippets(allocator, model, paste_edit.edits()) catch {
        callback.complete(callback.context, null);
        return null;
    };
    const owned_yield_to: ?[]languages.DropYieldTo = if (paste_edit.yield_to.len > 0) blk: {
        const kinds = allocator.alloc(languages.DropYieldTo, paste_edit.yield_to.len) catch {
            freeWorkspaceEdit(allocator, workspace_edit);
            callback.complete(callback.context, null);
            return null;
        };
        for (paste_edit.yield_to, kinds) |kind, *out| out.* = .{ .kind = HierarchicalKind.init(kind.value()) };
        break :blk kinds;
    } else null;
    const session = makePasteSession(allocator, .{
        .title = paste_edit.label(),
        .kind = HierarchicalKind.init(paste_edit.kind().value()),
        .workspace_edit = workspace_edit,
        .owned_yield_to = owned_yield_to,
    }) catch {
        if (owned_yield_to) |kinds| allocator.free(kinds);
        freeWorkspaceEdit(allocator, workspace_edit);
        callback.complete(callback.context, null);
        return null;
    };
    callback.complete(callback.context, session);
    return null;
}

// ─── resource paste (media/files + uri-list) ───────────────────────────────

const ResourcePasteContext = struct {
    bundle: *Bundle,
};

/// Port of `ResourcePasteOrDropProvider.provideDocumentPasteEdits`. Media
/// files are copied into the workspace first; a `text/uri-list` transfer is
/// used when no media edit exists, exactly like upstream `#createEdit`.
fn providePasteResource(
    context: *anyopaque,
    allocator: Allocator,
    model: *TextModel,
    ranges: []const Range,
    transfer: *const data_transfer.VSDataTransfer,
    paste_context: languages.DocumentPasteContext,
    token: CancellationToken,
    callback: languages.DocumentPasteEditsCallback,
) anyerror!?IDisposable {
    const self: *ResourcePasteContext = @ptrCast(@alignCast(context));
    const bundle = self.bundle;
    if (token.isCancellationRequested()) {
        callback.complete(callback.context, null);
        return null;
    }
    const setting = bundle.settings.pasteEnabled();
    if (setting == .never) {
        callback.complete(callback.context, null);
        return null;
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const document = modelDocument(arena, model) catch {
        callback.complete(callback.context, null);
        return null;
    };
    const document_uri = extension_uri.parse(arena, document.uri) catch {
        callback.complete(callback.context, null);
        return null;
    };
    var extension_doc = ExtensionTextDocument.create(arena, document_uri, document.text) catch {
        callback.complete(callback.context, null);
        return null;
    };
    defer extension_doc.deinit();
    const service_ranges = arena.alloc(extension_text_document.Range, ranges.len) catch {
        callback.complete(callback.context, null);
        return null;
    };
    for (ranges, service_ranges) |range, *out| out.* = editorRangeToService(range);
    const parser = bundle.engine.parser();

    const resource_options = bundle.resourceOptions(arena, document_uri, bundle.settings.pasteCopyIntoWorkspace()) catch {
        callback.complete(callback.context, null);
        return null;
    };
    if (drop_resource.createEditForMediaFiles(allocator, &extension_doc, transfer, resource_options, token) catch {
        callback.complete(callback.context, null);
        return null;
    }) |media_value| {
        var media = media_value;
        if (token.isCancellationRequested()) {
            media.deinit();
            callback.complete(callback.context, null);
            return null;
        }
        const workspace_edit = workspaceEditFromFiles(allocator, media.files) catch {
            media.deinit();
            callback.complete(callback.context, null);
            return null;
        };
        const smart_default = smart.shouldInsertMarkdownLinkByDefault(
            arena,
            parser,
            &extension_doc,
            setting,
            service_ranges,
            extension_cancellation.noopToken,
        ) catch false;
        const snippet = media.snippet;
        const label = media.label;
        const kind = media.kind;
        const owned_media = ownResourceEdit(allocator, media) catch {
            media.deinit();
            freeWorkspaceEdit(allocator, workspace_edit);
            callback.complete(callback.context, null);
            return null;
        };
        const session = makePasteSession(allocator, .{
            .title = label,
            .kind = HierarchicalKind.init(kind.value()),
            .insert_text = .{ .snippet = snippet },
            .workspace_edit = workspace_edit,
            .yield_to = if (smart_default) &attachment_yield else &attachment_and_uri_yield,
            .resource_edit = owned_media,
        }) catch {
            freeWorkspaceEdit(allocator, workspace_edit);
            owned_media.deinit();
            allocator.destroy(owned_media);
            callback.complete(callback.context, null);
            return null;
        };
        callback.complete(callback.context, session);
        return null;
    }

    if (transfer.get(mimes.Mimes.uriList)) |uri_item| {
        const uri_text = uri_item.asString(arena) catch {
            callback.complete(callback.context, null);
            return null;
        };
        var list = uri_list.UriList.from(arena, uri_text) catch {
            callback.complete(callback.context, null);
            return null;
        };
        if (list.entries.len > 0) {
            const context_only = if (paste_context.only) |only| serviceKindToEditKind(only) else null;
            // A single http(s) uri-list entry that also arrives as identical
            // text/plain is the browser address-bar copy; let the URL provider
            // handle it unless this paste explicitly asks for a base link.
            const single = list.entries[0];
            const is_http = std.ascii.eqlIgnoreCase(single.uri.scheme, "http") or
                std.ascii.eqlIgnoreCase(single.uri.scheme, "https");
            const requested_base_link = if (paste_context.only) |only| if (serviceKindToEditKind(only)) |kind| kind.contains(shared.EditKind.base_link) else false else false;
            if (list.entries.len == 1 and is_http and !requested_base_link) {
                if (transfer.get(mimes.Mimes.text)) |text_item| {
                    const plain = text_item.asString(arena) catch "";
                    if (plain.len > 0 and textMatchesUriList(arena, plain, &list)) {
                        callback.complete(callback.context, null);
                        return null;
                    }
                }
            }
            const media_snippets = bundle.mediaSnippets(arena, document_uri);
            var edit = shared.createInsertUriListEdit(allocator, &extension_doc, service_ranges, &list, .{
                .link_kind_hint = if (context_only) |kind| .{ .kind = kind } else null,
                .workspace_folders = bundle.workspaceFolders(arena),
                .video_snippet = media_snippets.video,
                .audio_snippet = media_snippets.audio,
            }) catch {
                callback.complete(callback.context, null);
                return null;
            };
            if (edit) |*value| {
                defer value.deinit();
                const workspace_edit = workspaceEditFromSnippets(allocator, model, value.edits) catch {
                    callback.complete(callback.context, null);
                    return null;
                };
                const smart_default = smart.shouldInsertMarkdownLinkByDefault(
                    arena,
                    parser,
                    &extension_doc,
                    setting,
                    service_ranges,
                    extension_cancellation.noopToken,
                ) catch false;
                const session = makePasteSession(allocator, .{
                    .title = value.label,
                    .kind = HierarchicalKind.init(value.kind.value()),
                    .workspace_edit = workspace_edit,
                    .yield_to = if (smart_default) &attachment_yield else &attachment_and_uri_yield,
                }) catch {
                    freeWorkspaceEdit(allocator, workspace_edit);
                    callback.complete(callback.context, null);
                    return null;
                };
                callback.complete(callback.context, session);
                return null;
            }
        }
    }

    callback.complete(callback.context, null);
    return null;
}

// ─── drop ───────────────────────────────────────────────────────────────────

const DropContext = struct {
    bundle: *Bundle,
};

const OwnedDropEdit = struct {
    allocator: Allocator,
    edits: []languages.DocumentDropEdit,
    workspace_edit: ?languages.WorkspaceEdit = null,
    resource_edit: ?*drop_resource.Edit = null,
    owned_yield_to: ?[]languages.DropYieldTo = null,

    fn dispose(self: *OwnedDropEdit) void {
        if (self.workspace_edit) |edit| freeWorkspaceEdit(self.allocator, edit);
        if (self.owned_yield_to) |yield_to| self.allocator.free(yield_to);
        self.allocator.free(self.edits);
        if (self.resource_edit) |edit| {
            edit.deinit();
            self.allocator.destroy(edit);
        }
        self.allocator.destroy(self);
    }
};

const DropSessionEdit = struct {
    title: []const u8,
    kind: ?HierarchicalKind,
    insert_text: languages.DocumentInsertText = .{ .plain = "" },
    workspace_edit: ?languages.WorkspaceEdit = null,
    yield_to: ?[]const languages.DropYieldTo = null,
    owned_yield_to: ?[]languages.DropYieldTo = null,
    resource_edit: ?*drop_resource.Edit = null,
};

fn makeDropSession(allocator: Allocator, value: DropSessionEdit) !languages.DocumentDropEditsSession {
    const edits = try allocator.alloc(languages.DocumentDropEdit, 1);
    errdefer allocator.free(edits);
    edits[0] = .{
        .title = value.title,
        .kind = value.kind,
        .insert_text = value.insert_text,
        .additional_edit = value.workspace_edit,
        .yield_to = value.yield_to orelse if (value.owned_yield_to) |owned| owned else null,
    };
    const holder = try allocator.create(OwnedDropEdit);
    holder.* = .{
        .allocator = allocator,
        .edits = edits,
        .workspace_edit = value.workspace_edit,
        .resource_edit = value.resource_edit,
        .owned_yield_to = value.owned_yield_to,
    };
    return .{
        .edits = edits,
        .disposable = IDisposable.from(OwnedDropEdit, holder, OwnedDropEdit.dispose),
    };
}

fn textMatchesUriList(arena: Allocator, text: []const u8, list: *const uri_list.UriList) bool {
    if (list.entries.len == 0) return false;
    if (std.mem.eql(u8, text, list.entries[0].str)) return true;
    const parsed = service_uri.parse(arena, text) catch return false;
    for (list.entries) |entry| {
        const other = service_uri.parse(arena, entry.str) catch continue;
        if (service_path.isSameResource(parsed, other)) return true;
    }
    return false;
}

fn provideDrop(
    context: *anyopaque,
    allocator: Allocator,
    model: *TextModel,
    position: Position,
    transfer: *const data_transfer.VSDataTransfer,
    token: CancellationToken,
    callback: languages.DocumentDropEditsCallback,
) anyerror!?IDisposable {
    const self: *DropContext = @ptrCast(@alignCast(context));
    const bundle = self.bundle;
    if (token.isCancellationRequested()) {
        callback.complete(callback.context, null);
        return null;
    }
    const setting = bundle.settings.dropEnabled();
    if (setting == .never) {
        callback.complete(callback.context, null);
        return null;
    }
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const document = modelDocument(arena, model) catch {
        callback.complete(callback.context, null);
        return null;
    };
    const document_uri = extension_uri.parse(arena, document.uri) catch {
        callback.complete(callback.context, null);
        return null;
    };
    var extension_doc = ExtensionTextDocument.create(arena, document_uri, document.text) catch {
        callback.complete(callback.context, null);
        return null;
    };
    defer extension_doc.deinit();

    const drop_range = extension_text_document.Range.fromPositions(
        editorPositionToService(position),
        editorPositionToService(position),
    );
    const drop_ranges = [_]extension_text_document.Range{drop_range};
    const parser = bundle.engine.parser();

    // Media/files first, matching upstream `#createEdit`.
    const resource_options = bundle.resourceOptions(arena, document_uri, bundle.settings.dropCopyIntoWorkspace()) catch {
        callback.complete(callback.context, null);
        return null;
    };
    if (drop_resource.createEditForMediaFiles(allocator, &extension_doc, transfer, resource_options, token) catch {
        callback.complete(callback.context, null);
        return null;
    }) |media_value| {
        var media = media_value;
        if (token.isCancellationRequested()) {
            media.deinit();
            callback.complete(callback.context, null);
            return null;
        }
        const workspace_edit = workspaceEditFromFiles(allocator, media.files) catch {
            media.deinit();
            callback.complete(callback.context, null);
            return null;
        };
        const smart_default = smart.shouldInsertMarkdownLinkByDefault(
            arena,
            parser,
            &extension_doc,
            setting,
            &drop_ranges,
            extension_cancellation.noopToken,
        ) catch false;
        const snippet = media.snippet;
        const label = media.label;
        const kind = media.kind;
        const owned_media = ownResourceEdit(allocator, media) catch {
            media.deinit();
            freeWorkspaceEdit(allocator, workspace_edit);
            callback.complete(callback.context, null);
            return null;
        };
        const session = makeDropSession(allocator, .{
            .title = label,
            .kind = HierarchicalKind.init(kind.value()),
            .insert_text = .{ .snippet = snippet },
            .workspace_edit = workspace_edit,
            .yield_to = if (smart_default) &attachment_yield else &attachment_and_uri_yield,
            .resource_edit = owned_media,
        }) catch {
            freeWorkspaceEdit(allocator, workspace_edit);
            owned_media.deinit();
            allocator.destroy(owned_media);
            callback.complete(callback.context, null);
            return null;
        };
        callback.complete(callback.context, session);
        return null;
    }

    if (transfer.get(mimes.Mimes.uriList)) |uri_item| {
        const uri_text = uri_item.asString(arena) catch {
            callback.complete(callback.context, null);
            return null;
        };
        var list = uri_list.UriList.from(arena, uri_text) catch {
            callback.complete(callback.context, null);
            return null;
        };
        if (list.entries.len > 0) {
            // A single http(s) uri-list entry that also arrives as identical
            // text/plain is the browser address-bar copy; let the URL provider
            // handle it.
            const single = list.entries[0];
            const is_http = std.ascii.eqlIgnoreCase(single.uri.scheme, "http") or
                std.ascii.eqlIgnoreCase(single.uri.scheme, "https");
            if (list.entries.len == 1 and is_http) {
                if (transfer.get(mimes.Mimes.text)) |text_item| {
                    const plain = text_item.asString(arena) catch "";
                    if (plain.len > 0 and textMatchesUriList(arena, plain, &list)) {
                        callback.complete(callback.context, null);
                        return null;
                    }
                }
            }
            const media_snippets = bundle.mediaSnippets(arena, document_uri);
            var edit = shared.createInsertUriListEdit(allocator, &extension_doc, &drop_ranges, &list, .{
                .workspace_folders = bundle.workspaceFolders(arena),
                .video_snippet = media_snippets.video,
                .audio_snippet = media_snippets.audio,
            }) catch {
                callback.complete(callback.context, null);
                return null;
            };
            if (edit) |*value| {
                defer value.deinit();
                const workspace_edit = workspaceEditFromSnippets(allocator, model, value.edits) catch {
                    callback.complete(callback.context, null);
                    return null;
                };
                const smart_default = smart.shouldInsertMarkdownLinkByDefault(
                    arena,
                    parser,
                    &extension_doc,
                    setting,
                    &drop_ranges,
                    extension_cancellation.noopToken,
                ) catch false;
                const session = makeDropSession(allocator, .{
                    .title = value.label,
                    .kind = HierarchicalKind.init(value.kind.value()),
                    .workspace_edit = workspace_edit,
                    .yield_to = if (smart_default) &attachment_yield else &attachment_and_uri_yield,
                }) catch {
                    freeWorkspaceEdit(allocator, workspace_edit);
                    callback.complete(callback.context, null);
                    return null;
                };
                callback.complete(callback.context, session);
                return null;
            }
        }
    }

    if (transfer.get(mimes.Mimes.text)) |text_item| {
        const text = text_item.asString(arena) catch {
            callback.complete(callback.context, null);
            return null;
        };
        const context_only = null;
        const media_snippets = bundle.mediaSnippets(arena, document_uri);
        const edit = paste_url.provideDocumentPasteEdits(
            allocator,
            parser,
            &extension_doc,
            &drop_ranges,
            text,
            context_only,
            setting,
            media_snippets.video,
            media_snippets.audio,
        ) catch {
            callback.complete(callback.context, null);
            return null;
        };
        if (edit) |created| {
            var value = created;
            defer value.deinit();
            const workspace_edit = workspaceEditFromSnippets(allocator, model, value.edits()) catch {
                callback.complete(callback.context, null);
                return null;
            };
            const owned_yield_to: ?[]languages.DropYieldTo = if (value.yield_to.len > 0) blk: {
                const kinds = allocator.alloc(languages.DropYieldTo, value.yield_to.len) catch {
                    freeWorkspaceEdit(allocator, workspace_edit);
                    callback.complete(callback.context, null);
                    return null;
                };
                for (value.yield_to, kinds) |kind, *out| out.* = .{ .kind = HierarchicalKind.init(kind.value()) };
                break :blk kinds;
            } else null;
            const session = makeDropSession(allocator, .{
                .title = value.label(),
                .kind = HierarchicalKind.init(value.kind().value()),
                .workspace_edit = workspace_edit,
                .owned_yield_to = owned_yield_to,
            }) catch {
                if (owned_yield_to) |kinds| allocator.free(kinds);
                freeWorkspaceEdit(allocator, workspace_edit);
                callback.complete(callback.context, null);
                return null;
            };
            callback.complete(callback.context, session);
            return null;
        }
    }

    callback.complete(callback.context, null);
    return null;
}

/// Registers the paste and drop providers for one Markdown selector. The
/// returned registrations must be disposed before the bundle.
pub const Registrations = struct {
    update_links: IDisposable,
    paste_url: IDisposable,
    resource_paste: IDisposable,
    drop: IDisposable,

    pub fn dispose(self: *Registrations) void {
        self.drop.dispose();
        self.resource_paste.dispose();
        self.paste_url.dispose();
        self.update_links.dispose();
        self.* = undefined;
    }
};

pub fn register(
    bundle: *Bundle,
    feature_service: *features.ILanguageFeaturesService,
    selector: @import("../../../../vs/editor/common/languageSelector.zig").Selector,
) !Registrations {
    const update_links = try feature_service.document_paste_edit_provider.register(selector, bundle.updateLinksProvider());
    errdefer update_links.dispose();
    const paste = try feature_service.document_paste_edit_provider.register(selector, bundle.pasteUrlProvider());
    errdefer paste.dispose();
    const resource_paste = try feature_service.document_paste_edit_provider.register(selector, bundle.resourcePasteProvider());
    errdefer resource_paste.dispose();
    const drop = try feature_service.document_drop_edit_provider.register(selector, bundle.dropProvider());
    errdefer drop.dispose();
    return .{ .update_links = update_links, .paste_url = paste, .resource_paste = resource_paste, .drop = drop };
}
