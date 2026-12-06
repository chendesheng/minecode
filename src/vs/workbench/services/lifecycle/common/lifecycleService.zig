// Port of the phase barriers and asynchronous shutdown sequence in
// `src/vs/workbench/services/lifecycle/common/lifecycleService.ts` and
// `.../electron-browser/lifecycleService.ts`. The terminal host cannot await a
// promise; before-shutdown vetoes and will-shutdown joiners are explicit
// handles resolved on the window event loop. Before-shutdown ordering matches
// upstream (all regular vetoes, then the final veto, then will/did shutdown).
// Last-order joiner deferral is not exercised by a ported listener yet; the
// joiner order is carried on the handle for that future port.
const std = @import("std");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const lifecycle = @import("lifecycle.zig");
const Phase = lifecycle.LifecyclePhase;
const Continuation = lifecycle.Continuation;
const Allocator = std.mem.Allocator;

pub const LifecycleService = struct {
    allocator: Allocator,
    phase: Phase = .Starting,
    shutdown_reason: lifecycle.ShutdownReason = .quit,
    phase_when: std.EnumArray(Phase, std.ArrayList(Continuation)) = .initFill(.empty),
    will_shutdown: bool = false,
    on_before_shutdown: Emitter(lifecycle.BeforeShutdownEvent),
    on_before_shutdown_error: Emitter(lifecycle.BeforeShutdownErrorEvent),
    on_shutdown_veto: Emitter(void),
    on_will_shutdown: Emitter(lifecycle.WillShutdownEvent),
    on_did_shutdown: Emitter(void),
    before: BeforeState = .{},
    will: WillState = .{},

    const BeforeState = struct {
        active: bool = false,
        reason: lifecycle.ShutdownReason = .quit,
        completion: ?lifecycle.BeforeShutdownCompletion = null,
        pending: usize = 0,
        vetoed: bool = false,
        final: ?lifecycle.FinalVeto = null,
        final_pending: bool = false,
    };

    const WillState = struct {
        active: bool = false,
        reason: lifecycle.ShutdownReason = .quit,
        completion: ?lifecycle.ShutdownCallback = null,
        default_joiners: std.ArrayList(*JoinSlot) = .empty,
        last_joiners: std.ArrayList(*JoinSlot) = .empty,
        last_started: bool = false,
        forced: bool = false,
    };

    /// A pending veto outlives the emitter callback that created it. The
    /// phase state only holds counts and the completion callback.
    const Slot = struct {
        service: *LifecycleService,
        handle: lifecycle.PendingVeto,
        final: bool,

        fn resolve(context: *anyopaque, value: bool) void {
            const self: *Slot = @ptrCast(@alignCast(context));
            const service = self.service;
            const final = self.final;
            service.allocator.destroy(self);
            if (!service.before.active) return;
            if (final) {
                service.finishBefore(value);
                return;
            }
            if (service.before.pending > 0) service.before.pending -= 1;
            if (value) service.before.vetoed = true;
            if (service.before.pending == 0) service.afterRegularVetos();
        }

        fn reject(context: *anyopaque, err: anyerror) void {
            const self: *Slot = @ptrCast(@alignCast(context));
            const service = self.service;
            const final = self.final;
            service.allocator.destroy(self);
            if (!service.before.active) return;
            service.reportBeforeShutdownError(err);
            if (final) {
                service.finishBefore(true);
                return;
            }
            if (service.before.pending > 0) service.before.pending -= 1;
            service.before.vetoed = true;
            if (service.before.pending == 0) service.afterRegularVetos();
        }
    };

    /// A joined shutdown operation. The slot is unlinked before delivery so a
    /// later resolve can never touch freed state.
    const JoinSlot = struct {
        service: *LifecycleService,
        handle: lifecycle.WillShutdownJoin,
        order: lifecycle.WillShutdownJoinerOrder,

        fn resolve(context: *anyopaque) void {
            const self: *JoinSlot = @ptrCast(@alignCast(context));
            const service = self.service;
            const order = self.order;
            const list = switch (order) {
                .default => &service.will.default_joiners,
                .last => &service.will.last_joiners,
            };
            for (list.items, 0..) |item, index| {
                if (item == self) {
                    _ = list.orderedRemove(index);
                    break;
                }
            }
            service.allocator.destroy(self);
            if (!service.will.active) return;
            if (order == .default and service.will.default_joiners.items.len == 0) service.startLastJoiners();
            if (order == .last and service.will.last_started and service.will.last_joiners.items.len == 0) service.finishWill();
        }
    };

    pub fn init(allocator: Allocator) LifecycleService {
        return .{
            .allocator = allocator,
            .on_before_shutdown = .init(allocator),
            .on_before_shutdown_error = .init(allocator),
            .on_shutdown_veto = .init(allocator),
            .on_will_shutdown = .init(allocator),
            .on_did_shutdown = .init(allocator),
        };
    }

    pub fn deinit(self: *LifecycleService) void {
        for (&self.phase_when.values) |*queue| queue.deinit(self.allocator);
        self.on_before_shutdown.deinit();
        self.on_before_shutdown_error.deinit();
        self.on_shutdown_veto.deinit();
        self.on_will_shutdown.deinit();
        self.on_did_shutdown.deinit();
        self.will.default_joiners.deinit(self.allocator);
        self.will.last_joiners.deinit(self.allocator);
    }

    pub fn interface(self: *LifecycleService) lifecycle.ILifecycleService {
        return .{
            .context = self,
            .phase_fn = phaseContext,
            .set_phase = setPhaseContext,
            .when_fn = whenContext,
            .cancel_when_fn = cancelWhenContext,
            .will_shutdown_fn = willShutdownContext,
            .on_before_shutdown = &self.on_before_shutdown,
            .on_before_shutdown_error = &self.on_before_shutdown_error,
            .on_shutdown_veto = &self.on_shutdown_veto,
            .on_will_shutdown = &self.on_will_shutdown,
            .on_did_shutdown = &self.on_did_shutdown,
        };
    }

    pub fn setPhase(self: *LifecycleService, value: Phase) !void {
        if (!value.reached(self.phase)) return error.LifecycleCannotGoBackwards;
        if (self.phase == value) return;
        self.phase = value;
        const barrier = self.phase_when.getPtr(value);
        var callbacks = barrier.*;
        barrier.* = .empty;
        defer callbacks.deinit(self.allocator);
        var first_error: ?anyerror = null;
        for (callbacks.items) |callback| {
            callback.run(callback.context) catch |err| {
                if (first_error == null) first_error = err;
            };
        }
        if (first_error) |err| return err;
    }

    pub fn when(self: *LifecycleService, value: Phase, continuation: Continuation) !void {
        if (self.phase.reached(value)) return continuation.run(continuation.context);
        try self.phase_when.getPtr(value).append(self.allocator, continuation);
    }

    /// Host-initiated close. Mirrors the Electron main-process/`beforeunload`
    /// sequence: before-shutdown vetoes, then will-shutdown joiners, then the
    /// did-shutdown event. A veto ends the sequence without later events.
    pub fn shutdown(self: *LifecycleService, reason: lifecycle.ShutdownReason) void {
        if (self.before.active or self.will.active or self.will_shutdown) return;
        self.handleBeforeShutdown(reason, .{ .context = self, .run = afterBeforeShutdown });
    }

    pub fn handleBeforeShutdown(self: *LifecycleService, reason: lifecycle.ShutdownReason, completion: lifecycle.BeforeShutdownCompletion) void {
        if (self.before.active) return completion.run(completion.context, true);
        self.shutdown_reason = reason;
        self.before = .{ .active = true, .reason = reason, .completion = completion };
        if (self.on_before_shutdown.hasListeners()) {
            self.on_before_shutdown.fire(.{
                .reason = reason,
                .context = self,
                .veto_fn = vetoContext,
                .veto_later_fn = vetoLaterContext,
                .final_veto_fn = finalVetoContext,
            }) catch |err| self.reportBeforeShutdownError(err);
        }
        self.afterRegularVetos();
    }

    pub fn handleWillShutdown(self: *LifecycleService, reason: lifecycle.ShutdownReason, completion: lifecycle.ShutdownCallback) void {
        if (self.will.active) return completion.run(completion.context);
        self.will_shutdown = true;
        self.will = .{ .active = true, .reason = reason, .completion = completion };
        if (self.on_will_shutdown.hasListeners()) {
            self.on_will_shutdown.fire(.{
                .reason = reason,
                .context = self,
                .join_fn = joinContext,
                .force_fn = forceContext,
            }) catch {};
        }
        self.afterWillShutdownJoiners();
    }

    pub fn fireDidShutdown(self: *LifecycleService) void {
        self.on_did_shutdown.fire({}) catch {};
    }

    fn afterBeforeShutdown(context: *anyopaque, vetoed: bool) void {
        const self: *LifecycleService = @ptrCast(@alignCast(context));
        if (vetoed) return;
        self.handleWillShutdown(self.shutdown_reason, .{ .context = self, .run = afterWillShutdown });
    }

    fn afterWillShutdown(context: *anyopaque) void {
        const self: *LifecycleService = @ptrCast(@alignCast(context));
        self.fireDidShutdown();
    }

    fn afterRegularVetos(self: *LifecycleService) void {
        if (!self.before.active) return;
        // Upstream awaits every regular veto before running the final veto.
        if (self.before.pending > 0) return;
        // A final veto that returned a pending handle resumes through
        // finishBefore when the handle resolves.
        if (self.before.final_pending) return;
        if (self.before.vetoed) return self.finishBefore(true);
        if (self.before.final) |final| {
            self.before.final = null;
            self.before.final_pending = true;
            const result = final.run(final.context, .{ .context = self, .call = finalVetoLaterContext }) catch |err| {
                self.reportBeforeShutdownError(err);
                return self.finishBefore(true);
            };
            switch (result) {
                .now => |value| self.finishBefore(value),
                .later => {}, // resolved by the pending final-veto slot
            }
            return;
        }
        self.finishBefore(false);
    }

    fn finishBefore(self: *LifecycleService, vetoed: bool) void {
        if (!self.before.active) return;
        const completion = self.before.completion;
        self.before = .{};
        // Upstream fires onShutdownVeto before the native cancel channel.
        if (vetoed) self.on_shutdown_veto.fire({}) catch {};
        if (completion) |callback| callback.run(callback.context, vetoed);
    }

    fn reportBeforeShutdownError(self: *LifecycleService, err: anyerror) void {
        self.on_before_shutdown_error.fire(.{ .reason = self.before.reason, .err = err }) catch {};
    }

    fn vetoContext(context: *anyopaque, value: bool, id: []const u8) void {
        _ = id;
        const self: *LifecycleService = @ptrCast(@alignCast(context));
        if (!self.before.active) return;
        if (value) self.before.vetoed = true;
        if (self.before.pending == 0) self.afterRegularVetos();
    }

    fn vetoLaterContext(context: *anyopaque, id: []const u8) ?*lifecycle.PendingVeto {
        _ = id;
        const self: *LifecycleService = @ptrCast(@alignCast(context));
        if (!self.before.active) return null;
        return self.newPending(false);
    }

    fn finalVetoLaterContext(context: *anyopaque, id: []const u8) ?*lifecycle.PendingVeto {
        _ = id;
        const self: *LifecycleService = @ptrCast(@alignCast(context));
        if (!self.before.active or !self.before.final_pending) return null;
        return self.newPending(true);
    }

    fn newPending(self: *LifecycleService, final: bool) ?*lifecycle.PendingVeto {
        const slot = self.allocator.create(Slot) catch return null;
        slot.* = .{
            .service = self,
            .handle = .{ .context = slot, .resolve_fn = Slot.resolve, .reject_fn = Slot.reject },
            .final = final,
        };
        if (!final) self.before.pending += 1;
        return &slot.handle;
    }

    fn finalVetoContext(context: *anyopaque, value: lifecycle.FinalVeto) anyerror!void {
        const self: *LifecycleService = @ptrCast(@alignCast(context));
        if (!self.before.active) return error.ShutdownNotInProgress;
        if (self.before.final != null) return error.FinalVetoAlreadyDefined;
        self.before.final = value;
    }

    fn afterWillShutdownJoiners(self: *LifecycleService) void {
        if (!self.will.active) return;
        if (self.will.default_joiners.items.len == 0) return self.startLastJoiners();
        if (self.will.forced) self.finishWill();
    }

    fn startLastJoiners(self: *LifecycleService) void {
        if (!self.will.active or self.will.last_started) return;
        self.will.last_started = true;
        if (self.will.last_joiners.items.len == 0) self.finishWill();
    }

    fn finishWill(self: *LifecycleService) void {
        if (!self.will.active) return;
        const completion = self.will.completion;
        var default_joiners = self.will.default_joiners;
        var last_joiners = self.will.last_joiners;
        self.will = .{};
        default_joiners.deinit(self.allocator);
        last_joiners.deinit(self.allocator);
        if (completion) |callback| callback.run(callback.context);
    }

    fn joinContext(context: *anyopaque, joiner: lifecycle.WillShutdownJoiner) ?*lifecycle.WillShutdownJoin {
        const self: *LifecycleService = @ptrCast(@alignCast(context));
        if (!self.will.active or self.will.forced) return null;
        const slot = self.allocator.create(JoinSlot) catch return null;
        slot.* = .{
            .service = self,
            .handle = .{ .context = slot, .resolve_fn = JoinSlot.resolve },
            .order = joiner.order,
        };
        const list = switch (joiner.order) {
            .default => &self.will.default_joiners,
            .last => &self.will.last_joiners,
        };
        list.append(self.allocator, slot) catch {
            self.allocator.destroy(slot);
            return null;
        };
        return &slot.handle;
    }

    fn forceContext(context: *anyopaque) void {
        const self: *LifecycleService = @ptrCast(@alignCast(context));
        if (!self.will.active) return;
        self.will.forced = true;
        self.finishWill();
    }

    fn phaseContext(context: *anyopaque) Phase {
        const self: *LifecycleService = @ptrCast(@alignCast(context));
        return self.phase;
    }
    fn setPhaseContext(context: *anyopaque, value: Phase) !void {
        const self: *LifecycleService = @ptrCast(@alignCast(context));
        try self.setPhase(value);
    }
    fn whenContext(context: *anyopaque, value: Phase, continuation: Continuation) !void {
        const self: *LifecycleService = @ptrCast(@alignCast(context));
        try self.when(value, continuation);
    }
    fn cancelWhenContext(context: *anyopaque, phase: Phase, continuation: Continuation) void {
        const self: *LifecycleService = @ptrCast(@alignCast(context));
        const queue = self.phase_when.getPtr(phase);
        for (queue.items, 0..) |item, i| {
            if (item.context == continuation.context and item.run == continuation.run) {
                _ = queue.orderedRemove(i);
                return;
            }
        }
    }
    fn willShutdownContext(context: *anyopaque) bool {
        const self: *LifecycleService = @ptrCast(@alignCast(context));
        return self.will_shutdown;
    }
};
