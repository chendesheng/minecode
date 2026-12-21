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

pub const properties = [_]@import("../../../../platform/configuration/common/configurationRegistry.zig").PropertySchema{
    .{
        .key = "output.smartScroll.enabled",
        .value_type = "boolean",
        .description = "Enable/disable the ability of smart scrolling in the output view. Smart scrolling allows you to lock scrolling automatically when you click in the output view or scroll up and unlocks when you click in the last line or scroll to the bottom.",
        .default = .{ .bool = true },
        .scope = .WINDOW,
    },
};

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

fn toggleLevel(accessor: ServicesAccessor, level: output.OutputLogLevel) !void {
    const service = try accessor.get(output.output_service_id);
    service.setFilterLevel(level, !service.filterLevelEnabled(level));
}

const SaveState = struct {
    service: output.IOutputService,
    channel_id: []u8,

    fn deinit(self: *SaveState) void {
        const allocator = self.service.allocator;
        allocator.free(self.channel_id);
        allocator.destroy(self);
    }

    fn accepted(context: *anyopaque, value: ?[]const u8) !void {
        const self: *SaveState = @ptrCast(@alignCast(context));
        defer self.deinit();
        const path = value orelse return;
        if (path.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(self.service.allocator);
        defer arena.deinit();
        const encoded = try std_uri.encodedResource(arena.allocator(), .{ .scheme = "file", .path = .{ .raw = path } });
        const uri = std.Uri.parse(encoded) catch return;
        try self.service.saveOutputAs(uri, self.channel_id);
    }
};

fn saveActiveLogAs(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = (try accessor.get(output.output_service_id)).*;
    const channel = service.getActiveChannel() orelse return;
    const quick = (try accessor.get(quick_input.quick_input_service_id)).*;
    const state = try service.allocator.create(SaveState);
    errdefer service.allocator.destroy(state);
    state.* = .{ .service = service, .channel_id = try service.allocator.dupe(u8, channel.id) };
    errdefer service.allocator.free(state.channel_id);
    // The terminal uses Quick Input in place of the native save dialog.
    const default_path = try std.fmt.allocPrint(service.allocator, "{s}.log", .{channel.label});
    defer service.allocator.free(default_path);
    try quick.input(default_path, SaveState.accepted, state);
}

fn toggleAutoScroll(_: *anyopaque, accessor: ServicesAccessor) !void {
    const api = (try accessor.get(views_service.views_service_id)).*;
    const view = api.getActiveViewWithId(OutputView) orelse return;
    view.toggleAutoScroll();
}

fn openActiveLogFile(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(output.output_service_id);
    const channel = service.getActiveChannel() orelse return;
    const source = channel.source orelse return;
    var arena = std.heap.ArenaAllocator.init(service.allocator);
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
    const service = try accessor.get(output.output_service_id);
    try service.setFilterText("");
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
    const service = try accessor.get(output.output_service_id);
    if (service.getActiveChannel()) |channel| try channel.clear();
}

const SwitchState = struct {
    arena: std.heap.ArenaAllocator,
    service: output.IOutputService,
    preserve_focus: bool,

    fn deinit(self: *SwitchState) void {
        self.arena.deinit();
        self.service.allocator.destroy(self);
    }

    fn onPick(context: *anyopaque, item: ?*const quick_input.Item) anyerror!void {
        const self: *SwitchState = @ptrCast(@alignCast(context));
        defer self.deinit();
        const selected = item orelse return;
        _ = try self.service.showChannel(selected.id, self.preserve_focus);
    }
};

fn showChannels(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(output.output_service_id);
    const quick = try accessor.get(quick_input.quick_input_service_id);
    try pickChannel(service.*, quick.*, false);
}

/// Enter in the terminal view uses the same picker as Show Output Channels.
/// Copy descriptor data because extensions can unregister during a pick.
pub fn pickChannel(service: output.IOutputService, quick: quick_input.IQuickInputService, preserve_focus: bool) !void {
    const state = try service.allocator.create(SwitchState);
    state.* = .{ .arena = .init(service.allocator), .service = service, .preserve_focus = preserve_focus };
    errdefer state.deinit();
    const arena = state.arena.allocator();
    const channels = try service.getChannelDescriptors(arena);
    if (channels.len == 0) return state.deinit();
    var entries: std.ArrayList(QuickPickItem) = .empty;
    try entries.ensureTotalCapacity(arena, channels.len + 1);
    for ([_]bool{ true, false }) |extensions| {
        if (!extensions and entries.items.len != 0 and entries.items.len < channels.len)
            entries.appendAssumeCapacity(.{ .separator = .{} });
        for (channels) |channel| {
            if ((channel.extension_id != null) != extensions) continue;
            entries.appendAssumeCapacity(.{ .item = .{
                .id = try arena.dupe(u8, channel.id),
                .label = try arena.dupe(u8, channel.label),
            } });
        }
    }
    try quick.pick(entries.items, .{ .placeholder = "Select Output Channel" }, SwitchState.onPick, state);
}
