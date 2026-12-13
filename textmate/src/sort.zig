//! Type-erased in-place sorting shared across Minecode layers.
//!
//! Zig's `std.mem.sort` instantiates `std.sort.block` (~1,075 LOC of nested
//! loops) for every `(T, Context, lessThan)` triple, and `std.mem.sortUnstable`
//! instantiates `std.sort.pdq` per triple. Across ~180+ call sites that
//! generates >3,000 LLVM functions (~500K IR instructions, ~2 MiB of machine
//! code, and >20% of ReleaseFast LLVM optimization time).
//!
//! This module compiles one non-generic stable in-place merge sort and one
//! non-generic unstable PDQ sort over byte strides + a type-erased comparator
//! thunk. Hot, benchmarked inner loops can continue using `std.mem.sort` /
//! `std.mem.sortUnstable` directly.

const std = @import("std");

const RawLessThan = *const fn (ctx: *const anyopaque, a: *const anyopaque, b: *const anyopaque) bool;

const RawContext = struct {
    base: [*]u8,
    elem_size: usize,
    ctx: *const anyopaque,
    less_than: RawLessThan,

    inline fn ptrAt(self: RawContext, index: usize) [*]u8 {
        return self.base + index * self.elem_size;
    }

    pub inline fn lessThan(self: RawContext, a: usize, b: usize) bool {
        return self.less_than(self.ctx, @ptrCast(self.ptrAt(a)), @ptrCast(self.ptrAt(b)));
    }

    pub fn swap(self: RawContext, a: usize, b: usize) void {
        if (a == b) return;
        const pa = self.ptrAt(a);
        const pb = self.ptrAt(b);
        const n = self.elem_size;
        switch (n) {
            1 => {
                const tmp = pa[0];
                pa[0] = pb[0];
                pb[0] = tmp;
            },
            2 => swapFixed(2, pa, pb),
            4 => swapFixed(4, pa, pb),
            8 => swapFixed(8, pa, pb),
            16 => swapFixed(16, pa, pb),
            24 => swapFixed(24, pa, pb),
            32 => swapFixed(32, pa, pb),
            else => {
                var buf: [64]u8 = undefined;
                var off: usize = 0;
                while (off < n) {
                    const chunk = @min(buf.len, n - off);
                    @memcpy(buf[0..chunk], pa[off..][0..chunk]);
                    @memcpy(pa[off..][0..chunk], pb[off..][0..chunk]);
                    @memcpy(pb[off..][0..chunk], buf[0..chunk]);
                    off += chunk;
                }
            },
        }
    }
};

inline fn swapFixed(comptime N: usize, a: [*]u8, b: [*]u8) void {
    var tmp: [N]u8 = undefined;
    @memcpy(&tmp, a[0..N]);
    @memcpy(a[0..N], b[0..N]);
    @memcpy(b[0..N], &tmp);
}

fn reverseRange(raw: RawContext, start: usize, end: usize) void {
    if (end <= start + 1) return;
    var lo = start;
    var hi = end - 1;
    while (lo < hi) {
        raw.swap(lo, hi);
        lo += 1;
        hi -= 1;
    }
}

/// Rotates `[first..last)` so `middle` moves to `first`.
fn rotateRange(raw: RawContext, first: usize, middle: usize, last: usize) void {
    if (first == middle or middle == last) return;
    reverseRange(raw, first, middle);
    reverseRange(raw, middle, last);
    reverseRange(raw, first, last);
}

