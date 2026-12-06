// Port of the startup-phase subset of
// `src/vs/workbench/common/contributions.ts`.
//
// Upstream registers workbench contributions with a `WorkbenchPhase` and the
// contribution registry instantiates them when the lifecycle reaches that
// phase and disposes owned instances on did-shutdown. This registry handles
// phase-based factories and existing startup callbacks;
// lazy/on-editor instantiations are not ported.
//
// `WorkspaceWatcher` is registered as `AfterRestored`, matching
// `src/vs/workbench/contrib/files/browser/files.contribution.ts`.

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

pub const WorkbenchContributions = struct {
    allocator: Allocator,
    entries: std.ArrayList(Entry),
    lifecycle: ?lifecycle_mod.ILifecycleService = null,

    shutdown_listener: ?@import("../../base/common/event.zig").SignalSubscription = null,
    instances: std.ArrayList(IDisposable) = .empty,
    disposed: bool = false,

    pub const IDisposable = @import("../../base/common/lifecycle.zig").IDisposable;
    const Entry = struct {
        phase: WorkbenchPhase,
        context: *anyopaque,
        factory: union(enum) {
            run: *const fn (*anyopaque) anyerror!void,
            create: *const fn (*anyopaque) anyerror!IDisposable,
        },
    };

    pub fn init(allocator: Allocator) WorkbenchContributions {
        return .{ .allocator = allocator, .entries = .empty };
    }

    pub fn deinit(self: *WorkbenchContributions) void {
        self.dispose();
        self.entries.deinit(self.allocator);
        self.instances.deinit(self.allocator);
    }

    pub fn dispose(self: *WorkbenchContributions) void {
        if (self.disposed) return;
        self.disposed = true;
        if (self.shutdown_listener) |listener| listener.dispose();
        if (self.lifecycle) |service| {
            inline for (comptime std.meta.tags(WorkbenchPhase)) |phase| {
                service.cancelWhen(phase.toLifecyclePhase(), self.continuation(phase));
            }
        }
        for (self.instances.items) |instance| instance.dispose();
        self.instances.clearRetainingCapacity();
        self.entries.clearRetainingCapacity();
    }

    fn onDidShutdown(_: void, self: *WorkbenchContributions) !void {
        self.dispose();
    }

    pub fn register(self: *WorkbenchContributions, phase: WorkbenchPhase, context: *anyopaque, run: *const fn (*anyopaque) anyerror!void) !void {
        try self.add(.{ .phase = phase, .context = context, .factory = .{ .run = run } });
    }

    pub fn registerInstance(self: *WorkbenchContributions, phase: WorkbenchPhase, context: *anyopaque, create: *const fn (*anyopaque) anyerror!IDisposable) !void {
        try self.add(.{ .phase = phase, .context = context, .factory = .{ .create = create } });
    }

    fn add(self: *WorkbenchContributions, entry: Entry) !void {
        if (self.disposed) return error.WorkbenchContributionsDisposed;
        if (self.lifecycle) |service| {
            if (service.phase().reached(entry.phase.toLifecyclePhase())) return self.instantiate(entry);
        }
        try self.entries.append(self.allocator, entry);
    }

    fn instantiate(self: *WorkbenchContributions, entry: Entry) !void {
        switch (entry.factory) {
            .run => |run| try run(entry.context),
            .create => |create| {
                const instance = try create(entry.context);
                errdefer instance.dispose();
                if (self.disposed) return instance.dispose();
                try self.instances.append(self.allocator, instance);
            },
        }
    }

    fn continuation(self: *WorkbenchContributions, comptime phase: WorkbenchPhase) lifecycle_mod.Continuation {
        return .{ .context = self, .run = struct {
            fn run(context: *anyopaque) !void {
                const registry: *WorkbenchContributions = @ptrCast(@alignCast(context));
                var i: usize = 0;
                var first_error: ?anyerror = null;
                while (i < registry.entries.items.len) {
                    if (registry.entries.items[i].phase == phase) {
                        const entry = registry.entries.orderedRemove(i);
                        registry.instantiate(entry) catch |err| {
                            if (first_error == null) first_error = err;
                        };
                    } else i += 1;
                }
                if (first_error) |err| return err;
            }
        }.run };
    }

    pub fn start(self: *WorkbenchContributions, accessor: @import("../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !void {
        const service = (try accessor.get(lifecycle_mod.lifecycle_service_id)).*;
        self.lifecycle = service;
        self.shutdown_listener = try service.on_did_shutdown.listenDisposable(self, onDidShutdown);
        inline for (comptime std.meta.tags(WorkbenchPhase)) |phase| {
            try service.when(phase.toLifecyclePhase(), self.continuation(phase));
        }
    }
};
