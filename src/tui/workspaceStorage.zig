// Per-workspace state location for the terminal profile adapters.
//
// VS Code keeps layout, view and editor-history state in workspace-scoped
// storage, so opening another folder never restores the previous folder's
// state. The terminal profile mirrors that with one directory per workspace
// under `<user-data-dir>/User/workspaceStorage/<id>/`.
const std = @import("std");
const storage = @import("../vs/platform/storage/common/storage.zig");
const WorkspaceFolder = @import("../vs/platform/workspace/common/workspace.zig").WorkspaceFolder;

/// State file for the window's workspace, or null when the window has no
/// workspace identity. A folder workspace uses the ordered folder resources
/// as its identity; an empty window uses its `--session` file so a restored
/// window keeps its own state.
pub fn statePath(
    allocator: std.mem.Allocator,
    io: std.Io,
    profile: []const u8,
    folders: []const WorkspaceFolder,
    session: ?[]const u8,
    filename: []const u8,
) !?[]u8 {
    if (folders.len > 0) {
        const root = try std.fs.path.join(allocator, &.{ profile, "User", "workspaceStorage" });
        defer allocator.free(root);
        return try storage.workspaceFolderStatePath(allocator, root, folders, filename);
    }
    const session_path = session orelse return null;
    const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(absolute);
    const resolved = try std.fs.path.resolve(allocator, &.{ absolute, session_path });
    defer allocator.free(resolved);
    var key: [16]u8 = undefined;
    const id = try std.fmt.bufPrint(&key, "{x:0>16}", .{std.hash.Wyhash.hash(0, resolved)});
    return try std.fs.path.join(allocator, &.{ profile, "User", "workspaceStorage", id, filename });
}

const BackupService = @import("../vs/workbench/services/workingCopy/common/workingCopyBackupService.zig").WorkingCopyBackupService;

/// The terminal has no desktop window manager. A live process exclusively
/// owns its backup identity. Recover an unlocked dirty window first; if the
/// primary window is already live, allocate a separate window identity.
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
    const identifier = @import("../vs/workbench/services/workingCopy/common/workingCopyBackup.zig").WorkingCopyBackupIdentifier{ .resource = "/shared.txt", .type_id = "text" };
    try primary.backup(identifier, "first window", null);
    try secondary.backup(identifier, "second window", null);
    secondary.deinit();
    var recovered = try openWindowBackups(a, io, directory, null);
    defer recovered.deinit();
    try std.testing.expectEqualStrings(second_root, recovered.disk.?.root);
    try std.testing.expectEqualStrings("second window", recovered.getBackup(identifier).?.content);
    try std.testing.expectEqualStrings("first window", primary.getBackup(identifier).?.content);
}
