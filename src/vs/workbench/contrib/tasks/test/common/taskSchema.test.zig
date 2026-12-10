// Built-in tasks.json schema association.
const std = @import("std");
const schema = @import("../../common/taskSchema.zig");

test "Task schema associates workspace and user task files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try schema.setting(arena.allocator());
    try std.testing.expect(value.schema != null);
    try std.testing.expectEqual(@as(usize, 2), value.file_match.?.len);
    try std.testing.expectEqualStrings("**/.minecode/tasks.json", value.file_match.?[0]);
    try std.testing.expectEqualStrings("**/User/tasks.json", value.file_match.?[1]);
}
