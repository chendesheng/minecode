// Port of `src/vs/base/common/observableInternal/debugLocation.ts`.
//
// Adaptation: Zig has no stack-trace capture API that yields the caller's
// file/line at runtime in the same way `Error().stack` does. `DebugLocation`
// is therefore an optional, explicitly-supplied source position; debugger and
// graph output show `(unknown)` when it is absent. The upstream `enabled`
// switch and `ofCaller()` are retained so call sites stay upstream-shaped.
const std = @import("std");

pub var enabled: bool = false;

pub fn enable() void {
    enabled = true;
}

pub const DebugLocation = struct {
    file_name: []const u8,
    line: u32,
    column: u32,
    id: []const u8,

    pub const unknown: ?DebugLocation = null;

    pub fn ofCaller() ?DebugLocation {
        return null;
    }

    pub fn format(self: DebugLocation, writer: anytype) !void {
        try writer.print("{s}:{d}:{d}", .{ self.file_name, self.line, self.column });
    }
};

test "DebugLocation.ofCaller is unavailable without stack capture" {
    try std.testing.expect(DebugLocation.ofCaller() == null);
}
