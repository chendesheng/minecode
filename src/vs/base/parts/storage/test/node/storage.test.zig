// Port of `src/vs/base/parts/storage/test/node/storage.integrationTest.ts`.
//
// Terminal adaptation: timers are explicit (a fake `Clock` plus `poll`) and the
// promise sequencing assertions (`whenFlushed`, "set resolved") are covered by
// the synchronous flush calls they were waiting for.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const common = @import("../../common/storage.zig");
const node = @import("../../node/storage.zig");

const Storage = common.Storage;
const SQLiteStorageDatabase = node.SQLiteStorageDatabase;
const StringMap = common.StringMap;
const Emitter = @import("../../../../../base/common/event.zig").Emitter;

const TestClock = struct {
    ms: i64 = 0,

    fn now(context: *anyopaque) i64 {
        const self: *TestClock = @ptrCast(@alignCast(context));
        return self.ms;
    }
};

fn tempPath(allocator: Allocator, io: Io, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    return std.fs.path.join(allocator, &.{ buffer[0..length], name });
}

fn writeFile(io: Io, path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn exists(io: Io, path: []const u8) bool {
    return std.Io.Dir.cwd().access(io, path, .{}) != error.FileNotFound;
}

fn freeItems(allocator: Allocator, items: *StringMap) void {
    common.freeStringMap(allocator, items);
}

fn insertItem(items: *StringMap, allocator: Allocator, key: []const u8, value: []const u8) !void {
    try items.put(try allocator.dupe(u8, key), try allocator.dupe(u8, value));
}

const ChangeCollector = struct {
    keys: std.array_list.Managed([]u8),

    fn init(allocator: Allocator) ChangeCollector {
        return .{ .keys = std.array_list.Managed([]u8).init(allocator) };
    }

    fn deinit(self: *ChangeCollector, allocator: Allocator) void {
        for (self.keys.items) |key| allocator.free(key);
        self.keys.deinit();
    }

    fn clear(self: *ChangeCollector, allocator: Allocator) void {
        for (self.keys.items) |key| allocator.free(key);
        self.keys.clearRetainingCapacity();
    }

    fn distinctCount(self: *const ChangeCollector) usize {
        var count: usize = 0;
        for (self.keys.items, 0..) |key, index| {
            var seen = false;
            for (self.keys.items[0..index]) |previous| {
                if (std.mem.eql(u8, previous, key)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) count += 1;
        }
        return count;
    }

    fn has(self: *const ChangeCollector, key: []const u8) bool {
        for (self.keys.items) |candidate| {
            if (std.mem.eql(u8, candidate, key)) return true;
        }
        return false;
    }

    fn onEvent(event: common.IStorageChangeEvent, self: *ChangeCollector) anyerror!void {
        try self.keys.append(try self.keys.allocator.dupe(u8, event.key));
    }
};

const TestDatabase = struct {
    inner: *node.SQLiteStorageDatabase,
    on_did_change_items_external: Emitter(common.IStorageItemsChangeEvent) = undefined,

    fn init(allocator: Allocator, inner: *SQLiteStorageDatabase) TestDatabase {
        return .{ .inner = inner, .on_did_change_items_external = Emitter(common.IStorageItemsChangeEvent).init(allocator) };
    }

    fn deinit(self: *TestDatabase) void {
        self.on_did_change_items_external.deinit();
    }

    fn interface(self: *TestDatabase) common.IStorageDatabase {
        return .{
            .context = self,
            .on_did_change_items_external = &self.on_did_change_items_external,
            .get_items = getItems,
            .update_items = updateItems,
            .optimize = optimize,
            .close = close,
        };
    }

    fn getItems(context: *anyopaque, alloc: Allocator) anyerror!StringMap {
        const self: *TestDatabase = @ptrCast(@alignCast(context));
        return self.inner.getItems(alloc);
    }

    fn updateItems(context: *anyopaque, request: common.IUpdateRequest) anyerror!void {
        const self: *TestDatabase = @ptrCast(@alignCast(context));
        return self.inner.interface().update_items(self.inner, request);
    }

    fn optimize(context: *anyopaque) anyerror!void {
        const self: *TestDatabase = @ptrCast(@alignCast(context));
        return self.inner.interface().optimize(self.inner);
    }

    fn close(context: *anyopaque, recovery: ?common.IStorageDatabase.Recovery) anyerror!void {
        const self: *TestDatabase = @ptrCast(@alignCast(context));
        return self.inner.interface().close(self.inner, recovery);
    }
};

test "Storage Library: objects" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "storage.db");
    defer allocator.free(path);

    var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
    defer database.deinit();
    var storage = try Storage.create(allocator, database.interface(), .{}, null);
    defer storage.deinit();
    try storage.init();

    try std.testing.expect((try storage.getObject(allocator, "foo")) == null);

    const object = try std.json.parseFromSlice(std.json.Value, allocator, "{\"bar\":\"baz\"}", .{});
    defer object.deinit();
    try storage.set("foo", .{ .object = object.value }, false);
    const parsed = (try storage.getObject(allocator, "foo")).?;
    defer parsed.deinit();
    try std.testing.expectEqualStrings("baz", parsed.value.object.get("bar").?.string);

    try storage.close();
}

