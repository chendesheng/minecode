// Port of `src/vs/workbench/contrib/files/browser/editors/textFileSaveErrorHandler.ts`.
//
// Terminal adaptations: receives `INotificationService` and
// `TextFileEditorModelManager` through `Dependencies` instead of DI decorators,
// renders actions through `INotificationService.prompt` choices (so buttons are
// concrete `actions.Action` instances, which `notificationsViewer` casts to),
// and observes manager `on_did_save`/`on_did_revert` to close per-model error
// notifications (upstream `onFileSavedOrReverted`). Action execution calls
// `TextFileEditorModel.requestSaveWithOptions` (`ITextFileSaveOptions`
// `ignoreModifiedSince` for Overwrite; previous options for Retry).
//
// Omitted browser/unported parts: conflict-resolution diff editor and its
// context key (`ResolveSaveConflictAction`, `CONFLICT_RESOLUTION_SCHEME`),
// `ConfigureSaveConflictAction`, Save As, Save Elevated (admin/sudo) and Unlock
// actions. `Overwrite` and `Retry` actions are ported.

const std = @import("std");
const Allocator = std.mem.Allocator;
const notification = @import("../../../../../platform/notification/common/notification.zig");
const ServicesAccessor = @import("../../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const SignalSubscription = @import("../../../../../base/common/event.zig").SignalSubscription;
const IDisposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;
const EditorDocument = @import("../../../../../editor/common/services/editorDocument.zig").EditorDocument;
const text_file_model = @import("../../../../services/textfile/common/textFileEditorModel.zig");
const TextFileEditorModel = text_file_model.TextFileEditorModel;
const TextFileEditorModelManager = @import("../../../../services/textfile/common/textFileEditorModelManager.zig").TextFileEditorModelManager;

pub const TextFileSaveErrorHandler = struct {
    pub const ID = "workbench.contrib.textFileSaveErrorHandler";

    pub const Dependencies = struct {
        allocator: Allocator,
        manager: *TextFileEditorModelManager,
    };

    pub fn createContribution(accessor: ServicesAccessor, args: *Dependencies) !IDisposable {
        const notifications = try accessor.get(notification.notification_service_id);
        const self = try create(args.allocator, notifications, args.manager);
        return .from(TextFileSaveErrorHandler, self, destroyInstance);
    }

    pub fn create(allocator: Allocator, notifications: *notification.INotificationService, manager: *TextFileEditorModelManager) !*TextFileSaveErrorHandler {
        const self = try allocator.create(TextFileSaveErrorHandler);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .notifications = notifications,
            .manager = manager,
        };
        self.save_listener = try manager.on_did_save.listenDisposable(self, onModelSaved);
        errdefer if (self.save_listener) |listener| listener.dispose();
        self.revert_listener = try manager.on_did_revert.listenDisposable(self, onModelReverted);
        errdefer if (self.revert_listener) |listener| listener.dispose();
        manager.setSaveErrorHandler(.{ .context = self, .on_save_error = onSaveError });
        return self;
    }

    pub fn deinit(self: *TextFileSaveErrorHandler) void {
        if (self.manager.save_error_handler) |handler| {
            if (handler.context == @as(*anyopaque, @ptrCast(self))) self.manager.setSaveErrorHandler(null);
        }
        if (self.save_listener) |listener| listener.dispose();
        if (self.revert_listener) |listener| listener.dispose();
        self.save_listener = null;
        self.revert_listener = null;
        while (self.messages.count() != 0) {
            const key = blk: {
                var it = self.messages.keyIterator();
                break :blk it.next().?.*;
            };
            self.closeMessage(key);
        }
        self.messages.deinit(self.allocator);
    }

    fn destroyInstance(self: *TextFileSaveErrorHandler) void {
        self.deinit();
        self.allocator.destroy(self);
    }

    allocator: Allocator,
    notifications: *notification.INotificationService,
    manager: *TextFileEditorModelManager,
    // Map key slice is `entry.key` (owned by entry). Map holds one entry ref.
    messages: std.StringHashMapUnmanaged(*MessageContext) = .empty,
    save_listener: ?SignalSubscription = null,
    revert_listener: ?SignalSubscription = null,

    // Lifetime protocol: one reference held by the creator (transferred or
    // released after publish) and one by the map while `entry` is in `messages`.
    // Callbacks hold an extra reference so synchronous prompt callbacks or
    // reentrant close during `handle.close()` never touch freed storage.
    const MessageContext = struct {
        owner: *TextFileSaveErrorHandler,
        document: *EditorDocument,
        key: []u8,
        is_overwrite: bool,
        options: TextFileEditorModel.SaveOptions,
        handle: notification.INotificationHandle = undefined,
        handle_assigned: bool = false,
        handle_closed: bool = false,
        wants_close: bool = false,
        closing: bool = false,
        refs: usize = 2,

        fn release(self: *MessageContext) void {
            self.refs -= 1;
            if (self.refs != 0) return;
            const allocator = self.owner.allocator;
            const document = self.document;
            const key = self.key;
            allocator.destroy(self);
            allocator.free(key);
            document.release();
        }

        fn removeFromMap(self: *MessageContext) void {
            if (self.owner.messages.get(self.key)) |current| {
                if (current == self) {
                    _ = self.owner.messages.fetchRemove(self.key);
                    self.release();
                }
            }
        }

        fn closeNotification(self: *MessageContext) void {
            self.wants_close = true;
            if (self.closing) return;
            self.refs += 1;
            defer self.release();
            self.closing = true;
            defer self.closing = false;
            if (self.handle_assigned and !self.handle_closed) {
                self.handle_closed = true;
                self.handle.close();
                self.handle.release();
            }
            self.removeFromMap();
        }
    };

    fn initContext(self: *TextFileSaveErrorHandler, path: []const u8, document: *EditorDocument, is_overwrite: bool, options: TextFileEditorModel.SaveOptions) !*MessageContext {
        const entry = try self.allocator.create(MessageContext);
        errdefer self.allocator.destroy(entry);
        const key_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(key_copy);
        document.retain();
        errdefer document.release();
        entry.* = .{
            .owner = self,
            .document = document,
            .key = key_copy,
            .is_overwrite = is_overwrite,
            .options = options,
        };
        return entry;
    }

    fn closeMessage(self: *TextFileSaveErrorHandler, path: []const u8) void {
        if (self.messages.get(path)) |entry| entry.closeNotification();
    }

    fn onModelSaved(model: *TextFileEditorModel, self: *TextFileSaveErrorHandler) !void {
        self.closeMessage(model.document.path);
    }

    fn onModelReverted(model: *TextFileEditorModel, self: *TextFileSaveErrorHandler) !void {
        self.closeMessage(model.document.path);
    }

    fn onSaveError(context: *anyopaque, err: anyerror, model: *TextFileEditorModel, options: TextFileEditorModel.SaveOptions) void {
        const self: *TextFileSaveErrorHandler = @ptrCast(@alignCast(context));
        self.onSaveErrorInner(err, model, options) catch {};
    }

    fn onSaveErrorInner(self: *TextFileSaveErrorHandler, err: anyerror, model: *TextFileEditorModel, options: TextFileEditorModel.SaveOptions) !void {
        const path = model.document.path;
        // One error notification per model, replaced on a new failure.
        self.closeMessage(path);

        const is_conflict = err == error.FileModifiedSince;
        const message = if (is_conflict)
            try std.fmt.allocPrint(self.allocator, "Failed to save '{s}': The content of the file is newer. Please compare your version with the file contents or overwrite the content of the file with your changes.", .{std.fs.path.basename(path)})
        else
            try std.fmt.allocPrint(self.allocator, "Failed to save '{s}': {s}", .{ std.fs.path.basename(path), @errorName(err) });
        defer self.allocator.free(message);

        const entry = try self.initContext(path, model.document, is_conflict, options);
        errdefer {
            entry.closeNotification();
            entry.refs -= 1; // drop pending map reference on failed publish
            entry.release();
        }
        const handle = self.notifications.prompt(.Error, .{ .text = message }, &.{.{
            .label = if (is_conflict) "Overwrite" else "Retry",
            .context = entry,
            .run_fn = runChoice,
        }}, .{
            .on_cancel = .{ .context = entry, .run_fn = cancelChoice },
        });
        entry.handle = handle;
        entry.handle_assigned = true;
        // `prompt` may have invoked cancel synchronously before handle existed.
        if (entry.wants_close) entry.closeNotification();

        try self.messages.put(self.allocator, entry.key, entry);
        // Map now owns the pending reference; creator drops its own.
        entry.release();
        if (entry.wants_close) entry.removeFromMap();
    }

    fn runChoice(context: *anyopaque) void {
        const entry: *MessageContext = @ptrCast(@alignCast(context));
        entry.refs += 1;
        defer entry.release();
        const model = TextFileEditorModel.fromDocument(entry.document) orelse return;
        var options = entry.options;
        if (entry.is_overwrite) options.ignore_modified_since = true;
        model.requestSaveWithOptions(options, null) catch {};
        // Choice execution closes the prompt on keep_open=false; release map ref.
        entry.closeNotification();
    }

    fn cancelChoice(context: *anyopaque) void {
        const entry: *MessageContext = @ptrCast(@alignCast(context));
        entry.closeNotification();
    }
};
