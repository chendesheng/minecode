// Port of the portable layout state exercised by
// `src/vs/workbench/test/browser/layout.test.ts`.
//
// The pinned browser tests use CSS floating-panel gap offsets and DOM
// bounding rectangles, neither of which exists in cell geometry. The terminal
// cases below assert the corresponding immediate panel/sash boundary updates
// for normal and compact rails, alongside part visibility and size events.
// Layout owns the registered parts and grid; the host supplies cell dimensions.

const std = @import("std");
const layout_mod = @import("../../browser/layout.zig");
const LayoutModel = layout_mod.Layout;
const Parts = layout_mod.Parts;
const Position = layout_mod.Position;

test "LayoutModel: defaults and part visibility" {
    var layout = LayoutModel.init(std.testing.allocator);
    defer layout.deinit();

    try std.testing.expect(layout.isVisible(.titlebar));
    try std.testing.expect(layout.isVisible(.activitybar));
    try std.testing.expect(layout.isVisible(.sidebar));
    try std.testing.expect(layout.isVisible(.editor));
    try std.testing.expect(layout.isVisible(.statusbar));
    try std.testing.expectEqual(Position.left, layout.getSideBarPosition());

    try layout.setPartHidden(true, .sidebar);
    try std.testing.expect(!layout.isVisible(.sidebar));
    try layout.setPartHidden(true, .sidebar);
    try std.testing.expect(!layout.isVisible(.sidebar));
    try layout.setPartHidden(false, .sidebar);
    try std.testing.expect(layout.isVisible(.sidebar));
}

test "LayoutModel: sizes and sidebar position fire changes" {
    var layout = LayoutModel.init(std.testing.allocator);
    defer layout.deinit();

    var changes: usize = 0;
    try layout.on_did_change.event(&changes, struct {
        fn callback(_: void, context: *usize) !void {
            context.* += 1;
        }
    }.callback);

    try layout.setSize(.sidebar, 28);
    try std.testing.expectEqual(@as(usize, 28), layout.size(.sidebar));
    try std.testing.expectEqual(@as(usize, 1), changes);

    try layout.setSize(.sidebar, 28);
    try std.testing.expectEqual(@as(usize, 1), changes);

    try layout.setSideBarPosition(.right);
    try std.testing.expectEqual(Position.right, layout.getSideBarPosition());
    try std.testing.expectEqual(@as(usize, 2), changes);
}

test "LayoutModel: zen mode and centered layout state fire their events" {
    var layout = LayoutModel.init(std.testing.allocator);
    defer layout.deinit();

    var zen_changes: usize = 0;
    try layout.on_did_change_zen_mode.event(&zen_changes, struct {
        fn callback(_: bool, context: *usize) !void {
            context.* += 1;
        }
    }.callback);
    var centered_changes: usize = 0;
    try layout.on_did_change_main_editor_centered.event(&centered_changes, struct {
        fn callback(_: bool, context: *usize) !void {
            context.* += 1;
        }
    }.callback);

    try std.testing.expect(!layout.isZenModeActive());
    layout.setZenModeActive(true);
    try layout.fireZenModeChanged();
    try std.testing.expect(layout.isZenModeActive());
    try std.testing.expectEqual(@as(usize, 1), zen_changes);
    layout.setZenModeActive(false);
    try layout.fireZenModeChanged();
    try std.testing.expectEqual(@as(usize, 2), zen_changes);

    try std.testing.expect(!layout.isMainEditorCentered());
    try std.testing.expect(!layout.isMainEditorCenteredEffective());
    try layout.centerMainEditorLayout(true, false);
    try std.testing.expect(layout.isMainEditorCentered());
    try std.testing.expect(layout.isMainEditorCenteredEffective());
    try std.testing.expectEqual(@as(usize, 1), centered_changes);
}

test "registered panel changes reach layout listeners in grid notification order" {
    const service = @import("../../services/layout/browser/layoutService.zig");
    var layout = layout_mod.Layout.init(std.testing.allocator);
    defer layout.deinit();
    const api = layout.interface();
    var panel = PanelPart.init(std.testing.allocator);
    var panel_alive = true;
    defer if (panel_alive) panel.deinit();
    try panel.base.register(api);
    try layout.createWorkbenchLayout();
    try std.testing.expectEqual(&panel.base, try layout.getPart(.panel));
    const Trace = struct {
        layout: *layout_mod.Layout,
        events: [4]u8 = undefined,
        count: usize = 0,
        fn visibility(event: service.IPartVisibilityChangeEvent, self: *@This()) !void {
            try std.testing.expectEqual(Parts.panel, event.part_id);
            try std.testing.expectEqual(event.visible, self.layout.isVisible(.panel));
            self.events[self.count] = if (event.visible) 'V' else 'H';
            self.count += 1;
        }
        fn changed(_: void, self: *@This()) !void {
            self.events[self.count] = 'L';
            self.count += 1;
        }
    };
    var trace = Trace{ .layout = &layout };
    _ = try api.on_did_change_part_visibility.listen(&trace, Trace.visibility);
    _ = try layout.on_did_change.listen(&trace, Trace.changed);
    try api.setPartHidden(false, .panel);
    try api.setPartHidden(false, .panel);
    try panel.setVisible(false);
    try std.testing.expectEqualStrings("VLHL", trace.events[0..trace.count]);
    panel.deinit();
    panel_alive = false;
    try std.testing.expectError(error.UnknownPart, layout.getPart(.panel));
}

