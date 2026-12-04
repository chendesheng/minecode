// Port of
// `extensions/markdown-language-features/src/test/copyFile.test.ts`.
//
// All 15 upstream cases are kept: 8 `resolveCopyDestination` cases and 7
// `isSafeCopyDestination` cases. The file-system `stat` and
// `getWorkspaceFolder` inputs are injected callbacks, so the cases stay pure
// and create no files.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const copy_files = @import("../languageFeatures/copyFiles/copyFiles.zig");
const new_file_path_generator = @import("../languageFeatures/copyFiles/newFilePathGenerator.zig");

fn parse(arena: std.mem.Allocator, text: []const u8) !URI {
    return uri_mod.parse(arena, text);
}

const FixedFolder = struct {
    folder: URI,

    fn get(context: *const anyopaque, _: std.mem.Allocator, _: URI) ?URI {
        const self: *const @This() = @ptrCast(@alignCast(context));
        return self.folder;
    }
};

fn noWorkspace(_: *const anyopaque, _: std.mem.Allocator, _: URI) ?URI {
    return null;
}

const ProjectWorkspace = struct {
    folder: URI,

    fn get(context: *const anyopaque, _: std.mem.Allocator, uri: URI) ?URI {
        const self: *const @This() = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, uri.authority, "projects")) return null;
        if (!std.mem.eql(u8, uri.path, "/project") and
            !std.mem.startsWith(u8, uri.path, "/project/")) return null;
        return self.folder;
    }
};

fn resolve(
    arena: std.mem.Allocator,
    document_uri: URI,
    file_name: []const u8,
    dest: []const u8,
    get_folder: copy_files.GetWorkspaceFolder,
) !URI {
    return copy_files.resolveCopyDestination(arena, document_uri, file_name, dest, get_folder, .{});
}

const empty_test_fs = TestFs{ .entries = &.{} };

const TestFs = struct {
    /// Paths that exist; a trailing `@` marks a symbolic link/directory.
    entries: []const []const u8,

    fn stat(context: *const anyopaque, uri: URI) !copy_files.FileStat {
        const self: *const @This() = @ptrCast(@alignCast(context));
        for (self.entries) |entry| {
            const path = if (std.mem.endsWith(u8, entry, "@")) entry[0 .. entry.len - 1] else entry;
            if (!std.mem.eql(u8, path, uri.path)) continue;
            var kind: u32 = copy_files.FileType.directory;
            if (std.mem.endsWith(u8, entry, "@")) kind |= copy_files.FileType.symbolic_link;
            return .{ .type = kind };
        }
        return error.FileNotFound;
    }
};

test "resolveCopyDestination: Relative destinations should resolve next to document" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const folder = try parse(arena, "test://projects/project/");
    const context = FixedFolder{ .folder = folder };
    const get_folder = copy_files.GetWorkspaceFolder{ .context = &context, .get_fn = FixedFolder.get };

    try testing.expectEqualStrings("/project/sub/img.png", (try resolve(arena, document_uri, "img.png", "${fileName}", get_folder)).path);
    try testing.expectEqualStrings("/project/sub/img.png", (try resolve(arena, document_uri, "img.png", "./${fileName}", get_folder)).path);
    try testing.expectEqualStrings("/project/img.png", (try resolve(arena, document_uri, "img.png", "../${fileName}", get_folder)).path);
}

test "resolveCopyDestination: Destination starting with / should go to workspace root" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const folder = try parse(arena, "test://projects/project/");
    const context = FixedFolder{ .folder = folder };
    const get_folder = copy_files.GetWorkspaceFolder{ .context = &context, .get_fn = FixedFolder.get };

    try testing.expectEqualStrings("/project/img.png", (try resolve(arena, document_uri, "img.png", "/${fileName}", get_folder)).path);
}

test "resolveCopyDestination: If there is no workspace root, / should resolve to document dir" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const get_folder = copy_files.GetWorkspaceFolder{ .context = undefined, .get_fn = noWorkspace };

    try testing.expectEqualStrings("/project/sub/img.png", (try resolve(arena, document_uri, "img.png", "/${fileName}", get_folder)).path);
}

