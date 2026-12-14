// Port of `src/vs/workbench/common/contributions.ts`.
// Zig factories receive a fresh ServicesAccessor for each creation. Window
// dispatch supplies idle callbacks and a 50 ms slice in place of IdleDeadline.
const std = @import("std");
const Allocator = std.mem.Allocator;

const lifecycle_mod = @import("../services/lifecycle/common/lifecycle.zig");

pub const WorkbenchPhase = enum {
    block_startup,
    block_restore,
    after_restored,
    eventually,

    pub fn toLifecyclePhase(self: WorkbenchPhase) lifecycle_mod.LifecyclePhase {
        return switch (self) {
            .block_startup => .Starting,
            .block_restore => .Ready,
            .after_restored => .Restored,
            .eventually => .Eventually,
        };
    }
};

const pane_mod = @import("../services/editor/common/editorPaneService.zig");
const dispatch = @import("../../base/common/windowDispatch.zig");
const time = @import("../../base/common/timeCompat.zig");
const event = @import("../../base/common/event.zig");
const Accessor = @import("../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const InstantiationService = @import("../../platform/instantiation/common/instantiationService.zig").InstantiationService;

pub const Instantiation = union(enum) {
    phase: WorkbenchPhase,
    lazy,
    editor_type_id: []const u8,
};

pub const WorkbenchContributions = struct {
    allocator: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    lifecycle: ?lifecycle_mod.ILifecycleService = null,
    instantiation: ?*InstantiationService = null,
    panes: ?pane_mod.IEditorPaneService = null,
    shutdown_listener: ?event.SignalSubscription = null,
    pane_listener: ?event.SignalSubscription = null,
    instances: std.ArrayList(IDisposable) = .empty,
    instances_by_id: std.StringHashMapUnmanaged(*anyopaque) = .empty,
    idle: dispatch.Task = .{},
    idle_phase: ?WorkbenchPhase = null,
    eventually_pending: bool = false,
    disposed: bool = false,

    pub const IDisposable = @import("../../base/common/lifecycle.zig").IDisposable;
    const Entry = struct {
        id: ?[]const u8 = null,
        trigger: Instantiation,
        context: *anyopaque,
        factory: union(enum) {
            run: *const fn (*anyopaque) anyerror!void,
            create: *const fn (*anyopaque) anyerror!IDisposable,
            construct: *const fn (Accessor, *anyopaque) anyerror!IDisposable,
        },
        release: ?*const fn (Allocator, *anyopaque) void = null,
    };

    pub fn init(allocator: Allocator) WorkbenchContributions {
        return .{ .allocator = allocator };
    }

    pub fn attachWindow(self: *WorkbenchContributions, queue: *dispatch.Queue) void {
        self.idle = .{ .queue = queue, .idle = true, .context = self, .run = instantiateSome };
    }

    pub fn deinit(self: *WorkbenchContributions) void {
        self.dispose();
        self.entries.deinit(self.allocator);
        self.instances.deinit(self.allocator);
        self.instances_by_id.deinit(self.allocator);
    }

    pub fn dispose(self: *WorkbenchContributions) void {
        if (self.disposed) return;
        self.disposed = true;
        self.idle.cancel();
        self.idle_phase = null;
        self.eventually_pending = false;
        if (self.shutdown_listener) |listener| listener.dispose();
        if (self.pane_listener) |listener| listener.dispose();
        if (self.lifecycle) |service| {
            inline for (comptime std.meta.tags(WorkbenchPhase)) |phase| {
                service.cancelWhen(phase.toLifecyclePhase(), self.continuation(phase));
            }
        }
        self.instances_by_id.clearRetainingCapacity();
        for (self.instances.items) |instance| instance.dispose();
        self.instances.clearRetainingCapacity();
        for (self.entries.items) |entry| if (entry.release) |release| release(self.allocator, entry.context);
        self.entries.clearRetainingCapacity();
    }

    fn onDidShutdown(_: void, self: *WorkbenchContributions) !void {
        self.dispose();
    }

    pub fn register(self: *WorkbenchContributions, phase: WorkbenchPhase, context: *anyopaque, run: *const fn (*anyopaque) anyerror!void) !void {
        try self.add(.{ .trigger = .{ .phase = phase }, .context = context, .factory = .{ .run = run } });
    }

    pub fn registerInstance(self: *WorkbenchContributions, phase: WorkbenchPhase, context: *anyopaque, create: *const fn (*anyopaque) anyerror!IDisposable) !void {
        try self.add(.{ .trigger = .{ .phase = phase }, .context = context, .factory = .{ .create = create } });
    }

    fn Dependencies(comptime factory: anytype) type {
        return @typeInfo(@typeInfo(@TypeOf(factory)).@"fn".param_types[1].?).pointer.child;
    }

    pub fn registerWorkbenchContribution2(self: *WorkbenchContributions, id: ?[]const u8, comptime factory: anytype, dependencies: Dependencies(factory), trigger: Instantiation) !void {
        const Args = Dependencies(factory);
        const args = try self.allocator.create(Args);
        errdefer self.allocator.destroy(args);
        args.* = dependencies;
        const Factory = struct {
            fn create(accessor: Accessor, context: *anyopaque) anyerror!IDisposable {
                return factory(accessor, @as(*Args, @ptrCast(@alignCast(context))));
            }
            fn release(a: Allocator, context: *anyopaque) void {
                a.destroy(@as(*Args, @ptrCast(@alignCast(context))));
            }
        };
        try self.add(.{ .id = id, .trigger = trigger, .context = @ptrCast(args), .release = Factory.release, .factory = .{ .construct = Factory.create } });
    }

    fn add(self: *WorkbenchContributions, entry: Entry) !void {
        if (self.disposed) return error.WorkbenchContributionsDisposed;
        if (entry.id) |id| {
            if (self.instances_by_id.contains(id)) return error.DuplicateWorkbenchContribution;
            for (self.entries.items) |pending| if (pending.id) |other| {
                if (std.mem.eql(u8, other, id)) return error.DuplicateWorkbenchContribution;
            };
        } else if (entry.trigger != .phase) return error.MissingContributionId;
        if (self.lifecycle) |service| {
            const ready = switch (entry.trigger) {
                .phase => |phase| service.phase().reached(phase.toLifecyclePhase()),
                .editor_type_id => |id| self.panes.?.didInstantiateEditorPane(id),
                .lazy => false,
            };
            if (ready) return self.safeCreateContribution(entry);
        }
        try self.entries.append(self.allocator, entry);
    }

    fn safeCreateContribution(self: *WorkbenchContributions, entry: Entry) void {
        defer if (entry.release) |release| release(self.allocator, entry.context);
        self.instantiate(entry) catch |err| {
            std.log.scoped(.workbench).warn("Unable to create workbench contribution '{s}': {s}", .{ entry.id orelse "(legacy)", @errorName(err) });
        };
    }

    fn constructContribution(accessor: Accessor, entry: Entry) anyerror!IDisposable {
        return entry.factory.construct(accessor, entry.context);
    }

    fn instantiate(self: *WorkbenchContributions, entry: Entry) !void {
        if (entry.id) |id| if (self.instances_by_id.contains(id)) return;
        const instance = switch (entry.factory) {
            .run => |run| return run(entry.context),
            .create => |create| try create(entry.context),
            .construct => try self.instantiation.?.invokeFunction(constructContribution, .{entry}),
        };
        errdefer instance.dispose();
        if (self.disposed) return instance.dispose();
        try self.instances.ensureUnusedCapacity(self.allocator, 1);
        if (entry.id) |id| try self.instances_by_id.put(self.allocator, id, instance.context orelse return error.MissingContributionInstance);
        self.instances.appendAssumeCapacity(instance);
    }

    pub fn getWorkbenchContribution(self: *WorkbenchContributions, id: []const u8) !*anyopaque {
        if (self.disposed) return error.WorkbenchContributionsDisposed;
        if (self.lifecycle == null) return error.WorkbenchContributionsNotStarted;
        if (self.instances_by_id.get(id)) |instance| return instance;
        for (self.entries.items, 0..) |entry, i| if (entry.id) |other| {
            if (std.mem.eql(u8, id, other)) {
                self.safeCreateContribution(self.entries.orderedRemove(i));
                return self.instances_by_id.get(id) orelse error.ContributionCreationFailed;
            }
        };
        return error.UnknownWorkbenchContribution;
    }

    pub fn getIfCreated(self: *const WorkbenchContributions, comptime T: type) ?*T {
        return @ptrCast(@alignCast(self.instances_by_id.get(T.ID) orelse return null));
    }

    fn onEditor(id: []const u8, self: *WorkbenchContributions) !void {
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const trigger = self.entries.items[i].trigger;
            if (trigger == .editor_type_id and std.mem.eql(u8, trigger.editor_type_id, id)) {
                self.safeCreateContribution(self.entries.orderedRemove(i));
            } else i += 1;
        }
    }

    fn continuation(self: *WorkbenchContributions, comptime phase: WorkbenchPhase) lifecycle_mod.Continuation {
        return .{ .context = self, .run = struct {
            fn run(context: *anyopaque) !void {
                const registry: *WorkbenchContributions = @ptrCast(@alignCast(context));
                registry.doInstantiateByPhase(phase);
            }
        }.run };
    }

    fn doInstantiateByPhase(self: *WorkbenchContributions, phase: WorkbenchPhase) void {
        if (self.disposed) return;
        if (self.idle.queue != null and (phase == .after_restored or phase == .eventually)) {
            if (phase == .eventually and self.idle_phase == .after_restored) {
                self.eventually_pending = true;
                return;
            }
            self.doInstantiateWhenIdle(phase);
        } else self.drainPhase(phase, null);
    }

    fn doInstantiateWhenIdle(self: *WorkbenchContributions, phase: WorkbenchPhase) void {
        self.idle_phase = phase;
        const timeout: i64 = if (phase == .after_restored) 500 else 3000;
        self.idle.schedule(time.milliTimestamp(self.idle.queue.?.io) + timeout);
    }

    fn instantiateSome(ctx: *anyopaque, _: i64, _: bool) bool {
        const self: *WorkbenchContributions = @ptrCast(@alignCast(ctx));
        const phase = self.idle_phase orelse return false;
        self.drainPhase(phase, time.milliTimestamp(self.idle.queue.?.io) + 50);
        return true;
    }

    fn drainPhase(self: *WorkbenchContributions, phase: WorkbenchPhase, deadline: ?i64) void {
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const trigger = self.entries.items[i].trigger;
            if (trigger == .phase and trigger.phase == phase) {
                self.safeCreateContribution(self.entries.orderedRemove(i));
                if (self.disposed) return;
                if (deadline) |end| if (time.milliTimestamp(self.idle.queue.?.io) >= end) return self.doInstantiateWhenIdle(phase);
            } else i += 1;
        }
        if (deadline != null) {
            self.idle_phase = null;
            if (self.eventually_pending) {
                self.eventually_pending = false;
                self.doInstantiateWhenIdle(.eventually);
            }
        }
    }

    pub fn start(self: *WorkbenchContributions, accessor: Accessor) !void {
        const service = (try accessor.get(lifecycle_mod.lifecycle_service_id)).*;
        self.panes = (try accessor.get(pane_mod.editor_pane_service_id)).*;
        self.instantiation = try accessor.get(@import("../../platform/instantiation/common/instantiationService.zig").instantiation_service_id);
        self.lifecycle = service;
        self.shutdown_listener = try service.on_did_shutdown.listenDisposable(self, onDidShutdown);
        inline for (comptime std.meta.tags(WorkbenchPhase)) |phase| {
            try service.when(phase.toLifecyclePhase(), self.continuation(phase));
        }
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const trigger = self.entries.items[i].trigger;
            if (trigger == .editor_type_id and self.panes.?.didInstantiateEditorPane(trigger.editor_type_id)) {
                self.safeCreateContribution(self.entries.orderedRemove(i));
            } else i += 1;
        }
        self.pane_listener = try self.panes.?.on_will_instantiate_editor_pane.listenDisposable(self, onEditor);
    }
};
