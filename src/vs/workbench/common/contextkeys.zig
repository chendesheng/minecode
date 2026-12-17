// Port of the view keys in `src/vs/workbench/common/contextkeys.ts`.
// Dynamic key names are returned to the caller as owned UTF-8 strings.
const std = @import("std");

/// The resource context in an editor group and its tab menu uses the
/// primary input, even when the original side of a diff has text focus.
pub const ResourceContextKey = struct {
    pub fn scheme(input: ?*@import("editor/editorInput.zig").EditorInput) ?[]const u8 {
        const accessor = @import("editor.zig").EditorResourceAccessor;
        const uri = accessor.getOriginalUri(input, .{ .support_side_by_side = .PRIMARY }) orelse return null;
        return uri.scheme;
    }
};

pub const FocusedViewContext = "focusedView";

pub fn getVisbileViewContextKey(allocator: std.mem.Allocator, view_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "view.{s}.visible", .{view_id});
}
