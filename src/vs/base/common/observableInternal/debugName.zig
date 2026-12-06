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
    owner: ?DebugOwner = null,
    /// Explicit name such as `observableValue('myName', ...)`.
    name: ?[]const u8 = null,
    /// Explicit stand-in for upstream's function reference.
    reference_name: ?[]const u8 = null,

    pub fn init(
        owner: ?*const DebugOwner,
        name: ?[]const u8,
        reference_name: ?[]const u8,
    ) DebugNameData {
        return .{
            .owner = if (owner) |o| o.* else null,
            .name = name,
            .reference_name = reference_name,
        };
    }

    fn nonEmpty(value: ?[]const u8) ?[]const u8 {
        if (value) |s| {
            if (s.len > 0) return s;
        }
        return null;
    }

    pub fn hasOwnerPrefixAndName(self: DebugNameData) bool {
        const owner_name = if (self.owner) |o| nonEmpty(o.name) else null;
        if (owner_name == null) return false;
        return nonEmpty(self.name) != null or nonEmpty(self.reference_name) != null;
    }

    /// Returns the name to use, or `fallback` when this data does not name the
    /// observable. The returned slice is borrowed and never freed by the
    /// observable.
    pub fn getDebugName(self: DebugNameData, fallback: []const u8) []const u8 {
        if (nonEmpty(self.name)) |name| return name;
        if (nonEmpty(self.reference_name)) |name| return name;
        if (self.owner) |owner| {
            if (nonEmpty(owner.name)) |name| return name;
        }
        return fallback;
    }

    /// Formats the debug name including `owner.` prefix when both owner and an
    /// explicit/reference name are non-empty, matching upstream `getDebugName`.
    pub fn formatDebugName(self: DebugNameData, allocator: std.mem.Allocator, fallback: []const u8) ![]u8 {
        const explicit = nonEmpty(self.name) orelse nonEmpty(self.reference_name);
        if (explicit) |name| {
            if (self.owner) |owner| {
                if (nonEmpty(owner.name)) |owner_name| {
                    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ owner_name, name });
                }
            }
            return allocator.dupe(u8, name);
        }
        if (self.owner) |owner| {
            if (nonEmpty(owner.name)) |owner_name| {
                return allocator.dupe(u8, owner_name);
            }
        }
        return allocator.dupe(u8, fallback);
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

test "DebugNameData combines owner and explicit names and skips empty strings" {
    const owner = DebugOwner{ .name = "owner" };
    const data = DebugNameData.init(&owner, "explicit", null);
    const formatted = try data.formatDebugName(std.testing.allocator, "fallback");
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings("owner.explicit", formatted);

    const empty_name = DebugNameData.init(null, "", null);
    try std.testing.expectEqualStrings("fallback", empty_name.getDebugName("fallback"));
}
