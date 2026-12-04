// Port of the pure parts of
// `extensions/markdown-language-features/src/languageFeatures/copyFiles/newFilePathGenerator.ts`.
//
// `NewFilePathGenerator.getNewFilePath` combines the configured destination,
// the overwrite setting and the workspace trust policy, then asks the file
// system for the first available name. This port keeps the portable pieces as
// data: `findAvailablePath` takes an injected existence callback and returns
// the URI plus the overwrite flag, and `getConfiguredNewFilePath` resolves the
// configured glob. The trust check, default-path fallback and file creation
// (`WorkspaceEdit.createFile`) stay in the host consumer and are not
// implemented here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uri_mod = @import("../../util/uri.zig");
const URI = uri_mod.URI;
const copy_files = @import("copyFiles.zig");
const cancellation = @import("../../util/cancellation.zig");
const glob = @import("../../../../../vs/base/common/glob.zig");

pub const NewFile = struct {
    uri: URI,
    overwrite: bool,
};

pub const Exists = struct {
    context: *const anyopaque,
    exists_fn: *const fn (*const anyopaque, URI) anyerror!bool,

    pub fn exists(self: Exists, uri: URI) !bool {
        return self.exists_fn(self.context, uri);
    }
};

/// Inputs for `getNewFilePath`. The trust flag, workspace callbacks and
/// filesystem stat are injected so the host keeps ownership of its services.
pub const GetNewFilePathOptions = struct {
    config: copy_files.CopyFileConfiguration,
    get_workspace_folder: copy_files.GetWorkspaceFolder,
    workspace_folders: []const URI,
    is_trusted: bool,
    exists: Exists,
    fs: copy_files.FileSystem,
    now_ms: i64 = 0,
};

pub const NewFilePathGenerator = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    used_paths: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(allocator: Allocator) NewFilePathGenerator {
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *NewFilePathGenerator) void {
        self.used_paths.deinit(self.arena.allocator());
        self.arena.deinit();
        self.* = undefined;
    }

    /// Port of `NewFilePathGenerator.getNewFilePath`: resolve the configured
    /// destination (or `defaultPath` next to the document), then pick the first
    /// available name. In untrusted workspaces a destination outside the
    /// workspace falls back to the default path and is rejected when it leaves
    /// the workspace through a symlink or junction.
    pub fn getNewFilePath(
        self: *NewFilePathGenerator,
        arena: Allocator,
        document_uri: URI,
        file_name: []const u8,
        options: GetNewFilePathOptions,
        token: cancellation.CancellationToken,
    ) !?NewFile {
        const document_dir = try uri_mod.dirname(arena, document_uri);
        const default_path = try uri_mod.joinPath(arena, document_dir, file_name);
        const configured = try getConfiguredNewFilePath(
            arena,
            options.config,
            document_uri,
            file_name,
            options.get_workspace_folder,
            options.workspace_folders,
            .{ .now_ms = options.now_ms },
        );
        const desired_path = configured orelse default_path;

        if (options.is_trusted) {
            return self.findAvailablePath(arena, options.config, desired_path, options.exists, token);
        }

        // In untrusted workspaces, never write outside of the workspace.
        const desired_is_default = desired_path.equals(default_path);
        const candidates = [2]URI{ desired_path, default_path };
        const count: usize = if (desired_is_default) 1 else 2;
        for (candidates[0..count]) |candidate| {
            const new_file = (try self.findAvailablePath(arena, options.config, candidate, options.exists, token)) orelse return null;
            if (token.cancelled) return null;
            if (try copy_files.isSafeCopyDestination(arena, document_uri, new_file.uri, options.get_workspace_folder, options.fs)) {
                return new_file;
            }
        }
        return null;
    }

    pub fn findAvailablePath(
        self: *NewFilePathGenerator,
        arena: Allocator,
        config: copy_files.CopyFileConfiguration,
        desired_path: URI,
        exists: Exists,
        token: cancellation.CancellationToken,
    ) !?NewFile {
        const root = try uri_mod.dirname(arena, desired_path);
        const extension = uri_mod.pathExtname(desired_path.path);
        const base_name_with_ext = uri_mod.basename(desired_path.path);
        const base_name = if (extension.len <= base_name_with_ext.len)
            base_name_with_ext[0 .. base_name_with_ext.len - extension.len]
        else
            base_name_with_ext;

        var index: usize = 0;
        while (true) : (index += 1) {
            if (token.cancelled) return null;

            const name = if (index == 0)
                base_name
            else
                try std.fmt.allocPrint(arena, "{s}-{d}", .{ base_name, index });
            const file_name = try std.fmt.allocPrint(arena, "{s}{s}", .{ name, extension });
            const uri = try uri_mod.joinPath(arena, root, file_name);

            const key = try uri_mod.format(self.arena.allocator(), uri);
            if (self.used_paths.contains(key)) continue;

            if (config.overwrite_behavior == .overwrite) {
                // Try overwriting if it already exists.
                try self.used_paths.put(self.arena.allocator(), key, {});
                return .{ .uri = uri, .overwrite = true };
            }

            // Otherwise check the file system to see if it exists.
            if (try exists.exists(uri)) continue;
            try self.used_paths.put(self.arena.allocator(), key, {});
            return .{ .uri = uri, .overwrite = false };
        }
    }
};

