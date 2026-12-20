// Port of `vscode-markdown-languageservice/src/languageFeatures/codeActions/removeLinkDefinition.ts`.
//
// Native adaptations:
// - upstream reads the `MdLinkDefinition` from `diagnostic.data`, which the
//   LSP diagnostic carries as an opaque payload. The native `DiagnosticData`
//   intentionally omits link objects because they belong to the result arena
//   (see `diagnostics.zig`), so the caller passes the computed `MdLink` slice
//   and the provider resolves the payload-less diagnostic back to its
//   definition by range: unused definitions use `source.range` and duplicate
//   definitions use `ref.range`, exactly the ranges the native diagnostics
//   report. A diagnostic without a matching definition is skipped, mirroring
//   upstream's `diag.data` guard;
// - the provider returns owned `CodeAction` values. `CodeAction.deinit` and
//   `codeActionTypes.deinitActions` release the title, kind and workspace
//   edit;
// - `l10n` is not wired, so the upstream English titles are used;
// - positions are zero-based UTF-8 byte columns, not UTF-16 LSP columns.

const std = @import("std");
const Allocator = std.mem.Allocator;

const document_link = @import("../../types/documentLink.zig");
const MdLink = document_link.MdLink;
const MdLinkDefinition = document_link.MdLinkDefinition;
const text_document = @import("../../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Range = @import("../../types/range.zig").Range;
const edit_builder = @import("../../util/editBuilder.zig");
const uri_mod = @import("../../util/uri.zig");
const diagnostics = @import("../diagnostics.zig");
const DiagnosticCode = diagnostics.DiagnosticCode;
const helpers = @import("util.zig");
const code_action = @import("codeActionTypes.zig");
const CodeAction = code_action.CodeAction;
const CodeActionContext = code_action.CodeActionContext;
const CodeActionKind = code_action.CodeActionKind;

pub const remove_unused_definition_title = "Remove unused link definition";
pub const remove_duplicate_definition_title = "Remove duplicate link definition";

/// Port of `MdRemoveLinkDefinitionCodeActionProvider`.
pub const MdRemoveLinkDefinitionCodeActionProvider = struct {
    allocator: Allocator,

    pub fn init(allocator: Allocator) MdRemoveLinkDefinitionCodeActionProvider {
        return .{ .allocator = allocator };
    }

    /// Port of `getActions`. This is the generator's complete output in order:
    /// unused-definition actions first, then duplicate-definition actions.
    pub fn getActions(
        self: MdRemoveLinkDefinitionCodeActionProvider,
        doc: *const TextDocument,
        links: []const MdLink,
        range: Range,
        context: CodeActionContext,
    ) ![]CodeAction {
        const allocator = self.allocator;
        var actions: std.ArrayList(CodeAction) = .empty;
        errdefer {
            for (actions.items) |*action| action.deinit();
            actions.deinit(allocator);
        }
        if (!isEnabled(context)) return actions.toOwnedSlice(allocator);

        var unused_definition_lines: std.ArrayList(usize) = .empty;
        defer unused_definition_lines.deinit(allocator);

        for (context.diagnostics) |diagnostic| {
            if (diagnostic.code != .link_unused_definition) continue;
            if (!helpers.rangeIntersects(diagnostic.range, range)) continue;
            const definition = findDefinition(links, .link_unused_definition, diagnostic.range) orelse continue;
            var action = try self.buildAction(doc, definition, remove_unused_definition_title);
            errdefer action.deinit();
            try actions.append(allocator, action);
            if (!containsLine(unused_definition_lines.items, definition.source.range.start.line)) {
                try unused_definition_lines.append(allocator, definition.source.range.start.line);
            }
        }

        for (context.diagnostics) |diagnostic| {
            if (diagnostic.code != .link_duplicate_definition) continue;
            if (!helpers.rangeIntersects(diagnostic.range, range)) continue;
            const definition = findDefinition(links, .link_duplicate_definition, diagnostic.range) orelse continue;
            if (containsLine(unused_definition_lines.items, definition.source.range.start.line)) continue;
            var action = try self.buildAction(doc, definition, remove_duplicate_definition_title);
            errdefer action.deinit();
            try actions.append(allocator, action);
        }

        return actions.toOwnedSlice(allocator);
    }

    /// Port of `#isEnabled`.
    fn isEnabled(context: CodeActionContext) bool {
        const only = context.only orelse return true;
        for (only) |kind| {
            if (helpers.codeActionKindContains(kind, CodeActionKind.quick_fix)) return true;
        }
        return false;
    }

    /// Port of `#getRemoveDefinitionAction`.
    fn buildAction(
        self: MdRemoveLinkDefinitionCodeActionProvider,
        doc: *const TextDocument,
        definition: *const MdLinkDefinition,
        title: []const u8,
    ) !CodeAction {
        const allocator = self.allocator;

        var resource = try uri_mod.parse(allocator, doc.uri);
        defer resource.deinit(allocator);

        var builder = edit_builder.Builder.init(allocator);
        defer builder.deinit();

        const line = definition.source.range.start.line;
        try builder.replace(resource, Range.create(line, 0, line + 1, 0), "");

        var edit = try builder.finish();
        errdefer edit.deinit();

        var action = try CodeAction.init(allocator, title, CodeActionKind.quick_fix);
        action.edit = edit;
        return action;
    }
};

/// Resolve an upstream `diagnostic.data` payload to its link definition.
fn findDefinition(
    links: []const MdLink,
    code: DiagnosticCode,
    diagnostic_range: Range,
) ?*const MdLinkDefinition {
    for (links) |*link| {
        switch (link.*) {
            .definition => |*definition| {
                const matches = switch (code) {
                    .link_unused_definition => helpers.rangesEqual(definition.source.range, diagnostic_range),
                    .link_duplicate_definition => helpers.rangesEqual(definition.ref_range, diagnostic_range),
                    else => false,
                };
                if (matches) return definition;
            },
            else => {},
        }
    }
    return null;
}

fn containsLine(lines: []const usize, line: usize) bool {
    for (lines) |candidate| {
        if (candidate == line) return true;
    }
    return false;
}

const testing = @import("std").testing;

test "remove link definition: diagnostic ranges resolve their definitions" {
    const definition = MdLinkDefinition{
        .source = .{
            .range = Range.create(2, 0, 2, 18),
            .resource = .{},
            .target_range = Range.create(2, 7, 2, 18),
            .href_text = "http://a",
            .href_path_text = "http://a",
            .href_range = Range.create(2, 7, 2, 18),
        },
        .ref_text = "a",
        .ref_range = Range.create(2, 1, 2, 2),
        .href = .{ .external = .{ .uri = .{} } },
    };
    const link = MdLink{ .definition = definition };
    const links = [_]MdLink{link};

    try testing.expect(findDefinition(&links, .link_unused_definition, Range.create(2, 0, 2, 18)) != null);
    try testing.expect(findDefinition(&links, .link_duplicate_definition, Range.create(2, 1, 2, 2)) != null);
    try testing.expect(findDefinition(&links, .link_unused_definition, Range.create(2, 1, 2, 2)) == null);
}
