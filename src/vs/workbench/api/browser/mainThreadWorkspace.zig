// Port of local workspace data and file-query behavior from
// `src/vs/workbench/api/browser/mainThreadWorkspace.ts`.
// The window owns a single local workspace context; queries reuse the
// native ripgrep walker. Selected local roots inherit existing workspace trust;
// explicit grants use shared application storage. Remote and workspace editing APIs remain gaps.
const std = @import("std");
const search = @import("../../services/search/common/search.zig");
const FileWalker = @import("../../services/search/node/fileSearch.zig").FileWalker;
const glob = @import("../../../base/common/glob.zig");
const manager = @import("../../services/extensions/common/extensionHostManager.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const std_uri = @import("../../../base/common/stdUri.zig");
const WorkspaceContextService = @import("../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const workspace_trust = @import("../../services/workspaces/common/workspaceTrust.zig");
const WorkspaceTrust = workspace_trust.WorkspaceTrustManagementService;
const CancellationToken = @import("../../../base/common/cancellation.zig").CancellationToken;
const window_dispatch = @import("../../../base/common/windowDispatch.zig");

/// Deferred `$startFileSearch` / `$checkExists` runner so ripgrep executes on a
/// background worker thread via a `WorkerIo` fiber instead of blocking the TUI
/// event loop, matching `MainThreadFileSystem.invokeAsync`.
pub const WorkspaceQueries = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    window: *window_dispatch.Queue,
    requests: std.Io.Group = .init,
    disposed: bool = false,

    pub fn deinit(self: *WorkspaceQueries) void {
        self.disposed = true;
        self.requests.cancel(self.window.io);
    }

    pub fn invokeCheckExists(
        self: *WorkspaceQueries,
        args: []const rpc.Arg,
        token: ?CancellationToken,
        arena: std.mem.Allocator,
    ) !rpc.HandlerReply {
        if (self.window.scheduler == null) {
            const exists = try checkExists(self.io, self.allocator, arena, args, token);
            return .{ .json = .{ .bool = exists } };
        }
        const request = try Request.create(self, .check_exists, &.{}, args, token);
        return .{ .deferred = .{ .context = request, .start = Request.start } };
    }

    pub fn invokeFindFiles(
        self: *WorkspaceQueries,
        workspace_roots: []const []const u8,
        args: []const rpc.Arg,
        token: ?CancellationToken,
        arena: std.mem.Allocator,
    ) !rpc.HandlerReply {
        if (self.window.scheduler == null) {
            return .{ .json = try findFiles(self.io, self.allocator, arena, workspace_roots, args, token) };
        }
        const request = try Request.create(self, .find_files, workspace_roots, args, token);
        return .{ .deferred = .{ .context = request, .start = Request.start } };
    }

    const Kind = enum { check_exists, find_files };

    const Request = struct {
        owner: *WorkspaceQueries,
        kind: Kind,
        arena: std.heap.ArenaAllocator,
        roots: []const []const u8,
        args: []const rpc.Arg,
        token: ?CancellationToken,

        fn create(
            owner: *WorkspaceQueries,
            kind: Kind,
            workspace_roots: []const []const u8,
            args: []const rpc.Arg,
            token: ?CancellationToken,
        ) !*Request {
            const self = try owner.allocator.create(Request);
            errdefer owner.allocator.destroy(self);
            self.* = .{
                .owner = owner,
                .kind = kind,
                .arena = .init(owner.allocator),
                .roots = &.{},
                .args = &.{},
                .token = token,
            };
            errdefer self.arena.deinit();
            const a = self.arena.allocator();
            const owned_roots = try a.alloc([]const u8, workspace_roots.len);
            for (workspace_roots, owned_roots) |root, *dst| dst.* = try a.dupe(u8, root);
            self.roots = owned_roots;
            const owned_args = try a.alloc(rpc.Arg, args.len);
            for (args, owned_args) |arg, *dst| dst.* = try arg.clone(a);
            self.args = owned_args;
            return self;
        }

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, id: u32) void {
            const self: *Request = @ptrCast(@alignCast(context));
            const owner = self.owner;
            owner.requests.concurrent(owner.window.io, run, .{ self, channel, id }) catch {
                channel.sendReply(id, .{ .err = .{ .name = "Unavailable", .message = "Workspace query could not be scheduled" } });
                self.destroy();
            };
        }

        fn run(self: *Request, channel: *rpc.RpcProtocol, id: u32) void {
            const owner = self.owner;
            defer self.destroy();
            owner.window.io.checkCancel() catch {
                if (!owner.disposed) channel.sendReply(id, .{ .err = .{ .name = "Canceled", .message = "Canceled" } });
                return;
            };
            const worker_io = window_dispatch.backingIo(owner.io);
            const reply: rpc.HandlerReply = switch (self.kind) {
                .check_exists => blk: {
                    const exists = window_dispatch.workerCall(owner.window.io, checkExists, .{
                        worker_io,
                        std.heap.smp_allocator,
                        self.arena.allocator(),
                        self.args,
                        self.token,
                    }) catch |err| break :blk .{ .err = .{ .name = @errorName(err), .message = @errorName(err) } };
                    break :blk .{ .json = .{ .bool = exists } };
                },
                .find_files => blk: {
                    const value = window_dispatch.workerCall(owner.window.io, findFiles, .{
                        worker_io,
                        std.heap.smp_allocator,
                        self.arena.allocator(),
                        self.roots,
                        self.args,
                        self.token,
                    }) catch |err| break :blk .{ .err = .{ .name = @errorName(err), .message = @errorName(err) } };
                    break :blk .{ .json = value };
                },
            };
            if (!owner.disposed) channel.sendReply(id, reply);
        }

        fn destroy(self: *Request) void {
            const allocator = self.owner.allocator;
            self.arena.deinit();
            allocator.destroy(self);
        }
    };
};

