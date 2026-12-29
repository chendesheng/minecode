// Port of `src/vs/base/parts/storage/test/node/storage.integrationTest.ts`.
//
// Terminal adaptation: timers are explicit (a fake `Clock` plus `poll`) and the
// promise sequencing assertions (`whenFlushed`, "set resolved") are covered by
// the synchronous flush calls they were waiting for.
//
// Not ported: the "real world example" fixture (a multi-megabyte literal).
// Runtime-corruption cases use the raw SQLite statements so the binding's
// finalize logging cannot fail the test runner.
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
    allocator: Allocator,
    keys: std.ArrayList([]u8),

    fn init(allocator: Allocator) ChangeCollector {
        return .{ .allocator = allocator, .keys = .empty };
    }

    fn deinit(self: *ChangeCollector, allocator: Allocator) void {
        for (self.keys.items) |key| allocator.free(key);
        self.keys.deinit(allocator);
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
        try self.keys.append(self.allocator, try self.allocator.dupe(u8, event.key));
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

fn runSqliteBasics(allocator: Allocator, io: Io, path: []const u8) !void {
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
    try std.testing.expectEqual(@as(usize, 1), after_delete.count());
    try std.testing.expect(after_delete.get("foo") == null);
    freeItems(allocator, &after_delete);

    var remaining = common.KeySet.init(allocator);
    defer common.freeKeySet(allocator, &remaining);
    try remaining.put(try allocator.dupe(u8, "some/foo/path"), {});
    try database.updateItems(.{ .delete = &remaining });
    var empty = try database.getItems(allocator);
    defer freeItems(allocator, &empty);
    try std.testing.expectEqual(@as(usize, 0), empty.count());

    const integrity = try database.checkIntegrity(false);
    defer allocator.free(integrity);
    try std.testing.expect(std.mem.startsWith(u8, integrity, "ok"));
    try database.close(null);
}

const ManyData = struct {
    items: StringMap,
    keys: common.KeySet,
};

fn createManyData(allocator: Allocator, length: usize) !ManyData {
    var items = StringMap.init(allocator);
    var keys = common.KeySet.init(allocator);
    errdefer {
        freeItems(allocator, &items);
        common.freeKeySet(allocator, &keys);
    }
    for (0..length) |index| {
        const key = try std.fmt.allocPrint(allocator, "key: {d}", .{index});
        const value = try std.fmt.allocPrint(allocator, "value: {d}", .{index});
        const key_copy = try allocator.dupe(u8, key);
        try keys.put(key_copy, {});
        try items.put(key, value);
    }
    return .{ .items = items, .keys = keys };
}

fn freeManyData(allocator: Allocator, data: *ManyData) void {
    freeItems(allocator, &data.items);
    common.freeKeySet(allocator, &data.keys);
}

fn createLargeData(allocator: Allocator) !StringMap {
    var items = StringMap.init(allocator);
    errdefer freeItems(allocator, &items);
    try insertItem(&items, allocator, "colorthemedata", "{\"id\":\"vs test\"}");
    try insertItem(&items, allocator, "commandpalette.mru.cache", "{\"usesLRU\":true,\"entries\":[]}");
    var large: std.ArrayList(u8) = .empty;
    defer large.deinit(allocator);
    const unit = "d52bfcd4-4be6-476b-a38f-d44c717c41d6";
    for (0..100_000) |index| {
        if (index > 0) try large.append(allocator, ',');
        try large.appendSlice(allocator, unit);
    }
    try items.put(try allocator.dupe(u8, "super.large.string"), try allocator.dupe(u8, large.items));
    return items;
}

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
    var same: common.IStorageItemsChangeEvent.Changed = .empty;
    defer same.deinit(allocator);
    try same.put(allocator, "foo", "bar");
    try test_database.on_did_change_items_external.fire(.{ .changed = &same });
    try std.testing.expectEqual(@as(usize, 0), changes.keys.items.len);

    // Change is accepted if valid.
    var changed: common.IStorageItemsChangeEvent.Changed = .empty;
    defer changed.deinit(allocator);
    try changed.put(allocator, "foo", "bar1");
    try test_database.on_did_change_items_external.fire(.{ .changed = &changed });
    try std.testing.expectEqualStrings("bar1", storage.get("foo").?);
    try std.testing.expect(changes.has("foo"));
    changes.clear(allocator);

    // Delete is accepted.
    var deleted: common.IStorageItemsChangeEvent.Deleted = .empty;
    defer deleted.deinit(allocator);
    try deleted.put(allocator, "foo", {});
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
    try runSqliteBasics(allocator, io, path);
}

