// Adaptation of src/vs/workbench/api/browser/mainThreadGitExtensionService.ts.
// Git runs in process. Only the optional JS API consumer crosses the RPC
// boundary. Host restarts detach listeners without closing repositories.
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const OperationResult = @import("../../../../extensions/git/src/operation.zig").OperationResult;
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

    pending: std.AutoHashMapUnmanaged(*Pending, void) = .empty,

    // A repository may outlive a restarted extension host. Its queue owns
    // this context, while the actor owns only the right to send a reply.
    const Pending = struct {
        owner: ?*MainThreadGitExtensionService,
        repo: *Repository,
        protocol: *rpc.RpcProtocol = undefined,
        id: u32 = undefined,

        fn start(ctx: *anyopaque, protocol: *rpc.RpcProtocol, id: u32) void {
            const self: *Pending = @ptrCast(@alignCast(ctx));
            self.protocol = protocol;
            self.id = id;
        }

        fn finish(self: *Pending, result: anyerror!void) void {
            defer self.repo.allocator.destroy(self);
            const owner = self.owner orelse return;
            _ = owner.pending.remove(self);
            self.protocol.sendReply(self.id, if (result) .empty else |err| .{ .err = .{ .name = @errorName(err), .message = @errorName(err) } });
        }

        fn complete(ctx: *anyopaque, result: anyerror!void) void {
            const self: *Pending = @ptrCast(@alignCast(ctx));
            self.repo.refresh() catch {};
            _ = self.repo.refreshHistoryRefs(true);
            self.finish(result);
        }

        fn dispose(ctx: *anyopaque) void {
            const self: *Pending = @ptrCast(@alignCast(ctx));
            self.finish(error.RepositoryDisposed);
        }
    };

    const Listener = struct {
        owner: *MainThreadGitExtensionService,
        repo: *Repository,
        subscription: Subscription,
        input: Subscription,
        operation: Subscription,

        fn inputChanged(_: void, self: *Listener) !void {
            const input = self.repo.input orelse return;
            try self.owner.send(self.owner.context, "_minecode.git.input", &.{ .{ .string = self.repo.root }, .{ .string = input.value() } });
        }

        fn operationEnded(result: OperationResult, self: *Listener) !void {
            const event: []const u8 = switch (result.operation.kind) {
                .commit => "commit",
                .checkout, .checkout_tracking => "checkout",
                else => return,
            };
            try self.owner.send(self.owner.context, "_minecode.git.operation", &.{ .{ .string = self.repo.root }, .{ .string = event } });
        }

        fn changed(_: void, self: *Listener) !void {
            var scratch = std.heap.ArenaAllocator.init(self.owner.allocator);
            defer scratch.deinit();
            try self.owner.send(self.owner.context, "_minecode.git.changed", &.{try api.repositoryState(scratch.allocator(), self.repo)});
        }

        fn dispose(self: *Listener) void {
            self.input.dispose();
            self.operation.dispose();
            self.subscription.dispose();
            self.owner.allocator.destroy(self);
        }
    };

    pub fn invoke(self: *@This(), a: Allocator, args: []const Value) !rpc.HandlerReply {
        if (self.opened == null) {
            self.opened = try self.model.on_did_open_repository.listenDisposable(self, onOpen);
            errdefer self.deinit();
            self.closed = try self.model.on_did_close_repository.listenDisposable(self, onClose);
            for (self.model.repositories()) |repo| try self.attach(repo);
        }
        if (args.len == 0) return .{ .json = try api.snapshot(a, self.model) };
        if (args[0] != .string) return error.InvalidArguments;
        const repo = self.model.repositoryForRoot(args[0].string) orelse return error.NoRepository;
        if (args.len == 3 and args[1] == .string and args[2] == .object) {
            if (std.mem.eql(u8, args[1].string, "operation")) {
                const op = try api.operation(a, repo, args[2]);
                const context = try repo.allocator.create(Pending);
                errdefer repo.allocator.destroy(context);
                context.* = .{ .owner = self, .repo = repo };
                try self.pending.put(self.allocator, context, {});
                errdefer _ = self.pending.remove(context);
                try repo.startOperation(op.operation, op.request, .{ .context = context, .complete = Pending.complete, .dispose = Pending.dispose });
                return .{ .deferred = .{ .context = context, .start = Pending.start } };
            }
            return .{ .json = try api.invoke(a, repo, args[1].string, args[2]) };
        }
        if (args.len != 1) return error.InvalidArguments;
        try repo.refresh();
        return .{ .json = try api.repositoryState(a, repo) };
    }

    fn attach(self: *@This(), repo: *Repository) !void {
        const listener = try self.allocator.create(Listener);
        errdefer self.allocator.destroy(listener);
        listener.owner = self;
        listener.repo = repo;
        listener.input = try repo.on_did_change_input.listenDisposable(listener, Listener.inputChanged);
        errdefer listener.input.dispose();
        listener.operation = try repo.on_did_run_operation.listenDisposable(listener, Listener.operationEnded);
        errdefer listener.operation.dispose();
        listener.subscription = try repo.on_did_run_git_status.listenDisposable(listener, Listener.changed);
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
        var pending = self.pending.keyIterator();
        while (pending.next()) |entry| entry.*.owner = null;
        self.pending.deinit(self.allocator);
        self.pending = .empty;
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
