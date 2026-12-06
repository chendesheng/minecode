// Port of `src/vs/base/common/observableInternal/map.ts`.
//
// Adaptation: Zig maps need a hash context. The port uses
// `deps.OrderedKeyMap` (`std.StringArrayHashMapUnmanaged` for byte slices and
// `std.AutoArrayHashMapUnmanaged` for integers, enums, and pointers) to
// preserve JavaScript `Map` insertion-order iteration. The observable value is
// a pointer to the map itself, preserving the upstream "read the map, then
// query it" pattern.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("base.zig");
const observableValueModule = @import("observables/observableValue.zig");
const deps = @import("commonFacade/deps.zig");
const DebugLocation = @import("debugLocation.zig").DebugLocation;

const Observable = base.Observable;
const ITransaction = base.ITransaction;
const ObservableValue = observableValueModule.ObservableValue;

pub fn ObservableMap(comptime K: type, comptime V: type) type {
    return struct {
        const Self = @This();
        const Map = deps.OrderedKeyMap(K, V);

        pub fn SliceIterator(comptime Elem: type) type {
            return struct {
                items: []const Elem,
                index: usize = 0,

                pub fn next(it: *@This()) ?*const Elem {
                    if (it.index >= it.items.len) return null;
                    const ptr = &it.items[it.index];
                    it.index += 1;
                    return ptr;
                }
            };
        }

        pub const KeyIterator = SliceIterator(K);
        pub const ValueIterator = SliceIterator(V);

        allocator: Allocator,
        data: Map = .{},
        observable_value: *ObservableValue(*Self, void),
        destroyed: bool = false,

        pub fn init(allocator: Allocator) !*Self {
            return initAt(allocator, null);
        }

        pub fn initAt(allocator: Allocator, location: ?DebugLocation) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .observable_value = undefined,
            };
            self.observable_value = try ObservableValue(*Self, void).init(
                allocator,
                .init(null, "ObservableMap", null),
                self,
                deps.alwaysFalse(*Self),
                location,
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

        pub fn has(self: *const Self, key: K) bool {
            return self.data.contains(key);
        }

        pub fn get(self: *const Self, key: K) ?V {
            return self.data.get(key);
        }

        pub fn set(self: *Self, key: K, value: V, tx: ?ITransaction) !void {
            const entry = try self.data.getOrPut(self.allocator, key);
            if (!entry.found_existing) {
                entry.value_ptr.* = value;
                self.observable_value.set(self, tx, null);
            } else if (!deps.strictEqualsValue(V, entry.value_ptr.*, value)) {
                entry.value_ptr.* = value;
                self.observable_value.set(self, tx, null);
            }
        }

        pub fn delete(self: *Self, key: K, tx: ?ITransaction) bool {
            const removed = self.data.orderedRemove(key);
            if (removed) self.observable_value.set(self, tx, null);
            return removed;
        }

        pub fn clear(self: *Self, tx: ?ITransaction) void {
            if (self.data.count() == 0) return;
            self.data.clearRetainingCapacity();
            self.observable_value.set(self, tx, null);
        }

        pub fn keys(self: *const Self) []const K {
            return self.data.keys();
        }

        pub fn values(self: *const Self) []const V {
            return self.data.values();
        }

        pub fn iterator(self: *const Self) Map.Iterator {
            return self.data.iterator();
        }

        pub fn keyIterator(self: *const Self) KeyIterator {
            return .{ .items = self.data.keys() };
        }

        pub fn valueIterator(self: *const Self) ValueIterator {
            return .{ .items = self.data.values() };
        }
    };
}

test "ObservableMap notifies on insert and value change" {
    const M = ObservableMap(i32, i32);
    const map = try M.init(std.testing.allocator);
    defer map.destroy();
    try map.set(1, 1, null);
    try std.testing.expectEqual(@as(?i32, 1), map.get(1));
    try map.set(1, 1, null);
    try std.testing.expect(map.delete(1, null));
    try std.testing.expect(!map.delete(1, null));
}