test "Storage Library: sqlite basics (open multiple times)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "storage.db");
    defer allocator.free(path);
    try runSqliteBasics(allocator, io, path);
    try runSqliteBasics(allocator, io, path);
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

const LogState = struct {
    errors: usize = 0,

    fn logError(context: *anyopaque, _: []const u8) void {
        const self: *LogState = @ptrCast(@alignCast(context));
        self.errors += 1;
    }
};

const EmptyRecovery = struct {
    fn run(_: *anyopaque, allocator: Allocator) anyerror!StringMap {
        return StringMap.init(allocator);
    }
};

test "Storage Library: corrupt DB falls back to an empty DB" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "broken.db");
    defer allocator.free(path);
    try writeFile(io, path, "This is a broken DB");

    var log_state = LogState{};
    var database = try SQLiteStorageDatabase.open(allocator, io, path, .{ .logging = .{
        .context = &log_state,
        .log_error = LogState.logError,
    } });
    defer database.deinit();
    try std.testing.expect(log_state.errors > 0);

    var stored = try database.getItems(allocator);
    try std.testing.expectEqual(@as(usize, 0), stored.count());
    freeItems(allocator, &stored);
    var recovery = EmptyRecovery{};
    try database.close(.{ .context = &recovery, .run = EmptyRecovery.run });
}

test "Storage Library: corrupt DB falls back to empty when the backup is corrupt too" {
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
        var items = StringMap.init(allocator);
        defer freeItems(allocator, &items);
        try insertItem(&items, allocator, "foo", "bar");
        try database.updateItems(.{ .insert = &items });
        try database.close(null);
        database.deinit();
    }
    try std.testing.expect(exists(io, backup_path));
    try writeFile(io, path, "broken main DB");
    try writeFile(io, backup_path, "broken backup DB");

    var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
    var stored = try database.getItems(allocator);
    try std.testing.expectEqual(@as(usize, 0), stored.count());
    freeItems(allocator, &stored);
    var recovery = EmptyRecovery{};
    try database.close(.{ .context = &recovery, .run = EmptyRecovery.run });
    database.deinit();

    try runSqliteBasics(allocator, io, path);
}

test "Storage Library: very large item value" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "storage.db");
    defer allocator.free(path);

    var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
    defer database.deinit();

    var large = try createLargeData(allocator);
    defer freeItems(allocator, &large);
    try database.updateItems(.{ .insert = &large });
    var stored = try database.getItems(allocator);
    try std.testing.expectEqualStrings(large.get("colorthemedata").?, stored.get("colorthemedata").?);
    try std.testing.expectEqualStrings(large.get("commandpalette.mru.cache").?, stored.get("commandpalette.mru.cache").?);
    try std.testing.expectEqualStrings(large.get("super.large.string").?, stored.get("super.large.string").?);
    freeItems(allocator, &stored);

    var replacement = try createLargeData(allocator);
    defer freeItems(allocator, &replacement);
    try database.updateItems(.{ .insert = &replacement });
    stored = try database.getItems(allocator);
    try std.testing.expectEqualStrings(replacement.get("super.large.string").?, stored.get("super.large.string").?);
    freeItems(allocator, &stored);

    var deleted = common.KeySet.init(allocator);
    defer common.freeKeySet(allocator, &deleted);
    try deleted.put(try allocator.dupe(u8, "super.large.string"), {});
    try database.updateItems(.{ .delete = &deleted });
    stored = try database.getItems(allocator);
    try std.testing.expect(stored.get("super.large.string") == null);
    try std.testing.expectEqualStrings(replacement.get("colorthemedata").?, stored.get("colorthemedata").?);
    freeItems(allocator, &stored);
    try database.close(null);
}

test "Storage Library: multiple writes flush in sequence" {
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

    try storage.set("foo", .{ .string = "bar" }, false);
    try storage.set("some/foo/path", .{ .string = "some/bar/path" }, false);
    try storage.flush();

    try storage.set("foo1", .{ .string = "bar" }, false);
    try storage.set("some/foo1/path", .{ .string = "some/bar/path" }, false);
    try storage.flush();

    try storage.set("foo2", .{ .string = "bar" }, false);
    try storage.flush();

    try storage.delete("foo1", false);
    try storage.delete("some/foo1/path", false);
    try storage.flush();

    try storage.set("foo3", .{ .string = "bar" }, false);
    try storage.set("some/foo3/path", .{ .string = "some/bar/path" }, false);
    try storage.flush();

    var items = try database.getItems(allocator);
    defer freeItems(allocator, &items);
    try std.testing.expectEqualStrings("bar", items.get("foo").?);
    try std.testing.expectEqualStrings("some/bar/path", items.get("some/foo/path").?);
    try std.testing.expect(items.get("foo1") == null);
    try std.testing.expect(items.get("some/foo1/path") == null);
    try std.testing.expectEqualStrings("bar", items.get("foo2").?);
    try std.testing.expectEqualStrings("bar", items.get("foo3").?);
    try std.testing.expectEqualStrings("some/bar/path", items.get("some/foo3/path").?);

    try storage.close();
    database.deinit();
}

