// Port of the Output panel registration in
// `src/vs/workbench/contrib/output/browser/output.contribution.ts`.
const std = @import("std");
const views = @import("../../../common/views.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const terminal_icon = @import("../../../../platform/theme/common/iconPresentation.zig");
const output = @import("../../../services/output/common/output.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const views_service = @import("../../../services/views/common/viewsService.zig");
const quick_input = @import("../../../../platform/quickinput/common/quickInput.zig");
const QuickPickItem = quick_input.QuickPickItem;
const OutputView = @import("outputView.zig").OutputViewPane;
const std_uri = @import("../../../../base/common/stdUri.zig");
const opener_mod = @import("../../../../platform/opener/common/opener.zig");

pub fn registerViews(registry: *views.ViewsRegistry) !void {
    try registry.registerViews(&.{.{ .id = output.OUTPUT_VIEW_ID, .name = "Output" }}, output.OUTPUT_VIEW_ID);
}

pub fn registerViewContainer(registry: *views.ViewContainersRegistry) !void {
    _ = try registry.register(.{ .id = output.OUTPUT_VIEW_ID, .title = "Output", .icon = terminal_icon.codicon(codicons.Codicon.output, "≡"), .hide_if_empty = true, .order = 1, .storage_id = output.OUTPUT_VIEW_ID }, .panel, .{ .do_not_register_open_command = true });
}

pub const view_actions = [_]actions.Action2{
    .{ .command = .{ .id = "workbench.action.output.toggleOutput", .title = "Toggle Output", .category = "View" }, .f1 = true, .context = @constCast(&{}), .run_fn = toggle },
    .{ .command = .{ .id = "workbench.output.action.clearOutput", .title = "Clear Output" }, .f1 = true, .context = @constCast(&{}), .run_fn = clear },
    .{ .command = .{ .id = "workbench.action.output.showOutputChannels", .title = "Show Output Channels...", .category = "Output" }, .f1 = true, .context = @constCast(&{}), .run_fn = showChannels },
    .{ .command = .{ .id = "workbench.output.action.toggleAutoScroll", .title = "Toggle Output Auto Scroll", .category = "Output" }, .f1 = true, .context = @constCast(&{}), .run_fn = toggleAutoScroll },
    .{ .command = .{ .id = "workbench.action.saveActiveLogOutputAs", .title = "Save Active Output As...", .category = "Output" }, .f1 = true, .context = @constCast(&{}), .run_fn = saveActiveLogAs },
    .{ .command = .{ .id = "workbench.action.openActiveLogOutputFile", .title = "Open Active Log Output File", .category = "Output" }, .f1 = true, .context = @constCast(&{}), .run_fn = openActiveLogFile },
    .{ .command = .{ .id = "workbench.actions.workbench.panel.output.clearFilterText", .title = "Clear Output Filter", .category = "Output" }, .f1 = true, .context = @constCast(&{}), .run_fn = clearFilterText },
    .{ .command = .{ .id = "workbench.actions.workbench.panel.output.toggle.trace", .title = "Show Trace Output", .category = "Output" }, .f1 = true, .context = @constCast(&{}), .run_fn = toggleTrace },
    .{ .command = .{ .id = "workbench.actions.workbench.panel.output.toggle.debug", .title = "Show Debug Output", .category = "Output" }, .f1 = true, .context = @constCast(&{}), .run_fn = toggleDebug },
    .{ .command = .{ .id = "workbench.actions.workbench.panel.output.toggle.info", .title = "Show Info Output", .category = "Output" }, .f1 = true, .context = @constCast(&{}), .run_fn = toggleInfo },
    .{ .command = .{ .id = "workbench.actions.workbench.panel.output.toggle.warning", .title = "Show Warning Output", .category = "Output" }, .f1 = true, .context = @constCast(&{}), .run_fn = toggleWarning },
    .{ .command = .{ .id = "workbench.actions.workbench.panel.output.toggle.error", .title = "Show Error Output", .category = "Output" }, .f1 = true, .context = @constCast(&{}), .run_fn = toggleError },
};

fn toggleLevel(accessor: ServicesAccessor, level: @import("outputServices.zig").OutputLogLevel) !void {
    const api = (try accessor.get(views_service.views_service_id)).*;
    const view = api.getViewWithId(OutputView) orelse return;
    view.service.setFilterLevel(level, !view.service.filterLevelEnabled(level));
}

const SaveState = struct {
    allocator: std.mem.Allocator,
    service: *@import("outputServices.zig").OutputService,

    fn accepted(context: *anyopaque, value: ?[]const u8) !void {
        const self: *SaveState = @ptrCast(@alignCast(context));
        defer self.allocator.destroy(self);
        const path = value orelse return;
        if (path.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const encoded = try std_uri.encodedResource(a, .{ .scheme = "file", .path = .{ .raw = path } });
        const uri = std.Uri.parse(encoded) catch return;
        const channel = self.service.active orelse return;
        try self.service.files_service.writeFile(uri, channel.model.content, .{ .create = true, .overwrite = true });
    }
};

fn saveActiveLogAs(_: *anyopaque, accessor: ServicesAccessor) !void {
    const api = (try accessor.get(views_service.views_service_id)).*;
    const view = api.getViewWithId(OutputView) orelse return;
    const quick = (try accessor.get(quick_input.quick_input_service_id)).*;
    const state = try view.service.allocator.create(SaveState);
    state.* = .{ .allocator = view.service.allocator, .service = view.service };
    const default_path = if (view.service.active) |channel| if (channel.model.source) |source|
        std_uri.fsPath(source, view.service.allocator) catch "output.log"
    else
        "output.log" else "output.log";
    defer if (!std.mem.eql(u8, default_path, "output.log")) view.service.allocator.free(default_path);
    try quick.input(default_path, SaveState.accepted, state);
}

fn toggleAutoScroll(_: *anyopaque, accessor: ServicesAccessor) !void {
    const api = (try accessor.get(views_service.views_service_id)).*;
    const view = api.getViewWithId(OutputView) orelse return;
    view.toggleAutoScroll();
}

fn openActiveLogFile(_: *anyopaque, accessor: ServicesAccessor) !void {
    const api = (try accessor.get(views_service.views_service_id)).*;
    const view = api.getViewWithId(OutputView) orelse return;
    const channel = view.service.active orelse return;
    const source = channel.model.source orelse return;
    var arena = std.heap.ArenaAllocator.init(view.service.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opener = (try accessor.get(opener_mod.opener_service_id)).*;
    opener.open(.{
        .scheme = std_uri.scheme(source),
        .authority = std_uri.authority(source, a) catch "",
        .path = std_uri.path(source, a) catch "",
        .query = std_uri.query(source, a) catch "",
        .fragment = std_uri.fragment(source, a) catch "",
    }, null);
}

fn clearFilterText(_: *anyopaque, accessor: ServicesAccessor) !void {
    const api = (try accessor.get(views_service.views_service_id)).*;
    const view = api.getViewWithId(OutputView) orelse return;
    try view.service.setFilterText("");
}

fn toggleTrace(_: *anyopaque, accessor: ServicesAccessor) !void {
    return toggleLevel(accessor, .trace);
}
fn toggleDebug(_: *anyopaque, accessor: ServicesAccessor) !void {
    return toggleLevel(accessor, .debug);
}
fn toggleInfo(_: *anyopaque, accessor: ServicesAccessor) !void {
    return toggleLevel(accessor, .info);
}
fn toggleWarning(_: *anyopaque, accessor: ServicesAccessor) !void {
    return toggleLevel(accessor, .warning);
}
fn toggleError(_: *anyopaque, accessor: ServicesAccessor) !void {
    return toggleLevel(accessor, .error_level);
}

fn toggle(_: *anyopaque, accessor: ServicesAccessor) !void {
    const api = (try accessor.get(views_service.views_service_id)).*;
    if (api.isViewVisible(OutputView.ID)) try api.closeView(OutputView.ID) else _ = try api.openView(OutputView, true);
}

fn clear(_: *anyopaque, accessor: ServicesAccessor) !void {
    const api = (try accessor.get(views_service.views_service_id)).*;
    const view = api.getViewWithId(OutputView) orelse return;
    try view.service.clearActive();
}

const SwitchState = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    service: *@import("outputServices.zig").OutputService,
    views: views_service.IViewsService,
    items: []const QuickPickItem,

    fn onPick(context: *anyopaque, item: ?*const quick_input.Item) anyerror!void {
        const self: *SwitchState = @ptrCast(@alignCast(context));
        defer {
            self.arena.deinit();
            self.allocator.destroy(self);
        }
        const selected = item orelse return;
        if (!try self.service.showChannel(selected.id)) return;
        _ = try self.views.openView(OutputView, true);
    }
};

fn showChannels(_: *anyopaque, accessor: ServicesAccessor) !void {
    const api = (try accessor.get(views_service.views_service_id)).*;
    const view = api.getViewWithId(OutputView) orelse return;
    const quick = (try accessor.get(quick_input.quick_input_service_id)).*;
    var state = try view.service.allocator.create(SwitchState);
    state.* = .{
        .allocator = view.service.allocator,
        .arena = .init(view.service.allocator),
        .service = view.service,
        .views = api,
        .items = &.{},
    };
    errdefer {
        state.arena.deinit();
        state.allocator.destroy(state);
    }
    const a = state.arena.allocator();
    const items = try a.alloc(QuickPickItem, view.service.channels.items.len);
    for (view.service.channels.items, items) |channel, *item| {
        item.* = .{ .item = .{
            .id = try a.dupe(u8, channel.descriptor.id),
            .label = try a.dupe(u8, channel.descriptor.label),
        } };
    }
    state.items = items;
    if (items.len == 0) {
        state.arena.deinit();
        state.allocator.destroy(state);
        return;
    }
    const active_id = if (view.service.active) |channel| channel.descriptor.id else null;
    try quick.pick(items, .{ .placeholder = "Select an output channel", .active_id = active_id }, SwitchState.onPick, state);
}
