// Port of the working-copy identity/event subset of
// `src/vs/workbench/services/workingCopy/common/workingCopy.ts`.
const std = @import("std");

pub const WorkingCopyIdentifier = struct {
    /// Terminal adaptation: resources are canonical path strings.
    resource: []const u8,
    type_id: []const u8,
};

pub const WorkingCopyListener = struct {
    context: *anyopaque,
    callback: *const fn (context: *anyopaque) void,
};

pub const SaveCompletion = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!bool) void,
};

/// Mirrors upstream `IWorkingCopy` for the terminal working-copy service.
pub const BackupContent = struct {
    content: []u8,
    meta: ?[]u8 = null,
    pub fn deinit(self: BackupContent, a: std.mem.Allocator) void {
        a.free(self.content);
        if (self.meta) |meta| a.free(meta);
    }
};

pub const IWorkingCopy = struct {
    context: *anyopaque,
    resource: *const fn (context: *anyopaque) []const u8,
    resource_uri: ?*const fn (context: *anyopaque) std.Uri = null,
    type_id: *const fn (context: *anyopaque) []const u8,
    name: *const fn (context: *anyopaque) []const u8,
    is_dirty: *const fn (context: *anyopaque) bool,
    is_modified: *const fn (context: *anyopaque) bool,
    backup_fn: ?*const fn (*anyopaque, std.mem.Allocator) anyerror!BackupContent = null,
    restore_backup_fn: ?*const fn (*anyopaque, @import("workingCopyBackup.zig").WorkingCopyBackup) anyerror!void = null,
    request_save_fn: ?*const fn (*anyopaque, ?SaveCompletion) anyerror!void = null,
    save_fn: ?*const fn (context: *anyopaque) anyerror!void = null,
    revert_fn: ?*const fn (context: *anyopaque, soft: bool) anyerror!void = null,
    add_dirty_listener: *const fn (context: *anyopaque, listener: WorkingCopyListener) void,
    remove_dirty_listener: *const fn (context: *anyopaque, listener: WorkingCopyListener) void,
    add_content_listener: *const fn (context: *anyopaque, listener: WorkingCopyListener) void,
    remove_content_listener: *const fn (context: *anyopaque, listener: WorkingCopyListener) void,
    add_save_listener: *const fn (context: *anyopaque, listener: WorkingCopyListener) void,
    remove_save_listener: *const fn (context: *anyopaque, listener: WorkingCopyListener) void,

    pub fn backup(self: IWorkingCopy, allocator: std.mem.Allocator) !BackupContent {
        return (self.backup_fn orelse return error.BackupUnsupported)(self.context, allocator);
    }

    pub fn restoreBackup(self: IWorkingCopy, value: @import("workingCopyBackup.zig").WorkingCopyBackup) !void {
        try (self.restore_backup_fn orelse return error.BackupUnsupported)(self.context, value);
    }

    pub fn getResource(self: IWorkingCopy) []const u8 {
        return self.resource(self.context);
    }
    pub fn getResourceUri(self: IWorkingCopy) std.Uri {
        if (self.resource_uri) |callback| return callback(self.context);
        return .{ .scheme = "file", .path = .{ .raw = self.getResource() } };
    }
    pub fn getTypeId(self: IWorkingCopy) []const u8 {
        return self.type_id(self.context);
    }
    pub fn getName(self: IWorkingCopy) []const u8 {
        return self.name(self.context);
    }
    pub fn getDirty(self: IWorkingCopy) bool {
        return self.is_dirty(self.context);
    }
    pub fn requestSave(self: IWorkingCopy, completion: ?SaveCompletion) !void {
        if (self.request_save_fn) |request| return request(self.context, completion);
        try self.save();
        if (completion) |callback| callback.complete(callback.context, true);
    }
    pub fn save(self: IWorkingCopy) !void {
        const callback = self.save_fn orelse return error.SaveUnsupported;
        try callback(self.context);
    }
    /// Port of `IWorkingCopy.revert(options)`. `soft` mirrors upstream's
    /// shutdown revert: clear the modified state without re-reading the file.
    pub fn revert(self: IWorkingCopy, soft: bool) !void {
        const callback = self.revert_fn orelse return error.RevertUnsupported;
        try callback(self.context, soft);
    }
    pub fn getModified(self: IWorkingCopy) bool {
        return self.is_modified(self.context);
    }
};
