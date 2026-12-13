// Port of `src/vs/base/test/common/linkedList.test.ts`.
const std = @import("std");
const LinkedList = @import("../../common/linkedList.zig").LinkedList;

fn expectElements(comptime E: type, list: *const LinkedList(E), expected: []const E) !void {
    try std.testing.expectEqual(expected.len, list.size());
    try std.testing.expectEqual(expected.len == 0, list.isEmpty());
    var iter = list.iterator();
    var index: usize = 0;
    while (iter.next()) |item| : (index += 1) {
        try std.testing.expect(index < expected.len);
        if (E == []const u8) {
            try std.testing.expectEqualStrings(expected[index], item);
        } else {
            try std.testing.expectEqual(expected[index], item);
        }
    }
    try std.testing.expectEqual(expected.len, index);
}

test "LinkedList: push and iterate" {
    const allocator = std.testing.allocator;
    var list: LinkedList(i32) = .empty;
    defer list.deinit(allocator);
    _ = try list.push(allocator, 0);
    _ = try list.push(allocator, 1);
    _ = try list.push(allocator, 2);
    try expectElements(i32, &list, &.{ 0, 1, 2 });
}

test "LinkedList: push and remove at head, middle, tail" {
    const allocator = std.testing.allocator;
    {
        var list: LinkedList(i32) = .empty;
        defer list.deinit(allocator);
        const first = try list.push(allocator, 0);
        _ = try list.push(allocator, 1);
        _ = try list.push(allocator, 2);
        list.remove(allocator, first);
        try expectElements(i32, &list, &.{ 1, 2 });
    }
    {
        var list: LinkedList(i32) = .empty;
        defer list.deinit(allocator);
        _ = try list.push(allocator, 0);
        const middle = try list.push(allocator, 1);
        _ = try list.push(allocator, 2);
        list.remove(allocator, middle);
        try expectElements(i32, &list, &.{ 0, 2 });
    }
    {
        var list: LinkedList(i32) = .empty;
        defer list.deinit(allocator);
        _ = try list.push(allocator, 0);
        _ = try list.push(allocator, 1);
        const last = try list.push(allocator, 2);
        list.remove(allocator, last);
        try expectElements(i32, &list, &.{ 0, 1 });
    }
    {
        var list: LinkedList(i32) = .empty;
        defer list.deinit(allocator);
        const only = try list.push(allocator, 42);
        list.remove(allocator, only);
        try expectElements(i32, &list, &.{});
    }
}

test "LinkedList: push string elements" {
    const allocator = std.testing.allocator;
    var list: LinkedList([]const u8) = .empty;
    defer list.deinit(allocator);
    _ = try list.push(allocator, "foo");
    _ = try list.push(allocator, "bar");
    _ = try list.push(allocator, "far");
    _ = try list.push(allocator, "boo");
    try expectElements([]const u8, &list, &.{ "foo", "bar", "far", "boo" });
}

test "LinkedList: unshift and iterate" {
    const allocator = std.testing.allocator;
    var list: LinkedList(i32) = .empty;
    defer list.deinit(allocator);
    _ = try list.unshift(allocator, 0);
    _ = try list.unshift(allocator, 1);
    _ = try list.unshift(allocator, 2);
    try expectElements(i32, &list, &.{ 2, 1, 0 });
}

test "LinkedList: unshift and remove" {
    const allocator = std.testing.allocator;
    {
        var list: LinkedList(i32) = .empty;
        defer list.deinit(allocator);
        const tail = try list.unshift(allocator, 0);
        _ = try list.unshift(allocator, 1);
        _ = try list.unshift(allocator, 2);
        list.remove(allocator, tail);
        try expectElements(i32, &list, &.{ 2, 1 });
    }
    {
        var list: LinkedList(i32) = .empty;
        defer list.deinit(allocator);
        _ = try list.unshift(allocator, 0);
        const middle = try list.unshift(allocator, 1);
        _ = try list.unshift(allocator, 2);
        list.remove(allocator, middle);
        try expectElements(i32, &list, &.{ 2, 0 });
    }
    {
        var list: LinkedList(i32) = .empty;
        defer list.deinit(allocator);
        _ = try list.unshift(allocator, 0);
        _ = try list.unshift(allocator, 1);
        const head = try list.unshift(allocator, 2);
        list.remove(allocator, head);
        try expectElements(i32, &list, &.{ 1, 0 });
    }
}

test "LinkedList: shift, pop, peek and reverse iteration" {
    const allocator = std.testing.allocator;
    var list: LinkedList([]const u8) = .empty;
    defer list.deinit(allocator);
    _ = try list.push(allocator, "a");
    _ = try list.push(allocator, "b");
    try expectElements([]const u8, &list, &.{ "a", "b" });
    try std.testing.expectEqualStrings("a", list.peekFirst().?);
    try std.testing.expectEqualStrings("b", list.peek().?);

    try std.testing.expectEqualStrings("a", list.shift(allocator).?);
    try expectElements([]const u8, &list, &.{"b"});

    _ = try list.unshift(allocator, "a");
    try expectElements([]const u8, &list, &.{ "a", "b" });

    var rev = list.reverseIterator();
    try std.testing.expectEqualStrings("b", rev.next().?);
    try std.testing.expectEqualStrings("a", rev.next().?);
    try std.testing.expect(rev.next() == null);

    try std.testing.expectEqualStrings("b", list.pop(allocator).?);
    try expectElements([]const u8, &list, &.{"a"});
}
