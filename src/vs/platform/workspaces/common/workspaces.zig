// Port of the local recent-file, folder and workspace entries from
// src/vs/platform/workspaces/common/workspaces.ts. Paths use native spelling.
const std = @import("std");
const Storage = @import("../../storage/common/storage.zig").IStorageService;
pub const Kind = enum { file, folder, workspace };
pub const Recent = struct { kind: Kind, path: []const u8 };
const key = "minecode.recentlyOpened";

pub fn entries(arena: std.mem.Allocator, storage: Storage) ![]const Recent {
    const raw = storage.get(key, .application, null) orelse return &.{};
    return try std.json.parseFromSliceLeaky([]const Recent, arena, raw, .{ .allocate = .alloc_always });
}

pub fn record(allocator: std.mem.Allocator, storage: Storage, entry: Recent) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try entries(a, storage);
    if (old.len > 0 and old[0].kind == entry.kind and std.mem.eql(u8, old[0].path, entry.path)) return;
    var result: std.ArrayList(Recent) = .empty;
    try result.append(a, entry);
    for (old) |item| {
        if (result.items.len == 500) break;
        if (item.kind != entry.kind or !std.mem.eql(u8, item.path, entry.path)) try result.append(a, item);
    }
    try storage.store(key, .{ .string = try std.json.Stringify.valueAlloc(a, result.items, .{}) }, .application, .machine);
}

pub fn remove(allocator: std.mem.Allocator, storage: Storage, path: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var kept: std.ArrayList(Recent) = .empty;
    const old = try entries(a, storage);
    for (old) |item| {
        if (!std.mem.eql(u8, item.path, path)) try kept.append(a, item);
    }
    if (kept.items.len != old.len) try storage.store(key, .{ .string = try std.json.Stringify.valueAlloc(a, kept.items, .{}) }, .application, .machine);
}

pub fn clear(storage: Storage) void {
    storage.remove(key, .application);
}
