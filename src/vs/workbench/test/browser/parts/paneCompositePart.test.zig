// Terminal lifecycle coverage for the owner tested in
// `src/vs/workbench/test/browser/parts/paneCompositePart.test.ts`.
// These exercise retained terminal bodies and focus. Browser CSS sizing
// and fractional device-pixel ratios are outside these cases.
const std = @import("std");
const ui = @import("ui");
const pane = @import("../../../browser/parts/paneCompositePart.zig");
const PaneCompositePart = pane.PaneCompositePart;
const CompositeLayout = pane.CompositeLayout;
const CompositeBarPosition = pane.CompositeBarPosition;
const OpenEvent = pane.OpenEvent;

test "paneCompositePart: retry failed creation and reuse a registered body" {
    var part = PaneCompositePart.init(std.testing.allocator, "sidebar", "sidebar", .sidebar);
    defer part.deinit();
    const Probe = struct {
        part: *PaneCompositePart,
        attempts: usize = 0,

        fn create(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.attempts += 1;
            if (self.attempts == 1) return error.TestCreationFailed;
            try self.part.registerBody("lazy", .{ .context = self, .layout = layout });
        }

        fn layout(_: *anyopaque, _: *ui.Node, _: CompositeLayout) !bool {
            return true;
        }
    };
    var probe = Probe{ .part = &part };
    try part.addPaneComposite(.{ .id = "lazy", .name = "Lazy" });
    try part.registerCompositeFactory("lazy", .{ .context = &probe, .create = Probe.create });
    try std.testing.expectEqual(0, probe.attempts);
    try std.testing.expectError(error.TestCreationFailed, part.openPaneComposite("lazy", false));
    try std.testing.expect(part.active_id == null);
    _ = try part.openPaneComposite("lazy", false);
    _ = try part.hideActiveComposite();
    _ = try part.openPaneComposite("lazy", true);
    try std.testing.expectEqual(2, probe.attempts);
    part.unregisterCompositeFactory("lazy");
    try std.testing.expect(part.getPaneComposite("lazy").?.factory == null);
}

test "paneCompositePart: switching detaches hidden content and reuses the same DOM" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 20, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    var part = PaneCompositePart.init(allocator, "panel", "panel", .panel);
    defer part.deinit();
    try part.addPaneComposite(.{ .id = "first", .name = "First", .order = 0 });
    try part.addPaneComposite(.{ .id = "second", .name = "Second", .order = 1 });
    _ = try part.openPaneComposite("first", false);
    const parent = try part.createContentArea(root);
    const first = part.activeContainer().?;
    const Probe = struct {
        calls: usize = 0,

        fn layout(context: *anyopaque, node: *ui.Node, options: CompositeLayout) !bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            try node.setTextContent(if (options.focused) "A" else "a");
            return true;
        }
    };
    var probe = Probe{};
    try part.registerBody("first", .{ .context = &probe, .layout = Probe.layout });
    const options = CompositeLayout{ .content = .{}, .focused = true, .palette = null };
    try std.testing.expect(try part.layoutActiveComposite(options));
    _ = try part.openPaneComposite("second", false);
    try std.testing.expect(first.parent == null);
    const second = part.activeContainer().?;
    try std.testing.expect(!try part.layoutActiveComposite(options));
    try std.testing.expectEqual(1, probe.calls);
    try second.setTextContent("B");
    try window.paintFrame();
    try std.testing.expectEqual(@as(u32, 'B'), window.grid().cluster[0]);
    _ = try part.openPaneComposite("first", false);
    try std.testing.expect(second.parent == null);
    try std.testing.expectEqual(first, part.activeContainer().?);
    try std.testing.expectEqual(first, parent.lastChild().?);
    try std.testing.expect(try part.layoutActiveComposite(options));
    try std.testing.expectEqual(2, probe.calls);
    try window.paintFrame();
    try std.testing.expectEqual(@as(u32, 'A'), window.grid().cluster[0]);
    try part.hideActivePaneComposite();
    try std.testing.expect(parent.firstChild() == null);
}

