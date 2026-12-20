// Port of the `createEditForMediaFiles` half of
// `extensions/markdown-language-features/src/languageFeatures/copyFiles/dropOrPasteResource.ts`.
//
// Upstream reads `image/*`, `audio/*` and `video/*` entries from a
// `vscode.DataTransfer`, copies files that live outside the workspace into it
// through a `WorkspaceEdit` file create, and inserts a Markdown snippet for
// every file. This port keeps the same decisions and payload:
// - the destination `CopyFileConfiguration` and workspace/folder/trust
//   callbacks are injected by the host (the workbench reads `markdown.copyFiles.*`
//   from its configuration service and the workspace from its context service);
// - `IDataTransferFile.data` is read eagerly because the native file edit
//   carries `WorkspaceFileEdit.options.contents`; the bytes are owned by the
//   returned edit and are cloned by the bulk-edit service before it writes;
// - no file is written here. The provider returns the file-create workspace
//   edit plus the insertion snippet and lets the shared bulk-edit/file-service
//   path perform creation with version and confirmation semantics.
//
// Native adaptation: a transfer entry with the synthetic `files` mime type has
// no media root, so the media kind is inferred from the file name extension.
// Upstream only sees concrete `image/*`-style entries for file drops; without
// the inference the native drop host could not link dropped media files.
const std = @import("std");
const Allocator = std.mem.Allocator;

const data_transfer = @import("../../../../../vs/base/common/dataTransfer.zig");
const cancellation = @import("../../../../../vs/base/common/cancellation.zig");
const extension_cancellation = @import("../../util/cancellation.zig");

const mimes = @import("../../util/mimes.zig");
const schemes = @import("../../util/schemes.zig");
const uri_mod = @import("../../util/uri.zig");
const URI = uri_mod.URI;
const shared = @import("shared.zig");
const copy_files = @import("copyFiles.zig");
const new_file_path_generator = @import("newFilePathGenerator.zig");
const text_document = @import("../../types/textDocument.zig");
const ITextDocument = text_document.ITextDocument;

/// `CopyFilesSettings` from upstream `dropOrPasteResource.ts`.
pub const CopyFilesSettings = enum {
    never,
    media_files,
};

pub fn readCopyFilesSettings(value: ?[]const u8) CopyFilesSettings {
    if (value) |text| {
        if (std.mem.eql(u8, text, "never")) return .never;
    }
    return .media_files;
}

/// One transfer file. `new_file` is present for files outside the workspace
/// that must be created at `uri`; workspace files only contribute a link.
pub const FileEntry = struct {
    uri: URI,
    kind: mimes.MediaKind,
    new_file: ?NewFile = null,
};

pub const NewFile = struct {
    uri: std.Uri,
    contents: []const u8,
    overwrite: bool,
};

/// Host inputs for `createEditForMediaFiles`.
pub const Options = struct {
    copy_into_workspace: CopyFilesSettings,
    config: copy_files.CopyFileConfiguration,
    get_workspace_folder: copy_files.GetWorkspaceFolder,
    workspace_folders: []const URI = &.{},
    is_trusted: bool = true,
    stat: ?copy_files.FileSystem = null,
    now_ms: i64 = 0,
    /// `markdown.editor.filePaste.videoSnippet`/`audioSnippet`; `null` keeps
    /// the upstream fallback snippets in `shared.createUriListSnippet`.
    video_snippet: ?[]const u8 = null,
    audio_snippet: ?[]const u8 = null,
};

