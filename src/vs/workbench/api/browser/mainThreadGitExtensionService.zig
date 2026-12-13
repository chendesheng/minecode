// Port of src/vs/workbench/api/browser/mainThreadGitExtensionService.ts.
// The terminal command and history adapters consume the extension's repository
// state. SCM registrations supply the roots. There is no second discovery pass.
const std = @import("std");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const scm = @import("../../contrib/scm/common/scm.zig");
const git = @import("../../contrib/git/common/gitService.zig");
const uri = @import("../../../base/common/stdUri.zig");
const IDisposable = @import("../../../base/common/lifecycle.zig").IDisposable;
const Subscription = @import("../../../base/common/event.zig").SignalSubscription;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const history_api = @import("../../contrib/scm/common/history.zig");

pub const Projection = struct {
    current_refs: *const fn (*anyopaque, [3]?history_api.ISCMHistoryItemRef) anyerror!void,
    ref_changes: *const fn (*anyopaque, history_api.ISCMHistoryItemRefsChangeEvent) anyerror!void,
    history: ?*@import("../../contrib/scm/common/history.zig").ISCMHistoryProvider,
    fresh: bool,
};

pub const Consumer = struct {
    context: *anyopaque,
    update: *const fn (*anyopaque, *scm.ISCMProvider, git.GitRepositoryState) anyerror!Projection,
    close: *const fn (*anyopaque, *scm.ISCMProvider) void,
};

pub const MainThreadGitExtensionService = struct {
    allocator: Allocator,
    service: scm.ISCMService,
    consumer: Consumer,
    scm_actor: *@import("mainThreadSCM.zig").MainThreadSCM,
    context: *anyopaque,
    request: *const fn (*anyopaque, []const u8, []const rpc.Arg, rpc.ReplyCallback) anyerror!IDisposable,
    available: IDisposable = .none,
    added: ?Subscription = null,
    removed: ?Subscription = null,
    repositories: std.AutoArrayHashMapUnmanaged(*scm.ISCMRepository, *Repository) = .empty,
    opening: ?*Repository = null,

    pub fn attach(self: *@This()) !void {
        self.available = try self.request(self.context, "$isGitExtensionAvailable", &.{}, .{ .context = self, .callback = initialized });
    }

    fn initialized(context: *anyopaque, reply: rpc.Reply) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.available = .none;
        if (reply != .json or reply.json != .bool or !reply.json.bool) return;
        self.removed = self.service.on_did_remove_repository.listenDisposable(self, onRemove) catch return;
        self.added = self.service.on_did_add_repository.listenDisposable(self, onAdd) catch return;
        for (self.service.repositories()) |entry| {
            if (self.service.getRepository(entry.id)) |repository| onAdd(repository, self) catch {};
        }
    }

    pub fn deinit(self: *@This()) void {
        self.available.dispose();
        if (self.added) |listener| listener.dispose();
        if (self.removed) |listener| listener.dispose();
        for (self.repositories.values()) |entry| entry.destroy();
        self.repositories.deinit(self.allocator);
    }

    fn onAdd(repository: *scm.ISCMRepository, self: *@This()) !void {
        const provider = repository.provider;
        if (!std.mem.eql(u8, provider.provider_id, "git") or provider.root_path == null) return;
        const entry = try self.allocator.create(Repository);
        errdefer self.allocator.destroy(entry);
        entry.* = .{ .owner = self, .provider = provider };
        try self.repositories.put(self.allocator, repository, entry);
        self.openNext();
    }

    fn onRemove(repository: *scm.ISCMRepository, self: *@This()) !void {
        const entry = self.repositories.fetchOrderedRemove(repository) orelse return;
        if (self.opening == entry.value) self.opening = null;
        entry.value.destroy();
        self.openNext();
    }

    fn openNext(self: *@This()) void {
        if (self.opening != null) return;
        for (self.repositories.values()) |entry| {
            if (entry.started) continue;
            entry.started = true;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const root = uri.jsonComponents(arena.allocator(), .{ .scheme = "file", .path = .{ .raw = entry.provider.root_path.? } }) catch continue;
            entry.pending = self.request(self.context, "$openRepository", &.{.{ .json = root }}, .{ .context = entry, .callback = Repository.opened }) catch continue;
            self.opening = entry;
            return;
        }
    }

    pub fn invoke(self: *@This(), method: []const u8, args: []const rpc.Arg) !rpc.HandlerReply {
        if (!std.mem.eql(u8, method, "$onDidChangeRepository") or args.len == 0) return error.InvalidArguments;
        const handle = args[0].jsonValue() orelse return error.InvalidArguments;
        if (handle != .integer) return error.InvalidArguments;
        for (self.repositories.values()) |entry| {
            if (entry.handle == handle.integer) try entry.changed();
        }
        return .empty;
    }

    const Repository = struct {
        owner: *MainThreadGitExtensionService,
        provider: *scm.ISCMProvider,
        handle: ?i64 = null,
        started: bool = false,
        pending: ?IDisposable = null,
        queued: bool = false,

        fn destroy(self: *@This()) void {
            if (self.pending) |pending| pending.dispose();
            if (self.handle != null) {
                self.owner.scm_actor.setGitProjection(self.provider, null);
                self.owner.consumer.close(self.owner.consumer.context, self.provider);
            }
            self.owner.allocator.destroy(self);
        }

        fn opened(context: *anyopaque, reply: rpc.Reply) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.pending = null;
            self.owner.opening = null;
            defer self.owner.openNext();
            if (reply != .json) return;
            const handle = field(reply.json, "handle");
            if (handle != .integer) return;
            self.handle = handle.integer;
            self.publish(field(reply.json, "state")) catch {};
        }

        fn changed(self: *@This()) !void {
            if (self.pending != null) {
                self.queued = true;
                return;
            }
            self.pending = try self.owner.request(self.owner.context, "$getRepositoryState", &.{.{ .json = .{ .integer = self.handle.? } }}, .{ .context = self, .callback = received });
        }

        fn received(context: *anyopaque, reply: rpc.Reply) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.pending = null;
            if (reply == .json) self.publish(reply.json) catch {};
            if (self.queued) {
                self.queued = false;
                self.changed() catch {};
            }
        }

        fn publish(self: *@This(), dto: Value) !void {
            var arena = std.heap.ArenaAllocator.init(self.owner.allocator);
            defer arena.deinit();
            const state = try toGitRepositoryState(arena.allocator(), self.provider.root_path.?, dto);
            const projection = try self.owner.consumer.update(self.owner.consumer.context, self.provider, state);
            self.owner.scm_actor.setGitProjection(self.provider, projection);
        }
    };
};

