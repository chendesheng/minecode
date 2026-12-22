// Port of the shared-model case in
// src/vs/workbench/contrib/codeEditor/test/browser/documentSymbolsOutline.test.ts.
// Use two outline targets on a mounted text editor and exercise settings
// and marker events while both hold the same cached provider result.
const std = @import("std");
const ui = @import("ui");
const languages = @import("../../../../../editor/common/languages.zig");
const markers = @import("../../../../../platform/markers/common/markers.zig");
const outline = @import("../../../../services/outline/browser/outline.zig");
const renderFrame = @import("../../../../electron-browser/terminalHost.zig").renderFrame;

const Provider = struct {
    calls: usize = 0,

    fn symbols(context: *anyopaque, a: std.mem.Allocator, _: @import("../../../../../editor/common/model.zig").ITextModel, _: @import("../../../../../base/common/cancellation.zig").CancellationToken) ![]languages.DocumentSymbol {
        const self: *Provider = @ptrCast(@alignCast(context));
        self.calls += 1;
        return a.dupe(languages.DocumentSymbol, &.{.{
            .name = "value",
            .kind = 13,
            .range = .init(1, 1, 1, 6),
            .selection_range = .init(1, 1, 1, 6),
        }});
    }
};

const OutlinePane = @import("../../../outline/browser/outlinePane.zig").OutlinePane;
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");
pub fn Tests(comptime Workbench: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Workbench, createView);
    return struct {
        test "DocumentSymbolsOutline: the pane uses the modified diff control even with original focus" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "sample.txt", .data = "original" });
            const path = try tmp.dir.realPathFileAlloc(io, "sample.txt", a);
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{}, 120, 28);
            defer window.deinit();
            const wb = window.workbench;
            try TestWindow.eventuallyContributions(wb);
            try wb.language_extensions.enable();
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "original", "value", "Original", "Modified");
            const diff = wb.activeTab().?.diff.?.widget;
            var provider: Provider = .{};
            const registration = try diff.modified_editor.language_features.?.document_symbol_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_document_symbols = Provider.symbols });
            defer registration.dispose();
            if (diff.focusedEditor() != diff.original_editor) try diff.switchSide();
            _ = try wb.showActivityById("explorer");
            wb.explorer.container.?.model.setCollapsed("outline", false);
            wb.explorer.container.?.setActive("outline");
            try wb.commands.execute("outline.focus");
            const view = wb.outline_pane.view.?;
            try std.testing.expect(view.editor == diff.modified_editor);
            try std.testing.expectEqual(1, view.rowCount());
            try std.testing.expectEqualStrings("value", view.rowLabel(0).?);
        }

        test "DocumentSymbolsOutline: update shared markers and filters without requesting new symbols" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "sample.txt", .data = "value" });
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}" });
            const path = try tmp.dir.realPathFileAlloc(io, "sample.txt", a);
            defer a.free(path);
            const settings = try tmp.dir.realPathFileAlloc(io, "settings.json", a);
            defer a.free(settings);
            const window = try TestWindow.init(a, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try TestWindow.eventuallyContributions(wb);
            try wb.setUserSettingsPaths(&.{settings});
            try wb.language_extensions.enable();
            const tab = wb.activeTab().?;
            var provider: Provider = .{};
            const registration = try tab.editor.language_features.?.document_symbol_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_document_symbols = Provider.symbols });
            defer registration.dispose();
            const pane = outline.OutlineEditor{ .context = tab, .control = tab.editor, .resource = path, .language_id = tab.editor.languageId() };
            const outlines = try wb.instantiation.invokeFunction(outline.getOutlineService, .{});
            const tree = (try outlines.createOutline(pane, .OutlinePane)).?;
            defer tree.dispose();
            const crumbs = (try outlines.createOutline(pane, .Breadcrumbs)).?;
            defer crumbs.dispose();
            const roots = tree.config.tree_data_source.?;
            const other = crumbs.config.tree_data_source.?;
            try std.testing.expectEqual(@as(usize, 1), provider.calls);
            var resource = try markers.Resource.fromUri(a, tab.editor.model.uri());
            defer resource.deinit(a);
            try wb.marker_service.changeOne("outline", resource, &.{.{
                .message = "warning",
                .severity = markers.MarkerSeverity.Warning,
                .start_line_number = 1,
                .start_column = 1,
                .end_line_number = 1,
                .end_column = 3,
            }}, null);
            try std.testing.expectEqual(1, roots.get_roots(roots.context)[0].marker_count);
            for ([_][]const u8{ "outline.problems.enabled", "problems.visibility" }) |key| {
                try wb.configuration_api.updateValue(key, .{ .bool = false }, .USER);
                try std.testing.expectEqual(0, roots.get_roots(roots.context)[0].marker_count);
                try std.testing.expectEqual(0, other.get_roots(other.context)[0].marker_count);
                try wb.configuration_api.updateValue(key, .{ .bool = true }, .USER);
                try std.testing.expectEqual(1, roots.get_roots(roots.context)[0].marker_count);
                try std.testing.expectEqual(1, other.get_roots(other.context)[0].marker_count);
            }
            const Changes = struct {
                count: usize = 0,
                fn onChange(_: outline.OutlineChangeEvent, self: *@This()) !void {
                    self.count += 1;
                }
            };
            var changes: Changes = .{};
            const listener = try tree.on_did_change.?.listenDisposable(&changes, Changes.onChange);
            defer listener.dispose();
            try wb.configuration_api.updateValue("outline.showVariables", .{ .bool = false }, .USER);
            // The filter and icon listeners both observe the outline section.
            try std.testing.expectEqual(2, changes.count);
            const filter = tree.config.filter.?;
            try std.testing.expect(!filter.is_visible(filter.context, roots.get_roots(roots.context)[0].element));
            const source = crumbs.config.breadcrumbs_data_source;
            try std.testing.expectEqual(1, source.get_breadcrumb_elements(source.context).len);
            try wb.configuration_api.updateValue("breadcrumbs.showVariables", .{ .bool = false }, .USER);
            try std.testing.expectEqual(0, source.get_breadcrumb_elements(source.context).len);
            try std.testing.expectEqual(3, changes.count);
            try std.testing.expectEqual(@as(usize, 1), provider.calls);
        }

        test "Workbench: outline side panel shows provider symbols" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "outline/file.ts", "class A {}\nfunction b() {}\n");
            defer allocator.free(path);

            const Fake = struct {
                var labels = [_][]const u8{ "A", "b" };
                var nodes: [2]u8 = undefined;
                var elements: [2]outline.TreeElement = undefined;
                var roots: [1]outline.TreeElement = undefined;
                var instance: outline.IOutline = undefined;
                var revealed: usize = 0;
                var creations: usize = 0;

                fn matches(_: *anyopaque, _: outline.OutlineEditor) bool {
                    return true;
                }
                fn create(_: *anyopaque, _: outline.OutlineEditor, target: outline.OutlineTarget) !?*outline.IOutline {
                    if (target == .OutlinePane) creations += 1;
                    return &instance;
                }
                fn rootsFor(_: *anyopaque) []const outline.TreeElement {
                    return roots[0..];
                }
                fn breadcrumbs(_: *anyopaque) []const outline.BreadcrumbsOutlineElement {
                    return &.{};
                }
                fn reveal(_: *anyopaque, _: *anyopaque, _: outline.RevealOptions) !void {
                    revealed += 1;
                }
                fn dispose(_: *anyopaque) void {}
            };
            var context: u8 = 0;
            Fake.nodes = .{ 1, 2 };
            Fake.elements[0] = .{
                .element = @ptrCast(&Fake.nodes[0]),
                .label = Fake.labels[0],
                .symbol_kind = 5,
                .id = "a",
            };
            Fake.elements[1] = .{
                .element = @ptrCast(&Fake.nodes[1]),
                .label = Fake.labels[1],
                .symbol_kind = 12,
                .id = "b",
            };
            Fake.roots[0] = .{
                .element = @ptrCast(&Fake.nodes[0]),
                .label = Fake.labels[0],
                .symbol_kind = 5,
                .id = "a",
                .collapsible = true,
                .children = Fake.elements[1..2],
            };
            Fake.instance = .{
                .context = @ptrCast(&context),
                .uri = path,
                .outline_kind = "test",
                .config = .{
                    .breadcrumbs_data_source = .{ .context = @ptrCast(&context), .get_breadcrumb_elements = Fake.breadcrumbs },
                    .tree_data_source = .{ .context = @ptrCast(&context), .get_roots = Fake.rootsFor },
                },
                .revealFn = Fake.reveal,
                .disposeFn = Fake.dispose,
            };

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const outlines = try workbench.instantiation.invokeFunction(outline.getOutlineService, .{});
            const registration = try outlines.registerOutlineCreator(.{
                .context = @ptrCast(&context),
                .matches = Fake.matches,
                .create_outline = Fake.create,
            });
            defer registration.dispose();
            try workbench.openPath(path);
            try workbench.activeTab().?.ensureControllers();
            _ = try workbench.showActivityById("explorer");
            try std.testing.expect(workbench.explorer.container.?.model.isCollapsed("outline"));
            workbench.explorer.container.?.model.setCollapsed("outline", false);
            workbench.explorer.container.?.setActive("outline");
            try workbench.commands.execute("outline.focus");

            const view = workbench.outline_pane.view.?;
            try std.testing.expectEqual(@as(usize, 2), view.rowCount());
            try std.testing.expectEqualStrings("A", view.rowLabel(0).?);
            try std.testing.expectEqualStrings("b", view.rowLabel(1).?);
            try std.testing.expectEqual(@as(usize, 2), view.rowDepth(1).?);

            // An arbitrary provider owns its own refresh event. A diagnostic
            // must not dispose and recreate the active outline behind its back.
            const creations = Fake.creations;
            const marker_types = @import("../../../../../platform/markers/common/markers.zig");
            var resource = try marker_types.Resource.fromUri(allocator, workbench.activeTab().?.editor.model.uri());
            defer resource.deinit(allocator);
            try workbench.marker_service.changeOne("outline-test", resource, &.{.{
                .message = "warning",
                .severity = marker_types.MarkerSeverity.Warning,
                .start_line_number = 1,
                .start_column = 1,
                .end_line_number = 1,
                .end_column = 3,
            }}, null);
            try std.testing.expectEqual(creations, Fake.creations);

            view.setFocused(true);
            view.selectRow(1);
            try std.testing.expect(try view.handleKey(&.{ .key = .enter }));
            try std.testing.expectEqual(@as(usize, 1), Fake.revealed);

            try view.setFollowCursor(true);
            const actions = view.titleActions();
            try std.testing.expectEqual(@as(usize, 2), actions.len);
            try std.testing.expectEqualStrings("outline.collapse", actions[0].id);
            try std.testing.expectEqualStrings("collapse-all", actions[0].icon.?.theme_icon.id);
            try std.testing.expectEqualStrings("⊟", actions[0].icon.?.fallback);
            try std.testing.expectEqualStrings("…", actions[1].icon.?.fallback);
            try std.testing.expectEqualStrings(OutlinePane.more_actions_id, actions[1].id);
            try workbench.commands.execute(OutlinePane.more_actions_id);
            try std.testing.expect(!workbench.isQuickAccessOpen());
            const popup = workbench.context_menu_service.current.?.popup.?;
            try std.testing.expect(popup.items[0].checked);
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .home }));
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .enter }));
            try std.testing.expect(!view.view_state.follow_cursor);
            try std.testing.expect(workbench.context_menu_service.current == null);

            try workbench.commands.execute("outline.collapse");
            try std.testing.expectEqual(@as(usize, 1), view.rowCount());
            try std.testing.expectEqualStrings("outline.expand", view.titleActions()[0].id);
            try workbench.commands.execute("outline.expand");
            try std.testing.expectEqual(@as(usize, 2), view.rowCount());
            try workbench.commands.execute("outline.filterOnType");
            try std.testing.expect(!view.view_state.filter_on_type);
            try workbench.commands.execute("outline.filterOnType");
            try std.testing.expect(view.view_state.filter_on_type);
            try workbench.commands.execute("outline.sortByName");
            try std.testing.expectEqual(.ByName, view.view_state.sort_by);
            try workbench.commands.execute("outline.sortByKind");
            try std.testing.expectEqual(.ByKind, view.view_state.sort_by);
            try std.testing.expectEqualStrings("{\"followCursor\":false,\"sortBy\":2,\"filterOnType\":true}", workbench.storage_service.api.get("outline/state", .workspace, null).?);
            try workbench.commands.execute("outline.sortByPosition");
            try std.testing.expectEqual(.ByPosition, view.view_state.sort_by);

            // The native title menu also resolves contributions registered after startup.
            const Probe = struct {
                workbench: *Workbench,
                calls: std.ArrayList(u8) = .empty,
                fn show(_: void, probe: *@This()) !void {
                    try probe.calls.append(std.testing.allocator, 's');
                }
                fn hide(_: void, probe: *@This()) !void {
                    try probe.calls.append(std.testing.allocator, 'h');
                }
                fn run(ptr: *anyopaque) anyerror!void {
                    const probe: *@This() = @ptrCast(@alignCast(ptr));
                    try std.testing.expect(probe.workbench.context_menu_service.current == null);
                    try probe.calls.append(std.testing.allocator, 'r');
                    try probe.workbench.commands.execute(OutlinePane.more_actions_id);
                }
            };
            var probe = Probe{ .workbench = workbench };
            defer probe.calls.deinit(allocator);
            const menus = &workbench.context_menu_service;
            const show_listener = try menus.on_did_show_context_menu.listen(&probe, Probe.show);
            defer menus.on_did_show_context_menu.unlisten(show_listener);
            const hide_listener = try menus.on_did_hide_context_menu.listen(&probe, Probe.hide);
            defer menus.on_did_hide_context_menu.unlisten(hide_listener);
            const title = @import("../../../../../platform/actions/common/actions.zig").menu_ids.ViewTitle;
            try workbench.commands.platform.register(.{ .id = "test.outline", .context = &probe, .run = Probe.run });
            try workbench.commands.menus.appendMenuGroup(title, "zz_test", "More");
            try workbench.commands.menus.appendMenuItem(title, .{ .command = .{ .id = "test.outline", .title = "$(symbol-method) Run Contribution" }, .group = "zz_test", .when = &.{ .Equals = .{ .key = "view", .value = .{ .string = "outline" } } } });
            try workbench.commands.menus.appendMenuItem(title, .{ .command = .{ .id = "test.hidden", .title = "Another View" }, .group = "zz_test", .when = &.{ .Equals = .{ .key = "view", .value = .{ .string = "elsewhere" } } } });
            try workbench.commands.execute(OutlinePane.more_actions_id);
            const rows = menus.current.?.popup.?.items;
            try std.testing.expectEqualStrings("More", rows[rows.len - 2].label);
            try std.testing.expect(!rows[rows.len - 2].enabled);
            try std.testing.expect(menus.handleKey(&.{ .key = .end }));
            try std.testing.expectEqualStrings("Run Contribution", menus.current.?.popup.?.focusedItem().?.label);
            try std.testing.expect(menus.handleKey(&.{ .key = .enter }));
            try std.testing.expectEqualStrings("shrs", probe.calls.items);
            try std.testing.expect(menus.handleKey(&.{ .key = .escape }));
            try std.testing.expectEqualStrings("shrsh", probe.calls.items);
        }

        test "Workbench: closing the active tab detaches the outline editor handler" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path_a = try seedFile(allocator, io, &tmp, "outline-a.txt", "alpha");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "outline-b.txt", "beta");
            defer allocator.free(path_b);

            const workbench_window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            _ = try workbench.showActivityById("explorer");
            workbench.explorer.container.?.model.setCollapsed("outline", false);
            try workbench.commands.execute("outline.focus");

            const view = workbench.outline_pane.view.?;
            const old_editor = workbench.activeTab().?.editor;
            try std.testing.expect(view.editor == old_editor);

            _ = try workbench.closeActive();
            try std.testing.expect(workbench.activeTab() != null);
            // The old editor is detached and the replacement active pane is bound
            // synchronously through the editor service, before any render/input.
            try std.testing.expect(view.editor != old_editor);
            try std.testing.expectEqual(workbench.activeTab().?.editor, view.editor.?);
            workbench.explorer.container.?.model.setCollapsed("outline", true);
            try std.testing.expect(!view.body_visible);
            try std.testing.expect(view.editor == null);
            try workbench.openPath(path_a);
            try std.testing.expect(view.editor == null);
            workbench.explorer.container.?.model.setCollapsed("outline", false);
            try std.testing.expect(view.body_visible);
            try std.testing.expectEqual(workbench.activeTab().?.editor, view.editor.?);
            try workbench.layout.setPartHidden(true, .sidebar);
            try std.testing.expect(!view.body_visible and view.editor == null);
            try workbench.layout.setPartHidden(false, .sidebar);
            try std.testing.expect(view.body_visible);
            try std.testing.expectEqual(workbench.activeTab().?.editor, view.editor.?);
        }

        test "Outline pane: hover indent guides, twistie click and keyboard folding" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "outline-interaction.txt", "A\nb");
            defer allocator.free(path);
            const settings = try seedFile(allocator, io, &tmp, "outline-settings.json", "{}");
            defer allocator.free(settings);

            const Fake = struct {
                var nodes: [2]u8 = undefined;
                var children: [1]outline.TreeElement = undefined;
                var roots: [1]outline.TreeElement = undefined;
                var instance: outline.IOutline = undefined;
                var revealed: usize = 0;
                var last_preserve_focus: ?bool = null;

                fn matches(_: *anyopaque, _: outline.OutlineEditor) bool {
                    return true;
                }
                fn create(_: *anyopaque, _: outline.OutlineEditor, _: outline.OutlineTarget) !?*outline.IOutline {
                    return &instance;
                }
                fn rootsFor(_: *anyopaque) []const outline.TreeElement {
                    return roots[0..];
                }
                fn breadcrumbs(_: *anyopaque) []const outline.BreadcrumbsOutlineElement {
                    return &.{};
                }
                fn reveal(_: *anyopaque, _: *anyopaque, options: outline.RevealOptions) !void {
                    revealed += 1;
                    last_preserve_focus = options.preserve_focus;
                }
                fn dispose(_: *anyopaque) void {}
            };
            var context: u8 = 0;
            Fake.nodes = .{ 1, 2 };
            Fake.children[0] = .{
                .element = @ptrCast(&Fake.nodes[1]),
                .label = "child",
                .symbol_kind = 12,
                .id = "child",
            };
            Fake.roots[0] = .{
                .element = @ptrCast(&Fake.nodes[0]),
                .label = "Root",
                .symbol_kind = 5,
                .id = "root",
                .collapsible = true,
                .children = Fake.children[0..],
            };
            Fake.instance = .{
                .context = @ptrCast(&context),
                .uri = path,
                .outline_kind = "test",
                .config = .{
                    .breadcrumbs_data_source = .{ .context = @ptrCast(&context), .get_breadcrumb_elements = Fake.breadcrumbs },
                    .tree_data_source = .{ .context = @ptrCast(&context), .get_roots = Fake.rootsFor },
                },
                .revealFn = Fake.reveal,
                .disposeFn = Fake.dispose,
            };

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings});
            const outlines = try workbench.instantiation.invokeFunction(outline.getOutlineService, .{});
            const registration = try outlines.registerOutlineCreator(.{
                .context = @ptrCast(&context),
                .matches = Fake.matches,
                .create_outline = Fake.create,
            });
            defer registration.dispose();
            try workbench.openPath(path);
            try workbench.activeTab().?.ensureControllers();
            _ = try workbench.showActivityById("explorer");
            workbench.explorer.container.?.model.setCollapsed("outline", false);
            workbench.explorer.container.?.setActive("outline");
            try workbench.commands.execute("outline.focus");

            const view = workbench.outline_pane.view.?;
            try std.testing.expectEqual(@as(usize, 2), view.rowCount());
            try std.testing.expectEqual(@as(usize, 2), view.rowDepth(1).?);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const body = workbench.explorer.container.?.bodyRect("outline") orelse return error.ExpectedOutlineBody;
            const body_x = body.x.snap();
            const body_y = body.y.snap();

            // The focused outline tree folds from the keyboard without any
            // preceding pointer interaction.
            var home = ui.KeyEvent{ .key = .home };
            try std.testing.expect(TestWindow.dispatchWindowKey(workbench, &home));
            var space = ui.KeyEvent{ .key = .{ .char = ' ' } };
            try std.testing.expect(TestWindow.dispatchWindowKey(workbench, &space));
            try std.testing.expect(view.rowCollapsed(0).?);
            try std.testing.expect(TestWindow.dispatchWindowKey(workbench, &space));
            try std.testing.expect(!view.rowCollapsed(0).?);

            // `workbench.tree.renderIndentGuides` flows from the shared workbench
            // tree settings into the outline tree.
            try workbench.setUserConfigurationValue("workbench.tree.renderIndentGuides", .{ .string = "always" });
            workbench.focusEditor();
            try renderFrame(workbench, &out.writer);
            const always_grid = workbench.ui_window.grid();
            try std.testing.expectEqual(@as(u32, '│'), always_grid.cluster[always_grid.index(body_x + 2, body_y + 1)]);
            try workbench.setUserConfigurationValue("workbench.tree.renderIndentGuides", .{ .string = "onHover" });
            try renderFrame(workbench, &out.writer);
            const unfocused_grid = workbench.ui_window.grid();
            try std.testing.expect(unfocused_grid.cluster[unfocused_grid.index(body_x + 2, body_y + 1)] != '│');

            // Default `onHover` guides must paint while the pointer is over the
            // outline even when keyboard focus remains in the editor.
            var move = ui.MouseEvent{ .kind = .move, .button = .left, .x = body_x + 3, .y = body_y + 1 };
            _ = try workbench.ui_window.dispatchMouseAt(&move);
            try renderFrame(workbench, &out.writer);
            const hovered_grid = workbench.ui_window.grid();
            try std.testing.expectEqual(@as(u32, '│'), hovered_grid.cluster[hovered_grid.index(body_x + 2, body_y + 1)]);

            // A click on the root twistie collapses it through the real window
            // hit target, reveals nothing, and keeps focus on the sidebar.
            try workbench.commands.execute("outline.focus");
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(!view.rowCollapsed(0).?);
            var click = ui.MouseEvent{ .kind = .down, .button = .left, .x = body_x + 2, .y = body_y };
            _ = try workbench.ui_window.dispatchMouseAt(&click);
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(view.rowCollapsed(0).?);
            try std.testing.expectEqual(@as(usize, 1), view.rowCount());
            try std.testing.expectEqual(.sidebar, workbench.focus);
            try std.testing.expectEqual(@as(usize, 0), Fake.revealed);

            // Keyboard folding works on the focused tree once the row is selected.
            var right = ui.KeyEvent{ .key = .right };
            try std.testing.expect(TestWindow.dispatchWindowKey(workbench, &right));
            try std.testing.expect(!view.rowCollapsed(0).?);
            try std.testing.expectEqual(@as(usize, 2), view.rowCount());
            var left = ui.KeyEvent{ .key = .left };
            try std.testing.expect(TestWindow.dispatchWindowKey(workbench, &left));
            try std.testing.expect(view.rowCollapsed(0).?);
            try std.testing.expectEqual(@as(usize, 1), view.rowCount());

            // A single click on a label reveals while preserving sidebar focus,
            // so keyboard folding keeps working; a double click focuses the editor.
            try std.testing.expect(TestWindow.dispatchWindowKey(workbench, &right));
            try std.testing.expect(!view.rowCollapsed(0).?);
            var label_click = ui.MouseEvent{ .kind = .down, .button = .left, .detail = 1, .x = body_x + 8, .y = body_y };
            _ = try workbench.ui_window.dispatchMouseAt(&label_click);
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(@as(usize, 1), Fake.revealed);
            try std.testing.expect(Fake.last_preserve_focus.?);
            try std.testing.expectEqual(.sidebar, workbench.focus);
            try std.testing.expect(TestWindow.dispatchWindowKey(workbench, &left));
            try std.testing.expect(view.rowCollapsed(0).?);
            var label_double_click = ui.MouseEvent{ .kind = .down, .button = .left, .detail = 2, .x = body_x + 8, .y = body_y };
            _ = try workbench.ui_window.dispatchMouseAt(&label_double_click);
            try std.testing.expectEqual(@as(usize, 2), Fake.revealed);
            try std.testing.expect(!Fake.last_preserve_focus.?);
            try std.testing.expectEqual(.editor, workbench.focus);
        }
    };
}
