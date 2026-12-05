// Port of `extensions/markdown-language-features/src/languageFeatures/copyFiles/copyFiles.ts`.
//
// The upstream module resolves the `markdown.copyFiles.destination` glob
// settings and checks that a destination stays inside the workspace. This port
// keeps those pure decisions:
// - workspace folders and `FileSystem.stat` are injected callbacks;
// - the resolved destination is returned as data instead of creating a file;
// - destination variable transforms use the bounded matcher in `snippets.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uri_mod = @import("../../util/uri.zig");
const URI = uri_mod.URI;
const snippets = @import("snippets.zig");

pub const OverwriteBehavior = enum {
    overwrite,
    name_incrementally,
};

pub const DestinationEntry = struct {
    glob: []const u8,
    dest: []const u8,
};

pub const CopyFileConfiguration = struct {
    destination: []const DestinationEntry,
    overwrite_behavior: OverwriteBehavior,
};

pub fn getCopyFileConfiguration(
    destination: []const DestinationEntry,
    overwrite_setting: ?[]const u8,
) CopyFileConfiguration {
    return .{
        .destination = destination,
        .overwrite_behavior = readOverwriteBehavior(overwrite_setting),
    };
}

pub fn readOverwriteBehavior(setting: ?[]const u8) OverwriteBehavior {
    if (setting) |value| {
        if (std.mem.eql(u8, value, "overwrite")) return .overwrite;
    }
    return .name_incrementally;
}

/// `parseGlob`: anchored globs are resolved against every workspace folder;
/// relative globs implicitly track `**`.
pub fn parseGlob(
    arena: Allocator,
    raw_glob: []const u8,
    workspace_folders: []const URI,
) ![]const []const u8 {
    var globs: std.ArrayList([]const u8) = .empty;
    errdefer globs.deinit(arena);

    if (std.mem.startsWith(u8, raw_glob, "/")) {
        for (workspace_folders) |folder| {
            const joined = try uri_mod.joinPath(arena, folder, raw_glob);
            try globs.append(arena, joined.path);
        }
        return globs.toOwnedSlice(arena);
    }

    if (!std.mem.startsWith(u8, raw_glob, "**")) {
        try globs.append(arena, try std.fmt.allocPrint(arena, "**/{s}", .{raw_glob}));
    } else {
        try globs.append(arena, try arena.dupe(u8, raw_glob));
    }
    return globs.toOwnedSlice(arena);
}

/// `vscode.workspace.getWorkspaceFolder(uri)?.uri`. The folder URI is
/// allocated from the caller's arena so it stays alive for the request.
pub const GetWorkspaceFolder = struct {
    context: *const anyopaque,
    get_fn: *const fn (*const anyopaque, Allocator, URI) ?URI,

    pub fn get(self: GetWorkspaceFolder, arena: Allocator, uri: URI) ?URI {
        return self.get_fn(self.context, arena, uri);
    }
};

/// `vscode.FileType` bit flags, for the injected `stat` callback.
pub const FileType = struct {
    pub const unknown: u32 = 0;
    pub const file: u32 = 1;
    pub const directory: u32 = 2;
    pub const symbolic_link: u32 = 64;
};

pub const FileStat = struct {
    type: u32,
};

pub const FileSystem = struct {
    context: *const anyopaque,
    stat_fn: *const fn (*const anyopaque, URI) anyerror!FileStat,

    pub fn stat(self: FileSystem, uri: URI) !FileStat {
        return self.stat_fn(self.context, uri);
    }
};

/// Checks that a copy destination does not leave the workspace, neither
/// lexically nor through symbolic links or junctions.
pub fn isSafeCopyDestination(
    arena: Allocator,
    document_uri: URI,
    destination: URI,
    get_workspace_folder: GetWorkspaceFolder,
    fs: FileSystem,
) !bool {
    const root = (try getCopyDestinationRoot(arena, document_uri, destination, get_workspace_folder)) orelse return false;

    const root_path = uri_mod.trimTrailingSlash(root.path);
    const relative_path = if (root_path.len >= destination.path.len) "" else destination.path[root_path.len..];
    // `\` separates paths on Windows but is a regular character on POSIX, so
    // reject it everywhere.
    if (std.mem.indexOfScalar(u8, relative_path, '\\') != null) return false;

    var current = root;
    var segments = std.mem.splitScalar(u8, relative_path, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0) continue;
        current = try uri_mod.joinPath(arena, current, segment);
        const stat = fs.stat(current) catch return true;
        if ((stat.type & FileType.symbolic_link) != 0) return false;
    }
    return true;
}

fn getCopyDestinationRoot(
    arena: Allocator,
    document_uri: URI,
    destination: URI,
    get_workspace_folder: GetWorkspaceFolder,
) !?URI {
    if (get_workspace_folder.get(arena, document_uri) != null) {
        // Uses the same path casing rules as the file system of the workspace.
        return get_workspace_folder.get(arena, destination);
    }

    const document_dir = try uri_mod.dirname(arena, document_uri);
    if (!std.mem.eql(u8, destination.scheme, document_dir.scheme)) return null;
    if (!std.mem.eql(u8, destination.authority, document_dir.authority)) return null;
    const prefix = try std.fmt.allocPrint(arena, "{s}/", .{uri_mod.trimTrailingSlash(document_dir.path)});
    if (!std.mem.startsWith(u8, destination.path, prefix)) return null;
    return document_dir;
}

pub const ResolveCopyDestinationOptions = struct {
    /// Milliseconds since the Unix epoch, used by `${unixTime}` and
    /// `${isoTime}`. The host passes `Date.now()`; tests leave it at 0.
    now_ms: i64 = 0,
};