fn field(value: Value, name: []const u8) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}
fn string(value: Value, name: []const u8) ?[]const u8 {
    const v = field(value, name);
    return if (v == .string) v.string else null;
}
fn number(value: Value, name: []const u8) ?usize {
    const v = field(value, name);
    return if (v == .integer) std.math.cast(usize, v.integer) else null;
}
fn path(a: Allocator, root: []const u8, value: Value) !?[]const u8 {
    if (value != .object) return null;
    const absolute = try uri.fsPath(try std.Uri.parse(try uri.encodedResourceFromJson(a, value)), a);
    const prefix = std.mem.trimEnd(u8, root, "/\\");
    if (absolute.len > prefix.len and std.mem.startsWith(u8, absolute, prefix) and std.fs.path.isSep(absolute[prefix.len])) return absolute[prefix.len + 1 ..];
    return absolute;
}
fn changes(a: Allocator, root: []const u8, value: Value, default_status: u8) ![]git.GitChange {
    if (value != .array) return &.{};
    const result = try a.alloc(git.GitChange, value.array.items.len);
    for (value.array.items, result) |item, *change| {
        const source = try path(a, root, field(item, "uri")) orelse return error.InvalidArguments;
        const original = try path(a, root, field(item, "originalUri"));
        const modified = try path(a, root, field(item, "modifiedUri"));
        change.* = .{
            .path = modified orelse source,
            .original_path = original,
            .modified_path = modified,
            .status = if (default_status != 'M') default_status else if (original == null) 'A' else if (modified == null) 'D' else if (!std.mem.eql(u8, original.?, modified.?)) 'R' else 'M',
        };
    }
    return result;
}
fn toGitRepositoryState(a: Allocator, root: []const u8, dto: Value) !git.GitRepositoryState {
    const head = field(dto, "HEAD");
    const upstream = field(head, "upstream");
    const remotes = field(dto, "remotes");
    var state = git.GitRepositoryState{
        .merge_changes = try changes(a, root, field(dto, "mergeChanges"), 'U'),
        .index_changes = try changes(a, root, field(dto, "indexChanges"), 'M'),
        .working_tree_changes = try changes(a, root, field(dto, "workingTreeChanges"), 'M'),
        .untracked_changes = try changes(a, root, field(dto, "untrackedChanges"), '?'),
    };
    if (head == .object) state.head = .{
        .ref = .{
            .ref_type = switch (number(head, "type") orelse return error.InvalidArguments) {
                0 => .head,
                1 => .remote_head,
                2 => .tag,
                else => return error.InvalidArguments,
            },
            .name = string(head, "name"),
            .commit = string(head, "commit"),
            .remote = string(head, "remote"),
        },
        .upstream = if (upstream == .object) .{ .remote = string(upstream, "remote") orelse return error.InvalidArguments, .name = string(upstream, "name") orelse return error.InvalidArguments, .commit = string(upstream, "commit") } else null,
        .ahead = number(head, "ahead"),
        .behind = number(head, "behind"),
    };
    if (remotes == .array) {
        state.remotes = try a.alloc(git.GitRemote, remotes.array.items.len);
        for (remotes.array.items, state.remotes) |remote, *result| {
            const read_only = field(remote, "isReadOnly");
            result.* = .{ .name = string(remote, "name") orelse return error.InvalidArguments, .fetch_url = string(remote, "fetchUrl"), .push_url = string(remote, "pushUrl"), .is_read_only = read_only == .bool and read_only.bool };
        }
    }
    return state;
}
