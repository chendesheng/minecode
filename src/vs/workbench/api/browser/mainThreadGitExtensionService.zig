// Adaptation of src/vs/workbench/api/browser/mainThreadGitExtensionService.ts.
// Git runs in process. Only the optional JS API consumer crosses the RPC
// boundary. Host restarts detach listeners without closing repositories.
const std = @import("std");
const api = @import("../../../../extensions/git/src/api/api1.zig");
const Repository = @import("../../../../extensions/git/src/repository.zig").Repository;
pub const Model = @import("../../../../extensions/git/src/model.zig").Model;
const Subscription = @import("../../../base/common/event.zig").SignalSubscription;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const MainThreadGitExtensionService = struct {
    allocator: Allocator,
    model: *Model,
    context: *anyopaque,
    send: *const fn (*anyopaque, []const u8, []const Value) anyerror!void,
    opened: ?Subscription = null,
    closed: ?Subscription = null,
    listeners: std.AutoHashMapUnmanaged(*Repository, *Listener) = .empty,

    const Listener = struct {
        owner: *MainThreadGitExtensionService,
        repo: *Repository,
        subscription: Subscription,

        fn changed(_: void, self: *Listener) !void {
            var scratch = std.heap.ArenaAllocator.init(self.owner.allocator);
            defer scratch.deinit();
            try self.owner.send(self.owner.context, "_minecode.git.changed", &.{try api.repositoryState(scratch.allocator(), self.repo)});
        }

        fn dispose(self: *Listener) void {
            self.subscription.dispose();
            self.owner.allocator.destroy(self);
        }
    };

    pub fn invoke(self: *@This(), a: Allocator, args: []const Value) !Value {
        if (self.opened == null) {
            self.opened = try self.model.on_did_open_repository.listenDisposable(self, onOpen);
            errdefer self.deinit();
            self.closed = try self.model.on_did_close_repository.listenDisposable(self, onClose);
            for (self.model.repositories()) |repo| try self.attach(repo);
        }
        if (args.len == 0) return api.snapshot(a, self.model);
        if (args.len != 1 or args[0] != .string) return error.InvalidArguments;
        const repo = self.model.repositoryForRoot(args[0].string) orelse return error.NoRepository;
        try repo.refresh();
        return api.repositoryState(a, repo);
    }

    fn attach(self: *@This(), repo: *Repository) !void {
        const listener = try self.allocator.create(Listener);
        errdefer self.allocator.destroy(listener);
        listener.* = .{ .owner = self, .repo = repo, .subscription = try repo.on_did_run_git_status.listenDisposable(listener, Listener.changed) };
        errdefer listener.subscription.dispose();
        try self.listeners.put(self.allocator, repo, listener);
    }

    fn onOpen(repo: *Repository, self: *@This()) !void {
        try self.attach(repo);
        try self.repositoriesChanged();
    }

    fn onClose(repo: *Repository, self: *@This()) !void {
        if (self.listeners.fetchRemove(repo)) |entry| entry.value.dispose();
        try self.repositoriesChanged();
    }

    fn repositoriesChanged(self: *@This()) !void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        try self.send(self.context, "_minecode.git.changed", &.{try api.snapshot(scratch.allocator(), self.model)});
    }

    pub fn deinit(self: *@This()) void {
        if (self.opened) |sub| sub.dispose();
        if (self.closed) |sub| sub.dispose();
        self.opened = null;
        self.closed = null;
        var it = self.listeners.valueIterator();
        while (it.next()) |listener| listener.*.dispose();
        self.listeners.deinit(self.allocator);
        self.listeners = .empty;
    }
};