pub fn resolveCopyDestination(
    arena: Allocator,
    document_uri: URI,
    file_name: []const u8,
    dest: []const u8,
    get_workspace_folder: GetWorkspaceFolder,
    options: ResolveCopyDestinationOptions,
) !URI {
    const resolved_dest = try resolveCopyDestinationSetting(arena, document_uri, file_name, dest, get_workspace_folder, options);

    if (std.mem.startsWith(u8, resolved_dest, "/")) {
        // Absolute path.
        return uri_mod.resolvePath(arena, document_uri, resolved_dest);
    }

    // Relative to document.
    const dir_name = try uri_mod.dirname(arena, document_uri);
    return uri_mod.resolvePath(arena, dir_name, resolved_dest);
}

fn relativeOrEmpty(arena: Allocator, from: []const u8, to: []const u8) ![]const u8 {
    const relative = try uri_mod.posixRelative(arena, from, to);
    return if (std.mem.eql(u8, relative, ".")) "" else relative;
}

fn resolveCopyDestinationSetting(
    arena: Allocator,
    document_uri: URI,
    file_name: []const u8,
    dest: []const u8,
    get_workspace_folder: GetWorkspaceFolder,
    options: ResolveCopyDestinationOptions,
) ![]const u8 {
    var out_dest = std.mem.trim(u8, dest, " \t\r\n");
    if (out_dest.len == 0) out_dest = "${fileName}";

    // Destinations that start with `/` implicitly go to the workspace root.
    if (std.mem.startsWith(u8, out_dest, "/")) {
        out_dest = try std.fmt.allocPrint(arena, "${{documentWorkspaceFolder}}/{s}", .{out_dest[1..]});
    }

    // Destinations that end with `/` implicitly need a file name.
    if (std.mem.endsWith(u8, out_dest, "/")) {
        out_dest = try std.fmt.allocPrint(arena, "{s}${{fileName}}", .{out_dest});
    }

    const document_dir_name = try uri_mod.dirname(arena, document_uri);
    const document_base_name = uri_mod.basename(document_uri.path);
    const document_ext_name = uri_mod.extname(document_uri);
    const workspace_folder = get_workspace_folder.get(arena, document_uri);

    const document_dir_for_relative = if (workspace_folder) |folder|
        try relativeOrEmpty(arena, folder.path, document_dir_name.path)
    else
        document_dir_name.path;
    const document_file_for_relative = if (workspace_folder) |folder|
        try relativeOrEmpty(arena, folder.path, document_uri.path)
    else
        document_uri.path;

    const base_without_ext = if (document_ext_name.len <= document_base_name.len)
        document_base_name[0 .. document_base_name.len - document_ext_name.len]
    else
        document_base_name;
    const file_ext = uri_mod.pathExtname(file_name);

    var vars = snippets.Variables.init(arena);
    try vars.put("documentDirName", document_dir_name.path);
    try vars.put("documentRelativeDirName", document_dir_for_relative);
    try vars.put("documentFileName", document_base_name);
    try vars.put("documentBaseName", base_without_ext);
    try vars.put("documentExtName", if (document_ext_name.len > 0) document_ext_name[1..] else "");
    try vars.put("documentFilePath", document_uri.path);
    try vars.put("documentRelativeFilePath", document_file_for_relative);
    try vars.put("documentWorkspaceFolder", (workspace_folder orelse document_dir_name).path);
    try vars.put("fileName", file_name);
    try vars.put("fileExtName", if (file_ext.len > 0) file_ext[1..] else "");
    try vars.put("unixTime", try std.fmt.allocPrint(arena, "{d}", .{options.now_ms}));
    try vars.put("isoTime", try formatIsoTime(arena, options.now_ms));

    return snippets.resolveVariables(arena, out_dest, &vars, true);
}

fn formatIsoTime(arena: Allocator, now_ms: i64) ![]const u8 {
    const clamped_ms: u64 = if (now_ms < 0) 0 else @intCast(now_ms);
    const seconds = clamped_ms / 1000;
    const millis = clamped_ms % 1000;
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = seconds };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    return std.fmt.allocPrint(
        arena,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z",
        .{
            year_day.year,
            month_day.month.numeric(),
            month_day.day_index + 1,
            day_seconds.getHoursIntoDay(),
            day_seconds.getMinutesIntoHour(),
            day_seconds.getSecondsIntoMinute(),
            millis,
        },
    );
}

const testing = std.testing;

test "copy files: parseGlob" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const relative = try parseGlob(arena, "images/**", &.{});
    try testing.expectEqualStrings("**/images/**", relative[0]);

    const folder = try uri_mod.parse(arena, "test://projects/project/");
    const anchored = try parseGlob(arena, "/images/**", &.{folder});
    try testing.expectEqualStrings("/project/images/**", anchored[0]);
}

test "copy files: destination variables and transforms" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try uri_mod.parse(arena, "test://projects/project/sub/readme.md");
    const folder = try uri_mod.parse(arena, "test://projects/project/");
    const Context = struct {
        folder: URI,
        fn get(context: *const anyopaque, _: Allocator, _: URI) ?URI {
            const self: *const @This() = @ptrCast(@alignCast(context));
            return self.folder;
        }
    };
    const context = Context{ .folder = folder };
    const get_folder = GetWorkspaceFolder{ .context = &context, .get_fn = Context.get };

    const absolute = try resolveCopyDestination(arena, document_uri, "img.png", "/images/${fileName}", get_folder, .{});
    try testing.expectEqualStrings("/project/images/img.png", absolute.path);

    const transformed = try resolveCopyDestination(arena, document_uri, "img.png", "${fileName/(.+)\\.(.+)/$2.$1/}", get_folder, .{});
    try testing.expectEqualStrings("/project/sub/png.img", transformed.path);
}
