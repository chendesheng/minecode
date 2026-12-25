// Port of src/vs/workbench/api/browser/mainThreadTesting.ts.
// The actor owns the host registrations; collection, profile and live result
// state is owned by the shared window testing service.
const std = @import("std");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const testing = @import("../../contrib/testing/common/testServiceImpl.zig");
const types = @import("../../contrib/testing/common/testTypes.zig");
const LiveTestResult = @import("../../contrib/testing/common/testResult.zig").LiveTestResult;
const test_id = @import("../../contrib/testing/common/testId.zig");
const Subscription = @import("../../../base/common/event.zig").SignalSubscription;
const cancellation = @import("../../../base/common/cancellation.zig");
const Window = @import("../../../base/common/windowDispatch.zig").Queue;
const Allocator = std.mem.Allocator;
const Value = types.Value;

pub const MainThreadTesting = struct {
    allocator: Allocator,
    window: *Window,
    service: *testing.TestService,
    host: testing.TestService.Host,
    diff_listener: ?Subscription = null,
    profile_listener: ?Subscription = null,
    result_listener: ?Subscription = null,
    requests: std.Io.Group = .init,

    pub fn attach(self: *MainThreadTesting) !void {
        self.service.host = self.host;
        self.profile_listener = try self.service.profiles.on_did_change.listenSignal(self, profilesChanged);
        self.result_listener = try self.service.results.on_completed.listenDisposable(self, resultCompleted);
    }

    pub fn deinit(self: *MainThreadTesting) void {
        self.requests.cancel(self.window.io);
        if (self.diff_listener) |listener| listener.dispose();
        if (self.profile_listener) |listener| listener.dispose();
        if (self.result_listener) |listener| listener.dispose();
        self.service.detachHost();
        for (self.service.results.runs.values()) |run| {
            if (run.completed_at == null) self.service.results.complete(run) catch {};
        }
    }

    fn profilesChanged(self: *MainThreadTesting) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var defaults: std.json.ObjectMap = .empty;
        for (self.service.controllers.keys()) |controller| {
            var selected = std.json.Array.init(a);
            for ([_]types.TestRunProfileBitset{ .run, .debug, .coverage }) |group| {
                if (self.service.profiles.defaultFor(controller, group)) |profile| try selected.append(.{ .integer = profile.id });
            }
            if (selected.items.len > 0) try defaults.put(a, controller, .{ .array = selected });
        }
        try self.host.notify(self.host.context, "$setDefaultRunProfiles", &.{.{ .object = defaults }});
    }

    fn resultCompleted(result: *LiveTestResult, self: *MainThreadTesting) !void {
        if (!result.persist) return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var results = std.json.Array.init(a);
        try results.append(try result.serialize(a));
        try self.host.notify(self.host.context, "$publishTestResults", &.{.{ .array = results }});
    }

    fn diffChanged(diff: []const Value, self: *MainThreadTesting) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var serialized = std.json.Array.init(arena.allocator());
        try serialized.appendSlice(diff);
        try self.host.notify(self.host.context, "$acceptDiff", &.{.{ .array = serialized }});
    }

    pub fn invokeAsync(self: *MainThreadTesting, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        return self.invokeAsyncWithToken(method, args, null, arena);
    }

    /// Caller-wired entry point matching upstream `$runTests(req, token)`.
    /// `extensionHostAdapter.invokeTesting` currently discards the RPC token;
    /// its actor handler should call this method and forward that token.
    pub fn invokeAsyncWithToken(
        self: *MainThreadTesting,
        method: []const u8,
        args: []const rpc.Arg,
        token: ?cancellation.CancellationToken,
        arena: Allocator,
    ) !rpc.HandlerReply {
        if (!eq(method, "$runTests") or self.window.scheduler == null) return self.invokeWithToken(method, args, token, arena);
        const request = try self.allocator.create(RunRequest);
        errdefer self.allocator.destroy(request);
        request.* = .{ .owner = self, .arena = .init(self.allocator), .value = undefined, .token = token };
        errdefer request.arena.deinit();
        request.value = try types.clone(request.arena.allocator(), arg(args, 0));
        return .{ .deferred = .{ .context = request, .start = RunRequest.start } };
    }

    const RunRequest = struct {
        owner: *MainThreadTesting,
        arena: std.heap.ArenaAllocator,
        value: Value,
        token: ?cancellation.CancellationToken = null,

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, id: u32) void {
            const self: *RunRequest = @ptrCast(@alignCast(context));
            self.owner.requests.concurrent(self.owner.window.io, run, .{ self, channel, id }) catch |err| {
                channel.sendReply(id, .{ .err = .{ .name = @errorName(err), .message = @errorName(err) } });
                self.destroy();
            };
        }

        fn run(self: *RunRequest, channel: *rpc.RpcProtocol, id: u32) void {
            defer self.destroy();
            const result = (if (self.token) |token|
                self.owner.runTestsWithToken(self.arena.allocator(), self.value, token)
            else
                self.owner.service.runResolvedTests(self.arena.allocator(), self.value)) catch |err| {
                channel.sendReply(id, .{ .err = .{ .name = @errorName(err), .message = @errorName(err) } });
                return;
            };
            channel.sendReply(id, .{ .json = .{ .string = result.id } });
        }

        fn destroy(self: *RunRequest) void {
            const allocator = self.owner.allocator;
            self.arena.deinit();
            allocator.destroy(self);
        }
    };

    pub fn invoke(self: *MainThreadTesting, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        return self.invokeWithToken(method, args, null, arena);
    }

    pub fn invokeWithToken(
        self: *MainThreadTesting,
        method: []const u8,
        args: []const rpc.Arg,
        token: ?cancellation.CancellationToken,
        arena: Allocator,
    ) !rpc.HandlerReply {
        const service = self.service.interface();
        const first = arg(args, 0);
        var results_changed = false;
        if (eq(method, "$registerTestController")) {
            try service.registerTestController(try text(first), try text(arg(args, 1)), try number(arg(args, 2)));
        } else if (eq(method, "$updateController")) {
            try service.updateController(try text(first), arg(args, 1));
        } else if (eq(method, "$unregisterTestController")) {
            service.unregisterTestController(try text(first));
        } else if (eq(method, "$publishDiff")) {
            try service.publishDiff(try text(first), try array(arg(args, 1)));
        } else if (eq(method, "$subscribeToDiffs")) {
            if (self.diff_listener) |listener| listener.dispose();
            self.diff_listener = null;
            // Send the initial snapshot before subscribing to live diffs so
            // incremental diffs cannot arrive before the baseline reviver diff.
            try diffChanged(try service.collection.reviverDiff(arena), self);
            self.diff_listener = try service.collection.on_did_process_diff.listenDisposable(self, diffChanged);
        } else if (eq(method, "$unsubscribeFromDiffs")) {
            if (self.diff_listener) |listener| listener.dispose();
            self.diff_listener = null;
        } else if (eq(method, "$publishTestRunProfile")) {
            const controller = types.string(first, "controllerId") orelse return error.InvalidProfile;
            if (!self.service.controllers.contains(controller)) return error.UnknownTestController;
            try self.service.profiles.upsert(first);
        } else if (eq(method, "$updateTestRunConfig")) {
            try self.service.profiles.update(try text(first), try number(arg(args, 1)), arg(args, 2));
        } else if (eq(method, "$removeTestProfile")) {
            self.service.profiles.remove(try text(first), try number(arg(args, 1)));
        } else if (eq(method, "$startedExtensionTestRun")) {
            _ = try self.service.results.createExtensionRun(&self.service.profiles, first);
            results_changed = true;
        } else if (eq(method, "$startedTestRunTask")) {
            if (self.service.results.get(try text(first))) |run| try run.addTask(arg(args, 1));
            results_changed = true;
        } else if (eq(method, "$finishedTestRunTask")) {
            if (self.service.results.get(try text(first))) |run| try run.completeTask(try text(arg(args, 1)));
            results_changed = true;
        } else if (eq(method, "$finishedExtensionTestRun")) {
            if (self.service.results.get(try text(first))) |run| try self.service.results.complete(run);
            results_changed = true;
        } else if (eq(method, "$addTestsToRun")) {
            if (self.service.results.get(try text(first))) |run| try run.addTests(try text(arg(args, 1)), try array(arg(args, 2)));
            results_changed = true;
        } else if (eq(method, "$updateTestStateInRun")) {
            if (self.service.results.get(try text(first))) |run| try run.updateState(try text(arg(args, 1)), try text(arg(args, 2)), try state(arg(args, 3)), optionalNumber(arg(args, 4)));
            results_changed = true;
        } else if (eq(method, "$appendTestMessagesInRun")) {
            if (self.service.results.get(try text(first))) |run| try run.appendMessages(try text(arg(args, 1)), try text(arg(args, 2)), try array(arg(args, 3)));
            results_changed = true;
        } else if (eq(method, "$appendOutputToRun")) {
            if (self.service.results.get(try text(first))) |run| {
                const bytes = if (args.len > 2 and args[2] == .buffer) args[2].buffer else try text(arg(args, 2));
                try run.appendOutput(try text(arg(args, 1)), bytes, arg(args, 3), text(arg(args, 4)) catch null);
            }
            results_changed = true;
        } else if (eq(method, "$applyTestRunUpdates")) {
            const controller = try text(first);
            if (self.service.results.get(try text(arg(args, 1)))) |run| {
                const buffers: ?rpc.JsonWithBuffers = if (args.len > 2 and args[2] == .json_buffers) args[2].json_buffers else null;
                for (try array(arg(args, 2))) |update| {
                    applyRunUpdate(run, controller, update, buffers) catch |err| {
                        std.log.scoped(.testing).warn("Failed to apply test run update: {s}", .{@errorName(err)});
                    };
                }
            }
            results_changed = true;
        } else if (eq(method, "$markTestRetired")) {
            for (self.service.results.runs.values()) |run| {
                for (run.items.values()) |*item| {
                    if (first != .array) {
                        item.retired = true;
                    } else for (first.array.items) |id| {
                        if (id == .string and (eq(item.id, id.string) or test_id.isChild(id.string, item.id))) item.retired = true;
                    }
                }
            }
            results_changed = true;
        } else if (eq(method, "$runTests")) {
            const result = if (token) |value| try self.runTestsWithToken(arena, first, value) else try self.service.runResolvedTests(arena, first);
            return .{ .json = .{ .string = result.id } };
        } else {
            return .{ .err = .{ .name = "Unsupported", .message = method } };
        }
        if (results_changed) self.service.results.changed();
        return .empty;
    }

    /// Mirrors `TestService.runResolvedTests` with upstream's
    /// `new CancellationTokenSource(parentToken)` linking: the local test
    /// service method predates its optional token parameter. Once that method
    /// accepts a parent token this can call it directly.
    pub fn runTestsWithToken(
        self: *MainThreadTesting,
        arena: Allocator,
        request: Value,
        parent: cancellation.CancellationToken,
    ) !*LiveTestResult {
        const service = self.service;
        const host = service.host orelse return error.ExtensionHostUnavailable;
        const targets = types.field(request, "targets");
        if (targets != .array) return error.InvalidTestRun;
        const result = try service.results.createResolvedRun(request);
        defer service.results.complete(result) catch {};
        var source = try cancellation.CancellationTokenSource.initChild(self.allocator, parent);
        defer source.deinit();
        try service.ui_running_tests.put(self.allocator, result.id, &source);
        defer _ = service.ui_running_tests.remove(result.id);
        const token = try source.token();
        var requests = std.json.Array.init(arena);
        const excludes = types.field(request, "exclude");
        for (targets.array.items) |target| {
            var entry: std.json.ObjectMap = .empty;
            const controller = types.string(target, "controllerId") orelse return error.InvalidTestRun;
            if (!service.controllers.contains(controller)) continue;
            try entry.put(arena, "runId", .{ .string = result.id });
            try entry.put(arena, "controllerId", .{ .string = controller });
            try entry.put(arena, "profileId", types.field(target, "profileId"));
            try entry.put(arena, "testIds", types.field(target, "testIds"));
            try entry.put(arena, "excludeExtIds", if (excludes == .array) excludes else .{ .array = std.json.Array.init(arena) });
            try requests.append(.{ .object = entry });
        }
        const response = try host.run(host.context, arena, .{ .array = requests }, token);
        if (response == .array) for (response.array.items) |entry| {
            if (types.string(entry, "error")) |message| std.log.scoped(.testing).warn("Test run error: {s}", .{message});
        };
        return result;
    }

    fn applyRunUpdate(run: *LiveTestResult, controller: []const u8, update: Value, buffers: ?rpc.JsonWithBuffers) !void {
        const kind = types.string(update, "type") orelse return error.InvalidTestRunUpdate;
        if (eq(kind, "tests")) {
            try run.addTests(controller, try array(types.field(update, "tests")));
        } else if (eq(kind, "state")) {
            try run.updateState(try text(types.field(update, "taskId")), try text(types.field(update, "testId")), try state(types.field(update, "state")), optionalNumber(types.field(update, "duration")));
        } else if (eq(kind, "messages")) {
            try run.appendMessages(try text(types.field(update, "taskId")), try text(types.field(update, "testId")), try array(types.field(update, "messages")));
        } else if (eq(kind, "output")) {
            const output = types.field(update, "output");
            const bytes = if (output == .string) output.string else if (buffers) |value| value.resolve(output) orelse return error.InvalidTestRunUpdate else return error.InvalidTestRunUpdate;
            try run.appendOutput(try text(types.field(update, "taskId")), bytes, types.field(update, "location"), types.string(update, "testId"));
        } else return error.InvalidTestRunUpdate;
    }
};

fn arg(args: []const rpc.Arg, index: usize) Value {
    return if (index < args.len) args[index].jsonValue() orelse .null else .null;
}
fn text(value: Value) ![]const u8 {
    return if (value == .string) value.string else error.InvalidArguments;
}
fn number(value: Value) !i64 {
    return if (value == .integer) value.integer else error.InvalidArguments;
}
fn optionalNumber(value: Value) ?i64 {
    return if (value == .integer) value.integer else null;
}
fn array(value: Value) ![]const Value {
    return if (value == .array) value.array.items else error.InvalidArguments;
}
fn state(value: Value) !types.TestResultState {
    const raw = try number(value);
    return switch (raw) {
        0 => .unset,
        1 => .queued,
        2 => .running,
        3 => .passed,
        4 => .failed,
        5 => .skipped,
        6 => .errored,
        else => error.InvalidArguments,
    };
}
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
