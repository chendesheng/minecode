// Port of src/vs/workbench/contrib/markers/browser/markersTreeViewer.ts.
// Marker pointers identify rows for the lifetime of a service projection.
const std = @import("std");
const Allocator = std.mem.Allocator;
const markers = @import("../../../../platform/markers/common/markers.zig");
const MarkersViewMode = @import("../common/markers.zig").MarkersViewMode;
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const quickfix = @import("markersQuickFix.zig");
const ActionSet = @import("../../../../editor/contrib/codeAction/browser/codeAction.zig").ManagedCodeActionSet;
const QuickFixAction = @import("markersViewActions.zig").QuickFixAction;

pub const MarkerViewModel = struct {
    marker: *const markers.Marker,
    multiline: bool = true,
    quick_fix_action: QuickFixAction,
    controller: ?*quickfix.Controller = null,
    model_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    pending_request: ?*quickfix.Request = null,
    action_set: ?*ActionSet = null,
    picker: ?*quickfix.Picker = null,

    pub fn setQuickFixes(self: *MarkerViewModel, actions: *ActionSet) !void {
        const labels = try actions.arena.allocator().alloc([]const u8, actions.valid_actions.len);
        for (actions.valid_actions, 0..) |item, index| labels[index] = item.action.title;
        self.action_set = actions;
        self.quick_fix_action.setQuickFixes(labels);
        self.quick_fix_action.autoFixable(actions.hasAutoFix());
    }

    pub fn showLightBulb(self: *MarkerViewModel) void {
        if (self.model_listener != null or self.pending_request != null or self.action_set != null) return;
        const controller = self.controller orelse return;
        if (controller.services.language_features_api == null) return;
        const models = controller.services.model_service;
        if (models.getModel(self.marker.resource.toUri())) |model| {
            controller.getCodeActions(self, model.textEditorModel);
        } else {
            self.model_listener = models.on_model_added.listenDisposable(self, onModelAdded) catch return;
        }
    }

    fn onModelAdded(added: @import("../../../../editor/common/services/resolverService.zig").IResolvedTextEditorModel, self: *MarkerViewModel) !void {
        const controller = self.controller orelse return;
        const model = controller.services.model_service.getModel(self.marker.resource.toUri()) orelse return;
        if (model.textEditorModel != added.textEditorModel) return;
        if (self.model_listener) |listener| listener.dispose();
        self.model_listener = null;
        controller.getCodeActions(self, model.textEditorModel);
    }

    fn destroy(self: *MarkerViewModel, allocator: Allocator) void {
        if (self.model_listener) |listener| listener.dispose();
        if (self.pending_request) |pending| pending.cancel();
        self.quick_fix_action.deinit();
        if (self.picker) |picker| {
            picker.detach(self.action_set.?);
        } else if (self.action_set) |actions| actions.dispose();
        allocator.destroy(self);
    }
};

/// Portable per-marker view-model state plus view-mode/multiline state needed
/// by the Markers table. Upstream uses marker ids and disposable map entries;
/// the terminal uses the stable marker pointer as the map key.
pub const MarkersViewModel = struct {
    allocator: Allocator,
    multiline: bool = true,
    view_mode: MarkersViewMode = .tree,
    view_mode_key: contextkey.IContextKey,
    on_did_change_view_mode: @import("../../../../base/common/event.zig").Emitter(MarkersViewMode),
    quick_fixes: ?*quickfix.Controller = null,
    states: std.AutoHashMap(*const markers.Marker, *MarkerViewModel),

    pub fn bindViewMode(service: contextkey.IContextKeyService) !contextkey.IContextKey {
        return service.createKey(@import("../common/markers.zig").MARKERS_VIEW_MODE_CONTEXT_KEY, .{ .string = "tree" });
    }

    pub fn init(allocator: Allocator, key: contextkey.IContextKey) MarkersViewModel {
        return .{
            .view_mode_key = key,
            .on_did_change_view_mode = .init(allocator),
            .allocator = allocator,
            .states = std.AutoHashMap(*const markers.Marker, *MarkerViewModel).init(allocator),
        };
    }

    pub fn deinit(self: *MarkersViewModel) void {
        self.on_did_change_view_mode.deinit();
        self.view_mode_key.reset();
        var iterator = self.states.valueIterator();
        while (iterator.next()) |view_model| view_model.*.destroy(self.allocator);
        self.states.deinit();
        self.* = undefined;
    }

    pub fn add(self: *MarkersViewModel, marker: *const markers.Marker) !*MarkerViewModel {
        if (self.states.get(marker)) |existing| return existing;
        const view_model = try self.allocator.create(MarkerViewModel);
        view_model.* = .{ .marker = marker, .multiline = self.multiline, .quick_fix_action = .init(self.allocator, marker) };
        errdefer view_model.destroy(self.allocator);
        if (self.quick_fixes) |controller| {
            view_model.controller = controller;
            _ = try view_model.quick_fix_action.on_show_quick_fixes.listen(controller, quickfix.Controller.onShowQuickFixes);
        }
        try self.states.put(marker, view_model);
        return view_model;
    }

    pub fn get(self: *const MarkersViewModel, marker: *const markers.Marker) ?*MarkerViewModel {
        return self.states.get(marker);
    }

    pub fn remove(self: *MarkersViewModel, marker: *const markers.Marker) void {
        if (self.states.fetchRemove(marker)) |entry| entry.value.destroy(self.allocator);
    }

    pub fn clear(self: *MarkersViewModel) void {
        var iterator = self.states.valueIterator();
        while (iterator.next()) |view_model| view_model.*.destroy(self.allocator);
        self.states.clearRetainingCapacity();
    }

    pub fn setMultiline(self: *MarkersViewModel, value: bool) void {
        if (self.multiline == value) return;
        self.multiline = value;
        var iterator = self.states.valueIterator();
        while (iterator.next()) |view_model| view_model.*.multiline = value;
    }

    pub fn setViewMode(self: *MarkersViewModel, mode: MarkersViewMode) bool {
        if (self.view_mode == mode) return false;
        self.view_mode = mode;
        self.on_did_change_view_mode.fire(mode) catch {};
        self.view_mode_key.set(.{ .string = @tagName(mode) });
        return true;
    }
};
