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

/// Local subset of WindowsMainService.getPathsToOpen. Strings and lists
/// borrow the launch arena, or the previous window's state during reload.
pub const PathsToOpen = struct {
    pub const File = struct {
        path: []const u8,
        selection: ?struct { line: usize, column: usize } = null,
        force_text: bool = false,
    };
    pub const Diff = struct { original: []const u8, modified: []const u8 };
    pub const Merge = struct {
        input1: []const u8,
        input2: []const u8,
        base: []const u8,
        result: []const u8,

        /// The terminal merge editor needs a file-backed document even for
        /// a new output. Never truncate an output supplied by another writer.
        pub fn ensureResultFile(self: Merge, io: Io) !void {
            const cwd = Io.Dir.cwd();
            if (cwd.statFile(io, self.result, .{}) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            }) |_| return;
            const file = cwd.createFile(io, self.result, .{ .exclusive = true }) catch |err| switch (err) {
                error.PathAlreadyExists => return,
                else => return err,
            };
            file.close(io);
        }
    };
    pub const Options = struct { editor: bool = false, goto: bool = false, diff: bool = false, merge: bool = false };

    empty_window_id: []const u8,
    folders: []const []const u8,
    files: []const File = &.{},
    diff: ?Diff = null,
    merge: ?Merge = null,

    pub fn extractPathsFromCLI(arena: Allocator, io: Io, paths: []const []const u8, options: Options) !PathsToOpen {
        var cwd_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const cwd_len = Io.Dir.cwd().realPath(io, &cwd_buffer) catch 0;
        const cwd = cwd_buffer[0..cwd_len];
        var folders: std.ArrayList([]u8) = .empty;
        var files: std.ArrayList(File) = .empty;
        try classifyPaths(arena, io, cwd, paths, options, &folders, &files);
        if (options.editor and folders.items.len != 0) return error.ExpectedFile;
        var request = PathsToOpen{
            .empty_window_id = try emptyWindowId(arena, cwd, paths),
            .folders = folders.items,
            .files = files.items,
        };
        // Minecode's single terminal opens mixed folder/file requests as
        // ordinary editors. A comparison requires exactly its operands.
        if (request.folders.len == 0) {
            if (options.diff and request.files.len == 2) {
                request.diff = .{ .original = request.files[0].path, .modified = request.files[1].path };
            } else if (options.merge and request.files.len == 4) {
                request.merge = .{ .input1 = request.files[0].path, .input2 = request.files[1].path, .base = request.files[2].path, .result = request.files[3].path };
            }
        }
        return request;
    }

    // Minecode identifies a folderless window by the original invocation.
    // Reload can remove the last folder, so retain this even on folder opens.
    fn emptyWindowId(arena: Allocator, cwd: []const u8, paths: []const []const u8) ![]const u8 {
        var hash = std.hash.Wyhash.init(0);
        hash.update(cwd);
        for (paths) |path| {
            hash.update("\x00");
            hash.update(path);
        }
        return std.fmt.allocPrint(arena, ".minecode-window-{x}", .{hash.final()});
    }

    pub fn storageIdentity(self: PathsToOpen, session: ?[]const u8) ?[]const u8 {
        return session orelse if (self.folders.len == 0) self.empty_window_id else null;
    }

    pub fn forReload(self: PathsToOpen, restored_folders: []const []const u8) PathsToOpen {
        return .{ .empty_window_id = self.empty_window_id, .folders = restored_folders };
    }
};

