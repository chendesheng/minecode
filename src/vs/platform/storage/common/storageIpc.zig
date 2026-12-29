// Port of `src/vs/platform/storage/common/storageIpc.ts`.
//
// Native windows open SQLite directly. Only the shared scopes subscribe to
// the change channel. The channel resolves the final values in one SQLite
// read and passes borrowed items instead of marshalling Electron IPC.

const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../../../base/parts/storage/common/storage.zig");
const Database = @import("../../../base/parts/storage/node/storage.zig").SQLiteStorageDatabase;
const Emitter = @import("../../../base/common/event.zig").Emitter;
const Queue = @import("../../../base/common/windowDispatch.zig").Queue;
const IFileService = @import("../../files/common/files.zig").IFileService;

pub const Channel = struct {
    pub const Factory = *const fn (Allocator, std.Io, []const u8) anyerror!Channel;
    context: *anyopaque,
    listen: *const fn (*anyopaque, *Queue, IFileService, *BaseProfileAwareStorageDatabaseClient) anyerror!void,
    publish: *const fn (*anyopaque, base.IUpdateRequest) anyerror!void,
    stop: *const fn (*anyopaque) void,
    dispose: *const fn (*anyopaque) void,
};

pub const BaseProfileAwareStorageDatabaseClient = struct {
    const Self = @This();
    allocator: Allocator,
    database: *Database,
    channel: Channel,
    on_did_change_items_external: Emitter(base.IStorageItemsChangeEvent),

    pub fn create(allocator: Allocator, database: *Database, factory: Channel.Factory) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .database = database,
            .channel = try factory(allocator, database.io, database.path),
            .on_did_change_items_external = .init(allocator),
        };
        return self;
    }

    pub fn listen(self: *Self, queue: *Queue, files: IFileService) !void {
        try self.channel.listen(self.channel.context, queue, files, self);
    }

    pub fn stop(self: *Self) void {
        self.channel.stop(self.channel.context);
    }

    pub fn deinit(self: *Self) void {
        self.channel.dispose(self.channel.context);
        self.on_did_change_items_external.deinit();
        self.allocator.destroy(self);
    }

    pub fn interface(self: *Self) base.IStorageDatabase {
        return .{
            .context = self,
            .on_did_change_items_external = &self.on_did_change_items_external,
            .get_items = getItems,
            .update_items = updateItems,
            .optimize = optimize,
            .close = close,
        };
    }

    fn getItems(ctx: *anyopaque, allocator: Allocator) !base.StringMap {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.database.getItems(allocator);
    }

    fn updateItems(ctx: *anyopaque, request: base.IUpdateRequest) !void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        try self.database.updateItems(request);
        self.channel.publish(self.channel.context, request) catch |err|
            std.log.scoped(.storage).warn("Cannot publish storage changes: {s}", .{@errorName(err)});
    }

    fn optimize(ctx: *anyopaque) !void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        try self.database.optimize();
    }

    fn close(ctx: *anyopaque, recovery: ?base.IStorageDatabase.Recovery) !void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.stop();
        try self.database.close(recovery);
    }

    pub fn onDidChangeStorage(self: *Self, keys: []const []const u8, items: *const base.StringMap) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var changed: base.IStorageItemsChangeEvent.Changed = .empty;
        var deleted: base.IStorageItemsChangeEvent.Deleted = .empty;
        for (keys) |key| {
            if (items.get(key)) |value| {
                try changed.put(a, key, value);
            } else {
                try deleted.put(a, key, {});
            }
        }
        try self.on_did_change_items_external.fire(.{ .changed = &changed, .deleted = &deleted });
    }
};
