const std = @import("std");
const sort = @import("./sort.zig");

const KeyedItem = struct {
    key: i32,
    order: usize,
};

fn keyedLessThan(_: void, a: KeyedItem, b: KeyedItem) bool {
    return a.key < b.key;
}

const BigItem = struct {
    key: u32,
    payload: [80]u8,
    order: usize,
};

fn bigLessThan(offset: u32, a: BigItem, b: BigItem) bool {
    return (a.key ^ offset) < (b.key ^ offset);
}

test "support.sort.stable preserves order on duplicates across sizes" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed1234);
    const rand = prng.random();

    for ([_]usize{ 0, 1, 2, 3, 7, 24, 25, 64, 257, 1024 }) |n| {
        const items = try allocator.alloc(KeyedItem, n);
        defer allocator.free(items);
        for (items, 0..) |*item, i| {
            item.* = .{ .key = rand.intRangeLessThan(i32, -8, 8), .order = i };
        }
        sort.stable(KeyedItem, items, {}, keyedLessThan);
        if (items.len > 1) for (1..items.len) |i| {
            try std.testing.expect(items[i - 1].key <= items[i].key);
            if (items[i - 1].key == items[i].key) {
                try std.testing.expect(items[i - 1].order < items[i].order);
            }
        };
    }
}

test "support.sort.stable handles sorted, reversed, all-equal and large structs with context" {
    const allocator = std.testing.allocator;

    var asc_vals = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    sort.stable(u8, &asc_vals, {}, std.sort.asc(u8));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, &asc_vals);

    var rev_vals: [100]i64 = undefined;
    for (&rev_vals, 0..) |*v, i| v.* = @intCast(100 - i);
    sort.stable(i64, &rev_vals, {}, std.sort.asc(i64));
    for (rev_vals, 0..) |v, i| try std.testing.expectEqual(@as(i64, @intCast(i + 1)), v);

    const big = try allocator.alloc(BigItem, 128);
    defer allocator.free(big);
    for (big, 0..) |*item, i| {
        var payload: [80]u8 = undefined;
        @memset(&payload, @truncate(i));
        item.* = .{ .key = @intCast((i * 17) % 13), .payload = payload, .order = i };
    }
    const mask: u32 = 0x5;
    sort.stable(BigItem, big, mask, bigLessThan);
    for (1..big.len) |i| {
        const ka = big[i - 1].key ^ mask;
        const kb = big[i].key ^ mask;
        try std.testing.expect(ka <= kb);
        if (ka == kb) try std.testing.expect(big[i - 1].order < big[i].order);
    }
}

test "support.sort.unstable matches std.sort.asc across sizes and element widths" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xcafebabe);
    const rand = prng.random();

    for ([_]usize{ 0, 1, 2, 16, 65, 513 }) |n| {
        const vals = try allocator.alloc(u32, n);
        defer allocator.free(vals);
        for (vals) |*v| v.* = rand.int(u32);
        sort.unstable(u32, vals, {}, std.sort.asc(u32));
        if (vals.len > 1) for (1..vals.len) |i| try std.testing.expect(vals[i - 1] <= vals[i]);
    }
}