test "Storage Library: basics" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "storage.db");
    defer allocator.free(path);

    var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
    var storage = try Storage.create(allocator, database.interface(), .{}, null);
    defer storage.deinit();
    try storage.init();

    // Empty fallbacks.
    try std.testing.expectEqualStrings("bar", storage.get("foo") orelse "bar");
    try std.testing.expect(storage.getBoolean("foo") orelse true);
    try std.testing.expectEqual(@as(f64, 55), storage.getNumber("foo") orelse 55);

    var changes = ChangeCollector.init(allocator);
    defer changes.deinit(allocator);
    _ = try storage.on_did_change_storage.listen(&changes, ChangeCollector.onEvent);

    try storage.set("bar", .{ .string = "foo" }, false);
    try storage.set("barNumber", .{ .number = 55 }, false);
    try storage.set("barBoolean", .{ .boolean = true }, false);
    try storage.set("barObject", .{ .object = .{ .string = "baz" } }, false);

    try std.testing.expectEqualStrings("foo", storage.get("bar").?);
    try std.testing.expectEqual(@as(?f64, 55), storage.getNumber("barNumber"));
    try std.testing.expectEqual(@as(?bool, true), storage.getBoolean("barBoolean"));
    try std.testing.expectEqual(@as(usize, 4), changes.keys.items.len);
    try std.testing.expect(changes.has("bar") and changes.has("barNumber") and changes.has("barBoolean") and changes.has("barObject"));

    changes.clear(allocator);
    try storage.set("bar", .{ .string = "foo" }, false);
    try storage.set("barNumber", .{ .number = 55 }, false);
    try std.testing.expectEqual(@as(usize, 0), changes.keys.items.len);

    try storage.delete("bar", false);
    try storage.delete("barNumber", false);
    try storage.delete("barBoolean", false);
    try storage.delete("barObject", false);
    try std.testing.expect(storage.get("bar") == null);
    try std.testing.expectEqual(@as(usize, 4), changes.keys.items.len);

    changes.clear(allocator);
    try storage.delete("bar", false);
    try std.testing.expectEqual(@as(usize, 0), changes.keys.items.len);

    try storage.close();
    try storage.close(); // it is ok to call this multiple times

    database.deinit();
}

test "Storage Library: external changes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "storage.db");
    defer allocator.free(path);

    var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
    defer database.deinit();

    var test_database = TestDatabase.init(allocator, &database);
    defer test_database.deinit();
    var storage = try Storage.create(allocator, test_database.interface(), .{}, null);
    defer storage.deinit();
    try storage.init();

    var changes = ChangeCollector.init(allocator);
    defer changes.deinit(allocator);
    _ = try storage.on_did_change_storage.listen(&changes, ChangeCollector.onEvent);

    try storage.set("foo", .{ .string = "bar" }, false);
    try std.testing.expect(changes.has("foo"));
    changes.clear(allocator);

    // Nothing happens if changing to the same value.
    var same = StringMap.init(allocator);
    defer freeItems(allocator, &same);
    try insertItem(&same, allocator, "foo", "bar");
    try test_database.on_did_change_items_external.fire(.{ .changed = &same });
    try std.testing.expectEqual(@as(usize, 0), changes.keys.items.len);

    // Change is accepted if valid.
    var changed = StringMap.init(allocator);
    defer freeItems(allocator, &changed);
    try insertItem(&changed, allocator, "foo", "bar1");
    try test_database.on_did_change_items_external.fire(.{ .changed = &changed });
    try std.testing.expectEqualStrings("bar1", storage.get("foo").?);
    try std.testing.expect(changes.has("foo"));
    changes.clear(allocator);

    // Delete is accepted.
    var deleted = common.KeySet.init(allocator);
    defer common.freeKeySet(allocator, &deleted);
    try deleted.put(try allocator.dupe(u8, "foo"), {});
    try test_database.on_did_change_items_external.fire(.{ .deleted = &deleted });
    try std.testing.expect(storage.get("foo") == null);
    try std.testing.expect(changes.has("foo"));
    changes.clear(allocator);

    // Nothing happens if deleting the same value again.
    try test_database.on_did_change_items_external.fire(.{ .deleted = &deleted });
    try std.testing.expectEqual(@as(usize, 0), changes.keys.items.len);

    try storage.close();
}

test "Storage Library: close flushes data" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "storage.db");
    defer allocator.free(path);

    {
        var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
        var storage = try Storage.create(allocator, database.interface(), .{}, null);
        defer storage.deinit();
        try storage.init();
        try storage.set("foo", .{ .string = "bar" }, false);
        try storage.set("bar", .{ .string = "foo" }, false);
        try storage.close();
        database.deinit();
    }
    {
        var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
        var storage = try Storage.create(allocator, database.interface(), .{}, null);
        defer storage.deinit();
        try storage.init();
        try std.testing.expectEqualStrings("bar", storage.get("foo").?);
        try std.testing.expectEqualStrings("foo", storage.get("bar").?);
        try storage.delete("foo", false);
        try storage.delete("bar", false);
        try storage.close();
        database.deinit();
    }
    {
        var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
        var storage = try Storage.create(allocator, database.interface(), .{}, null);
        defer storage.deinit();
        try storage.init();
        try std.testing.expect(storage.get("foo") == null);
        try std.testing.expect(storage.get("bar") == null);
        try storage.close();
        database.deinit();
    }
}

