// Port of src/vs/workbench/contrib/testing/common/testId.ts.
// Controller IDs and descendant IDs share the upstream NUL separator.
const std = @import("std");
pub const delimiter: u8 = 0;

pub fn root(id: []const u8) []const u8 {
    return id[0 .. std.mem.indexOfScalar(u8, id, delimiter) orelse id.len];
}

pub fn parent(id: []const u8) ?[]const u8 {
    const index = std.mem.lastIndexOfScalar(u8, id, delimiter) orelse return null;
    return id[0..index];
}

pub fn isChild(parent_id: []const u8, id: []const u8) bool {
    return id.len > parent_id.len and id[parent_id.len] == delimiter and std.mem.startsWith(u8, id, parent_id);
}

test "TestId: hierarchy is delimited, not a string prefix" {
    try std.testing.expectEqualStrings("controller", root("controller\x00a\x00b"));
    try std.testing.expectEqualStrings("controller\x00a", parent("controller\x00a\x00b").?);
    try std.testing.expect(isChild("controller\x00a", "controller\x00a\x00b"));
    try std.testing.expect(!isChild("controller\x00a", "controller\x00ab"));
}
