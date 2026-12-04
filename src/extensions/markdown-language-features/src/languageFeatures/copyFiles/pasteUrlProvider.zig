// Port of
// `extensions/markdown-language-features/src/languageFeatures/copyFiles/pasteUrlProvider.ts`.
//
// The upstream provider reads `text/plain` from a `vscode.DataTransfer`, asks
// the user's settings and returns a `vscode.DocumentPasteEdit`. This port keeps
// the whole decision and the resulting snippet/workspace-edit data, but takes
// the pasted text directly. Clipboard access and
// `vscode.languages.registerDocumentPasteEditProvider` are host concerns and
// are not part of the pure module.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mimes = @import("../../util/mimes.zig");
const uri_list = @import("../../util/uriList.zig");
const cancellation = @import("../../util/cancellation.zig");
const text_document = @import("../../types/textDocument.zig");
const ITextDocument = text_document.ITextDocument;
const Range = text_document.Range;
const shared = @import("shared.zig");
const smart = @import("smartDropOrPaste.zig");

pub const PasteUrlEditProvider = struct {
    pub const kind: shared.EditKind = .link;
    pub const paste_mime_types = [_][]const u8{mimes.Mime.text_plain};
};

pub const PasteUrlEdit = struct {
    allocator: Allocator,
    edit: shared.UriListEdit,
    yield_to: []const shared.EditKind,

    pub fn deinit(self: *PasteUrlEdit) void {
        self.edit.deinit();
        self.allocator.free(self.yield_to);
        self.* = undefined;
    }

    pub fn edits(self: *const PasteUrlEdit) []const shared.SnippetTextEdit {
        return self.edit.edits;
    }

    pub fn label(self: *const PasteUrlEdit) []const u8 {
        return self.edit.label;
    }

    pub fn kind(self: *const PasteUrlEdit) shared.EditKind {
        return self.edit.kind;
    }
};

/// Pure body of `provideDocumentPasteEdits`. `paste_url_setting` is the
/// resolved `markdown.editor.pasteUrlAsFormattedLink.enabled` value; the
/// snippet strings are the resource-scoped
/// `markdown.editor.filePaste.videoSnippet`/`.audioSnippet` values (upstream's
/// shared snippet builder reads them from the document configuration).
pub fn provideDocumentPasteEdits(
    allocator: Allocator,
    parser: smart.IMdParser,
    doc: *const ITextDocument,
    ranges: []const Range,
    text: ?[]const u8,
    context_only: ?shared.EditKind,
    paste_url_setting: smart.InsertMarkdownLink,
    video_snippet: ?[]const u8,
    audio_snippet: ?[]const u8,
) !?PasteUrlEdit {
    if (paste_url_setting == .never) return null;

    const pasted_text = text orelse return null;
    if (pasted_text.len == 0) return null;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const uri_text = (try smart.findValidUriInText(arena, pasted_text)) orelse return null;
    const list = try uri_list.UriList.from(arena, uri_text);

    var edit = (try shared.createInsertUriListEdit(allocator, doc, ranges, &list, .{
        .link_kind_hint = if (context_only) |kind| .{ .kind = kind } else null,
        .preserve_absolute_uris = true,
        .video_snippet = video_snippet,
        .audio_snippet = audio_snippet,
    })) orelse return null;
    errdefer edit.deinit();

    const should_insert = try smart.shouldInsertMarkdownLinkByDefault(
        arena,
        parser,
        doc,
        paste_url_setting,
        ranges,
        cancellation.noopToken,
    );

    const yield_to = try allocator.alloc(shared.EditKind, if (should_insert) 0 else 2);
    if (!should_insert) {
        yield_to[0] = .text;
        yield_to[1] = .uri;
    }
    return .{ .allocator = allocator, .edit = edit, .yield_to = yield_to };
}
