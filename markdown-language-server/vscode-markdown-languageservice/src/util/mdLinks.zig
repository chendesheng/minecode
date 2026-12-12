// Port of `vscode-markdown-languageservice/src/util/mdLinks.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const PreferredMdPathExtensionStyle = config_mod.PreferredMdPathExtensionStyle;
const workspace_mod = @import("../workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;
const getWorkspaceFolder = workspace_mod.getWorkspaceFolder;
const document_link = @import("../types/documentLink.zig");
const InternalHref = document_link.InternalHref;
const uri_mod = @import("uri.zig");
const URI = uri_mod.URI;
const Schemes = uri_mod.Schemes;

/// Escape `<` and `>` so the text can be used inside an angle-bracket link.
pub fn escapeForAngleBracketLink(arena: Allocator, link_text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (link_text) |byte| {
        if (byte == '<' or byte == '>') try out.append(arena, '\\');
        try out.append(arena, byte);
    }
    return out.toOwnedSlice(arena);
}

pub fn needsAngleBracketLink(link_text: []const u8) bool {
    if (link_text.len > 0 and link_text[0] == '<') return true;
    for (link_text) |byte| {
        if (byte == 0 or byte < 0x20 or byte == 0x7f or std.ascii.isWhitespace(byte)) return true;
    }
    return !hasBalancedParens(link_text);
}

pub fn hasBalancedParens(link_text: []const u8) bool {
    if (std.mem.indexOfAny(u8, link_text, "()") == null) return true;
    var escaped = false;
    var nesting: isize = 0;
    for (link_text) |byte| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (byte == '\\') {
            escaped = true;
            continue;
        }
        if (byte == '(') {
            nesting += 1;
        } else if (byte == ')') {
            nesting -= 1;
        }
        if (nesting < 0) return false;
    }
    return nesting == 0;
}

pub fn removeNewUriExtIfNeeded(arena: Allocator, config: *const LsConfiguration, original_href: InternalHref, new_uri: URI) !URI {
    if (!shouldRemoveNewUriExt(config, original_href, new_uri)) return new_uri;
    const ext = uri_mod.extname(new_uri);
    if (ext.len == 0 or !std.mem.endsWith(u8, new_uri.path, ext)) return new_uri;
    return new_uri.withPath(try arena.dupe(u8, new_uri.path[0 .. new_uri.path.len - ext.len]));
}

fn shouldRemoveNewUriExt(config: *const LsConfiguration, original_href: InternalHref, new_uri: URI) bool {
    if (!config_mod.looksLikeMarkdownExtension(config, uri_mod.extname(new_uri))) return false;
    return switch (config.preferred_md_path_extension_style) {
        .remove_extension => true,
        .include_extension => false,
        .auto => uri_mod.extname(original_href.path).len == 0,
    };
}

const ResolvedInternal = struct {
    resource: URI,
    link_fragment: []const u8,
};

pub fn resolveInternalDocumentLink(
    arena: Allocator,
    source_doc_uri: URI,
    link_text: []const u8,
    workspace: IWorkspace,
) !?ResolvedInternal {
    return resolveInternalDocumentLinkWithDir(arena, source_doc_uri, null, link_text, workspace);
}

pub fn resolveInternalDocumentLinkWithDir(
    arena: Allocator,
    source_doc_uri: URI,
    cached_doc_dir: ?URI,
    link_text: []const u8,
    workspace: IWorkspace,
) !?ResolvedInternal {
    // Split fragment and query directly instead of prepending `vscode-resource:`
    // so `//foo/bar.md` is not misparsed as having authority `foo`.
    var rest = link_text;
    var raw_fragment: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rest, '#')) |hash| {
        raw_fragment = rest[hash + 1 ..];
        rest = rest[0..hash];
    }
    if (std.mem.indexOfScalar(u8, rest, '?')) |qmark| {
        rest = rest[0..qmark];
    }
    const link_fragment = try tryDecodeUri(arena, raw_fragment);
    const containing = workspace.containingDocument(source_doc_uri);
    const doc_uri = if (containing) |context| context.uri else source_doc_uri;

    var resource: ?URI = null;
    if (rest.len == 0) {
        if (link_fragment.len == 0) return null;
        resource = source_doc_uri;
    } else if (rest[0] == '/') {
        if (getWorkspaceFolder(arena, workspace, doc_uri)) |root| {
            resource = try uri_mod.joinPath(arena, root, rest);
        }
    } else {
        if (std.ascii.eqlIgnoreCase(doc_uri.scheme, Schemes.untitled)) {
            if (getWorkspaceFolder(arena, workspace, doc_uri)) |root| {
                resource = try uri_mod.joinPath(arena, root, rest);
            }
        } else {
            const base = if (containing == null and cached_doc_dir != null)
                cached_doc_dir.?
            else
                try uri_mod.dirname(arena, doc_uri);
            resource = try uri_mod.joinPath(arena, base, rest);
        }
    }
    return .{
        .resource = resource orelse return null,
        .link_fragment = link_fragment,
    };
}

/// Decode a URI-like string without failing on malformed escapes.
pub fn tryDecodeUri(arena: Allocator, text: []const u8) ![]const u8 {
    return tryDecodeUriOptions(arena, text, false);
}

/// JS `decodeURI` equivalent: decodes percent-escapes except reserved URI
/// delimiters (`;/?:@&=+$,#`) so parsing the resulting URI does not split
/// path/query/fragment boundaries on encoded `%23` or `%3F`.
pub fn tryDecodeUriPreservingReserved(arena: Allocator, text: []const u8) ![]const u8 {
    return tryDecodeUriOptions(arena, text, true);
}

fn tryDecodeUriOptions(arena: Allocator, text: []const u8, preserve_reserved: bool) ![]const u8 {
    if (text.len == 0) return "";
    if (std.mem.indexOfScalar(u8, text, '%') == null) {
        return arena.dupe(u8, text);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    try out.ensureTotalCapacity(arena, text.len);
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '%' and index + 2 < text.len) {
            const high = std.fmt.charToDigit(text[index + 1], 16) catch 255;
            const low = std.fmt.charToDigit(text[index + 2], 16) catch 255;
            if (high != 255 and low != 255) {
                const decoded: u8 = @intCast(high * 16 + low);
                if (!preserve_reserved or !isUriReserved(decoded)) {
                    try out.append(arena, decoded);
                    index += 3;
                    continue;
                }
            }
        }
        try out.append(arena, text[index]);
        index += 1;
    }
    return out.toOwnedSlice(arena);
}

fn isUriReserved(byte: u8) bool {
    return switch (byte) {
        ';', '/', '?', ':', '@', '&', '=', '+', '$', ',', '#', '%' => true,
        else => false,
    };
}

const testing = @import("std").testing;

test "md links: angle bracket escaping and parens" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("a\\<b\\>", try escapeForAngleBracketLink(arena, "a<b>"));
    try testing.expect(hasBalancedParens("a(b)c"));
    try testing.expect(!hasBalancedParens("a(b"));
    try testing.expect(needsAngleBracketLink("a b.md"));
    try testing.expect(!needsAngleBracketLink("a.md"));
}
