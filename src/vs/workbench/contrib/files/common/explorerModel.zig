// Port of `src/vs/workbench/contrib/files/common/explorerModel.ts`.
//
// Terminal adaptation: upstream `ExplorerItem` uses `URI`, `IFileService` and
// configuration services. This local tree uses canonical paths and the
// disk provider's path casing policy. Children are resolved with std.Io.Dir,
// and the sort order is a small enum. The tree/merge/rename/move/find
// behavior and names follow upstream.

const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const files = @import("../../../../platform/files/common/files.zig");
const workspace_context = @import("../../../services/workspaces/common/workspaceContextService.zig");
const WorkspaceContextService = workspace_context.WorkspaceContextService;

// DiskFileSystemProvider.capabilities advertises PathCaseSensitive on Linux.
pub const ignore_path_case = @import("builtin").os.tag != .linux;
const separators = if (std.fs.path.sep == '/') "/" else "/\\";

pub const SortOrder = enum {
    Default,
    Mixed,
    FilesFirst,
    Type,
    Modified,
};

/// Terminal equivalent of upstream `ExplorerItem | ExplorerItem[]` tree input:
/// a single folder workspace uses the root item (its children are the top-level
/// rows), while a multi-root workspace uses the roots as the input rows.
pub const ExplorerInput = union(enum) {
    folder: *ExplorerItem,
    roots: []*ExplorerItem,
};

/// The file-type flags upstream passes into the `ExplorerItem` constructor
/// from a `FileStat` (`raw.isDirectory`, `raw.isSymbolicLink`,
/// `!raw.isFile && !raw.isDirectory`).
pub const EntryType = struct {
    is_directory: bool,
    is_symbolic_link: bool = false,
    unknown: bool = false,

    /// Maps upstream `FileType` bits to the constructor flags.
    pub fn fromFileType(file_type: u8) EntryType {
        const is_directory = files.FileType.isDirectory(file_type);
        return .{
            .is_directory = is_directory,
            .is_symbolic_link = files.FileType.isSymbolicLink(file_type),
            .unknown = !files.FileType.isFile(file_type) and !is_directory,
        };
    }
};

/// Resolves one directory entry to `FileType` bits like upstream
/// `DiskFileSystemProvider.readdir`: a symbolic link reports the type of its
/// target and keeps the `SymbolicLink` bit; a link whose target cannot be
/// resolved reports `Unknown | SymbolicLink`, matching upstream's dangling
/// link handling.
pub fn entryFileType(io: Io, allocator: Allocator, parent: []const u8, entry: Io.Dir.Entry) u8 {
    return switch (entry.kind) {
        .file => files.FileType.File,
        .directory => files.FileType.Directory,
        .sym_link => blk: {
            const path = std.fs.path.join(allocator, &.{ parent, entry.name }) catch
                break :blk files.FileType.Unknown | files.FileType.SymbolicLink;
            defer allocator.free(path);
            const info = Io.Dir.cwd().statFile(io, path, .{}) catch
                break :blk files.FileType.Unknown | files.FileType.SymbolicLink;
            break :blk switch (info.kind) {
                .file => files.FileType.File | files.FileType.SymbolicLink,
                .directory => files.FileType.Directory | files.FileType.SymbolicLink,
                else => files.FileType.Unknown | files.FileType.SymbolicLink,
            };
        },
        else => files.FileType.Unknown,
    };
}