/// Smallest index `i` in `[lo..hi)` such that `!lessThan(i, pivot)`.
fn lowerBound(raw: RawContext, lo_in: usize, hi_in: usize, pivot: usize) usize {
    var lo = lo_in;
    var hi = hi_in;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (raw.lessThan(mid, pivot)) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

/// Smallest index `i` in `[lo..hi)` such that `lessThan(pivot, i)`.
fn upperBound(raw: RawContext, lo_in: usize, hi_in: usize, pivot: usize) usize {
    var lo = lo_in;
    var hi = hi_in;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (!raw.lessThan(pivot, mid)) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

/// Stable in-place merge of sorted runs `[first..middle)` and `[middle..last)`.
fn mergeInPlace(raw: RawContext, first: usize, middle: usize, last: usize) void {
    const len1 = middle - first;
    const len2 = last - middle;
    if (len1 == 0 or len2 == 0) return;
    if (!raw.lessThan(middle, middle - 1)) return;
    if (len1 + len2 == 2) {
        if (raw.lessThan(middle, first)) raw.swap(first, middle);
        return;
    }

    var first_cut: usize = undefined;
    var second_cut: usize = undefined;
    if (len1 > len2) {
        first_cut = first + len1 / 2;
        second_cut = lowerBound(raw, middle, last, first_cut);
    } else {
        second_cut = middle + len2 / 2;
        first_cut = upperBound(raw, first, middle, second_cut);
    }

    const new_middle = first_cut + (second_cut - middle);
    rotateRange(raw, first_cut, middle, second_cut);
    mergeInPlace(raw, first, first_cut, new_middle);
    mergeInPlace(raw, new_middle, second_cut, last);
}

fn stableMergeSort(raw: RawContext, lo: usize, hi: usize) void {
    const len = hi - lo;
    if (len <= 24) {
        std.sort.insertionContext(lo, hi, raw);
        return;
    }
    const mid = lo + len / 2;
    stableMergeSort(raw, lo, mid);
    stableMergeSort(raw, mid, hi);
    mergeInPlace(raw, lo, mid, hi);
}

noinline fn sortStableRaw(len: usize, raw: RawContext) void {
    stableMergeSort(raw, 0, len);
}

noinline fn sortUnstableRaw(len: usize, raw: RawContext) void {
    std.sort.pdqContext(0, len, raw);
}

/// Stable in-place sort backed by a single compiled non-generic merge sort.
/// Drop-in replacement for `std.mem.sort` at non-hot call sites.
pub fn stable(
    comptime T: type,
    items: []T,
    context: anytype,
    comptime lessThanFn: fn (@TypeOf(context), lhs: T, rhs: T) bool,
) void {
    if (items.len < 2 or @sizeOf(T) == 0) return;
    const Ctx = @TypeOf(context);
    const Thunk = struct {
        fn less(raw_ctx: *const anyopaque, a: *const anyopaque, b: *const anyopaque) bool {
            const c: Ctx = if (@sizeOf(Ctx) == 0) undefined else @as(*const Ctx, @ptrCast(@alignCast(raw_ctx))).*;
            const lhs: *const T = @ptrCast(@alignCast(a));
            const rhs: *const T = @ptrCast(@alignCast(b));
            return lessThanFn(c, lhs.*, rhs.*);
        }
    };
    var ctx_val = context;
    const ctx_ptr: *const anyopaque = if (@sizeOf(Ctx) == 0) @ptrCast(&Thunk.less) else @ptrCast(&ctx_val);
    sortStableRaw(items.len, .{
        .base = @ptrCast(items.ptr),
        .elem_size = @sizeOf(T),
        .ctx = ctx_ptr,
        .less_than = &Thunk.less,
    });
}

/// Unstable O(n log n) in-place sort backed by a single compiled PDQ sort.
/// Drop-in replacement for `std.mem.sortUnstable` at non-hot call sites.
pub fn unstable(
    comptime T: type,
    items: []T,
    context: anytype,
    comptime lessThanFn: fn (@TypeOf(context), lhs: T, rhs: T) bool,
) void {
    if (items.len < 2 or @sizeOf(T) == 0) return;
    const Ctx = @TypeOf(context);
    const Thunk = struct {
        fn less(raw_ctx: *const anyopaque, a: *const anyopaque, b: *const anyopaque) bool {
            const c: Ctx = if (@sizeOf(Ctx) == 0) undefined else @as(*const Ctx, @ptrCast(@alignCast(raw_ctx))).*;
            const lhs: *const T = @ptrCast(@alignCast(a));
            const rhs: *const T = @ptrCast(@alignCast(b));
            return lessThanFn(c, lhs.*, rhs.*);
        }
    };
    var ctx_val = context;
    const ctx_ptr: *const anyopaque = if (@sizeOf(Ctx) == 0) @ptrCast(&Thunk.less) else @ptrCast(&ctx_val);
    sortUnstableRaw(items.len, .{
        .base = @ptrCast(items.ptr),
        .elem_size = @sizeOf(T),
        .ctx = ctx_ptr,
        .less_than = &Thunk.less,
    });
}
