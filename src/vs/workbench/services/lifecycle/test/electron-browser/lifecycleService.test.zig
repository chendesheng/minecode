// Port of `src/vs/workbench/services/lifecycle/test/electron-browser/lifecycleService.test.ts`.
// The terminal host replaces promises with explicit pending veto/join handles;
// the tests drive those handles in the same order as upstream's promises.
const std = @import("std");
const lifecycle = @import("../../common/lifecycle.zig");
const LifecycleService = @import("../../common/lifecycleService.zig").LifecycleService;

test "LifecycleService: final veto called after the other vetos" {
    var service = LifecycleService.init(std.testing.allocator);
    defer service.deinit();

    const Context = struct {
        service: *LifecycleService,
        pending: ?*lifecycle.PendingVeto = null,
        order: [2]u8 = undefined,
        order_len: usize = 0,
        final_called: bool = false,
        vetoed: ?bool = null,

        fn regular(event: lifecycle.BeforeShutdownEvent, self: *@This()) !void {
            self.pending = event.vetoLater("regular");
            self.order[self.order_len] = 1;
            self.order_len += 1;
        }

        fn final(event: lifecycle.BeforeShutdownEvent, self: *@This()) !void {
            try event.finalVeto(.{ .context = self, .run = runFinal, .id = "final" });
        }

        fn runFinal(context: *anyopaque, _: lifecycle.VetoLater) anyerror!lifecycle.FinalVetoResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.final_called = true;
            self.order[self.order_len] = 2;
            self.order_len += 1;
            return .{ .now = true };
        }

        fn beforeDone(context: *anyopaque, vetoed: bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.vetoed = vetoed;
        }
    };

    var context = Context{ .service = &service };
    _ = try service.on_before_shutdown.listen(&context, Context.regular);
    _ = try service.on_before_shutdown.listen(&context, Context.final);
    service.handleBeforeShutdown(.quit, .{ .context = &context, .run = Context.beforeDone });
    try std.testing.expectEqual(@as(?bool, null), context.vetoed);
    try std.testing.expect(!context.final_called);
    try std.testing.expectEqual(@as(usize, 1), context.order_len);
    try std.testing.expectEqual(@as(u8, 1), context.order[0]);

    context.pending.?.resolve(false);
    try std.testing.expectEqual(@as(?bool, true), context.vetoed);
    try std.testing.expect(context.final_called);
    try std.testing.expectEqual(@as(usize, 2), context.order_len);
    try std.testing.expectEqual(@as(u8, 2), context.order[1]);
}

test "LifecycleService: final veto is not called after a veto" {
    var service = LifecycleService.init(std.testing.allocator);
    defer service.deinit();

    const Context = struct {
        final_called: bool = false,
        vetoed: ?bool = null,

        fn regular(event: lifecycle.BeforeShutdownEvent, _: *@This()) !void {
            event.veto(true, "regular");
        }
        fn final(event: lifecycle.BeforeShutdownEvent, self: *@This()) !void {
            try event.finalVeto(.{ .context = self, .run = runFinal, .id = "final" });
        }
        fn runFinal(context: *anyopaque, _: lifecycle.VetoLater) anyerror!lifecycle.FinalVetoResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.final_called = true;
            return .{ .now = false };
        }
        fn beforeDone(context: *anyopaque, vetoed: bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.vetoed = vetoed;
        }
    };

    var context = Context{};
    _ = try service.on_before_shutdown.listen(&context, Context.regular);
    _ = try service.on_before_shutdown.listen(&context, Context.final);
    service.handleBeforeShutdown(.quit, .{ .context = &context, .run = Context.beforeDone });
    try std.testing.expectEqual(@as(?bool, true), context.vetoed);
    try std.testing.expect(!context.final_called);
}

