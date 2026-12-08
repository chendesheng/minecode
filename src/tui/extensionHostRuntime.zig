// Native local-process lifecycle adapter. The portable Extensions workbench
// service decides when a host restart suffices and owns the accepted registry.
const std = @import("std");
const Extensions = @import("../vs/workbench/api/browser/extensionHostAdapter.zig").Extensions;
const abstract = @import("../vs/workbench/services/extensions/common/abstractExtensionService.zig");
const Service = @import("../vs/workbench/contrib/extensions/browser/extensionsWorkbenchService.zig").ExtensionsWorkbenchService;
const dispatch = @import("../vs/base/common/windowDispatch.zig");
const SignalSubscription = @import("../vs/base/common/event.zig").SignalSubscription;
const extension_service = @import("../vs/workbench/services/extensions/common/extensions.zig");
const Emitter = @import("../vs/base/common/event.zig").Emitter;
const Workbench = @import("workbenchWindow.zig").TerminalWorkbench;

pub const ExtensionHostRuntime = struct {
    pub const StatusCallback = *const fn (context: ?*anyopaque, started: bool, err: ?anyerror) void;

    workbench: *Workbench,
    service: *Service,
    host: *?*Extensions,
    user_data_dir: []const u8,
    runtime_dir: []const u8,
    proposal_policy: @import("../vs/workbench/services/extensions/common/extensionHostManager.zig").ProposalPolicy = .{},
    description_listener: ?SignalSubscription = null,
    reconcile_task: dispatch.Task = .{},
    pending_snapshot: ?abstract.RuntimeInventory = null,
    pending_start: ?*Extensions.AsyncStart = null,
    on_start_context: ?*anyopaque = null,
    on_start: ?StatusCallback = null,
    queued: bool = false,
    restarting: bool = false,
    stopped_paths: ?[]abstract.ExtensionPath = null,
    restart_inventory: ?abstract.RuntimeInventory = null,
    requested_events: std.StringHashMapUnmanaged(void) = .empty,
    on_will_stop: ?Emitter(extension_service.WillStopEvent) = null,
    extension_api: extension_service.IExtensionService = undefined,

    pub fn interface(self: *ExtensionHostRuntime) extension_service.IExtensionService {
        return .{ .context = self, .on_will_stop = &self.on_will_stop.?, .stop_fn = stop, .start_fn = start };
    }

    pub fn attach(self: *ExtensionHostRuntime) !void {
        try self.service.recordRuntime();
        self.on_will_stop = .init(self.workbench.allocator);
        self.extension_api = self.interface();
        _ = try self.workbench.services.set(extension_service.extension_service_id, &self.extension_api);
        try self.service.setRuntimeStatusService(if (self.host.*) |host| host.interface() else null);
        self.service.restart_host = .{ .context = self, .restart = restart };
        self.reconcile_task = .{ .queue = &self.workbench.window_events, .context = self, .run = reconcile };
        self.description_listener = try self.service.on_did_change_enabled_descriptions.listenSignal(self, descriptionsChanged);
    }

    /// Launches the local Node extension host asynchronously without blocking
    /// workbench startup or the first rendered frame. Fails fast synchronously
    /// with `error.ExtensionHostBundleMissing` if `extensionHost.mjs` is absent.
    pub fn startAsync(
        self: *ExtensionHostRuntime,
        paths: []const abstract.ExtensionPath,
        callback_context: ?*anyopaque,
        callback: ?StatusCallback,
    ) !void {
        if (self.pending_start != null or self.host.* != null or paths.len == 0) return;
        self.on_start_context = callback_context;
        self.on_start = callback;
        self.pending_start = try Extensions.AsyncStart.start(
            self.workbench.allocator,
            self.workbench.io,
            self.workbench.extensionHostServices(),
            paths,
            self.user_data_dir,
            self.runtime_dir,
            self.proposal_policy,
            self,
            onAsyncStartComplete,
        );
    }

    fn onAsyncStartComplete(context: *anyopaque, started: ?*Extensions, err: ?anyerror) void {
        const self: *ExtensionHostRuntime = @ptrCast(@alignCast(context));
        self.pending_start = null;
        const was_restarting = self.restarting;
        self.restarting = false;
        if (started) |host| {
            self.host.* = host;
            if (was_restarting) {
                var events = self.requested_events.keyIterator();
                while (events.next()) |event| host.host.activateByEvent(event.*, 0) catch |activation_err| {
                    std.log.warn("Extension activation replay failed: {s}", .{@errorName(activation_err)});
                };
                self.acceptRestartInventory();
                std.log.info("extension host restarted", .{});
            }
            self.service.setRuntimeStatusService(host.interface()) catch {};
            self.workbench.requestFrame();
            if (self.queued) {
                self.queued = false;
                self.reconcile_task.post();
            }
            if (self.on_start) |cb| cb(self.on_start_context, true, null);
        } else {
            if (was_restarting) {
                self.clearRestartInventory();
                self.workbench.notification_api.err(.{ .text = "Failed to restart extension host." });
                self.workbench.requestFrame();
            }
            if (self.on_start) |cb| cb(self.on_start_context, false, err);
        }
    }

    fn acceptRestartInventory(self: *ExtensionHostRuntime) void {
        const inventory = self.restart_inventory orelse return;
        self.restart_inventory = null;
        self.service.acceptRuntime(inventory) catch {};
    }

    fn clearRestartInventory(self: *ExtensionHostRuntime) void {
        if (self.restart_inventory) |*inventory| inventory.deinit();
        self.restart_inventory = null;
    }

    pub fn detach(self: *ExtensionHostRuntime) void {
        if (self.pending_start) |pending| {
            self.pending_start = null;
            pending.cancel();
        }
        self.service.restart_host = null;
        if (self.on_will_stop) |*emitter| emitter.deinit();
        self.on_will_stop = null;
        self.clearStopped();
        self.clearRestartInventory();
        var events = self.requested_events.keyIterator();
        while (events.next()) |event| self.workbench.allocator.free(event.*);
        self.requested_events.deinit(self.workbench.allocator);
        self.service.setRuntimeStatusService(null) catch {};
        if (self.description_listener) |listener| listener.dispose();
        self.description_listener = null;
        self.reconcile_task.schedule(null);
        if (self.host.*) |host| host.cancelDescriptionDelta(false);
        if (self.pending_snapshot) |*snapshot| snapshot.deinit();
        self.pending_snapshot = null;
    }

    fn descriptionsChanged(self: *ExtensionHostRuntime) !void {
        self.reconcile_task.post();
    }

    fn reconcile(context: *anyopaque, _: i64, _: bool) bool {
        const self: *ExtensionHostRuntime = @ptrCast(@alignCast(context));
        if (self.restarting or self.pending_snapshot != null or self.pending_start != null) {
            self.queued = true;
            return false;
        }
        const host = self.host.* orelse return false;
        const runtime = self.service.runtime orelse return false;
        if (!runtime.hasChanges(self.service.enabledDescriptions())) return false;
        const allocator = self.workbench.allocator;
        const paths = abstract.resolveEnabledPaths(allocator, self.workbench.io, self.service.enabledDescriptions(), self.runtime_dir) catch return false;
        defer abstract.freePaths(allocator, paths);
        var snapshot = abstract.RuntimeInventory.init(allocator, self.service.enabledDescriptions()) catch return false;
        const result = host.applyDescriptionDelta(paths, .{ .context = self, .complete = deltaComplete }) catch {
            snapshot.deinit();
            return false;
        };
        switch (result) {
            .unchanged => self.service.acceptRuntime(snapshot) catch {},
            .pending => self.pending_snapshot = snapshot,
            .restart_required => snapshot.deinit(),
        }
        return result != .restart_required;
    }

    fn deltaComplete(context: *anyopaque, accepted: bool) void {
        const self: *ExtensionHostRuntime = @ptrCast(@alignCast(context));
        var snapshot = self.pending_snapshot orelse return;
        self.pending_snapshot = null;
        if (accepted) self.service.acceptRuntime(snapshot) catch {} else snapshot.deinit();
        if (self.queued) {
            self.queued = false;
            self.reconcile_task.post();
        }
    }

    fn clearStopped(self: *ExtensionHostRuntime) void {
        const a = self.workbench.allocator;
        if (self.stopped_paths) |paths| abstract.freePaths(a, paths);
        self.stopped_paths = null;
    }

    fn restart(context: *anyopaque) !void {
        const self: *ExtensionHostRuntime = @ptrCast(@alignCast(context));
        if (!try stop(context, "Changing extension enablement", true)) return error.ExtensionRestartVetoed;
        try start(self);
    }

    fn stop(context: *anyopaque, reason: []const u8, apply_updates: bool) !bool {
        const self: *ExtensionHostRuntime = @ptrCast(@alignCast(context));
        if (self.pending_snapshot != null or self.restarting) return error.ExtensionOperationInProgress;
        var vetoed = false;
        try self.on_will_stop.?.fire(.{ .reason = reason, .vetoed = &vetoed });
        if (vetoed) return false;
        self.restarting = true;
        errdefer self.restarting = false;
        errdefer self.clearStopped();
        errdefer self.clearRestartInventory();
        const allocator = self.workbench.allocator;
        const io = self.workbench.io;
        const paths = if (apply_updates)
            try abstract.resolveEnabledPaths(allocator, io, self.service.enabledDescriptions(), self.runtime_dir)
        else if (self.service.runtime) |*runtime|
            try runtime.resolvePaths(allocator, io, self.runtime_dir)
        else
            return error.ExtensionHostUnavailable;
        self.stopped_paths = paths;
        if (apply_updates) self.restart_inventory = try abstract.RuntimeInventory.init(allocator, self.service.enabledDescriptions());
        if (paths.len > 0) {
            const script = try std.fs.path.join(allocator, &.{ self.runtime_dir, "extensionHost.mjs" });
            defer allocator.free(script);
            try std.Io.Dir.cwd().access(io, script, .{});
        }
        if (self.host.*) |old| {
            var events = old.host.requested_activation_events.keyIterator();
            while (events.next()) |event| {
                if (self.requested_events.contains(event.*)) continue;
                const owned = try allocator.dupe(u8, event.*);
                errdefer allocator.free(owned);
                try self.requested_events.put(allocator, owned, {});
            }
        }
        if (self.pending_start) |pending| {
            self.pending_start = null;
            pending.cancel();
        }
        self.reconcile_task.schedule(null);
        try self.service.setRuntimeStatusService(null);
        const old_host = self.host.*;
        self.host.* = null;
        if (old_host) |host| host.deinit();
        return true;
    }

    fn start(context: *anyopaque) !void {
        const self: *ExtensionHostRuntime = @ptrCast(@alignCast(context));
        const paths = self.stopped_paths orelse return error.ExtensionHostNotStopped;
        defer self.clearStopped();
        errdefer {
            self.restarting = false;
            self.clearRestartInventory();
        }
        if (paths.len > 0) {
            // The developer action and extension RPCs run inside a window
            // fiber. Use the same async handshake as initial startup; the
            // synchronous boot path would recursively dispatch the scheduler.
            try self.startAsync(paths, self.on_start_context, self.on_start);
            return;
        }
        try abstract.doHandleExtensionPoints(&self.workbench.extension_points, null, &.{});
        if (self.workbench.configuration) |configuration| try configuration.reload();
        self.acceptRestartInventory();
        try self.service.setRuntimeStatusService(null);
        self.restarting = false;
        self.workbench.requestFrame();
        if (self.queued) {
            self.queued = false;
            self.reconcile_task.post();
        }
    }
};