/// Deferred `$saveAll` uses the shared editor service and awaits its real
/// model saves. The window fiber keeps UI and extension save participants live.
pub const SaveAll = struct {
    allocator: std.mem.Allocator,
    window: *@import("../../../base/common/windowDispatch.zig").Queue,
    editors: @import("../../services/editor/common/editorService.zig").IEditorService,
    requests: std.Io.Group = .init,
    disposed: bool = false,

    pub fn deinit(self: *SaveAll) void {
        self.disposed = true;
        self.requests.cancel(self.window.io);
    }

    pub fn invoke(self: *SaveAll, args: []const rpc.Arg) !rpc.HandlerReply {
        const include = if (args.len == 0) false else switch (args[0]) {
            .json => |value| switch (value) {
                .bool => |flag| flag,
                .null => false,
                else => return error.InvalidArguments,
            },
            else => return error.InvalidArguments,
        };
        const request = try self.allocator.create(Request);
        request.* = .{ .owner = self, .include_untitled = include };
        return .{ .deferred = .{ .context = request, .start = Request.start } };
    }

    const Request = struct {
        owner: *SaveAll,
        include_untitled: bool,

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, id: u32) void {
            const self: *Request = @ptrCast(@alignCast(context));
            self.owner.requests.concurrent(self.owner.window.io, run, .{ self, channel, id }) catch {
                channel.sendReply(id, .{ .json = .{ .bool = false } });
                self.owner.allocator.destroy(self);
            };
        }

        fn run(self: *Request, channel: *rpc.RpcProtocol, id: u32) void {
            const owner = self.owner;
            defer owner.allocator.destroy(self);
            const success = owner.editors.saveAll(owner.window, self.include_untitled) catch false;
            if (!owner.disposed) channel.sendReply(id, .{ .json = .{ .bool = success } });
        }
    };
};

pub fn workspaceData(arena: std.mem.Allocator, io: std.Io, context: *WorkspaceContextService) !std.json.Value {
    if (!context.hasWorkspaceData()) return .null;
    const workspace = context.getWorkspace();
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    var data: std.json.ObjectMap = .empty;
    try data.put(arena, "id", .{ .string = workspace.id });
    const label = workspace.name orelse if (workspace.folders.items.len == 1) workspace.folders.items[0].name else "workspace";
    try data.put(arena, "name", .{ .string = label });
    try data.put(arena, "transient", .{ .bool = false });
    try data.put(arena, "isUntitled", .{ .bool = false });
    try data.put(arena, "configuration", if (workspace.configuration) |path| try manager.fileUri(arena, try std.fs.path.resolve(arena, &.{ cwd, path })) else .null);
    var folders = std.json.Array.init(arena);
    for (workspace.folders.items) |folder| {
        var value: std.json.ObjectMap = .empty;
        try value.put(arena, "uri", try manager.fileUri(arena, try std.fs.path.resolve(arena, &.{ cwd, folder.resource })));
        try value.put(arena, "name", .{ .string = folder.name });
        try value.put(arena, "index", .{ .integer = @intCast(folder.index) });
        try folders.append(.{ .object = value });
    }
    try data.put(arena, "folders", .{ .array = folders });
    return .{ .object = data };
}

pub fn workspaceTrusted(io: std.Io, context: *WorkspaceContextService) bool {
    return (WorkspaceTrust{ .io = io, .workspace = context }).isWorkspaceTrusted();
}

