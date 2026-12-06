// Port of `src/vs/workbench/services/lifecycle/common/lifecycle.ts`.
// The terminal window has no browser `beforeunload`; the host starts the same
// veto-based shutdown sequence and only closes after `onDidShutdown`.
const Emitter = @import("../../../../base/common/event.zig").Emitter;

pub const LifecyclePhase = enum(u8) {
    Starting = 1,
    Ready = 2,
    Restored = 3,
    Eventually = 4,

    pub fn reached(self: LifecyclePhase, phase: LifecyclePhase) bool {
        return @backingInt(self) >= @backingInt(phase);
    }
};

pub const ShutdownReason = enum(u8) { close = 1, quit, reload, load };
pub const Continuation = @import("../../../../base/common/async.zig").Continuation;

/// Callback shape for the asynchronous shutdown stages. The terminal host
/// cannot await a promise, so the next stage is delivered through a callback
/// on the window event loop instead.
pub const ShutdownCallback = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque) void,
};

/// Before-shutdown completion reports whether the shutdown was vetoed.
pub const BeforeShutdownCompletion = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, bool) void,
};

/// Upstream `BeforeShutdownEvent.veto()` accepts `boolean | Promise<boolean>`.
/// A synchronous boolean is passed to `veto`; an asynchronous result uses a
/// pending veto that the participant resolves when its work completes.
pub const PendingVeto = struct {
    context: *anyopaque,
    resolve_fn: *const fn (context: *anyopaque, value: bool) void,
    reject_fn: *const fn (context: *anyopaque, err: anyerror) void,
    resolved: bool = false,

    pub fn resolve(self: *PendingVeto, value: bool) void {
        if (self.resolved) return;
        self.resolved = true;
        self.resolve_fn(self.context, value);
    }

    /// Upstream treats a rejected veto promise as a veto and reports it
    /// through `onBeforeShutdownError`.
    pub fn reject(self: *PendingVeto, err: anyerror) void {
        if (self.resolved) return;
        self.resolved = true;
        self.reject_fn(self.context, err);
    }
};

/// Terminal adaptation of the promise accepted by `finalVeto`: the function
/// starts an asynchronous confirmation and returns its pending result.
pub const FinalVetoResult = union(enum) {
    now: bool,
    later: *PendingVeto,
};

/// Helper handed to `FinalVeto.run` for creating its asynchronous result.
pub const VetoLater = struct {
    context: *anyopaque,
    call: *const fn (context: *anyopaque, id: []const u8) ?*PendingVeto,

    pub fn get(self: VetoLater, id: []const u8) ?*PendingVeto {
        return self.call(self.context, id);
    }
};

/// Upstream `InternalBeforeShutdownEvent.finalVeto()`: runs after every
/// regular veto and may itself be asynchronous.
pub const FinalVeto = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, veto_later: VetoLater) anyerror!FinalVetoResult,
    id: []const u8,
};

pub const BeforeShutdownEvent = struct {
    reason: ShutdownReason,
    context: *anyopaque,
    veto_fn: *const fn (context: *anyopaque, value: bool, id: []const u8) void,
    veto_later_fn: *const fn (context: *anyopaque, id: []const u8) ?*PendingVeto,
    final_veto_fn: *const fn (context: *anyopaque, value: FinalVeto) anyerror!void,

    pub fn veto(self: BeforeShutdownEvent, value: bool, id: []const u8) void {
        self.veto_fn(self.context, value, id);
    }

    /// Terminal adaptation of `veto(new Promise<boolean>(...))`: the caller
    /// resolves the returned handle when the asynchronous veto settles.
    pub fn vetoLater(self: BeforeShutdownEvent, id: []const u8) ?*PendingVeto {
        return self.veto_later_fn(self.context, id);
    }

    pub fn finalVeto(self: BeforeShutdownEvent, value: FinalVeto) !void {
        return self.final_veto_fn(self.context, value);
    }
};

pub const BeforeShutdownErrorEvent = struct {
    reason: ShutdownReason,
    err: anyerror,
};

pub const WillShutdownJoinerOrder = enum(u8) {
    /// Runs before the `Last` joiners while workbench services are functional.
    default = 1,
    /// Runs after all default joiners; only for work that has no workbench
    /// service dependencies left.
    last,
};

pub const WillShutdownJoiner = struct {
    id: []const u8,
    label: []const u8,
    order: WillShutdownJoinerOrder = .default,
};

/// Terminal adaptation of a joined `Promise<void>`. The participant resolves
/// the handle when its shutdown work finishes.
pub const WillShutdownJoin = struct {
    context: *anyopaque,
    resolve_fn: *const fn (context: *anyopaque) void,
    resolved: bool = false,

    pub fn resolve(self: *WillShutdownJoin) void {
        if (self.resolved) return;
        self.resolved = true;
        self.resolve_fn(self.context);
    }
};

pub const WillShutdownEvent = struct {
    reason: ShutdownReason,
    context: *anyopaque,
    join_fn: *const fn (context: *anyopaque, joiner: WillShutdownJoiner) ?*WillShutdownJoin,
    force_fn: *const fn (context: *anyopaque) void,

    pub fn join(self: WillShutdownEvent, joiner: WillShutdownJoiner) ?*WillShutdownJoin {
        return self.join_fn(self.context, joiner);
    }

    pub fn force(self: WillShutdownEvent) void {
        self.force_fn(self.context);
    }
};

pub const lifecycle_service_id = @import("../../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(ILifecycleService, "lifecycleService");

pub const ILifecycleService = struct {
    context: *anyopaque,
    phase_fn: *const fn (*anyopaque) LifecyclePhase,
    set_phase: *const fn (*anyopaque, LifecyclePhase) anyerror!void,
    when_fn: *const fn (*anyopaque, LifecyclePhase, Continuation) anyerror!void,
    cancel_when_fn: *const fn (*anyopaque, LifecyclePhase, Continuation) void,
    will_shutdown_fn: *const fn (*anyopaque) bool,
    on_before_shutdown: *Emitter(BeforeShutdownEvent),
    on_before_shutdown_error: *Emitter(BeforeShutdownErrorEvent),
    on_shutdown_veto: *Emitter(void),
    on_will_shutdown: *Emitter(WillShutdownEvent),
    on_did_shutdown: *Emitter(void),

    pub fn phase(self: ILifecycleService) LifecyclePhase {
        return self.phase_fn(self.context);
    }
    pub fn setPhase(self: ILifecycleService, value: LifecyclePhase) !void {
        try self.set_phase(self.context, value);
    }
    pub fn when(self: ILifecycleService, phase_value: LifecyclePhase, continuation: Continuation) !void {
        try self.when_fn(self.context, phase_value, continuation);
    }
    pub fn cancelWhen(self: ILifecycleService, phase_value: LifecyclePhase, continuation: Continuation) void {
        self.cancel_when_fn(self.context, phase_value, continuation);
    }
    pub fn willShutdown(self: ILifecycleService) bool {
        return self.will_shutdown_fn(self.context);
    }
};
