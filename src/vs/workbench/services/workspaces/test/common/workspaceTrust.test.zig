// Port of src/vs/workbench/services/workspaces/test/common/workspaceTrust.test.ts.
// Exercise local folder approval and restoration with the terminal SQLite store.
const std = @import("std");
const testing = std.testing;
const Storage = @import("../../../../../platform/storage/common/storage.zig").StorageService;
const std_uri = @import("../../../../../base/common/stdUri.zig");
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

test "Workspace trust: persisted path segments match a reopened relative folder" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo #1/src");
    try tmp.dir.createDirPath(io, "repo #10");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = try tmp.dir.realPathFileAlloc(io, ".", a);
    const db = try std.fs.path.join(a, &.{ parent, "sharedStorage", "state.vscdb" });
    const saved_path = try std.fs.path.join(a, &.{ parent, "repo #1", "..", "repo #1", "." });
    const saved_uri = try std_uri.fileUriComponents(a, file(saved_path), .components);
    const relative = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const sibling = try std.fs.path.join(a, &.{ relative, "repo #10" });
    const storage_key = "content.trust.model.key";
    const value = try std.json.Stringify.valueAlloc(a, .{ .uriTrustInfo = .{
        .{ .uri = .{ .scheme = "file", .authority = try std_uri.authority(saved_uri, a), .path = try std_uri.path(saved_uri, a) }, .trusted = true },
        .{ .uri = .{ .scheme = "file", .path = sibling }, .trusted = true },
    } }, .{});
    {
        const storage = try Storage.init(testing.allocator);
        defer storage.deinit();
        try storage.attachApplicationSharedStorage(io, db);
        try storage.store(storage_key, .{ .string = value }, .application_shared, .machine);
        try storage.flush(.shutdown);
    }

    const storage = try Storage.init(testing.allocator);
    defer storage.deinit();
    try storage.attachApplicationSharedStorage(io, db);
    const workspace = try Workspace.initEmpty(testing.allocator, "loose file");
    defer workspace.deinit();
    const restored: Trust = .{ .workspace = workspace, .io = io, .storage = storage.interface() };
    const reopened = try std.fs.path.join(a, &.{ relative, "repo #10", "..", "repo #1" });
    const descendant = try std.fs.path.join(a, &.{ relative, "repo #1", "src" });
    try testing.expectEqual(true, try restored.requestResourcesTrust(a, file(reopened)));
    try testing.expectEqual(true, try restored.requestResourcesTrust(a, file(descendant)));
    try testing.expectEqual(null, try restored.requestResourcesTrust(a, file(sibling)));
}

const Io = std.Io;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    return struct {
        test "Workbench: shared folder trust resolves once and detaches cancelled callers" {
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const Subscriber = struct {
                choice: ?usize = null,
                completed: usize = 0,
                disposed: usize = 0,
                fn complete(ctx: *anyopaque, choice: ?usize) void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.choice = choice;
                    self.completed += 1;
                }
                fn dispose(ctx: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.disposed += 1;
                }
                fn handler(self: *@This()) @import("../../../../../platform/dialogs/common/dialogs.zig").PromptHandler {
                    return .{ .context = self, .complete = complete, .dispose = dispose };
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const n = try tmp.dir.realPath(std.testing.io, &buf);
            const path = buf[0..n];
            var first = Subscriber{};
            var second = Subscriber{};
            const handle = try wb.trust_request_api.requestResourcesTrust(path, null, first.handler());
            _ = try wb.trust_request_api.requestResourcesTrust(path, "Open repository", second.handler());
            try std.testing.expectEqual(1, wb.dialog_service.model.dialogs.items.len);
            handle.cancel();
            try std.testing.expectEqual(1, first.disposed);
            try std.testing.expectEqual(0, first.completed);
            wb.dialog_service.model.close(0);
            try std.testing.expectEqual(0, second.choice.?);
            try std.testing.expectEqual(1, second.completed);
            try std.testing.expectEqual(1, second.disposed);
            try std.testing.expectEqual(0, wb.trust_requests.pending.count());
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            try std.testing.expect(try wb.trust_requests.management.isTrustedPath(arena.allocator(), path));
            wb.lifecycle.shutdown(.quit);
            try std.testing.expectEqual(0, wb.trust_request_api.on_did_initiate_resources_trust_request.listenerCount());
        }
    };
}
