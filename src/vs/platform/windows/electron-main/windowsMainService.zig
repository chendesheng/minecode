// Port of src/vs/platform/windows/electron-main/windowsMainService.ts.
// One terminal process hosts one local window. Keep file spellings for
// goto handling and session identity. Resolve existing workspace folders
// against the process working directory. URI and remote launch requests
// are outside the local terminal command-line path.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// A terminal launch always has a working directory, so a command line with no
/// paths opens it as the workspace folder. Upstream `code` shows an empty
/// window instead. `--session` restores its own editor group and keeps the
/// empty-workspace fallback for a session file that does not exist yet.
pub fn appendDefaultPath(allocator: Allocator, paths: *std.ArrayList([]const u8), session_path: ?[]const u8) !void {
    if (paths.items.len != 0 or session_path != null) return;
    try paths.append(allocator, ".");
}

/// Splits the command-line paths into workspace folders (existing directories)
/// and files. A path that does not exist stays a file so opening it reports
/// the missing-file error instead of silently becoming a folder.
pub fn classifyPaths(
    allocator: Allocator,
    io: Io,
    cwd_path: []const u8,
    paths: []const []const u8,
    folders: *std.ArrayList([]u8),
    files: *std.ArrayList([]const u8),
) !void {
    const cwd = Io.Dir.cwd();
    for (paths) |path| {
        const stat = cwd.statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (stat) |info| {
            if (info.kind == .directory) {
                const folder = try std.fs.path.resolveAlloc(allocator, &.{ cwd_path, path });
                errdefer allocator.free(folder);
                try folders.append(allocator, folder);
                continue;
            }
        }
        try files.append(allocator, path);
    }
}

test "app: a path-less command line opens the current directory" {
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(std.testing.allocator);

    try appendDefaultPath(std.testing.allocator, &paths, null);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);
    try std.testing.expectEqualStrings(".", paths.items[0]);

    // An explicit path is never replaced.
    try appendDefaultPath(std.testing.allocator, &paths, null);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);

    // `--session` supplies its own editor group even without a path.
    var session_paths: std.ArrayList([]const u8) = .empty;
    defer session_paths.deinit(std.testing.allocator);
    try appendDefaultPath(std.testing.allocator, &session_paths, "session.json");
    try std.testing.expectEqual(@as(usize, 0), session_paths.items.len);
}

test "app: a path-less command line resolves the current directory as a folder" {
    const io = std.testing.io;
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = Io.Dir.cwd().realPath(io, &cwd_buffer) catch 0;
    const cwd_path = cwd_buffer[0..cwd_len];
    try std.testing.expect(cwd_len != 0);

    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(std.testing.allocator);
    try appendDefaultPath(std.testing.allocator, &paths, null);

    var folders: std.ArrayList([]u8) = .empty;
    defer {
        for (folders.items) |folder| std.testing.allocator.free(folder);
        folders.deinit(std.testing.allocator);
    }
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(std.testing.allocator);

    try classifyPaths(std.testing.allocator, io, cwd_path, paths.items, &folders, &files);
    try std.testing.expectEqual(@as(usize, 1), folders.items.len);
    try std.testing.expectEqual(@as(usize, 0), files.items.len);
    try std.testing.expect(std.fs.path.isAbsolute(folders.items[0]));
}
