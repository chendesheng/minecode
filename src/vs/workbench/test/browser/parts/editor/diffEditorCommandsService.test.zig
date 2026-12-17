// Mounted integration coverage for src/vs/workbench/test/browser/parts/editor/diffEditorCommandsService.test.ts.

const expectLine = window_fixture.expectLine;
const Editor = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const std = @import("std");
const RegisteredFind = @import("../../../../../editor/contrib/find/browser/findController.zig").FindController;
const Io = std.Io;
const ui = @import("ui");
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../workbenchTestServices.zig");

/// Exercise the installed commands and real group lifecycle through the desktop test window.
const ITextModel = @import("../../../../../editor/common/model.zig").ITextModel;
const Allocator = std.mem.Allocator;
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const languages = @import("../../../../../editor/common/languages.zig");
const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;
const Position = @import("../../../../../editor/common/core/position.zig").Position;
pub fn MountedTests(comptime Host: type, comptime createView: anytype, comptime native: type, comptime git_fixture: type) type {
    const TestWindow = window_fixture.TestWindow(Host.TerminalWorkbench, createView);
    const renderFrame = Host.renderFrame;
    const cursorCell = Host.cursorCell;
    const frameText = native.frameText;
    const waitForContributions = TestWindow.waitForContributions;
    const restoreContributions = TestWindow.restoreContributions;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const pumpDiffForTests = git_fixture.pumpDiffForTests;
    const finishConfigurationUpdates = native.finishConfigurationUpdates;
    const dispatchDomPointer = TestWindow.dispatchDomPointer;
    const chooseContextMenuItem = TestWindow.chooseContextMenuItem;
    return struct {
        test "Diff editor commands: each find overlay owns a real view zone on its model" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "find_diff.txt", "before\nline 2\nline 3\nline 4\nline 5\n");
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{}, 120, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "before\nline 2\nline 3\nline 4\nline 5\n", "after\nline 2\nline 3\nline 4\nline 5\n", "Original", "Modified");
            const tab = wb.activeTab().?;
            const widget = tab.diff.?.widget;
            const original_model = widget.originalModel();
            const modified_model = widget.modifiedModel();
            try tab.ensureControllers();
            const modified = tab.editor.getContribution(RegisteredFind).?.widget();
            const original = tab.diff.?.widget.original_editor.getContribution(RegisteredFind).?.widget();
            widget.setFocus(.modified);
            try wb.commands.execute("actions.find");
            try std.testing.expect(modified.view_zone_id != null);
            try std.testing.expect(original.view_zone_id == null);
            try std.testing.expectEqual(@as(usize, 0), widget.modified_editor.top_inset_rows);
            widget.setFocus(.original);
            try wb.commands.execute("actions.find");
            try std.testing.expect(original.view_zone_id != null);
            try std.testing.expect(modified.view_zone_id != null);
            try std.testing.expectEqual(@as(usize, 0), widget.original_editor.top_inset_rows);
            modified.close();
            try std.testing.expect(modified.view_zone_id == null);
            try std.testing.expect(original.view_zone_id != null);
            try std.testing.expectEqual(original_model, widget.originalModel());
            try std.testing.expectEqual(modified_model, widget.modifiedModel());
        }

        test "Diff editor commands: cursor revert requires modified text focus" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = try seedFile(a, io, &tmp, "a.txt", "disk");
            defer a.free(first);
            const window = try TestWindow.init(a, io, &.{first}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            const original = wb.activeTab().?.editor;
            try original.insertText("edited ");
            try wb.commands.execute("workbench.files.action.compareWithSaved");
            try pumpDiffForTests(wb);
            const widget = wb.activeTab().?.diff.?.widget;
            try std.testing.expect(!widget.modified_editor.isReadOnly());
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            try wb.commands.execute("editor.action.accessibleDiffViewer.next");
            try renderFrame(wb, &out.writer);
            try std.testing.expect(widget.accessible_viewer.visible());
            try std.testing.expect(!widget.modified_view.isFocused());
            try wb.commands.execute("diffEditor.revert");
            try expectLine(original.model, 1, "edited disk");
        }

        test "Diff editor commands: collapse toggle follows the workspace setting" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "file.txt", "one\ntwo\n");
            defer a.free(path);
            const settings = try seedFile(a, io, &tmp, "settings.json", "{}");
            defer a.free(settings);
            try tmp.dir.createDirPath(io, ".minecode");
            try tmp.dir.writeFile(io, .{ .sub_path = ".minecode/settings.json", .data = "{\"diffEditor.hideUnchangedRegions.enabled\":true}" });
            const window = try TestWindow.init(a, io, &.{}, 100, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            try wb.setWorkspaceFolders(&.{std.fs.path.dirname(path).?});
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one\ntwo\n", "ONE\ntwo\nthree\n", "commit-a", "commit-b");
            const widget = wb.activeTab().?.diff.?.widget;
            try std.testing.expect(widget.currentOptions().hide_unchanged_regions);
            try wb.commands.execute("diffEditor.toggleCollapseUnchangedRegions");
            try finishConfigurationUpdates(wb);
            try std.testing.expect(!widget.currentOptions().hide_unchanged_regions);
            const user = try tmp.dir.readFileAlloc(io, "settings.json", a, .limited(1024));
            defer a.free(user);
            try std.testing.expectEqualStrings("{}", user);
        }

        test "Diff editor commands resolve the active snapshot pane through their service" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "file.txt", "one\ntwo\n");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{}, 100, 20);
            defer window.deinit();
            const wb = window.workbench;
            const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
            defer allocator.free(settings);
            try wb.setUserSettingsPaths(&.{settings});

            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one\ntwo\n", "ONE\ntwo\nthree\n", "commit-a", "commit-b");
            const tab = wb.activeTab().?;
            const widget = tab.diff.?.widget;
            const count = widget.changeCount();
            try std.testing.expect(count > 0);
            const original_index = widget.current_change orelse count - 1;
            try wb.commands.execute("workbench.action.compareEditor.nextChange");
            try std.testing.expectEqual((original_index + 1) % count, widget.current_change.?);
            try wb.commands.execute("workbench.action.compareEditor.previousChange");
            try std.testing.expectEqual(original_index, widget.current_change.?);
            const next_f5: ui.KeyEvent = .{ .key = .f5, .mods = .{ .alt = true } };
            const previous_f5: ui.KeyEvent = .{ .key = .f5, .mods = .{ .alt = true, .shift = true } };
            try std.testing.expect(dispatchWindowKey(wb, &next_f5));
            try std.testing.expectEqual((original_index + 1) % count, widget.current_change.?);
            try std.testing.expect(dispatchWindowKey(wb, &previous_f5));
            try std.testing.expectEqual(original_index, widget.current_change.?);
            const original = widget.original_editor;
            try std.testing.expect(!widget.inlineMode());
            try wb.commands.execute("workbench.action.compareEditor.swapSides");
            try std.testing.expectEqual(original, widget.modified_editor);
            // Commit labels cannot be re-resolved as Git refs; refresh is a no-op.
            try wb.commands.execute("workbench.action.compareEditor.refreshDiff");
            try std.testing.expectEqual(tab, wb.activeTab().?);
            try wb.commands.execute("workbench.action.compareEditor.focusSecondarySide");
            try std.testing.expectEqual(widget.original_editor, widget.focusedEditor());
            // Generic delegated position/selection/reveal APIs remain on modified
            // even while editor contributions correctly target the focused original.
            const delegated = widget.interface().getModifiedEditor().?;
            try std.testing.expectEqual(widget.modified_editor.interface(), delegated);
            try std.testing.expectEqual(delegated, tab.codeEditorControl().?.interface());
            try delegated.setPosition(.{ .lineNumber = 2, .column = 1 });
            try std.testing.expectEqual(@as(usize, 2), delegated.getSelection().positionLineNumber);
            try std.testing.expectEqual(widget.original_editor, widget.focusedEditor());
            // Each inner editor owns its own find controller, including on read-only snapshots.
            var find_key = ui.KeyEvent{ .key = .{ .char = 'f' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(wb, &find_key));
            try std.testing.expect(tab.diff.?.widget.original_editor.getContribution(RegisteredFind).?.isOpen());
            try std.testing.expect(!tab.editor.getContribution(RegisteredFind).?.isOpen());
            try tab.diff.?.widget.original_editor.getContribution(RegisteredFind).?.startReplace();
            try std.testing.expect(!tab.diff.?.widget.original_editor.getContribution(RegisteredFind).?.state.is_replace_revealed);
            try wb.commands.execute("workbench.action.compareEditor.focusOtherSide");
            try std.testing.expectEqual(widget.modified_editor, widget.focusedEditor());
            find_key = .{ .key = .{ .char = 'f' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(wb, &find_key));
            try std.testing.expect(tab.editor.getContribution(RegisteredFind).?.isOpen());
            try wb.commands.execute("diffEditor.setViewMode.inline");
            try finishConfigurationUpdates(wb);
            try std.testing.expect(tab.diff.?.widget.inlineMode());
            try wb.commands.execute("diffEditor.setViewMode.sideBySide");
            try finishConfigurationUpdates(wb);
            try std.testing.expect(tab.diff.?.widget.sideBySide());
            try wb.commands.execute("toggle.diff.ignoreTrimWhitespace");
            try finishConfigurationUpdates(wb);
            try std.testing.expect(!tab.diff.?.widget.currentOptions().ignore_trim_whitespace);
            const current = tab.diff.?.widget;
            const diff_commands = @import("../../../../../editor/browser/widget/diffEditor/commands.zig");
            const command_argument = @import("../../../../../platform/commands/common/commands.zig").CommandArgument;
            var destination: ?@import("../../../../../editor/common/core/range.zig").Range = null;
            const dry_run = diff_commands.SwitchSideArguments{ .dry_run = true, .destination_selection = &destination };
            try std.testing.expect(try wb.commands.platform.executeWithArgument("diffEditor.switchSide", command_argument.from(diff_commands.SwitchSideArguments, &dry_run)));
            try std.testing.expectEqual(current.mapToOtherSide(), destination.?);
            try std.testing.expectEqual(current.modified_editor, current.focusedEditor());
            try wb.commands.execute("diffEditor.switchSide");
            try std.testing.expectEqual(current.original_editor, current.focusedEditor());
            var next_review: ui.KeyEvent = .{ .key = .f7 };
            try std.testing.expect(dispatchWindowKey(wb, &next_review));
            try std.testing.expect(current.accessible_viewer.visible());
            var review_down: ui.KeyEvent = .{ .key = .down };
            try std.testing.expect(tab.handleDiffKey(&review_down));
            try std.testing.expect(current.accessible_viewer.model.?.current_element_index > 0);
            var review_close: ui.KeyEvent = .{ .key = .escape };
            try std.testing.expect(tab.handleDiffKey(&review_close));
            try std.testing.expect(!current.accessible_viewer.visible());
            try wb.commands.execute("editor.action.diffReview.next");
            try std.testing.expect(current.accessible_viewer.visible());
            try wb.commands.execute("editor.action.diffReview.prev");
            try std.testing.expect(current.accessible_viewer.visible());
            try std.testing.expect(tab.handleDiffKey(&review_close));
            try std.testing.expect(!current.accessible_viewer.visible());
            try wb.commands.execute("diffEditor.toggleCollapseUnchangedRegions");
            try std.testing.expect(tab.diff.?.widget.currentOptions().hide_unchanged_regions);
            try wb.commands.execute("diffEditor.showAllUnchangedRegions");
            try wb.commands.execute("diffEditor.collapseAllUnchangedRegions");

            // Open the focused revision as its own read-only editor over the very
            // same document, using the upstream Ctrl+K, Shift+O chord.
            current.setFocus(.original);
            const original_model = current.originalModel();
            const original_input = tab.diff.?.original_input.interface();
            const chord: ui.KeyEvent = .{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } };
            const open: ui.KeyEvent = .{ .key = .{ .char = 'o' }, .mods = .{ .shift = true } };
            try std.testing.expect(dispatchWindowKey(wb, &chord));
            try std.testing.expect(dispatchWindowKey(wb, &open));
            const resource_tab = wb.activeTab().?;
            try std.testing.expect(!resource_tab.isDiff());
            try std.testing.expect(resource_tab.text_resource_input != null);
            try std.testing.expectEqual(original_input, resource_tab.input);
            try std.testing.expectEqual(original_model, resource_tab.editor.model);
            try std.testing.expect(resource_tab.editor.isReadOnly());
            _ = try wb.closeActive();
            try std.testing.expectEqual(tab, wb.activeTab().?);
            current.setFocus(.modified);
            try wb.commands.execute("workbench.action.compareEditor.openSide");
            try std.testing.expectEqual(current.modifiedModel(), wb.activeTab().?.editor.model);
            try std.testing.expect(wb.activeTab().?.editor.isReadOnly());
        }

        test "Diff editor commands: whitespace hint and timeout prompt use effective configuration" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "whitespace.txt", "a\n");
            defer a.free(path);
            const settings = try seedFile(a, io, &tmp, "settings.json", "{}");
            defer a.free(settings);
            const window = try TestWindow.init(a, io, &.{}, 120, 28);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "a \n", "a\n", "Original", "Modified");
            const tab = wb.activeTab().?;
            const widget = tab.diff.?.widget;
            try std.testing.expectEqual(@as(usize, 2), widget.contributions.items.len);
            try std.testing.expect(!widget.state().?.identical);
            try std.testing.expectEqual(@as(usize, 0), widget.changeCount());
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            const rendered = try frameText(a, wb.ui_window.grid());
            defer a.free(rendered);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "Show Whitespace Differences") != null);
            const entries = widget.modified_view.terminal_view_host.viewRef().overlayWidgets().entries.items;
            const hint = for (entries) |entry| {
                if (entry.node.firstChild().?.getAttribute("aria-label")) |label| if (std.mem.eql(u8, label, "Show Whitespace Differences")) break entry;
            } else return error.WhitespaceHintMissing;
            var click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = widget.paneWidths().modifiedLeft() + hint.left + 1, .y = hint.top };
            _ = try tab.handleDiffMouse(&click);
            try finishConfigurationUpdates(wb);
            try std.testing.expect(!widget.currentOptions().ignore_trim_whitespace);
            try std.testing.expect(!wb.configuration.?.getBool("diffEditor.ignoreTrimWhitespace", true));
            for (0..5000) |_| {
                if (widget.view_model.isDiffUpToDate()) break;
                const time = @import("../../../../../base/common/timeCompat.zig");
                _ = wb.window_events.dispatch(time.milliTimestamp(std.testing.io));
                time.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(widget.view_model.isDiffUpToDate());
            try std.testing.expect(widget.changeCount() > 0);
            try renderFrame(wb, &frame.writer);
            const after = try frameText(a, wb.ui_window.grid());
            defer a.free(after);
            try std.testing.expect(std.mem.indexOf(u8, after, "Show Whitespace Differences") == null);

            try wb.setUserConfigurationValue("diffEditor.maxComputationTime", .{ .integer = 7 });
            try widget.view_model.applyComputedDiff(.{ .identical = false, .quitEarly = true, .changes = &.{}, .moves = &.{} });
            const notification_item = for (wb.notification_service.model.notifications.items) |item| {
                if (item.actions.primary.len != 0 and std.mem.eql(u8, item.actions.primary[0].label(), "Remove Limit")) break item;
            } else return error.DiffTimeoutPromptMissing;
            try std.testing.expectEqual(@import("../../../../../base/common/severity.zig").Severity.Warning, notification_item.severity);
            const action = notification_item.actions.primary[0];
            try action.run(action.context, null);
            try finishConfigurationUpdates(wb);
            try std.testing.expectEqual(@as(i64, 0), widget.currentOptions().max_computation_time_ms);
            try std.testing.expectEqual(@as(i64, 0), wb.configuration.?.getValue("diffEditor.maxComputationTime", .{}).?.integer);
        }

        test "Diff editor commands: retained title menu exposes navigation, toggles and view modes" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "title.txt", "a\nb\n");
            defer allocator.free(path);
            const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
            defer allocator.free(settings);
            const window = try TestWindow.init(allocator, io, &.{}, 100, 25);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "old\na\nb\nc\nd\ne\nf\ng\nlast", "new\na\nb\nc\nd\ne\nf\ng\nLAST", "old", "new");
            const pane = wb.activePane().?;
            const widget = pane.activeTab().?.diff.?.widget;
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(usize, 6), pane.toolbar_hits.items.len);
            try std.testing.expectEqualStrings("workbench.action.compareEditor.previousChange", pane.toolbar_hits.items[0].id);
            try std.testing.expectEqualStrings("workbench.action.compareEditor.nextChange", pane.toolbar_hits.items[1].id);
            try std.testing.expect(pane.toolbar_hits.items[1].enabled);
            const before = widget.current_change.?;
            var click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = pane.toolbar_hits.items[1].start + 1, .y = pane.rect.y.snap() };
            try std.testing.expect(dispatchDomPointer(wb, &click));
            try std.testing.expect(widget.current_change.? != before);
            try std.testing.expectEqualStrings("toggle.diff.ignoreTrimWhitespace", pane.toolbar_hits.items[3].id);
            click.x = pane.toolbar_hits.items[3].start + 1;
            try std.testing.expect(dispatchDomPointer(wb, &click));
            try finishConfigurationUpdates(wb);
            try std.testing.expect(!widget.currentOptions().ignore_trim_whitespace);
            try renderFrame(wb, &frame.writer);
            const overflow = pane.toolbar_hits.items[pane.toolbar_hits.items.len - 1];
            try std.testing.expectEqualStrings("editorTitle.overflow", overflow.id);
            click.x = overflow.start + 1;
            try std.testing.expect(dispatchDomPointer(wb, &click));
            const menu = wb.context_menu_service.current.?.popup.?;
            try std.testing.expectEqualStrings("Diff View", menu.items[0].label);
            const modes = menu.items[0].submenu;
            try std.testing.expectEqual(@as(usize, 3), modes.len);
            try std.testing.expectEqualStrings("Inline", modes[0].label);
            try std.testing.expectEqualStrings("Side by Side", modes[1].label);
            try std.testing.expectEqualStrings("Automatic (Currently Side by Side)", modes[2].label);
            try std.testing.expect(modes[2].checked);
            try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .home }));
            try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .right }));
            try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .enter }));
            try finishConfigurationUpdates(wb);
            try std.testing.expect(widget.inlineMode());

            // Both upstream secondary title actions are registered and use the
            // active diff's context, not a global menu switch.
            try renderFrame(wb, &frame.writer);
            click.x = pane.toolbar_hits.items[pane.toolbar_hits.items.len - 1].start + 1;
            try std.testing.expect(dispatchDomPointer(wb, &click));
            try chooseContextMenuItem(wb, "Show Moved Code Blocks");
            try std.testing.expect(widget.currentOptions().show_moves);
            try renderFrame(wb, &frame.writer);
            click.x = pane.toolbar_hits.items[pane.toolbar_hits.items.len - 1].start + 1;
            try std.testing.expect(dispatchDomPointer(wb, &click));
            const toggled_menu = wb.context_menu_service.current.?.popup.?;
            var checked = false;
            for (toggled_menu.items) |item| {
                if (std.mem.eql(u8, item.label, "Show Moved Code Blocks")) checked = item.checked;
            }
            try std.testing.expect(checked);
            try chooseContextMenuItem(wb, "Open Accessible Diff Viewer");
            try std.testing.expect(widget.accessible_viewer.visible());
            try renderFrame(wb, &frame.writer);
            click.x = pane.toolbar_hits.items[pane.toolbar_hits.items.len - 1].start + 1;
            try std.testing.expect(dispatchDomPointer(wb, &click));
            for (wb.context_menu_service.current.?.popup.?.items) |item| {
                try std.testing.expect(!std.mem.eql(u8, item.label, "Open Accessible Diff Viewer"));
            }
            try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .escape }));
            var close_review: ui.KeyEvent = .{ .key = .escape };
            try std.testing.expect(pane.activeTab().?.handleDiffKey(&close_review));

            // The inactive group's menu continues to use its own diff context.
            try wb.commands.execute("workbench.action.newGroupRight");
            try wb.openPath(path);
            const file_pane = wb.activePane().?;
            try std.testing.expect(file_pane != pane);
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(usize, 0), file_pane.toolbar_hits.items.len);
            try std.testing.expect(pane.toolbar_hits.items.len > 0);
            click.x = pane.toolbar_hits.items[0].start + 1;
            try std.testing.expect(dispatchDomPointer(wb, &click));
            try std.testing.expectEqual(pane, wb.activePane().?);
        }

        test "Diff editor commands: legacy collapse configuration migrates at Eventually and updates the mounted diff" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "file.txt", "one\ntwo\nthree\n");
            defer a.free(path);
            const settings = try seedFile(a, io, &tmp, "settings.json", "{\n// retain this comment\n\"diffEditor.experimental.collapseUnchangedRegions\": true,\n}");
            defer a.free(settings);
            const window = try TestWindow.init(a, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one\ntwo\nthree\n", "ONE\ntwo\nthree\n", "left", "right");
            const widget = wb.activeTab().?.diff.?.widget;
            try std.testing.expect(!widget.currentOptions().hide_unchanged_regions);
            try std.testing.expect(wb.configuration.?.getBool("diffEditor.experimental.collapseUnchangedRegions", false));
            try restoreContributions(wb);
            try wb.lifecycle.setPhase(.Eventually);
            try waitForContributions(wb);
            try std.testing.expect(wb.configuration_migrations.started);
            try std.testing.expect(widget.currentOptions().hide_unchanged_regions);
            try std.testing.expect(wb.configuration.?.getValue("diffEditor.experimental.collapseUnchangedRegions", .{}) == null);
            const saved = try tmp.dir.readFileAlloc(io, "settings.json", a, .limited(1024));
            defer a.free(saved);
            try std.testing.expect(std.mem.indexOf(u8, saved, "// retain this comment") != null);
            try std.testing.expect(std.mem.indexOf(u8, saved, "diffEditor.hideUnchangedRegions.enabled") != null);
        }

        test "Diff editor commands: registered accessibility help presents read-only navigation and restores the diff focus" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "file.txt", "one\ntwo\nthree\n");
            defer a.free(path);
            const settings = try seedFile(a, io, &tmp, "settings.json", "{}");
            defer a.free(settings);
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "one\ntwo\nthree\n", "ONE\ntwo\nthree\n", "left", "right");
            const widget = wb.activeTab().?.diff.?.widget;
            widget.setFocus(.original);
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            try std.testing.expect(widget.currentOptions().accessibility_verbose);
            const native_view = @import("../../../../../editor/standalone/browser/terminalEditorView.zig").View;
            const original_label = native_view.nativeView(widget.original_view).root_node.?.getAttribute("aria-label").?;
            const modified_label = native_view.nativeView(widget.modified_view).root_node.?.getAttribute("aria-label").?;
            try std.testing.expect(std.mem.indexOf(u8, original_label, "open the accessibility help") != null);
            try std.testing.expectEqualStrings(original_label, modified_label);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .f1, .mods = .{ .alt = true } }));
            try std.testing.expect(wb.accessible_view.visible());
            const service = &wb.accessible_view;
            try std.testing.expectEqual(.DiffEditor, service.current.?.provider.id);
            try std.testing.expect(service.current.?.editor.isReadOnly());
            var content = try service.current.?.editor.model.getValue(null, false);
            defer content.deinit();
            try std.testing.expect(std.mem.indexOf(u8, content.items, "You are in a diff editor.") != null);
            try std.testing.expect(std.mem.indexOf(u8, content.items, "F7") != null);
            try std.testing.expect(std.mem.indexOf(u8, content.items, "<keybinding:") == null);
            try std.testing.expect(std.mem.indexOf(u8, content.items, "Disable accessibility verbosity") != null);
            try renderFrame(wb, &frame.writer);
            const title = service.current.?.caption.?.firstChild().?.retain();
            defer title.release();
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(title, service.current.?.caption.?.firstChild().?);
            const help_root = native_view.nativeView(service.current.?.view).root_node.?;
            try std.testing.expectEqual(help_root, wb.ui_window.document().focusedElement().?);
            try std.testing.expectEqual(help_root, wb.ui_window.document().text_cursor.?.owner);
            try std.testing.expectEqual(help_root.boundingRect().y.snap(), cursorCell(wb).?.row);
            const painted = try frameText(a, wb.ui_window.grid());
            defer a.free(painted);
            try std.testing.expect(std.mem.indexOf(u8, painted, "Accessibility Help") != null);
            try std.testing.expect(std.mem.indexOf(u8, painted, "You are in a diff editor.") != null);
            const keys = &wb.context_keys;
            try std.testing.expect(keys.getValue("accessibilityHelpIsShown").boolean);
            try std.testing.expect(!keys.getValue("editorTextFocus").boolean);
            var select: ui.KeyEvent = .{ .key = .{ .char = 'a' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &select, null));
            var copy: ui.KeyEvent = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &copy, null));
            try std.testing.expectEqualStrings(content.items, wb.clipboard_service.text.?);
            var verbosity: ui.KeyEvent = .{ .key = .f6, .mods = .{ .alt = true } };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &verbosity, null));
            try finishConfigurationUpdates(wb);
            try std.testing.expect(!wb.configuration.?.getBool("accessibility.verbosity.diffEditor", true));
            try std.testing.expect(!widget.currentOptions().accessibility_verbose);
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqualStrings("Editor content", native_view.nativeView(widget.modified_view).root_node.?.getAttribute("aria-label").?);
            try std.testing.expect(!keys.getValue("accessibleViewVerbosityEnabled").boolean);
            var shorter = try service.current.?.editor.model.getValue(null, false);
            defer shorter.deinit();
            try std.testing.expect(std.mem.indexOf(u8, shorter.items, "Disable accessibility verbosity") == null);
            var escape: ui.KeyEvent = .{ .key = .escape };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &escape, null));
            try std.testing.expect(!service.visible());
            try std.testing.expect(!keys.getValue("accessibilityHelpIsShown").boolean);
            try std.testing.expectEqual(.modified, widget.focused);
            try wb.commands.execute("editor.action.accessibilityHelp");
            try renderFrame(wb, &frame.writer);
            const bounds = service.current.?.bounds;
            var body = ui.MouseEvent{ .kind = .down, .button = .left, .x = bounds.x.snap() + 2, .y = bounds.y.snap() + 1 };
            try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &body));
            try std.testing.expect(service.visible());
            try std.testing.expectEqual(3, service.current.?.editor.modelSelection().startColumn);
            var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = body.x, .y = body.y };
            try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &up));
            var close = ui.MouseEvent{ .kind = .down, .button = .left, .x = bounds.right().snap() - 1, .y = bounds.y.snap() };
            try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &close));
            try std.testing.expect(!service.visible());
            try wb.commands.execute("editor.action.accessibilityHelp");
            try renderFrame(wb, &frame.writer);
            var outside = ui.MouseEvent{ .kind = .down, .button = .left, .x = 0, .y = 0 };
            try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &outside));
            try std.testing.expect(!service.visible());
            try std.testing.expectEqual(.modified, widget.focused);
            try wb.commands.execute("editor.action.accessibilityHelp");
            try std.testing.expect(service.visible());
            try wb.openPath(path);
            try std.testing.expect(!service.visible());
        }

        test "Diff editor commands: CodeLens action uses the active provider context and command picker" {
            const a = std.testing.allocator;
            const io = std.testing.io;

            const Provider = struct {
                runs: usize = 0,
                refresh: bool = false,
                changed: @import("../../../../../base/common/event.zig").Emitter(void),
                pending: ?struct { value: languages.CodeLens, callback: languages.CodeLensResolveCallback } = null,
                fn provide(context: *anyopaque, arena: Allocator, model: ITextModel, _: CancellationToken) !?languages.CodeLensList {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    const line1 = try model.getLineContent(1);
                    defer line1.deinit();
                    return .{ .lenses = try arena.dupe(languages.CodeLens, &.{.{ .range = Range.init(1, 1, 1, 1), .command = if (self.refresh and std.mem.eql(u8, line1.items, "new")) null else .{ .id = "test.runLens", .title = "Run lens" } }}) };
                }
                fn requestResolve(context: *anyopaque, _: Allocator, _: ITextModel, symbol: languages.CodeLens, callback: languages.CodeLensResolveCallback) !?@import("../../../../../base/common/lifecycle.zig").IDisposable {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.pending = .{ .value = symbol, .callback = callback };
                    return .{ .context = self, .disposeFn = cancelResolve };
                }
                fn cancelResolve(context: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.pending = null;
                }
                fn run(context: *anyopaque) !void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.runs += 1;
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "lens.txt", "old");
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{}, 100, 12);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "old", "new", "Original", "Modified");
            const tab = wb.activeTab().?;
            const widget = tab.diff.?.widget;
            const Lens = @import("../../../../../editor/contrib/codelens/browser/codelensController.zig").CodeLensContribution;
            try std.testing.expect(widget.original_editor.getInstantiatedContribution(Lens) == null);
            try std.testing.expect(widget.modified_editor.getInstantiatedContribution(Lens) == null);
            var options = widget.currentOptions();
            options.diff_code_lens = true;
            _ = try widget.updateOptions(options);
            var provider: Provider = .{ .changed = .init(a) };
            defer provider.changed.deinit();
            try wb.commands.registerCommand(.{ .id = "test.runLens", .context = &provider, .run = Provider.run }, .{ .id = "test.runLens", .title = "Run lens" }, .{ .show_in_palette = false });
            defer wb.commands.unregister("test.runLens");
            const registration = try wb.language_extensions.features.?.code_lens_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_code_lenses = Provider.provide, .on_did_change = &provider.changed, .request_resolve_code_lens = Provider.requestResolve });
            var registered = true;
            defer if (registered) registration.dispose();
            for (0..24) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
            try std.testing.expect(tab.editor.getInstantiatedContribution(Lens).?.enabled);
            try std.testing.expect(widget.original_editor.getInstantiatedContribution(Lens) != null);
            try std.testing.expect(widget.modified_editor.getInstantiatedContribution(Lens).?.editor == tab.editor);
            try std.testing.expect(tab.editor.has_code_lens_provider);
            const source = wb.commands.source();
            const picks = try source.get_picks(source.context, a);
            defer a.free(picks);
            for (picks) |pick| {
                if (std.mem.eql(u8, pick.command_id, "codelens.showLensesInCurrentLine")) break;
            } else return error.CodeLensCommandMissing;
            try wb.commands.execute("codelens.showLensesInCurrentLine");
            for (0..12) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
            try std.testing.expect(wb.quick_access.isPickOpen());
            const picker = wb.quick_access.inputService().pickerRef();
            try std.testing.expectEqualStrings("Run lens", picker.activeItem().?.label);
            // The provider refreshes while the quick picker still contains the
            // original resolved command. Its replacement hasn't resolved yet.
            const controller = tab.editor.getInstantiatedContribution(Lens).?;
            const picked_model = controller.model.?;
            provider.refresh = true;
            try provider.changed.fire({});
            for (0..24) |_| {
                _ = wb.window_events.dispatch(std.math.maxInt(i64));
                if (provider.pending != null and controller.model != picked_model) break;
            }
            try std.testing.expect(controller.model != picked_model);
            try std.testing.expect(provider.pending != null);
            try std.testing.expect(controller.model.?.lenses.items[0].symbol.command == null);
            try std.testing.expect(wb.quick_access.isPickOpen());
            picker.accept();
            try std.testing.expectEqual(1, provider.runs);
            const pending = provider.pending.?;
            provider.pending = null;
            var resolved = pending.value;
            resolved.command = .{ .id = "test.runLens", .title = "Run lens" };
            pending.callback.complete(pending.callback.context, resolved);
            registration.dispose();
            registered = false;
            try std.testing.expect(!tab.editor.has_code_lens_provider);
            const cached = tab.editor.getInstantiatedContribution(Lens).?;
            try std.testing.expectEqual(@as(usize, 1), cached.widgets.items.len);
            const expiry = cached.cache_expiry.at orelse return error.TestExpectedCodeLensExpiry;
            for (0..128) |_| {
                if (wb.window_events.nextTimeout(expiry - 1, 1) != 0) break;
                _ = wb.window_events.dispatch(expiry - 1);
            }
            try std.testing.expectEqual(@as(usize, 1), cached.widgets.items.len);
            for (0..128) |_| {
                if (cached.cache_expiry.at == null) break;
                _ = wb.window_events.dispatch(expiry);
            }
            try std.testing.expect(cached.cache_expiry.at == null);
            try std.testing.expectEqual(@as(usize, 0), cached.widgets.items.len);
            const cache = try wb.instantiation.invokeFunction(@import("../../../../../editor/contrib/codelens/browser/codeLensCache.zig").getCodeLensCache, .{});
            try std.testing.expect((try cache.get(tab.editor.model)) == null);
            const after = try source.get_picks(source.context, a);
            defer a.free(after);
            for (after) |pick| try std.testing.expect(!std.mem.eql(u8, pick.command_id, "codelens.showLensesInCurrentLine"));
        }

        test "Diff editor commands: View Problem mounts marker navigation and follows live markers in each real pane" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const marker_types = @import("../../../../../platform/markers/common/markers.zig");
            const HoverController = @import("../../../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
            const MarkerController = @import("../../../../../editor/contrib/gotoError/browser/gotoError.zig").MarkerController;
            const FindButton = struct {
                fn find(node: *ui.Node) ?*ui.Node {
                    if (node.getAttribute("data-hover-status-action")) |id| if (std.mem.eql(u8, id, "0")) return node;
                    var child = node.firstChild();
                    while (child) |value| : (child = value.nextSibling()) if (find(value)) |found| return found;
                    return null;
                }
                fn title(node: *ui.Node, id: []const u8) ?*ui.Node {
                    if (node.getAttribute("data-peek-action")) |value| if (std.mem.eql(u8, value, id)) return node;
                    var child = node.firstChild();
                    while (child) |value| : (child = value.nextSibling()) if (title(value, id)) |found| return found;
                    return null;
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "navigation.txt", "original\nsecond line\nthird");
            defer a.free(path);
            const other = try seedFile(a, io, &tmp, "other-diagnostic.txt", "header\nexternal diagnostic\n");
            defer a.free(other);
            const absolute_other = try @import("../../../../services/textfile/common/textFileService.zig").absolutePath(a, io, other);
            defer a.free(absolute_other);
            const window = try TestWindow.init(a, io, &.{}, 120, 32);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "original\nsecond line\nthird", "modified\nsecond line\nthird", "Original", "Modified");
            const tab = wb.activeTab().?;
            const diff = tab.diff.?.widget;
            const keys = &wb.context_keys;
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            for ([_]*Editor{ diff.original_editor, diff.modified_editor }) |editor| {
                if (diff.focusedEditor() != editor) try diff.switchSide();
                try renderFrame(wb, &frame.writer);
                var resource = try marker_types.Resource.fromUri(a, editor.model.uri());
                defer resource.deinit(a);
                const first: marker_types.MarkerData = .{ .message = "First diagnostic", .severity = marker_types.MarkerSeverity.Error, .start_line_number = 1, .start_column = 2, .end_line_number = 1, .end_column = 5 };
                var second: marker_types.MarkerData = .{ .message = "Second diagnostic", .severity = marker_types.MarkerSeverity.Error, .start_line_number = 2, .start_column = 2, .end_line_number = 2, .end_column = 6 };
                try wb.marker_service.changeOne("navigation", resource, &.{ first, second }, null);
                const hover = editor.getContribution(HoverController).?;
                hover.showContentHover(Range.init(1, 2, 1, 3), .immediate, .keyboard, true);
                try renderFrame(wb, &frame.writer);
                const button = FindButton.find(hover.widget().widget.root.?) orelse return error.MissingViewProblemAction;
                var click: ui.MouseEvent = .{ .kind = .click, .x = 0, .y = 0 };
                button.ownerDocument().dispatchMouse(button, &click);
                try std.testing.expect(!hover.isVisible());
                const controller = editor.getInstantiatedContribution(MarkerController).?;
                const widget = controller.widget orelse return error.MissingMarkerNavigationWidget;
                try std.testing.expect(widget.peek.zone.zone_id != null);
                try std.testing.expectEqual(Position.init(1, 2), widget.position().?);
                try std.testing.expect(keys.getValue("markersNavigationVisible").boolean);
                try std.testing.expectEqualStrings("First diagnostic", widget.message.marker.?.message);
                try renderFrame(wb, &frame.writer);
                const painted = try frameText(a, wb.ui_window.grid());
                defer a.free(painted);
                try std.testing.expect(std.mem.indexOf(u8, painted, "First diagnostic") != null);
                try std.testing.expect(std.mem.indexOf(u8, painted, "1 of 2 problems") != null);
                const next_button = FindButton.title(widget.peek.action_bar.?, "editor.action.marker.next") orelse return error.MissingMarkerTitleAction;
                var press: ui.MouseEvent = .{ .kind = .down, .x = 0, .y = 0, .button = .left };
                next_button.ownerDocument().dispatchMouse(next_button, &press);
                for (0..64) |_| {
                    if (widget.position().?.lineNumber == 2) break;
                    _ = wb.window_events.dispatch(std.math.maxInt(i64));
                }
                try std.testing.expectEqual(Position.init(2, 2), widget.position().?);
                try wb.commands.execute("editor.action.marker.prev");
                try std.testing.expectEqual(Position.init(1, 2), widget.position().?);
                try wb.commands.execute("editor.action.marker.next");
                try std.testing.expectEqual(Position.init(2, 2), widget.position().?);
                second.message = "Updated live diagnostic";
                try wb.marker_service.changeOne("navigation", resource, &.{ first, second }, null);
                try std.testing.expectEqualStrings("Updated live diagnostic", widget.message.marker.?.message);
                try std.testing.expect(!widget.message.stale);
                try wb.marker_service.changeOne("navigation", resource, &.{first}, null);
                try std.testing.expect(widget.message.stale);
                try wb.commands.execute("closeMarkersNavigation");
                try std.testing.expect(controller.widget == null and controller.model == null);
                try std.testing.expect(!keys.getValue("markersNavigationVisible").boolean);
                try wb.marker_service.changeOne("navigation", resource, &.{}, null);
            }
            try wb.marker_service.changeOne("external-navigation", .{ .scheme = "file", .path = absolute_other }, &.{.{ .message = "External diagnostic", .severity = marker_types.MarkerSeverity.Error, .start_line_number = 2, .start_column = 3, .end_line_number = 2, .end_column = 7 }}, null);
            try wb.commands.execute("editor.action.marker.nextInFiles");
            const cross_file = diff.modified_editor.getInstantiatedContribution(MarkerController).?;
            if (cross_file.model) |list| {
                // Pinned upstream preserves the binary-search insertion index when
                // the current URI sorts after all markers; the next move wraps it.
                if (list.selected() == null and list.next_idx != null) try wb.commands.execute("editor.action.marker.nextInFiles");
            }
            for (0..5000) |_| {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (wb.activeTab().? != tab) break;
                time_compat.sleepMillis(std.testing.io, 1);
            }
            const opened = wb.activeTab().?;
            try std.testing.expect(opened != tab and opened.file_input != null);
            const external = opened.editor.getInstantiatedContribution(MarkerController).?;
            try std.testing.expectEqualStrings("External diagnostic", external.widget.?.message.marker.?.message);
            // Upstream opens the target with the complete marker selection, and the
            // marker widget anchors at its active end when that cursor is in range.
            try std.testing.expectEqual(Position.init(2, 7), external.widget.?.position().?);
        }
    };
}
