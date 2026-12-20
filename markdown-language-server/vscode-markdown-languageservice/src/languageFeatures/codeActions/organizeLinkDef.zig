// Port of `vscode-markdown-languageservice/src/languageFeatures/organizeLinkDefs.ts`.
//
// Native adaptations:
// - upstream holds an `MdLinkProvider` and calls `getLinks(doc)`. The native
//   service has no stateful link provider, so the caller passes the document's
//   computed `MdLink` slice (the same pattern as `definitions.zig` and
//   `references.zig`);
// - upstream takes an `lsp.CancellationToken`; the native service has no
//   cancellation tokens (see `rename.zig` and `references.zig`);
// - the provider returns owned `editBuilder.TextEdit[]` exactly like upstream
//   returns `lsp.TextEdit[]`. `TextEdit.new_text` is allocated with the
//   provider allocator; release it with `deinitEdits`;
// - JavaScript `localeCompare` is approximated by an ASCII case-insensitive
//   primary comparison with a byte-wise tie-break. There is no ICU collation
//   in the native service; the upstream cases only need the ASCII ordering;
// - positions are zero-based UTF-8 byte columns, not UTF-16 LSP columns.

const std = @import("std");
const support_sort = @import("language_support").sort;
const Allocator = std.mem.Allocator;