test "resolveCopyDestination: If path ends in /, we should automatically add the fileName" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const folder = try parse(arena, "test://projects/project/");
    const context = FixedFolder{ .folder = folder };
    const get_folder = copy_files.GetWorkspaceFolder{ .context = &context, .get_fn = FixedFolder.get };

    try testing.expectEqualStrings("/project/sub/images/img.png", (try resolve(arena, document_uri, "img.png", "images/", get_folder)).path);
    try testing.expectEqualStrings("/project/sub/img.png", (try resolve(arena, document_uri, "img.png", "./", get_folder)).path);
    try testing.expectEqualStrings("/project/img.png", (try resolve(arena, document_uri, "img.png", "/", get_folder)).path);
}

test "resolveCopyDestination: Basic transform" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const get_folder = copy_files.GetWorkspaceFolder{ .context = undefined, .get_fn = noWorkspace };

    try testing.expectEqualStrings("/project/sub/img.gif", (try resolve(arena, document_uri, "img.png", "${fileName/.png/.gif/}", get_folder)).path);
}

test "resolveCopyDestination: Transforms should support capture groups" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const get_folder = copy_files.GetWorkspaceFolder{ .context = undefined, .get_fn = noWorkspace };

    try testing.expectEqualStrings("/project/sub/png.img", (try resolve(arena, document_uri, "img.png", "${fileName/(.+)\\.(.+)/$2.$1/}", get_folder)).path);
}

test "resolveCopyDestination: Should support escaping snippet variables" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const get_folder = copy_files.GetWorkspaceFolder{ .context = undefined, .get_fn = noWorkspace };

    try testing.expectEqualStrings(
        "test://projects/project/sub/${fileName}",
        try uri_mod.format(arena, try resolve(arena, document_uri, "img.png", "\\${fileName}", get_folder)),
    );
    try testing.expectEqualStrings(
        "test://projects/project/sub/${fileName\\}",
        try uri_mod.format(arena, try resolve(arena, document_uri, "img.png", "${fileName\\}", get_folder)),
    );
}

test "resolveCopyDestination: Transforms should support escaped slashes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const get_folder = copy_files.GetWorkspaceFolder{ .context = undefined, .get_fn = noWorkspace };

    try testing.expectEqualStrings(
        "/project/sub/x/y.png",
        (try resolve(arena, document_uri, "img.png", "${fileName/(.+)/x\\/y/}.${fileExtName}", get_folder)).path,
    );
}

/// Upstream `isSafe` helper: resolve the destination then check it.
fn isSafe(
    arena: std.mem.Allocator,
    document_uri: URI,
    dest: []const u8,
    get_folder: copy_files.GetWorkspaceFolder,
    fs: copy_files.FileSystem,
) !bool {
    const destination = try resolve(arena, document_uri, "img.png", dest, get_folder);
    return copy_files.isSafeCopyDestination(arena, document_uri, destination, get_folder, fs);
}

test "isSafeCopyDestination: Allows destinations inside the workspace folder" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const folder = try parse(arena, "test://projects/project");
    const workspace = ProjectWorkspace{ .folder = folder };
    const get_folder = copy_files.GetWorkspaceFolder{ .context = &workspace, .get_fn = ProjectWorkspace.get };
    const fs = copy_files.FileSystem{ .context = &empty_test_fs, .stat_fn = TestFs.stat };

    try testing.expect(try isSafe(arena, document_uri, "${fileName}", get_folder, fs));
    try testing.expect(try isSafe(arena, document_uri, "../${fileName}", get_folder, fs));
    try testing.expect(try isSafe(arena, document_uri, "/images/", get_folder, fs));
    try testing.expect(try isSafe(arena, document_uri, "images/../../${fileName}", get_folder, fs));
}

