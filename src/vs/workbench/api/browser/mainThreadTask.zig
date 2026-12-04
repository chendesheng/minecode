// Port of the contributed task provider bridge from `src/vs/workbench/api/browser/mainThreadTask.ts`.
const std = @import("std");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const tasks = @import("../../contrib/tasks/common/taskService.zig");
const manager = @import("../../services/extensions/common/extensionHostManager.zig");
const protocol = @import("../common/extHost.protocol.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const proxy = ext_host_proxy.identifierFromEnum;
const IDisposable = @import("../../../base/common/lifecycle.zig").IDisposable;

pub const MainThreadTask = struct {
    allocator: std.mem.Allocator,
    host: *manager.HostManager,
    window: *@import("../../../base/common/windowDispatch.zig").Queue,
    service: tasks.ITaskService,
    providers: std.AutoArrayHashMapUnmanaged(u32, *Provider) = .empty,
    task_listener: ?@import("../../../base/common/event.zig").SignalSubscription = null,
    requests: std.Io.Group = .init,

    pub fn invokeAsync(self: *@This(), method: []const u8, args: []const rpc.Arg, arena: std.mem.Allocator) !rpc.HandlerReply {
        const awaits_provider = std.mem.eql(u8, method, "$fetchTasks") or std.mem.eql(u8, method, "$getTaskExecution") or std.mem.eql(u8, method, "$executeTask");
        if (!awaits_provider or self.window.scheduler == null) return self.invoke(method, args, arena);
        const request = try self.allocator.create(Request);
        errdefer self.allocator.destroy(request);
        request.* = .{ .owner = self, .arena = .init(self.allocator), .method = undefined, .args = undefined };
        errdefer request.arena.deinit();
        const a = request.arena.allocator();
        request.method = try a.dupe(u8, method);
        const owned = try a.alloc(rpc.Arg, args.len);
        for (args, owned) |arg, *target| target.* = try arg.clone(a);
        request.args = owned;
        return .{ .deferred = .{ .context = request, .start = Request.start } };
    }

    const Request = struct {
        owner: *MainThreadTask,
        arena: std.heap.ArenaAllocator,
        method: []const u8,
        args: []const rpc.Arg,

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, id: u32) void {
            const self: *Request = @ptrCast(@alignCast(context));
            self.owner.requests.concurrent(self.owner.window.io, run, .{ self, channel, id }) catch |err| {
                channel.sendReply(id, .{ .err = .{ .name = @errorName(err), .message = @errorName(err) } });
                self.destroy();
            };
        }

        fn run(self: *Request, channel: *rpc.RpcProtocol, id: u32) void {
            defer self.destroy();
            self.owner.window.io.checkCancel() catch {
                channel.sendReply(id, .{ .err = .{ .name = "Canceled", .message = "Task request canceled" } });
                return;
            };
            const reply = self.owner.invoke(self.method, self.args, self.arena.allocator()) catch |err| rpc.HandlerReply{ .err = .{ .name = @errorName(err), .message = @errorName(err) } };
            channel.sendReply(id, reply);
        }

        fn destroy(self: *Request) void {
            const allocator = self.owner.allocator;
            self.arena.deinit();
            allocator.destroy(self);
        }
    };

    pub fn attach(self: *@This()) !void {
        self.task_listener = try self.service.on_did_state_change.listenDisposable(self, onTaskEvent);
    }

    fn execution(arena: std.mem.Allocator, task: std.json.Value, id: []const u8) !std.json.Value {
        var dto: std.json.ObjectMap = .empty;
        try dto.put(arena, "id", .{ .string = id });
        try dto.put(arena, "task", task);
        return .{ .object = dto };
    }

    fn onTaskEvent(event: tasks.TaskEvent, self: *@This()) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const dto = try execution(a, event.task, event.id);
        const identifier = proxy(protocol.ExtHostContext.ExtHostTask);
        const custom = event.task == .object and event.task.object.get("execution") != null and event.task.object.get("execution").? == .object and event.task.object.get("execution").?.object.contains("customExecution");
        switch (event.kind) {
            .custom_accepted => {
                _ = try self.host.call(identifier, "$onWillStartTask", &.{ .{ .json = .{ .string = event.id } }, .{ .json = .{ .string = event.id } } }, null, manager.noop_callback);
            },
            .start => {
                const definition = event.task.object.get("definition") orelse .null;
                _ = try self.host.call(identifier, "$onDidStartTask", &.{ .{ .json = dto }, .{ .json = .{ .integer = @intCast(event.terminal_id) } }, .{ .json = definition }, if (custom) .{ .json = .{ .string = event.id } } else .undefined }, null, manager.noop_callback);
            },
            .end => {
                _ = try self.host.call(identifier, "$OnDidEndTask", &.{ .{ .json = dto }, if (custom) .{ .json = .{ .string = event.id } } else .undefined }, null, manager.noop_callback);
            },
            .process_started, .process_ended => {
                var process: std.json.ObjectMap = .empty;
                try process.put(a, "id", .{ .string = event.id });
                if (event.kind == .process_started) {
                    if (event.process_id) |pid| try process.put(a, "processId", .{ .integer = pid });
                } else if (event.exit_code) |code| {
                    try process.put(a, "exitCode", .{ .integer = code });
                }
                _ = try self.host.call(identifier, if (event.kind == .process_started) "$onDidStartTaskProcess" else "$onDidEndTaskProcess", &.{.{ .json = .{ .object = process } }}, null, manager.noop_callback);
            },
        }
    }

    const Provider = struct {
        handle: u32,
        host: *manager.HostManager,
        window: *@import("../../../base/common/windowDispatch.zig").Queue,
        registration: IDisposable,

        fn interface(self: *@This()) tasks.ITaskProvider {
            return .{ .context = self, .provide_tasks = provideTasks };
        }

        fn provideTasks(context: *anyopaque, arena: std.mem.Allocator, valid_types: std.json.Value) ![]const std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            const args = [_]rpc.Arg{ .{ .json = .{ .integer = self.handle } }, .{ .json = valid_types } };
            const result = try self.host.requestAwait(self.window, arena, proxy(protocol.ExtHostContext.ExtHostTask), "$provideTasks", &args, .None, std.math.maxInt(u32));
            if (result != .object) return &.{};
            const list = result.object.get("tasks") orelse return &.{};
            return if (list == .array) list.array.items else &.{};
        }
    };

    pub fn deinit(self: *@This()) void {
        self.requests.cancel(self.window.io);
        if (self.task_listener) |listener| listener.dispose();
        while (self.providers.count() > 0) self.unregisterTaskProvider(self.providers.keys()[self.providers.count() - 1]);
        self.providers.deinit(self.allocator);
    }

    fn registerTaskProvider(self: *@This(), handle: u32, kind: []const u8) !void {
        const provider = try self.allocator.create(Provider);
        errdefer self.allocator.destroy(provider);
        provider.* = .{ .handle = handle, .host = self.host, .window = self.window, .registration = undefined };
        provider.registration = try self.service.registerTaskProvider(provider.interface(), kind);
        errdefer provider.registration.dispose();
        if (try self.providers.fetchPut(self.allocator, handle, provider)) |old| {
            old.value.registration.dispose();
            self.allocator.destroy(old.value);
        }
    }

    fn unregisterTaskProvider(self: *@This(), handle: u32) void {
        const entry = self.providers.fetchOrderedRemove(handle) orelse return;
        entry.value.registration.dispose();
        self.allocator.destroy(entry.value);
    }

    pub fn invoke(self: *@This(), method: []const u8, args: []const rpc.Arg, arena: std.mem.Allocator) !rpc.HandlerReply {
        if (std.mem.eql(u8, method, "$createTaskId")) {
            if (args.len == 0 or args[0] != .json) return error.InvalidArguments;
            return .{ .json = .{ .string = try self.service.createTaskId(arena, args[0].json) } };
        }
        if (std.mem.eql(u8, method, "$fetchTasks")) {
            const filter: std.json.Value = if (args.len > 0 and args[0] == .json) args[0].json else .null;
            const result = try self.service.fetchTasks(arena, filter);
            var array = std.json.Array.init(arena);
            try array.appendSlice(result);
            return .{ .json = .{ .array = array } };
        }
        const execute_task = std.mem.eql(u8, method, "$executeTask");
        if (execute_task or std.mem.eql(u8, method, "$getTaskExecution")) {
            if (args.len == 0 or args[0] != .json) return error.InvalidArguments;
            const task = try self.service.getTask(arena, args[0].json);
            const id = task.object.get("_id") orelse return error.InvalidTask;
            if (id != .string) return error.InvalidTask;
            if (execute_task) try self.service.runTask(task);
            return .{ .json = try execution(arena, task, id.string) };
        }
        if (std.mem.eql(u8, method, "$terminateTask")) {
            if (args.len == 0 or args[0] != .json or args[0].json != .string) return error.InvalidArguments;
            try self.service.terminateTask(args[0].json.string);
            return .empty;
        }
        const register = std.mem.eql(u8, method, "$registerTaskProvider");
        if (register or std.mem.eql(u8, method, "$unregisterTaskProvider")) {
            if (args.len < 1 or args[0] != .json or args[0].json != .integer) return error.InvalidArguments;
            const handle = std.math.cast(u32, args[0].json.integer) orelse return error.InvalidArguments;
            if (register) {
                if (args.len < 2 or args[1] != .json or args[1].json != .string) return error.InvalidArguments;
                try self.registerTaskProvider(handle, args[1].json.string);
            } else self.unregisterTaskProvider(handle);
        } else if (std.mem.eql(u8, method, "$registerSupportedExecutions")) {
            self.service.registerSupportedExecutions(optionalBool(args, 0), optionalBool(args, 1), optionalBool(args, 2));
        } else if (!std.mem.eql(u8, method, "$registerTaskSystem")) {
            return .{ .err = .{ .name = "Unsupported", .message = method } };
        }
        return .empty;
    }
};

fn optionalBool(args: []const rpc.Arg, index: usize) ?bool {
    if (index >= args.len) return null;
    const value = args[index].jsonValue() orelse return null;
    return if (value == .bool) value.bool else null;
}
