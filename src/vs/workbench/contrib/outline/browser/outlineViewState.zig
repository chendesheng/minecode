// Port of src/vs/workbench/contrib/outline/browser/outlineViewState.ts.
const std = @import("std");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const storage_mod = @import("../../../../platform/storage/common/storage.zig");
const IStorageService = storage_mod.IStorageService;
const OutlineSortOrder = @import("outline.zig").OutlineSortOrder;

/// Upstream `IOutlineViewState`, including its change event.
pub const OutlineViewState = struct {
    follow_cursor: bool = false,
    filter_on_type: bool = true,
    sort_by: OutlineSortOrder = .ByPosition,
    on_did_change: Emitter(Change),
    pub const Change = enum { follow_cursor, filter_on_type, sort_by };
    const key = "outline/state";

    pub fn init(allocator: std.mem.Allocator) OutlineViewState {
        return .{ .on_did_change = Emitter(Change).init(allocator) };
    }

    pub fn deinit(self: *OutlineViewState) void {
        self.on_did_change.deinit();
    }

    pub fn persist(self: *const OutlineViewState, storage: IStorageService) !void {
        var buffer: [96]u8 = undefined;
        const value = try std.fmt.bufPrint(&buffer, "{{\"followCursor\":{},\"sortBy\":{d},\"filterOnType\":{}}}", .{
            self.follow_cursor, @backingInt(self.sort_by), self.filter_on_type,
        });
        try storage.store(key, .{ .string = value }, .workspace, .machine);
    }

    pub fn restore(self: *OutlineViewState, allocator: std.mem.Allocator, storage: IStorageService) !void {
        const raw = storage.get(key, .workspace, null) orelse return;
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const data = parsed.value.object;
        if (data.get("followCursor")) |follow| {
            if (follow == .bool) try self.setFollowCursor(follow.bool);
        }
        const order = data.get("sortBy") orelse .null;
        try self.setSortBy(if (order == .integer) switch (order.integer) {
            1 => .ByName,
            2 => .ByKind,
            else => .ByPosition,
        } else .ByPosition);
        if (data.get("filterOnType")) |filter| {
            if (filter == .bool) try self.setFilterOnType(filter.bool);
        }
    }

    pub fn setFollowCursor(self: *OutlineViewState, value: bool) !void {
        if (self.follow_cursor == value) return;
        self.follow_cursor = value;
        try self.on_did_change.fire(.follow_cursor);
    }

    pub fn setFilterOnType(self: *OutlineViewState, value: bool) !void {
        if (self.filter_on_type == value) return;
        self.filter_on_type = value;
        try self.on_did_change.fire(.filter_on_type);
    }

    pub fn setSortBy(self: *OutlineViewState, value: OutlineSortOrder) !void {
        if (self.sort_by == value) return;
        self.sort_by = value;
        try self.on_did_change.fire(.sort_by);
    }
};

test "OutlineViewState restores workspace choices and ignores malformed state" {
    const allocator = std.testing.allocator;
    const storage = try storage_mod.StorageService.init(allocator);
    defer storage.deinit();
    var saved = OutlineViewState.init(allocator);
    defer saved.deinit();
    try saved.setSortBy(.ByKind);
    try saved.setFollowCursor(true);
    try saved.setFilterOnType(false);
    try saved.persist(storage.api);

    var restored = OutlineViewState.init(allocator);
    defer restored.deinit();
    try restored.restore(allocator, storage.api);
    try std.testing.expect(restored.follow_cursor);
    try std.testing.expect(!restored.filter_on_type);
    try std.testing.expectEqual(OutlineSortOrder.ByKind, restored.sort_by);
    try storage.api.store("outline/state", .{ .string = "{" }, .workspace, .machine);
    try restored.restore(allocator, storage.api);
    try std.testing.expectEqual(OutlineSortOrder.ByKind, restored.sort_by);
    try storage.api.store("outline/state", .{ .string = "{\"followCursor\":false}" }, .workspace, .machine);
    try restored.restore(allocator, storage.api);
    try std.testing.expectEqual(OutlineSortOrder.ByPosition, restored.sort_by);
    try std.testing.expect(!restored.follow_cursor);
    try std.testing.expect(!restored.filter_on_type);
}
