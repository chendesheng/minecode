// Port of `vscode-markdown-languageservice/src/languageFeatures/codeActions/extractLinkDef.ts`.
//
// Native adaptations:
// - the upstream provider holds an `MdLinkProvider`; the native service has no
//   stateful link provider, so the caller passes the document's computed
//   `MdLink` slice (the same pattern as `definitions.zig` and
//   `references.zig`);
// - upstream takes an `lsp.CancellationToken`; the native service has no
//   cancellation tokens (see `rename.zig` and `references.zig`);
// - `WorkspaceEditBuilder` has no `insert` helper natively, so the definition
//   insertion uses `replace` with an empty range at the same position, which
//   produces the identical zero-width text edit;
// - action titles/kinds/commands are owned plain data. The rename command's
//   upstream JSON arguments (`[uri, position]`) are modelled as a tagged
//   union; `CodeAction.deinit` releases them together with the edit;
// - `l10n` is not wired, so the upstream English strings are used;
// - positions are zero-based UTF-8 byte columns, not UTF-16 LSP columns.

const std = @import("std");
const support_sort = @import("language_support").sort;
const Allocator = std.mem.Allocator;

const document_link = @import("../../types/documentLink.zig");
const LinkHref = document_link.LinkHref;
const LinkDefinitionSet = document_link.LinkDefinitionSet;
const MdLink = document_link.MdLink;
const MdLinkDefinition = document_link.MdLinkDefinition;
const text_document = @import("../../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const position_mod = @import("../../types/position.zig");
const Position = position_mod.Position;
const Range = @import("../../types/range.zig").Range;
const edit_builder = @import("../../util/editBuilder.zig");
const TextEdit = edit_builder.TextEdit;
const path_util = @import("../../util/path.zig");
const uri_mod = @import("../../util/uri.zig");
const organize = @import("organizeLinkDef.zig");
const helpers = @import("util.zig");
const code_action = @import("codeActionTypes.zig");
const CodeAction = code_action.CodeAction;
const CodeActionContext = code_action.CodeActionContext;
const CodeActionKind = code_action.CodeActionKind;
const Command = code_action.Command;
const CommandArgument = code_action.CommandArgument;

const js_whitespace = " \t\r\n\x0b\x0c";

/// One definition inserted into the new definition block.
pub const NewDefinition = struct {
    definition_text: []const u8,
    placeholder: []const u8,
};

/// Port of `MdExtractLinkDefinitionCodeActionProvider`.
pub const MdExtractLinkDefinitionCodeActionProvider = struct {
    allocator: Allocator,

    pub const generic_title = "Extract to link definition";
    pub const action_kind = CodeActionKind.refactor_extract_link_definition;
    pub const not_on_link_reason = "Not on link";
    pub const already_ref_link_reason = "Link is already a reference";

    pub fn init(allocator: Allocator) MdExtractLinkDefinitionCodeActionProvider {
        return .{ .allocator = allocator };
    }

    /// Upstream static `notOnLinkAction`.
    pub fn notOnLinkAction(allocator: Allocator) !CodeAction {
        return CodeAction.disabledAction(allocator, generic_title, action_kind, not_on_link_reason);
    }

    /// Upstream static `alreadyRefLinkAction`.
    pub fn alreadyRefLinkAction(allocator: Allocator) !CodeAction {
        return CodeAction.disabledAction(allocator, generic_title, action_kind, already_ref_link_reason);
    }

    /// Port of `getActions`.
    pub fn getActions(
        self: MdExtractLinkDefinitionCodeActionProvider,
        doc: *const TextDocument,
        links: []const MdLink,
        range: Range,
        context: CodeActionContext,
    ) ![]CodeAction {
        if (!isEnabled(context)) return self.allocator.alloc(CodeAction, 0);

        var links_in_range: std.ArrayList(*const MdLink) = .empty;
        defer links_in_range.deinit(self.allocator);
        for (links) |*link| {
            if (link.kind() == .definition) continue;
            if (link.source().is_html_link) continue;
            if (!helpers.rangeIntersects(range, link.source().range)) continue;
            try links_in_range.append(self.allocator, link);
        }

        if (links_in_range.items.len == 0) {
            return self.singleAction(try notOnLinkAction(self.allocator));
        }

        // Sort by range start to get the most specific (innermost) link.
        support_sort.stable(*const MdLink, links_in_range.items, {}, linkStartDescending);

        // Even though multiple links may be in the selection, we only
        // generate an action for the first link we find.
        var target_link: ?*const MdLink = null;
        for (links_in_range.items) |link| {
            switch (linkHref(link)) {
                .external, .internal => {
                    target_link = link;
                    break;
                },
                .reference => {},
            }
        }
        if (target_link == null) {
            return self.singleAction(try alreadyRefLinkAction(self.allocator));
        }

        return self.singleAction(try self.getExtractLinkAction(doc, links, target_link.?));
    }

    fn singleAction(self: MdExtractLinkDefinitionCodeActionProvider, action_value: CodeAction) ![]CodeAction {
        var action = action_value;
        errdefer action.deinit();
        const actions = try self.allocator.alloc(CodeAction, 1);
        actions[0] = action;
        return actions;
    }

    /// Port of `#isEnabled`.
    fn isEnabled(context: CodeActionContext) bool {
        const only = context.only orelse return true;
        for (only) |kind| {
            if (helpers.codeActionKindContains(kind, action_kind)) return true;
        }
        return false;
    }

    /// Port of `#getExtractLinkAction`.
    fn getExtractLinkAction(
        self: MdExtractLinkDefinitionCodeActionProvider,
        doc: *const TextDocument,
        links: []const MdLink,
        target_link: *const MdLink,
    ) !CodeAction {
        const allocator = self.allocator;

        var scratch_state = std.heap.ArenaAllocator.init(allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        var definitions = LinkDefinitionSet.init(scratch);
        defer definitions.deinit();
        var definition_list: std.ArrayList(*const MdLinkDefinition) = .empty;
        defer definition_list.deinit(scratch);
        for (links) |*link| {
            switch (link.*) {
                .definition => |*definition| {
                    try definitions.add(definition);
                    try definition_list.append(scratch, definition);
                },
                else => {},
            }
        }

        var builder = edit_builder.Builder.init(allocator);
        defer builder.deinit();

        var resource = try uri_mod.parse(allocator, doc.uri);
        defer resource.deinit(allocator);

        const placeholder = try getPlaceholder(scratch, &definitions);
        const replacement = try std.fmt.allocPrint(scratch, "[{s}]", .{placeholder});
        const target_href = linkHref(target_link);

        // Rewrite all Markdown inline/autolink occurrences (never HTML tags)
        // and track same-line column shifts before `target_link` so the
        // follow-up rename cursor lands on the placeholder.
        var col_delta: isize = 0;
        const target_start = target_link.source().target_range.start;
        for (links) |*link| {
            if (link.source().is_html_link) continue;
            const href = linkHref(link);
            switch (link.*) {
                .link => |inline_link| {
                    if (!matchesHref(target_href, href)) continue;
                    const edit_range = inline_link.source.target_range;
                    if (edit_range.start.line == target_start.line and
                        edit_range.end.line == target_start.line and
                        edit_range.end.character <= target_start.character)
                    {
                        col_delta += @as(isize, @intCast(replacement.len)) - @as(isize, @intCast(edit_range.end.character - edit_range.start.character));
                    }
                    try builder.replace(resource, edit_range, replacement);
                },
                .auto_link => |auto_link| {
                    if (!matchesHref(target_href, href)) continue;
                    const edit_range = auto_link.source.range;
                    if (edit_range.start.line == target_start.line and
                        edit_range.end.line == target_start.line and
                        edit_range.end.character <= target_start.character)
                    {
                        col_delta += @as(isize, @intCast(replacement.len)) - @as(isize, @intCast(edit_range.end.character - edit_range.start.character));
                    }
                    try builder.replace(resource, edit_range, replacement);
                },
                .definition => {},
            }
        }

        const definition_text = std.mem.trim(u8, getLinkTargetText(doc, target_link), js_whitespace);
        const definition_edit = try createAddDefinitionEdit(
            allocator,
            doc,
            definition_list.items,
            &.{.{ .definition_text = definition_text, .placeholder = placeholder }},
        );
        defer allocator.free(definition_edit.new_text);
        // Upstream `builder.insert(resource, defEdit.range.start, newText)`.
        try builder.replace(
            resource,
            Range.fromPositions(definition_edit.range.start, definition_edit.range.start),
            definition_edit.new_text,
        );

        var edit = try builder.finish();
        errdefer edit.deinit();

        const rename_position = target_start.translate(0, 1 + col_delta);
        var command = try createRenameCommand(allocator, doc.uri, rename_position);
        errdefer command.deinit(allocator);

        var action = try CodeAction.init(allocator, generic_title, action_kind);
        action.edit = edit;
        action.command = command;
        return action;
    }
};

/// Port of `createAddDefinitionEdit`.
pub fn createAddDefinitionEdit(
    allocator: Allocator,
    doc: *const TextDocument,
    existing_definitions: []const *const MdLinkDefinition,
    new_defs: []const NewDefinition,
) !TextEdit {
    const def_block = organize.getExistingDefinitionBlock(doc, existing_definitions);

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, if (def_block == null) "\n\n" else "\n");
    for (new_defs, 0..) |new_def, index| {
        if (index > 0) try text.append(allocator, '\n');
        const line = try std.fmt.allocPrint(allocator, "[{s}]: {s}", .{
            new_def.placeholder,
            new_def.definition_text,
        });
        defer allocator.free(line);
        try text.appendSlice(allocator, line);
    }
    const new_text = try text.toOwnedSlice(allocator);

    if (def_block) |block| {
        const line = doc.getLine(block.end_line);
        return .{
            .range = Range.create(block.end_line, line.len, block.end_line, line.len),
            .new_text = new_text,
        };
    }
    return .{
        .range = Range.create(doc.lineCount(), 0, doc.lineCount(), 0),
        .new_text = new_text,
    };
}

/// Port of `#getPlaceholder`.
fn getPlaceholder(allocator: Allocator, definitions: *const LinkDefinitionSet) ![]const u8 {
    const base = "def";
    var index: usize = 1;
    while (true) : (index += 1) {
        const name = if (index == 1)
            try allocator.dupe(u8, base)
        else
            try std.fmt.allocPrint(allocator, "{s}{d}", .{ base, index });
        if (definitions.lookup(name) == null) return name;
        allocator.free(name);
    }
}

/// Port of `#matchesHref`.
fn matchesHref(target: LinkHref, link: LinkHref) bool {
    switch (target) {
        .external => |target_external| switch (link) {
            .external => |link_external| return path_util.isSameResource(link_external.uri, target_external.uri),
            else => return false,
        },
        .internal => |target_internal| switch (link) {
            .internal => |link_internal| return path_util.isSameResource(link_internal.path, target_internal.path) and
                std.mem.eql(u8, link_internal.fragment, target_internal.fragment),
            else => return false,
        },
        .reference => return false,
    }
}

/// `link.href` from each `MdLink` union variant.
fn linkHref(link: *const MdLink) LinkHref {
    return switch (link.*) {
        .link => |inline_link| inline_link.href,
        .definition => |definition| definition.href,
        .auto_link => |auto_link| .{ .external = auto_link.href },
    };
}

/// Port of `getLinkTargetText`.
fn getLinkTargetText(doc: *const TextDocument, link: *const MdLink) []const u8 {
    return switch (link.*) {
        .auto_link => |auto_link| doc.getText(auto_link.source.target_range),
        .link => |inline_link| blk: {
            const target_range = inline_link.source.target_range;
            const start = target_range.start.translate(0, 1);
            const end = if (target_range.end.character > 0)
                target_range.end.translate(0, -1)
            else
                target_range.end;
            break :blk doc.getText(Range.fromPositions(start, end));
        },
        .definition => "",
    };
}

/// Build the upstream `vscodeMarkdownLanguageservice.rename` command.
fn createRenameCommand(allocator: Allocator, doc_uri: []const u8, position: Position) !Command {
    const title = try allocator.dupe(u8, "Rename");
    errdefer allocator.free(title);
    const command = try allocator.dupe(u8, "vscodeMarkdownLanguageservice.rename");
    errdefer allocator.free(command);
    const arguments = try allocator.alloc(CommandArgument, 2);
    errdefer allocator.free(arguments);
    const uri_argument = try allocator.dupe(u8, doc_uri);
    errdefer allocator.free(uri_argument);
    arguments[0] = .{ .uri = uri_argument };
    arguments[1] = .{ .position = position };
    return .{ .title = title, .command = command, .arguments = arguments };
}

/// Ascending position order; used to put the most specific link first.
fn linkStartDescending(_: void, left: *const MdLink, right: *const MdLink) bool {
    return position_mod.isBefore(right.source().range.start, left.source().range.start);
}
