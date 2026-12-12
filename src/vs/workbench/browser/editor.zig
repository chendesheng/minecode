// Port of whenEditorClosed in src/vs/workbench/browser/editor.ts.
// The terminal uses file paths for resource identity and a continuation in
// place of a promise. A split can keep the same file open in another group.
const std = @import("std");
const editors = @import("../services/editor/common/editorService.zig");
const EditorInput = @import("../common/editor/editorInput.zig").EditorInput;
const diff = @import("../common/editor/diffEditorInput.zig");
const files = @import("../services/textfile/common/textFileService.zig");
const WorkingCopyService = @import("../services/workingCopy/common/workingCopyService.zig").WorkingCopyService;
const IWorkingCopy = @import("../services/workingCopy/common/workingCopy.zig").IWorkingCopy;
const Subscription = @import("../../base/common/event.zig").SignalSubscription;
const Continuation = @import("../../base/common/async.zig").Continuation;

pub const WaitResource = struct {
    path: []const u8,
    closed: bool = false,
};

/// Resources belong to the launcher and survive a window reload. Subscriptions
/// belong to one window and must be disposed before its services.
pub const EditorWait = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    editors: *const editors.IEditorService,
    copies: *WorkingCopyService,
    resources: []WaitResource,
    done: Continuation,
    close_listener: ?Subscription = null,
    dirty_listener: ?Subscription = null,

    pub fn whenEditorClosed(self: *EditorWait) !void {
        self.close_listener = try self.editors.on_did_close_editor.listenDisposable(self, onClose);
        errdefer self.deinit();
        try self.checkClosed();
    }

    pub fn deinit(self: *EditorWait) void {
        if (self.close_listener) |listener| listener.dispose();
        if (self.dirty_listener) |listener| listener.dispose();
        self.close_listener = null;
        self.dirty_listener = null;
    }

    fn matches(self: *EditorWait, path: []const u8, input: *EditorInput) bool {
        if (diff.is(input)) |sides| {
            return self.matches(path, sides.modified) or self.matches(path, sides.original);
        }
        const resource = input.resource orelse return false;
        return files.samePath(self.allocator, self.io, path, resource);
    }

    fn onClose(event: editors.IEditorCloseEvent, self: *EditorWait) !void {
        if (event.context == .MOVE) return;
        var open: ?[]editors.IEditorIdentifier = null;
        defer if (open) |items| self.allocator.free(items);
        for (self.resources) |*resource| {
            if (resource.closed or !self.matches(resource.path, event.editor)) continue;
            // This also covers REPLACE when the replacement has the same URI.
            if (open == null) open = try self.editors.getEditors(self.allocator);
            for (open.?) |other| {
                if (self.matches(resource.path, other.editor)) break;
            } else resource.closed = true;
        }
        try self.checkClosed();
    }

    fn checkClosed(self: *EditorWait) !void {
        for (self.resources) |resource| if (!resource.closed) return;
        // Auto-save can outlive the editor. Wait until the working copies
        // become clean, even when the last close was for another resource.
        for (self.resources) |resource| {
            if (self.copies.isDirty(resource.path, null)) {
                if (self.dirty_listener == null) self.dirty_listener = try self.copies.on_did_change_dirty.listenDisposable(self, onDirty);
                return;
            }
        }
        self.deinit();
        try self.done.call();
    }

    fn onDirty(_: *const IWorkingCopy, self: *EditorWait) !void {
        try self.checkClosed();
    }
};
