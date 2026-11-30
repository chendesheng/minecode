const std = @import("std");

pub fn ArrayQueue(comptime T: type) type {
    return struct {
        const Self = @This();
        remaining: []const T,

        // Constructs a queue that is backed by the given array. Runtime is O(1).
        pub fn init(items: []const T) Self {
            return .{ .remaining = items };
        }

        pub fn length(self: *const Self) usize {
            return self.remaining.len;
        }

        // Consumes elements from the beginning of the queue as long as the predicate returns true.
        // If no elements were consumed, `null` is returned. Has a runtime of O(result.length).
        pub fn takeWhile(self: *Self, comptime C: type, context: C, predicate: (fn (context: C, value: T) bool)) ?[]const T {
            var count: usize = 0;
            while (count < self.remaining.len and predicate(context, self.remaining[count])) count += 1;
            return if (count == 0) null else self.takeCount(count);
        }

        // Consumes elements from the end of the queue as long as the predicate returns true.
        // If no elements were consumed, `null` is returned.
        // The result has the same order as the underlying array!
        pub fn takeFromEndWhile(self: *Self, comptime C: type, context: C, predicate: (fn (context: C, value: T) bool)) ?[]const T {
            var start = self.remaining.len;
            while (start > 0 and predicate(context, self.remaining[start - 1])) start -= 1;
            if (start == self.remaining.len) return null;
            const result = self.remaining[start..];
            self.remaining = self.remaining[0..start];
            return result;
        }

        pub fn peek(self: *const Self) ?T {
            if (self.length() == 0) {
                return null;
            }
            return self.remaining[0];
        }

        pub fn peekLast(self: *const Self) ?T {
            if (self.length() == 0) {
                return null;
            }
            return self.remaining[self.remaining.len - 1];
        }

        pub fn dequeue(self: *Self) ?T {
            if (self.length() == 0) {
                return null;
            }
            const result = self.remaining[0];
            self.remaining = self.remaining[1..];
            return result;
        }

        pub fn removeLast(self: *Self) ?T {
            if (self.length() == 0) {
                return null;
            }
            const result = self.remaining[self.remaining.len - 1];
            self.remaining = self.remaining[0 .. self.remaining.len - 1];
            return result;
        }

        pub fn takeCount(self: *Self, count: usize) []const T {
            const result = self.remaining[0..count];
            self.remaining = self.remaining[count..];
            return result;
        }
    };
}

/// Calls `callback` for every element, passing the previous and next element
/// (undefined at the boundaries).
pub fn forEachWithNeighbors(
    comptime T: type,
    array: []const T,
    context: anytype,
    callback: fn (@TypeOf(context), ?T, T, ?T) void,
) void {
    for (array, 0..) |current, i| {
        const previous: ?T = if (i > 0) array[i - 1] else null;
        const next: ?T = if (i + 1 < array.len) array[i + 1] else null;
        callback(context, previous, current, next);
    }
}

test "ArrayQueue.length" {
    var queue = ArrayQueue(i32).init(&[_]i32{ 1, 2, 3, 4, 5 });
    try std.testing.expectEqual(5, queue.length());
    _ = queue.removeLast();
    try std.testing.expectEqual(4, queue.length());
    _ = queue.dequeue();
    try std.testing.expectEqual(3, queue.length());
}

test "ArrayQueue.takeWhile" {
    var queue = ArrayQueue(i32).init(&[_]i32{ 1, 2, 3, 4, 5 });
    try std.testing.expectEqualSlices(i32, &[_]i32{ 1, 2 }, queue.takeWhile(i32, 3, struct {
        fn predicate(ctx: i32, value: i32) bool {
            return value < ctx;
        }
    }.predicate).?);
}

test "ArrayQueue.takeWhile empty" {
    var queue = ArrayQueue(i32).init(&[_]i32{});
    try std.testing.expectEqual(null, queue.takeWhile(i32, 3, struct {
        fn predicate(ctx: i32, value: i32) bool {
            return value > ctx;
        }
    }.predicate));
    try std.testing.expectEqual(0, queue.length());
}

test "ArrayQueue.takeFromEndWhile" {
    var queue = ArrayQueue(i32).init(&[_]i32{ 1, 2, 3, 4, 5 });
    try std.testing.expectEqualSlices(i32, &[_]i32{ 4, 5 }, queue.takeFromEndWhile(i32, 3, struct {
        fn predicate(ctx: i32, value: i32) bool {
            return value > ctx;
        }
    }.predicate).?);
}
test "ArrayQueue.takeFromEndWhile empty" {
    var queue = ArrayQueue(i32).init(&[_]i32{});
    try std.testing.expectEqual(null, queue.takeFromEndWhile(i32, 3, struct {
        fn predicate(ctx: i32, value: i32) bool {
            return value > ctx;
        }
    }.predicate));
    try std.testing.expectEqual(0, queue.length());
}

