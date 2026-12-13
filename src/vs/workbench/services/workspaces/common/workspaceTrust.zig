// Port of the resource trust lookup/request boundary in
// src/vs/workbench/services/workspaces/common/workspaceTrust.ts.
// Selected workspace roots remain implicitly trusted for this window.
// Explicit local grants use the shared machine store. Canonical native paths
// replace the browser URI resolver. Restricted mode remains unported.
const std = @import("std");
const builtin = @import("builtin");
const std_uri = @import("../../../../base/common/stdUri.zig");
const storage_mod = @import("../../../../platform/storage/common/storage.zig");
const WorkspaceContextService = @import("workspaceContextService.zig").WorkspaceContextService;

extern "kernel32" fn GetLongPathNameW([*:0]const u16, [*]u16, u32) callconv(.winapi) u32;

pub fn canonicalPath(io: std.Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const resolved = try std.Io.Dir.cwd().realPathFileAlloc(io, path, arena);
    if (builtin.os.tag != .windows or std.mem.indexOfScalar(u8, resolved, '~') == null) return resolved;

    // Zig's Windows real path can retain DOS 8.3 components. Git records
    // long paths for linked worktrees, even when the workspace uses an alias.
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(arena, resolved);
    const buffer = try arena.alloc(u16, std.os.windows.PATH_MAX_WIDE);
    const len = GetLongPathNameW(wide.ptr, buffer.ptr, @intCast(buffer.len));
    if (len == 0 or len >= buffer.len) return resolved;
    return std.unicode.wtf16LeToWtf8Alloc(arena, buffer[0..len]);
}

const storage_key = "content.trust.model.key";
const Entry = struct { uri: std_uri.Components, trusted: bool };
const TrustInfo = struct { uriTrustInfo: []const Entry = &.{} };

fn fileUri(path: []const u8) std.Uri {
    return .{ .scheme = "file", .path = .{ .raw = path } };
}

pub const WorkspaceTrustManagementService = struct {
    io: std.Io,
    workspace: *WorkspaceContextService,
    storage: ?storage_mod.IStorageService = null,

    pub fn isWorkspaceTrusted(_: WorkspaceTrustManagementService) bool {
        return true;
    }

    pub fn getUriTrustInfo(self: WorkspaceTrustManagementService, allocator: std.mem.Allocator, resource: std.Uri) !bool {
        if (!std.mem.eql(u8, resource.scheme, "file")) return false;
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const path = try std_uri.fsPath(resource, a);
        const canonical = canonicalPath(self.io, a, path) catch return false;
        return self.isTrustedPath(a, canonical);
    }

    pub fn isInsideWorkspace(self: WorkspaceTrustManagementService, arena: std.mem.Allocator, canonical: []const u8) !bool {
        for (self.workspace.getWorkspace().folders.items) |folder| {
            const root = canonicalPath(self.io, arena, folder.resource) catch continue;
            if (try std_uri.isEqualOrParent(fileUri(canonical), fileUri(root), arena, builtin.os.tag == .windows)) return true;
        }
        return false;
    }

    fn loadTrustInfo(self: WorkspaceTrustManagementService, arena: std.mem.Allocator) !TrustInfo {
        const storage = self.storage orelse return .{};
        const raw = storage.get(storage_key, .application_shared, null) orelse return .{};
        return std.json.parseFromSliceLeaky(TrustInfo, arena, raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .{},
        };
    }

    // Compare the resolved resource with the original grant. Resolving the
    // saved path again could follow a replacement symlink outside that grant.
    pub fn isTrustedPath(self: WorkspaceTrustManagementService, arena: std.mem.Allocator, canonical: []const u8) !bool {
        if (try self.isInsideWorkspace(arena, canonical)) return true;
        const info = try self.loadTrustInfo(arena);
        for (info.uriTrustInfo) |entry| {
            const uri = entry.uri;
            if (!entry.trusted or !std.mem.eql(u8, uri.scheme, "file") or uri.path.len == 0) continue;
            if (uri.authority.len != 0 and builtin.os.tag != .windows) continue;
            const root = try std_uri.fsPath(.{ .scheme = uri.scheme, .host = .{ .raw = uri.authority }, .path = .{ .raw = uri.path } }, arena);
            if (!std.fs.path.isAbsolute(root)) continue;
            if (try std_uri.isEqualOrParent(fileUri(canonical), fileUri(root), arena, builtin.os.tag == .windows)) return true;
        }
        return false;
    }

    /// Local affirmative branch of completeResourcesTrustRequest / setUrisTrust.
    /// The displayed canonical path is the only grant, never its parent.
    pub fn grantTrust(self: WorkspaceTrustManagementService, arena: std.mem.Allocator, canonical: []const u8) !void {
        const storage = self.storage orelse return error.StorageUnavailable;
        const resolved = try canonicalPath(self.io, arena, canonical);
        if (!std.mem.eql(u8, resolved, canonical)) return error.ResourceChanged;
        if (try self.isTrustedPath(arena, canonical)) return;
        const info = try self.loadTrustInfo(arena);
        const entries = try arena.alloc(Entry, info.uriTrustInfo.len + 1);
        @memcpy(entries[0..info.uriTrustInfo.len], info.uriTrustInfo);
        const uri = try std_uri.fileUriComponents(arena, fileUri(canonical), .components);
        entries[info.uriTrustInfo.len] = .{
            .uri = .{ .scheme = uri.scheme, .authority = try std_uri.authority(uri, arena), .path = try std_uri.path(uri, arena) },
            .trusted = true,
        };
        const value = try std.json.Stringify.valueAlloc(arena, TrustInfo{ .uriTrustInfo = entries }, .{});
        try storage.store(storage_key, .{ .string = value }, .application_shared, .machine);
    }

    pub fn requestResourcesTrust(self: WorkspaceTrustManagementService, allocator: std.mem.Allocator, resource: std.Uri) !?bool {
        if (try self.getUriTrustInfo(allocator, resource)) return true;
        return null;
    }
};

