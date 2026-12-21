// Port of TextFileService.provideDecorations in
// src/vs/workbench/services/textfile/browser/textFileService.ts.
// The terminal resolver attaches TextFileEditorModel to writable files.
// Read-only virtual resources have no file working copy or lock badge here.
const std = @import("std");
const event = @import("../../../../base/common/event.zig");
const decorations = @import("../../decorations/common/decorations.zig");
const DecorationsService = @import("../../decorations/browser/decorationsService.zig").DecorationsService;
const Manager = @import("../common/textFileEditorModelManager.zig").TextFileEditorModelManager;

pub const TextFileModelDecorations = struct {
    files: *Manager,
    on_did_change: event.Emitter(std.Uri),
    resolved: event.SignalSubscription,
    orphaned: event.SignalSubscription,
    removed: event.SignalSubscription,
    registration: @import("../../../../base/common/lifecycle.zig").IDisposable,

    pub fn bind(self: *TextFileModelDecorations, files: *Manager, service: *DecorationsService) !void {
        self.files = files;
        self.on_did_change = .init(files.allocator);
        errdefer self.on_did_change.deinit();
        self.resolved = try files.on_did_resolve.listenDisposable(self, onDidResolve);
        errdefer self.resolved.dispose();
        self.orphaned = try files.on_did_change_orphaned.listenDisposable(self, changed);
        errdefer self.orphaned.dispose();
        self.removed = try files.on_did_remove.listenDisposable(self, changed);
        errdefer self.removed.dispose();
        self.registration = try service.registerDecorationsProvider(self.interface());
    }

    pub fn deinit(self: *TextFileModelDecorations) void {
        self.registration.dispose();
        self.removed.dispose();
        self.orphaned.dispose();
        self.resolved.dispose();
        self.on_did_change.deinit();
    }

    pub fn interface(self: *TextFileModelDecorations) decorations.IDecorationsProvider {
        return .{ .context = self, .on_did_change = &self.on_did_change, .provide_decorations = provideDecorations };
    }

    fn onDidResolve(model: *@import("../common/textFileEditorModel.zig").TextFileEditorModel, self: *TextFileModelDecorations) !void {
        if (model.isOrphaned()) try self.on_did_change.fire(model.document.model.uri());
    }

    fn changed(resource: std.Uri, self: *TextFileModelDecorations) !void {
        try self.on_did_change.fire(resource);
    }

    fn provideDecorations(context: *anyopaque, resource: std.Uri) ?decorations.IDecorationData {
        const self: *TextFileModelDecorations = @ptrCast(@alignCast(context));
        const model = self.files.get(resource) orelse return null;
        if (!model.isOrphaned()) return null;
        return .{ .color = "list.errorForeground", .strikethrough = true, .tooltip = "Deleted" };
    }
};
