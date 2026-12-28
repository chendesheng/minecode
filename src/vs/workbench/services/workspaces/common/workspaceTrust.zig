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

    pub fn interface(self: *WorkspaceTrustManagementService) api.IWorkspaceTrustManagementService {
        return .{ .context = self, .is_workspace_trusted = workspaceTrusted };
    }

    fn workspaceTrusted(context: *anyopaque) bool {
        const self: *WorkspaceTrustManagementService = @ptrCast(@alignCast(context));
        return self.isWorkspaceTrusted();
    }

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

    // Match the path normalization in VS Code's ExtUri.isEqualOrParent.
    // Normalize saved paths lexically so a replacement symlink cannot move a grant.
    pub fn isTrustedPath(self: WorkspaceTrustManagementService, arena: std.mem.Allocator, canonical: []const u8) !bool {
        if (try self.isInsideWorkspace(arena, canonical)) return true;
        const info = try self.loadTrustInfo(arena);
        for (info.uriTrustInfo) |entry| {
            const uri = entry.uri;
            if (!entry.trusted or !std.mem.eql(u8, uri.scheme, "file") or uri.path.len == 0) continue;
            if (uri.authority.len != 0 and builtin.os.tag != .windows) continue;
            const root = try std_uri.fsPath(.{ .scheme = uri.scheme, .host = .{ .raw = uri.authority }, .path = .{ .raw = uri.path } }, arena);
            if (!std.fs.path.isAbsolute(root)) continue;
            const normalized = try std.fs.path.resolveAlloc(arena, &.{root});
            if (try std_uri.isEqualOrParent(fileUri(canonical), fileUri(normalized), arena, builtin.os.tag == .windows)) return true;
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

const api = @import("../../../../platform/workspace/common/workspaceTrust.zig");
const dialogs = @import("../../../../platform/dialogs/common/dialogs.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;

pub const WorkspaceTrustRequestService = struct {
    allocator: std.mem.Allocator,
    management: WorkspaceTrustManagementService,
    notifications: @import("../../../../platform/notification/common/notification.zig").INotificationService,
    on_did_initiate_resources_trust_request: Emitter(*api.ResourceTrustRequestOptions),
    pending: std.StringHashMapUnmanaged(*Pending) = .empty,
    next_id: usize = 0,

    const Subscriber = struct {
        id: usize,
        handler: dialogs.PromptHandler,
        fn dispose(self: Subscriber) void {
            if (self.handler.dispose) |release| release(self.handler.context);
        }
    };
    const Pending = struct {
        owner: *WorkspaceTrustRequestService,
        arena: std.heap.ArenaAllocator,
        path: []const u8,
        subscribers: std.ArrayList(Subscriber) = .empty,
        handle: dialogs.IDialogHandle = undefined,

        fn cancel(context: *anyopaque, id: usize) void {
            const self: *Pending = @ptrCast(@alignCast(context));
            for (self.subscribers.items, 0..) |sub, i| if (sub.id == id) {
                _ = self.subscribers.orderedRemove(i);
                if (self.subscribers.items.len == 0) self.handle.cancel();
                sub.dispose();
                return;
            };
        }
        fn completeResourcesTrustRequest(context: *anyopaque, choice: ?usize) void {
            const self: *Pending = @ptrCast(@alignCast(context));
            var result = choice;
            if (choice == 0) self.owner.management.grantTrust(self.arena.allocator(), self.path) catch {
                result = null;
                self.owner.notifications.err(.{ .text = "Could not save folder trust." });
            };
            while (self.subscribers.items.len > 0) {
                const sub = self.subscribers.orderedRemove(0);
                sub.handler.complete(sub.handler.context, result);
                sub.dispose();
            }
        }
        fn dispose(context: *anyopaque) void {
            const self: *Pending = @ptrCast(@alignCast(context));
            _ = self.owner.pending.remove(self.path);
            for (self.subscribers.items) |sub| sub.dispose();
            self.arena.deinit();
            self.owner.allocator.destroy(self);
        }
    };

    pub fn interface(self: *WorkspaceTrustRequestService) api.IWorkspaceTrustRequestService {
        return .{ .context = self, .on_did_initiate_resources_trust_request = &self.on_did_initiate_resources_trust_request, .request = requestResourcesTrust };
    }

    pub fn deinit(self: *WorkspaceTrustRequestService) void {
        while (self.pending.count() > 0) {
            var it = self.pending.valueIterator();
            it.next().?.*.handle.cancel();
        }
        self.pending.deinit(self.allocator);
        self.on_did_initiate_resources_trust_request.deinit();
    }

    fn requestResourcesTrust(context: *anyopaque, path: []const u8, message: ?[]const u8, handler: dialogs.PromptHandler) !dialogs.IDialogHandle {
        const self: *WorkspaceTrustRequestService = @ptrCast(@alignCast(context));
        self.next_id += 1;
        const sub = Subscriber{ .id = self.next_id, .handler = handler };
        if (self.pending.get(path)) |existing| {
            try existing.subscribers.append(existing.arena.allocator(), sub);
            return .{ .id = sub.id, .context = existing, .cancel_fn = Pending.cancel };
        }
        const entry = try self.allocator.create(Pending);
        errdefer self.allocator.destroy(entry);
        entry.* = .{ .owner = self, .arena = .init(self.allocator), .path = undefined };
        errdefer entry.arena.deinit();
        const a = entry.arena.allocator();
        entry.path = try a.dupe(u8, path);
        try entry.subscribers.append(a, sub);
        try self.pending.put(self.allocator, entry.path, entry);
        errdefer _ = self.pending.remove(entry.path);
        var options = api.ResourceTrustRequestOptions{ .allocator = a, .path = entry.path, .message = message, .handler = .{ .context = entry, .complete = Pending.completeResourcesTrustRequest, .dispose = Pending.dispose } };
        try self.on_did_initiate_resources_trust_request.fire(&options);
        entry.handle = options.handle orelse return error.NoWorkspaceTrustRequestHandler;
        return .{ .id = sub.id, .context = entry, .cancel_fn = Pending.cancel };
    }
};