test "Layout.initLayout observes the active editor after group restore and detaches on disposal" {
    const Tab = @import("../../browser/parts/editor/editorPane.zig").Tab;
    const Group = @import("../../browser/parts/editor/editorGroupView.zig").EditorGroupView(*Tab);
    const GroupService = @import("../../services/editor/common/editorGroupsService.zig").EditorGroupsService;
    const EditorPart = @import("../../browser/parts/editor/editorPart.zig").EditorPart(Group);
    const allocator = std.testing.allocator;
    const service = try GroupService.init(allocator, .{});
    defer service.deinit();
    const part = try EditorPart.init(allocator, service);
    defer part.deinit();
    const workspace = try @import("../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService.initEmpty(allocator, "empty");
    defer workspace.deinit();
    const before = service.on_did_active_editor_change.listenerCount();

    // A window can be closed while its editor groups are still restoring.
    {
        var layout = LayoutModel.init(allocator);
        defer layout.deinit();
        try layout.initLayout(part, workspace);
        try std.testing.expectEqual(before, service.on_did_active_editor_change.listenerCount());
        try std.testing.expectEqual(1, part.on_did_add_group.listenerCount());
    }
    try std.testing.expectEqual(0, part.on_did_add_group.listenerCount());
    {
        var layout = LayoutModel.init(allocator);
        defer layout.deinit();
        try layout.initLayout(part, workspace);
        try part.when_restored.open(allocator);
        try std.testing.expectEqual(before + 1, service.on_did_active_editor_change.listenerCount());
        var changes: usize = 0;
        try layout.on_did_change_main_editor_centered.event(&changes, struct {
            fn changed(_: bool, count: *usize) !void {
                count.* += 1;
            }
        }.changed);
        try service.on_did_active_editor_change.fire(null);
        try std.testing.expectEqual(1, changes);
    }
    try std.testing.expectEqual(before, service.on_did_active_editor_change.listenerCount());
}

const PanelPart = @import("../../browser/parts/panel/panelPart.zig").PanelPart;
const PanelAlignment = @import("../../services/layout/browser/layoutService.zig").PanelAlignment;
const Grid = layout_mod.WorkbenchGrid;
const ui = @import("ui");

const SashEndpointHarness = struct {
    layout: *LayoutModel,
    panel: *PanelPart,
    activity_width: usize,
    rects: Grid.Rects = undefined,
    position_events: usize = 0,
    alignment_events: usize = 0,

    fn changed(_: void, self: *@This()) !void {
        self.rects = Grid.layout(ui.Rect.fromFloats(0, 0, 80, 23), self.activity_width, self.layout.size(.sidebar), self.layout.size(.panel), self.layout.getSideBarPosition(), self.layout.getPanelPosition(), self.layout.getPanelAlignment());
        self.layout.layoutParts(80, 24, self.rects, ui.Rect.fromFloats(0, 23, 80, 1));
    }

    fn assertEndpoints(self: *@This()) !void {
        const rects = self.rects;
        try std.testing.expectEqual(rects.panel, self.panel.base.bounds.?);
        try std.testing.expectEqual(@as(f64, @floatFromInt(self.activity_width)), rects.activity_bar.floatW());
        try std.testing.expectEqual(rects.sidebar.right().snap() - 1, rects.sidebarSashCell());
        switch (rects.panel_position) {
            .top => try std.testing.expectEqual(rects.panel.floatBottom(), rects.editor.floatY()),
            .bottom => try std.testing.expectEqual(rects.editor.floatBottom(), rects.panel.floatY()),
            .left => try std.testing.expectEqual(rects.panel.floatRight(), rects.editor.floatX()),
            .right => try std.testing.expectEqual(rects.editor.floatRight(), rects.panel.floatX()),
        }
    }

    fn positionChanged(position: Position, self: *@This()) !void {
        // Layout's synchronous grid/layout event must have run before the
        // position event, not on a later input tick or render.
        try std.testing.expectEqual(position, self.rects.panel_position);
        try std.testing.expectEqual(position, self.panel.getPosition());
        try self.assertEndpoints();
        self.position_events += 1;
    }

    fn alignmentChanged(alignment: PanelAlignment, self: *@This()) !void {
        try std.testing.expectEqual(alignment, self.rects.panel_alignment);
        try self.assertEndpoints();
        if (alignment == .justify) {
            try std.testing.expectEqual(self.rects.activity_bar.floatRight(), self.rects.panel.floatX());
            try std.testing.expectEqual(@as(f64, 80), self.rects.panel.floatRight());
        } else {
            try std.testing.expectEqual(self.rects.editor_column.floatX(), self.rects.panel.floatX());
        }
        self.alignment_events += 1;
    }
};

test "refreshes cell sash endpoints immediately after panel position changes, normal and compact" {
    const allocator = std.testing.allocator;
    for ([_]usize{ 3, 2 }) |activity_width| {
        var layout = LayoutModel.init(allocator);
        defer layout.deinit();
        var panel = PanelPart.init(allocator);
        defer panel.deinit();
        try panel.base.register(layout.interface());
        try layout.createWorkbenchLayout();
        try layout.setSize(.sidebar, 20);
        try layout.setPartHidden(false, .panel);
        try layout.setSize(.panel, 6);
        var harness = SashEndpointHarness{ .layout = &layout, .panel = &panel, .activity_width = activity_width };
        _ = try layout.on_did_change.listen(&harness, SashEndpointHarness.changed);
        _ = try layout.on_did_change_panel_position.listen(&harness, SashEndpointHarness.positionChanged);
        try SashEndpointHarness.changed({}, &harness);
        for ([_]Position{ .right, .top, .bottom }) |position| try layout.setPanelPosition(position);
        try std.testing.expectEqual(@as(usize, 3), harness.position_events);
    }
}

test "refreshes cell sash endpoints immediately after panel alignment changes, normal and compact" {
    const allocator = std.testing.allocator;
    for ([_]usize{ 3, 2 }) |activity_width| {
        var layout = LayoutModel.init(allocator);
        defer layout.deinit();
        var panel = PanelPart.init(allocator);
        defer panel.deinit();
        try panel.base.register(layout.interface());
        try layout.createWorkbenchLayout();
        try layout.setSize(.sidebar, 20);
        try layout.setPartHidden(false, .panel);
        try layout.setSize(.panel, 6);
        var harness = SashEndpointHarness{ .layout = &layout, .panel = &panel, .activity_width = activity_width };
        _ = try layout.on_did_change.listen(&harness, SashEndpointHarness.changed);
        _ = try layout.on_did_change_panel_alignment.listen(&harness, SashEndpointHarness.alignmentChanged);
        try SashEndpointHarness.changed({}, &harness);
        for ([_]PanelAlignment{ .justify, .right, .center }) |alignment| try layout.setPanelAlignment(alignment);
        try std.testing.expectEqual(@as(usize, 3), harness.alignment_events);
    }
}

test "Layout: initial editors prefer a complete merge then a complete diff then ordinary files" {
    const paths = [_]@import("../../../platform/window/common/window.zig").IPath{
        .{ .path = "left" }, .{ .path = "right" }, .{ .path = "base" }, .{ .path = "result" },
    };
    var state = layout_mod.IInitialEditorsState{
        .files_to_merge = &paths,
        .files_to_diff = paths[0..2],
        .files_to_open_or_create = paths[2..],
    };
    const merge = LayoutModel.resolveEditorsToOpen(state).merge;
    try std.testing.expectEqualStrings("left", merge.input1);
    try std.testing.expectEqualStrings("right", merge.input2);
    try std.testing.expectEqualStrings("base", merge.base);
    try std.testing.expectEqualStrings("result", merge.result);
    state.files_to_merge = paths[0..3];
    const diff = LayoutModel.resolveEditorsToOpen(state).diff;
    try std.testing.expectEqualStrings("left", diff.original);
    try std.testing.expectEqualStrings("right", diff.modified);
    state.files_to_diff = &paths;
    const ordinary = LayoutModel.resolveEditorsToOpen(state).files;
    try std.testing.expectEqual(2, ordinary.len);
    try std.testing.expectEqualStrings("base", ordinary[0].path);
    try std.testing.expectEqualStrings("result", ordinary[1].path);
    try std.testing.expectEqual(0, LayoutModel.resolveEditorsToOpen(.{}).files.len);
}

test "Layout and parts read workspace resource overrides through IConfigurationService" {
    const allocator = std.testing.allocator;
    const configuration = @import("../../../platform/configuration/common/configuration.zig");
    const Emitter = @import("../../../base/common/event.zig").Emitter;
    const WorkspaceContextService = @import("../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
    const Panel = @import("../../browser/parts/panel/panelPart.zig").PanelPart;
    const layout_service = @import("../../services/layout/browser/layoutService.zig");

    const MockConfig = struct {
        changes: *Emitter(configuration.Change),
        panel_labels: configuration.Value = .{ .bool = true },
        sidebar_position: configuration.Value = .{ .string = "left" },
        hide_status_bar: configuration.Value = .{ .bool = true },
        last_resource: ?[]const u8 = null,

        fn getValue(_: *anyopaque, _: []const u8) ?*const configuration.Value {
            return null;
        }

        fn getValueWithOverrides(context: *anyopaque, key: []const u8, overrides: configuration.Overrides) ?*const configuration.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.last_resource = overrides.resource;
            if (std.mem.eql(u8, key, layout_service.LayoutSettings.panel_show_labels)) return &self.panel_labels;
            if (std.mem.eql(u8, key, layout_service.LayoutSettings.sidebar_position)) return &self.sidebar_position;
            if (std.mem.eql(u8, key, layout_service.ZenModeSettings.hide_status_bar)) return &self.hide_status_bar;
            return null;
        }

        fn interface(self: *@This()) configuration.IConfigurationService {
            return .{
                .context = self,
                .get_value = getValue,
                .get_value_with_overrides = getValueWithOverrides,
                .on_did_change_configuration = self.changes,
            };
        }
    };

    var changes = Emitter(configuration.Change).init(allocator);
    defer changes.deinit();
    var config = MockConfig{ .changes = &changes };
    const api = config.interface();
    const workspace = try WorkspaceContextService.initWithFolders(allocator, "test", &.{"/first"});
    defer workspace.deinit();

    const layout_values = layout_service.LayoutSettingsValues.load(api, "/folder");
    try std.testing.expectEqualStrings("/folder", config.last_resource.?);
    try std.testing.expect(layout_values.panel_show_labels);
    try std.testing.expectEqual(Position.left, layout_values.sidebar_position);

    const zen_values = zen_mode_contribution.load(api, "/folder");
    try std.testing.expectEqualStrings("/folder", config.last_resource.?);
    try std.testing.expect(zen_values.hide_status_bar);

    var layout = LayoutModel.init(allocator);
    defer layout.deinit();
    try layout.bindConfiguration(api, workspace);
    try std.testing.expectEqualStrings("/first", config.last_resource.?);
    try std.testing.expectEqual(Position.left, layout.getSideBarPosition());

    // A keyless reload re-reads every setting from the same service.
    config.sidebar_position = .{ .string = "right" };
    config.last_resource = null;
    try changes.fire(.{ .source = .DEFAULT, .keys = &.{} });
    try std.testing.expectEqual(Position.right, layout.getSideBarPosition());
    try std.testing.expectEqualStrings("/first", config.last_resource.?);

    // Unrelated keyed changes do not re-read layout settings.
    config.sidebar_position = .{ .string = "left" };
    config.last_resource = null;
    try changes.fire(.{ .source = .USER, .keys = &.{"unrelated.key"} });
    try std.testing.expectEqual(Position.right, layout.getSideBarPosition());
    try std.testing.expect(config.last_resource == null);

    try changes.fire(.{ .source = .USER, .keys = &.{layout_service.LayoutSettings.sidebar_position} });
    try std.testing.expectEqual(Position.left, layout.getSideBarPosition());
    try std.testing.expectEqualStrings("/first", config.last_resource.?);

    var panel = Panel.init(allocator);
    defer panel.deinit();
    try panel.bindConfiguration(api, workspace);
    try std.testing.expect(panel.show_labels);
    try std.testing.expectEqualStrings("/first", config.last_resource.?);

    config.panel_labels = .{ .bool = false };
    try changes.fire(.{ .source = .DEFAULT, .keys = &.{} });
    try std.testing.expect(!panel.show_labels);

    // The workspace context is injected separately from the settings service.
    const replacement = try WorkspaceContextService.initWithFolders(allocator, "test", &.{"/second"});
    workspace.swapWorkspace(replacement);
    replacement.deinit();
    config.panel_labels = .{ .bool = true };
    config.last_resource = null;
    try changes.fire(.{ .source = .DEFAULT, .keys = &.{} });
    try std.testing.expect(panel.show_labels);
    try std.testing.expectEqualStrings("/second", config.last_resource.?);
}

const layout_service_mod = @import("../../services/layout/browser/layoutService.zig");
const Io = std.Io;
const editor_options = @import("../../../editor/common/config/editorOptions.zig");
const zen_mode_contribution = @import("../../browser/workbench.zenMode.contribution.zig");
const PROBLEMS_CONTAINER_ID = @import("../../contrib/markers/common/markers.zig").Markers.MARKERS_CONTAINER_ID;
const OUTPUT_CONTAINER_ID = @import("../../services/output/common/output.zig").OUTPUT_VIEW_ID;
const seedFile = window_fixture.seedFile;
const window_fixture = @import("workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const TerminalService = @import("../../contrib/terminal/browser/terminalService.zig").TerminalService;
    const renderFrame = Desktop.renderFrame;
    const clickActivity = TestWindow.clickActivity;
    const frameText = native.frameText;
    const findPanelTitleActionCell = TestWindow.findPanelTitleActionCell;
    const finishConfigurationUpdates = native.finishConfigurationUpdates;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    return struct {
        test "Workbench: container layout publishes main and active dimensions before overlays" {
            const api = @import("../../../platform/layout/browser/layoutService.zig");
            const Probe = struct {
                stage: usize = 0,
                dimension: api.Dimension = undefined,
                container: ?*ui.Node = null,

                fn main(size: api.Dimension, self: *@This()) !void {
                    self.dimension = size;
                    self.stage = 1;
                }

                fn active(size: api.Dimension, self: *@This()) !void {
                    if (self.stage == 1 and std.meta.eql(size, self.dimension)) self.stage = 2;
                }

                fn layout(event: api.ContainerLayout, self: *@This()) !void {
                    if (self.stage == 2 and std.meta.eql(event.dimension, self.dimension)) self.container = event.container;
                }
            };
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 20);
            defer window.deinit();
            const service = window.workbench.layout.interface().base;
            var probe = Probe{};
            const main = try service.on_did_layout_main_container.listenDisposable(&probe, Probe.main);
            defer main.dispose();
            const active = try service.on_did_layout_active_container.listenDisposable(&probe, Probe.active);
            defer active.dispose();
            const layout = try service.on_did_layout_container.listenDisposable(&probe, Probe.layout);
            defer layout.dispose();
            try window.workbench.resize(93, 22);
            try std.testing.expectEqual(api.Dimension{ .width = 93, .height = 22 }, probe.dimension);
            try std.testing.expectEqual(service.activeContainer().?, probe.container.?);
        }

        test "Workbench: zen mode restores a status bar that was hidden before" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "zen_status.txt", "alpha\n");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.layout.setPartHidden(true, .statusbar);
            try std.testing.expect(!workbench.geometry().statusBarVisible());

            try workbench.toggleZenMode(false, false);
            try std.testing.expect(!workbench.geometry().statusBarVisible());
            try workbench.toggleZenMode(false, false);
            try std.testing.expect(!workbench.layout.isZenModeActive());
            try std.testing.expect(!workbench.geometry().statusBarVisible());
        }

        test "Workbench: zen tab actions are only available in zen mode" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            var settings_file = try tmp.dir.createFile(io, "zen-action-settings.json", .{});
            try settings_file.writeStreamingAll(io, "{}");
            settings_file.close(io);
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &buffer);
            const settings_path = try std.fmt.allocPrint(allocator, "{s}/zen-action-settings.json", .{buffer[0..root_len]});
            defer allocator.free(settings_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});

            const menu_id = @import("../../../platform/actions/common/actions.zig").menu_ids.CommandPalette;
            const keys = &workbench.context_keys;
            const hide = workbench.commands.menus.getMenuItemPtr(menu_id, zen_mode_contribution.zen_hide_editor_tabs_id).?;
            const multiple = workbench.commands.menus.getMenuItemPtr(menu_id, zen_mode_contribution.zen_show_multiple_editor_tabs_id).?;
            const single = workbench.commands.menus.getMenuItemPtr(menu_id, zen_mode_contribution.zen_show_single_editor_tab_id).?;
            try std.testing.expect(!keys.contextMatchesRules(hide.command.precondition.?));
            try std.testing.expect(!keys.contextMatchesRules(multiple.command.precondition.?));
            try std.testing.expect(!keys.contextMatchesRules(single.command.precondition.?));

            try workbench.toggleZenMode(false, false);
            try std.testing.expect(keys.contextMatchesRules(hide.command.precondition.?));
            try std.testing.expect(!keys.contextMatchesRules(multiple.command.precondition.?));
            try std.testing.expect(keys.contextMatchesRules(single.command.precondition.?));

            try workbench.commands.execute(zen_mode_contribution.zen_hide_editor_tabs_id);
            try finishConfigurationUpdates(workbench);
            try std.testing.expect(!keys.contextMatchesRules(hide.command.precondition.?));
            try std.testing.expect(keys.contextMatchesRules(multiple.command.precondition.?));
            try std.testing.expect(keys.contextMatchesRules(single.command.precondition.?));

            try workbench.commands.execute(zen_mode_contribution.zen_show_single_editor_tab_id);
            try finishConfigurationUpdates(workbench);
            try std.testing.expect(keys.contextMatchesRules(hide.command.precondition.?));
            try std.testing.expect(keys.contextMatchesRules(multiple.command.precondition.?));
            try std.testing.expect(!keys.contextMatchesRules(single.command.precondition.?));
        }

        test "startup sidebar visibility follows workspace state and stored layout" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const WorkspaceState = @import("../../browser/layout.zig").Layout.WorkspaceState;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "README.md", "# Readme\n");
            defer allocator.free(path);
            const root = std.fs.path.dirname(path).?;
            const cases = [_]struct {
                folder: bool,
                saved: ?WorkspaceState = null,
                reset: bool = false,
                visible: bool,
            }{
                .{ .folder = false, .visible = false },
                .{ .folder = true, .visible = true },
                .{ .folder = false, .saved = .{ .@"workbench.sideBar.hidden" = false, .@"workbench.sidebar.activeviewletid" = "search" }, .visible = true },
                .{ .folder = true, .saved = .{ .@"workbench.sideBar.hidden" = true }, .visible = false },
                .{ .folder = false, .saved = .{}, .visible = false },
                .{ .folder = true, .saved = .{}, .visible = true },
                .{ .folder = false, .saved = .{ .@"workbench.sideBar.hidden" = false }, .reset = true, .visible = false },
                .{ .folder = true, .saved = .{ .@"workbench.sideBar.hidden" = true }, .reset = true, .visible = true },
            };
            for (cases) |case| {
                const window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 24, .{
                    .initial_workspace_folders = if (case.folder) &.{root} else &.{},
                    .reset_layout = case.reset,
                }, null);
                defer window.deinit();
                const wb = window.workbench;
                try wb.prepareSidebarFromWorkspace();
                // Layout decides which view to create. Reserving the sidebar's
                // width must not start a directory listing in a hidden Explorer.
                try std.testing.expect(wb.explorer.view == null);
                try std.testing.expect(wb.pane_composite_api.getActivePaneComposite(.sidebar) == null);
                try wb.layout.initializeSidebarVisibility(case.saved);
                try std.testing.expectEqual(case.visible, wb.geometry().sidebarShown());
                try wb.openPath(path);
                try wb.layout.restoreParts(case.saved, &wb.part.when_restored);
                try std.testing.expectEqual(case.visible, wb.geometry().sidebarShown());
                if (case.visible) {
                    const expected = if (!case.reset and case.saved != null) case.saved.?.@"workbench.sidebar.activeviewletid" orelse "explorer" else "explorer";
                    try std.testing.expectEqualStrings(expected, wb.pane_composite_api.getActivePaneComposite(.sidebar).?.id);
                    try std.testing.expectEqual(std.mem.eql(u8, expected, "explorer"), wb.explorer.view != null);
                } else {
                    try std.testing.expect(wb.pane_composite_api.getActivePaneComposite(.sidebar) == null);
                    try std.testing.expect(wb.explorer.view == null);
                }
                try std.testing.expectEqualStrings("README.md", wb.activeTab().?.input.getName());
            }
        }

        test "Workbench: zen mode applies configuration changes while active" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "zen_config.txt", "alpha\nbeta\n");
            defer allocator.free(path);

            var settings_file = try tmp.dir.createFile(io, "zen-live-settings.json", .{});
            try settings_file.writeStreamingAll(io, "{}");
            settings_file.close(io);
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &buffer);
            const settings_path = try std.fmt.allocPrint(allocator, "{s}/zen-live-settings.json", .{buffer[0..root_len]});
            defer allocator.free(settings_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.setUserConfigurationValue("editor.lineNumbers", .{ .string = "relative" });

            const tab = workbench.activeTab().?;
            try std.testing.expectEqual(editor_options.RenderLineNumbersType.Relative, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);

            try std.testing.expect(workbench.notification_api.getFilter(null) == .OFF);
            try workbench.toggleZenMode(false, false);
            try std.testing.expect(workbench.notification_api.getFilter(null) == .ERROR);
            try workbench.setUserConfigurationValue("zenMode.silentNotifications", .{ .bool = false });
            try std.testing.expect(workbench.notification_api.getFilter(null) == .OFF);
            try workbench.setUserConfigurationValue("zenMode.silentNotifications", .{ .bool = true });
            try std.testing.expect(workbench.notification_api.getFilter(null) == .ERROR);
            try workbench.setUserConfigurationValue("workbench.notifications.position", .{ .string = "bottom-left" });
            const notifications = workbench.core.notification_controller.?;
            try std.testing.expectEqual(&workbench.configuration_api, notifications.configuration);
            try std.testing.expectEqual(.bottom_left, notifications.position);
            try std.testing.expectEqual(.bottom_left, notifications.status.position);
            try workbench.setUserConfigurationValue("workbench.notifications.position", null);
            try std.testing.expectEqual(.bottom_right, notifications.position);
            try std.testing.expectEqual(.bottom_right, notifications.status.position);
            try std.testing.expectEqual(editor_options.RenderLineNumbersType.Off, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);
            try std.testing.expect(workbench.layout.isMainEditorCentered());
            try std.testing.expect(!workbench.geometry().statusBarVisible());
            try std.testing.expect(!workbench.activity_bar_part.visible);

            try workbench.setUserConfigurationValue("zenMode.hideLineNumbers", .{ .bool = false });
            try std.testing.expectEqual(editor_options.RenderLineNumbersType.Relative, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);

            try workbench.setUserConfigurationValue("zenMode.hideStatusBar", .{ .bool = false });
            try std.testing.expect(workbench.geometry().statusBarVisible());

            try workbench.setUserConfigurationValue("zenMode.hideActivityBar", .{ .bool = false });
            try std.testing.expect(workbench.activity_bar_part.visible);

            const rail = &workbench.activity_bar_part;
            const normal = rail.minimumWidth();
            try workbench.setUserConfigurationValue("workbench.activityBar.compact", .{ .bool = true });
            try std.testing.expectEqual(@TypeOf(rail.*).compact_width, rail.minimumWidth());
            try std.testing.expectEqual(rail.minimumWidth(), rail.maximumWidth());
            try workbench.setUserConfigurationValue("workbench.activityBar.compact", .{ .bool = false });
            try std.testing.expectEqual(normal, rail.minimumWidth());

            try workbench.setUserConfigurationValue("zenMode.centerLayout", .{ .bool = false });
            try std.testing.expect(!workbench.layout.isMainEditorCenteredEffective());

            try workbench.toggleZenMode(false, false);
            try std.testing.expect(!workbench.layout.isZenModeActive());
            try std.testing.expect(workbench.notification_api.getFilter(null) == .OFF);
            try std.testing.expectEqual(editor_options.RenderLineNumbersType.Relative, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);
            try std.testing.expect(workbench.geometry().statusBarVisible());
            try std.testing.expect(workbench.activity_bar_part.visible);

            // Exiting zen uses the current workbench preference, including an edit
            // made after entry while the status bar was temporarily hidden.
            try workbench.notification_api.setFilter(.{ .global = .ERROR });
            try workbench.commands.execute(zen_mode_contribution.toggle_zen_mode_id);
            try workbench.setUserConfigurationValue("workbench.statusBar.visible", .{ .bool = false });
            try workbench.commands.execute(zen_mode_contribution.exit_zen_mode_id);
            try std.testing.expect(workbench.notification_api.getFilter(null) == .ERROR);
            try std.testing.expect(!workbench.geometry().statusBarVisible());
        }

        test "Workbench: centered layout narrows and centers the editor part" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "centered.txt", "alpha\n");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            const area = workbench.part.base.bounds.?;
            try workbench.commands.execute("workbench.action.toggleCenteredLayout");
            try std.testing.expect(workbench.layout.isMainEditorCentered());
            try std.testing.expect(workbench.layout.isMainEditorCenteredEffective());
            const centered = workbench.part.viewport;
            try std.testing.expect(centered.floatW() < area.floatW());
            try std.testing.expect(centered.floatX() > area.floatX());
            var rendered: std.Io.Writer.Allocating = .init(allocator);
            defer rendered.deinit();
            try renderFrame(workbench, &rendered.writer);
            const pane_rect = workbench.activePane().?.rect;
            try std.testing.expect(pane_rect.floatX() >= centered.floatX());
            try std.testing.expect(pane_rect.floatX() + pane_rect.floatW() <= centered.floatX() + centered.floatW());

            _ = try workbench.group_actions.newEmptyGroup(.DOWN);
            try std.testing.expect(workbench.layout.isMainEditorCenteredEffective());
            _ = try workbench.group_actions.newEmptyGroup(.RIGHT);
            try std.testing.expect(workbench.layout.isMainEditorCentered());
            try std.testing.expect(!workbench.layout.isMainEditorCenteredEffective());
            workbench.part.arrangeGroups(.MAXIMIZE);
            try std.testing.expect(workbench.layout.isMainEditorCenteredEffective());
            workbench.part.restoreGroupSizes();
            try std.testing.expect(!workbench.layout.isMainEditorCenteredEffective());

            try workbench.commands.execute("workbench.action.toggleCenteredLayout");
            try std.testing.expect(!workbench.layout.isMainEditorCentered());
            try std.testing.expectEqual(area.floatW(), workbench.part.viewport.floatW());
        }

        test "Workbench: zen mode centered sash hover, drag resize and reset" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "zen-resize.txt", "alpha\nbeta\n");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            try workbench.commands.execute(zen_mode_contribution.toggle_zen_mode_id);
            try std.testing.expect(workbench.layout.isZenModeActive());
            try std.testing.expect(workbench.layout.isMainEditorCenteredEffective());

            const area = workbench.part.base.bounds.?;
            const initial = workbench.part.viewport;
            const initial_left_margin = initial.floatX() - area.floatX();
            const initial_right_margin = area.floatRight() - initial.floatRight();
            try std.testing.expect(initial.floatW() < area.floatW());
            try std.testing.expectEqual(initial_left_margin, initial_right_margin);

            const y = ui.cell.snap(initial.floatY() + initial.floatH() / 2);
            const left_border = ui.cell.snap(initial.floatX());
            try std.testing.expectEqual(ui.Pointer.ew_resize, (try workbench.ui_window.pointerAt(left_border, y)).?);
            try dispatchWindowPointer(workbench, .{ .kind = .move, .x = left_border, .y = y });
            try std.testing.expect(!workbench.part.centered_view.isSashHighlighted(.left));
            try dispatchWindowPointer(workbench, .{ .kind = .down, .button = .left, .x = left_border, .y = y });
            try std.testing.expect(workbench.part.centered_view.isSashHighlighted(.left));
            try dispatchWindowPointer(workbench, .{ .kind = .move, .button = .left, .x = left_border + 4, .y = y });

            // The pointer already resizes synchronously, before the release.
            const left_dragged = workbench.part.viewport;
            try std.testing.expectEqual(initial_left_margin + 4, left_dragged.floatX() - area.floatX());
            try std.testing.expectEqual(initial_right_margin + 4, area.floatRight() - left_dragged.floatRight());
            try std.testing.expectEqual(initial.floatW() - 8, left_dragged.floatW());

            try dispatchWindowPointer(workbench, .{ .kind = .up, .button = .left, .x = left_border + 4, .y = y });
            try std.testing.expectEqual(left_dragged, workbench.part.viewport);
            try std.testing.expect(workbench.layout.profileState().@"editorpart.centeredview" != null);

            const right_border = ui.cell.snap(left_dragged.floatRight()) - 1;
            try std.testing.expectEqual(ui.Pointer.ew_resize, (try workbench.ui_window.pointerAt(right_border, y)).?);
            try dispatchWindowPointer(workbench, .{ .kind = .down, .button = .left, .x = right_border, .y = y });
            try dispatchWindowPointer(workbench, .{ .kind = .move, .button = .left, .x = right_border + 6, .y = y });
            try dispatchWindowPointer(workbench, .{ .kind = .up, .button = .left, .x = right_border + 6, .y = y });

            const right_dragged = workbench.part.viewport;
            try std.testing.expectEqual(initial_left_margin - 2, right_dragged.floatX() - area.floatX());
            try std.testing.expectEqual(initial_right_margin - 2, area.floatRight() - right_dragged.floatRight());
            try std.testing.expectEqual(initial.floatW() + 4, right_dragged.floatW());

            const saved = workbench.layout.profileState().@"editorpart.centeredview".?;
            const profile_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/centered-layout-profile.json", .{tmp.sub_path});
            defer allocator.free(profile_path);
            const storage = @import("../../../platform/storage/common/storage.zig");
            try storage.writeStateFile(allocator, io, profile_path, workbench.layout.profileState());
            const parsed_profile = (try storage.readStateFile(LayoutModel.ProfileState, allocator, io, profile_path)).?;
            defer parsed_profile.deinit();
            const restored_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer restored_window.deinit();
            try std.testing.expectEqual(saved, parsed_profile.value.@"editorpart.centeredview".?);
            try restored_window.workbench.layout.restorePartSizes(parsed_profile.value);
            try restored_window.workbench.commands.execute(zen_mode_contribution.toggle_zen_mode_id);
            try std.testing.expectEqual(right_dragged.x, restored_window.workbench.part.viewport.x);
            try std.testing.expectEqual(right_dragged.w, restored_window.workbench.part.viewport.w);

            const reset_border = ui.cell.snap(right_dragged.floatX());
            try dispatchWindowPointer(workbench, .{ .kind = .dblclick, .button = .left, .x = reset_border, .y = y });
            try std.testing.expectEqual(initial, workbench.part.viewport);
            try std.testing.expect(workbench.layout.profileState().@"editorpart.centeredview" == null);

            try workbench.commands.execute(zen_mode_contribution.exit_zen_mode_id);
            try std.testing.expect(!workbench.layout.isMainEditorCenteredEffective());
            try std.testing.expectEqual(workbench.part.base.bounds.?, workbench.part.viewport);
            try std.testing.expect(workbench.part.viewport.floatW() > initial.floatW());
        }

        test "Workbench: panel positions, alignment and orthogonal sash sizes follow Layout" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "panel-position.txt", "editor-position-content");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const window = try TestWindow.init(allocator, io, &.{path}, 100, 26);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            _ = try wb.openPanelContainer(PROBLEMS_CONTAINER_ID);
            try wb.layout_api.setSize(.panel, .{ .height = 6 });
            try wb.commands.execute("workbench.action.positionPanelTop");
            var rects = wb.geometry().workbenchGridLayout();
            try std.testing.expectEqual(@as(f64, 6), rects.panel.floatH());
            try std.testing.expectEqual(rects.panel.floatBottom(), rects.editor.floatY());
            try std.testing.expectEqual(rects.panel.floatW(), rects.editor.floatW());
            try std.testing.expectEqual(.top, wb.panel_part.getPosition());
            wb.focusEditor();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const cursor = Desktop.cursorCell(wb) orelse return error.TestExpectedCursor;
            try std.testing.expect(cursor.row >= rects.editor.y.snap());
            try wb.commands.execute("workbench.action.positionPanelRight");
            try wb.layout_api.setSize(.panel, .{ .width = 24 });
            rects = wb.geometry().workbenchGridLayout();
            try std.testing.expectEqual(rects.editor.right(), rects.panel.x);
            try std.testing.expectEqual(@as(f64, 24), rects.panel.floatW());
            try std.testing.expectEqual(rects.editor.floatH(), rects.panel.floatH());
            const x = rects.panel.x.snap();
            const y = rects.panel.y.snap() + 4;
            try std.testing.expectEqual(Grid.Sash.panel, wb.layout.workbench_grid.sashes.target(try wb.ui_window.elementFromPoint(x, y)).?);
            try std.testing.expectEqual(ui.Pointer.ew_resize, (try wb.ui_window.pointerAt(x, y)).?);
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = x, .y = y });
            try dispatchWindowPointer(wb, .{ .kind = .move, .button = .left, .x = x - 3, .y = y });
            try dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = x - 3, .y = y });
            try std.testing.expectEqual(@as(f64, 27), wb.geometry().workbenchGridLayout().panel.floatW());
            try wb.commands.execute("workbench.action.positionPanelLeft");
            rects = wb.geometry().workbenchGridLayout();
            try std.testing.expectEqual(rects.panel.floatRight(), rects.editor.floatX());
            try std.testing.expectEqual(@as(f64, 27), rects.panel.floatW());
            try wb.commands.execute("workbench.action.positionPanelBottom");
            rects = wb.geometry().workbenchGridLayout();
            try std.testing.expectEqual(@as(f64, 6), rects.panel.floatH());
            try wb.commands.execute("workbench.action.alignPanelJustify");
            rects = wb.geometry().workbenchGridLayout();
            try std.testing.expectEqual(rects.sidebar.floatX(), rects.panel.floatX());
            try std.testing.expectEqual(rects.editor.right(), rects.panel.right());
            try std.testing.expectEqual(rects.editor.bottom(), rects.sidebar.bottom());
            const keys = wb.context_keys.interface();
            try std.testing.expectEqualStrings("justify", keys.getContextKeyValue("panelAlignment").string);
            try std.testing.expectEqualStrings("bottom", keys.getContextKeyValue("panelPosition").string);
            const profile = wb.layout.profileState();
            try std.testing.expectEqual(@as(?usize, 27), profile.@"panel.lastNonMaximizedWidth");
            try std.testing.expectEqual(@as(?usize, 6), profile.@"panel.lastNonMaximizedHeight");
            try wb.commands.execute("workbench.action.alignPanelCenter");
            try wb.commands.execute("workbench.action.toggleMaximizedPanel");
            try std.testing.expect(wb.layout_api.isPanelMaximized());
            try wb.commands.execute("workbench.action.alignPanelLeft");
            try std.testing.expect(!wb.layout_api.isPanelMaximized());
            try std.testing.expect(wb.layout_api.isVisible(.editor));
            try wb.commands.execute("workbench.action.positionPanelRight");
            try wb.commands.execute("workbench.action.toggleMaximizedPanel");
            try std.testing.expect(wb.layout_api.isPanelMaximized());
            try wb.commands.execute("workbench.action.positionPanelTop");
            try std.testing.expect(!wb.layout_api.isPanelMaximized());
            try std.testing.expectEqual(@as(f64, 6), wb.geometry().workbenchGridLayout().panel.floatH());
        }

        test "Workbench: maximize panel hides editor and restores remembered height and visibility" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "panel-max.txt", "editor-only-content");
            defer allocator.free(path);
            const settings = try seedFile(allocator, io, &tmp, "panel-settings.json", "{}");
            defer allocator.free(settings);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            _ = try wb.openPanelContainer(PROBLEMS_CONTAINER_ID);
            try wb.layout_api.setSize(.panel, .{ .height = 8 });
            const before = wb.geometry().panelHeight();
            try wb.commands.execute("workbench.action.toggleMaximizedPanel");
            try std.testing.expect(wb.layout_api.isPanelMaximized());
            const keys = wb.context_keys.interface();
            try std.testing.expect(keys.getContextKeyValue("panelMaximized").boolean);
            try std.testing.expect(!keys.getContextKeyValue("mainEditorAreaVisible").boolean);
            try std.testing.expect(!wb.layout_api.isVisible(.editor));
            try std.testing.expectEqual(wb.geometry().workbenchRows(), wb.geometry().panelHeight());
            try std.testing.expectEqual(@as(usize, 0), wb.layout_api.getSize(.editor).height);
            try std.testing.expectEqual(.panel, wb.focus);
            try std.testing.expect(wb.panel_part.hasCompositeFocus(PROBLEMS_CONTAINER_ID));
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const frame = try frameText(allocator, wb.ui_window.grid());
            defer allocator.free(frame);
            try std.testing.expect(std.mem.indexOf(u8, frame, "editor-only-content") == null);
            try wb.commands.execute("workbench.action.toggleMaximizedPanel");
            try std.testing.expect(wb.layout_api.isVisible(.editor));
            try std.testing.expectEqual(before, wb.geometry().panelHeight());
            try wb.commands.execute("workbench.action.toggleMaximizedPanel");
            try wb.commands.execute("workbench.action.closePanel");
            try std.testing.expect(wb.layout_api.isVisible(.editor));
            try std.testing.expect(!wb.layout_api.isVisible(.panel));
            _ = try wb.openPanelContainer(PROBLEMS_CONTAINER_ID);
            try std.testing.expect(wb.layout_api.isPanelMaximized());
            try wb.commands.execute("workbench.action.closePanel");
            try wb.setUserConfigurationValue("workbench.panel.opensMaximized", .{ .string = "never" });
            _ = try wb.openPanelContainer(PROBLEMS_CONTAINER_ID);
            try std.testing.expect(!wb.layout_api.isPanelMaximized());
            try std.testing.expectEqual(before, wb.geometry().panelHeight());
        }

        test "Workbench: closing the side bar keeps the activity bar" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "rail_closed.txt", "alpha\n");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const grid = workbench.ui_window.grid();
            try std.testing.expectEqual(@as(u32, 'E'), grid.cluster[grid.index(1, 1)]);

            _ = try workbench.commands.execute("workbench.action.closeSidebar");
            try std.testing.expect(!workbench.sidebar_part.isVisible());
            try std.testing.expect(workbench.sidebar_part.activePaneComposite() == null);
            try std.testing.expectEqualStrings("explorer", workbench.sidebar_part.pane.last_active_id.?);
            try std.testing.expectEqual(@as(usize, 3), workbench.part.base.bounds.?.x.snap());

            // The activity bar stays visible and clickable while the side bar is
            // closed; an entry click reveals the side bar again.
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            const closed_grid = workbench.ui_window.grid();
            try std.testing.expectEqual(@as(u32, 'E'), closed_grid.cluster[closed_grid.index(1, 1)]);
            try clickActivity(workbench, 1);
            try std.testing.expect(workbench.sidebar_part.isVisible());

            try workbench.showActivity(1);
            try std.testing.expectEqualStrings("search", workbench.sidebar_part.activePaneComposite().?.id);
            _ = try workbench.commands.execute("workbench.action.closeSidebar");
            try std.testing.expect(workbench.sidebar_part.activePaneComposite() == null);
            _ = try workbench.commands.execute("workbench.action.focusSideBar");
            try std.testing.expectEqualStrings("search", workbench.sidebar_part.activePaneComposite().?.id);
            try std.testing.expect(workbench.sidebar_part.isVisible());
            try std.testing.expectEqual(.sidebar, workbench.focus);

            // The owner navigation actions use Layout's visible grid neighbors; they
            // leave an editor group at the outer edge and return to its last focus.
            try workbench.commands.execute("workbench.action.navigateRight");
            try std.testing.expectEqual(.editor, workbench.focus);
            try workbench.commands.execute("workbench.action.navigateLeft");
            try std.testing.expectEqual(.sidebar, workbench.focus);
        }

        test "Workbench: zen mode hides chrome, line numbers and tabs and restores them" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "zen.txt", "alpha\nbeta\n");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            var settings_file = try tmp.dir.createFile(io, "zen-settings.json", .{});
            try settings_file.writeStreamingAll(io, "{}");
            settings_file.close(io);
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &buffer);
            const settings_path = try std.fmt.allocPrint(allocator, "{s}/zen-settings.json", .{buffer[0..root_len]});
            defer allocator.free(settings_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            _ = try workbench.showActivityById("explorer");
            _ = try workbench.panel_part.pane.openPaneComposite(PROBLEMS_CONTAINER_ID, false);
            try workbench.panel_part.setVisible(true);

            const pane = workbench.activePane().?;
            const tab = workbench.activeTab().?;
            try std.testing.expect(workbench.layout.isVisible(.sidebar));
            try std.testing.expect(workbench.geometry().panelShown());
            try std.testing.expect(workbench.activity_bar_part.visible);
            try std.testing.expect(workbench.geometry().statusBarVisible());
            try std.testing.expectEqual(editor_options.RenderLineNumbersType.On, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);
            try std.testing.expectEqual(layout_service_mod.EditorTabsMode.multiple, workbench.part.part_options.show_tabs);
            try std.testing.expect(!workbench.layout.isMainEditorCentered());

            var zen_events: usize = 0;
            try workbench.layout.on_did_change_zen_mode.event(&zen_events, struct {
                fn callback(_: bool, context: *usize) !void {
                    context.* += 1;
                }
            }.callback);

            try workbench.commands.execute(zen_mode_contribution.toggle_zen_mode_id);
            try std.testing.expect(workbench.layout.isZenModeActive());
            try std.testing.expectEqual(@as(usize, 1), zen_events);
            try std.testing.expect(!workbench.layout.isVisible(.sidebar));
            try std.testing.expect(!workbench.geometry().panelShown());
            try std.testing.expect(!workbench.activity_bar_part.visible);
            try std.testing.expect(!workbench.geometry().statusBarVisible());
            try std.testing.expectEqual(editor_options.RenderLineNumbersType.Off, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);
            // The default `zenMode.centerLayout` centers the single editor group.
            try std.testing.expect(workbench.layout.isMainEditorCentered());
            try std.testing.expect(workbench.layout.isMainEditorCenteredEffective());
            try std.testing.expect(workbench.part.viewport.floatW() < workbench.part.base.bounds.?.floatW());
            try std.testing.expectEqual(.editor, workbench.focus);
            var rendered: std.Io.Writer.Allocating = .init(allocator);
            defer rendered.deinit();
            try renderFrame(workbench, &rendered.writer);

            // The zen tab actions write `zenMode.showTabs` and take effect while zen
            // mode is active, without touching `workbench.editor.showTabs`.
            try workbench.commands.execute(zen_mode_contribution.zen_hide_editor_tabs_id);
            try finishConfigurationUpdates(workbench);
            try std.testing.expectEqual(layout_service_mod.EditorTabsMode.none, workbench.part.part_options.show_tabs);
            try std.testing.expect(!pane.tabs_visible);
            try workbench.commands.execute(zen_mode_contribution.zen_show_single_editor_tab_id);
            try finishConfigurationUpdates(workbench);
            try std.testing.expectEqual(layout_service_mod.EditorTabsMode.single, workbench.part.part_options.show_tabs);
            try workbench.commands.execute(zen_mode_contribution.zen_show_multiple_editor_tabs_id);
            try finishConfigurationUpdates(workbench);
            try std.testing.expectEqual(layout_service_mod.EditorTabsMode.multiple, workbench.part.part_options.show_tabs);

            try workbench.commands.execute(zen_mode_contribution.exit_zen_mode_id);
            try std.testing.expect(!workbench.layout.isZenModeActive());
            try std.testing.expectEqual(@as(usize, 2), zen_events);
            try std.testing.expect(workbench.layout.isVisible(.sidebar));
            try std.testing.expect(workbench.geometry().panelShown());
            try std.testing.expect(workbench.activity_bar_part.visible);
            try std.testing.expect(workbench.geometry().statusBarVisible());
            try std.testing.expectEqual(editor_options.RenderLineNumbersType.On, tab.view.terminal_view_host.options.get(.lineNumbers).render_type);
            try std.testing.expectEqual(layout_service_mod.EditorTabsMode.multiple, workbench.part.part_options.show_tabs);
            try std.testing.expect(!workbench.layout.isMainEditorCentered());
            try std.testing.expectEqual(.editor, workbench.focus);
        }

        test "workbench restores scoped layout and honors zenMode.restore on reopening" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const LayoutStorage = @import("../../services/storage/browser/layoutStorage.zig").LayoutStorage;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const file = try seedFile(allocator, io, &tmp, "notes.txt", "one");
            defer allocator.free(file);
            const root = std.fs.path.dirname(file).?;
            const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
            defer allocator.free(settings);

            {
                const wb_window = try TestWindow.init(allocator, io, &.{file}, 100, 40);
                const wb = wb_window.workbench;
                defer wb_window.deinit();
                try wb.setWorkspaceFolders(&.{root});
                try wb.initSidebarFromWorkspace();
                try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
                try wb.layout.setSize(.sidebar, 36);
                try wb.layout.setSize(.panel, 12);
                try wb.toggleZenMode(false, false);
                try std.testing.expect(wb.layout.isMainEditorCentered());
                var storage = try LayoutStorage.init(wb.allocator, wb.io, wb.layout, wb.workspace.getWorkspace().folders.items, root, null);
                defer storage.deinit();
                _ = try wb.core.on_will_shutdown.listen(&storage, LayoutStorage.save);
                wb.lifecycle.shutdown(.quit);
            }

            for ([_]bool{ true, false }) |restore_zen| {
                const wb_window = try TestWindow.init(allocator, io, &.{file}, 100, 40);
                const wb = wb_window.workbench;
                defer wb_window.deinit();
                try wb.setUserSettingsPaths(&.{settings});
                try wb.setWorkspaceFolders(&.{root});
                try wb.initSidebarFromWorkspace();
                try wb.setUserConfigurationValue("zenMode.restore", .{ .bool = restore_zen });
                var storage = try LayoutStorage.init(wb.allocator, wb.io, wb.layout, wb.workspace.getWorkspace().folders.items, root, null);
                defer storage.deinit();
                try std.testing.expect(try storage.load(true) == null);
                try std.testing.expect(!wb.layout.isZenModeActive());
                try std.testing.expectEqual(25, wb.sidebar_part.width);
                try wb.layout.restoreParts(try storage.load(false), &wb.part.when_restored);
                try std.testing.expectEqual(restore_zen, wb.layout.isZenModeActive());
                try std.testing.expectEqual(restore_zen, wb.layout.isMainEditorCentered());
                try std.testing.expectEqual(!restore_zen, wb.layout.isVisible(.sidebar));
                try std.testing.expectEqual(!restore_zen, wb.geometry().panelShown());
                if (restore_zen) try wb.toggleZenMode(false, false);
                try std.testing.expect(wb.layout.isVisible(.sidebar));
                try std.testing.expect(wb.geometry().panelShown());
                try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, wb.geometry().activePanelId());
                try std.testing.expect(!wb.layout.isMainEditorCentered());
                try std.testing.expectEqual(36, wb.sidebar_part.width);
                try std.testing.expectEqual(12, wb.panel_part.getSize());
            }

            // Another window in the profile gets the shared sizes and its own layout.
            const wb_window = try TestWindow.init(allocator, io, &.{}, 100, 40);
            const wb = wb_window.workbench;
            defer wb_window.deinit();
            var storage = try LayoutStorage.init(wb.allocator, wb.io, wb.layout, wb.workspace.getWorkspace().folders.items, root, "other.session");
            defer storage.deinit();
            try wb.layout.restoreParts(try storage.load(false), &wb.part.when_restored);
            try std.testing.expect(!wb.layout.isZenModeActive());
            try std.testing.expect(!wb.geometry().panelShown());
            try std.testing.expectEqual(36, wb.sidebar_part.width);
            try std.testing.expectEqual(12, wb.panel_part.getSize());
        }

        test "Layout restores the visible terminal panel and its terminal" {
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 140, 40);
            defer window.deinit();
            const wb = window.workbench;
            const service = try TerminalService.init(std.testing.allocator, std.testing.io, .{ .launch = native.launchFakeTerminal });
            try wb.terminal_controller.attachService(service);
            try wb.layout.restoreParts(.{
                .@"workbench.panel.hidden" = false,
                .@"workbench.panelpart.activepanelid" = "terminal",
            }, &wb.part.when_restored);
            try std.testing.expectEqualStrings("terminal", wb.geometry().activePanelId());
            try std.testing.expectEqual(@as(usize, 1), service.count());
            const panel = wb.geometry().panelFrameRect();
            try std.testing.expect(panel.floatH() > 0);
            try std.testing.expectEqual(panel.floatH(), wb.panel_part.base.bounds.?.floatH());
            try std.testing.expectEqual(panel.floatY(), wb.panel_part.base.bounds.?.floatY());
        }

        test "Layout initializes the sidebar from the client width once" {
            for ([_]usize{ 32, 60, 71, 72, 120, 140, 180 }, [_]usize{ 10, 15, 17, 18, 30, 35, 37 }) |cols, expected| {
                const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, cols, 24);
                defer window.deinit();
                const wb = window.workbench;
                try std.testing.expectEqual(expected, wb.layout.size(.sidebar));
                try std.testing.expectEqual(expected, wb.sidebar_part.width);
                try wb.resize(140, 24);
                try std.testing.expectEqual(expected, wb.layout.size(.sidebar));
            }
        }

        test "resetLayout ignores saved workspace visibility and profile sizes while restoring the editor" {
            const wb_window = try TestWindow.initWithOptions(std.testing.allocator, std.testing.io, &.{}, 80, 24, .{ .reset_layout = true }, null);
            const wb = wb_window.workbench;
            defer wb_window.deinit();
            const before = wb.layout.size(.sidebar);
            try wb.layout.restorePartSizes(.{ .@"workbench.sideBar.size" = before + 10 });
            try std.testing.expectEqual(before, wb.layout.size(.sidebar));
            const visible = wb.layout.isVisible(.sidebar);
            try wb.layout.restoreParts(.{ .@"workbench.sideBar.hidden" = visible, .@"workbench.editor.centered" = true }, &wb.part.when_restored);
            try std.testing.expectEqual(visible, wb.layout.isVisible(.sidebar));
            try std.testing.expect(!wb.layout.isMainEditorCentered());
            try std.testing.expect(wb.layout.isRestored());
        }

        test "Layout resizePart changes the active group before resizing the editor part" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "resize.txt", "alpha\n");
            defer allocator.free(path);

            const window = try TestWindow.init(allocator, io, &.{path}, 100, 40);
            defer window.deinit();
            const wb = window.workbench;
            try wb.showProblems();
            try wb.commands.execute("workbench.action.splitEditorRight");
            const group = wb.activePane().?;
            const editor_size = wb.layout_api.getSize(.editor);
            const group_size = wb.part.getSize(group);
            const panel_size = wb.layout_api.getSize(.panel);
            try std.testing.expectEqual(wb.layout.main_container, wb.layout_api.getContainer(null));
            try std.testing.expectEqual(wb.part.base.getContainer(), wb.layout_api.getContainer(.editor));

            // A horizontal group sash can absorb the width change without changing
            // the size of the editor part or the neighboring workbench parts.
            try wb.commands.execute("workbench.action.increaseViewWidth");
            try std.testing.expectEqual(group_size.width + 4, wb.part.getSize(group).width);
            try std.testing.expectEqual(editor_size.width, wb.layout_api.getSize(.editor).width);

            // There is no vertical group sash. Grow the editor part instead.
            try wb.commands.execute("workbench.action.decreaseViewHeight");
            try std.testing.expectEqual(editor_size.height - 2, wb.layout_api.getSize(.editor).height);
            try std.testing.expectEqual(panel_size.height + 2, wb.layout_api.getSize(.panel).height);
            try std.testing.expectEqual(group_size.height - 2, wb.part.getSize(group).height);
        }

        test "Zen tab actions derive palette preconditions from configuration context events" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const file = try seedFile(allocator, io, &tmp, "sample.txt", "sample");
            defer allocator.free(file);
            const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
            defer allocator.free(settings);
            const replacement = try seedFile(allocator, io, &tmp, "replacement.json", "{\"zenMode.showTabs\":\"single\"}");
            defer allocator.free(replacement);
            const window = try TestWindow.init(allocator, io, &.{file}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            const keys = &wb.context_keys;
            const config_key = "config.zenMode.showTabs";
            try std.testing.expectEqualStrings("multiple", keys.getValue(config_key).string);
            const zen = @import("../../browser/workbench.zenMode.contribution.zig");
            const menu_id = @import("../../../platform/actions/common/actions.zig").menu_ids.CommandPalette;
            const hide = wb.commands.menus.getMenuItemPtr(menu_id, zen.zen_hide_editor_tabs_id).?;
            const multiple = wb.commands.menus.getMenuItemPtr(menu_id, zen.zen_show_multiple_editor_tabs_id).?;
            try std.testing.expect(!keys.contextMatchesRules(hide.command.precondition));
            try wb.toggleZenMode(false, false);
            try std.testing.expect(keys.contextMatchesRules(hide.command.precondition));
            try std.testing.expect(!keys.contextMatchesRules(multiple.command.precondition));
            try wb.commands.execute(zen.zen_hide_editor_tabs_id);
            try finishConfigurationUpdates(wb);
            try std.testing.expectEqualStrings("none", keys.getValue(config_key).string);
            try std.testing.expect(!keys.contextMatchesRules(hide.command.precondition));
            try std.testing.expect(keys.contextMatchesRules(multiple.command.precondition));
            try wb.setUserSettingsPaths(&.{replacement});
            try std.testing.expectEqualStrings("single", keys.getValue(config_key).string);
            try std.testing.expect(keys.contextMatchesRules(hide.command.precondition));
        }

        test "Workbench: restore remembers hidden composites without opening their views" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const LayoutStorage = @import("../../services/storage/browser/layoutStorage.zig").LayoutStorage;
            const OpenEvent = @import("../../browser/parts/paneCompositePart.zig").OpenEvent;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "restore_composites.txt", "one");
            defer allocator.free(path);
            const root = std.fs.path.dirname(path).?;
            {
                const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
                defer window.deinit();
                const wb = window.workbench;
                try wb.setWorkspaceFolders(&.{root});
                try wb.initSidebarFromWorkspace();
                try std.testing.expect(try wb.showActivityById("search"));
                try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
                try wb.layout.setPartHidden(true, .sidebar);
                try wb.layout.setPartHidden(true, .panel);
                var storage = try LayoutStorage.init(allocator, io, wb.layout, wb.workspace.getWorkspace().folders.items, root, null);
                defer storage.deinit();
                const lifecycle = @import("../../services/lifecycle/common/lifecycle.zig");
                const Dummy = struct {
                    fn join(_: *anyopaque, _: lifecycle.WillShutdownJoiner) ?*lifecycle.WillShutdownJoin {
                        return null;
                    }
                    fn force(_: *anyopaque) void {}
                };
                try LayoutStorage.save(.{ .reason = .quit, .context = undefined, .join_fn = Dummy.join, .force_fn = Dummy.force }, &storage);
            }
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setWorkspaceFolders(&.{root});
            try wb.initSidebarFromWorkspace();
            const Observer = struct {
                opens: usize = 0,
                fn onOpen(_: OpenEvent, self: *@This()) !void {
                    self.opens += 1;
                }
            };
            var observer = Observer{};
            const sidebar_listener = try wb.sidebar_part.pane.on_did_pane_composite_open.listen(&observer, Observer.onOpen);
            defer wb.sidebar_part.pane.on_did_pane_composite_open.unlisten(sidebar_listener);
            const panel_listener = try wb.panel_part.pane.on_did_pane_composite_open.listen(&observer, Observer.onOpen);
            defer wb.panel_part.pane.on_did_pane_composite_open.unlisten(panel_listener);
            {
                var storage = try LayoutStorage.init(allocator, io, wb.layout, wb.workspace.getWorkspace().folders.items, root, null);
                defer storage.deinit();
                const saved = (try storage.load(false)).?;
                try std.testing.expectEqualStrings("search", saved.@"workbench.sidebar.activeviewletid".?);
                try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, saved.@"workbench.panelpart.activepanelid".?);
                try std.testing.expectEqual(@as(usize, 0), observer.opens);
                try wb.layout.restoreParts(saved, &wb.part.when_restored);
                try std.testing.expectEqual(@as(usize, 0), observer.opens);
            }
            try std.testing.expect(!wb.layout.isVisible(.sidebar));
            try std.testing.expect(!wb.layout.isVisible(.panel));
            try std.testing.expect(wb.pane_composite_api.getActivePaneComposite(.sidebar) == null);
            try std.testing.expect(wb.pane_composite_api.getActivePaneComposite(.panel) == null);
            try wb.layout.setPartHidden(false, .sidebar);
            try wb.layout.setPartHidden(false, .panel);
            try std.testing.expectEqualStrings("search", wb.pane_composite_api.getActivePaneComposite(.sidebar).?.id);
            try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, wb.pane_composite_api.getActivePaneComposite(.panel).?.id);
            try std.testing.expectEqual(@as(usize, 2), observer.opens);

            // A direct open while hidden must bypass restoration of the previous
            // composite and honor preserveFocus on the original request.
            try wb.layout.setPartHidden(true, .sidebar);
            try wb.layout.setPartHidden(true, .panel);
            wb.focusEditor();
            try std.testing.expect(try wb.pane_composite_api.openPaneComposite("explorer", .sidebar, false));
            try std.testing.expect(try wb.pane_composite_api.openPaneComposite(OUTPUT_CONTAINER_ID, .panel, false));
            try std.testing.expectEqual(@as(usize, 4), observer.opens);
            try std.testing.expectEqualStrings("explorer", wb.pane_composite_api.getActivePaneComposite(.sidebar).?.id);
            try std.testing.expectEqualStrings(OUTPUT_CONTAINER_ID, wb.pane_composite_api.getActivePaneComposite(.panel).?.id);
            try std.testing.expectEqual(.editor, wb.focus);
        }

        test "Workbench: panel title menu follows maximization and alignment context events" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "panel_title.txt", "one");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
            const maximize_id = "workbench.action.toggleMaximizedPanel";
            const close_id = "workbench.action.togglePanel";
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const x = findPanelTitleActionCell(wb, maximize_id) orelse return error.TestUnexpectedResult;
            var click = ui.MouseEvent{ .kind = .down, .button = .left, .x = x, .y = ui.cell.snap(wb.geometry().panelRect().y) };
            try std.testing.expectEqualStrings("Maximize Panel", wb.panel_part.titleActionTooltip(maximize_id).?);
            // Leaving a hovered tab rebuilds the title. Keep keyboard focus on
            // Close while the pointer moves onto Maximize and then off the bar.
            const tab = wb.panel_part.title_nodes.items[0].node.boundingRect();
            try dispatchWindowPointer(wb, .{ .kind = .move, .x = tab.x.snap() + 1, .y = click.y });
            try renderFrame(wb, &out.writer);
            const cell = wb.ui_window.grid().index(x, click.y);
            const normal = wb.ui_window.grid().bg[cell];
            const close_x = findPanelTitleActionCell(wb, close_id) orelse return error.TestUnexpectedResult;
            const close = (try wb.ui_window.elementFromPoint(close_x, click.y)).?;
            try std.testing.expect(close.focus());
            try dispatchWindowPointer(wb, .{ .kind = .move, .x = x, .y = click.y });
            try renderFrame(wb, &out.writer);
            try std.testing.expect(wb.ui_window.grid().bg[cell] != normal);
            try std.testing.expectEqual(try wb.ui_window.elementFromPoint(close_x, click.y), wb.ui_window.document().focusedElement());
            try dispatchWindowPointer(wb, .{ .kind = .move, .x = x, .y = click.y + 1 });
            try renderFrame(wb, &out.writer);
            try std.testing.expectEqual(normal, wb.ui_window.grid().bg[cell]);
            // The title action must win over the panel sash in the compact border mode.
            try std.testing.expect(wb.layout.workbench_grid.sashes.target(try wb.ui_window.elementFromPoint(click.x, click.y)) == null);
            try dispatchWindowPointer(wb, click);
            try std.testing.expect(wb.layout.isPanelMaximized());
            try std.testing.expectEqualStrings("Restore Panel", wb.panel_part.titleActionTooltip(maximize_id).?);
            try renderFrame(wb, &out.writer);
            click.x = findPanelTitleActionCell(wb, maximize_id) orelse return error.TestUnexpectedResult;
            click.y = ui.cell.snap(wb.geometry().panelRect().y);
            try dispatchWindowPointer(wb, click);
            try std.testing.expect(!wb.layout.isPanelMaximized());
            try wb.layout.setPanelAlignment(.justify);
            try std.testing.expect(wb.panel_part.titleActionTooltip(maximize_id) == null);
            try renderFrame(wb, &out.writer);
            try std.testing.expect(findPanelTitleActionCell(wb, maximize_id) == null);
            click.x = findPanelTitleActionCell(wb, close_id) orelse return error.TestUnexpectedResult;
            click.y = ui.cell.snap(wb.geometry().panelRect().y);
            try dispatchWindowPointer(wb, click);
            try std.testing.expect(!wb.layout.isVisible(.panel));
        }

        test "Remaining commands: view toggles use configuration and layout services" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "view.txt", "alpha");
            defer allocator.free(path);
            const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
            defer allocator.free(settings);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            const keys = &wb.context_keys;
            try wb.commands.execute("breadcrumbs.toggle");
            try finishConfigurationUpdates(wb);
            try std.testing.expect(!keys.getValue("config.breadcrumbs.enabled").boolean);
            try wb.commands.execute("breadcrumbs.toggle");
            try finishConfigurationUpdates(wb);
            try std.testing.expect(keys.getValue("config.breadcrumbs.enabled").boolean);
            try wb.commands.execute("tree.toggleStickyScroll");
            try finishConfigurationUpdates(wb);
            try std.testing.expect(!keys.getValue("config.workbench.tree.enableStickyScroll").boolean);
            try wb.commands.execute("workbench.files.action.focusFilesExplorer");
            try std.testing.expectEqualStrings("explorer", wb.pane_composite_api.getActivePaneComposite(.sidebar).?.id);
            try wb.commands.execute("workbench.action.toggleEditorVisibility");
            try std.testing.expect(wb.layout_api.isPanelMaximized());
            try wb.commands.execute("workbench.action.toggleEditorVisibility");
            try std.testing.expect(wb.layout_api.isVisible(.editor));
        }

        test "Remaining commands: F6 part cycle and focused view resizing" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "layout.txt", "alpha");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.commands.execute("workbench.files.action.focusFilesExplorer");
            try std.testing.expectEqual(.sidebar, wb.focus);
            const width = wb.layout_api.getSize(.sidebar).width;
            try wb.commands.execute("workbench.action.increaseViewSize");
            try std.testing.expect(wb.layout_api.getSize(.sidebar).width > width);
            try wb.commands.execute("workbench.action.decreaseViewSize");
            try std.testing.expectEqual(width, wb.layout_api.getSize(.sidebar).width);
            try wb.commands.execute("workbench.action.focusNextPart");
            try std.testing.expectEqual(.editor, wb.focus);
            try wb.commands.execute("workbench.action.focusPreviousPart");
            try std.testing.expectEqual(.sidebar, wb.focus);
        }

        test "workbench context keys observe part visibility and dirty working copies between input events" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "context.txt", "one");
            defer allocator.free(path);
            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 16);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const keys = &workbench.context_keys;
            try std.testing.expect(keys.getValue("mainEditorAreaVisible").boolean);
            try std.testing.expect(!keys.getValue("dirtyWorkingCopies").boolean);
            try workbench.layout.setPartHidden(false, .panel);
            try std.testing.expect(keys.getValue("panelVisible").boolean);
            try workbench.layout.setPartHidden(true, .panel);
            try std.testing.expect(!keys.getValue("panelVisible").boolean);
            const editor = workbench.activeTab().?.editor;
            try editor.insertText("two");
            try std.testing.expect(keys.getValue("dirtyWorkingCopies").boolean);
            try editor.save();
            try std.testing.expect(!keys.getValue("dirtyWorkingCopies").boolean);

            // The portable owner can detach before its underlying services go away.
            workbench.core.disposeContextKeys();
            try std.testing.expect(workbench.core.context_handler == null);
            try workbench.layout.setPartHidden(false, .panel);
            try editor.insertText("three");
            try std.testing.expect(workbench.working_copy_service.hasDirty());
            try std.testing.expect(!keys.getValue("panelVisible").boolean);
            try std.testing.expect(!keys.getValue("dirtyWorkingCopies").boolean);
            try editor.save();
        }

        test "Workbench: context keys follow language read-only and search focus events without key dispatch" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "context-a.txt", "alpha\n");
            defer allocator.free(path);
            const other = try seedFile(allocator, io, &tmp, "context-b.txt", "beta\n");
            defer allocator.free(other);
            const root_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root_path);

            const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const keys = wb.context_keys.interface();
            const first = wb.activeTab().?.editor;
            try first.setLanguage("markdown");
            try std.testing.expectEqualStrings("markdown", keys.getContextKeyValue("editorLangId").string);
            first.setReadOnly(true);
            try std.testing.expect(keys.getContextKeyValue("editorReadonly").boolean);
            try std.testing.expect(keys.getContextKeyValue("editorReadOnly").boolean);
            first.setReadOnly(false);
            try std.testing.expect(!keys.getContextKeyValue("editorReadonly").boolean);

            try wb.openPath(other);
            try std.testing.expectEqualStrings("plaintext", keys.getContextKeyValue("editorLangId").string);
            first.setReadOnly(true);
            try first.setLanguage("json");
            try std.testing.expectEqualStrings("plaintext", keys.getContextKeyValue("editorLangId").string);
            try std.testing.expect(!keys.getContextKeyValue("editorReadonly").boolean);
            try std.testing.expect(!keys.getContextKeyValue("editorReadOnly").boolean);
            const second = wb.activeTab().?.editor;
            second.setReadOnly(true);
            try std.testing.expect(keys.getContextKeyValue("editorReadonly").boolean);
            second.setReadOnly(false);

            try wb.initSidebar(root_path);
            _ = try wb.showActivityById("search");
            const search_view = wb.search_window.view.?;
            search_view.focus();
            try std.testing.expect(keys.getContextKeyValue("inputFocus").boolean);
            try std.testing.expect(!keys.getContextKeyValue("listFocus").boolean);
            search_view.focusResults();
            try std.testing.expect(!keys.getContextKeyValue("inputFocus").boolean);
            try std.testing.expect(keys.getContextKeyValue("listFocus").boolean);
        }
    };
}