test "paneCompositePart: focus on open precedes the event and reopening can restore focus" {
    const Probe = struct {
        calls: usize = 0,
        opened: usize = 0,

        fn focus(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
        }

        fn onOpen(event: OpenEvent, self: *@This()) !void {
            if (event.focus) try std.testing.expectEqual(1, self.calls);
            self.opened += 1;
        }
    };
    var probe = Probe{};
    var part = PaneCompositePart.init(std.testing.allocator, "panel", "panel", .panel);
    defer part.deinit();
    try part.addPaneComposite(.{ .id = "first", .name = "First" });
    try part.registerBody("first", .{ .context = &probe, .focus = Probe.focus });
    _ = try part.on_did_pane_composite_open.listen(&probe, Probe.onOpen);
    _ = try part.openPaneComposite("first", true);
    _ = try part.openPaneComposite("first", false);
    try std.testing.expectEqual(1, probe.calls);
    _ = try part.openPaneComposite("first", true);
    try std.testing.expectEqual(2, probe.calls);
    try std.testing.expectEqual(1, probe.opened);
}

test "paneCompositePart: open, hide and last active" {
    const allocator = std.testing.allocator;
    var part = PaneCompositePart.init(allocator, "workbench.registry.view.containers.panel", "workbench.parts.panel", .panel);
    defer part.deinit();

    try part.addPaneComposite(.{ .id = "workbench.panel.markers", .name = "Problems", .order = 0 });
    try part.addPaneComposite(.{ .id = "terminal", .name = "Terminal", .order = 3 });

    try std.testing.expect(!part.isVisible());
    const opened = try part.openPaneComposite("workbench.panel.markers", true);
    try std.testing.expectEqualStrings("workbench.panel.markers", opened.?.id);
    try std.testing.expect(part.isVisible());
    try std.testing.expectEqualStrings("workbench.panel.markers", part.getActivePaneComposite().?.id);
    try std.testing.expectEqualStrings("Problems", part.title_label.title);

    _ = try part.openPaneComposite("terminal", false);
    // `showComposite` remembers the composite that is now active.
    try std.testing.expectEqualStrings("terminal", part.getLastActivePaneCompositeId());
    try std.testing.expectEqualStrings("Terminal", part.title_label.title);

    try part.hideActivePaneComposite();
    try std.testing.expect(!part.isVisible());
    try std.testing.expectEqualStrings("terminal", part.getLastActivePaneCompositeId());
    try std.testing.expectEqualStrings("", part.title_label.title);
    try std.testing.expect(!part.has_actions);

    try std.testing.expect(try part.setPaneCompositeVisible("terminal", false));
    try std.testing.expect(part.bar.findItemConst("terminal").?.visible == false);
    // Opening a hidden composite re-shows it, like the browser bar.
    try std.testing.expect(try part.openPaneComposite("terminal", false) != null);
    const missing = try part.openPaneComposite("missing", false);
    try std.testing.expect(missing == null);
}

test "paneCompositePart: title actions and composite bar position" {
    const allocator = std.testing.allocator;
    var part = PaneCompositePart.init(allocator, "workbench.contributions.viewlets", "workbench.parts.sidebar", .sidebar);
    defer part.deinit();

    try part.addPaneComposite(.{ .id = "explorer", .name = "Explorer", .order = 0 });
    try part.addPaneComposite(.{ .id = "search", .name = "Search", .order = 1 });

    // `snap` allows closing the part and dragging it open while it contains
    // visible view containers, whether or not it hosts the composite bar.
    try std.testing.expect(part.snap());
    try std.testing.expectEqual(@as(usize, 0), (try part.getVisiblePaneCompositeIds(allocator)).len);

    try std.testing.expect(try part.setCompositeBar(true, .title));
    try std.testing.expect(part.snap());
    try std.testing.expectEqual(CompositeBarPosition.title, part.getCompositeBarPosition().?);
    const visible = try part.getVisiblePaneCompositeIds(allocator);
    defer allocator.free(visible);
    try std.testing.expectEqual(@as(usize, 2), visible.len);
    try std.testing.expectEqualStrings("explorer", visible[0]);

    _ = try part.openPaneComposite("search", true);
    try std.testing.expectEqualStrings("Search", part.title_label.title);

    try part.setTitleActions(&.{.{ .id = "search.action.clearSearchResults", .label = "Clear Search Results", .glyph = 'x' }}, &.{});
    try std.testing.expect(part.has_actions);

    // Updates for an inactive composite are ignored.
    try part.onTitleAreaUpdate("explorer", "Explorer (renamed)", &.{}, &.{});
    try std.testing.expectEqualStrings("Search", part.title_label.title);
    try std.testing.expectEqualStrings("search.action.clearSearchResults", part.primary_actions.items[0].id);

    try part.onTitleAreaUpdate("search", "Search (renamed)", &.{}, &.{});
    try std.testing.expectEqualStrings("Search (renamed)", part.title_label.title);
    try std.testing.expect(!part.has_actions);
}