test "LifecycleService: rejected veto is treated as a veto" {
    var service = LifecycleService.init(std.testing.allocator);
    defer service.deinit();

    const Context = struct {
        pending: ?*lifecycle.PendingVeto = null,
        failure: ?anyerror = null,
        vetoed: ?bool = null,

        fn regular(event: lifecycle.BeforeShutdownEvent, self: *@This()) !void {
            self.pending = event.vetoLater("regular");
        }
        fn errorListener(event: lifecycle.BeforeShutdownErrorEvent, self: *@This()) !void {
            self.failure = event.err;
        }
        fn beforeDone(context: *anyopaque, vetoed: bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.vetoed = vetoed;
        }
    };

    var context = Context{};
    _ = try service.on_before_shutdown.listen(&context, Context.regular);
    _ = try service.on_before_shutdown_error.listen(&context, Context.errorListener);
    service.handleBeforeShutdown(.quit, .{ .context = &context, .run = Context.beforeDone });
    context.pending.?.reject(error.TestVetoFailure);
    try std.testing.expectEqual(@as(?bool, true), context.vetoed);
    try std.testing.expectEqual(@as(?anyerror, error.TestVetoFailure), context.failure);
}

test "LifecycleService: final veto error is treated as a veto" {
    var service = LifecycleService.init(std.testing.allocator);
    defer service.deinit();

    const Context = struct {
        failure: ?anyerror = null,
        vetoed: ?bool = null,

        fn final(event: lifecycle.BeforeShutdownEvent, self: *@This()) !void {
            try event.finalVeto(.{ .context = self, .run = runFinal, .id = "final" });
        }
        fn runFinal(_: *anyopaque, _: lifecycle.VetoLater) anyerror!lifecycle.FinalVetoResult {
            return error.TestFinalVetoFailure;
        }
        fn errorListener(event: lifecycle.BeforeShutdownErrorEvent, self: *@This()) !void {
            self.failure = event.err;
        }
        fn beforeDone(context: *anyopaque, vetoed: bool) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.vetoed = vetoed;
        }
    };

    var context = Context{};
    _ = try service.on_before_shutdown.listen(&context, Context.final);
    _ = try service.on_before_shutdown_error.listen(&context, Context.errorListener);
    service.handleBeforeShutdown(.quit, .{ .context = &context, .run = Context.beforeDone });
    try std.testing.expectEqual(@as(?bool, true), context.vetoed);
    try std.testing.expectEqual(@as(?anyerror, error.TestFinalVetoFailure), context.failure);
}

test "LifecycleService: will-shutdown join completes the phase" {
    var service = LifecycleService.init(std.testing.allocator);
    defer service.deinit();

    const Context = struct {
        joined: bool = false,
        completed: bool = false,

        fn will(event: lifecycle.WillShutdownEvent, self: *@This()) !void {
            const handle = event.join(.{ .id = "test", .label = "test" }) orelse return error.JoinRejected;
            self.joined = true;
            handle.resolve();
        }
        fn done(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.completed = true;
        }
    };

    var context = Context{};
    _ = try service.on_will_shutdown.listen(&context, Context.will);
    service.handleWillShutdown(.quit, .{ .context = &context, .run = Context.done });
    try std.testing.expect(context.joined);
    try std.testing.expect(context.completed);
    try std.testing.expect(service.will_shutdown);
}

test "LifecycleService: shutdown veto suppresses will and did shutdown" {
    var service = LifecycleService.init(std.testing.allocator);
    defer service.deinit();

    const Context = struct {
        will: usize = 0,
        did: usize = 0,
        veto: usize = 0,

        fn before(event: lifecycle.BeforeShutdownEvent, _: *@This()) !void {
            event.veto(true, "before");
        }
        fn willListener(_: lifecycle.WillShutdownEvent, self: *@This()) !void {
            self.will += 1;
        }
        fn didListener(_: void, self: *@This()) !void {
            self.did += 1;
        }
        fn vetoListener(_: void, self: *@This()) !void {
            self.veto += 1;
        }
    };

    var context = Context{};
    _ = try service.on_before_shutdown.listen(&context, Context.before);
    _ = try service.on_will_shutdown.listen(&context, Context.willListener);
    _ = try service.on_did_shutdown.listen(&context, Context.didListener);
    _ = try service.on_shutdown_veto.listen(&context, Context.vetoListener);
    service.shutdown(.quit);
    try std.testing.expectEqual(@as(usize, 0), context.will);
    try std.testing.expectEqual(@as(usize, 0), context.did);
    try std.testing.expectEqual(@as(usize, 1), context.veto);
    try std.testing.expect(!service.will_shutdown);
}
