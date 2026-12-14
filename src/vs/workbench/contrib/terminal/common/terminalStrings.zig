// Port of the portable string helper from `terminalStrings.ts`.
// The remaining localized terminal strings are not yet moved here.

const std = @import("std");

/// Screen-reader title: include the remote host label when present because
/// the terminal description is not announced.
pub fn getTerminalAccessibleTitle(allocator: std.mem.Allocator, title: []const u8, host_label: ?[]const u8) ![]u8 {
    const host = host_label orelse return allocator.dupe(u8, title);
    if (title.len == 0) return std.fmt.allocPrint(allocator, "on {s}", .{host});
    return std.fmt.allocPrint(allocator, "{s} on {s}", .{ title, host });
}