const document_link = @import("../../types/documentLink.zig");
const MdLink = document_link.MdLink;
const MdLinkDefinition = document_link.MdLinkDefinition;
const text_document = @import("../../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Range = @import("../../types/range.zig").Range;
const edit_builder = @import("../../util/editBuilder.zig");
const TextEdit = edit_builder.TextEdit;
const helpers = @import("util.zig");

/// Upstream `maxLspUInt` from `util/number.ts`.
const max_lsp_uint: usize = 2_147_483_647;

pub const Options = struct {
    /// Upstream `options.removeUnused`.
    remove_unused: bool = false,
};

/// Upstream `getExistingDefinitionBlock` result.
pub const DefinitionBlock = struct {
    start_line: usize,
    end_line: usize,
};

/// Port of `MdOrganizeLinkDefinitionProvider`.
pub const MdOrganizeLinkDefinitionProvider = struct {
    allocator: Allocator,

    pub fn init(allocator: Allocator) MdOrganizeLinkDefinitionProvider {
        return .{ .allocator = allocator };
    }

    /// Port of `getOrganizeLinkDefinitionEdits`.
    pub fn getOrganizeLinkDefinitionEdits(
        self: MdOrganizeLinkDefinitionProvider,
        doc: *const TextDocument,
        links: []const MdLink,
        options: Options,
    ) ![]TextEdit {
        const allocator = self.allocator;

        var definitions: std.ArrayList(*const MdLinkDefinition) = .empty;
        defer definitions.deinit(allocator);
        for (links) |*link| {
            switch (link.*) {
                .definition => |*definition| try definitions.append(allocator, definition),
                else => {},
            }
        }

        var edits: std.ArrayList(TextEdit) = .empty;
        errdefer {
            for (edits.items) |edit| {
                if (edit.new_text.len > 0) allocator.free(edit.new_text);
            }
            edits.deinit(allocator);
        }
        if (definitions.items.len == 0) return edits.toOwnedSlice(allocator);

        const existing_def_block = getExistingDefinitionBlock(doc, definitions.items);

        // First replace all inline definitions that are not the definition
        // block.
        const groups = try getDefinitionBlockGroups(allocator, definitions.items);
        defer allocator.free(groups);
        for (groups) |group| {
            const should_remove = if (existing_def_block) |block|
                group.start_line < block.start_line
            else
                true;
            if (!should_remove) continue;
            // Don't replace the trailing newline of the last definition in
            // the group.
            try edits.append(allocator, .{
                .range = Range.create(
                    group.start_line,
                    0,
                    group.end_line,
                    doc.getLine(group.end_line).len,
                ),
                .new_text = "",
            });
        }

        // Then replace the actual block.
        const sorted_definitions = try allocator.alloc(*const MdLinkDefinition, definitions.items.len);
        defer allocator.free(sorted_definitions);
        @memcpy(sorted_definitions, definitions.items);
        support_sort.stable(*const MdLinkDefinition, sorted_definitions, {}, definitionLessThan);

        var new_definitions: std.ArrayList(*const MdLinkDefinition) = .empty;
        defer new_definitions.deinit(allocator);
        for (sorted_definitions) |definition| {
            if (options.remove_unused and !isDefinitionUsed(links, definition.ref_text)) continue;
            try new_definitions.append(allocator, definition);
        }

        var def_block: std.ArrayList(u8) = .empty;
        defer def_block.deinit(allocator);
        for (new_definitions.items, 0..) |definition, index| {
            if (index > 0) try def_block.append(allocator, '\n');
            // Preserve the original definition line verbatim (including titles
            // and `<...>` angle brackets), matching upstream `doc.getText(def.source.range)`.
            try def_block.appendSlice(allocator, doc.getText(definition.source.range));
        }

        if (existing_def_block) |block| {
            // We still may need to insert a newline.
            const has_leading_whitespace = block.start_line == 0 or
                helpers.isEmptyOrWhitespace(doc.getLine(block.start_line - 1));

            // See if we already have the expected definitions in order.
            if (edits.items.len == 0 and
                new_definitions.items.len == definitions.items.len and
                sameDefinitionOrder(definitions.items, new_definitions.items))
            {
                return edits.toOwnedSlice(allocator);
            }

            if (new_definitions.items.len == 0) {
                const start_line = if (block.start_line > 0 and helpers.isEmptyOrWhitespace(doc.getLine(block.start_line - 1)))
                    block.start_line - 1
                else
                    block.start_line;
                try edits.append(allocator, .{
                    .new_text = "",
                    .range = Range.create(
                        start_line,
                        0,
                        block.end_line,
                        doc.getLine(block.end_line).len,
                    ),
                });
            } else {
                const new_text = try buildEditText(
                    allocator,
                    if (has_leading_whitespace) "" else "\n",
                    def_block.items,
                );
                errdefer allocator.free(new_text);
                try edits.append(allocator, .{
                    .new_text = new_text,
                    .range = Range.create(
                        block.start_line,
                        0,
                        block.end_line,
                        doc.getLine(block.end_line).len,
                    ),
                });
            }
        } else if (new_definitions.items.len > 0) {
            const line = getLastNonWhitespaceLine(doc, definitions.items);
            const new_text = try buildEditText(
                allocator,
                if (line == doc.lineCount() - 1) "\n\n" else "\n",
                def_block.items,
            );
            errdefer allocator.free(new_text);
            try edits.append(allocator, .{
                .new_text = new_text,
                .range = Range.create(line + 1, 0, doc.lineCount(), 0),
            });
        }

        return edits.toOwnedSlice(allocator);
    }
};

/// Release the text edits produced by `getOrganizeLinkDefinitionEdits`.
pub fn deinitEdits(allocator: Allocator, edits: []TextEdit) void {
    for (edits) |edit| {
        if (edit.new_text.len > 0) allocator.free(edit.new_text);
    }
    if (edits.len > 0) allocator.free(edits);
}

/// Port of `getExistingDefinitionBlock`.
pub fn getExistingDefinitionBlock(
    doc: *const TextDocument,
    ordered_definitions: []const *const MdLinkDefinition,
) ?DefinitionBlock {
    if (ordered_definitions.len == 0) return null;

    const last_definition = ordered_definitions[ordered_definitions.len - 1];
    const text_after = doc.getText(Range.create(
        last_definition.source.range.end.line + 1,
        0,
        max_lsp_uint,
        0,
    ));
    if (!helpers.isEmptyOrWhitespace(text_after)) return null;

    var previous_definition = last_definition;
    var index = ordered_definitions.len;
    while (index > 0) {
        index -= 1;
        const definition = ordered_definitions[index];
        if (definition.source.range.start.line < previous_definition.source.range.start.line -| 1) break;
        previous_definition = definition;
    }
    return .{
        .start_line = previous_definition.source.range.start.line,
        .end_line = last_definition.source.range.end.line,
    };
}

/// Upstream `#getDefinitionBlockGroups`, generated iteratively.
fn getDefinitionBlockGroups(
    allocator: Allocator,
    definitions: []const *const MdLinkDefinition,
) ![]DefinitionBlock {
    var groups: std.ArrayList(DefinitionBlock) = .empty;
    errdefer groups.deinit(allocator);

    var index: usize = 0;
    while (index < definitions.len) {
        const start_definition = definitions[index];
        var end_definition = start_definition;
        while (index < definitions.len - 1) {
            const next_definition = definitions[index + 1];
            if (next_definition.source.range.start.line != end_definition.source.range.start.line + 1) break;
            end_definition = next_definition;
            index += 1;
        }
        try groups.append(allocator, .{
            .start_line = start_definition.source.range.start.line,
            .end_line = end_definition.source.range.end.line,
        });
        index += 1;
    }

    return groups.toOwnedSlice(allocator);
}

/// Upstream `#getLastNonWhitespaceLine`.
fn getLastNonWhitespaceLine(
    doc: *const TextDocument,
    ordered_definitions: []const *const MdLinkDefinition,
) usize {
    const last_definition = ordered_definitions[ordered_definitions.len - 1];
    const text_after = doc.getText(Range.create(
        last_definition.source.range.end.line + 1,
        0,
        max_lsp_uint,
        0,
    ));

    // `textAfter.split(/\r\n|\n/g)` then scan from the end.
    var line_count: usize = 1;
    for (text_after) |byte| {
        if (byte == '\n') line_count += 1;
    }

    var end = text_after.len;
    var index = line_count;
    while (index > 0) {
        index -= 1;
        var start = end;
        while (start > 0 and text_after[start - 1] != '\n') start -= 1;
        var line = text_after[start..end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (!helpers.isEmptyOrWhitespace(line)) {
            return last_definition.source.range.start.line + 1 + index;
        }
        if (start == 0) break;
        end = start - 1;
    }

    return last_definition.source.range.start.line;
}

fn buildEditText(allocator: Allocator, prefix: []const u8, body: []const u8) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    try text.appendSlice(allocator, prefix);
    try text.appendSlice(allocator, body);
    return text.toOwnedSlice(allocator);
}

/// Upstream `.filter(link => links.links.some(link => link.kind === Link &&
/// link.href.kind === Reference && link.href.ref === def.ref.text))`.
/// The reference comparison is exact (case-sensitive) like upstream.
fn isDefinitionUsed(links: []const MdLink, ref: []const u8) bool {
    for (links) |*link| {
        switch (link.*) {
            .link => |inline_link| {
                switch (inline_link.href) {
                    .reference => |reference| {
                        if (std.mem.eql(u8, reference.ref, ref)) return true;
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
    return false;
}

/// Upstream `definitions.every((def, i) => def.ref === newDefs[i].ref)`.
/// The native port compares the definition identity represented by the
/// pointers collected from the link slice.
fn sameDefinitionOrder(
    original: []const *const MdLinkDefinition,
    sorted: []const *const MdLinkDefinition,
) bool {
    if (original.len != sorted.len) return false;
    for (original, sorted) |left, right| {
        if (left != right) return false;
    }
    return true;
}

fn definitionLessThan(_: void, left: *const MdLinkDefinition, right: *const MdLinkDefinition) bool {
    return compareReferenceText(left.ref_text, right.ref_text) == .lt;
}

/// ASCII approximation of JavaScript `localeCompare` (without ICU). The
/// primary comparison is case-insensitive; identical letters fall back to the
/// raw byte order so the sort stays deterministic.
fn compareReferenceText(left: []const u8, right: []const u8) std.math.Order {
    const length = @min(left.len, right.len);
    var index: usize = 0;
    while (index < length) : (index += 1) {
        const left_byte = std.ascii.toLower(left[index]);
        const right_byte = std.ascii.toLower(right[index]);
        if (left_byte != right_byte) {
            return if (left_byte < right_byte) .lt else .gt;
        }
    }
    if (left.len != right.len) return if (left.len < right.len) .lt else .gt;
    return std.mem.order(u8, left, right);
}

const testing = @import("std").testing;

test "organize link definitions: existing definition block and last non-whitespace line" {
    const allocator = testing.allocator;
    var doc = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, "x\n[a]: http://a\n[b]: http://b\n");
    defer doc.deinit();

    const first = MdLinkDefinition{
        .source = .{
            .range = Range.create(1, 0, 1, 17),
            .resource = .{},
            .target_range = Range.create(1, 6, 1, 17),
            .href_text = "http://a",
            .href_path_text = "http://a",
            .href_range = Range.create(1, 6, 1, 17),
        },
        .ref_text = "a",
        .ref_range = Range.create(1, 1, 1, 2),
        .href = .{ .external = .{ .uri = .{} } },
    };
    const second = MdLinkDefinition{
        .source = .{
            .range = Range.create(2, 0, 2, 17),
            .resource = .{},
            .target_range = Range.create(2, 6, 2, 17),
            .href_text = "http://b",
            .href_path_text = "http://b",
            .href_range = Range.create(2, 6, 2, 17),
        },
        .ref_text = "b",
        .ref_range = Range.create(2, 1, 2, 2),
        .href = .{ .external = .{ .uri = .{} } },
    };
    const definitions = [_]*const MdLinkDefinition{ &first, &second };
    const block = getExistingDefinitionBlock(&doc, &definitions).?;
    try testing.expectEqual(@as(usize, 1), block.start_line);
    try testing.expectEqual(@as(usize, 2), block.end_line);
}