test "paneCompositePart: removing the active composite opens the next visible one" {
    const allocator = std.testing.allocator;
    var part = PaneCompositePart.init(allocator, "workbench.contributions.viewlets", "workbench.parts.sidebar", .sidebar);
    defer part.deinit();

    try part.addPaneComposite(.{ .id = "explorer", .name = "Explorer", .order = 0 });
    try part.addPaneComposite(.{ .id = "search", .name = "Search", .order = 1 });
    _ = try part.openPaneComposite("explorer", false);

    try part.removePaneComposite("explorer");
    try std.testing.expectEqualStrings("search", part.getActivePaneComposite().?.id);

    try part.removePaneComposite("search");
    try std.testing.expect(part.getActivePaneComposite() == null);
    try std.testing.expect(!part.isVisible());
}

test "paneCompositePart: deregistering the last composite hides its retained message" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 30, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const PanelPart = @import("../../../browser/parts/panel/panelPart.zig").PanelPart;
    var panel = PanelPart.init(allocator);
    defer panel.deinit();
    try panel.base.create(root);
    panel.base.layout(30, 4, 0, 0);
    const part = &panel.pane;
    try part.addPaneComposite(.{ .id = "empty", .name = "Empty" });
    _ = try part.openPaneComposite("empty", false);
    const placement = CompositeLayout{ .content = ui.Rect.fromFloats(0, 1, 30, 3), .focused = false, .palette = null };
    part.layoutComposite(&panel.base, placement, null);
    const message = panel.base.placeholder.node orelse return error.MissingEmptyMessage;
    try std.testing.expect(message.style().display == null);
    try part.removePaneComposite("empty");
    try std.testing.expect(!part.isVisible());
    try std.testing.expect(message.style().display == .none);
    try part.addPaneComposite(.{ .id = "replacement", .name = "Replacement" });
    _ = try part.openPaneComposite("replacement", false);
    try std.testing.expectEqual(message, panel.base.placeholder.node.?);
    try std.testing.expect(message.style().display == null);
}

test "paneCompositePart: retained controls receive size on attach, resize and reveal without presentation" {
    const Probe = struct {
        widths: [3]usize = undefined,
        count: usize = 0,

        fn controls(context: *anyopaque, _: *ui.Node, _: ui.Rect, options: CompositeLayout) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.widths[self.count] = options.content.w.snap();
            self.count += 1;
        }

        fn present(_: *anyopaque, _: *ui.Node, _: CompositeLayout) !bool {
            return true;
        }
    };
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 30, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const PanelPart = @import("../../../browser/parts/panel/panelPart.zig").PanelPart;
    var panel = PanelPart.init(allocator);
    defer panel.deinit();
    try panel.base.create(root);
    panel.base.layout(30, 4, 0, 0);
    const part = &panel.pane;
    try part.addPaneComposite(.{ .id = "first", .name = "First" });
    try part.addPaneComposite(.{ .id = "second", .name = "Second" });
    _ = try part.openPaneComposite("first", false);
    var options = CompositeLayout{ .content = ui.Rect.fromFloats(0, 1, 30, 3), .focused = false, .palette = null };
    part.layoutComposite(&panel.base, options, null);
    var probe = Probe{};
    try part.registerBody("first", .{ .context = &probe, .layout = Probe.present, .layout_controls = Probe.controls });
    try std.testing.expect(try part.layoutActiveComposite(options));
    try std.testing.expectEqual(1, probe.count);
    options.content.w = .fromUsize(20);
    part.layoutComposite(&panel.base, options, null);
    _ = try part.openPaneComposite("second", false);
    options.content.w = .fromUsize(25);
    part.layoutComposite(&panel.base, options, null);
    try std.testing.expectEqual(2, probe.count);
    _ = try part.openPaneComposite("first", false);
    try std.testing.expectEqualSlices(usize, &.{ 30, 20, 25 }, probe.widths[0..probe.count]);
}