test "isSafeCopyDestination: Rejects destinations outside the workspace folder" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const folder = try parse(arena, "test://projects/project");
    const workspace = ProjectWorkspace{ .folder = folder };
    const get_folder = copy_files.GetWorkspaceFolder{ .context = &workspace, .get_fn = ProjectWorkspace.get };
    const fs = copy_files.FileSystem{ .context = &empty_test_fs, .stat_fn = TestFs.stat };

    try testing.expect(!try isSafe(arena, document_uri, "../../${fileName}", get_folder, fs));
    try testing.expect(!try isSafe(arena, document_uri, "../../../AppData/settings.json", get_folder, fs));
    try testing.expect(!try isSafe(arena, document_uri, "/../${fileName}", get_folder, fs));
    try testing.expect(!try isSafe(arena, document_uri, "../../project-other/${fileName}", get_folder, fs));
}

test "isSafeCopyDestination: Rejects backslashes, which are separators on Windows but not on POSIX" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const folder = try parse(arena, "test://projects/project");
    const workspace = ProjectWorkspace{ .folder = folder };
    const get_folder = copy_files.GetWorkspaceFolder{ .context = &workspace, .get_fn = ProjectWorkspace.get };
    const fs = copy_files.FileSystem{ .context = &empty_test_fs, .stat_fn = TestFs.stat };

    try testing.expect(!try isSafe(arena, document_uri, "..\\..\\img.png", get_folder, fs));
    try testing.expect(!try isSafe(arena, document_uri, "../../project\\other/img.png", get_folder, fs));
    try testing.expect(!try isSafe(arena, document_uri, "images\\img.png", get_folder, fs));
}

test "isSafeCopyDestination: Rejects absolute destinations on another authority" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const folder = try parse(arena, "test://projects/project");
    const workspace = ProjectWorkspace{ .folder = folder };
    const get_folder = copy_files.GetWorkspaceFolder{ .context = &workspace, .get_fn = ProjectWorkspace.get };
    const fs = copy_files.FileSystem{ .context = &empty_test_fs, .stat_fn = TestFs.stat };

    try testing.expect(!try copy_files.isSafeCopyDestination(arena, document_uri, try parse(arena, "test://other/project/img.png"), get_folder, fs));
    try testing.expect(!try copy_files.isSafeCopyDestination(arena, document_uri, try parse(arena, "file:///project/img.png"), get_folder, fs));
}

test "isSafeCopyDestination: Without a workspace folder, only allows the document directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const get_folder = copy_files.GetWorkspaceFolder{ .context = undefined, .get_fn = noWorkspace };
    const fs = copy_files.FileSystem{ .context = &empty_test_fs, .stat_fn = TestFs.stat };

    try testing.expect(try isSafe(arena, document_uri, "${fileName}", get_folder, fs));
    try testing.expect(try isSafe(arena, document_uri, "images/", get_folder, fs));
    try testing.expect(!try isSafe(arena, document_uri, "../${fileName}", get_folder, fs));
}

test "isSafeCopyDestination: Rejects destinations through symbolic links or junctions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const folder = try parse(arena, "test://projects/project");
    const workspace = ProjectWorkspace{ .folder = folder };
    const get_folder = copy_files.GetWorkspaceFolder{ .context = &workspace, .get_fn = ProjectWorkspace.get };

    const entries = [_][]const u8{
        "/project/sub@",
        "/project/images",
        "/project/images/linked@",
        "/project/images/img.png@",
    };
    const test_fs = TestFs{ .entries = &entries };
    const fs = copy_files.FileSystem{ .context = &test_fs, .stat_fn = TestFs.stat };

    try testing.expect(!try isSafe(arena, document_uri, "${fileName}", get_folder, fs));
    try testing.expect(!try isSafe(arena, document_uri, "/images/linked/", get_folder, fs));
    try testing.expect(!try isSafe(arena, document_uri, "/images/${fileName}", get_folder, fs));
    try testing.expect(try isSafe(arena, document_uri, "/images/new/", get_folder, fs));
}

