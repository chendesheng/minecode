const std = @import("std");
const Table = @import("ui").grapheme.Table;

test "grapheme table interns, compares and remaps" {
    const allocator = std.testing.allocator;
    var a = try Table.init(allocator);
    defer a.deinit();
    var b = try Table.init(allocator);
    defer b.deinit();

    const id = try a.intern("e\u{301}");
    try std.testing.expect(id != 0);
    try std.testing.expectEqual(id, try a.intern("e\u{301}"));
    try std.testing.expectEqualStrings("e\u{301}", a.get(id));

    const other = try b.intern("e\u{301}");
    try std.testing.expect(Table.eql(&a, &b, id, other));
    const remapped = try b.remap(&a, id);
    try std.testing.expectEqual(other, remapped);
}

test "grapheme table packed pool survives growth and deduplicates lookups" {
    const allocator = std.testing.allocator;
    var table = try Table.init(allocator);
    defer table.deinit();

    var ids: [128]u32 = undefined;
    var scratch: [32]u8 = undefined;
    for (0..ids.len) |i| {
        const s = try std.fmt.bufPrint(&scratch, "g{d}\u{0301}\u{200D}x", .{i});
        ids[i] = try table.intern(s);
        try std.testing.expect(ids[i] != 0);
    }
    // Verify every entry survived backing-buffer reallocations and deduplicates.
    for (0..ids.len) |i| {
        const s = try std.fmt.bufPrint(&scratch, "g{d}\u{0301}\u{200D}x", .{i});
        try std.testing.expectEqualStrings(s, table.get(ids[i]));
        try std.testing.expectEqual(ids[i], try table.intern(s));
    }
}