/// The extension host owns outstanding replies. Requests for the same
/// canonical path share a dialog and settle together, including cancellation.
pub const ResourceTrustRequests = struct {
    allocator: std.mem.Allocator,
    service: @import("../../../platform/workspace/common/workspaceTrust.zig").IWorkspaceTrustRequestService,
    pending: std.StringHashMapUnmanaged(*Request) = .empty,
    trust: WorkspaceTrust,
    pub fn deinit(self: *@This()) void {
        while (self.pending.count() > 0) {
            var entries = self.pending.valueIterator();
            const request = entries.next().?.*;
            if (request.handle) |handle| handle.cancel() else Request.dispose(request);
        }
        self.pending.deinit(self.allocator);
    }

    fn requestFolder(self: *@This(), path: []const u8, message: ?[]const u8) !rpc.HandlerReply {
        if (self.pending.get(path)) |existing| return .{ .deferred = .{ .context = existing, .start = Request.start } };
        const entry = try self.allocator.create(Request);
        errdefer self.allocator.destroy(entry);
        entry.* = .{ .owner = self, .arena = .init(self.allocator), .path = undefined, .message = null };
        errdefer entry.arena.deinit();
        entry.path = try entry.arena.allocator().dupe(u8, path);
        if (message) |text| entry.message = try entry.arena.allocator().dupe(u8, text);
        try self.pending.put(self.allocator, entry.path, entry);
        return .{ .deferred = .{ .context = entry, .start = Request.start } };
    }

    const Request = struct {
        owner: *ResourceTrustRequests,
        arena: std.heap.ArenaAllocator,
        path: []const u8,
        message: ?[]const u8,
        channel: *rpc.RpcProtocol = undefined,
        ids: std.ArrayList(u32) = .empty,
        handle: ?@import("../../../platform/dialogs/common/dialogs.zig").IDialogHandle = null,

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, id: u32) void {
            const self: *Request = @ptrCast(@alignCast(context));
            self.channel = channel;
            self.ids.append(self.arena.allocator(), id) catch {
                channel.sendReply(id, .empty);
                if (self.handle == null) dispose(self);
                return;
            };
            if (self.handle != null) return;
            self.handle = self.owner.service.requestResourcesTrust(self.path, self.message, .{ .context = self, .complete = complete, .dispose = dispose }) catch {
                complete(self, null);
                dispose(self);
                return;
            };
        }

        fn complete(context: *anyopaque, selected: ?usize) void {
            const self: *Request = @ptrCast(@alignCast(context));
            if (selected == null) {
                for (self.ids.items) |id| self.channel.sendReply(id, .empty);
                return;
            }
            const accepted = selected == 0;
            for (self.ids.items) |id| self.channel.sendReply(id, .{ .json = .{ .bool = accepted } });
        }

        fn dispose(context: *anyopaque) void {
            const self: *Request = @ptrCast(@alignCast(context));
            _ = self.owner.pending.remove(self.path);
            self.arena.deinit();
            self.owner.allocator.destroy(self);
        }
    };
};

pub fn trustRequest(requests: *ResourceTrustRequests, arena: std.mem.Allocator, method: []const u8, args: []const rpc.Arg) !?rpc.HandlerReply {
    const trust = requests.trust;
    if (std.mem.eql(u8, method, "$requestWorkspaceTrust")) return .{ .json = .{ .bool = trust.isWorkspaceTrusted() } };
    const request = std.mem.eql(u8, method, "$requestResourceTrust");
    if (!request and !std.mem.eql(u8, method, "$isResourceTrusted")) return null;
    if (args.len == 0 or args[0] != .json or args[0].json != .object) return error.InvalidArguments;
    const resource = if (request) args[0].json.object.get("uri") orelse return error.InvalidArguments else args[0].json;
    const uri = try std.Uri.parse(try std_uri.encodedResourceFromJson(arena, resource));
    if (!std.mem.eql(u8, uri.scheme, "file")) return .{ .json = .{ .bool = false } };
    const path = try std_uri.fsPath(uri, arena);
    const canonical = workspace_trust.canonicalPath(trust.io, arena, path) catch return .{ .json = .{ .bool = false } };
    if (try trust.isTrustedPath(arena, canonical)) return .{ .json = .{ .bool = true } };
    if (!request) return .{ .json = .{ .bool = false } };
    const message = args[0].json.object.get("message") orelse .null;
    return try requests.requestFolder(canonical, if (message == .string) message.string else null);
}

