// Port of `vscode-markdown-languageservice/src/languageFeatures/folding.ts`.
//
// Native adaptations:
// - token content/maps come from `parserAdapter.zig`;
// - region markers are recognized with a bounded scanner instead of a
//   JavaScript regular expression, preserving the upstream single-line
//   `.*-->` behavior;
// - results keep the upstream zero-based, inclusive end-line convention and
//   the 5000-range limit.

const std = @import("std");
const Allocator = std.mem.Allocator;
const parser = @import("../parser.zig");
const Token = parser.Token;
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const folding_range = @import("../types/foldingRange.zig");
const FoldingRange = folding_range.FoldingRange;
const FoldingRangeKind = folding_range.FoldingRangeKind;

const range_limit: usize = 5000;

const RegionMarker = struct {
    token: *const Token,
    is_start: bool,
};

pub fn provide(
    allocator: Allocator,
    tokens: []const Token,
    toc: *const TableOfContents,
    document: *const TextDocument,
) ![]FoldingRange {
    var result: std.ArrayList(FoldingRange) = .empty;
    errdefer result.deinit(allocator);

    try collectRegions(allocator, &result, tokens);
    try collectHeaderRanges(allocator, &result, toc, document);
    try collectBlockRanges(allocator, &result, tokens, document);

    if (result.items.len > range_limit) result.shrinkRetainingCapacity(range_limit);
    return result.toOwnedSlice(allocator);
}

/// Port of `#getRegionsFromTokens`.
fn collectRegions(allocator: Allocator, result: *std.ArrayList(FoldingRange), tokens: []const Token) !void {
    var stack: std.ArrayList(*const Token) = .empty;
    defer stack.deinit(allocator);

    for (tokens) |*token| {
        const marker = asRegionMarker(token) orelse continue;
        if (marker.is_start) {
            try stack.append(allocator, token);
        } else if (stack.items.len > 0) {
            const start = stack.pop().?;
            const map = start.map.?;
            try result.append(allocator, .{
                .start_line = map[0],
                .end_line = marker.token.map.?[0],
                .kind = .region,
            });
        }
        // Invalid nesting ([end, start] or [start, end, end]) is ignored.
    }
}

/// Port of `#getHeaderFoldingRanges`.
fn collectHeaderRanges(
    allocator: Allocator,
    result: *std.ArrayList(FoldingRange),
    toc: *const TableOfContents,
    document: *const TextDocument,
) !void {
    for (toc.entries) |entry| {
        var end_line = entry.section_range.end.line;
        if (isEmptyOrWhitespace(document.getLine(end_line)) and
            end_line >= entry.declaration_range.start.line + 1)
        {
            end_line -= 1;
        }
        try result.append(allocator, .{
            .start_line = entry.declaration_range.start.line,
            .end_line = end_line,
        });
    }
}

/// Port of `#getBlockFoldingRangesFromTokens`.
fn collectBlockRanges(
    allocator: Allocator,
    result: *std.ArrayList(FoldingRange),
    tokens: []const Token,
    document: *const TextDocument,
) !void {
    for (tokens) |*token| {
        if (!isFoldableToken(token)) continue;
        const map = token.map.?;
        const start_line = map[0];
        var end_line = map[1] - 1;
        if (isEmptyOrWhitespace(document.getLine(end_line)) and end_line >= start_line + 1) {
            end_line -= 1;
        }
        if (end_line <= start_line) continue;
        try result.append(allocator, .{
            .start_line = start_line,
            .end_line = end_line,
            .kind = foldingRangeKind(token),
        });
    }
}

fn foldingRangeKind(token: *const Token) ?FoldingRangeKind {
    if (token.type != .html_block) return null;
    const trimmed = std.mem.trimStart(u8, token.content, " \t");
    return if (std.mem.startsWith(u8, trimmed, "<!--")) .comment else null;
}

fn isFoldableToken(token: *const Token) bool {
    const map = token.map orelse return false;
    return switch (token.type) {
        .fence, .list_item_open, .table_open, .blockquote_open => map[1] > map[0],
        .html_block => if (asRegionMarker(token)) |_| false else map[1] > map[0] + 1,
        else => false,
    };
}

fn asRegionMarker(token: *const Token) ?RegionMarker {
    if (token.type != .html_block or token.map == null) return null;
    if (isRegionMarker(token.content, true)) return .{ .token = token, .is_start = true };
    if (isRegionMarker(token.content, false)) return .{ .token = token, .is_start = false };
    return null;
}

/// `^\s*<!--\s*#?region\b.*-->` (and the `endregion` variant). The `.` in the
/// upstream expression does not cross newlines, so the closing `-->` must be
/// on the marker's line portion.
fn isRegionMarker(text: []const u8, start: bool) bool {
    var index: usize = 0;
    while (index < text.len and isLineWhitespace(text[index])) index += 1;
    if (!std.mem.startsWith(u8, text[index..], "<!--")) return false;
    index += 4;
    while (index < text.len and (isLineWhitespace(text[index]) or text[index] == '\n')) index += 1;
    if (index < text.len and text[index] == '#') index += 1;
    const keyword = if (start) "region" else "endregion";
    if (!std.mem.startsWith(u8, text[index..], keyword)) return false;
    index += keyword.len;
    if (index < text.len and isWordChar(text[index])) return false;
    const line_end = std.mem.indexOfScalarPos(u8, text, index, '\n') orelse text.len;
    return std.mem.indexOf(u8, text[index..line_end], "-->") != null;
}

fn isLineWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\x0b' or byte == '\x0c';
}

fn isWordChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

pub fn isEmptyOrWhitespace(value: []const u8) bool {
    for (value) |byte| {
        if (byte != ' ' and byte != '\t' and byte != '\r' and byte != '\x0b' and byte != '\x0c') return false;
    }
    return true;
}
