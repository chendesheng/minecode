// Port of the backup/replace/discard/delete subset of
// `src/vs/workbench/services/workingCopy/test/node/workingCopyBackupService.test.ts`.
const std = @import("std");
const testing = std.testing;
const service_mod = @import("../../common/workingCopyBackupService.zig");
const backup = @import("../../common/workingCopyBackup.zig");

test "working copy backup service: backup, replace, discard and delete" {
    const allocator = testing.allocator;
    var service = service_mod.WorkingCopyBackupService.init(allocator);
    defer service.deinit();

    var events: usize = 0;
    _ = try service.on_did_change_backup.listen(&events, struct {
        fn onChange(_: []const u8, count: *usize) anyerror!void {
            count.* += 1;
        }
    }.onChange);

    const identifier = backup.WorkingCopyBackupIdentifier{ .resource = "/file.txt", .type_id = "text" };
    try testing.expect(!service.hasBackup(identifier));
    try service.backup(identifier, "one", "meta");
    try testing.expect(service.hasBackup(identifier));
    try testing.expectEqual(@as(usize, 1), service.backupCount());
    try testing.expectEqualStrings("one", service.getBackup(identifier).?.content);
    try testing.expectEqualStrings("meta", service.getBackup(identifier).?.meta.?);
    try testing.expectEqual(@as(usize, 1), events);

    try service.backup(identifier, "two", null);
    try testing.expectEqualStrings("two", service.getBackup(identifier).?.content);
    try testing.expect(service.getBackup(identifier).?.meta == null);
    try testing.expectEqual(@as(usize, 2), events);

    service.discardBackup(identifier);
    try testing.expect(!service.hasBackup(identifier));
    try testing.expectEqual(@as(usize, 0), service.backupCount());
    try testing.expectEqual(@as(usize, 3), events);

    try service.backup(identifier, "a", null);
    try service.backup(.{ .resource = "/file.txt", .type_id = "other" }, "b", null);
    try testing.expectEqual(@as(usize, 2), service.backupCount());
    service.deleteBackups("/file.txt");
    try testing.expectEqual(@as(usize, 0), service.backupCount());
    try testing.expect(events >= 5);
}

test "working copy backup service: durable replacement and discard across launches" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const id = backup.WorkingCopyBackupIdentifier{ .resource = "/file.txt", .type_id = "text" };
    const untitled = backup.WorkingCopyBackupIdentifier{ .resource = "/file.txt", .type_id = "untitled" };
    {
        var service = try service_mod.WorkingCopyBackupService.initPersistent(a, io, root);
        defer service.deinit();
        try service.backup(id, "old", null);
        try service.backupVersion(id, "你好\r\nnew", "meta", 2);
        try service.backup(untitled, "", null);
        try testing.expectError(error.WouldBlock, service_mod.WorkingCopyBackupService.initPersistent(a, io, root));
    }
    {
        var service = try service_mod.WorkingCopyBackupService.initPersistent(a, io, root);
        defer service.deinit();
        try testing.expectEqualStrings("你好\r\nnew", service.getBackup(id).?.content);
        try testing.expectEqualStrings("meta", service.getBackup(id).?.meta.?);
        try testing.expectEqual(@as(?u64, 2), service.getBackup(id).?.version);
        try testing.expectEqualStrings("", service.getBackup(untitled).?.content);
        try service.discard(id);
    }
    var reopened = try service_mod.WorkingCopyBackupService.initPersistent(a, io, root);
    defer reopened.deinit();
    try testing.expect(!reopened.hasBackup(id));
    try testing.expect(reopened.hasBackup(untitled));
}

test "working copy backup service: failed replacement keeps the last completed backup" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const invalid_root = try std.fs.path.join(a, &.{ root, "missing-directory" });
    defer a.free(invalid_root);
    const id = backup.WorkingCopyBackupIdentifier{ .resource = "/test.txt", .type_id = "text" };
    var service = try service_mod.WorkingCopyBackupService.initPersistent(a, io, root);
    defer service.deinit();
    try service.backupVersion(id, "completed", null, 1);
    {
        const disk_root = service.disk.?.root;
        defer service.disk.?.root = disk_root;
        service.disk.?.root = invalid_root;
        try testing.expectError(error.FileNotFound, service.backupVersion(id, "not completed", null, 2));
        try testing.expectEqualStrings("completed", service.getBackup(id).?.content);
    }
    try service.backupVersion(id, "next", null, 3);
    try testing.expectEqual(@as(?u64, 3), service.getBackup(id).?.version);
}
