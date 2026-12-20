// Port of the paste/drop-relevant subset of
// `extensions/markdown-language-features/src/markdownEngine.ts`.
//
// Upstream builds a markdown-it instance with the front-matter and optional
// KaTeX plugins and hands it to the copy/paste providers. The native port uses
// the pinned `markdown-zig` CommonMark/GFM parser and exposes only the narrow
// block-token stream `smartDropOrPaste.ts` reads (`IMdParser`). Rendering stays
// in the preview renderer.
const std = @import("std");
const Allocator = std.mem.Allocator;
const markdown = @import("markdown");
const smart = @import("languageFeatures/copyFiles/smartDropOrPaste.zig");
const text_document = @import("types/textDocument.zig");
const ITextDocument = text_document.ITextDocument;

pub const MarkdownEngine = struct {
    /// Mirrors installing the KaTeX markdown-it plugin upstream.
    math: bool = false,

    pub fn parser(self: *MarkdownEngine) smart.IMdParser {
        return .{
            .context = @ptrCast(self),
            .tokenize_fn = tokenize,
        };
    }
};

pub fn createNewMarkdownEngine() MarkdownEngine {
    return .{};
}

fn tokenize(context: *const anyopaque, arena: Allocator, doc: *const ITextDocument) anyerror![]const smart.Token {
    const self: *const MarkdownEngine = @ptrCast(@alignCast(context));
    const root = try markdown.parse(arena, doc.text, .{
        .gfm = true,
        .frontmatter = true,
        .math = self.math,
        .max_nesting = 512,
    });

    var tokens: std.ArrayList(smart.Token) = .empty;
    try collectTokens(arena, &tokens, root);
    return tokens.toOwnedSlice(arena);
}

fn collectTokens(allocator: std.mem.Allocator, tokens: *std.ArrayList(smart.Token), node: *markdown.Node) !void {
    switch (node.data) {
        .paragraph => try appendBlock(allocator, tokens, node, .paragraph_open),
        .heading => try appendBlock(allocator, tokens, node, .heading_open),
        .list => |list| try appendBlock(allocator, tokens, node, if (list.ordered) .ordered_list_open else .bullet_list_open),
        .list_item => try appendBlock(allocator, tokens, node, .list_item_open),
        .blockquote => try appendBlock(allocator, tokens, node, .blockquote_open),
        .code => try appendBlock(allocator, tokens, node, .code_block),
        .html => {
            if (isBlockHtmlNode(node)) try appendBlock(allocator, tokens, node, .html_block);
        },
        .yaml => try appendBlock(allocator, tokens, node, .yaml_frontmatter),
        .toml => try appendBlock(allocator, tokens, node, .toml_frontmatter),
        .math => try appendBlock(allocator, tokens, node, .math_block),
        .table, .thematic_break, .footnote_definition, .definition => try appendBlock(allocator, tokens, node, .other),
        else => {},
    }

    var child = node.first_child;
    while (child) |next| : (child = next.next) try collectTokens(allocator, tokens, next);
}

fn appendBlock(allocator: std.mem.Allocator, tokens: *std.ArrayList(smart.Token), node: *markdown.Node, token_type: smart.TokenType) !void {
    const map = blockMap(node) orelse return;
    try tokens.append(allocator, .{ .type = token_type, .map = map });
}

fn blockMap(node: *markdown.Node) ?[2]usize {
    const position = node.position orelse return null;
    if (position.start.line == 0) return null;
    return .{ position.start.line - 1, position.end.line };
}

/// Only block-level HTML nodes become `html_block` tokens, matching the
/// markdown-it token stream the upstream algorithm reads.
fn isBlockHtmlNode(node: *markdown.Node) bool {
    const parent = node.parent orelse return true;
    return switch (parent.data) {
        .root, .blockquote, .list_item, .footnote_definition => true,
        else => false,
    };
}
