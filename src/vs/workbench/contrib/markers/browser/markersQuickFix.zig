// Terminal adaptation of the Problems-view QuickFix action flow from
// `markersTreeViewer.ts`/`markersViewActions.ts`. The shell previously kept
// this request state in `TerminalWorkbench`; the controller owns the request,
// action set, labels and picker items and exposes narrow service inputs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const MarkersView = @import("markersView.zig").MarkersView;
const markers_mod = @import("../../../../platform/markers/common/markers.zig");
const code_action_mod = @import("../../../../editor/contrib/codeAction/browser/codeAction.zig");
const code_action_types = @import("../../../../editor/contrib/codeAction/common/types.zig");
const quick_input_common = @import("../../../../platform/quickinput/common/quickInput.zig");
const quick_input_service = @import("../../../../platform/quickinput/browser/quickInputService.zig");
const quick_input_mod = @import("../../../../platform/quickinput/browser/quickInput.zig");
const languages = @import("../../../../editor/common/languages.zig");
const model_service_mod = @import("../../../../editor/common/services/modelService.zig");
const language_features_mod = @import("../../../../editor/common/services/languageFeatures.zig");
const bulk_edit_mod = @import("../../../../editor/browser/services/bulkEditService.zig");
const TextModel = @import("../../../../editor/common/model/textModel.zig").TextModel;
const std_uri = @import("../../../../base/common/stdUri.zig");

pub const Services = struct {
    /// Undefined until the language feature service is created; the window
    /// passes null in that case instead of an undefined interface value.
    language_features_api: ?language_features_mod.ILanguageFeaturesService = null,
    model_service: model_service_mod.IModelService = undefined,
    bulk_edit: bulk_edit_mod.IBulkEditService = undefined,
    provider_command: languages.CommandHost = undefined,
    quick_input: *quick_input_service.QuickInputService = undefined,
};

pub const Request = struct {
    controller: *Controller,
    marker: *const markers_mod.Marker,
    in_call: bool = true,
    completed: bool = false,
    failed: bool = false,
    result: ?*code_action_mod.ManagedCodeActionSet = null,
};

pub const Controller = struct {
    allocator: Allocator,
    view: ?*MarkersView = null,
    services: Services = .{},
    pending_request: ?*Request = null,
    action_set: ?*code_action_mod.ManagedCodeActionSet = null,
    labels: []const []const u8 = &.{},
    current_marker: ?*const markers_mod.Marker = null,
    pick_items: []const quick_input_common.QuickPickItem = &.{},

    pub fn deinit(self: *Controller) void {
        self.clear();
        self.view = null;
    }

    pub fn clear(self: *Controller) void {
        if (self.view) |view| {
            var iterator = view.view_model.states.valueIterator();
            while (iterator.next()) |state| {
                state.*.quick_fix_action.setQuickFixes(&.{});
                state.*.quick_fix_action.autoFixable(false);
            }
        }
        if (self.labels.len > 0) self.allocator.free(@constCast(self.labels));
        self.labels = &.{};
        if (self.action_set) |set| set.dispose();
        self.action_set = null;
        self.current_marker = null;
    }

    fn applyViewState(self: *Controller, marker: *const markers_mod.Marker) void {
        if (self.view) |view| {
            if (view.view_model.get(marker)) |state| {
                state.quick_fix_action.setQuickFixes(self.labels);
                state.quick_fix_action.autoFixable(if (self.action_set) |set| set.hasAutoFix() else false);
            }
        }
    }

    fn setActions(self: *Controller, marker: *const markers_mod.Marker, set: *code_action_mod.ManagedCodeActionSet) !void {
        self.clear();
        const labels = try self.allocator.alloc([]const u8, set.valid_actions.len);
        for (set.valid_actions, 0..) |item, index| labels[index] = item.action.title;
        self.labels = labels;
        self.action_set = set;
        self.current_marker = marker;
        self.applyViewState(marker);
    }

    pub fn finish(self: *Controller, request: *Request) void {
        if (self.pending_request == request) self.pending_request = null;
        const set = request.result;
        if (set != null and self.view != null and self.view.?.selectedMarker() == request.marker and self.current_marker == request.marker) {
            self.setActions(request.marker, set.?) catch set.?.dispose();
        } else if (set) |value| {
            value.dispose();
        }
        self.allocator.destroy(request);
    }

    /// Requests Quick Fix code actions for the selected marker when it
    /// changes, preserving the in-call completion rule used by the original
    /// code action callback.
    pub fn requestSelection(self: *Controller) void {
        const view = self.view orelse return;
        const selected = view.selectedMarker();
        if (selected == null) {
            if (self.current_marker != null) self.clear();
            return;
        }
        if (self.current_marker == selected) {
            self.applyViewState(selected.?);
            return;
        }
        self.clear();
        self.current_marker = selected;
        const api = self.services.language_features_api orelse return;
        const marker = selected.?;
        const model = self.findTextModel(marker) orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const diagnostics = problemsDiagnostics(a, marker) catch return;
        const trigger: code_action_types.CodeActionTrigger = .{
            .type = .Invoke,
            .trigger_action = .ProblemsView,
            .filter = .{ .include = code_action_types.CodeActionKind.QuickFix },
            .context = .{
                .not_available_message = "",
                .position = .init(marker.start_line_number, marker.start_column),
                .diagnostics = diagnostics,
            },
        };
        const request = self.allocator.create(Request) catch return;
        request.* = .{ .controller = self, .marker = marker };
        self.pending_request = request;
        _ = code_action_mod.getCodeActions(
            self.allocator,
            api.code_action_provider,
            model,
            MarkersView.markerRange(marker),
            trigger,
            .None,
            .{ .context = request, .complete = onRequestReady },
        ) catch {
            self.pending_request = null;
            self.allocator.destroy(request);
            return;
        };
        request.in_call = false;
        if (request.completed) self.finish(request);
    }

    fn findTextModel(self: *Controller, marker: *const markers_mod.Marker) ?*TextModel {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wanted = marker.resource.comparisonKey(a) catch return null;
        const models = self.services.model_service.getModels(self.allocator) catch return null;
        defer self.allocator.free(models);
        for (models) |entry| {
            const key = std_uri.resourceKey(a, entry.textEditorModel.uri()) catch continue;
            if (std.mem.eql(u8, wanted, key)) return entry.textEditorModel;
        }
        return null;
    }

    pub fn showQuickFixes(self: *Controller, marker: *const markers_mod.Marker) !void {
        if (self.current_marker != marker) return;
        const set = self.action_set orelse return;
        if (self.pick_items.len > 0) return;
        var count: usize = 0;
        for (set.valid_actions) |item| if (item.action.disabled == null) {
            count += 1;
        };
        if (count == 0) return;
        const items = try self.allocator.alloc(quick_input_common.QuickPickItem, count);
        var index: usize = 0;
        for (set.valid_actions) |item| {
            if (item.action.disabled != null) continue;
            items[index] = .{ .item = .{ .id = item.action.title, .label = item.action.title } };
            index += 1;
        }
        self.pick_items = items;
        self.services.quick_input.showPick(items, .{
            .placeholder = "Select a Quick Fix",
            .cleanup = onPickCleanup,
            .cleanup_context = self,
        }, onPickAccept, self) catch |err| {
            self.allocator.free(items);
            self.pick_items = &.{};
            return err;
        };
    }

    pub fn apply(self: *Controller, title: []const u8) !void {
        const set = self.action_set orelse return;
        for (set.valid_actions) |*item| {
            if (!std.mem.eql(u8, item.action.title, title)) continue;
            if (item.action.disabled != null) return;
            if (item.action.edit) |edit| {
                if (edit.edits.len != 0) {
                    _ = try self.services.bulk_edit.apply(edit, .{ .token = .None, .label = item.action.title, .code = "undoredo.codeAction", .respect_auto_save_config = true }, .{ .context = self, .complete = onApplied });
                }
            }
            if (item.action.command) |command| {
                self.services.provider_command.execute(self.services.provider_command.context, command) catch {};
            }
            return;
        }
    }
};