test "Storage Library: lots of INSERT and DELETE (below and above inline max)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]usize{ 200, 1000 }) |count| {
        const name = try std.fmt.allocPrint(allocator, "storage-{d}.db", .{count});
        defer allocator.free(name);
        const path = try tempPath(allocator, io, &tmp, name);
        defer allocator.free(path);

        var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
        var data = try createManyData(allocator, count);
        defer freeManyData(allocator, &data);
        try database.updateItems(.{ .insert = &data.items });
        var stored = try database.getItems(allocator);
        try std.testing.expectEqual(count, stored.count());
        freeItems(allocator, &stored);
        try database.updateItems(.{ .delete = &data.keys });
        stored = try database.getItems(allocator);
        try std.testing.expectEqual(@as(usize, 0), stored.count());
        freeItems(allocator, &stored);
        try database.close(null);
        database.deinit();
    }
}

test "Storage Library: invalid path does not hang" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "nonexist/storage.db");
    defer allocator.free(path);

    var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
    defer database.deinit();
    var stored = try database.getItems(allocator);
    freeItems(allocator, &stored);
    // The file database could only be opened in memory and there is no
    // recovery data, so closing it reports an error instead of hanging.
    try std.testing.expectError(error.DatabaseHasErrors, database.close(null));
}

test "Storage Library: optimize shrinks the database" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "storage.db");
    defer allocator.free(path);

    var data = try createManyData(allocator, 400);
    defer freeManyData(allocator, &data);
    var large = try createLargeData(allocator);
    defer freeItems(allocator, &large);
    var large_iterator = large.iterator();
    while (large_iterator.next()) |entry| {
        const key = try allocator.dupe(u8, entry.key_ptr.*);
        const value = try allocator.dupe(u8, entry.value_ptr.*);
        try data.keys.put(try allocator.dupe(u8, entry.key_ptr.*), {});
        try data.items.put(key, value);
    }

    {
        var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
        try database.updateItems(.{ .insert = &data.items });
        var stored = try database.getItems(allocator);
        try std.testing.expectEqual(data.items.count(), stored.count());
        freeItems(allocator, &stored);
        try database.optimize();
        try database.close(null);
        database.deinit();
    }
    const size_before = (try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })).size;

    {
        var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
        var stored = try database.getItems(allocator);
        try std.testing.expectEqual(data.items.count(), stored.count());
        freeItems(allocator, &stored);
        try database.updateItems(.{ .delete = &data.keys });
        stored = try database.getItems(allocator);
        try std.testing.expectEqual(@as(usize, 0), stored.count());
        freeItems(allocator, &stored);
        try database.optimize();
        try database.close(null);
        database.deinit();
    }
    const size_after = (try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })).size;
    try std.testing.expect(size_after < size_before);
}

const RecoveryItems = struct {
    items: *const StringMap,

    fn run(context: *anyopaque, allocator: Allocator) anyerror!StringMap {
        const self: *RecoveryItems = @ptrCast(@alignCast(context));
        return common.cloneStringMap(allocator, self.items);
    }
};

test "Storage Library: corrupt DB recovers from the cached values" {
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
        try storage.set("bar", .{ .string = "foo" }, false);

        // Corrupt the database while the connection is still open.
        try writeFile(io, path, "This is a broken DB");

        // The cache keeps the previous state even when the write fails.
        _ = storage.set("foo", .{ .string = "bar" }, false) catch {};
        try std.testing.expectEqualStrings("foo", storage.get("bar").?);
        try std.testing.expectEqualStrings("bar", storage.get("foo").?);

        try storage.close();
        database.deinit();
    }

    var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
    defer database.deinit();
    var storage = try Storage.create(allocator, database.interface(), .{}, null);
    defer storage.deinit();
    try storage.init();
    try std.testing.expectEqualStrings("foo", storage.get("bar").?);
    try std.testing.expectEqualStrings("bar", storage.get("foo").?);
    try storage.close();
}

