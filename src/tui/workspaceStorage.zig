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
