// Port of the native shutdown participation in
// `src/vs/workbench/services/workingCopy/electron-browser/workingCopyBackupTracker.ts`
// and `.../common/workingCopyBackupTracker.ts`.
//
// Upstream registers a final before-shutdown veto that saves, reverts or
// cancels modified working copies (hot exit/backups if configured). The
// terminal window registers the same final veto and dialog. Backup scheduling,
// backup restore, auto-save-on-shutdown and the shutdown save-participant skip
// are not ported yet, so the shutdown path always asks and saves through the
// normal working-copy save path.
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
    }

    fn runFinalVeto(context: *anyopaque, veto_later: lifecycle.VetoLater) anyerror!lifecycle.FinalVetoResult {
        const self: *WorkingCopyBackupTracker = @ptrCast(@alignCast(context));
        const modified = try self.working_copies.modifiedWorkingCopies(self.allocator);
        if (modified.len == 0) {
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
                for (state.modified) |copy| copy.revert(true) catch {};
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
