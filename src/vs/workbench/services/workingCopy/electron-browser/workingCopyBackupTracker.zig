// Port of the native shutdown participation in
// `src/vs/workbench/services/workingCopy/electron-browser/workingCopyBackupTracker.ts`
// and `.../common/workingCopyBackupTracker.ts`.
//
// Native final veto: when Hot Exit is available, flush working-copy backups
// instead of asking to save. The terminal has one window per process.
const std = @import("std");
const Allocator = std.mem.Allocator;
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const dialogs = @import("../../../../platform/dialogs/common/dialogs.zig");
const file_dialogs = @import("../../dialogs/browser/abstractFileDialogService.zig");
const lifecycle = @import("../../lifecycle/common/lifecycle.zig");
const LifecycleService = @import("../../lifecycle/common/lifecycleService.zig").LifecycleService;
const working_copy = @import("../common/workingCopy.zig");
const IWorkingCopy = working_copy.IWorkingCopy;
const WorkingCopyService = @import("../common/workingCopyService.zig").WorkingCopyService;

pub const WorkingCopyBackupTracker = struct {
    allocator: Allocator,
    working_copies: *WorkingCopyService,
    lifecycle_service: *LifecycleService,
    dialog_service: dialogs.IDialogService,
    listener: ?SignalSubscription = null,
    /// Set while the save confirmation is waiting for user input.
    pending: ?*PendingConfirm = null,
    backup_tracker: ?*@import("../common/workingCopyBackupTracker.zig").BackupTracker = null,
    notification: ?@import("../../../../platform/notification/common/notification.zig").INotificationService = null,
    veto_listener: ?SignalSubscription = null,
    auto_save_task: @import("../../../../base/common/windowDispatch.zig").Task = .{},
    auto_save_veto: ?*lifecycle.PendingVeto = null,
    auto_save_pending: ?*AutoSaveState = null,

    pub fn attachBackups(self: *WorkingCopyBackupTracker, tracker: *@import("../common/workingCopyBackupTracker.zig").BackupTracker, notification: @import("../../../../platform/notification/common/notification.zig").INotificationService) !void {
        self.backup_tracker = tracker;
        self.notification = notification;
        self.auto_save_task = .{ .queue = tracker.window, .context = self, .run = runAutoSave };
        self.veto_listener = try self.lifecycle_service.on_shutdown_veto.listenDisposable(self, onVeto);
    }

    fn onVeto(_: void, self: *WorkingCopyBackupTracker) !void {
        if (self.backup_tracker) |tracker| tracker.resumeOperations();
    }

    fn shouldBackup(self: *WorkingCopyBackupTracker) bool {
        const tracker = self.backup_tracker orelse return false;
        const config = tracker.configuration.hotExitConfiguration();
        if (config == .off) return false;
        return switch (self.lifecycle_service.shutdown_reason) {
            .quit, .reload => true,
            .close, .load => config == .onExitAndWindowClose and tracker.configuration.workspace.getWorkbenchState() != .EMPTY,
        };
    }

    pub fn init(
        allocator: Allocator,
        working_copies: *WorkingCopyService,
        lifecycle_service: *LifecycleService,
        dialog_service: dialogs.IDialogService,
    ) !*WorkingCopyBackupTracker {
        const self = try allocator.create(WorkingCopyBackupTracker);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .working_copies = working_copies,
            .lifecycle_service = lifecycle_service,
            .dialog_service = dialog_service,
        };
        self.listener = try lifecycle_service.on_before_shutdown.listenDisposable(self, onBeforeShutdown);
        return self;
    }

    pub fn deinit(self: *WorkingCopyBackupTracker) void {
        if (self.listener) |listener| listener.dispose();
        self.listener = null;
        self.auto_save_task.detach();
        if (self.auto_save_pending) |state| state.tracker = null;
        if (self.veto_listener) |listener| listener.dispose();
        if (self.backup_tracker) |tracker| tracker.deinit();
        // The confirmation owns a lifecycle veto handle; it is only pending
        // while the window is open, so the shutdown flow has already resolved
        // it before deinit. Detach a late dialog disposal from this record.
        if (self.pending) |state| {
            state.tracker = null;
            self.pending = null;
        }
        self.allocator.destroy(self);
    }

    fn onBeforeShutdown(event: lifecycle.BeforeShutdownEvent, self: *WorkingCopyBackupTracker) !void {
        try event.finalVeto(.{
            .context = self,
            .run = runFinalVeto,
            .id = "veto.backups",
        });
        if (self.backup_tracker) |tracker| {
            const modified = try self.working_copies.modifiedWorkingCopies(self.allocator);
            defer self.allocator.free(modified);
            for (modified) |copy| {
                if (std.mem.eql(u8, copy.getResourceUri().scheme, "file") and tracker.configuration.autoSaveEnabled(copy.getResource())) {
                    self.auto_save_veto = event.vetoLater("autosave.backups");
                    if (self.auto_save_veto != null) self.auto_save_task.post();
                    break;
                }
            }
        }
    }

    fn runAutoSave(context: *anyopaque, _: i64, _: bool) bool {
        const self: *WorkingCopyBackupTracker = @ptrCast(@alignCast(context));
        const modified = self.working_copies.modifiedWorkingCopies(self.allocator) catch {
            self.finishAutoSave();
            return false;
        };
        defer self.allocator.free(modified);
        const state = self.allocator.create(AutoSaveState) catch {
            self.finishAutoSave();
            return false;
        };
        state.* = .{ .allocator = self.allocator, .tracker = self };
        self.auto_save_pending = state;
        const tracker = self.backup_tracker.?;
        for (modified) |copy| {
            if (!std.mem.eql(u8, copy.getResourceUri().scheme, "file") or !tracker.configuration.autoSaveEnabled(copy.getResource())) continue;
            state.remaining += 1;
            copy.requestSave(.{ .context = state, .complete = AutoSaveState.complete }) catch AutoSaveState.complete(state, false);
        }
        AutoSaveState.complete(state, true);
        return true;
    }

    const AutoSaveState = struct {
        allocator: Allocator,
        tracker: ?*WorkingCopyBackupTracker,
        remaining: usize = 1, // guard synchronous completions during enumeration

        fn complete(context: *anyopaque, _: anyerror!bool) void {
            const self: *AutoSaveState = @ptrCast(@alignCast(context));
            self.remaining -= 1;
            if (self.remaining != 0) return;
            const owner = self.tracker;
            self.allocator.destroy(self);
            if (owner) |tracker| {
                tracker.auto_save_pending = null;
                tracker.finishAutoSave();
            }
        }
    };

    fn finishAutoSave(self: *WorkingCopyBackupTracker) void {
        const veto = self.auto_save_veto orelse return;
        self.auto_save_veto = null;
        // Remaining modified copies are backed up or confirmed by the final veto.
        veto.resolve(false);
    }

    fn runFinalVeto(context: *anyopaque, veto_later: lifecycle.VetoLater) anyerror!lifecycle.FinalVetoResult {
        const self: *WorkingCopyBackupTracker = @ptrCast(@alignCast(context));
        const modified = try self.working_copies.modifiedWorkingCopies(self.allocator);
        if (modified.len == 0) {
            self.allocator.free(modified);
            return .{ .now = false };
        }
        if (self.shouldBackup()) {
            const tracker = self.backup_tracker.?;
            tracker.suspended = true;
            tracker.flush(modified) catch |err| {
                self.allocator.free(modified);
                if (self.notification) |notifications| notifications.err(.{ .text = "Unable to preserve unsaved changes. Save or revert the affected editors before reloading or quitting." });
                std.log.err("Hot Exit failed: {s}", .{@errorName(err)});
                return .{ .now = true };
            };
            self.allocator.free(modified);
            return .{ .now = false };
        }
        const names = try self.allocator.alloc([]const u8, modified.len);
        for (modified, 0..) |copy, index| names[index] = copy.getName();

        const veto = veto_later.get("veto.backups") orelse {
            self.allocator.free(names);
            self.allocator.free(modified);
            return .{ .now = true };
        };
        const state = try self.allocator.create(PendingConfirm);
        state.* = .{
            .allocator = self.allocator,
            .tracker = self,
            .working_copies = self.working_copies,
            .veto = veto,
            .modified = modified,
            .names = names,
            .modified_before = self.working_copies.modifiedCount(),
        };
        self.pending = state;
        // The dialog callback owns its own reference; the initial reference is
        // released after showSaveConfirm returns, even when it completed
        // synchronously.
        state.retain();
        _ = file_dialogs.showSaveConfirm(self.allocator, self.dialog_service, names, .{
            .context = state,
            .complete = confirmComplete,
            .dispose = confirmDispose,
        }) catch |err| {
            resolve(state, true);
            state.release();
            state.release();
            return err;
        };
        state.release();
        return .{ .later = veto };
    }

    fn confirmComplete(context: *anyopaque, result: dialogs.ConfirmResult) void {
        const state: *PendingConfirm = @ptrCast(@alignCast(context));
        switch (result) {
            .CANCEL => resolve(state, true),
            .DONT_SAVE => {
                for (state.modified) |copy| copy.revert(true) catch {
                    resolve(state, true);
                    return;
                };
                resolve(state, false);
            },
            .SAVE => {
                state.saves_outstanding = state.modified.len;
                if (state.saves_outstanding == 0) {
                    resolve(state, false);
                    return;
                }
                for (state.modified) |copy| {
                    state.retain();
                    copy.requestSave(.{ .context = state, .complete = saveComplete }) catch {
                        finishSave(state, false);
                    };
                }
            },
        }
    }

    fn confirmDispose(context: *anyopaque) void {
        const state: *PendingConfirm = @ptrCast(@alignCast(context));
        state.release();
    }

    fn saveComplete(context: *anyopaque, result: anyerror!bool) void {
        const state: *PendingConfirm = @ptrCast(@alignCast(context));
        const saved = result catch false;
        finishSave(state, !saved);
    }

    fn finishSave(state: *PendingConfirm, failed: bool) void {
        if (failed) state.save_failed = true;
        if (state.saves_outstanding > 0) state.saves_outstanding -= 1;
        if (state.saves_outstanding == 0) {
            const modified_after = state.working_copies.modifiedCount();
            const saved_count = state.modified_before -| modified_after;
            const vetoed = state.save_failed or saved_count < state.modified.len;
            resolve(state, vetoed);
        }
        state.release();
    }

    /// Resolves the lifecycle veto exactly once and releases the copied file
    /// names. The pending record itself is ref-counted by the dialog and each
    /// in-flight save.
    fn resolve(state: *PendingConfirm, vetoed: bool) void {
        if (state.resolved) return;
        state.resolved = true;
        if (state.tracker) |tracker| {
            if (tracker.pending == state) tracker.pending = null;
        }
        state.allocator.free(state.modified);
        state.allocator.free(state.names);
        state.modified = &.{};
        state.names = &.{};
        state.veto.resolve(vetoed);
    }
};

const PendingConfirm = struct {
    allocator: Allocator,
    tracker: ?*WorkingCopyBackupTracker,
    working_copies: *WorkingCopyService,
    veto: *lifecycle.PendingVeto,
    modified: []const *const IWorkingCopy,
    names: []const []const u8,
    modified_before: usize,
    refs: usize = 1,
    resolved: bool = false,
    saves_outstanding: usize = 0,
    save_failed: bool = false,

    fn retain(self: *PendingConfirm) void {
        self.refs += 1;
    }

    fn release(self: *PendingConfirm) void {
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        if (self.refs != 0) return;
        if (!self.resolved) {
            self.allocator.free(self.modified);
            self.allocator.free(self.names);
        }
        self.allocator.destroy(self);
    }
};
