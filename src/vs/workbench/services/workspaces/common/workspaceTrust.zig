// Port of the resource trust lookup/request boundary in
// src/vs/workbench/services/workspaces/common/workspaceTrust.ts.
// Minecode currently initializes the local extension host with a trusted
// workspace. Only the selected workspace roots and their canonical local
// descendants inherit that trust. MainThreadWorkspace handles explicit
// grants for other local folders for the lifetime of the extension host.
// Persistent trust management and restricted mode are not yet ported.
const std = @import("std");
const std_uri = @import("../../../../base/common/stdUri.zig");
const WorkspaceContextService = @import("workspaceContextService.zig").WorkspaceContextService;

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
        const canonical = std.Io.Dir.cwd().realPathFileAlloc(self.io, path, a) catch return false;
        const canonical_uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = canonical } };
        for (self.workspace.getWorkspace().folders.items) |folder| {
            const root = std.Io.Dir.cwd().realPathFileAlloc(self.io, folder.resource, a) catch continue;
            if (try std_uri.isEqualOrParent(canonical_uri, .{ .scheme = "file", .path = .{ .raw = root } }, a, @import("builtin").os.tag == .windows)) return true;
        }
        return false;
    }

    pub fn requestResourcesTrust(self: WorkspaceTrustManagementService, allocator: std.mem.Allocator, resource: std.Uri) !?bool {
        if (try self.getUriTrustInfo(allocator, resource)) return true;
        // No persisted trust decision or external path confirmation was made.
        return null;
    }
};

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