test "isSafeCopyDestination: Uses the path casing rules of the workspace folder" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const folder = try parse(arena, "test://projects/project");
    const document_uri = try uri_mod.joinPath(arena, try uri_mod.joinPath(arena, folder, "sub"), "readme.md");

    // The upstream case uses the real `vscode.workspace.getWorkspaceFolder`,
    // which follows the platform's path casing. This callback does the same:
    // case-insensitive on macOS/Windows, exact on Linux.
    const PlatformWorkspace = struct {
        folder: URI,
        const case_insensitive = builtin.os.tag != .linux;

        fn get(context: *const anyopaque, _: std.mem.Allocator, uri: URI) ?URI {
            const self: *const @This() = @ptrCast(@alignCast(context));
            if (!std.mem.eql(u8, uri.scheme, self.folder.scheme)) return null;
            if (!std.mem.eql(u8, uri.authority, self.folder.authority)) return null;
            const folder_path = uri_mod.trimTrailingSlash(self.folder.path);
            if (uri.path.len < folder_path.len) return null;
            const prefix = uri.path[0..folder_path.len];
            const matches = if (case_insensitive) std.ascii.eqlIgnoreCase(prefix, folder_path) else std.mem.eql(u8, prefix, folder_path);
            if (!matches) return null;
            if (uri.path.len > folder_path.len and uri.path[folder_path.len] != '/') return null;
            return self.folder;
        }
    };

    const workspace = PlatformWorkspace{ .folder = folder };
    const get_folder = copy_files.GetWorkspaceFolder{ .context = &workspace, .get_fn = PlatformWorkspace.get };
    const fs = copy_files.FileSystem{ .context = &empty_test_fs, .stat_fn = TestFs.stat };

    var uppercase_buffer: [512]u8 = undefined;
    if (folder.path.len > uppercase_buffer.len) return error.TestUnexpectedResult;
    for (folder.path, 0..) |ch, index| uppercase_buffer[index] = std.ascii.toUpper(ch);
    const uppercase_path = try std.fmt.allocPrint(arena, "{s}/img.png", .{uppercase_buffer[0..folder.path.len]});
    const destination = folder.withPath(uppercase_path);

    const actual = try copy_files.isSafeCopyDestination(arena, document_uri, destination, get_folder, fs);
    try testing.expectEqual(PlatformWorkspace.case_insensitive, actual);
}

test "copyFiles.destination: configured glob resolves the destination" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const folder = try parse(arena, "test://projects/project");
    const context = FixedFolder{ .folder = folder };
    const get_folder = copy_files.GetWorkspaceFolder{ .context = &context, .get_fn = FixedFolder.get };

    const destinations = [_]copy_files.DestinationEntry{
        .{ .glob = "/**/*.md", .dest = "images/${fileName}" },
        .{ .glob = "other/**", .dest = "ignored/${fileName}" },
    };
    const config = copy_files.getCopyFileConfiguration(&destinations, "nameIncrementally");
    try testing.expectEqual(copy_files.OverwriteBehavior.name_incrementally, config.overwrite_behavior);

    const resolved = (try new_file_path_generator.getConfiguredNewFilePath(
        arena,
        config,
        document_uri,
        "img.png",
        get_folder,
        &.{folder},
        .{},
    )).?;
    try testing.expectEqualStrings("/project/sub/images/img.png", resolved.path);
}

test "copyFiles.destination: document variables and time values" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try parse(arena, "test://projects/project/sub/readme.md");
    const folder = try parse(arena, "test://projects/project");
    const context = FixedFolder{ .folder = folder };
    const get_folder = copy_files.GetWorkspaceFolder{ .context = &context, .get_fn = FixedFolder.get };

    try testing.expectEqualStrings(
        "/project/sub/sub/readme.md",
        (try resolve(arena, document_uri, "img.png", "${documentRelativeDirName}/${documentFileName}", get_folder)).path,
    );
    try testing.expectEqualStrings(
        "/project/sub/0/1970-01-01T00:00:00.000Z",
        (try resolve(arena, document_uri, "img.png", "${unixTime}/${isoTime}", get_folder)).path,
    );
}