test "paneCompositePart: preserve focus across reveals until blur or deregistration" {
    var keys = @import("../../../../platform/contextkey/common/contextkey.zig").ContextKeyService.init(std.testing.allocator);
    defer keys.deinit();
    var part = PaneCompositePart.init(std.testing.allocator, "panel", "panel", .panel);
    defer part.deinit();
    try part.bindContextKeys(keys.interface(), "activePanel", "panelFocus");
    try part.addPaneComposite(.{ .id = "one", .name = "One", .order = 0 });
    try part.addPaneComposite(.{ .id = "two", .name = "Two", .order = 1 });
    _ = try part.openPaneComposite("one", true);
    try std.testing.expect(keys.getValue("panelFocus").boolean);
    try part.setVisible(false);
    try std.testing.expect(!keys.getValue("panelFocus").boolean);
    try std.testing.expectEqualStrings("", keys.getValue("activePanel").string);
    try part.setVisible(true);
    try std.testing.expect(keys.getValue("panelFocus").boolean);
    try std.testing.expect(part.activeCompositeFocused());
    _ = try part.openPaneComposite("two", false);
    try std.testing.expectEqualStrings("two", keys.getValue("activePanel").string);
    try std.testing.expect(!keys.getValue("panelFocus").boolean);
    try std.testing.expect(!part.activeCompositeFocused());
    _ = try part.openPaneComposite("one", false);
    try std.testing.expect(part.activeCompositeFocused());
    part.setFocusTarget(false);
    try std.testing.expect(!part.activeCompositeFocused());
    _ = try part.openPaneComposite("one", true);
    try part.removePaneComposite("one");
    try std.testing.expect(part.focused_id == null);
    try std.testing.expect(!part.activeCompositeFocused());
}

test "paneCompositePart: hideIfEmpty observes active descriptors and disposes with its container" {
    const allocator = std.testing.allocator;
    var part = PaneCompositePart.init(allocator, "panel", "panel", .panel);
    defer part.deinit();
    try part.addPaneComposite(.{ .id = "test", .name = "Test", .order = 0 });
    var model = @import("../../../services/views/common/viewContainerModel.zig").ViewContainerModel.init(allocator, .{ .id = "test", .title = "Test", .icon = "" });
    defer model.deinit();
    var bar = @import("../../../browser/parts/paneCompositeBar.zig").PaneCompositeBar{};
    defer bar.deinit(allocator);
    try bar.onDidRegisterViewContainer(&part, &model);
    try std.testing.expect(!part.bar.findItem("test").?.visible);
    try model.addView(.{ .id = "hidden", .name = "Hidden", .visible = false });
    try std.testing.expect(part.bar.findItem("test").?.visible);
    model.setAvailable("hidden", false);
    try std.testing.expect(!part.bar.findItem("test").?.visible);
    _ = try part.openPaneComposite("test", false);
    try std.testing.expect(part.bar.findItem("test").?.visible);
    try part.hideActivePaneComposite();
    try std.testing.expect(!part.bar.findItem("test").?.visible);
    bar.onDidDeregisterViewContainer("test");
    model.setAvailable("hidden", true);
    try std.testing.expect(!part.bar.findItem("test").?.visible);
}

