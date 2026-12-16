// Terminal adaptation of the Problems-view QuickFix action flow from
// `markersTreeViewer.ts`/`markersViewActions.ts`. The shell previously kept
// this request state in `TerminalWorkbench`; the controller owns the request,
// action set, labels and picker items and exposes narrow service inputs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const CancellationTokenSource = @import("../../../../base/common/cancellation.zig").CancellationTokenSource;
const MarkersView = @import("markersView.zig").MarkersView;
const markers_mod = @import("../../../../platform/markers/common/markers.zig");
const code_action_mod = @import("../../../../editor/contrib/codeAction/browser/codeAction.zig");
const code_action_types = @import("../../../../editor/contrib/codeAction/common/types.zig");
const quick_input_common = @import("../../../../platform/quickinput/common/quickInput.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const languages = @import("../../../../editor/common/languages.zig");
const model_service_mod = @import("../../../../editor/common/services/modelService.zig");
const language_features_mod = @import("../../../../editor/common/services/languageFeatures.zig");
const bulk_edit_mod = @import("../../../../editor/browser/services/bulkEditService.zig");
const TextModel = @import("../../../../editor/common/model/textModel.zig").TextModel;
const std_uri = @import("../../../../base/common/stdUri.zig");

pub const Services = struct {
    language_features_api: ?language_features_mod.ILanguageFeaturesService = null,
    model_service: model_service_mod.IModelService,
    bulk_edit: bulk_edit_mod.IBulkEditService,
    provider_command: languages.CommandHost,
    quick_input: quick_input_common.IQuickInputService,
};

pub const Request = struct {
    controller: ?*Controller,
    source: CancellationTokenSource,
    marker: *const markers_mod.Marker,
    in_call: bool = true,
    completed: bool = false,
    result: ?*code_action_mod.ManagedCodeActionSet = null,

    // Cancellation can complete synchronously, including from a provider
    // changing the selection during getCodeActions. Keep the source alive
    // until both the outer call and the completion callback have returned.
    fn cancel(self: *Request) void {
        self.controller = null;
        const starting = self.in_call;
        self.in_call = true;
        self.source.cancel();
        self.in_call = starting;
        if (!starting and self.completed) self.finish();
    }

    fn finish(self: *Request) void {
        const allocator = self.source.getAllocator();
        self.source.deinit();
        defer allocator.destroy(self);
        if (self.controller) |owner| {
            owner.pending_request = null;
            if (self.result) |set| {
                if (owner.view != null and owner.view.?.selectedMarker() == self.marker and owner.current_marker == self.marker) {
                    owner.setActions(self.marker, set) catch set.dispose();
                    return;
                }
            }
        }
        if (self.result) |set| set.dispose();
    }
};

pub const Controller = struct {
    allocator: Allocator,
    view: ?*MarkersView = null,
    services: Services = undefined,
    pending_request: ?*Request = null,
    action_set: ?*code_action_mod.ManagedCodeActionSet = null,
    labels: []const []const u8 = &.{},
    current_marker: ?*const markers_mod.Marker = null,
    pick_items: []const quick_input_common.QuickPickItem = &.{},

    pub fn attach(self: *Controller, accessor: ServicesAccessor, view: *MarkersView) !void {
        const features = accessor.get(language_features_mod.language_features_service_id) catch |err| switch (err) {
            error.UnknownService => null,
            else => return err,
        };
        self.services = .{
            .language_features_api = if (features) |api| api.* else null,
            .model_service = (try accessor.get(model_service_mod.model_service_id)).*,
            .bulk_edit = (try accessor.get(bulk_edit_mod.bulk_edit_service_id)).*,
            .provider_command = (try accessor.get(languages.provider_command_host_id)).*,
            .quick_input = (try accessor.get(quick_input_common.quick_input_service_id)).*,
        };
        self.view = view;
        view.view_model.quick_fixes = self;
        _ = try view.on_did_change.listen(self, onSelectionChanged);
    }

    pub fn bindLanguageFeatures(self: *Controller, api: language_features_mod.ILanguageFeaturesService) void {
        if (self.view == null) return;
        self.services.language_features_api = api;
        self.requestSelection();
    }

    fn onSelectionChanged(_: void, self: *Controller) !void {
        self.requestSelection();
    }

    pub fn onShowQuickFixes(marker: *const markers_mod.Marker, self: *Controller) !void {
        try self.showQuickFixes(marker);
    }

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
        const actions = self.action_set;
        const pending = self.pending_request;
        self.pending_request = null;
        self.action_set = null;
        self.current_marker = null;
        if (pending) |request| request.cancel();
        if (actions) |set| set.dispose();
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
        const api = self.services.language_features_api orelse return;
        self.current_marker = selected;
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
        var source = CancellationTokenSource.init(self.allocator) catch return;
        const token = source.token() catch {
            source.deinit();
            return;
        };
        const request = self.allocator.create(Request) catch {
            source.deinit();
            return;
        };
        request.* = .{ .controller = self, .marker = marker, .source = source };
        self.pending_request = request;
        _ = code_action_mod.getCodeActions(
            self.allocator,
            api.code_action_provider,
            model,
            MarkersView.markerRange(marker),
            trigger,
            token,
            .{ .context = request, .complete = onRequestReady },
        ) catch {
            request.finish();
            return;
        };
        request.in_call = false;
        if (request.completed) request.finish();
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
        self.services.quick_input.pick(items, .{ .placeholder = "Select a Quick Fix" }, onPickResult, self) catch |err| {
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
    request.result = result catch null;
    if (!request.in_call) request.finish();
}

fn onApplied(_: *anyopaque, result: anyerror!bulk_edit_mod.IBulkEditResult) void {
    _ = result catch {};
}

fn onPickResult(context: *anyopaque, item: ?*const quick_input_common.Item) !void {
    const self: *Controller = @ptrCast(@alignCast(context));
    const items = self.pick_items;
    self.pick_items = &.{};
    defer self.allocator.free(items);
    if (item) |selected| try self.apply(selected.id);
}
