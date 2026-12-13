// Port of src/vs/workbench/services/workspaces/test/common/workspaceTrust.test.ts.
// Exercise local folder approval and restoration with the terminal SQLite store.
const std = @import("std");
const testing = std.testing;
const Storage = @import("../../../../../platform/storage/common/storage.zig").StorageService;
const Workspace = @import("../../common/workspaceContextService.zig").WorkspaceContextService;
const Trust = @import("../../common/workspaceTrust.zig").WorkspaceTrustManagementService;

fn file(path: []const u8) std.Uri {
    return .{ .scheme = "file", .path = .{ .raw = path } };
}

test "Workspace trust: explicit grants survive restart and only cover canonical descendants" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo #1/.git/modules");
    try tmp.dir.createDirPath(io, "repo #10");
    try tmp.dir.createDirPath(io, "other");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try tmp.dir.realPathFileAlloc(io, ".", a);
    const db = try std.fs.path.join(a, &.{ parent, "sharedStorage", "state.vscdb" });
    const repo = try tmp.dir.realPathFileAlloc(io, "repo #1", a);
    const modules = try tmp.dir.realPathFileAlloc(io, "repo #1/.git/modules", a);
    const sibling = try tmp.dir.realPathFileAlloc(io, "repo #10", a);
    const other = try tmp.dir.realPathFileAlloc(io, "other", a);
    const workspace = try Workspace.initEmpty(testing.allocator, "loose file");
    defer workspace.deinit();
    {
        const storage = try Storage.init(testing.allocator);
        defer storage.deinit();
        try storage.attachApplicationSharedStorage(io, db);
        const service: Trust = .{ .workspace = workspace, .io = io, .storage = storage.interface() };
        try testing.expect(try service.requestResourcesTrust(a, file(repo)) == null);
        try service.grantTrust(a, repo);
        try testing.expectEqual(true, try service.requestResourcesTrust(a, file(modules)));
        try service.grantTrust(a, other);
        try storage.flush(.shutdown);
    }
    const storage = try Storage.init(testing.allocator);
    defer storage.deinit();
    try storage.attachApplicationSharedStorage(io, db);
    const restored: Trust = .{ .workspace = workspace, .io = io, .storage = storage.interface() };
    try testing.expect(try restored.getUriTrustInfo(a, file(repo)));
    try testing.expect(try restored.getUriTrustInfo(a, file(modules)));
    try testing.expect(try restored.getUriTrustInfo(a, file(other)));
    try testing.expect(!try restored.getUriTrustInfo(a, file(parent)));
    try testing.expect(!try restored.getUriTrustInfo(a, file(sibling)));
    try testing.expect(!try restored.getUriTrustInfo(a, .{ .scheme = "git", .path = .{ .raw = repo } }));
}