test "ArrayQueue.takeCount" {
    var queue = ArrayQueue(i32).init(&[_]i32{ 1, 2, 3, 4, 5 });
    try std.testing.expectEqualSlices(i32, &[_]i32{ 1, 2, 3 }, queue.takeCount(3));
}

test "ArrayQueue scans only the elements remaining between its ends" {
    const accept = struct {
        fn all(_: void, _: i32) bool {
            return true;
        }
    }.all;
    const items = [_]i32{ 1, 2, 3 };
    var front = ArrayQueue(i32).init(&items);
    _ = front.removeLast();
    try std.testing.expectEqualSlices(i32, &.{ 1, 2 }, front.takeWhile(void, {}, accept).?);
    try std.testing.expectEqual(0, front.length());
    var back = ArrayQueue(i32).init(&items);
    _ = back.dequeue();
    try std.testing.expectEqualSlices(i32, &.{ 2, 3 }, back.takeFromEndWhile(void, {}, accept).?);
    try std.testing.expectEqual(0, back.length());
}

test "ArrayQueue.removeLast" {
    var queue = ArrayQueue(i32).init(&[_]i32{1});
    try std.testing.expectEqual(1, queue.removeLast().?);
    try std.testing.expectEqual(null, queue.removeLast());
}

test "ArrayQueue.dequeue" {
    var queue = ArrayQueue(i32).init(&[_]i32{ 1, 2 });
    try std.testing.expectEqual(1, queue.dequeue().?);
    try std.testing.expectEqual(2, queue.dequeue().?);
    try std.testing.expectEqual(null, queue.dequeue());
}

test "ArrayQueue.peek" {
    var queue = ArrayQueue(i32).init(&[_]i32{ 1, 2 });
    try std.testing.expectEqual(1, queue.peek().?);
    try std.testing.expectEqual(1, queue.peek().?);
}

test "ArrayQueue.peek empty" {
    var queue = ArrayQueue(i32).init(&[_]i32{});
    try std.testing.expectEqual(null, queue.peek());
}

test "ArrayQueue.peekLast" {
    var queue = ArrayQueue(i32).init(&[_]i32{ 1, 2 });
    try std.testing.expectEqual(2, queue.peekLast().?);
    try std.testing.expectEqual(2, queue.peekLast().?);
}

test "ArrayQueue.peekLast empty" {
    var queue = ArrayQueue(i32).init(&[_]i32{});
    try std.testing.expectEqual(null, queue.peekLast());
}

pub const BinarySearchResult = struct { index: usize, found: bool };

/// Returns the matching index or the insertion point in the ordered sequence.
pub fn binarySearch2(length: usize, context: anytype, compareToKey: fn (@TypeOf(context), usize) std.math.Order) BinarySearchResult {
    var low: usize = 0;
    var high = length;

    while (low < high) {
        // Use the lower middle of the nonempty range, as upstream does for ties.
        const mid = low + (high - low - 1) / 2;
        switch (compareToKey(context, mid)) {
            .lt => low = mid + 1,
            .gt => high = mid,
            .eq => return .{ .index = mid, .found = true },
        }
    }
    return .{ .index = low, .found = false };
}

test "binarySearch2" {
    const items = [_]usize{ 1, 3, 5, 7 };
    const Ctx = struct {
        items: []const usize,
        key: usize,

        fn compare(ctx: @This(), index: usize) std.math.Order {
            return std.math.order(ctx.items[index], ctx.key);
        }
    };

    try std.testing.expectEqual(BinarySearchResult{ .index = 1, .found = true }, binarySearch2(items.len, Ctx{ .items = &items, .key = 3 }, Ctx.compare));
    try std.testing.expectEqual(BinarySearchResult{ .index = 2, .found = false }, binarySearch2(items.len, Ctx{ .items = &items, .key = 4 }, Ctx.compare));
    try std.testing.expectEqual(BinarySearchResult{ .index = 0, .found = false }, binarySearch2(0, Ctx{ .items = &.{}, .key = 0 }, Ctx.compare));
    const duplicates = [_]usize{ 3, 3, 3, 3 };
    try std.testing.expectEqual(BinarySearchResult{ .index = 1, .found = true }, binarySearch2(duplicates.len, Ctx{ .items = &duplicates, .key = 3 }, Ctx.compare));
    const before_key = struct {
        fn compare(_: void, _: usize) std.math.Order {
            return .lt;
        }
    }.compare;
    try std.testing.expectEqual(BinarySearchResult{ .index = std.math.maxInt(usize), .found = false }, binarySearch2(std.math.maxInt(usize), {}, before_key));
}
