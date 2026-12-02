// Port of `src/vs/base/common/observableInternal/set.ts`.
//
// Adaptation: `std.AutoHashMapUnmanaged(T, void)` supplies the set; `T` must be
// compatible with the standard auto hash context. The observable value is a
// pointer to the set object.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("base.zig");
const observableValueModule = @import("observables/observableValue.zig");
const deps = @import("commonFacade/deps.zig");

const Observable = base.Observable;
const ITransaction = base.ITransaction;
const ObservableValue = observableValueModule.ObservableValue;

pub fn ObservableSet(comptime T: type) type {
    return struct {
        const Self = @This();
        const Set = std.AutoHashMapUnmanaged(T, void);

        allocator: Allocator,
        data: Set = .{},
        observable_value: *ObservableValue(*Self, void),
        destroyed: bool = false,

        pub fn init(allocator: Allocator) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .observable_value = undefined,
            };
            self.observable_value = try ObservableValue(*Self, void).init(
                allocator,
                .init(null, "ObservableSet", null),
                self,
                deps.alwaysFalse(*Self),
                null,
            );
            return self;
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.observable_value.destroy();
            self.data.deinit(self.allocator);
            self.allocator.destroy(self);
        }

        pub fn observable(self: *Self) Observable(*Self) {
            return self.observable_value.observable();
        }

        pub fn size(self: *const Self) usize {
            return self.data.count();
        }

        pub fn has(self: *const Self, value: T) bool {
            return self.data.contains(value);
        }

        pub fn add(self: *Self, value: T, tx: ?ITransaction) !void {
            const entry = try self.data.getOrPut(self.allocator, value);
            if (!entry.found_existing) {
                entry.value_ptr.* = {};
                self.observable_value.set(self, tx, null);
            }
        }

        pub fn delete(self: *Self, value: T, tx: ?ITransaction) bool {
            const removed = self.data.remove(value);
            if (removed) self.observable_value.set(self, tx, null);
            return removed;
        }

        pub fn clear(self: *Self, tx: ?ITransaction) void {
            if (self.data.count() == 0) return;
            self.data.clearRetainingCapacity();
            self.observable_value.set(self, tx, null);
        }

        pub fn keyIterator(self: *Self) Set.KeyIterator {
            return self.data.keyIterator();
        }
    };
}

test "ObservableSet inserts once" {
    const S = ObservableSet(i32);
    const set = try S.init(std.testing.allocator);
    defer set.destroy();
    try set.add(1, null);
    try set.add(1, null);
    try std.testing.expectEqual(@as(usize, 1), set.size());
    try std.testing.expect(set.delete(1, null));
}
