// Regression for `src/vs/workbench/api/browser/mainThreadTesting.ts`:
// `$runTests` must honor the caller's cancellation token and each
// `$applyTestRunUpdates` entry must apply independently.
const std = @import("std");
const rpc = @import("../../../services/extensions/common/rpcProtocol.zig");
const actor_mod = @import("../../browser/mainThreadTesting.zig");
const MainThreadTesting = actor_mod.MainThreadTesting;
const TestService = @import("../../../contrib/testing/common/testServiceImpl.zig").TestService;
const types = @import("../../../contrib/testing/common/testTypes.zig");
const cancellation = @import("../../../../base/common/cancellation.zig");
const windowDispatch = @import("../../../../base/common/windowDispatch.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const RunHarness = struct {
    parent: *cancellation.CancellationTokenSource = undefined,
    calls: usize = 0,
    cancelled_before: bool = false,
    cancelled_after: bool = false,

    fn interface(self: *@This()) TestService.Host {
        return .{ .context = self, .run = run, .notify = notify, .refresh = refresh };
    }

    fn run(context: *anyopaque, allocator: Allocator, _: Value, token: cancellation.CancellationToken) anyerror!Value {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.cancelled_before = token.isCancellationRequested();
        self.parent.cancel();
        self.cancelled_after = token.isCancellationRequested();
        return .{ .array = std.json.Array.init(allocator) };
    }

    fn notify(_: *anyopaque, _: []const u8, _: []const Value) anyerror!void {}
    fn refresh(_: *anyopaque, _: Allocator, _: []const u8) anyerror!void {}
};

test "MainThreadTesting: canceling the RPC token cancels the controller run token" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var window = windowDispatch.Queue{ .io = std.testing.io };
    var service = TestService.init(allocator, std.testing.io);
    defer service.deinit();
    try service.interface().registerTestController("ctrl", "Controller", 0);
    var harness: RunHarness = .{};
    var actor: MainThreadTesting = .{
        .allocator = allocator,
        .window = &window,
        .service = &service,
        .host = harness.interface(),
    };
    defer actor.deinit();
    try actor.attach();

    var parent = try cancellation.CancellationTokenSource.init(allocator);
    defer parent.deinit();
    harness.parent = &parent;
    const parent_token = try parent.token();
    const request = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"targets\":[{\"controllerId\":\"ctrl\",\"profileId\":1,\"testIds\":[]}],\"exclude\":[]}",
        .{},
    );
    var args = [_]rpc.Arg{.{ .json = request }};
    const reply = try actor.invokeAsyncWithToken("$runTests", &args, parent_token, arena);
    try std.testing.expect(reply == .json and reply.json == .string);
    try std.testing.expectEqual(@as(usize, 1), harness.calls);
    try std.testing.expect(!harness.cancelled_before);
    try std.testing.expect(harness.cancelled_after);
    try std.testing.expectEqual(@as(usize, 0), service.ui_running_tests.count());
}

test "MainThreadTesting: applyTestRunUpdates isolates a failing update" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var window = windowDispatch.Queue{ .io = std.testing.io };
    var service = TestService.init(allocator, std.testing.io);
    defer service.deinit();
    const live_run = try service.results.create("run-1", .null, true);
    var task: std.json.ObjectMap = .empty;
    try task.put(arena, "id", .{ .string = "task-1" });
    try task.put(arena, "name", .{ .string = "Task" });
    try task.put(arena, "ctrlId", .{ .string = "ctrl" });
    try task.put(arena, "running", .{ .bool = true });
    try live_run.addTask(.{ .object = task });
    var item: std.json.ObjectMap = .empty;
    try item.put(arena, "extId", .{ .string = "ctrl\x00one" });
    try live_run.addTests("ctrl", &.{.{ .object = item }});

    const disconnected_host: TestService.Host = .{
        .context = &window,
        .run = struct {
            fn run(_: *anyopaque, _: Allocator, _: Value, _: cancellation.CancellationToken) anyerror!Value {
                return .{ .array = std.json.Array.init(std.testing.allocator) };
            }
        }.run,
        .notify = struct {
            fn notify(_: *anyopaque, _: []const u8, _: []const Value) anyerror!void {}
        }.notify,
        .refresh = struct {
            fn refresh(_: *anyopaque, _: Allocator, _: []const u8) anyerror!void {}
        }.refresh,
    };
    var actor: MainThreadTesting = .{
        .allocator = allocator,
        .window = &window,
        .service = &service,
        .host = disconnected_host,
    };
    defer actor.deinit();

    const updates = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "[{\"type\":\"state\",\"taskId\":\"task-1\",\"testId\":\"ctrl\\u0000one\",\"state\":2}," ++
            "{\"type\":\"unknown\"}," ++
            "{\"type\":\"state\",\"taskId\":\"task-1\",\"testId\":\"ctrl\\u0000one\",\"state\":3}]",
        .{},
    );
    var args = [_]rpc.Arg{
        .{ .json = .{ .string = "ctrl" } },
        .{ .json = .{ .string = "run-1" } },
        .{ .json = updates },
    };
    try std.testing.expect((try actor.invoke("$applyTestRunUpdates", &args, arena)) == .empty);
    try std.testing.expectEqual(types.TestResultState.passed, live_run.items.get("ctrl\x00one").?.computed);
}
