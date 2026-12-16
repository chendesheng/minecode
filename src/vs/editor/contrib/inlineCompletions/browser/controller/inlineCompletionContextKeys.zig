// Port of src/vs/editor/contrib/inlineCompletions/browser/controller/inlineCompletionContextKeys.ts.
// The active editor's transport binds the window context while its controller
// owns visibility transitions. Unbinding clears the keys before a pane switch.
const context = @import("../../../../../platform/contextkey/common/contextkey.zig");

pub const suggestion_visible = context.Expr{ .Defined = "inlineSuggestionVisible" };
pub const edit_visible = context.Expr{ .Defined = "inlineEditIsVisible" };
pub const visible = context.Expr{ .Or = @constCast(&[_]*const context.Expr{ &suggestion_visible, &edit_visible }) };
pub const not_at_edit = context.Expr{ .Not = "cursorAtInlineEdit" };

pub const InlineCompletionContextKeys = struct {
    suggestion: context.IContextKey,
    edit: context.IContextKey,
    at_edit: context.IContextKey,

    pub fn init(service: context.IContextKeyService) !@This() {
        const suggestion = try service.createKey(suggestion_visible.Defined, .{ .boolean = false });
        errdefer suggestion.dispose();
        const edit = try service.createKey(edit_visible.Defined, .{ .boolean = false });
        errdefer edit.dispose();
        return .{
            .suggestion = suggestion,
            .edit = edit,
            .at_edit = try service.createKey(not_at_edit.Not, .{ .boolean = false }),
        };
    }

    pub fn clear(self: @This()) void {
        self.suggestion.reset();
        self.edit.reset();
        self.at_edit.reset();
    }

    pub fn deinit(self: @This()) void {
        self.clear();
        self.suggestion.dispose();
        self.edit.dispose();
        self.at_edit.dispose();
    }
};
