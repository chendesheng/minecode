// Port of `vscode-markdown-languageservice/src/languageFeatures/fileRename.ts`.
//
// Also ports the pure-data decision points of the Markdown extension's
// `updateLinksOnFileMove` participant
// (`vscode/extensions/markdown-language-features/src/languageFeatures/linkUpdater.ts`):
// the `never`/`prompt`/`always` setting, the `include` globs and the
// `enableForDirectories` flag are modelled as options and exposed as
// `shouldParticipateInLinkUpdate`/`confirmationFor` without workbench UI or
// file operations.
//
// Native adaptations:
// - cancellation tokens are not part of the native service;
// - workspace edits are owned plain data. `FileRenameResponse.deinit` releases
//   the participating rename slice and the `WorkspaceEdit`; the provider never
//   renames a file on disk;
// - `path.posix.relative` is `rename.posixRelativePath`, because the shared
//   URI helper returns `.` for equal paths while Node returns an empty string;
// - `encodeURI` is a small encoder equivalent to the JavaScript global for the
//   characters Markdown link paths can contain; invalid escapes are preserved
//   by the shared `tryDecodeUri` when renaming paths;
// - the `include` globs are matched against the URI path, the native analogue
//   of upstream's decoded `fsPath`;
// - positions are zero-based UTF-8 byte columns, not UTF-16 LSP columns.

const std = @import("std");
const Allocator = std.mem.Allocator;

