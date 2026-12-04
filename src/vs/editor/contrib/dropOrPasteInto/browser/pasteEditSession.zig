// Port of `src/vs/editor/contrib/dropOrPasteInto/browser/pasteEditSession.ts`.
//
// The edits array is owned by the session as well as the provider disposables,
// because Zig has no GC to keep the shallow-copied edits alive. `take`
// transfers both to a new owner; the old session becomes inert.
const std = @import("std");
const Allocator = std.mem.Allocator;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;

/// Owns cached edits until they are disposed or transferred to another
/// session.
pub fn PasteEditSession(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        edits: []const T = &.{},
        owned: ?IDisposable = null,
        owns_edits: bool = true,

        pub fn init(allocator: Allocator, edits: []T, owned: ?IDisposable) Self {
            return .{ .allocator = allocator, .edits = edits, .owned = owned };
        }

        pub fn deinit(self: *Self) void {
            if (self.owns_edits) {
                self.allocator.free(self.edits);
            }
            if (self.owned) |owned| owned.dispose();
            self.edits = &.{};
            self.owned = null;
            self.owns_edits = false;
        }

        /// Transfers the edits to a new owner. Disposing this session will no
        /// longer release them.
        pub fn take(self: *Self) Self {
            const transferred = self.*;
            self.edits = &.{};
            self.owned = null;
            self.owns_edits = false;
            return transferred;
        }
    };
}