const builtin = @import("builtin");
const Io = std.Io;
const markers_common = @import("../../../contrib/markers/common/markers.zig");
const PROBLEMS_CONTAINER_ID = @import("../../../contrib/markers/common/markers.zig").Markers.MARKERS_CONTAINER_ID;
const TERMINAL_CONTAINER_ID = "terminal";
const DEBUG_CONTAINER_ID = @import("../../../contrib/debug/browser/debug.contribution.zig").DEBUG_PANEL_ID;
const Repl = @import("../../../contrib/debug/browser/repl.zig").Repl;
const OUTPUT_CONTAINER_ID = @import("../../../services/output/common/output.zig").OUTPUT_VIEW_ID;
const panel_part_mod = @import("../../../browser/parts/panel/panelPart.zig");
const markers_mod = @import("../../../../platform/markers/common/markers.zig");
const TerminalService = @import("../../../contrib/terminal/browser/terminalService.zig").TerminalService;
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const restoreContributions = TestWindow.restoreContributions;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    const dispatchCapturedPointer = TestWindow.dispatchCapturedPointer;
    const launchTestTerminal = native.launchTestTerminal;
    const findPanelTitleRow = native.findPanelTitleRow;
    return struct {
        test "Workbench: panel composite bar hosts Problems beside the Terminal" {
            if (builtin.os.tag == .windows) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "panel.txt", "one\ntwo");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 140, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.language_extensions.enable();
            try std.testing.expect(!workbench.geometry().panelShown());

            const service = &workbench.marker_service;
            const tab = workbench.activeTab() orelse return error.TestExpectedTab;
            var resource = markers_mod.Resource.fromUri(allocator, tab.editor.model.uri()) catch return error.TestUnexpectedResult;
            defer resource.deinit(allocator);
            try service.changeOne("test", resource, &.{
                .{
                    .severity = markers_mod.MarkerSeverity.Warning,
                    .message = "careful",
                    .start_line_number = 1,
                    .start_column = 1,
                    .end_line_number = 1,
                    .end_column = 2,
                },
            }, null);

            // Diagnostics may arrive before ActivityUpdater is restored. Its initial
            // badge must include them even when Problems has never been opened.
            try restoreContributions(workbench);
            try std.testing.expectEqualStrings("✖ 0 ⚠ 1", workbench.activity_service.getContainerBadgeDescription(PROBLEMS_CONTAINER_ID).?);

            // The four built-in panel views have no `when`, so their `hideIfEmpty`
            // containers are active even when the view bodies are empty.
            try std.testing.expect(!workbench.geometry().panelShown());
            for ([_][]const u8{ PROBLEMS_CONTAINER_ID, OUTPUT_CONTAINER_ID, DEBUG_CONTAINER_ID, TERMINAL_CONTAINER_ID }) |id|
                try std.testing.expect(workbench.panel_part.pane.bar.findItemConst(id).?.visible);
            try workbench.showProblems();
            try std.testing.expect(workbench.geometry().panelShown());
            try std.testing.expect(workbench.panel_part.pane.bar.findItemConst(PROBLEMS_CONTAINER_ID).?.visible);

            // Toggling Problems while it owns focus hides the panel; toggling again
            // reveals the same container.
            try std.testing.expect(workbench.views_api.isViewVisible(markers_common.Markers.MARKERS_VIEW_ID));
            try workbench.toggleProblems();
            try std.testing.expect(!workbench.geometry().panelShown());
            try std.testing.expect(!workbench.views_api.isViewVisible(markers_common.Markers.MARKERS_VIEW_ID));
            try workbench.toggleProblems();
            try std.testing.expect(workbench.views_api.isViewVisible(markers_common.Markers.MARKERS_VIEW_ID));
            try std.testing.expect(workbench.geometry().panelShown());
            try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, workbench.geometry().activePanelId());

            // Ctrl-J closes and re-opens the panel with its last active container.
            const ctrl_j = ui.KeyEvent{ .key = .{ .char = 'j' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &ctrl_j));
            try std.testing.expect(!workbench.geometry().panelShown());
            try std.testing.expect(workbench.pane_composite_api.getActivePaneComposite(.panel) == null);
            try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, workbench.pane_composite_api.getLastActivePaneCompositeId(.panel).?);
            try std.testing.expect(dispatchWindowKey(workbench, &ctrl_j));
            try std.testing.expect(workbench.geometry().panelShown());
            try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, workbench.pane_composite_api.getActivePaneComposite(.panel).?.id);

            // Ctrl-Shift-M toggles Problems through the registered keybinding.
            const ctrl_shift_m = ui.KeyEvent{ .key = .{ .char = 'm' }, .mods = .{ .ctrl = true, .shift = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &ctrl_shift_m));
            try std.testing.expect(!workbench.geometry().panelShown());
            try std.testing.expect(dispatchWindowKey(workbench, &ctrl_shift_m));
            try std.testing.expect(workbench.geometry().panelShown());
            try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, workbench.geometry().activePanelId());

            // The Terminal container shares the panel title; upstream order puts
            // Problems (order 0) before Terminal (order 3).
            const terminal_service = try TerminalService.init(allocator, io, .{ .launch = launchTestTerminal });
            try workbench.terminal_controller.attachService(terminal_service);
            workbench.terminal_controller.newTerminal() catch |err| switch (err) {
                error.PtyOpenFailed => return error.SkipZigTest,
                else => return err,
            };
            try std.testing.expectEqualStrings(TERMINAL_CONTAINER_ID, workbench.geometry().activePanelId());
            try std.testing.expect(workbench.terminal_controller.terminalVisible());
            try workbench.commands.execute("workbench.action.previousPanelView");
            try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.geometry().activePanelId());
            try workbench.commands.execute("workbench.action.nextPanelView");
            try std.testing.expectEqualStrings(TERMINAL_CONTAINER_ID, workbench.geometry().activePanelId());

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const problems_index = std.mem.indexOf(u8, out.written(), "PROBLEMS") orelse return error.TestUnexpectedResult;
            const output_index = std.mem.indexOf(u8, out.written(), "OUTPUT") orelse return error.TestUnexpectedResult;
            const debug_index = std.mem.indexOf(u8, out.written(), "DEBUG CONSOLE") orelse return error.TestUnexpectedResult;
            const terminal_index = std.mem.indexOf(u8, out.written(), "TERMINAL") orelse return error.TestUnexpectedResult;
            try std.testing.expect(problems_index < output_index);
            try std.testing.expect(output_index < debug_index);
            try std.testing.expect(debug_index < terminal_index);

            // Clearing the markers keeps the built-in tab: Problems has no `when`.
            try service.changeOne("test", resource, &.{}, null);
            try std.testing.expect(workbench.panel_part.pane.bar.findItemConst(PROBLEMS_CONTAINER_ID).?.visible);
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "TERMINAL") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "PROBLEMS") != null);
        }

        test "Workbench: panel title hosts the four upstream panel tabs" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "four_tabs.txt", "one\ntwo");
            defer allocator.free(path);
            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 140, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            const DebugView = @import("../../../contrib/debug/browser/repl.zig").Repl;
            try std.testing.expect(workbench.views_api.getViewWithId(DebugView) == null);
            try std.testing.expect(try workbench.openPanelContainer(DEBUG_CONTAINER_ID));
            const debug = workbench.views_api.getActiveViewWithId(DebugView).?;
            try std.testing.expect(try workbench.openPanelContainer(OUTPUT_CONTAINER_ID));
            try std.testing.expect(workbench.views_api.getActiveViewWithId(DebugView) == null);
            try std.testing.expectEqual(debug, try workbench.views_api.openView(DebugView, true));
            try std.testing.expect(workbench.geometry().panelShown());
            try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.geometry().activePanelId());
            try std.testing.expectEqual(.panel, workbench.focus);
            try std.testing.expect(workbench.panel_part.hasCompositeFocus(DEBUG_CONTAINER_ID));

            for ([_][]const u8{ PROBLEMS_CONTAINER_ID, OUTPUT_CONTAINER_ID, DEBUG_CONTAINER_ID, TERMINAL_CONTAINER_ID, "refactorPreview" }) |id| {
                const descriptors = try workbench.views_registry.getViews(id, allocator);
                defer allocator.free(descriptors);
                try std.testing.expectEqual(1, descriptors.len);
                const conditional = std.mem.eql(u8, id, "refactorPreview");
                try std.testing.expectEqual(conditional, descriptors[0].when != null);
                try std.testing.expectEqual(!conditional, descriptors[0].can_move);
                try std.testing.expectEqual(!conditional, descriptors[0].can_toggle_visibility);
            }

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const title = try findPanelTitleRow(allocator, workbench);
            defer allocator.free(title);
            const problems_index = std.mem.indexOf(u8, title, "PROBLEMS") orelse return error.TestUnexpectedResult;
            const output_index = std.mem.indexOf(u8, title, "OUTPUT") orelse return error.TestUnexpectedResult;
            const debug_index = std.mem.indexOf(u8, title, "DEBUG CONSOLE") orelse return error.TestUnexpectedResult;
            const terminal_index = std.mem.indexOf(u8, title, "TERMINAL") orelse return error.TestUnexpectedResult;
            try std.testing.expect(problems_index < output_index);
            try std.testing.expect(output_index < debug_index);
            try std.testing.expect(debug_index < terminal_index);

            // The Debug Console view shell shows the upstream no-session placeholder
            // because the read-only REPL input owns focus.
            const content = panel_part_mod.contentRect(workbench.geometry().panelRect());
            const input_row = try workbench.ui_window.grid().rowText(allocator, content.bottom().snap() -| 1);
            defer allocator.free(input_row);
            try std.testing.expect(std.mem.indexOf(u8, input_row, "Please start a debug session to evaluate expressions") != null);

            // Tabs activate on release, like the browser action bar: pressing Output
            // only arms the drag.
            const output_bounds = workbench.panel_part.title_nodes.items[1].node.boundingRect();
            const tab_down = ui.MouseEvent{ .kind = .down, .button = .left, .x = output_bounds.x.snap() + 1, .y = output_bounds.y.snap() };
            try dispatchWindowPointer(workbench, tab_down);
            try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.geometry().activePanelId());
            var tab_up = tab_down;
            tab_up.kind = .up;
            try std.testing.expect(!dispatchCapturedPointer(workbench, &tab_up));
            try dispatchWindowPointer(workbench, tab_up);
            try std.testing.expectEqualStrings(OUTPUT_CONTAINER_ID, workbench.geometry().activePanelId());
            try std.testing.expectEqual(.panel, workbench.focus);
            try std.testing.expect(workbench.panel_part.hasCompositeFocus(OUTPUT_CONTAINER_ID));

            // Moving DOM focus across the action bar does not activate the tab
            // until Enter. Redrawing a hovered label must preserve that focus.
            try renderFrame(workbench, &out.writer);
            _ = workbench.panel_part.title_nodes.items[1].node.focus();
            var right = ui.KeyEvent{ .key = .right };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &right, null));
            try std.testing.expectEqualStrings(OUTPUT_CONTAINER_ID, workbench.geometry().activePanelId());
            const debug_bounds = workbench.panel_part.title_nodes.items[2].node.boundingRect();
            try dispatchWindowPointer(workbench, .{ .kind = .move, .x = debug_bounds.x.snap() + 1, .y = debug_bounds.y.snap() });
            try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.panel_part.hovered_id.?);
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(workbench.panel_part.title_nodes.items[2].node, workbench.ui_window.document().focusedElement().?);
            try dispatchWindowPointer(workbench, .{ .kind = .move, .x = debug_bounds.x.snap() + 1, .y = debug_bounds.y.snap() + 1 });
            try std.testing.expect(workbench.panel_part.hovered_id == null);
            var activate = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &activate, null));
            try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.geometry().activePanelId());
            try std.testing.expectEqual(.panel, workbench.focus);
            try std.testing.expect(workbench.panel_part.hasCompositeFocus(DEBUG_CONTAINER_ID));
            try workbench.commands.execute("workbench.debug.action.toggleRepl");
            try std.testing.expect(!workbench.geometry().panelShown());

            // Return to the Debug Console for the keyboard assertions.
            try workbench.commands.execute("workbench.debug.action.toggleRepl");
            try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.geometry().activePanelId());
            try std.testing.expectEqual(.panel, workbench.focus);
            try std.testing.expect(workbench.panel_part.hasCompositeFocus(DEBUG_CONTAINER_ID));

            // Escape hands focus back to the editor, then the toggle command hides and
            // re-reveals the Debug Console container.
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .escape }));
            try std.testing.expectEqual(.editor, workbench.focus);
            try workbench.commands.execute("workbench.debug.action.toggleRepl");
            try std.testing.expect(!workbench.geometry().panelShown());
            try workbench.commands.execute("workbench.debug.action.toggleRepl");
            try std.testing.expect(workbench.geometry().panelShown());
            try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, workbench.geometry().activePanelId());
            try std.testing.expectEqual(.panel, workbench.focus);
            try std.testing.expect(workbench.panel_part.hasCompositeFocus(DEBUG_CONTAINER_ID));

            // Ctrl-Shift-Y is the upstream Debug Console binding.
            const ctrl_y = ui.KeyEvent{ .key = .{ .char = 'y' }, .mods = .{ .ctrl = true, .shift = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &ctrl_y));
            try std.testing.expect(!workbench.geometry().panelShown());
            try std.testing.expect(dispatchWindowKey(workbench, &ctrl_y));
            try std.testing.expect(workbench.geometry().panelShown());
        }

        test "Workbench: panel tabs reorder by drag and persist" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "drag_tabs.txt", "one");
            defer allocator.free(path);
            const profile_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/profile.vscdb", .{tmp.sub_path});
            defer allocator.free(profile_path);
            const options: window_fixture.WorkbenchOptions = .{ .profile_storage_path = profile_path };

            {
                const window = try TestWindow.initWithOptions(allocator, io, &.{path}, 140, 20, options, null);
                defer window.deinit();
                const wb = window.workbench;
                try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
                var out: std.Io.Writer.Allocating = .init(allocator);
                defer out.deinit();
                try renderFrame(wb, &out.writer);

                try std.testing.expectEqualStrings("workbench.panel.markers", wb.panel_part.title_nodes.items[0].id);
                try std.testing.expectEqualStrings("terminal", wb.panel_part.title_nodes.items[3].id);
                const first = wb.panel_part.title_nodes.items[0].node.boundingRect();
                const last = wb.panel_part.title_nodes.items[3].node.boundingRect();
                const direct = wb.panel_part.dragTargetAt(wb.geometry().panelRect(), "workbench.panel.markers", last.x.snap() + 1, last.y.snap()) orelse return error.TestExpectedDragTarget;
                try std.testing.expectEqualStrings("terminal", direct.id);
                var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = first.x.snap() + 1, .y = first.y.snap() };
                wb.panel_part.pressTitleTab("workbench.panel.markers", &down);
                var moved = ui.MouseEvent{ .kind = .move, .button = .left, .x = down.x + 3, .y = down.y };
                try std.testing.expect(dispatchCapturedPointer(wb, &moved));
                try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .escape }));
                try std.testing.expect(!wb.panel_part.dragActive());
                try std.testing.expect(wb.window_events.pointer_capture == null);
                wb.panel_part.pressTitleTab("workbench.panel.markers", &down);
                try std.testing.expect(dispatchCapturedPointer(wb, &moved));
                moved.x = last.x.snap() + 1;
                try std.testing.expect(dispatchCapturedPointer(wb, &moved));
                try std.testing.expectEqualStrings("terminal", wb.panel_part.drag_target.?.id);
                var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = moved.x, .y = moved.y };
                try std.testing.expect(dispatchCapturedPointer(wb, &up));

                // Dragging Problems before Terminal leaves Output/Debug Console first.
                try std.testing.expectEqualStrings(OUTPUT_CONTAINER_ID, wb.panel_part.pane.bar.items.items[0].id);
                try std.testing.expectEqualStrings(DEBUG_CONTAINER_ID, wb.panel_part.pane.bar.items.items[1].id);
                try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, wb.panel_part.pane.bar.items.items[2].id);
                try std.testing.expectEqualStrings(TERMINAL_CONTAINER_ID, wb.panel_part.pane.bar.items.items[3].id);
                try std.testing.expect(wb.core.storage_api.get(panel_part_mod.pinned_containers_key, .profile, null) != null);
                try wb.core.storage_api.flush(.shutdown);
            }

            // A fresh window restores the pinned order from profile storage.
            {
                const window = try TestWindow.initWithOptions(allocator, io, &.{path}, 140, 20, options, null);
                defer window.deinit();
                const wb = window.workbench;
                try std.testing.expect(try wb.openPanelContainer(PROBLEMS_CONTAINER_ID));
                var out: std.Io.Writer.Allocating = .init(allocator);
                defer out.deinit();
                try renderFrame(wb, &out.writer);
                const title = try findPanelTitleRow(allocator, wb);
                defer allocator.free(title);
                const output_index = std.mem.indexOf(u8, title, "OUTPUT") orelse return error.TestUnexpectedResult;
                const debug_index = std.mem.indexOf(u8, title, "DEBUG CONSOLE") orelse return error.TestUnexpectedResult;
                const problems_index = std.mem.indexOf(u8, title, "PROBLEMS") orelse return error.TestUnexpectedResult;
                const terminal_index = std.mem.indexOf(u8, title, "TERMINAL") orelse return error.TestUnexpectedResult;
                try std.testing.expect(output_index < debug_index);
                try std.testing.expect(debug_index < problems_index);
                try std.testing.expect(problems_index < terminal_index);
            }
        }
    };
}
