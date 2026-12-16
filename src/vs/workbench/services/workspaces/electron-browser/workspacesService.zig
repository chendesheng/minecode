// Port of `src/vs/workbench/services/workspaces/electron-browser/workspacesService.ts`.
// A single terminal process calls the application storage adapter directly.
// The change events follow `platform/workspaces/electron-main/workspacesHistoryMainService.ts`.
// There is no Electron IPC channel, Dock or Jump List integration here.
const std = @import("std");
const workspaces = @import("../../../../platform/workspaces/common/workspaces.zig");
const storage = @import("../../../../platform/storage/common/storage.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;

pub const NativeWorkspacesService = struct {
    allocator: std.mem.Allocator,
    store: storage.IStorageService,
    changed: Emitter(void),

    pub fn init(allocator: std.mem.Allocator, store: storage.IStorageService) @This() {
        return .{ .allocator = allocator, .store = store, .changed = .init(allocator) };
    }

    pub fn deinit(self: *@This()) void {
        self.changed.deinit();
    }

    pub fn interface(self: *@This()) workspaces.IWorkspacesService {
        return .{
            .context = self,
            .on_did_change_recently_opened = &self.changed,
            .get_recently_opened = get,
            .add_recently_opened = add,
            .remove_recently_opened = remove,
            .clear_recently_opened = clear,
        };
    }

    fn get(ctx: *anyopaque, arena: std.mem.Allocator) ![]const workspaces.Recent {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return workspaces.entries(arena, self.store);
    }

    fn add(ctx: *anyopaque, entry: workspaces.Recent) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        try workspaces.record(self.allocator, self.store, entry);
        self.changed.fire({}) catch {};
    }

    fn remove(ctx: *anyopaque, path: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (try workspaces.remove(self.allocator, self.store, path)) self.changed.fire({}) catch {};
    }

    fn clear(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        workspaces.clear(self.store);
        self.changed.fire({}) catch {};
    }
};

test "Recently opened publishes persisted changes and skips absent removals" {
    const a = std.testing.allocator;
    const store = try storage.StorageService.init(a);
    defer store.deinit();
    var owner = NativeWorkspacesService.init(a, store.interface());
    defer owner.deinit();
    const Probe = struct {
        service: workspaces.IWorkspacesService,
        counts: std.ArrayList(usize) = .empty,
        fn changed(_: void, self: *@This()) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const recent = try self.service.getRecentlyOpened(arena.allocator());
            try self.counts.append(std.testing.allocator, recent.len);
        }
    };
    const service = owner.interface();
    var probe: Probe = .{ .service = service };
    defer probe.counts.deinit(a);
    const listener = try service.on_did_change_recently_opened.listenDisposable(&probe, Probe.changed);
    defer listener.dispose();
    try service.addRecentlyOpened(.{ .kind = .folder, .path = "project" });
    try service.addRecentlyOpened(.{ .kind = .file, .path = "example.txt" });
    try service.removeRecentlyOpened("missing");
    try service.removeRecentlyOpened("example.txt");
    service.clearRecentlyOpened();
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 1, 0 }, probe.counts.items);
}
