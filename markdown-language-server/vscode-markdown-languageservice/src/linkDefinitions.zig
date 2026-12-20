// Native link-definition extraction for the document-symbol phase.
//
// `vscode-markdown-languageservice/src/languageFeatures/documentLinks.ts`
// scans the complete text with `definitionPattern` after excluding code and
// HTML ranges. `markdown-zig` drops definition nodes from the block tree
// without positions, so the same line-anchored scan is implemented here over
// the native text document. Inline links, reference links, autolinks and HTML
// links belong to Phase 2 and are not modelled by this file yet.
//
// Adaptation: a definition's selection range starts at the first label
// character after any leading indentation. Upstream derives the same range
// from the line start plus one column, which puts an indented definition's
// selection on whitespace. The plan requires exact editable spans, so the
// native scan uses the actual label start and the coverage ledger records the
// difference.

const std = @import("std");
const Allocator = std.mem.Allocator;
const text_document = @import("types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Range = @import("types/range.zig").Range;
const no_link = @import("util/noLinkRanges.zig");
const NoLinkRanges = no_link.NoLinkRanges;

pub const LinkDefinition = struct {
    /// Raw reference label without the surrounding brackets.
    label: []u8,
    /// The full line that declares the definition.
    source_range: Range,
    /// The editable label span between `[` and `]`.
    label_range: Range,
};

pub const Definitions = struct {
    allocator: Allocator,
    items: []LinkDefinition,

    pub fn deinit(self: *Definitions) void {
        for (self.items) |item| self.allocator.free(item.label);
        self.allocator.free(self.items);
        self.* = undefined;
    }

    pub fn symbols(self: *const Definitions) []const LinkDefinition {
        return self.items;
    }
};

pub const ParsedDefinition = struct {
    label: []const u8,
    label_start: usize,
    label_end: usize,
    raw_target: []const u8,
    target_start: usize,
    target_end: usize,
    content_start: usize,
    content_end: usize,
    is_angle_bracket: bool,
};

/// Port of `MdLinkComputer.#getLinkDefinitions` restricted to the fields the
/// document symbol provider needs.
pub fn collect(allocator: Allocator, document: *const TextDocument, ranges: *const NoLinkRanges) !Definitions {
    var items: std.ArrayList(LinkDefinition) = .empty;
    errdefer {
        for (items.items) |item| allocator.free(item.label);
        items.deinit(allocator);
    }

    for (0..document.lineCount()) |line_number| {
        if (ranges.contains(.{ .line = line_number, .character = 0 })) continue;
        const line = document.getLine(line_number);
        const parsed = parseDefinitionLine(line) orelse continue;
        const label = try allocator.dupe(u8, parsed.label);
        errdefer allocator.free(label);
        try items.append(allocator, .{
            .label = label,
            .source_range = Range.create(line_number, 0, line_number, line.len),
            .label_range = Range.create(
                line_number,
                parsed.label_start,
                line_number,
                parsed.label_start + parsed.label.len,
            ),
        });
    }

    return .{ .allocator = allocator, .items = try items.toOwnedSlice(allocator) };
}

/// Matches `^([\t ]*\[(?!\^)((?:\\\]|\\\[|[^\]\[\n])+)\]:[\t ]*)([^<]\S*|<...>)`
/// without needing a regular-expression engine. The trailing destination is
/// validated but not retained.
pub fn parseDefinitionLine(line: []const u8) ?ParsedDefinition {
    var index: usize = 0;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) index += 1;
    if (index >= line.len or line[index] != '[') return null;
    index += 1;
    if (index < line.len and line[index] == '^') return null;

    const label_start = index;
    var label_end: ?usize = null;
    while (index < line.len) {
        const char = line[index];
        if (char == '\\' and index + 1 < line.len and (line[index + 1] == '\\' or line[index + 1] == ']' or line[index + 1] == '[')) {
            index += 2;
            continue;
        }
        if (char == ']') {
            label_end = index;
            break;
        }
        if (char == '[' or char == '\n') return null;
        index += 1;
    }
    const end = label_end orelse return null;
    if (end == label_start) return null;
    index = end + 1;
    if (index >= line.len or line[index] != ':') return null;
    index += 1;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) index += 1;
    if (index >= line.len) return null;

    const target_start = index;
    var target_end: usize = undefined;
    var is_angle = false;
    if (line[index] == '<') {
        is_angle = true;
        var close = index + 1;
        var found = false;
        while (close < line.len) {
            if (line[close] == '\\' and close + 1 < line.len and (line[close + 1] == '\\' or line[close + 1] == '<' or line[close + 1] == '>')) {
                close += 2;
                continue;
            }
            if (line[close] == '>') {
                found = true;
                break;
            }
            if (line[close] == '<') return null;
            close += 1;
        }
        if (!found) return null;
        target_end = close + 1;
    } else {
        if (index >= line.len or line[index] == '<' or std.ascii.isWhitespace(line[index])) return null;
        var end_of_target = index;
        while (end_of_target < line.len and !std.ascii.isWhitespace(line[end_of_target])) end_of_target += 1;
        if (end_of_target == index) return null;
        target_end = end_of_target;
    }
    const content_start = target_start + (if (is_angle) @as(usize, 1) else 0);
    const content_end = target_end - (if (is_angle) @as(usize, 1) else 0);

    return .{
        .label = line[label_start..end],
        .label_start = label_start,
        .label_end = end,
        .raw_target = line[target_start..target_end],
        .target_start = target_start,
        .target_end = target_end,
        .content_start = content_start,
        .content_end = content_end,
        .is_angle_bracket = is_angle,
    };
}
