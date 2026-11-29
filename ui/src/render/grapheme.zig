//! Interned UTF-8 grapheme clusters for cells.
//!
//! A terminal cell can contain more than one Unicode scalar value: combining
//! marks, emoji ZWJ sequences, and variation selectors all render in one cell.
//! `CellGrid` keeps the first codepoint in its `cluster` plane for the existing
//! single-codepoint paths, and a separate `grapheme` plane holds an interned
//! UTF-8 id for the full cluster. Keeping the bytes interned means the frame
//! diff can compare ids while the ANSI writer and debug helpers can recover the
//! exact text.
//!
//! All interned UTF-8 bytes live in a single packed byte pool indexed by
//! `(offset, len)` rather than one heap allocation per grapheme, eliminating
//! thousands of tiny allocations for kitty image placeholder grids.
//!
//! The table is shared by the two buffers of a `Frame`, exactly like
//! `cell_border.Table`. Grids that own their own table (editor surfaces, tests)
//! remain self-contained; `CellGrid.blit` remaps ids between tables.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Table = struct {
    const Span = struct {
        offset: u32,
        len: u32,
    };

    const MapContext = struct {
        bytes: []const u8,
        entries: []const Span,

        pub fn hash(self: MapContext, id: u32) u64 {
            const span = self.entries[id - 1];
            return std.hash.Wyhash.hash(0, self.bytes[span.offset .. span.offset + span.len]);
        }

        pub fn eql(self: MapContext, a: u32, b: u32) bool {
            if (a == b) return true;
            const sa = self.entries[a - 1];
            const sb = self.entries[b - 1];
            return std.mem.eql(u8, self.bytes[sa.offset .. sa.offset + sa.len], self.bytes[sb.offset .. sb.offset + sb.len]);
        }
    };

    const SliceAdapter = struct {
        bytes: []const u8,
        entries: []const Span,

        pub fn hash(_: SliceAdapter, key: []const u8) u64 {
            return std.hash.Wyhash.hash(0, key);
        }

        pub fn eql(self: SliceAdapter, key: []const u8, id: u32) bool {
            const span = self.entries[id - 1];
            return std.mem.eql(u8, key, self.bytes[span.offset .. span.offset + span.len]);
        }
    };

    allocator: Allocator,
    bytes: std.ArrayListUnmanaged(u8) = .empty,
    entries: std.ArrayListUnmanaged(Span) = .empty,
    map: std.HashMapUnmanaged(u32, void, MapContext, std.hash_map.default_max_load_percentage) = .empty,

    pub fn init(allocator: Allocator) !Table {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Table) void {
        self.map.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.bytes.deinit(self.allocator);
        self.* = undefined;
    }

    /// Interns `text`, returning a non-zero id. Empty text is the null id 0.
    pub fn intern(self: *Table, text: []const u8) Allocator.Error!u32 {
        if (text.len == 0) return 0;
        const adapter = SliceAdapter{ .bytes = self.bytes.items, .entries = self.entries.items };
        if (self.map.getKeyAdapted(text, adapter)) |id| return id;

        const offset: u32 = @intCast(self.bytes.items.len);
        const len: u32 = @intCast(text.len);
        try self.bytes.appendSlice(self.allocator, text);
        errdefer self.bytes.shrinkRetainingCapacity(offset);
        try self.entries.append(self.allocator, .{ .offset = offset, .len = len });
        errdefer _ = self.entries.pop();

        const id: u32 = @intCast(self.entries.items.len);
        const ctx = MapContext{ .bytes = self.bytes.items, .entries = self.entries.items };
        try self.map.putContext(self.allocator, id, {}, ctx);
        return id;
    }

    pub fn get(self: *const Table, id: u32) []const u8 {
        if (id == 0 or id > self.entries.items.len) return "";
        const span = self.entries.items[id - 1];
        return self.bytes.items[span.offset .. span.offset + span.len];
    }

    pub fn eql(a: *const Table, b: *const Table, a_id: u32, b_id: u32) bool {
        if (a_id == 0 and b_id == 0) return true;
        if (a == b) return a_id == b_id;
        if (a_id == 0 or b_id == 0) return false;
        return std.mem.eql(u8, a.get(a_id), b.get(b_id));
    }

    /// Returns the destination id for a source id, interning the bytes when the
    /// tables differ.
    pub fn remap(dest: *Table, source: *const Table, id: u32) Allocator.Error!u32 {
        if (id == 0) return 0;
        if (dest == source) return id;
        return dest.intern(source.get(id));
    }
};