/// Splits the command-line paths into workspace folders (existing directories)
/// and files. A path that does not exist stays a file so opening it reports
/// the missing-file error instead of silently becoming a folder.
fn classifyPaths(
    allocator: Allocator,
    io: Io,
    cwd_path: []const u8,
    paths: []const []const u8,
    options: PathsToOpen.Options,
    folders: *std.ArrayList([]u8),
    files: *std.ArrayList(PathsToOpen.File),
) !void {
    const cwd = Io.Dir.cwd();
    for (paths) |operand| {
        const extpath = @import("../../../base/common/extpath.zig");
        // doResolveFilePath extracts the location before checking for a
        // directory. Joined paths live for the entire launch arena.
        const parsed: extpath.LineAndColumn = if (options.goto)
            try extpath.parseLineAndColumnAware(allocator, operand)
        else
            .{ .path = operand };
        const path = parsed.path;
        if (path.len == 0 and options.goto) return error.InvalidGotoArgument;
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
        const line = parsed.line orelse 0;
        try files.append(allocator, .{
            .path = path,
            .selection = if (stat != null and line != 0)
                .{ .line = line, .column = @max(parsed.column orelse 1, 1) }
            else
                null,
            .force_text = options.editor,
        });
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
    var files: std.ArrayList(PathsToOpen.File) = .empty;
    defer files.deinit(std.testing.allocator);

    try classifyPaths(std.testing.allocator, io, cwd_path, paths.items, .{}, &folders, &files);
    try std.testing.expectEqual(@as(usize, 1), folders.items.len);
    try std.testing.expectEqual(@as(usize, 0), files.items.len);
    try std.testing.expect(std.fs.path.isAbsolute(folders.items[0]));
}

test "local launch keeps missing file operands and consumes comparisons once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const files = [_][]const u8{ "before.txt", "after.txt", "base.txt", "result.txt" };
    const diff = try PathsToOpen.extractPathsFromCLI(a, io, files[0..2], .{ .diff = true });
    try std.testing.expectEqualStrings(files[0], diff.diff.?.original);
    try std.testing.expectEqualStrings(files[1], diff.diff.?.modified);
    const merge = try PathsToOpen.extractPathsFromCLI(a, io, &files, .{ .merge = true });
    try std.testing.expectEqualStrings(files[0], merge.merge.?.input1);
    try std.testing.expectEqualStrings(files[1], merge.merge.?.input2);
    try std.testing.expectEqualStrings(files[2], merge.merge.?.base);
    try std.testing.expectEqualStrings(files[3], merge.merge.?.result);
    for ([_]PathsToOpen{ diff, merge }) |request| {
        const reload = request.forReload(&.{"restored"});
        try std.testing.expect(reload.diff == null and reload.merge == null);
        try std.testing.expectEqual(0, reload.files.len);
        try std.testing.expectEqualStrings("restored", reload.folders[0]);
        try std.testing.expect(reload.storageIdentity(null) == null);
        try std.testing.expectEqualStrings("explicit", reload.storageIdentity("explicit").?);
        try std.testing.expectEqualStrings(request.storageIdentity(null).?, reload.forReload(&.{}).storageIdentity(null).?);
    }
    const mixed = try PathsToOpen.extractPathsFromCLI(a, io, &.{ ".", "a", "b" }, .{ .diff = true });
    try std.testing.expectEqual(1, mixed.folders.len);
    try std.testing.expectEqual(2, mixed.files.len);
    try std.testing.expect(mixed.diff == null);
    try std.testing.expectError(error.ExpectedFile, PathsToOpen.extractPathsFromCLI(a, io, &.{"."}, .{ .editor = true }));
}

test "local launch creates a merge result only on open and preserves existing data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const result = try std.fs.path.join(a, &.{ dir, "result.txt" });
    const request = try PathsToOpen.extractPathsFromCLI(a, io, &.{ "left", "right", "base", result }, .{ .merge = true });
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "result.txt", .{}));
    try request.merge.?.ensureResultFile(io);
    try std.testing.expectEqual(0, (try tmp.dir.statFile(io, "result.txt", .{})).size);
    try tmp.dir.writeFile(io, .{ .sub_path = "result.txt", .data = "resolved" });
    try request.merge.?.ensureResultFile(io);
    try std.testing.expectEqualStrings("resolved", try tmp.dir.readFile(io, "result.txt", &buffer));
}

test "local launch resolves goto before classifying folders and keeps one-based file selections" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "text" });
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const file_path = try std.fs.path.join(a, &.{ dir, "file.txt" });
    const paths = [_][]const u8{
        try std.mem.concat(a, u8, &.{ dir, ":2" }),
        try std.mem.concat(a, u8, &.{ file_path, ":33:34" }),
        try std.mem.concat(a, u8, &.{ file_path, ":7" }),
        try std.mem.concat(a, u8, &.{ file_path, ":4:0" }),
        try std.mem.concat(a, u8, &.{ file_path, ":0:4" }),
    };
    const request = try PathsToOpen.extractPathsFromCLI(a, io, &paths, .{ .goto = true });
    try std.testing.expectEqual(1, request.folders.len);
    try std.testing.expectEqual(4, request.files.len);
    for (request.files) |file| try std.testing.expectEqualStrings(file_path, file.path);
    try std.testing.expectEqual(33, request.files[0].selection.?.line);
    try std.testing.expectEqual(34, request.files[0].selection.?.column);
    try std.testing.expectEqual(7, request.files[1].selection.?.line);
    try std.testing.expectEqual(1, request.files[1].selection.?.column);
    try std.testing.expectEqual(1, request.files[2].selection.?.column);
    try std.testing.expect(request.files[3].selection == null);
    const alternate = try PathsToOpen.extractPathsFromCLI(a, io, &.{ paths[0], file_path, paths[2], paths[3], paths[4] }, .{ .goto = true });
    try std.testing.expect(!std.mem.eql(u8, request.empty_window_id, alternate.empty_window_id));
}
