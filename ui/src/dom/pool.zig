//! Contiguous pointer-stable slab pools for DOM nodes, styles, rare data,
//! and small/medium owned strings.

const std = @import("std");

/// Pointer-stable slab pool for plain value types (`Style`, fixed byte
/// buckets). Freed slots are recycled through an intrusive freelist without
/// touching the backing allocator.
pub fn SlabPool(comptime T: type, comptime initial_cap: usize, comptime max_slab_cap: usize) type {
    comptime {
        std.debug.assert(initial_cap > 0);
        std.debug.assert(max_slab_cap >= initial_cap);
        std.debug.assert(@sizeOf(T) >= @sizeOf(?*anyopaque));
    }

    return struct {
        const Self = @This();

        pub const Slot = union {
            value: T,
            next_free: ?*Slot,
        };

        pub const Slab = struct {
            slots: []Slot,
            used: usize = 0,
        };

        slabs: std.ArrayListUnmanaged(Slab) = .empty,
        slab_index: usize = 0,
        free_head: ?*Slot = null,

        pub fn create(self: *Self, allocator: std.mem.Allocator) !*T {
            if (self.free_head) |slot| {
                self.free_head = slot.next_free;
                slot.* = .{ .value = undefined };
                return &slot.value;
            }
            while (self.slab_index < self.slabs.items.len) {
                const slab = &self.slabs.items[self.slab_index];
                if (slab.used < slab.slots.len) {
                    const idx = slab.used;
                    slab.used += 1;
                    slab.slots[idx] = .{ .value = undefined };
                    return &slab.slots[idx].value;
                }
                self.slab_index += 1;
            }
            const cap = if (self.slabs.items.len == 0)
                initial_cap
            else
                @min(self.slabs.items[self.slabs.items.len - 1].slots.len * 2, max_slab_cap);
            try self.slabs.ensureUnusedCapacity(allocator, 1);
            const slots = try allocator.alloc(Slot, cap);
            self.slabs.appendAssumeCapacity(.{ .slots = slots, .used = 1 });
            self.slab_index = self.slabs.items.len - 1;
            slots[0] = .{ .value = undefined };
            return &slots[0].value;
        }

        pub fn destroy(self: *Self, ptr: *T) void {
            const slot: *Slot = @ptrCast(@alignCast(ptr));
            slot.* = .{ .next_free = self.free_head };
            self.free_head = slot;
        }

        pub fn resetRetainingCapacity(self: *Self, allocator: std.mem.Allocator, max_retain_bytes: usize) void {
            var retained_bytes: usize = 0;
            var keep_count: usize = 0;
            for (self.slabs.items, 0..) |*slab, i| {
                const slab_bytes = slab.slots.len * @sizeOf(Slot);
                if (i == 0 or retained_bytes + slab_bytes <= max_retain_bytes) {
                    slab.used = 0;
                    retained_bytes += slab_bytes;
                    keep_count += 1;
                } else {
                    allocator.free(slab.slots);
                }
            }
            self.slabs.items.len = keep_count;
            self.slab_index = 0;
            self.free_head = null;
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            for (self.slabs.items) |slab| allocator.free(slab.slots);
            self.slabs.deinit(allocator);
            self.* = .{};
        }
    };
}

/// Pointer-stable slab pool for structs with an explicit intrusive freelist
/// link, allowing safe iteration over `slab.items[0..slab.used]` during
/// document reset or teardown without union-aliasing hazards.
pub fn IntrusiveSlabPool(
    comptime T: type,
    comptime initial_cap: usize,
    comptime max_slab_cap: usize,
    comptime getNext: fn (*T) ?*T,
    comptime setNext: fn (*T, ?*T) void,
) type {
    comptime {
        std.debug.assert(initial_cap > 0);
        std.debug.assert(max_slab_cap >= initial_cap);
    }

    return struct {
        const Self = @This();

        pub const Slab = struct {
            items: []T,
            used: usize = 0,
        };

        slabs: std.ArrayListUnmanaged(Slab) = .empty,
        slab_index: usize = 0,
        free_head: ?*T = null,

        pub fn create(self: *Self, allocator: std.mem.Allocator) !*T {
            if (self.free_head) |head| {
                self.free_head = getNext(head);
                return head;
            }
            while (self.slab_index < self.slabs.items.len) {
                const slab = &self.slabs.items[self.slab_index];
                if (slab.used < slab.items.len) {
                    const idx = slab.used;
                    slab.used += 1;
                    return &slab.items[idx];
                }
                self.slab_index += 1;
            }
            const cap = if (self.slabs.items.len == 0)
                initial_cap
            else
                @min(self.slabs.items[self.slabs.items.len - 1].items.len * 2, max_slab_cap);
            try self.slabs.ensureUnusedCapacity(allocator, 1);
            const items = try allocator.alloc(T, cap);
            self.slabs.appendAssumeCapacity(.{ .items = items, .used = 1 });
            self.slab_index = self.slabs.items.len - 1;
            return &items[0];
        }

        pub fn createInit(self: *Self, allocator: std.mem.Allocator, default_value: T) !*T {
            if (self.free_head) |head| {
                self.free_head = getNext(head);
                setNext(head, null);
                return head;
            }
            while (self.slab_index < self.slabs.items.len) {
                const slab = &self.slabs.items[self.slab_index];
                if (slab.used < slab.items.len) {
                    const idx = slab.used;
                    slab.used += 1;
                    slab.items[idx] = default_value;
                    return &slab.items[idx];
                }
                self.slab_index += 1;
            }
            const cap = if (self.slabs.items.len == 0)
                initial_cap
            else
                @min(self.slabs.items[self.slabs.items.len - 1].items.len * 2, max_slab_cap);
            try self.slabs.ensureUnusedCapacity(allocator, 1);
            const items = try allocator.alloc(T, cap);
            items[0] = default_value;
            self.slabs.appendAssumeCapacity(.{ .items = items, .used = 1 });
            self.slab_index = self.slabs.items.len - 1;
            return &items[0];
        }

        pub fn destroy(self: *Self, ptr: *T) void {
            setNext(ptr, self.free_head);
            self.free_head = ptr;
        }

        pub fn resetRetainingCapacity(self: *Self, allocator: std.mem.Allocator, max_retain_bytes: usize) void {
            var retained_bytes: usize = 0;
            var keep_count: usize = 0;
            for (self.slabs.items, 0..) |*slab, i| {
                const slab_bytes = slab.items.len * @sizeOf(T);
                if (i == 0 or retained_bytes + slab_bytes <= max_retain_bytes) {
                    slab.used = 0;
                    retained_bytes += slab_bytes;
                    keep_count += 1;
                } else {
                    allocator.free(slab.items);
                }
            }
            self.slabs.items.len = keep_count;
            self.slab_index = 0;
            self.free_head = null;
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            for (self.slabs.items) |slab| allocator.free(slab.items);
            self.slabs.deinit(allocator);
            self.* = .{};
        }
    };
}