fn problemsDiagnostics(arena: Allocator, marker: *const markers_mod.Marker) !std.json.Value {
    var array = std.json.Array.init(arena);
    var entry: std.json.ObjectMap = .empty;
    try entry.put(arena, "code", .{ .string = marker.code orelse marker.source orelse "" });
    try entry.put(arena, "message", .{ .string = marker.message });
    const severity: i64 = switch (marker.severity) {
        markers_mod.MarkerSeverity.Error => 1,
        markers_mod.MarkerSeverity.Warning => 2,
        markers_mod.MarkerSeverity.Info => 3,
        else => 4,
    };
    try entry.put(arena, "severity", .{ .integer = severity });
    var range: std.json.ObjectMap = .empty;
    var start: std.json.ObjectMap = .empty;
    try start.put(arena, "line", .{ .integer = @as(i64, @intCast(marker.start_line_number)) - 1 });
    try start.put(arena, "character", .{ .integer = @as(i64, @intCast(marker.start_column)) - 1 });
    var end: std.json.ObjectMap = .empty;
    try end.put(arena, "line", .{ .integer = @as(i64, @intCast(marker.end_line_number)) - 1 });
    try end.put(arena, "character", .{ .integer = @as(i64, @intCast(marker.end_column)) - 1 });
    try range.put(arena, "start", .{ .object = start });
    try range.put(arena, "end", .{ .object = end });
    try entry.put(arena, "range", .{ .object = range });
    try array.append(.{ .object = entry });
    return .{ .array = array };
}

fn onRequestReady(context: *anyopaque, result: anyerror!*code_action_mod.ManagedCodeActionSet) void {
    const request: *Request = @ptrCast(@alignCast(context));
    request.completed = true;
    if (result) |set| {
        request.result = set;
    } else |_| {
        request.failed = true;
    }
    if (!request.in_call) request.controller.finish(request);
}

fn onApplied(_: *anyopaque, result: anyerror!bulk_edit_mod.IBulkEditResult) void {
    _ = result catch {};
}

fn onPickCleanup(context: *anyopaque) void {
    const self: *Controller = @ptrCast(@alignCast(context));
    if (self.pick_items.len > 0) self.allocator.free(@constCast(self.pick_items));
    self.pick_items = &.{};
}

fn onPickAccept(context: *anyopaque, picker: *quick_input_mod.QuickPick) anyerror!void {
    const self: *Controller = @ptrCast(@alignCast(context));
    const selected = picker.selectedItem() orelse return;
    try self.apply(selected.id);
}

pub fn onShowQuickFixes(context: *anyopaque, marker: *const markers_mod.Marker) void {
    const self: *Controller = @ptrCast(@alignCast(context));
    self.showQuickFixes(marker) catch {};
}