pub const ExplorerItem = struct {
    allocator: Allocator,
    resource: []u8,
    name: []u8,
    parent: ?*ExplorerItem,
    is_directory: bool,
    is_symbolic_link: bool,
    is_directory_resolved: bool = false,
    mtime: i64 = 0,
    unknown: bool = false,
    /// Set by `FilesFilter.filter` when the item is hidden by an exclude
    /// pattern or ignore file. Explorer views use it to keep a hidden parent
    /// chain hidden without re-evaluating every ancestor.
    is_excluded: bool = false,
    children: std.array_list.Managed(*ExplorerItem),

    pub fn create(
        allocator: Allocator,
        resource: []const u8,
        name: []const u8,
        parent: ?*ExplorerItem,
        is_directory: bool,
    ) !*ExplorerItem {
        const item = try allocator.create(ExplorerItem);
        errdefer allocator.destroy(item);
        const resource_copy = try allocator.dupe(u8, resource);
        errdefer allocator.free(resource_copy);
        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        item.* = .{
            .allocator = allocator,
            .resource = resource_copy,
            .name = name_copy,
            .parent = parent,
            .is_directory = is_directory,
            .is_symbolic_link = false,
            .children = std.array_list.Managed(*ExplorerItem).init(allocator),
        };
        return item;
    }

    /// Creates an item from resolved `FileType` bits. `create` keeps the
    /// plain directory flag for callers that already know the type; directory
    /// listing goes through here so symbolic links get the target's type and
    /// keep the `SymbolicLink` flag, like upstream `readdir` + `ExplorerItem`.
    pub fn createWithFileType(
        allocator: Allocator,
        resource: []const u8,
        name: []const u8,
        parent: ?*ExplorerItem,
        file_type: u8,
    ) !*ExplorerItem {
        const entry_type = EntryType.fromFileType(file_type);
        const item = try create(allocator, resource, name, parent, entry_type.is_directory);
        item.is_symbolic_link = entry_type.is_symbolic_link;
        item.unknown = entry_type.unknown;
        return item;
    }

    pub fn destroy(self: *ExplorerItem) void {
        for (self.children.items) |child| child.destroy();
        self.children.deinit();
        const allocator = self.allocator;
        allocator.free(self.resource);
        allocator.free(self.name);
        allocator.destroy(self);
    }

    pub fn root(self: *ExplorerItem) *ExplorerItem {
        var item = self;
        while (item.parent) |parent| item = parent;
        return item;
    }

    pub fn getChild(self: *const ExplorerItem, name: []const u8) ?*ExplorerItem {
        for (self.children.items) |child| {
            if (files.pathEqual(child.name, name, ignore_path_case)) return child;
        }
        return null;
    }

    pub fn addChild(self: *ExplorerItem, child: *ExplorerItem) !void {
        if (child.parent) |old_parent| old_parent.removeChild(child);
        child.parent = self;
        try child.updateResourceRecursive();
        try self.children.append(child);
    }

    pub fn removeChild(self: *ExplorerItem, child: *ExplorerItem) void {
        for (self.children.items, 0..) |candidate, index| {
            if (candidate == child) {
                _ = self.children.orderedRemove(index);
                return;
            }
        }
    }

    pub fn move(self: *ExplorerItem, new_parent: *ExplorerItem) !void {
        try new_parent.addChild(self);
    }

    pub fn rename(self: *ExplorerItem, new_name: []const u8) !void {
        const parent = self.parent;
        if (parent) |value| value.removeChild(self);

        const name_copy = try self.allocator.dupe(u8, new_name);
        self.allocator.free(self.name);
        self.name = name_copy;

        if (parent) |value| {
            try value.addChild(self);
        } else {
            try self.updateResourceRecursive();
        }
    }

    fn updateResourceRecursive(self: *ExplorerItem) !void {
        var new_resource: []u8 = undefined;
        if (self.parent) |parent| {
            if (self.name.len == 0) {
                new_resource = try self.allocator.dupe(u8, parent.resource);
            } else {
                new_resource = try std.fs.path.join(self.allocator, &.{ parent.resource, self.name });
            }
        } else {
            new_resource = try self.allocator.dupe(u8, self.name);
        }
        self.allocator.free(self.resource);
        self.resource = new_resource;

        for (self.children.items) |child| try child.updateResourceRecursive();
    }

    /// Resolves the directory's direct children from disk. This mirrors
    /// `fetchChildren`, including the resolved flag and sorting.
    pub fn fetchChildren(self: *ExplorerItem, io: Io, sort_order: SortOrder) !void {
        if (!self.is_directory or self.is_directory_resolved) return;

        var dir = Io.Dir.cwd().openDir(io, self.resource, .{ .iterate = true }) catch {
            self.is_directory_resolved = true;
            return;
        };
        defer dir.close(io);

        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            const path = try std.fs.path.join(self.allocator, &.{ self.resource, entry.name });
            defer self.allocator.free(path);
            const child = try ExplorerItem.createWithFileType(
                self.allocator,
                path,
                entry.name,
                self,
                entryFileType(io, self.allocator, self.resource, entry),
            );
            try self.children.append(child);
        }

        self.sortChildren(sort_order);
        self.is_directory_resolved = true;
    }

    pub fn sortChildren(self: *ExplorerItem, sort_order: SortOrder) void {
        support_sort.stable(*ExplorerItem, self.children.items, sort_order, lessThan);
    }

    fn lessThan(order: SortOrder, a: *ExplorerItem, b: *ExplorerItem) bool {
        if (order != .Mixed and a.is_directory != b.is_directory) {
            return a.is_directory;
        }
        if (order == .Type and !a.is_directory and !b.is_directory) {
            const a_extension = std.fs.path.extension(a.name);
            const b_extension = std.fs.path.extension(b.name);
            if (!std.ascii.eqlIgnoreCase(a_extension, b_extension)) {
                return std.ascii.lessThanIgnoreCase(a_extension, b_extension);
            }
        }
        return std.ascii.lessThanIgnoreCase(a.name, b.name);
    }

    pub fn find(self: *ExplorerItem, resource: []const u8) ?*ExplorerItem {
        const path = std.mem.trimEnd(u8, resource, separators);
        const base = std.mem.trimEnd(u8, self.resource, separators);
        if (resource.len == 0) return null;
        if (!files.pathEqual(path, base, ignore_path_case) and !files.isParent(resource, self.resource, ignore_path_case)) return null;
        return self.findByPath(path, base.len);
    }

    fn findByPath(self: *ExplorerItem, path: []const u8, index: usize) ?*ExplorerItem {
        if (files.pathEqual(std.mem.trimEnd(u8, self.resource, separators), path, ignore_path_case)) return self;
        if (!self.is_directory) return null;
        var names = std.mem.tokenizeAny(u8, path[index..], separators);
        const child = self.getChild(names.next() orelse return null) orelse return null;
        return child.findByPath(path, index + names.index);
    }

    pub fn forgetChildren(self: *ExplorerItem) void {
        for (self.children.items) |child| child.destroy();
        self.children.clearRetainingCapacity();
        self.is_directory_resolved = false;
    }
};

