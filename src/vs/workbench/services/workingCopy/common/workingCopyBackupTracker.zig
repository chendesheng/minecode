// Port of src/vs/workbench/services/workingCopy/common/workingCopyBackupTracker.ts.
// The window deadline queue replaces browser timers. Snapshot and atomic write
// are serialized on the owner, so a cancelled deadline cannot publish an older
// version after a later one.
const std = @import("std");
const Copy = @import("workingCopy.zig").IWorkingCopy;
const Copies = @import("workingCopyService.zig").WorkingCopyService;
const BackupService = @import("workingCopyBackupService.zig").WorkingCopyBackupService;
const Identifier = @import("workingCopyBackup.zig").WorkingCopyBackupIdentifier;
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const Configuration = @import("../../filesConfiguration/common/filesConfigurationService.zig").FilesConfigurationService;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;

pub const BackupTracker = struct {
    allocator: std.mem.Allocator,
    copies: *Copies,
    backups: *BackupService,
    window: *dispatch.Queue,
    configuration: *Configuration,
    pending: std.AutoHashMap(*anyopaque, *Pending),
    listeners: [4]?Subscription = @splat(null),
    suspended: bool = false,

    const Pending = struct {
        tracker: *BackupTracker,
        copy: Copy,
        version: u64 = 0,
        task: dispatch.Task,
        fn run(context: *anyopaque, _: i64, _: bool) bool {
            const self: *Pending = @ptrCast(@alignCast(context));
            const tracker = self.tracker;
            if (!tracker.suspended and self.copy.getModified()) tracker.write(self.copy) catch |err| {
                std.log.err("Working copy backup failed: {s}", .{@errorName(err)});
            };
            return false;
        }
    };

    pub fn init(a: std.mem.Allocator, copies: *Copies, backups: *BackupService, window: *dispatch.Queue, configuration: *Configuration) !*BackupTracker {
        const self = try a.create(BackupTracker);
        self.* = .{ .allocator = a, .copies = copies, .backups = backups, .window = window, .configuration = configuration, .pending = .init(a) };
        errdefer self.deinit();
        self.listeners[0] = try copies.on_did_register.listenDisposable(self, changed);
        self.listeners[1] = try copies.on_did_change_dirty.listenDisposable(self, changed);
        self.listeners[2] = try copies.on_did_change_content.listenDisposable(self, contentChanged);
        self.listeners[3] = try copies.on_did_unregister.listenDisposable(self, unregistered);
        const existing = try copies.workingCopies(a);
        defer a.free(existing);
        for (existing) |copy| if (copy.getModified()) try self.schedule(copy.*, false);
        return self;
    }

    pub fn deinit(self: *BackupTracker) void {
        for (self.listeners) |listener| if (listener) |sub| sub.dispose();
        var iterator = self.pending.valueIterator();
        while (iterator.next()) |entry| {
            entry.*.task.detach();
            self.allocator.destroy(entry.*);
        }
        self.pending.deinit();
        self.allocator.destroy(self);
    }

    pub fn identifier(copy: Copy) Identifier {
        return .{ .resource = copy.getResource(), .type_id = copy.getTypeId() };
    }

    fn changed(copy: *const Copy, self: *BackupTracker) !void {
        if (self.suspended or self.copies.get(.{ .resource = copy.getResource(), .type_id = copy.getTypeId() }) == null) return;
        if (copy.getModified()) {
            try self.schedule(copy.*, false);
        } else {
            self.cancel(copy.*);
            // A clean copy registered during restoration is not a discard.
            if (self.pending.contains(copy.context)) try self.backups.discard(identifier(copy.*));
        }
    }

    fn contentChanged(copy: *const Copy, self: *BackupTracker) !void {
        if (!self.suspended and copy.getModified() and self.copies.get(.{ .resource = copy.getResource(), .type_id = copy.getTypeId() }) != null) try self.schedule(copy.*, true);
    }

    fn unregistered(copy: *const Copy, self: *BackupTracker) !void {
        if (self.pending.fetchRemove(copy.context)) |entry| {
            entry.value.task.detach();
            self.allocator.destroy(entry.value);
        }
        if (!self.suspended) try self.backups.discard(identifier(copy.*));
    }

    fn cancel(self: *BackupTracker, copy: Copy) void {
        if (self.pending.get(copy.context)) |entry| entry.task.cancel();
    }

    fn schedule(self: *BackupTracker, copy: Copy, content_changed: bool) !void {
        const result = try self.pending.getOrPut(copy.context);
        if (!result.found_existing) {
            const entry = self.allocator.create(Pending) catch |err| {
                _ = self.pending.remove(copy.context);
                return err;
            };
            entry.* = .{ .tracker = self, .copy = copy, .task = .{ .queue = self.window, .context = entry, .run = Pending.run } };
            result.value_ptr.* = entry;
        }
        if (content_changed) result.value_ptr.*.version +%= 1;
        const delay: i64 = if (std.mem.eql(u8, copy.getResourceUri().scheme, "file") and self.configuration.hasShortAutoSaveDelay(copy.getResource())) 2000 else 1000;
        result.value_ptr.*.task.schedule(@import("../../../../base/common/timeCompat.zig").milliTimestamp(self.window.workerIo()) + delay);
    }

    pub fn write(self: *BackupTracker, copy: Copy) !void {
        const snapshot = try copy.backup(self.allocator);
        defer snapshot.deinit(self.allocator);
        const version = if (self.pending.get(copy.context)) |pending| pending.version else 0;
        try self.backups.backupVersion(identifier(copy), snapshot.content, snapshot.meta, version);
        std.log.info("working copy backup completed", .{});
    }

    pub fn flush(self: *BackupTracker, modified: []const *const Copy) !void {
        var iterator = self.pending.valueIterator();
        while (iterator.next()) |entry| entry.*.task.cancel();
        for (modified) |copy| try self.write(copy.*);
    }

    pub fn resumeOperations(self: *BackupTracker) void {
        self.suspended = false;
        const copies = self.copies.modifiedWorkingCopies(self.allocator) catch return;
        defer self.allocator.free(copies);
        for (copies) |copy| self.schedule(copy.*, false) catch {};
    }
};