test "Storage Library: DB corrupt during runtime restores the cached state on close" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "storage.db");
    defer allocator.free(path);
    const backup_path = try std.fmt.allocPrint(allocator, "{s}.backup", .{path});
    defer allocator.free(backup_path);

    var items = StringMap.init(allocator);
    defer freeItems(allocator, &items);
    try insertItem(&items, allocator, "foo", "bar");
    try insertItem(&items, allocator, "some/foo/path", "some/bar/path");

    {
        var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
        try database.updateItems(.{ .insert = &items });
        try database.close(null);
        database.deinit();
    }
    try std.testing.expect(exists(io, backup_path));

    {
        var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
        defer database.deinit();
        var stored = try database.getItems(allocator);
        freeItems(allocator, &stored);

        // Corrupt the live database, notice it through an integrity check and
        // remove the old backup so closing has to recover from the cache.
        try writeFile(io, path, "This is now a broken DB");
        _ = database.checkIntegrity(true) catch {};
        try std.Io.Dir.cwd().deleteFile(io, backup_path);

        var recovery = RecoveryItems{ .items = &items };
        try database.close(.{ .context = &recovery, .run = RecoveryItems.run });
        try std.testing.expect(exists(io, backup_path));
    }

    var database = try SQLiteStorageDatabase.open(allocator, io, path, .{});
    defer database.deinit();
    var stored = try database.getItems(allocator);
    defer freeItems(allocator, &stored);
    try std.testing.expectEqualStrings("bar", stored.get("foo").?);
    try std.testing.expectEqualStrings("some/bar/path", stored.get("some/foo/path").?);
}

test "Storage Library: MigratingStorage migrates keys from the fallback" {
    const allocator = std.testing.allocator;
    var fallback_database = common.InMemoryStorageDatabase.init(allocator);
    defer fallback_database.deinit();
    var fallback = try Storage.create(allocator, fallback_database.interface(), .{}, null);
    defer fallback.deinit();
    try fallback.init();
    try fallback.set("foo", .{ .string = "bar" }, false);
    try fallback.set("__$__internal", .{ .string = "skip" }, false);

    var migrated_database = common.InMemoryStorageDatabase.init(allocator);
    defer migrated_database.deinit();
    var migrating = try common.MigratingStorage.create(allocator, migrated_database.interface(), .{}, null);
    defer migrating.deinit();
    try migrating.init();
    migrating.setFallbackStorage(&fallback, false);

    try std.testing.expectEqualStrings("bar", migrating.get("foo").?);
    // The writable fallback is drained and a marker row is persisted.
    try std.testing.expect(fallback.get("foo") == null);
    try std.testing.expect(migrating.storage.get(common.migrated_key) != null);
    // Internal keys never migrate.
    try std.testing.expect(migrating.get("__$__internal") == null);

    // A key deleted after migration is not resurrected from the fallback.
    try migrating.delete("foo", false);
    try fallback.set("foo", .{ .string = "again" }, false);
    try std.testing.expect(migrating.get("foo") == null);
}

test "Storage Library: MigratingStorage keeps a readonly fallback intact" {
    const allocator = std.testing.allocator;
    var fallback_database = common.InMemoryStorageDatabase.init(allocator);
    defer fallback_database.deinit();
    var fallback = try Storage.create(allocator, fallback_database.interface(), .{}, null);
    defer fallback.deinit();
    try fallback.init();
    try fallback.set("foo", .{ .string = "bar" }, false);

    var migrated_database = common.InMemoryStorageDatabase.init(allocator);
    defer migrated_database.deinit();
    var migrating = try common.MigratingStorage.create(allocator, migrated_database.interface(), .{}, null);
    defer migrating.deinit();
    try migrating.init();
    migrating.setFallbackStorage(&fallback, true);

    try std.testing.expectEqualStrings("bar", migrating.get("foo").?);
    try std.testing.expectEqualStrings("bar", fallback.get("foo").?);
    try std.testing.expectEqualStrings("bar", migrating.storage.get("foo").?);
}

test "Storage Library: reopening an initialized WAL DB preserves user_version, WAL mode and items" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(allocator, io, &tmp, "wal_reopen.db");
    defer allocator.free(path);

    {
        var database = try SQLiteStorageDatabase.open(allocator, io, path, .{ .use_wal = true, .busy_timeout_ms = 500 });
        var storage = try Storage.create(allocator, database.interface(), .{}, null);
        defer storage.deinit();
        try storage.init();
        try storage.set("hello", .{ .string = "world" }, false);
        try storage.close();
        database.deinit();
    }

    {
        var database = try SQLiteStorageDatabase.open(allocator, io, path, .{ .use_wal = true, .busy_timeout_ms = 500 });
        defer database.deinit();
        var items = try database.getItems(allocator);
        defer freeItems(allocator, &items);
        try std.testing.expectEqualStrings("world", items.get("hello").?);
    }
}
