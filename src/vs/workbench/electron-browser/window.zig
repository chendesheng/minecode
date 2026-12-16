// Port of NativeWindow.trackClosedWaitFiles in src/vs/workbench/electron-browser/window.ts.
// A foreground terminal process releases its caller by shutting down instead
// of deleting a marker file. --editor also reports an explicit discard.
const std = @import("std");
const editor = @import("../browser/editor.zig");
const dialogs = @import("../../platform/dialogs/common/dialogs.zig");
const Subscription = @import("../../base/common/event.zig").SignalSubscription;
const dispatch = @import("../../base/common/windowDispatch.zig");
const IHostService = @import("../services/host/browser/host.zig").IHostService;
const IEditorService = @import("../services/editor/common/editorService.zig").IEditorService;
const WorkingCopyService = @import("../services/workingCopy/common/workingCopyService.zig").WorkingCopyService;

pub const EditorInvocation = struct {
    resources: []editor.WaitResource,
    discarded: bool = false,

    pub fn init(allocator: std.mem.Allocator, paths: []const []const u8) !EditorInvocation {
        const resources = try allocator.alloc(editor.WaitResource, paths.len);
        for (resources, paths) |*resource, path| resource.* = .{ .path = path };
        return .{ .resources = resources };
    }

    pub fn deinit(self: *EditorInvocation, allocator: std.mem.Allocator) void {
        allocator.free(self.resources);
    }

    pub fn exitStatus(self: *const EditorInvocation) u8 {
        return @intFromBool(self.discarded);
    }

    fn onConfirm(result: dialogs.ConfirmResult, self: *EditorInvocation) !void {
        if (result == .DONT_SAVE) self.discarded = true;
    }
};

pub const WaitWindow = struct {
    wait: editor.EditorWait,
    confirm: Subscription,
    shutdown: dispatch.Task,
    host: IHostService,

    pub fn trackClosedWaitFiles(self: *WaitWindow, invocation: *EditorInvocation, allocator: std.mem.Allocator, io: std.Io, queue: *dispatch.Queue, editors: *const IEditorService, copies: *WorkingCopyService, dialog_service: dialogs.IDialogService, host: IHostService) !void {
        const confirmations = dialog_service.on_did_confirm_save orelse return error.MissingSaveConfirmation;
        self.* = .{
            .wait = .{ .allocator = allocator, .io = io, .editors = editors, .copies = copies, .resources = invocation.resources, .done = .{ .context = self, .run = scheduleShutdown } },
            .confirm = try confirmations.listenDisposable(invocation, EditorInvocation.onConfirm),
            .shutdown = .{ .queue = queue, .context = self, .run = shutdownWindow },
            .host = host,
        };
        errdefer self.deinit();
        try self.wait.whenEditorClosed();
    }

    pub fn deinit(self: *WaitWindow) void {
        self.shutdown.detach();
        self.confirm.dispose();
        self.wait.deinit();
    }

    fn scheduleShutdown(context: *anyopaque) !void {
        const self: *WaitWindow = @ptrCast(@alignCast(context));
        // Finish removing panes and releasing their working copies first.
        self.shutdown.post();
    }

    fn shutdownWindow(context: *anyopaque, _: i64, _: bool) bool {
        const self: *WaitWindow = @ptrCast(@alignCast(context));
        self.host.shutdown() catch |err| std.log.err("Could not close editor window: {s}", .{@errorName(err)});
        return true;
    }
};

const instantiation = @import("../../platform/instantiation/common/instantiation.zig");
const descriptors = @import("../../platform/instantiation/common/descriptors.zig");
const lifecycle = @import("../services/lifecycle/common/lifecycle.zig");
const editors_mod = @import("../services/editor/common/editorService.zig");
const host_mod = @import("../services/host/browser/host.zig");

/// Port of NativeWindow's shutdown and wait-file lifetime. A terminal
/// acknowledges shutdown by returning from its loop after all joiners finish.
pub const NativeWindow = struct {
    allocator: std.mem.Allocator,
    editors: *const IEditorService,
    dialogs: dialogs.IDialogService,
    host: IHostService,
    shutdown: ShutdownExit = .{},
    shutdown_listener: Subscription,
    wait_window: ?WaitWindow = null,

    pub const descriptor = descriptors.SyncDescriptor(NativeWindow){
        .create = create,
        .dispose = dispose,
        .dependencies = &.{
            descriptors.dependency(editors_mod.editor_service_id),
            descriptors.dependency(dialogs.dialog_service_id),
            descriptors.dependency(host_mod.host_service_id),
            descriptors.dependency(lifecycle.lifecycle_service_id),
        },
    };

    fn create(allocator: std.mem.Allocator, accessor: instantiation.ServicesAccessor) !*NativeWindow {
        const self = try allocator.create(NativeWindow);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .editors = try accessor.get(editors_mod.editor_service_id),
            .dialogs = (try accessor.get(dialogs.dialog_service_id)).*,
            .host = (try accessor.get(host_mod.host_service_id)).*,
            .shutdown_listener = try (try accessor.get(lifecycle.lifecycle_service_id)).on_did_shutdown.listenDisposable(&self.shutdown, ShutdownExit.onDidShutdown),
        };
        return self;
    }

    pub fn trackClosedWaitFiles(self: *NativeWindow, invocation: *EditorInvocation, io: std.Io, queue: *dispatch.Queue, copies: *WorkingCopyService) !void {
        if (self.wait_window != null) return error.AlreadyTrackingWaitFiles;
        self.wait_window = @as(WaitWindow, undefined);
        errdefer self.wait_window = null;
        try self.wait_window.?.trackClosedWaitFiles(invocation, self.allocator, io, queue, self.editors, copies, self.dialogs, self.host);
    }

    pub fn stopTracking(self: *NativeWindow) void {
        if (self.wait_window) |*wait| wait.deinit();
        self.wait_window = null;
    }

    fn dispose(_: std.mem.Allocator, self: *NativeWindow) void {
        self.deinit();
    }

    pub fn deinit(self: *NativeWindow) void {
        self.stopTracking();
        self.shutdown_listener.dispose();
        self.allocator.destroy(self);
    }
};

pub const ShutdownExit = struct {
    requested: bool = false,

    pub fn onDidShutdown(_: void, self: *ShutdownExit) !void {
        self.requested = true;
    }
};
