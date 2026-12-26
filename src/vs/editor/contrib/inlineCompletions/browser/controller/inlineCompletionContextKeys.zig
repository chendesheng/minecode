// Port of src/vs/editor/contrib/inlineCompletions/browser/controller/inlineCompletionContextKeys.ts.
// The active editor's transport binds the window context while its controller
// owns visibility transitions. Unbinding clears the keys before a pane switch.
const context = @import("../../../../../platform/contextkey/common/contextkey.zig");

pub const suggestion_visible = context.Expr{ .Defined = "inlineSuggestionVisible" };
pub const alternative_action_visible = context.Expr{ .Defined = "inlineSuggestionAlternativeActionVisible" };
pub const edit_visible = context.Expr{ .Defined = "inlineEditIsVisible" };
pub const visible = context.Expr{ .Or = @constCast(&[_]*const context.Expr{ &suggestion_visible, &edit_visible }) };
pub const not_at_edit = context.Expr{ .Not = "cursorAtInlineEdit" };
pub const in_inline_edits_preview_editor = context.Expr{ .Defined = "inInlineEditsPreviewEditor" };

pub const tab_accept = context.Expr{ .Defined = "tabShouldAcceptInlineEdit" };
pub const tab_jump = context.Expr{ .Defined = "tabShouldJumpToInlineEdit" };
pub const short_indent = context.Expr{ .Defined = "inlineSuggestionHasIndentationLessThanTabSize" };
pub const no_selection = context.Expr{ .Not = "editor.hasSelection" };

pub const InlineCompletionContextKeys = struct {
    suggestion: context.IContextKey,
    alternative_action: context.IContextKey,
    edit: context.IContextKey,
    at_edit: context.IContextKey,
    should_accept: context.IContextKey,
    should_jump: context.IContextKey,
    has_indent: context.IContextKey,
    less_than_tab: context.IContextKey,
    selection: context.IContextKey,

    pub fn init(service: context.IContextKeyService) !@This() {
        var result: @This() = undefined;
        const names = .{
            .suggestion = suggestion_visible.Defined,
            .alternative_action = alternative_action_visible.Defined,
            .edit = edit_visible.Defined,
            .at_edit = not_at_edit.Not,
            .should_accept = tab_accept.Defined,
            .should_jump = tab_jump.Defined,
            .has_indent = "inlineSuggestionHasIndentation",
            .less_than_tab = short_indent.Defined,
            .selection = no_selection.Not,
        };
        const fields = @typeInfo(@This()).@"struct".field_names;
        inline for (fields, 0..) |field, index| {
            @field(result, field) = service.createKey(@field(names, field), .{ .boolean = false }) catch |err| {
                inline for (fields[0..index]) |previous| @field(result, previous).dispose();
                return err;
            };
        }
        return result;
    }

    pub fn setEditPosition(self: @This(), at_edit: bool) void {
        self.at_edit.set(.{ .boolean = at_edit });
        self.should_jump.set(.{ .boolean = !at_edit });
        self.should_accept.set(.{ .boolean = at_edit });
    }

    pub fn setAlternativeActionVisible(self: @This(), visible_: bool) void {
        self.alternative_action.set(.{ .boolean = visible_ });
    }

    pub fn clear(self: @This()) void {
        inline for (@typeInfo(@This()).@"struct".field_names) |field| @field(self, field).reset();
    }

    pub fn deinit(self: @This()) void {
        self.clear();
        inline for (@typeInfo(@This()).@"struct".field_names) |field| @field(self, field).dispose();
    }
};
