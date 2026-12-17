// Native local-process extension-host lifecycle controller (counterpart of
// `NativeExtensionService` in
// `src/vs/workbench/services/extensions/electron-browser/nativeExtensionService.ts`).
//
// Owns `IExtensionService` (`start`/`stop`/`restart`), description-delta
// reconciliation, and activation-event replay across host restarts. Uses a
// narrow `RuntimeHost` contract so it has no dependency on the concrete native
// terminal window.
const std = @import("std");
const ui = @import("ui");
const Extensions = @import("../api/browser/extensionHostAdapter.zig").Extensions;
const ExtensionServices = @import("../api/browser/extensionHostServices.zig").Services;
const ConfigurationService = @import("../services/configuration/browser/configurationService.zig").ConfigurationService;
const abstract = @import("../services/extensions/common/abstractExtensionService.zig");
const Service = @import("../contrib/extensions/browser/extensionsWorkbenchService.zig").ExtensionsWorkbenchService;
const dispatch = @import("../../base/common/windowDispatch.zig");
const SignalSubscription = @import("../../base/common/event.zig").SignalSubscription;
const extension_service = @import("../services/extensions/common/extensions.zig");
const Emitter = @import("../../base/common/event.zig").Emitter;
const ServiceCollection = @import("../../platform/instantiation/common/serviceCollection.zig").ServiceCollection;
const INotificationService = @import("../../platform/notification/common/notification.zig").INotificationService;
const ExtensionsRegistry = @import("../services/extensions/common/extensionsRegistry.zig").ExtensionsRegistry;

pub const RuntimeHost = struct {
    context: *anyopaque,
    allocator: std.mem.Allocator,
    io: std.Io,
    ui_window: *ui.Window,
    window_events: *dispatch.Queue,
    services: *ServiceCollection,
    extension_points: *ExtensionsRegistry,
    notifications: INotificationService,
    configuration: *const ?*ConfigurationService,
    extension_host_services: *const fn (context: *anyopaque) ExtensionServices,
};

const process_log = @import("../../platform/log/common/processLog.zig");
const ProposalPolicy = @import("../services/extensions/common/extensionHostManager.zig").ProposalPolicy;
const Extension = @import("../services/extensions/common/extensionsRegistry.zig").Extension;

/// NativeExtensionService starts a local process for this window. The Zig
/// adapter can also start from the built-in catalog after a scan failure.
/// The launch owns both pending paths. The installed service remains attached
/// with an empty inventory so enabling an extension can request a restart.
pub const WindowExtensionHost = struct {
    runtime_host: RuntimeHost,
    log: ?@import("../../platform/log/common/log.zig").ILogger = null,
    start_ms: i64 = 0,
    host: ?*Extensions = null,
    runtime: ?ExtensionHostRuntime = null,
    fallback: ?*Extensions.AsyncStart = null,

    pub const Options = struct {
        service: ?*Service,
        catalog: []const Extension = &.{},
        user_data_dir: ?[]const u8,
        runtime_dir: []const u8,
        proposal_policy: ProposalPolicy = .{},
    };

    pub fn start(self: *WindowExtensionHost, options: Options) !void {
        if (self.runtime != null or self.fallback != null or self.host != null) return;
        const native = self.runtime_host;
        const enabled = if (options.service) |service| service.enabledDescriptions().len != 0 else options.catalog.len != 0;
        if (!enabled) process_log.infoLog(self.log, "extension host disabled: no enabled extensions installed", .{});
        const data_dir = options.user_data_dir orelse {
            if (enabled) process_log.infoLog(self.log, "extension host disabled: no user data directory", .{});
            return;
        };
        if (enabled) {
            const script = try std.fs.path.join(native.allocator, &.{ options.runtime_dir, "extensionHost.mjs" });
            defer native.allocator.free(script);
            std.Io.Dir.cwd().access(native.io, script, .{}) catch {
                process_log.report(self.log, "extension host disabled: installed extensionHost.mjs is missing; run `zig build host` (details in README)", .{});
                return;
            };
            std.Io.Dir.cwd().createDirPath(native.io, data_dir) catch {};
        }
        if (options.service) |service| {
            self.runtime = .{
                .runtime_host = native,
                .service = service,
                .host = &self.host,
                .user_data_dir = data_dir,
                .runtime_dir = options.runtime_dir,
                .proposal_policy = options.proposal_policy,
            };
            errdefer self.runtime = null;
            try self.runtime.?.attach();
        }
        if (!enabled) return;
        const paths = if (options.service) |service|
            try abstract.resolveEnabledPaths(native.allocator, native.io, service.enabledDescriptions(), options.runtime_dir)
        else
            try abstract.resolveCatalogPaths(native.allocator, native.io, options.catalog, options.runtime_dir);
        defer abstract.freePaths(native.allocator, paths);
        if (self.runtime) |*runtime| {
            runtime.startAsync(paths, self, onStatus) catch |err| onStatus(self, false, err);
        } else {
            self.fallback = Extensions.AsyncStart.start(
                native.allocator,
                native.io,
                native.extension_host_services(native.context),
                paths,
                data_dir,
                options.runtime_dir,
                options.proposal_policy,
                self,
                onCatalogStart,
            ) catch |err| return onStatus(self, false, err);
        }
    }

    fn onCatalogStart(context: *anyopaque, started: ?*Extensions, err: ?anyerror) void {
        const self: *WindowExtensionHost = @ptrCast(@alignCast(context));
        self.fallback = null;
        self.host = started;
        onStatus(self, started != null, err);
    }

    fn onStatus(context: ?*anyopaque, started: bool, err: ?anyerror) void {
        const self: *WindowExtensionHost = @ptrCast(@alignCast(context.?));
        if (started) {
            process_log.infoLog(self.log, "startup: extension-host-ready={d}ms", .{
                std.Io.Timestamp.now(self.runtime_host.io, .awake).toMilliseconds() - self.start_ms,
            });
        } else if (err) |e| process_log.report(self.log, "extension host disabled: {s}", .{@errorName(e)});
    }

    /// Stop work before releasing any of the services borrowed by callbacks.
    /// The host stays alive while language-feature consumers release results.
    pub fn detach(self: *WindowExtensionHost) void {
        if (self.runtime) |*runtime| runtime.detach();
        if (self.fallback) |pending| pending.cancel();
        self.fallback = null;
    }
};