/// Workbench counterpart of workspaceContains.checkGlobFileExists.
pub fn checkExists(io: std.Io, allocator: std.mem.Allocator, arena: std.mem.Allocator, args: []const rpc.Arg, token: ?CancellationToken) !bool {
    if (args.len < 2 or args[0] != .json or args[0].json != .array or args[1] != .json or args[1].json != .array) return error.InvalidArguments;
    for (args[0].json.array.items) |folder| {
        const uri = try std.Uri.parse(try std_uri.encodedResourceFromJson(arena, folder));
        if (!std.mem.eql(u8, uri.scheme, "file")) continue;
        const path = try std_uri.fsPath(uri, arena);
        for (args[1].json.array.items) |pattern| {
            if (token) |cancel| if (cancel.isCancellationRequested()) return false;
            if (pattern != .string) return error.InvalidArguments;
            var query = try search.FileQuery.init(allocator, &.{.{ .resource = path, .name = std.fs.path.basename(path) }}, .{ .include_pattern = pattern.string, .exists = true });
            defer query.deinit();
            var walker = try FileWalker.init(allocator, io, &query, "rg");
            defer walker.deinit();
            var found = try walker.walk();
            defer found.deinit();
            if (token) |cancel| if (cancel.isCancellationRequested()) return false;
            if (found.limit_hit) return true;
        }
    }
    return false;
}

pub fn findFiles(
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    workspace_roots: []const []const u8,
    args: []const rpc.Arg,
    token: ?CancellationToken,
) !std.json.Value {
    var result = std.json.Array.init(arena);
    if (args.len < 2 or args[0] != .json or args[1] != .json or args[1].json != .object) return error.InvalidArguments;
    const folder = args[0].json;
    var roots: std.ArrayList([]const u8) = .empty;
    defer roots.deinit(arena);
    if (folder == .object) {
        if (!std.mem.eql(u8, string(folder, "scheme") orelse "", "file")) return .{ .array = result };
        try roots.append(arena, try std_uri.fsPath(try std.Uri.parse(try std_uri.encodedResourceFromJson(arena, folder)), arena));
    } else {
        for (workspace_roots) |root| try roots.append(arena, root);
    }
    // `workspace.findFiles` must search every folder, and an empty workspace
    // must not fall back to the extension host's process working directory.
    if (roots.items.len == 0) return .{ .array = result };
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    const options = args[1].json;
    var excludes: std.ArrayList(glob.ExcludeEntry) = .empty;
    if (options.object.get("excludePattern")) |list| {
        if (list == .array) for (list.array.items) |item| {
            if (string(item, "pattern")) |pattern| try excludes.append(arena, .{ .pattern = pattern });
        };
    }
    const limit = options.object.get("maxResults");
    const global_limit: usize = if (limit != null and limit.? == .integer) std.math.cast(usize, limit.?.integer) orelse 0 else 0;
    for (roots.items) |root| {
        if (global_limit > 0 and result.items.len >= global_limit) break;
        if (token) |cancel| if (cancel.isCancellationRequested()) return .null;
        const remaining_limit: usize = if (global_limit > 0) global_limit - result.items.len else 0;
        const path = try std.fs.path.resolve(arena, &.{ cwd, root });
        var query = try search.FileQuery.init(allocator, &.{.{ .resource = path, .name = std.fs.path.basename(path) }}, .{
            .include_pattern = string(options, "includePattern"),
            .file_pattern = string(options, "filePattern") orelse "",
            .exclude_entries = excludes.items,
            .max_results = remaining_limit,
            .should_glob_match_file_pattern = boolean(options, "shouldGlobSearch"),
            .ignore_glob_case = boolean(options, "ignoreGlobCase"),
            .ignore_symlinks = boolean(options, "ignoreSymlinks"),
            .settings = .{
                .use_ignore_files = !boolean(options, "disregardIgnoreFiles"),
                .use_parent_ignore_files = !boolean(options, "disregardParentIgnoreFiles"),
                .use_global_ignore_files = !boolean(options, "disregardGlobalIgnoreFiles"),
            },
        });
        defer query.deinit();
        var walker = try FileWalker.init(allocator, io, &query, "rg");
        defer walker.deinit();
        var cancellation: ?@import("../../../base/common/lifecycle.zig").IDisposable = null;
        if (token) |cancel| cancellation = cancel.onCancellationRequested(.from(FileWalker, &walker, cancelWalker)) catch null;
        defer if (cancellation) |registration| registration.dispose();
        var found = walker.walk() catch |err| switch (err) {
            error.Canceled => return .null,
            else => return err,
        };
        defer found.deinit();
        if (token) |cancel| if (cancel.isCancellationRequested()) return .null;
        for (found.matches) |item| {
            const absolute = try std.fs.path.join(arena, &.{ item.base, item.relative_path });
            try result.append(try manager.fileUri(arena, absolute));
        }
    }
    return .{ .array = result };
}

fn cancelWalker(walker: *FileWalker) void {
    walker.cancel();
}

fn string(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const prop = value.object.get(key) orelse return null;
    return if (prop == .string) prop.string else null;
}

fn boolean(value: std.json.Value, key: []const u8) bool {
    const prop = value.object.get(key) orelse return false;
    return prop == .bool and prop.bool;
}