/// The owned result of `createEditForMediaFiles`: the insertion snippet, its
/// label/kind and the files to create. All strings, URIs and file bytes live in
/// `arena`; `deinit` releases them together. The provider keeps the edit alive
/// until the bulk-edit request that consumes `additional_edit` completes.
pub const Edit = struct {
    arena: std.heap.ArenaAllocator,
    snippet: []const u8,
    label: []const u8,
    kind: shared.EditKind,
    files: []const NewFile,

    pub fn deinit(self: *Edit) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

fn mediaKindForTransferEntry(mime: []const u8, file: data_transfer.IDataTransferFile) ?mimes.MediaKind {
    if (mimes.getMediaKindForMime(mime)) |kind| return kind;
    if (!std.ascii.eqlIgnoreCase(mime, "files")) return null;
    const extension_with_dot = uri_mod.pathExtname(file.name);
    const extension = if (extension_with_dot.len > 0) extension_with_dot[1..] else "";
    if (extension.len > 32) return null;
    var lower_buf: [32]u8 = undefined;
    for (extension, 0..) |ch, idx| lower_buf[idx] = std.ascii.toLower(ch);
    return mimes.mediaKindForExtension(lower_buf[0..extension.len]);
}

fn statMissing(_: *const anyopaque, _: URI) anyerror!copy_files.FileStat {
    return error.FileNotFound;
}

fn existsFromStat(context: *const anyopaque, uri: URI) anyerror!bool {
    const fs: *const copy_files.FileSystem = @ptrCast(@alignCast(context));
    _ = fs.stat(uri) catch return false;
    return true;
}

fn toStdUri(arena: Allocator, uri: URI) !std.Uri {
    // Construct typed components directly so literal `#`, `?`, or `%` in paths
    // are not re-parsed as URI delimiters.
    return .{
        .scheme = try arena.dupe(u8, uri.scheme),
        .host = if (uri.authority.len > 0) .{ .raw = try arena.dupe(u8, uri.authority) } else null,
        .path = .{ .raw = try arena.dupe(u8, uri.path) },
        .query = if (uri.query.len > 0) .{ .raw = try arena.dupe(u8, uri.query) } else null,
        .fragment = if (uri.fragment.len > 0) .{ .raw = try arena.dupe(u8, uri.fragment) } else null,
    };
}

/// Port of `ResourcePasteOrDropProvider.createEditForMediaFiles`.
pub fn createEditForMediaFiles(
    allocator: Allocator,
    document: *const ITextDocument,
    transfer: *const data_transfer.VSDataTransfer,
    options: Options,
    token: cancellation.CancellationToken,
) !?Edit {
    if (options.copy_into_workspace != .media_files) return null;
    const document_uri = document.uri;
    if (std.ascii.eqlIgnoreCase(document_uri.scheme, schemes.Schemes.untitled)) return null;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    var generator = new_file_path_generator.NewFilePathGenerator.init(allocator);
    defer generator.deinit();

    const fs = options.stat orelse copy_files.FileSystem{ .context = undefined, .stat_fn = statMissing };
    const exists = new_file_path_generator.Exists{ .context = &fs, .exists_fn = existsFromStat };

    var entries: std.ArrayList(FileEntry) = .empty;
    var new_files: std.ArrayList(NewFile) = .empty;
    var snippet_uris: std.ArrayList(shared.SnippetUri) = .empty;

    var iterator = transfer.entries();
    while (iterator.next()) |entry| {
        const file = entry.item.asFile() orelse continue;
        const kind = mediaKindForTransferEntry(entry.mime, file) orelse continue;

        if (file.uri) |file_std_uri| {
            const file_uri = try uri_mod.fromStd(arena, file_std_uri);
            // If the file is already in a workspace, we don't want to create a
            // copy of it.
            if (options.get_workspace_folder.get(arena, file_uri) != null) {
                try entries.append(arena, .{ .uri = file_uri, .kind = kind });
                try snippet_uris.append(arena, .{ .uri = file_uri, .kind = kind });
                continue;
            }
        }

        if (token.isCancellationRequested()) return null;
        const extension_token = extension_cancellation.CancellationToken{ .cancelled = token.isCancellationRequested() };
        const new_path = (try generator.getNewFilePath(arena, document_uri, file.name, .{
            .config = options.config,
            .get_workspace_folder = options.get_workspace_folder,
            .workspace_folders = options.workspace_folders,
            .is_trusted = options.is_trusted,
            .exists = exists,
            .fs = fs,
            .now_ms = options.now_ms,
        }, extension_token)) orelse continue;

        // Native adaptations: eager bytes and a typed URI for the file edit.
        const contents = file.data(arena) catch continue;
        const std_uri = toStdUri(arena, new_path.uri) catch continue;
        try entries.append(arena, .{
            .uri = new_path.uri,
            .kind = kind,
            .new_file = .{ .uri = std_uri, .contents = contents, .overwrite = new_path.overwrite },
        });
        try snippet_uris.append(arena, .{ .uri = new_path.uri, .kind = kind });
        try new_files.append(arena, .{ .uri = std_uri, .contents = contents, .overwrite = new_path.overwrite });
    }

    if (entries.items.len == 0) return null;

    const snippet = (try shared.createUriListSnippet(arena, document_uri, snippet_uris.items, .{
        .video_snippet = options.video_snippet,
        .audio_snippet = options.audio_snippet,
    })) orelse return null;
    const label_and_kind = shared.getSnippetLabelAndKind(.{
        .inserted_audio_count = snippet.inserted_audio_count,
        .inserted_video_count = snippet.inserted_video_count,
        .inserted_image_count = snippet.inserted_image_count,
        .inserted_link_count = snippet.inserted_link_count,
    });
    return .{
        .arena = arena_state,
        .snippet = snippet.snippet.value,
        .label = label_and_kind.label,
        .kind = label_and_kind.kind,
        .files = try new_files.toOwnedSlice(arena),
    };
}

const testing = std.testing;

const TestDocument = struct {
    doc: ITextDocument,
    arena: std.heap.ArenaAllocator,

    fn init(allocator: Allocator, uri: []const u8, text: []const u8) !TestDocument {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const parsed = try uri_mod.parse(arena.allocator(), uri);
        // The arena is returned by value, so its allocator must not escape this
        // frame. Parse the URI in the arena, but allocate the document's line
        // starts from the stable outer allocator.
        return .{ .arena = arena, .doc = try ITextDocument.create(allocator, parsed, text) };
    }

    fn deinit(self: *TestDocument) void {
        self.doc.deinit();
        self.arena.deinit();
    }
};

const Memory = struct {
    /// Paths that already exist on disk; used for collision checks.
    existing: []const []const u8 = &.{},

    fn fileData(context: *anyopaque, allocator: Allocator) anyerror![]u8 {
        _ = context;
        return allocator.dupe(u8, "images");
    }

    fn stat(context: *const anyopaque, uri: URI) anyerror!copy_files.FileStat {
        const self: *const Memory = @ptrCast(@alignCast(context));
        for (self.existing) |path| {
            if (std.mem.eql(u8, path, uri.path)) return .{ .type = copy_files.FileType.file };
        }
        return error.FileNotFound;
    }

    fn getFolder(context: *const anyopaque, arena: Allocator, uri: URI) ?URI {
        _ = context;
        if (!std.mem.eql(u8, uri.scheme, "file")) return null;
        if (!std.mem.startsWith(u8, uri.path, "/workspace/")) return null;
        return uri_mod.parse(arena, "file:///workspace/") catch null;
    }
};

test "createEditForMediaFiles: creates a destination file edit and image snippet" {
    const allocator = testing.allocator;
    var document = try TestDocument.init(allocator, "file:///workspace/docs/readme.md", "");
    defer document.deinit();

    var memory = Memory{};
    const fs = copy_files.FileSystem{ .context = &memory, .stat_fn = Memory.stat };
    const folder = copy_files.GetWorkspaceFolder{ .context = undefined, .get_fn = Memory.getFolder };

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("image/png", data_transfer.createFileDataTransferItem(
        "image.png",
        null,
        &memory,
        Memory.fileData,
        null,
    ));

    var edit = (try createEditForMediaFiles(allocator, &document.doc, &transfer, .{
        .copy_into_workspace = .media_files,
        .config = .{ .destination = &.{}, .overwrite_behavior = .name_incrementally },
        .get_workspace_folder = folder,
        .stat = fs,
    }, cancellation.CancellationToken.None)).?;
    defer edit.deinit();

    try testing.expectEqualStrings("![${1:alt text}](image.png)", edit.snippet);
    try testing.expectEqualStrings("Insert Markdown Image", edit.label);
    try testing.expectEqual(shared.EditKind.image, edit.kind);
    try testing.expectEqual(@as(usize, 1), edit.files.len);
    try testing.expectEqualStrings("images", edit.files[0].contents);
    try testing.expectEqualStrings("/workspace/docs/image.png", edit.files[0].uri.path.toRawMaybeAlloc(testing.allocator) catch unreachable);
}

test "createEditForMediaFiles: honors destination glob, overwrite and name increments" {
    const allocator = testing.allocator;
    var document = try TestDocument.init(allocator, "file:///workspace/docs/readme.md", "");
    defer document.deinit();

    const Cases = struct {
        existing: []const []const u8,
        destination: []const copy_files.DestinationEntry,
        overwrite: copy_files.OverwriteBehavior,
        expected_path: []const u8,
        expected_overwrite: bool,
        expected_snippet: []const u8,
    };
    const cases = [_]Cases{
        .{
            .existing = &.{},
            .destination = &.{.{ .glob = "docs/**", .dest = "/images/${fileName}" }},
            .overwrite = .name_incrementally,
            .expected_path = "/workspace/images/image.png",
            .expected_overwrite = false,
            .expected_snippet = "![${1:alt text}](../images/image.png)",
        },
        .{
            .existing = &.{ "/workspace/images/image.png", "/workspace/images/image-1.png" },
            .destination = &.{.{ .glob = "**/docs/**", .dest = "/images/${fileName}" }},
            .overwrite = .name_incrementally,
            .expected_path = "/workspace/images/image-2.png",
            .expected_overwrite = false,
            .expected_snippet = "![${1:alt text}](../images/image-2.png)",
        },
        .{
            .existing = &.{"/workspace/images/image.png"},
            .destination = &.{.{ .glob = "docs/**", .dest = "/images/${fileName}" }},
            .overwrite = .overwrite,
            .expected_path = "/workspace/images/image.png",
            .expected_overwrite = true,
            .expected_snippet = "![${1:alt text}](../images/image.png)",
        },
    };
    for (cases) |case| {
        var memory = Memory{ .existing = case.existing };
        const fs = copy_files.FileSystem{ .context = &memory, .stat_fn = Memory.stat };
        const folder = copy_files.GetWorkspaceFolder{ .context = undefined, .get_fn = Memory.getFolder };

        var transfer = data_transfer.VSDataTransfer.init(allocator);
        defer transfer.deinit();
        try transfer.append("image/png", data_transfer.createFileDataTransferItem("image.png", null, &memory, Memory.fileData, null));

        var edit = (try createEditForMediaFiles(allocator, &document.doc, &transfer, .{
            .copy_into_workspace = .media_files,
            .config = .{ .destination = case.destination, .overwrite_behavior = case.overwrite },
            .get_workspace_folder = folder,
            .stat = fs,
        }, cancellation.CancellationToken.None)).?;
        defer edit.deinit();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        try testing.expectEqualStrings(case.expected_path, try edit.files[0].uri.path.toRawMaybeAlloc(arena.allocator()));
        try testing.expectEqual(case.expected_overwrite, edit.files[0].overwrite);
        try testing.expectEqualStrings(case.expected_snippet, edit.snippet);
    }
}

test "createEditForMediaFiles: workspace files are linked without a create edit" {
    const allocator = testing.allocator;
    var document = try TestDocument.init(allocator, "file:///workspace/docs/readme.md", "");
    defer document.deinit();

    var memory = Memory{};
    const fs = copy_files.FileSystem{ .context = &memory, .stat_fn = Memory.stat };
    const folder = copy_files.GetWorkspaceFolder{ .context = undefined, .get_fn = Memory.getFolder };

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("image/png", data_transfer.createFileDataTransferItem(
        "existing.png",
        std.Uri.parse("file:///workspace/docs/existing.png") catch unreachable,
        &memory,
        Memory.fileData,
        null,
    ));

    var edit = (try createEditForMediaFiles(allocator, &document.doc, &transfer, .{
        .copy_into_workspace = .media_files,
        .config = .{ .destination = &.{}, .overwrite_behavior = .name_incrementally },
        .get_workspace_folder = folder,
        .stat = fs,
    }, cancellation.CancellationToken.None)).?;
    defer edit.deinit();
    try testing.expectEqual(@as(usize, 0), edit.files.len);
    try testing.expectEqualStrings("![${1:alt text}](existing.png)", edit.snippet);
}

test "createEditForMediaFiles: never, untitled and cancellation produce no edit" {
    const allocator = testing.allocator;
    var document = try TestDocument.init(allocator, "file:///workspace/docs/readme.md", "");
    defer document.deinit();

    var memory = Memory{};
    const fs = copy_files.FileSystem{ .context = &memory, .stat_fn = Memory.stat };
    const folder = copy_files.GetWorkspaceFolder{ .context = undefined, .get_fn = Memory.getFolder };

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("image/png", data_transfer.createFileDataTransferItem("image.png", null, &memory, Memory.fileData, null));

    const base: Options = .{
        .copy_into_workspace = .media_files,
        .config = .{ .destination = &.{}, .overwrite_behavior = .name_incrementally },
        .get_workspace_folder = folder,
        .stat = fs,
    };
    try testing.expect((try createEditForMediaFiles(allocator, &document.doc, &transfer, base, cancellation.CancellationToken.Cancelled)) == null);

    var never = base;
    never.copy_into_workspace = .never;
    try testing.expect((try createEditForMediaFiles(allocator, &document.doc, &transfer, never, cancellation.CancellationToken.None)) == null);

    var untitled_document = try TestDocument.init(allocator, "untitled:Untitled-1", "");
    defer untitled_document.deinit();
    try testing.expect((try createEditForMediaFiles(allocator, &untitled_document.doc, &transfer, base, cancellation.CancellationToken.None)) == null);
}

test "createEditForMediaFiles: default and custom video/audio snippets" {
    const allocator = testing.allocator;
    var document = try TestDocument.init(allocator, "file:///workspace/docs/readme.md", "");
    defer document.deinit();

    var memory = Memory{};
    const fs = copy_files.FileSystem{ .context = &memory, .stat_fn = Memory.stat };
    const folder = copy_files.GetWorkspaceFolder{ .context = undefined, .get_fn = Memory.getFolder };

    var transfer = data_transfer.VSDataTransfer.init(allocator);
    defer transfer.deinit();
    try transfer.append("video/mp4", data_transfer.createFileDataTransferItem("movie.mp4", null, &memory, Memory.fileData, null));
    try transfer.append("audio/mpeg", data_transfer.createFileDataTransferItem("clip.mp3", null, &memory, Memory.fileData, null));

    const base: Options = .{
        .copy_into_workspace = .media_files,
        .config = .{ .destination = &.{}, .overwrite_behavior = .name_incrementally },
        .get_workspace_folder = folder,
        .stat = fs,
    };
    {
        var edit = (try createEditForMediaFiles(allocator, &document.doc, &transfer, base, cancellation.CancellationToken.None)).?;
        defer edit.deinit();
        try testing.expect(std.mem.indexOf(u8, edit.snippet, "<video controls src=\"movie.mp4\" title=\"${") != null);
        try testing.expect(std.mem.indexOf(u8, edit.snippet, "<audio controls src=\"clip.mp3\" title=\"${") != null);
        try testing.expectEqual(shared.EditKind.base_link, edit.kind);
    }

    var custom = base;
    custom.video_snippet = "<video src=\"${src}\" poster=\"${title}\"></video>";
    custom.audio_snippet = "<audio src=\"${src}\" data-title=\"${title}\"></audio>";
    {
        var edit = (try createEditForMediaFiles(allocator, &document.doc, &transfer, custom, cancellation.CancellationToken.None)).?;
        defer edit.deinit();
        try testing.expect(std.mem.indexOf(u8, edit.snippet, "<video src=\"movie.mp4\" poster=\"${") != null);
        try testing.expect(std.mem.indexOf(u8, edit.snippet, "<audio src=\"clip.mp3\" data-title=\"${") != null);
    }
}