test "Storage Library: explicit flush and conflicting updates" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "storage.db");
    defer allocator.free(path);

    var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
    var clock = TestClock{};
    var storage = try Storage.create(allocator, database.interface(), .{}, .{ .context = &clock, .now = TestClock.now });
    defer storage.deinit();
    try storage.init();
    defer database.deinit();

    var changes = ChangeCollector.init(allocator);
    defer changes.deinit(allocator);
    _ = try storage.on_did_change_storage.listen(&changes, ChangeCollector.onEvent);

    try storage.set("foo", .{ .string = "bar1" }, false);
    try storage.set("foo", .{ .string = "bar2" }, false);
    try storage.set("foo", .{ .string = "bar3" }, false);
    try std.testing.expectEqualStrings("bar3", storage.get("foo").?);
    try std.testing.expectEqual(@as(usize, 1), changes.distinctCount());

    // The delayer holds the flush until its deadline.
    try std.testing.expect(!(try storage.poll(clock.ms)));
    clock.ms = 100;
    try std.testing.expect(try storage.poll(clock.ms));

    changes.clear(allocator);
    try storage.set("bar", .{ .string = "foo" }, false);
    try storage.delete("bar", false);
    try std.testing.expect(storage.get("bar") == null);
    try std.testing.expectEqual(@as(usize, 1), changes.distinctCount());

    try storage.flush();
    try storage.close();
}

test "Storage Library: sqlite basics" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "storage.db");
    defer allocator.free(path);

    var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
    defer database.deinit();

    var items = StringMap.init(allocator);
    defer freeItems(allocator, &items);
    try insertItem(&items, allocator, "foo", "bar");
    try insertItem(&items, allocator, "some/foo/path", "some/bar/path");

    var stored = try database.getItems(allocator);
    defer freeItems(allocator, &stored);
    try std.testing.expectEqual(@as(usize, 0), stored.count());

    try database.updateItems(.{ .insert = &items });
    var after_insert = try database.getItems(allocator);
    defer freeItems(allocator, &after_insert);
    try std.testing.expectEqual(@as(usize, 2), after_insert.count());
    try std.testing.expectEqualStrings("bar", after_insert.get("foo").?);

    var deleted = common.KeySet.init(allocator);
    defer common.freeKeySet(allocator, &deleted);
    try deleted.put(try allocator.dupe(u8, "foo"), {});
    try database.updateItems(.{ .delete = &deleted });
    var after_delete = try database.getItems(allocator);
    defer freeItems(allocator, &after_delete);
    try std.testing.expectEqual(@as(usize, 1), after_delete.count());
    try std.testing.expect(after_delete.get("foo") == null);

    const integrity = try database.checkIntegrity(false);
    defer allocator.free(integrity);
    try std.testing.expect(std.mem.startsWith(u8, integrity, "ok"));
}

test "Storage Library: lots of INSERT and DELETE" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "storage.db");
    defer allocator.free(path);

    var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
    var storage = try Storage.create(allocator, database.interface(), .{}, null);
    defer storage.deinit();
    try storage.init();

    // More than MAX_HOST_PARAMETERS (256) host parameters in one update.
    for (0..300) |index| {
        var key: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&key, "key-{d}", .{index});
        try storage.set(name, .{ .boolean = true }, false);
    }
    try storage.flush();
    try storage.close();
    database.deinit();

    var reopened = try SQLiteStorageDatabase.open(allocator, io, path, .{});
    defer reopened.deinit();
    var stored = try reopened.getItems(allocator);
    defer freeItems(allocator, &stored);
    try std.testing.expectEqual(@as(usize, 300), stored.count());
}

test "Storage Library: close keeps a backup and corrupt DB recovers from backup" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "storage.db");
    defer allocator.free(path);
    const backup_path = try std.fmt.allocPrint(allocator, "{s}.backup", .{path});
    defer allocator.free(backup_path);

    {
        var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
        var storage = try Storage.create(allocator, database.interface(), .{}, null);
        defer storage.deinit();
        try storage.init();
        try storage.set("bar", .{ .string = "foo" }, false);
        try storage.close();
        database.deinit();
    }
    try std.testing.expect(exists(io, backup_path));

    // Corrupt the database; opening it falls back to the backup copy.
    try writeFile(io, path, "This is a broken DB");
    var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
    defer database.deinit();
    var stored = try database.getItems(allocator);
    defer freeItems(allocator, &stored);
    try std.testing.expectEqualStrings("foo", stored.get("bar").?);
}
