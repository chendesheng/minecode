// Port of the resource trust lookup/request boundary in
// src/vs/workbench/services/workspaces/common/workspaceTrust.ts.
// Minecode currently initializes the local extension host with a trusted
// workspace. Only the selected workspace roots and their canonical local
// descendants inherit that trust. MainThreadWorkspace handles explicit
// grants for other local folders for the lifetime of the extension host.
// Persistent trust management and restricted mode are not yet ported.
const std = @import("std");
const builtin = @import("builtin");
const std_uri = @import("../../../../base/common/stdUri.zig");
const WorkspaceContextService = @import("workspaceContextService.zig").WorkspaceContextService;

extern "kernel32" fn GetLongPathNameW([*:0]const u16, [*]u16, u32) callconv(.winapi) u32;

fn canonicalPath(io: std.Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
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

pub const WorkspaceTrustManagementService = struct {
    io: std.Io,
    workspace: *WorkspaceContextService,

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
        const canonical_uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = canonical } };
        for (self.workspace.getWorkspace().folders.items) |folder| {
            const root = canonicalPath(self.io, a, folder.resource) catch continue;
            if (try std_uri.isEqualOrParent(canonical_uri, .{ .scheme = "file", .path = .{ .raw = root } }, a, builtin.os.tag == .windows)) return true;
        }
        return false;
    }

    pub fn requestResourcesTrust(self: WorkspaceTrustManagementService, allocator: std.mem.Allocator, resource: std.Uri) !?bool {
        if (try self.getUriTrustInfo(allocator, resource)) return true;
        // No persisted trust decision or external path confirmation was made.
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
