// Terminal coverage for the view lookup/open/close subset of
// src/vs/workbench/services/views/test/browser/viewsService.test.ts.
// The upstream container-open keybinding test uses an auxiliary bar and
// alternate window layout modes, neither of which exists in the single
// terminal workbench. The mounted view and visibility contracts are tested
// through the actual native factory rather than mock DOM panes.
const std = @import("std");
const ui = @import("ui");
const OutlinePane = @import("../../../../contrib/outline/browser/outlinePane.zig").OutlinePane;
const SearchView = @import("../../../../contrib/search/browser/searchViewTerminal.zig").SearchView;
const markers_common = @import("../../../../contrib/markers/common/markers.zig");
const PROBLEMS_CONTAINER_ID = markers_common.Markers.MARKERS_CONTAINER_ID;
const OUTPUT_CONTAINER_ID = @import("../../../output/common/output.zig").OUTPUT_VIEW_ID;
const TestWindow = @import("../../../../test/browser/workbenchTestServices.zig").TestWindow;

pub fn Tests(comptime Window: type, comptime factory: @import("../../../../browser/parts/editor/editorPane.zig").EditorViewFactory) type {
    return struct {
        test "ViewsService: the Extensions search header resolves on first open" {
            const window = try TestWindow(Window, factory).init(std.testing.allocator, std.testing.io, &.{}, 100, 24);
            defer window.deinit();
            const Extensions = @import("../../../../contrib/extensions/browser/extensionsViews.zig").ExtensionsListView;
            const service = window.workbench.views_api;
            try window.workbench.initSidebarFromWorkspace();
            try std.testing.expect(service.getViewWithId(Extensions) == null);
            try std.testing.expect(window.workbench.sidebar_part.getViewPaneContainer(Extensions.ID) == null);
            const view = (try service.openView(Extensions, true)).?;
            try std.testing.expectEqual(view, service.getActiveViewWithId(Extensions).?);
            try service.closeView(Extensions.ID);
            try std.testing.expect(service.getActiveViewWithId(Extensions) == null);
            try std.testing.expectEqual(view, service.getViewWithId(Extensions).?);
            try std.testing.expectEqual(view, (try service.openView(Extensions, false)).?);
        }

        test "ViewsService: SCM Escape restores an editor hidden by the panel" {
            const window = try TestWindow(Window, factory).init(std.testing.allocator, std.testing.io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            try wb.commands.execute("workbench.view.scm");
            for ([_]bool{ false, true }) |history| {
                try wb.layout_api.setPartHidden(true, .editor);
                try std.testing.expect(wb.layout_api.isPanelMaximized());
                var escape = ui.KeyEvent{ .key = .escape };
                const handled = if (history) try wb.scm.history.?.handleKey(&escape) else try wb.scm.changes.?.handleKey(&escape);
                try std.testing.expect(handled);
                try std.testing.expect(wb.layout_api.isVisible(.editor));
                try std.testing.expect(wb.layout_api.hasFocus(.editor));
            }
        }

        test "ViewsService: SCM owns both list registrations before provider activation" {
            const window = try TestWindow(Window, factory).init(std.testing.allocator, std.testing.io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            const Changes = @import("../../../../contrib/scm/browser/scmViewPane.zig").SCMViewPane;
            const model = wb.view_descriptor_service.getViewContainerByViewId(Changes.ID).?;
            try std.testing.expect(wb.views_api.getViewWithId(Changes) == null);
            try std.testing.expect(wb.scm.history == null);
            const before = wb.lists.lists.items.len;
            for (0..2) |iteration| {
                const view = (try wb.views_api.openView(Changes, true)) orelse return error.TestExpectedView;
                try std.testing.expectEqual(wb.scm.changes.?, view);
                try std.testing.expectEqual(model, wb.scm.container.?.model);
                try std.testing.expectEqual(view, (try wb.views_api.openView(Changes, false)).?);
                if (iteration == 0) {
                    wb.scm.history.?.setViewMode(.tree);
                    try std.testing.expectEqualStrings("tree", wb.core.storage_api.get("scm.graphView.viewMode", .workspace, null).?);
                } else {
                    try std.testing.expectEqual(.tree, wb.scm.history.?.viewMode());
                }
                try std.testing.expectEqual(before + 2, wb.lists.lists.items.len);
                try std.testing.expect(wb.sidebar_part.getViewPaneContainer("scm") == wb.scm.container.?);
                try std.testing.expect(wb.scm.history.?.ui_window == wb.ui_window);
                try std.testing.expect(wb.scm.history.?.hover_before_paint == null);
                try std.testing.expect(wb.scm.history.?.delayed_hover.deadline.at == null);
                try std.testing.expect(wb.scm.sidebar_menus == &wb.sidebar_menus);
                try std.testing.expect(wb.scm.changes.?.input_box.copy_support == &wb.copy_support);
                try std.testing.expectError(error.ProviderAlreadyExists, wb.scm.mount());
                wb.scm.unmountViews();
                try std.testing.expectEqual(before, wb.lists.lists.items.len);
                try std.testing.expect(wb.sidebar_part.getViewPaneContainer("scm") == null);
            }
        }

        test "ViewsService: contributions reuse the descriptor model across mounts" {
            const window = try TestWindow(Window, factory).init(std.testing.allocator, std.testing.io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            const testing = @import("../../../../contrib/testing/browser/testing.contribution.zig");
            const descriptors = &wb.view_descriptor_service;
            const service = &wb.window_views;
            const contribution = wb.testing_contribution;
            inline for (.{ contribution.view, contribution.results_view }, 0..) |view, index| {
                const id = if (index == 0) testing.container_id else @TypeOf(view.*).container_id;
                const descriptor = descriptors.getViewContainerById(id).?;
                const model = try descriptors.getOrRegisterViewContainerModel(descriptor);
                const pane = view.pane();
                descriptors.setViewAvailable(pane.id, true);
                defer descriptors.setViewAvailable(pane.id, false);
                for (0..2) |_| {
                    try service.mountContributedPane(id, pane);
                    try std.testing.expect(service.getViewPaneContainer(id).?.model == model);
                    if (index == 0) {
                        try std.testing.expect(try wb.sidebar_part.openPaneComposite(id));
                        wb.focusEditor();
                    }
                    service.unmountContributedPane(id, pane.id);
                    if (index == 0) try std.testing.expectEqual(.editor, wb.focus);
                    try std.testing.expect(service.getViewPaneContainer(id) == null);
                    try std.testing.expect(descriptors.getViewContainerByViewId(pane.id) == model);
                }
            }
        }

        test "ViewsService: focusedView follows the mounted panel view and ignores unrelated blur" {
            const window = try TestWindow(Window, factory).init(std.testing.allocator, std.testing.io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            const Probe = struct {
                changes: usize = 0,
                fn changed(_: void, self: *@This()) !void {
                    self.changes += 1;
                }
            };
            var probe = Probe{};
            const changes = wb.views_api.on_did_change_focused_view.?;
            const listener = try changes.listen(&probe, Probe.changed);
            defer changes.unlisten(listener);
            const keys = wb.core.context_keys;
            try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
            try std.testing.expectEqualStrings(markers_common.Markers.MARKERS_VIEW_ID, keys.getContextKeyValue("focusedView").string);
            try std.testing.expect(keys.getContextKeyValue("view.workbench.panel.markers.view.visible").boolean);
            try std.testing.expect(!keys.getContextKeyValue("problemsVisibility").boolean);
            try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
            try std.testing.expectEqual(1, probe.changes);
            try std.testing.expect(try wb.openPanelContainer(OUTPUT_CONTAINER_ID));
            try std.testing.expectEqualStrings(OUTPUT_CONTAINER_ID, keys.getContextKeyValue("focusedView").string);
            try wb.panel_part.pane.on_did_change_view_focus.fire(.{ .id = markers_common.Markers.MARKERS_VIEW_ID, .focused = false });
            try std.testing.expectEqualStrings(OUTPUT_CONTAINER_ID, keys.getContextKeyValue("focusedView").string);
            try std.testing.expectEqual(3, probe.changes);
            wb.setFocus(.editor);
            try std.testing.expectEqualStrings("", keys.getContextKeyValue("focusedView").string);
            try std.testing.expectEqual(4, probe.changes);
        }

        test "ViewsService: view visibility follows panel selection, hide and restore exactly once" {
            const window = try TestWindow(Window, factory).init(std.testing.allocator, std.testing.io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            const views = @import("../../common/viewsService.zig");
            const Probe = struct {
                service: views.IViewsService,
                keys: @import("../../../../../platform/contextkey/common/contextkey.zig").IContextKeyService,
                visible: std.ArrayList(bool) = .empty,
                consistent: bool = true,

                fn changed(event: views.ViewVisibilityChange, self: *@This()) !void {
                    if (!std.mem.eql(u8, event.id, OUTPUT_CONTAINER_ID)) return;
                    self.consistent = self.consistent and self.service.isViewVisible(event.id) == event.visible;
                    const visible_key = "view." ++ OUTPUT_CONTAINER_ID ++ ".visible";
                    self.consistent = self.consistent and self.keys.getContextKeyValue(visible_key).boolean == event.visible;
                    try self.visible.append(std.testing.allocator, event.visible);
                }
            };
            var probe = Probe{ .service = wb.views_api, .keys = wb.core.context_keys };
            defer probe.visible.deinit(std.testing.allocator);
            const changes = wb.views_api.on_did_change_view_visibility.?;
            const listener = try changes.listen(&probe, Probe.changed);
            defer changes.unlisten(listener);
            try std.testing.expect(try wb.openPanelContainer(OUTPUT_CONTAINER_ID));
            try std.testing.expect(try wb.openPanelContainer(OUTPUT_CONTAINER_ID));
            try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
            try std.testing.expect(try wb.openPanelContainer(OUTPUT_CONTAINER_ID));
            try wb.layout.setPartHidden(true, .panel);
            try wb.layout.setPartHidden(false, .panel);
            try std.testing.expectEqualSlices(bool, &.{ true, false, true, false, true }, probe.visible.items);
            try std.testing.expect(probe.consistent);
        }

        test "ViewsService: open and close a view body independently of the container" {
            const window = try TestWindow(Window, factory).init(std.testing.allocator, std.testing.io, &.{}, 60, 12);
            defer window.deinit();
            const service = window.workbench.views_api;
            try std.testing.expect(!service.isViewVisible(OutlinePane.ID));
            const view = (try service.openView(OutlinePane, true)).?;
            const keys = window.workbench.core.context_keys;
            try std.testing.expectEqualStrings(OutlinePane.ID, keys.getContextKeyValue("focusedView").string);
            try std.testing.expect(keys.getContextKeyValue("view.outline.visible").boolean);
            try std.testing.expectEqual(view, service.getViewWithId(OutlinePane).?);
            try std.testing.expectEqual(view, service.getActiveViewWithId(OutlinePane).?);
            const panes = window.workbench.explorer.container.?;
            try std.testing.expect(panes.getView(OutlinePane.ID) == @as(*anyopaque, view));
            try std.testing.expect(panes.getView("explorer") == @as(*anyopaque, window.workbench.explorer.view.?));
            try std.testing.expect(panes.getView("changes") == null);
            try std.testing.expect(service.isViewVisible(OutlinePane.ID));
            try service.closeView(OutlinePane.ID);
            try std.testing.expect(!keys.getContextKeyValue("view.outline.visible").boolean);
            try std.testing.expectEqualStrings("", keys.getContextKeyValue("focusedView").string);
            try std.testing.expect(!service.isViewVisible(OutlinePane.ID));
            try std.testing.expect(window.workbench.layout.isVisible(.sidebar));
            try std.testing.expectEqual(view, service.getActiveViewWithId(OutlinePane).?);
            _ = (try service.openView(OutlinePane, false)).?;
            try std.testing.expect(service.isViewVisible(OutlinePane.ID));
            try std.testing.expect(service.getViewWithId(SearchView) == null);
            const search = (try service.openView(SearchView, true)).?;
            try std.testing.expectEqual(search, service.getActiveViewWithId(SearchView).?);
            try std.testing.expect(search.panel_focused);
            window.workbench.focusEditor();
            try std.testing.expect(!search.panel_focused);
            window.workbench.focusSidebar();
            try std.testing.expect(search.panel_focused);
            search.focusReplace();
            window.workbench.setFocus(.sidebar);
            try std.testing.expectEqual(.replace, search.focus_field);
            window.workbench.focusStatusBar();
            try std.testing.expect(!search.panel_focused);
            window.workbench.focusSidebar();
            try std.testing.expect(service.isViewVisible(SearchView.ID));
            const descriptor = window.workbench.views_registry.getView(SearchView.ID).?;
            try std.testing.expect(!descriptor.can_toggle_visibility and descriptor.can_move);
            try std.testing.expectEqualStrings(SearchView.ID, keys.getContextKeyValue("focusedView").string);
            try std.testing.expect(keys.getContextKeyValue("view." ++ SearchView.ID ++ ".visible").boolean);
            try std.testing.expect(service.getActiveViewWithId(OutlinePane) == null);
            try std.testing.expectEqual(view, service.getViewWithId(OutlinePane).?);
            try window.workbench.setWorkspaceFolders(&.{"."});
            try std.testing.expect(panes.getView("explorer") == null);
            try std.testing.expect(service.getViewWithId(SearchView) == null);
            try std.testing.expect(!keys.getContextKeyValue("view." ++ SearchView.ID ++ ".visible").boolean);
            _ = (try service.openView(SearchView, true)).?;
            try std.testing.expect(keys.getContextKeyValue("view." ++ SearchView.ID ++ ".visible").boolean);
            try service.closeView(SearchView.ID);
            try std.testing.expect(!keys.getContextKeyValue("view." ++ SearchView.ID ++ ".visible").boolean);
            try std.testing.expect(!window.workbench.layout.isVisible(.sidebar));
            try std.testing.expect(!service.isViewVisible(SearchView.ID));
        }
    };
}
