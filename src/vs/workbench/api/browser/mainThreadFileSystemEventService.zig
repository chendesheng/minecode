// Port of `src/vs/workbench/api/browser/mainThreadFileSystemEventService.ts`.
// All watch requests use the registered file service. Working-copy file
// operation participants are a separate, not yet ported contract.
const std = @import("std");
const files = @import("../../../platform/files/common/files.zig");
const common = @import("../../../platform/files/common/watcher.zig");
const std_uri = @import("../../../base/common/stdUri.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const Allocator = std.mem.Allocator;

pub const MainThreadFileSystemEventService = struct {
    allocator: Allocator,
    files_service: files.IFileService,
    host: Host,
    watches: std.AutoHashMap(u64, *Watch),
    listener: ?usize = null,

    const Watch = struct {
        handle: files.FileWatch,
        owner: *MainThreadFileSystemEventService,
        session: f64,
        listener: ?usize = null,

        fn changed(event: files.FileChangesEvent, self: *Watch) !void {
            try self.owner.sendChanges(event.changes, self.session);
        }
        fn dispose(self: *Watch) void {
            if (self.listener) |id| self.handle.on_did_change.?.unlisten(id);
            self.handle.dispose();
            self.owner.allocator.destroy(self);
        }
    };
    pub const Host = struct {
        context: *anyopaque,
        notify: *const fn (*anyopaque, std.json.Value) anyerror!void,
    };

    pub fn init(allocator: Allocator, files_service: files.IFileService, host: Host) MainThreadFileSystemEventService {
        return .{ .allocator = allocator, .files_service = files_service, .host = host, .watches = .init(allocator) };
    }

    pub fn attach(self: *MainThreadFileSystemEventService) !void {
        self.listener = try self.files_service.on_did_files_change.listen(self, onFileChanges);
    }

    pub fn deinit(self: *MainThreadFileSystemEventService) void {
        if (self.listener) |id| self.files_service.on_did_files_change.unlisten(id);
        var it = self.watches.valueIterator();
        while (it.next()) |watch| watch.*.dispose();
        self.watches.deinit();
    }

    pub fn invoke(self: *MainThreadFileSystemEventService, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        if (std.mem.eql(u8, method, "$unwatch")) {
            const key = try sessionKey(args, 0);
            if (self.watches.fetchRemove(key)) |old| old.value.dispose();
        } else if (std.mem.eql(u8, method, "$watch")) {
            const key = try sessionKey(args, 1);
            if (args.len < 5 or args[2] != .json or args[3] != .json or args[3].json != .object or args[4] != .json or args[4].json != .bool) return error.InvalidArguments;
            const resource = try std.Uri.parse(try std_uri.encodedResourceFromJson(arena, args[2].json));
            const opts = args[3].json.object;
            const recursive = opts.get("recursive") orelse return error.InvalidArguments;
            if (recursive != .bool) return error.InvalidArguments;
            var options: files.IWatchOptions = .{ .recursive = recursive.bool };
            if (options.recursive) {
                if (self.files_service.stat(resource)) |stat| {
                    if (!files.FileType.isDirectory(stat.type)) options.recursive = false;
                } else |_| {}
            }
            if (opts.get("excludes")) |excludes| {
                if (excludes == .array) {
                    const result = try arena.alloc([]const u8, excludes.array.items.len);
                    for (excludes.array.items, result) |item, *dest| {
                        if (item != .string) return error.InvalidArguments;
                        dest.* = item.string;
                    }
                    options.excludes = result;
                }
            }
            if (opts.get("includes")) |includes| {
                if (includes == .array) {
                    const result = try arena.alloc(common.PatternSource, includes.array.items.len);
                    for (includes.array.items, result) |item, *dest| {
                        if (item == .string) {
                            dest.* = .{ .string = item.string };
                        } else if (item == .object) {
                            const base = item.object.get("base") orelse return error.InvalidArguments;
                            const pattern = item.object.get("pattern") orelse return error.InvalidArguments;
                            if (base != .string or pattern != .string) return error.InvalidArguments;
                            dest.* = .{ .relative = .{ .base = base.string, .pattern = pattern.string } };
                        } else return error.InvalidArguments;
                    }
                    options.includes = result;
                }
            }
            if (opts.get("filter")) |filter| if (filter == .integer) {
                options.filter = std.math.cast(u8, filter.integer);
            };
            // Upstream currently passes false for extensions, but retains the
            // non-recursive correlated request path.
            const handle = if (args[4].json.bool and !options.recursive)
                try self.files_service.createWatcher(resource, options)
            else
                try self.files_service.watch(resource, options);
            errdefer handle.dispose();
            const watch = try self.allocator.create(Watch);
            errdefer self.allocator.destroy(watch);
            watch.* = .{ .owner = self, .session = @bitCast(key), .handle = handle };
            if (handle.on_did_change) |changes| watch.listener = try changes.listen(watch, Watch.changed);
            errdefer if (watch.listener) |id| handle.on_did_change.?.unlisten(id);
            const entry = try self.watches.getOrPut(key);
            if (entry.found_existing) entry.value_ptr.*.dispose();
            entry.value_ptr.* = watch;
        } else return error.UnsupportedMethod;
        return .empty;
    }

    fn onFileChanges(event: files.FileChangesEvent, self: *MainThreadFileSystemEventService) !void {
        try self.sendChanges(event.changes, null);
    }

    fn sendChanges(self: *MainThreadFileSystemEventService, changes: []const files.FileChange, session: ?f64) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var created = std.json.Array.init(a);
        var changed = std.json.Array.init(a);
        var deleted = std.json.Array.init(a);
        for (changes) |change| {
            const uri = try std_uri.jsonComponents(a, try std.Uri.parse(change.resource));
            switch (change.type) {
                .ADDED => try created.append(uri),
                .UPDATED => try changed.append(uri),
                .DELETED => try deleted.append(uri),
            }
        }
        if (created.items.len + changed.items.len + deleted.items.len == 0) return;
        var event: std.json.ObjectMap = .empty;
        try event.put(a, "created", .{ .array = created });
        try event.put(a, "changed", .{ .array = changed });
        try event.put(a, "deleted", .{ .array = deleted });
        if (session) |id| try event.put(a, "session", .{ .float = id });
        try self.host.notify(self.host.context, .{ .object = event });
    }
};

fn sessionKey(args: []const rpc.Arg, index: usize) !u64 {
    if (index >= args.len or args[index] != .json) return error.InvalidArguments;
    // ExtHostFileSystemWatcher uses Math.random(), not an integer handle.
    const session: f64 = switch (args[index].json) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        else => return error.InvalidArguments,
    };
    return @bitCast(session);
}
