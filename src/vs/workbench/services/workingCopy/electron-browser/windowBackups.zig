// Per-window working-copy backup identity management for native terminal windows.
//
// Unlike desktop VS Code where the Electron main process assigns window backup
// folders, each live terminal process exclusively owns its backup identity via
// a directory lock. Recover an unlocked dirty window first; if the primary
// window is already live, allocate a separate window identity.
const std = @import("std");
const BackupService = @import("../common/workingCopyBackupService.zig").WorkingCopyBackupService;

pub fn openWindowBackups(a: std.mem.Allocator, io: std.Io, directory: []const u8, previous: ?[]const u8) !BackupService {
    try std.Io.Dir.cwd().createDirPath(io, directory);
    if (previous) |old_root| {
        if (std.mem.eql(u8, std.fs.path.dirname(old_root) orelse "", directory)) return BackupService.initPersistent(a, io, old_root);
        // The workbench's workspace changed before Reload Window. Move the
        // current window's backups to a new identity, never into an existing
        // window's backup registry.
        var next = try createWindowBackups(a, io, directory);
        errdefer next.deinit();
        var old = try BackupService.initPersistent(a, io, old_root);
        defer old.deinit();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const ids = try old.identifiers(arena.allocator());
        for (ids) |id| {
            const value = old.getBackup(id).?;
            try next.backupVersion(id, value.content, value.meta, value.version);
        }
        // Every new snapshot is committed before removing its old copy.
        for (ids) |id| try old.discard(id);
        return next;
    }

    const primary = try std.fs.path.join(a, &.{ directory, "Backups" });
    defer a.free(primary);
    var preferred: ?BackupService = BackupService.initPersistent(a, io, primary) catch |err| if (err == error.WouldBlock) null else return err;
    errdefer if (preferred) |*service| service.deinit();
    if (preferred) |service| if (service.backupCount() > 0) return service;

    var dir = try std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, "Backups-")) continue;
        const root = try std.fs.path.join(a, &.{ directory, entry.name });
        defer a.free(root);
        var candidate = BackupService.initPersistent(a, io, root) catch continue;
        if (candidate.backupCount() > 0) {
            if (preferred) |*service| service.deinit();
            return candidate;
        }
        candidate.deinit();
    }
    return preferred orelse try createWindowBackups(a, io, directory);
}

fn createWindowBackups(a: std.mem.Allocator, io: std.Io, directory: []const u8) !BackupService {
    while (true) {
        var id: [16]u8 = undefined;
        io.random(&id);
        const name = try std.fmt.allocPrint(a, "Backups-{s}", .{&std.fmt.bytesToHex(id, .lower)});
        defer a.free(name);
        const root = try std.fs.path.join(a, &.{ directory, name });
        defer a.free(root);
        std.Io.Dir.cwd().createDir(io, root, .default_dir) catch |err| {
            if (err == error.PathAlreadyExists) continue;
            return err;
        };
        return BackupService.initPersistent(a, io, root);
    }
}

test "window backup identities isolate simultaneous windows and recover an unlocked dirty window" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(directory);
    var primary = try openWindowBackups(a, io, directory, null);
    defer primary.deinit();
    var secondary = try openWindowBackups(a, io, directory, null);
    const second_root = try a.dupe(u8, secondary.disk.?.root);
    defer a.free(second_root);
    const identifier = @import("../common/workingCopyBackup.zig").WorkingCopyBackupIdentifier{ .resource = "/shared.txt", .type_id = "text" };
    try primary.backup(identifier, "first window", null);
    try secondary.backup(identifier, "second window", null);
    secondary.deinit();
    var recovered = try openWindowBackups(a, io, directory, null);
    defer recovered.deinit();
    try std.testing.expectEqualStrings(second_root, recovered.disk.?.root);
    try std.testing.expectEqualStrings("second window", recovered.getBackup(identifier).?.content);
    try std.testing.expectEqualStrings("first window", primary.getBackup(identifier).?.content);
}