pub const ExtensionHostRuntime = struct {
    pub const StatusCallback = *const fn (context: ?*anyopaque, started: bool, err: ?anyerror) void;

    runtime_host: RuntimeHost,
    service: *Service,
    host: *?*Extensions,
    user_data_dir: []const u8,
    runtime_dir: []const u8,
    proposal_policy: ProposalPolicy = .{},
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
        if (self.runtime_host.services.has(extension_service.extension_service_id)) return error.ExtensionHostAlreadyAttached;
        try self.service.recordRuntime();
        self.on_will_stop = .init(self.runtime_host.allocator);
        self.reconcile_task = .{ .queue = self.runtime_host.window_events, .context = self, .run = reconcile };
        errdefer self.detach();
        self.extension_api = self.interface();
        _ = try self.runtime_host.services.set(extension_service.extension_service_id, &self.extension_api);
        try self.service.setRuntimeStatusService(if (self.host.*) |host| host.interface() else null);
        self.service.restart_host = .{ .context = self, .restart = restart };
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
            self.runtime_host.allocator,
            self.runtime_host.io,
            self.runtime_host.extension_host_services(self.runtime_host.context),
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
            self.runtime_host.ui_window.requestPresentation();
            if (self.queued) {
                self.queued = false;
                self.reconcile_task.post();
            }
            if (self.on_start) |cb| cb(self.on_start_context, true, null);
        } else {
            if (was_restarting) {
                self.clearRestartInventory();
                self.runtime_host.notifications.err(.{ .text = "Failed to restart extension host." });
                self.runtime_host.ui_window.requestPresentation();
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
        if (self.on_will_stop == null) return;
        self.runtime_host.services.removeInstance(extension_service.extension_service_id, &self.extension_api);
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
        while (events.next()) |event| self.runtime_host.allocator.free(event.*);
        self.requested_events.deinit(self.runtime_host.allocator);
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
        const allocator = self.runtime_host.allocator;
        const paths = abstract.resolveEnabledPaths(allocator, self.runtime_host.io, self.service.enabledDescriptions(), self.runtime_dir) catch return false;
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
        const a = self.runtime_host.allocator;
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
        const allocator = self.runtime_host.allocator;
        const io = self.runtime_host.io;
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
            try self.startAsync(paths, self.on_start_context, self.on_start);
            return;
        }
        try abstract.doHandleExtensionPoints(self.runtime_host.extension_points, null, &.{});
        if (self.runtime_host.configuration.*) |configuration| try configuration.reload();
        self.acceptRestartInventory();
        try self.service.setRuntimeStatusService(null);
        self.restarting = false;
        self.runtime_host.ui_window.requestPresentation();
        if (self.queued) {
            self.queued = false;
            self.reconcile_task.post();
        }
    }
};
