// Port of `src/vs/base/common/observableInternal/commonFacade/deps.ts`.
//
// This facade re-exports the existing base/common facilities used by the
// observable library. The upstream module also re-exports
// `IValueWithChangeEvent`; the Zig port declares that contract in
// `utils/valueWithChangeEvent.zig` to avoid a cycle with the observable types.
const std = @import("std");
const Allocator = std.mem.Allocator;
const lifecycle = @import("../../lifecycle.zig");
const errors = @import("../../errors.zig");

pub const IDisposable = lifecycle.IDisposable;
pub const DisposableStore = lifecycle.DisposableStore;
pub const toDisposable = lifecycle.toDisposable;

/// An equality comparator. Upstream's generic type parameter is carried by the
/// call site; the vtable stays untyped so observables of one value type can
/// share it.
pub fn EqualityComparer(comptime T: type) type {
    return *const fn (a: T, b: T) bool;
}

/// Zig has no reference identity for values. The port uses the closest
/// equivalent: pointers compare by address, byte slices compare by contents
/// (matching JavaScript string equality), other slices compare by address and
/// length, primitives by value, and aggregates structurally.
pub fn strictEqualsValue(comptime T: type, a: T, b: T) bool {
    return switch (@typeInfo(T)) {
        .pointer => |info| switch (info.size) {
            .slice => if (info.child == u8)
                std.mem.eql(u8, a, b)
            else
                a.ptr == b.ptr and a.len == b.len,
            // `[*]` many-item pointers cannot be wrapped in optionals but can
            // be compared directly.
            else => a == b,
        },
        .int, .bool, .float, .@"enum" => a == b,
        .optional => |info| blk: {
            if (a == null or b == null) break :blk a == null and b == null;
            break :blk strictEqualsValue(info.child, a.?, b.?);
        },
        .null => true,
        else => std.meta.eql(a, b),
    };
}

/// Checks whether two values share the exact same underlying storage/slice
/// buffer. Used by value-disposal guards so replacing an allocated string with
/// a distinct buffer of equal contents still disposes the old buffer.
pub fn sameStorageValue(comptime T: type, a: T, b: T) bool {
    return switch (@typeInfo(T)) {
        .pointer => |info| switch (info.size) {
            .slice => a.ptr == b.ptr and a.len == b.len,
            else => a == b,
        },
        .int, .bool, .float, .@"enum" => a == b,
        .optional => |info| blk: {
            if (a == null or b == null) break :blk a == null and b == null;
            break :blk sameStorageValue(info.child, a.?, b.?);
        },
        .null => true,
        else => std.meta.eql(a, b),
    };
}

pub fn strictEquals(comptime T: type) EqualityComparer(T) {
    return struct {
        fn equals(a: T, b: T) bool {
            return strictEqualsValue(T, a, b);
        }
    }.equals;
}

pub fn alwaysFalse(comptime T: type) EqualityComparer(T) {
    return struct {
        fn equals(_: T, _: T) bool {
            return false;
        }
    }.equals;
}

/// Upstream `BugIndicatingError`. Zig errors are values; this is the marker
/// error used by the observable implementation.
pub const BugIndicatingError = error{BugIndicatingError};

/// Host error sink used for errors thrown inside reactive computations.
/// Upstream installs a process-wide handler in `errors.ts`; the Zig base layer
/// has no such handler yet, so the observable library owns a narrow,
/// explicitly-registered one. `null` keeps the upstream behavior of reporting
/// through the host logger.
pub const UnexpectedErrorHandler = *const fn (err: anyerror, message: []const u8) void;

var unexpected_error_handler: ?UnexpectedErrorHandler = null;

pub fn setUnexpectedErrorHandler(handler: ?UnexpectedErrorHandler) void {
    unexpected_error_handler = handler;
}

pub fn onUnexpectedError(err: anyerror, message: []const u8) void {
    if (unexpected_error_handler) |handler| {
        handler(err, message);
        return;
    }
    std.log.err("observable: {s}: {s}", .{ @errorName(err), message });
}

/// Port of upstream `onBugIndicatingError`: cancellation is not a bug and is
/// ignored, everything else is reported as an unexpected error.
pub fn onBugIndicatingError(err: anyerror, message: []const u8) void {
    if (errors.isCancellationError(err)) return;
    onUnexpectedError(err, message);
}

pub fn handleBugIndicatingErrorRecovery(message: []const u8) void {
    onUnexpectedError(error.BugIndicatingError, message);
}

/// Assertion helper matching upstream `assertFn`. Reactive code cannot abort
/// the process on a bug; the discrepancy is reported through the error sink.
pub fn assertFn(condition: *const fn () bool, message: []const u8) void {
    if (!condition()) {
        onUnexpectedError(error.BugIndicatingError, message);
    }
}

test "strictEqualsValue compares byte slices by content and other slices by identity" {
    const a = try std.testing.allocator.dupe(u8, "hello");
    defer std.testing.allocator.free(a);
    const b = try std.testing.allocator.dupe(u8, "hello");
    defer std.testing.allocator.free(b);
    try std.testing.expect(strictEqualsValue([]const u8, a, b));
    try std.testing.expect(!strictEqualsValue([]const u8, a, "world"));
    try std.testing.expect(!sameStorageValue([]const u8, a, b));
    try std.testing.expect(sameStorageValue([]const u8, a, a));

    const ints_a = try std.testing.allocator.dupe(i32, &.{ 1, 2 });
    defer std.testing.allocator.free(ints_a);
    const ints_b = try std.testing.allocator.dupe(i32, &.{ 1, 2 });
    defer std.testing.allocator.free(ints_b);
    try std.testing.expect(!strictEqualsValue([]const i32, ints_a, ints_b));
    try std.testing.expect(strictEqualsValue([]const i32, ints_a, ints_a));
}

/// Hash map type for observable keys: byte slices use string hashing, every
/// other key type uses the standard auto hash context.
pub fn KeyMap(comptime K: type, comptime V: type) type {
    if (isByteSlice(K)) return std.StringHashMapUnmanaged(V);
    return std.AutoHashMapUnmanaged(K, V);
}

pub fn KeySet(comptime K: type) type {
    return KeyMap(K, void);
}

/// Insertion-ordered map matching JavaScript `Map` iteration semantics.
pub fn OrderedKeyMap(comptime K: type, comptime V: type) type {
    if (isByteSlice(K)) return std.StringArrayHashMapUnmanaged(V);
    return std.AutoArrayHashMapUnmanaged(K, V);
}

/// Insertion-ordered set matching JavaScript `Set` iteration semantics.
pub fn OrderedKeySet(comptime K: type) type {
    return OrderedKeyMap(K, void);
}

pub fn isByteSlice(comptime K: type) bool {
    const info = @typeInfo(K);
    return info == .pointer and info.pointer.size == .slice and info.pointer.child == u8;
}

test "KeyMap hashes byte-slice keys by contents" {
    var map: KeyMap([]const u8, i32) = .{};
    defer map.deinit(std.testing.allocator);
    try map.put(std.testing.allocator, "key", 1);
    try std.testing.expectEqual(@as(?i32, 1), map.get("key"));
}

/// Erases a typed one-argument callback for lifecycle options that pass
/// `*anyopaque` contexts.
pub fn callback(comptime T: type, comptime function: fn (*T) void) *const fn (*anyopaque) void {
    return struct {
        fn call(context: *anyopaque) void {
            function(@ptrCast(@alignCast(context)));
        }
    }.call;
}
