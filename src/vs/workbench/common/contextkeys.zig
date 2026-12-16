// Port of the view keys in `src/vs/workbench/common/contextkeys.ts`.
// Dynamic key names are returned to the caller as owned UTF-8 strings.
const std = @import("std");

pub const FocusedViewContext = "focusedView";

pub fn getVisbileViewContextKey(allocator: std.mem.Allocator, view_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "view.{s}.visible", .{view_id});
}
