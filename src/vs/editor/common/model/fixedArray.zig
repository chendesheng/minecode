// Port of `src/vs/editor/common/model/fixedArray.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;

// An array that avoids being sparse by always
// filling up unused indices with a default value.
pub fn FixedArray(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        _store: std.ArrayList(T),
        _default: T,

        pub fn init(allocator: Allocator, default: T) Self {
            return Self{ .allocator = allocator, ._store = .empty, ._default = default };
        }

        pub fn deinit(self: *Self) void {
            self._store.deinit(self.allocator);
        }

        pub fn get(self: *const Self, index: usize) T {
            if (index < self._store.items.len) {
                return self._store.items[index];
            }
            return self._default;
        }

        pub fn set(self: *Self, index: usize, value: T) !void {
            if (index >= self._store.items.len) {
                const old_len = self._store.items.len;
                try self._store.resize(self.allocator, index + 1);
                @memset(self._store.items[old_len..index], self._default);
            }
            self._store.items[index] = value;
        }

        pub fn replace(self: *Self, index: usize, oldLength: usize, newLength: usize) !void {
            if (index >= self._store.items.len) {
                return;
            }

            if (oldLength == 0) {
                try self.insert(index, newLength);
                return;
            } else if (newLength == 0) {
                try self.delete(index, oldLength);
                return;
            }

            // JavaScript's `slice(index + oldLength)` clamps to the store
            // length, so a replacement range that extends past the currently
            // materialized part only removes the remaining entries.
            const materializedOldLength = @min(oldLength, self._store.items.len - index);
            if (materializedOldLength < newLength) {
                _ = try self._store.addManyAt(self.allocator, index + materializedOldLength, newLength - materializedOldLength);
            } else if (materializedOldLength > newLength) {
                try self.delete(index + newLength, materializedOldLength - newLength);
            }

            for (0..newLength) |i| {
                self._store.items[index + i] = self._default;
            }
        }

        pub fn delete(self: *Self, deleteIndex: usize, deleteCount: usize) !void {
            if (deleteCount == 0 or deleteIndex >= self._store.items.len) {
                return;
            }
            const cnt = @min(deleteCount, self._store.items.len - deleteIndex);
            try self._store.replaceRange(self.allocator, deleteIndex, cnt, &[_]T{});
        }

        pub fn insert(self: *Self, insertIndex: usize, insertCount: usize) !void {
            if (insertCount == 0 or insertIndex >= self._store.items.len) {
                return;
            }

            _ = try self._store.addManyAt(self.allocator, insertIndex, insertCount);
            for (0..insertCount) |i| {
                self._store.items[insertIndex + i] = self._default;
            }
        }

        pub fn items(self: *const Self) []const T {
            return self._store.items;
        }
    };
}

test "FixedArray.set" {
    var ones = FixedArray(i32).init(std.testing.allocator, 1);
    defer ones.deinit();
    try ones.set(0, 100);
    try std.testing.expectEqualSlices(i32, &[_]i32{100}, ones.items());
    try ones.set(1, 100);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 100, 100 }, ones.items());
    try ones.set(10, 100);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 100, 100, 1, 1, 1, 1, 1, 1, 1, 1, 100 }, ones.items());
}

test "FixedArray.delete" {
    var ones = FixedArray(i32).init(std.testing.allocator, 1);
    defer ones.deinit();
    try ones.set(5, 100);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 1, 1, 1, 1, 1, 100 }, ones.items());
    try ones.delete(0, 3);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 1, 1, 100 }, ones.items());
    try ones.delete(0, 100);
    try std.testing.expectEqualSlices(i32, &[_]i32{}, ones.items());
}

test "FixedArray.insert" {
    var ones = FixedArray(i32).init(std.testing.allocator, 1);
    defer ones.deinit();
    try ones.set(0, 0);
    try ones.insert(2, 3);
    try std.testing.expectEqualSlices(i32, &[_]i32{0}, ones.items());
    try ones.insert(0, 4);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 1, 1, 1, 1, 0 }, ones.items());
}

test "FixedArray.replace" {
    var ones = FixedArray(i32).init(std.testing.allocator, 1);
    defer ones.deinit();
    try ones.set(0, 0);
    try ones.replace(0, 1, 3);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 1, 1, 1 }, ones.items());
    try ones.replace(0, 2, 1);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 1, 1 }, ones.items());

    try ones.set(0, 100);
    try std.testing.expectEqual(100, ones.get(0));
    try ones.replace(0, 2, 2);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 1, 1 }, ones.items());

    // Upstream clamps a replacement that runs past the materialized part.
    var clamped = FixedArray(i32).init(std.testing.allocator, 1);
    defer clamped.deinit();
    try clamped.set(4, 0);
    try clamped.replace(3, 4, 4);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 1, 1, 1, 1, 1, 1, 1 }, clamped.items());
}