/// `getConfiguredNewFilePath`: the first `markdown.copyFiles.destination`
/// entry whose glob matches the document path.
pub fn getConfiguredNewFilePath(
    arena: Allocator,
    config: copy_files.CopyFileConfiguration,
    document_uri: URI,
    file_name: []const u8,
    get_workspace_folder: copy_files.GetWorkspaceFolder,
    workspace_folders: []const URI,
    options: copy_files.ResolveCopyDestinationOptions,
) !?URI {
    for (config.destination) |entry| {
        const globs = try copy_files.parseGlob(arena, entry.glob, workspace_folders);
        for (globs) |raw_glob| {
            var expression = try glob.Expression.init(arena, &.{raw_glob}, .{});
            if (expression.matches(document_uri.path)) {
                return try copy_files.resolveCopyDestination(
                    arena,
                    document_uri,
                    file_name,
                    entry.dest,
                    get_workspace_folder,
                    options,
                );
            }
        }
    }
    return null;
}

const testing = std.testing;

test "new file path generator: overwrite and incremental names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Existing = struct {
        paths: []const []const u8,
        fn exists(context: *const anyopaque, uri: URI) !bool {
            const self: *const @This() = @ptrCast(@alignCast(context));
            for (self.paths) |path| {
                if (std.mem.eql(u8, path, uri.path)) return true;
            }
            return false;
        }
    };

    const document_uri = try uri_mod.parse(arena, "test://projects/project/sub/readme.md");
    const desired = try copy_files.resolveCopyDestination(arena, document_uri, "img.png", "${fileName}", .{
        .context = undefined,
        .get_fn = struct {
            fn get(_: *const anyopaque, _: Allocator, _: URI) ?URI {
                return null;
            }
        }.get,
    }, .{});

    const existing = Existing{ .paths = &.{ "/project/sub/img.png", "/project/sub/img-1.png" } };
    const exists = Exists{ .context = &existing, .exists_fn = Existing.exists };

    var generator = NewFilePathGenerator.init(testing.allocator);
    defer generator.deinit();

    const incremental = (try generator.findAvailablePath(arena, .{
        .destination = &.{},
        .overwrite_behavior = .name_incrementally,
    }, desired, exists, cancellation.noopToken)).?;
    try testing.expectEqualStrings("/project/sub/img-2.png", incremental.uri.path);
    try testing.expect(!incremental.overwrite);

    const overwrite = (try generator.findAvailablePath(arena, .{
        .destination = &.{},
        .overwrite_behavior = .overwrite,
    }, desired, exists, cancellation.noopToken)).?;
    // Overwrite mode takes the first unused name even though the file exists.
    try testing.expectEqualStrings("/project/sub/img.png", overwrite.uri.path);
    try testing.expect(overwrite.overwrite);
}

test "new file path generator: untrusted destinations fall back inside the workspace" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try uri_mod.parse(arena, "file:///workspace/docs/readme.md");
    const folder = try uri_mod.parse(arena, "file:///workspace");

    const Context = struct {
        folder: URI,
        fn get(_: *const anyopaque, _: Allocator, uri: URI) ?URI {
            if (!std.mem.eql(u8, uri.scheme, "file")) return null;
            if (!std.mem.eql(u8, uri.path, "/workspace") and !std.mem.startsWith(u8, uri.path, "/workspace/")) return null;
            return .{ .scheme = "file", .path = "/workspace" };
        }
    };
    const context = Context{ .folder = folder };
    const get_folder = copy_files.GetWorkspaceFolder{ .context = &context, .get_fn = Context.get };
    const exists = Exists{ .context = undefined, .exists_fn = struct {
        fn exists(_: *const anyopaque, _: URI) anyerror!bool {
            return false;
        }
    }.exists };
    const fs = copy_files.FileSystem{ .context = undefined, .stat_fn = struct {
        fn stat(_: *const anyopaque, _: URI) anyerror!copy_files.FileStat {
            return error.FileNotFound;
        }
    }.stat };

    var generator = NewFilePathGenerator.init(testing.allocator);
    defer generator.deinit();

    // A destination outside the workspace is rejected and the default path
    // next to the document is used instead.
    const outside = (try generator.getNewFilePath(arena, document_uri, "image.png", .{
        .config = .{
            .destination = &.{.{ .glob = "docs/**", .dest = "../../etc/${fileName}" }},
            .overwrite_behavior = .name_incrementally,
        },
        .get_workspace_folder = get_folder,
        .workspace_folders = &.{folder},
        .is_trusted = false,
        .exists = exists,
        .fs = fs,
    }, cancellation.noopToken)).?;
    try testing.expectEqualStrings("/workspace/docs/image.png", outside.uri.path);

    // A workspace-rooted destination is safe to create.
    const inside = (try generator.getNewFilePath(arena, document_uri, "image.png", .{
        .config = .{
            .destination = &.{.{ .glob = "docs/**", .dest = "/images/${fileName}" }},
            .overwrite_behavior = .name_incrementally,
        },
        .get_workspace_folder = get_folder,
        .workspace_folders = &.{folder},
        .is_trusted = false,
        .exists = exists,
        .fs = fs,
    }, cancellation.noopToken)).?;
    try testing.expectEqualStrings("/workspace/images/image.png", inside.uri.path);
}
