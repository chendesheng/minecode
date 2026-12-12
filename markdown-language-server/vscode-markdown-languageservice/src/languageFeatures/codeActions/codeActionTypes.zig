// Native LSP code-action data used by the Markdown code-action providers.
// Upstream imports `lsp.CodeAction`, `lsp.Command`, `lsp.CodeActionContext`
// and the `lsp.CodeActionKind` strings from `vscode-languageserver-protocol`.
// The native service has no protocol crate, so this file provides the same
// pure data with owned strings and an explicit `deinit`.
//
// Native adaptations:
// - command arguments are a tagged union instead of arbitrary JSON. The
//   Markdown rename command passes a document URI string and a position;
// - every action owns its title, kind, disabled reason, command strings and
//   its `WorkspaceEdit`. `deinit` releases them; `deinitActions` also releases
//   the action slice;
// - the code-action kinds the providers use are kept as string constants,
//   matching the LSP wire values (only `quickfix` and the refactor-extract
//   variant are produced here).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Position = @import("../../types/position.zig").Position;
const diagnostics = @import("../diagnostics.zig");
const edit_builder = @import("../../util/editBuilder.zig");
const WorkspaceEdit = edit_builder.WorkspaceEdit;

/// LSP `CodeActionKind` values used by the Markdown code actions.
pub const CodeActionKind = struct {
    pub const quick_fix = "quickfix";
    pub const refactor = "refactor";
    pub const refactor_extract = "refactor.extract";
    pub const refactor_extract_link_definition = "refactor.extract.linkDefinition";
};

/// LSP `CodeActionDisabled`.
pub const Disabled = struct {
    reason: []const u8,
};

/// One argument of an `lsp.Command`.
pub const CommandArgument = union(enum) {
    uri: []const u8,
    position: Position,
};

/// LSP `Command`. Strings and arguments are owned by the enclosing
/// `CodeAction`.
pub const Command = struct {
    title: []const u8,
    command: []const u8,
    arguments: []const CommandArgument = &.{},

    pub fn deinit(self: *Command, allocator: Allocator) void {
        if (self.title.len > 0) allocator.free(self.title);
        if (self.command.len > 0) allocator.free(self.command);
        for (self.arguments) |argument| {
            switch (argument) {
                .uri => |uri| if (uri.len > 0) allocator.free(uri),
                .position => {},
            }
        }
        if (self.arguments.len > 0) allocator.free(self.arguments);
        self.* = undefined;
    }
};

/// LSP `CodeActionContext`. Native diagnostics carry the same code/range
/// payload the upstream provider reads from `context.diagnostics`.
pub const CodeActionContext = struct {
    diagnostics: []const diagnostics.Diagnostic = &.{},
    /// LSP `CodeActionContext.only`.
    only: ?[]const []const u8 = null,
};

/// LSP `CodeAction`.
pub const CodeAction = struct {
    allocator: Allocator,
    title: []const u8,
    kind: []const u8,
    disabled: ?Disabled = null,
    edit: ?WorkspaceEdit = null,
    command: ?Command = null,
    is_preferred: bool = false,

    /// Create an action and duplicate its title/kind into the allocator. The
    /// action owns the copies and must be released with `deinit`.
    pub fn init(allocator: Allocator, title: []const u8, kind: []const u8) !CodeAction {
        const owned_title = try allocator.dupe(u8, title);
        errdefer allocator.free(owned_title);
        const owned_kind = try allocator.dupe(u8, kind);
        errdefer allocator.free(owned_kind);
        return .{
            .allocator = allocator,
            .title = owned_title,
            .kind = owned_kind,
        };
    }

    /// Upstream static disabled actions such as `notOnLinkAction`.
    pub fn disabledAction(
        allocator: Allocator,
        title: []const u8,
        kind: []const u8,
        reason: []const u8,
    ) !CodeAction {
        var action = try init(allocator, title, kind);
        errdefer action.deinit();
        const owned_reason = try allocator.dupe(u8, reason);
        action.disabled = .{ .reason = owned_reason };
        return action;
    }

    pub fn deinit(self: *CodeAction) void {
        if (self.title.len > 0) self.allocator.free(self.title);
        if (self.kind.len > 0) self.allocator.free(self.kind);
        if (self.disabled) |disabled| {
            if (disabled.reason.len > 0) self.allocator.free(disabled.reason);
        }
        if (self.edit) |*edit| edit.deinit();
        if (self.command) |command_value| {
            var command = command_value;
            command.deinit(self.allocator);
        }
        self.* = undefined;
    }
};

/// Release every action and the action slice itself.
pub fn deinitActions(actions: []CodeAction) void {
    if (actions.len == 0) return;
    const allocator = actions[0].allocator;
    for (actions) |*action| action.deinit();
    allocator.free(actions);
}
