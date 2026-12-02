// Port of `src/vs/base/common/observableInternal/debugName.ts`.
//
// Adaptations:
//  * JavaScript derives a debug name from `@description` comments, function
//    source and the owner object's fields. Zig has no function-source or
//    stack reflection, so callers pass an explicit name (or an owner name) and
//    the runtime uses it verbatim. The upstream `#2` uniqueness suffix is not
//    emitted; callers that need unique names already pass unique strings (the
//    merge editor uses names containing its base range).
//  * `DebugOwner` is a small named record instead of a JavaScript object.
const std = @import("std");

pub const DebugOwner = struct {
    name: []const u8,
};

pub const DebugNameData = struct {
    owner: ?*const DebugOwner = null,
    /// Explicit name such as `observableValue('myName', ...)`.
    name: ?[]const u8 = null,
    /// Explicit stand-in for upstream's function reference.
    reference_name: ?[]const u8 = null,

    pub fn init(
        owner: ?*const DebugOwner,
        name: ?[]const u8,
        reference_name: ?[]const u8,
    ) DebugNameData {
        return .{ .owner = owner, .name = name, .reference_name = reference_name };
    }

    /// Returns the name to use, or `fallback` when this data does not name the
    /// observable. The returned slice is borrowed and never freed by the
    /// observable.
    pub fn getDebugName(self: DebugNameData, fallback: []const u8) []const u8 {
        if (self.name) |name| return name;
        if (self.reference_name) |name| return name;
        if (self.owner) |owner| return owner.name;
        return fallback;
    }
};

/// Builds a debug name from an owner name and a field name. The caller owns the
/// returned allocation.
pub fn buildOwnerName(
    allocator: std.mem.Allocator,
    owner: *const DebugOwner,
    field_name: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ owner.name, field_name });
}

test "DebugNameData prefers explicit names over owner names" {
    const owner = DebugOwner{ .name = "owner" };
    const data = DebugNameData.init(&owner, "explicit", null);
    try std.testing.expectEqualStrings("explicit", data.getDebugName("fallback"));
}