const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const document_link = @import("../types/documentLink.zig");
const HrefKind = document_link.HrefKind;
const MdLink = document_link.MdLink;
const InternalHref = document_link.InternalHref;
const edit_builder = @import("../util/editBuilder.zig");
const Builder = edit_builder.Builder;
const WorkspaceEdit = edit_builder.WorkspaceEdit;
const md_links = @import("../util/mdLinks.zig");
const path_util = @import("../util/path.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const workspace_mod = @import("../workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;
const rename_mod = @import("rename.zig");
const references_mod = @import("references.zig");
const MdReferencesProvider = references_mod.MdReferencesProvider;
const WorkspaceLinkCache = references_mod.WorkspaceLinkCache;
const glob_mod = @import("../../../../../../../../base/common/glob.zig");

pub const FileRename = struct {
    old_uri: URI,
    new_uri: URI,
};

pub const FileRenameResponse = struct {
    allocator: Allocator,
    participating_renames: []FileRename = &.{},
    edit: WorkspaceEdit,

    /// Releases the participating rename slice and every owned workspace edit.
    /// The `URI` values in `participating_renames` borrow the caller's edit
    /// arguments, like upstream returning the same objects.
    pub fn deinit(self: *FileRenameResponse) void {
        self.edit.deinit();
        if (self.participating_renames.len > 0) self.allocator.free(self.participating_renames);
        self.* = undefined;
    }
};

// ─── updateLinksOnFileMove settings ─────────────────────────────────────────

pub const UpdateLinksOnFileMoveSetting = enum {
    prompt,
    always,
    never,
};

/// Upstream `settingNames`.
pub const update_links_on_file_move_setting_names = struct {
    pub const enabled = "updateLinksOnFileMove.enabled";
    pub const include = "updateLinksOnFileMove.include";
    pub const enable_for_directories = "updateLinksOnFileMove.enableForDirectories";
};

pub const UpdateLinksOnFileMoveOptions = struct {
    enabled: UpdateLinksOnFileMoveSetting = .never,
    include: []const []const u8 = &.{},
    enable_for_directories: bool = true,
};

/// What the host should do after the service returns edits. Upstream blocks on
/// a modal dialog for `prompt`; the native decision is pure data so the TUI or
/// workbench owns the prompt.
pub const FileMoveConfirmation = enum { apply, skip, prompt };

/// Port of `#shouldParticipateInLinkUpdate` as pure data. `is_directory` comes
/// from the caller's file stat.
pub fn shouldParticipateInLinkUpdate(
    allocator: Allocator,
    options: UpdateLinksOnFileMoveOptions,
    new_uri: URI,
    is_directory: bool,
) bool {
    if (options.enabled == .never) return false;

    if (options.include.len > 0) {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const expression = glob_mod.Expression.init(arena_state.allocator(), options.include, .{}) catch null;
        if (expression) |matcher| {
            if (matcher.matches(new_uri.path)) return true;
        }
    }

    if (is_directory) return options.enable_for_directories;
    return false;
}

/// Port of `#confirmActionWithUser` after the setting is resolved: `always`
/// applies, `never` skips, `prompt` asks the user. No participating renames
/// always skips.
pub fn confirmationFor(options: UpdateLinksOnFileMoveOptions, has_participating_renames: bool) FileMoveConfirmation {
    if (!has_participating_renames) return .skip;
    return switch (options.enabled) {
        .prompt => .prompt,
        .always => .apply,
        .never => .skip,
    };
}

/// Port of `MdFileRenameProvider`.
pub const MdFileRenameProvider = struct {
    config: *const LsConfiguration,
    workspace: IWorkspace,
    link_cache: *WorkspaceLinkCache,
    references_provider: *const MdReferencesProvider,

    pub fn init(
        config: *const LsConfiguration,
        workspace: IWorkspace,
        link_cache: *WorkspaceLinkCache,
        references_provider: *const MdReferencesProvider,
    ) MdFileRenameProvider {
        return .{
            .config = config,
            .workspace = workspace,
            .link_cache = link_cache,
            .references_provider = references_provider,
        };
    }

    pub fn getRenameFilesInWorkspaceEdit(
        self: *MdFileRenameProvider,
        allocator: Allocator,
        edits: []const FileRename,
    ) !FileRenameResponse {
        var scratch_state = std.heap.ArenaAllocator.init(allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        var builder = Builder.init(allocator);
        defer builder.deinit();
        var participating = std.array_list.Managed(FileRename).init(allocator);
        errdefer participating.deinit();
        var emitted_ranges: std.StringHashMapUnmanaged(void) = .empty;

        for (edits) |edit| {
            const stat = try self.workspace.statResource(scratch, edit.new_uri);
            const did_participate = if (stat != null and stat.?.is_directory)
                try self.addDirectoryRenameEdits(scratch, edit, &builder, &emitted_ranges)
            else
                try self.addSingleFileRenameEdits(scratch, edit, edits, &builder, &emitted_ranges);
            if (did_participate) try participating.append(edit);
        }

        var edit = try builder.finish();
        errdefer edit.deinit();
        return .{
            .allocator = allocator,
            .participating_renames = try participating.toOwnedSlice(),
            .edit = edit,
        };
    }

    fn addSingleFileRenameEdits(
        self: *MdFileRenameProvider,
        allocator: Allocator,
        edit: FileRename,
        all_edits: []const FileRename,
        builder: *Builder,
        emitted_ranges: *std.StringHashMapUnmanaged(void),
    ) !bool {
        var did_participate = false;

        // Update all references to the file.
        if (try self.addEditsForReferencesToFile(allocator, edit, builder, emitted_ranges)) {
            did_participate = true;
        }

        // If the file moved was Markdown, we also need to update links in the
        // file itself.
        if (try self.tryAddEditsInSelf(allocator, edit, all_edits, builder, emitted_ranges)) {
            did_participate = true;
        }
        return did_participate;
    }

    fn addDirectoryRenameEdits(
        self: *MdFileRenameProvider,
        allocator: Allocator,
        edit: FileRename,
        builder: *Builder,
        emitted_ranges: *std.StringHashMapUnmanaged(void),
    ) !bool {
        if (config_mod.isExcludedPathIn(allocator, self.config, edit.new_uri)) return false;

        // First update every link that points to something in the moved dir.
        const all_links_in_workspace = try self.link_cache.entries(allocator);

        var did_participate = false;
        for (all_links_in_workspace) |entry| {
            for (entry.cached.links.links) |*link| {
                const href = switch (linkHref(link)) {
                    .internal => |internal| internal,
                    else => continue,
                };
                if (std.mem.startsWith(u8, link.source().href_text, "#")) continue;

                // Update links to the moved dir.
                if (path_util.isSameResource(edit.old_uri, href.path) or
                    path_util.isParentDir(allocator, edit.old_uri, href.path))
                {
                    const relative = try rename_mod.posixRelativePath(
                        allocator,
                        edit.old_uri.path,
                        href.path.path,
                    );
                    const new_uri = try uri_mod.joinPath(allocator, edit.new_uri, relative);
                    if (try self.addLinkRenameEdit(allocator, entry.uri, link, new_uri, builder, emitted_ranges)) {
                        did_participate = true;
                        continue;
                    }
                }

                // If the link was within a file in the moved dir but traversed
                // out of it, we also need to update the path.
                if (std.mem.startsWith(u8, link.source().href_text, "..") and
                    path_util.isParentDir(allocator, edit.new_uri, entry.uri))
                {
                    // Resolve the link relative to the old file path.
                    const relative_doc = try rename_mod.posixRelativePath(
                        allocator,
                        edit.new_uri.path,
                        entry.uri.path,
                    );
                    const old_doc_uri = try uri_mod.joinPath(allocator, edit.old_uri, relative_doc);

                    const old_link = (try md_links.resolveInternalDocumentLink(
                        allocator,
                        old_doc_uri,
                        link.source().href_text,
                        self.workspace,
                    )) orelse continue;

                    var new_path_text: []const u8 = undefined;
                    if (path_util.isSameResource(edit.old_uri, old_link.resource) or
                        path_util.isParentDir(allocator, edit.old_uri, old_link.resource))
                    {
                        // The link still points within the directory being moved.
                        // Normalize the path without prepending `./` to `../`
                        // sibling paths.
                        const root_dir = try uri_mod.dirname(allocator, old_doc_uri);
                        const relative = try rename_mod.posixRelativePath(
                            allocator,
                            root_dir.path,
                            old_link.resource.path,
                        );
                        new_path_text = if (std.mem.startsWith(u8, relative, "../") or std.mem.eql(u8, relative, ".."))
                            relative
                        else
                            try std.fmt.allocPrint(allocator, "./{s}", .{relative});
                    } else {
                        const root_dir = try uri_mod.dirname(allocator, entry.uri);
                        new_path_text = try rename_mod.posixRelativePath(
                            allocator,
                            root_dir.path,
                            old_link.resource.path,
                        );
                    }

                    const replacement_path = try encodeUri(allocator, new_path_text);
                    if (!std.mem.eql(u8, replacement_path, hrefPathText(link))) {
                        const text_edit = try rename_mod.getLinkRenameEdit(allocator, link, replacement_path);
                        if (try recordEditRange(allocator, emitted_ranges, entry.uri, text_edit.range)) {
                            try builder.replace(entry.uri, text_edit.range, text_edit.new_text);
                            did_participate = true;
                        }
                    }
                }
            }
        }
        return did_participate;
    }

    /// Try to add edits for when a Markdown file has been renamed. In this case
    /// we also need to update links within the file.
    fn tryAddEditsInSelf(
        self: *MdFileRenameProvider,
        allocator: Allocator,
        edit: FileRename,
        all_edits: []const FileRename,
        builder: *Builder,
        emitted_ranges: *std.StringHashMapUnmanaged(void),
    ) !bool {
        if (!path_util.looksLikeMarkdownUri(self.config, edit.new_uri)) return false;
        if (config_mod.isExcludedPathIn(allocator, self.config, edit.new_uri)) return false;

        const cached = (try self.link_cache.getForResource(edit.new_uri)) orelse return false;

        var did_participate = false;
        for (cached.links.links) |*link| {
            if (try self.addEditsForLinksInSelf(allocator, cached, link, edit, all_edits, builder, emitted_ranges)) {
                did_participate = true;
            }
        }
        return did_participate;
    }

    fn addEditsForLinksInSelf(
        self: *MdFileRenameProvider,
        allocator: Allocator,
        cached: *references_mod.CachedDocument,
        link: *const MdLink,
        edit: FileRename,
        all_edits: []const FileRename,
        builder: *Builder,
        emitted_ranges: *std.StringHashMapUnmanaged(void),
    ) !bool {
        switch (linkHref(link)) {
            .internal => {},
            else => return false,
        }

        if (std.mem.startsWith(u8, link.source().href_text, "#")) {
            // No rewrite needed as we are referencing the current doc implicitly.
            return false;
        }
        if (std.mem.startsWith(u8, link.source().href_text, "/")) {
            // We likely don't need to update anything since an absolute path is used.
            return false;
        }

        // Resolve the link relative to the old file path.
        const resolved = (try md_links.resolveInternalDocumentLink(
            allocator,
            edit.old_uri,
            link.source().href_text,
            self.workspace,
        )) orelse return false;

        // See if the old link was affected by one of the renames.
        var resolved_resource = resolved.resource;
        for (all_edits) |candidate| {
            if (path_util.isSameResource(candidate.old_uri, resolved_resource) or
                path_util.isParentDir(allocator, candidate.old_uri, resolved_resource))
            {
                const relative = try rename_mod.posixRelativePath(
                    allocator,
                    candidate.old_uri.path,
                    resolved_resource.path,
                );
                resolved_resource = try uri_mod.joinPath(allocator, candidate.new_uri, relative);
                break;
            }
        }

        const doc_uri = try uri_mod.parse(allocator, cached.document.uri);
        return self.addLinkRenameEdit(allocator, doc_uri, link, resolved_resource, builder, emitted_ranges);
    }

    /// Update links across the workspace for the new file name.
    fn addEditsForReferencesToFile(
        self: *MdFileRenameProvider,
        allocator: Allocator,
        edit: FileRename,
        builder: *Builder,
        emitted_ranges: *std.StringHashMapUnmanaged(void),
    ) !bool {
        if (config_mod.isExcludedPathIn(allocator, self.config, edit.new_uri)) return false;

        const refs = try self.references_provider.getReferencesToFileInWorkspace(
            allocator,
            edit.old_uri,
        );
        var did_participate = false;
        for (refs) |reference| {
            switch (reference) {
                .link => |link_ref| {
                    const doc_uri = try uri_mod.parse(allocator, link_ref.base.location.uri);
                    if (try self.addLinkRenameEdit(allocator, doc_uri, link_ref.link, edit.new_uri, builder, emitted_ranges)) {
                        did_participate = true;
                    }
                },
                else => {},
            }
        }
        return did_participate;
    }

    fn addLinkRenameEdit(
        self: *MdFileRenameProvider,
        allocator: Allocator,
        doc: URI,
        link: *const MdLink,
        new_uri: URI,
        builder: *Builder,
        emitted_ranges: *std.StringHashMapUnmanaged(void),
    ) !bool {
        const href = switch (linkHref(link)) {
            .internal => |internal| internal,
            else => return false,
        };

        const new_file_path = try md_links.removeNewUriExtIfNeeded(allocator, self.config, href, new_uri);
        const prefer_dot_slash = std.mem.startsWith(u8, link.source().href_text, ".");
        const new_link_text = (try rename_mod.getLinkRenameText(
            allocator,
            self.workspace,
            link.source().*,
            new_file_path,
            prefer_dot_slash,
        )) orelse return false;

        const text_edit = try rename_mod.getLinkRenameEdit(allocator, link, new_link_text);
        // Skip no-op replacements (e.g. same-directory renames where relative
        // links inside the moved file did not change).
        if (!link.source().is_angle_bracket_link and std.mem.eql(u8, text_edit.new_text, link.source().href_text)) {
            return false;
        }
        if (!try recordEditRange(allocator, emitted_ranges, doc, text_edit.range)) {
            return false;
        }
        try builder.replace(doc, text_edit.range, text_edit.new_text);
        return true;
    }
};

fn recordEditRange(
    allocator: Allocator,
    emitted: *std.StringHashMapUnmanaged(void),
    doc: URI,
    range: @import("../types/range.zig").Range,
) !bool {
    const key = try std.fmt.allocPrint(allocator, "{s}:{d}:{d}:{d}:{d}", .{
        try doc.resourceKey(allocator),
        range.start.line,
        range.start.character,
        range.end.line,
        range.end.character,
    });
    const entry = try emitted.getOrPut(allocator, key);
    return !entry.found_existing;
}

/// Upstream `MdLinkSource.hrefPathText` excludes the fragment for every link
/// kind. The native scanner already excludes it for inline links and
/// definitions but keeps the `#fragment` suffix on HTML links
/// (`documentLinks.zig` builds those sources without fragment info), so trim
/// the suffix here before comparing replacement paths.
fn hrefPathText(link: *const MdLink) []const u8 {
    const source = link.source();
    if (source.href_fragment_range != null) return source.href_path_text;
    if (references_mod.linkFragmentRange(link) != null) {
        if (std.mem.indexOfScalar(u8, source.href_path_text, '#')) |index| {
            return source.href_path_text[0..index];
        }
    }
    return source.href_path_text;
}

/// Upstream reads `link.href` uniformly; the native union stores it per
/// variant (auto links are always external).
fn linkHref(link: *const MdLink) document_link.LinkHref {
    return switch (link.*) {
        .link => |inline_link| inline_link.href,
        .definition => |definition| definition.href,
        .auto_link => |auto_link| .{ .external = auto_link.href },
    };
}

/// JavaScript `encodeURI` for the characters that can appear in Markdown link
/// paths. Unreserved characters and `;,/?:@&=+$-_.!~*'()#` are kept; every
/// other byte is percent-encoded.
fn encodeUri(allocator: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        // Preserve already-valid `%XX` percent-escape triplets so `%20` is not
        // double-encoded into `%2520`.
        if (byte == '%' and index + 2 < text.len and
            std.ascii.isHex(text[index + 1]) and std.ascii.isHex(text[index + 2]))
        {
            try out.appendSlice(allocator, text[index .. index + 3]);
            index += 3;
            continue;
        }
        if (isUriUnreserved(byte) or std.mem.indexOfScalar(u8, ";,/?:@&=+$-_.!~*'()#", byte) != null) {
            try out.append(allocator, byte);
            index += 1;
            continue;
        }
        const hex = "0123456789ABCDEF";
        try out.append(allocator, '%');
        try out.append(allocator, hex[byte >> 4]);
        try out.append(allocator, hex[byte & 0x0f]);
        index += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn isUriUnreserved(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte);
}

const testing = @import("std").testing;

test "file rename: updateLinksOnFileMove settings as pure data" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const new_uri = try uri_mod.parse(arena, "file:///workspace/notes/today.md");

    const never = UpdateLinksOnFileMoveOptions{ .enabled = .never };
    try testing.expect(!shouldParticipateInLinkUpdate(arena, never, new_uri, false));

    const directory = UpdateLinksOnFileMoveOptions{ .enabled = .always };
    try testing.expect(shouldParticipateInLinkUpdate(arena, directory, new_uri, true));
    try testing.expect(!shouldParticipateInLinkUpdate(arena, directory, new_uri, false));

    const included = UpdateLinksOnFileMoveOptions{
        .enabled = .prompt,
        .include = &.{"**/*.md"},
        .enable_for_directories = false,
    };
    try testing.expect(shouldParticipateInLinkUpdate(arena, included, new_uri, false));
    // An include glob match wins before the directory flag is consulted.
    try testing.expect(shouldParticipateInLinkUpdate(arena, included, new_uri, true));

    try testing.expectEqual(FileMoveConfirmation.apply, confirmationFor(.{ .enabled = .always }, true));
    try testing.expectEqual(FileMoveConfirmation.prompt, confirmationFor(.{ .enabled = .prompt }, true));
    try testing.expectEqual(FileMoveConfirmation.skip, confirmationFor(.{ .enabled = .always }, false));
}
