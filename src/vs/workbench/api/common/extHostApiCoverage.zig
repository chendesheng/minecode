// Explicit partition of the generated main-thread extension protocol.
//
// The protocol table is generated from the pinned VS Code checkout. This
// ledger is intentionally handwritten: adding or removing a handler must be a
// reviewed API change, not an incidental side effect of editing a dispatcher.
const std = @import("std");
const protocol = @import("./extHost.protocol.zig");

/// Main-context actors with a registered handler in `extensionHostAdapter.zig`.
pub const implemented_main_thread_actors = [_]u8{
    1,  2,  7,  9,  10, 12, 14, 16, 18, 19, 20, 22, 23, 24, 26, 27, 28,
    29, 30, 31, 32, 35, 36, 37, 38, 42, 51, 52, 53, 54, 55, 58, 59, 75,
};

/// Main-context actors with methods but no handler yet. These requests fail
/// and notifications are reported as unsupported by the RPC fallback.
pub const explicitly_unimplemented_main_thread_actors = [_]u8{
    3,  4,  5,  6,  8,  11, 13, 15, 17, 21, 25, 33, 34, 39, 40, 43, 44,
    45, 46, 47, 48, 49, 50, 56, 57, 60, 61, 62, 63, 64, 65, 66, 67, 70,
    71, 72, 73, 74, 76, 77, 78, 79, 80, 81, 82, 83, 84, 85, 86, 87, 88,
    89,
};

test "extension API coverage ledger partitions the pinned main-thread protocol" {
    var classified: [172]bool = @splat(false);
    for (implemented_main_thread_actors) |nid| {
        try std.testing.expect(nid >= 1 and nid <= 89);
        try std.testing.expect(!classified[nid]);
        classified[nid] = true;
    }
    for (explicitly_unimplemented_main_thread_actors) |nid| {
        try std.testing.expect(nid >= 1 and nid <= 89);
        try std.testing.expect(!classified[nid]);
        classified[nid] = true;
    }

    var expected: usize = 0;
    var nid: usize = 1;
    while (nid <= 89) : (nid += 1) {
        _ = protocol.identifier(@intCast(nid)).?;
        const has_methods = nid != 41 and nid != 68 and nid != 69;
        if (!has_methods) {
            try std.testing.expect(!classified[nid]);
            continue;
        }
        expected += 1;
        try std.testing.expect(classified[nid]);
    }
    try std.testing.expectEqual(@as(usize, 86), expected);
    try std.testing.expectEqual(expected, implemented_main_thread_actors.len + explicitly_unimplemented_main_thread_actors.len);
    try std.testing.expectEqual(@as(usize, 34), implemented_main_thread_actors.len);
    try std.testing.expectEqual(@as(usize, 52), explicitly_unimplemented_main_thread_actors.len);
}
