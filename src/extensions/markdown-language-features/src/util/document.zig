// Port of `extensions/markdown-language-features/src/util/document.ts`.
//
// `getParentDocumentUri` maps notebook cell documents back to their notebook.
// That lookup is owned by the extension host (`vscode.workspace.notebookDocuments`),
// so the pure port treats a cell URI as its own document. Callers that have a
// host notebook registry pass the parent URI explicitly.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uri_mod = @import("uri.zig");
const URI = uri_mod.URI;
const schemes = @import("schemes.zig");

pub fn getParentDocumentUri(uri: URI) URI {
    return uri;
}

/// `getDocumentDir`: for an untitled document the first workspace folder is
/// used; otherwise the URI parent directory.
pub fn getDocumentDir(
    arena: Allocator,
    uri: URI,
    workspace_folders: []const URI,
) !?URI {
    const doc_uri = getParentDocumentUri(uri);
    if (std.ascii.eqlIgnoreCase(doc_uri.scheme, schemes.Schemes.untitled)) {
        return if (workspace_folders.len > 0) workspace_folders[0] else null;
    }
    return try uri_mod.dirname(arena, doc_uri);
}