test "Workspace trust: a Windows short path includes the long path of a linked worktree" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const win = struct {
        extern "kernel32" fn GetShortPathNameW([*:0]const u16, [*]u16, u32) callconv(.winapi) u32;
    };
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "workspace folder/linked");
    try tmp.dir.createDirPath(io, "workspace folder-other");
    const root = try tmp.dir.realPathFileAlloc(io, "workspace folder", a);
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(a, root);
    const buffer = try a.alloc(u16, std.os.windows.PATH_MAX_WIDE);
    const len = win.GetShortPathNameW(wide.ptr, buffer.ptr, @intCast(buffer.len));
    if (len == 0 or len >= buffer.len) return error.SkipZigTest;
    const short = try std.unicode.wtf16LeToWtf8Alloc(a, buffer[0..len]);
    if (std.ascii.eqlIgnoreCase(root, short)) return error.SkipZigTest; // Short names disabled on this volume.
    const context = try WorkspaceContextService.initWithFolders(a, "test", &.{short});
    defer context.deinit();
    const service: WorkspaceTrustManagementService = .{ .io = io, .workspace = context };
    const linked = try tmp.dir.realPathFileAlloc(io, "workspace folder/linked", a);
    const sibling = try tmp.dir.realPathFileAlloc(io, "workspace folder-other", a);
    try std.testing.expect(try service.getUriTrustInfo(a, .{ .scheme = "file", .path = .{ .raw = linked } }));
    try std.testing.expect(!try service.getUriTrustInfo(a, .{ .scheme = "file", .path = .{ .raw = sibling } }));
}

test "Workspace trust: only selected canonical roots and descendants are trusted" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/child");
    try tmp.dir.createDirPath(io, "repo-other");
    const root = try tmp.dir.realPathFileAlloc(io, "repo", a);
    defer a.free(root);
    const child = try tmp.dir.realPathFileAlloc(io, "repo/child", a);
    defer a.free(child);
    const sibling = try tmp.dir.realPathFileAlloc(io, "repo-other", a);
    defer a.free(sibling);
    const context = try WorkspaceContextService.initWithFolders(a, "test", &.{root});
    defer context.deinit();
    const service: WorkspaceTrustManagementService = .{ .io = io, .workspace = context };
    try std.testing.expect(try service.getUriTrustInfo(a, .{ .scheme = "file", .path = .{ .raw = root } }));
    try std.testing.expect(try service.getUriTrustInfo(a, .{ .scheme = "file", .path = .{ .raw = child } }));
    try std.testing.expect(!(try service.getUriTrustInfo(a, .{ .scheme = "file", .path = .{ .raw = sibling } })));
    try std.testing.expect((try service.requestResourcesTrust(a, .{ .scheme = "file", .path = .{ .raw = sibling } })) == null);
}