/// Port of `NewExplorerItem` from `explorerModel.ts`: a placeholder child
/// whose empty name and resolved-directory state keep it out of disk reads
/// until the inline edit commits.
pub const NewExplorerItem = struct {
    pub fn create(allocator: Allocator, parent: *ExplorerItem, is_directory: bool) !*ExplorerItem {
        const item = try ExplorerItem.create(allocator, "", "", parent, is_directory);
        item.is_directory_resolved = true;
        return item;
    }
};

pub const ExplorerModel = struct {
    allocator: Allocator,
    io: Io,
    context: *WorkspaceContextService,
    roots: std.array_list.Managed(*ExplorerItem),

    pub fn init(allocator: Allocator, io: Io, context: *WorkspaceContextService) !*ExplorerModel {
        const self = try allocator.create(ExplorerModel);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .context = context,
            .roots = std.array_list.Managed(*ExplorerItem).init(allocator),
        };

        for (context.getWorkspace().folders.items) |folder| {
            try self.roots.append(try ExplorerItem.create(
                allocator,
                folder.resource,
                folder.name,
                null,
                true,
            ));
        }
        return self;
    }

    pub fn deinit(self: *ExplorerModel) void {
        for (self.roots.items) |root| root.destroy();
        self.roots.deinit();
        self.allocator.destroy(self);
    }

    pub fn findAll(self: *ExplorerModel, allocator: Allocator, resource: []const u8) ![]*ExplorerItem {
        var result = std.array_list.Managed(*ExplorerItem).init(allocator);
        errdefer result.deinit();
        for (self.roots.items) |root| {
            if (root.find(resource)) |item| try result.append(item);
        }
        return result.toOwnedSlice();
    }

    pub fn findClosest(self: *ExplorerModel, resource: []const u8) ?*ExplorerItem {
        const folder = self.context.getWorkspaceFolder(resource) orelse return null;
        for (self.roots.items) |root| {
            if (std.mem.eql(u8, root.resource, folder.resource)) {
                return root.find(resource);
            }
        }
        return null;
    }
};
