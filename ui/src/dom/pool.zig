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

pub const page_size: usize = 4096;
pub const page_align: std.mem.Alignment = .fromByteUnits(page_size);

/// Header stamped at the start of every 4 KB slab page so any node pointer can
/// recover its owning `Document` in O(1) via pointer masking (`ptr & ~4095`),
/// removing the 8-byte `document` pointer from every node.
pub const SlabPageHeader = struct {
    owner: *anyopaque,
};

/// Pointer-stable 4 KB page-aligned slab pool with an intrusive freelist and
/// per-page owner header. Chunks grow 1, 1, 2, 4, ..., `max_chunk_pages` pages
/// to keep small documents compact while amortizing OS allocations on large trees.
pub fn PageSlabPool(
    comptime T: type,
    comptime max_chunk_pages: usize,
    comptime getNext: fn (*T) ?*T,
    comptime setNext: fn (*T, ?*T) void,
) type {
    const items_offset = std.mem.alignForward(usize, @sizeOf(SlabPageHeader), @alignOf(T));
    const items_per_page_val = (page_size - items_offset) / @sizeOf(T);
    comptime {
        std.debug.assert(max_chunk_pages >= 1);
        std.debug.assert(items_per_page_val > 0);
    }

    return struct {
        const Self = @This();

        pub const items_per_page = items_per_page_val;

        pub const Chunk = struct {
            bytes: []align(page_size) u8,
            pages: usize,
            used_pages: usize = 0,
            page_used: usize = 0,

            pub fn pageItems(self: Chunk, page_idx: usize) *[items_per_page]T {
                const base = self.bytes.ptr + page_idx * page_size + items_offset;
                return @ptrCast(@alignCast(base));
            }
        };

        chunks: std.ArrayListUnmanaged(Chunk) = .empty,
        chunk_index: usize = 0,
        free_head: ?*T = null,

        pub inline fn ownerOf(ptr: *const anyopaque) *anyopaque {
            const addr = @intFromPtr(ptr) & ~@as(usize, page_size - 1);
            const header: *const SlabPageHeader = @ptrFromInt(addr);
            return header.owner;
        }

        pub fn create(self: *Self, allocator: std.mem.Allocator, owner: *anyopaque) !*T {
            if (self.free_head) |head| {
                self.free_head = getNext(head);
                return head;
            }
            while (self.chunk_index < self.chunks.items.len) {
                const chunk = &self.chunks.items[self.chunk_index];
                if (chunk.page_used < items_per_page) {
                    const idx = chunk.page_used;
                    chunk.page_used += 1;
                    return &chunk.pageItems(chunk.used_pages)[idx];
                }
                if (chunk.used_pages + 1 < chunk.pages) {
                    chunk.used_pages += 1;
                    chunk.page_used = 1;
                    return &chunk.pageItems(chunk.used_pages)[0];
                }
                self.chunk_index += 1;
            }
            const next_pages: usize = switch (self.chunks.items.len) {
                0, 1 => 1,
                else => @min(self.chunks.items[self.chunks.items.len - 1].pages * 2, max_chunk_pages),
            };
            try self.chunks.ensureUnusedCapacity(allocator, 1);
            const bytes = try allocator.alignedAlloc(u8, page_align, next_pages * page_size);
            for (0..next_pages) |p| {
                const header: *SlabPageHeader = @ptrCast(@alignCast(bytes.ptr + p * page_size));
                header.* = .{ .owner = owner };
            }
            const chunk = Chunk{
                .bytes = bytes,
                .pages = next_pages,
                .used_pages = 0,
                .page_used = 1,
            };
            self.chunks.appendAssumeCapacity(chunk);
            self.chunk_index = self.chunks.items.len - 1;
            return &chunk.pageItems(0)[0];
        }

        pub fn destroy(self: *Self, ptr: *T) void {
            setNext(ptr, self.free_head);
            self.free_head = ptr;
        }

        pub fn resetRetainingCapacity(self: *Self, allocator: std.mem.Allocator, max_retain_bytes: usize) void {
            var retained_bytes: usize = 0;
            var keep_count: usize = 0;
            for (self.chunks.items, 0..) |*chunk, i| {
                const chunk_bytes = chunk.bytes.len;
                if (i == 0 or retained_bytes + chunk_bytes <= max_retain_bytes) {
                    chunk.used_pages = 0;
                    chunk.page_used = 0;
                    retained_bytes += chunk_bytes;
                    keep_count += 1;
                } else {
                    allocator.free(chunk.bytes);
                }
            }
            self.chunks.items.len = keep_count;
            self.chunk_index = 0;
            self.free_head = null;
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            for (self.chunks.items) |chunk| allocator.free(chunk.bytes);
            self.chunks.deinit(allocator);
            self.* = .{};
        }
    };
}
