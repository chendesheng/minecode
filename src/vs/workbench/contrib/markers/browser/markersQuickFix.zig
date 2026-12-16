// Terminal adaptation of markersTreeViewer.ts and markersViewActions.ts.
// Each marker owns its provider request and results. The quick input service
// presents the actions in place of the browser context menu.
const std = @import("std");
const Allocator = std.mem.Allocator;
const CancellationTokenSource = @import("../../../../base/common/cancellation.zig").CancellationTokenSource;
const MarkerViewModel = @import("markersTreeViewer.zig").MarkerViewModel;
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
    row: ?*MarkerViewModel,
    source: CancellationTokenSource,
    in_call: bool = true,
    completed: bool = false,
    result: ?*code_action_mod.ManagedCodeActionSet = null,

    // Cancellation can complete synchronously, including from a provider
    // changing the selection during getCodeActions. Keep the source alive
    // until both the outer call and the completion callback have returned.
    pub fn cancel(self: *Request) void {
        self.row = null;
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
        if (self.row) |row| {
            row.pending_request = null;
            if (self.result) |set| row.setQuickFixes(set) catch set.dispose();
            return;
        }
        if (self.result) |set| set.dispose();
    }
};

pub const Controller = struct {
    allocator: Allocator,
    view: ?*MarkersView = null,
    services: Services = undefined,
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
        const view = self.view orelse return;
        const row = view.view_model.get(marker) orelse return;
        try Picker.show(row, self.services);
    }

    pub fn deinit(self: *Controller) void {
        const view = self.view orelse return;
        self.view = null;
        view.view_model.quick_fixes = null;
        // Provider disposables can call back into the extension host.
        // Release them before its transport closes, even with a pick open.
        view.view_model.clear();
    }

    fn requestSelection(self: *Controller) void {
        const view = self.view orelse return;
        const marker = view.selectedMarker() orelse return;
        const row = view.view_model.get(marker) orelse return;
        row.showLightBulb(self);
    }

    pub fn getCodeActions(self: *Controller, row: *MarkerViewModel) void {
        const api = self.services.language_features_api orelse return;
        const marker = row.marker;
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
        request.* = .{ .row = row, .source = source };
        row.pending_request = request;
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
};

/// A one-shot pick owns copies of the displayed labels. A marker refresh
/// can release the provider's set before the user accepts or dismisses it.
pub const Picker = struct {
    row: ?*MarkerViewModel,
    applying: bool = false,
    retired: ?*code_action_mod.ManagedCodeActionSet = null,
    arena: std.heap.ArenaAllocator,
    services: Services,

    fn show(row: *MarkerViewModel, services: Services) !void {
        if (row.picker != null) return;
        const actions = row.action_set orelse return;
        if (actions.valid_actions.len == 0) return;
        const picker = try actions.allocator.create(Picker);
        picker.* = .{ .row = row, .services = services, .arena = .init(actions.allocator) };
        row.picker = picker;
        errdefer picker.destroy();
        const a = picker.arena.allocator();
        const items = try a.alloc(quick_input_common.QuickPickItem, actions.valid_actions.len);
        for (actions.valid_actions, items, 0..) |item, *target, index| {
            target.* = .{ .item = .{ .id = try std.fmt.allocPrint(a, "{d}", .{index}), .label = try a.dupe(u8, item.action.title) } };
        }
        try services.quick_input.pick(items, .{ .placeholder = "Select a Quick Fix" }, onPickResult, picker);
    }

    pub fn detach(self: *Picker, actions: *code_action_mod.ManagedCodeActionSet) void {
        self.row = null;
        if (self.applying) self.retired = actions else actions.dispose();
    }

    fn destroy(self: *Picker) void {
        const allocator = self.arena.child_allocator;
        if (self.row) |row| row.picker = null;
        if (self.retired) |actions| actions.dispose();
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn onPickResult(context: *anyopaque, selected: ?*const quick_input_common.Item) !void {
        const self: *Picker = @ptrCast(@alignCast(context));
        defer self.destroy();
        const actions = (self.row orelse return).action_set orelse return;
        self.applying = true;
        const index = try std.fmt.parseInt(usize, (selected orelse return).id, 10);
        if (index >= actions.valid_actions.len) return;
        const item = &actions.valid_actions[index];
        if (item.action.edit) |edit| {
            if (edit.edits.len != 0) {
                _ = try self.services.bulk_edit.apply(edit, .{ .token = .None, .label = item.action.title, .code = "undoredo.codeAction", .respect_auto_save_config = true }, .{ .context = self, .complete = onApplied });
            }
        }
        if (item.action.command) |command| {
            self.services.provider_command.execute(self.services.provider_command.context, command) catch {};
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
