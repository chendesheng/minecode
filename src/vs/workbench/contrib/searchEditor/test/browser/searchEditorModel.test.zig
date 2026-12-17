// Terminal integration coverage for
// src/vs/workbench/contrib/searchEditor/test/browser/searchEditorModel.test.ts.
// Exercise configuration delivery through the mounted Search Editor.
const std = @import("std");
const ui = @import("ui");
const search_widget_mod = @import("../../../search/browser/searchWidget.zig");
const SearchEditorInput = @import("../../browser/searchEditorInput.zig").SearchEditorInput;

/// These cases mount the real editor using the TUI root's desktop factory.
pub fn Tests(comptime Host: type, comptime createView: anytype, comptime native: type) type {
    const fixture = @import("../../../../test/browser/workbenchTestServices.zig");
    const Workbench = Host.TerminalWorkbench;
    const TestWindow = fixture.TestWindow(Workbench, createView);
    const seedFile = fixture.seedFile;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const waitForSearch = native.waitForSearch;
    const dispatchDomPointer = TestWindow.dispatchDomPointer;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const renderFrame = Host.renderFrame;
    return struct {
        test "Workbench: Search Editor runs before the Search sidebar has ever been opened" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const source = try seedFile(allocator, io, &tmp, "source.txt", "alpha");
            defer allocator.free(source);
            const root = std.fs.path.dirname(source).?;
            const window = try TestWindow.init(allocator, io, &.{source}, 90, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            try std.testing.expect(wb.search_window.view == null);
            try wb.commands.execute("search.action.openNewEditor");
            const input = SearchEditorInput.fromBase(wb.activeTab().?.input).?;
            var rendered: std.Io.Writer.Allocating = .init(allocator);
            defer rendered.deinit();
            try renderFrame(wb, &rendered.writer);
            const query = input.search_editor.form;
            try std.testing.expect(query.search.currentNode().? == wb.ui_window.document().focusedElement());
            for ("alpha") |ch| try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .{ .char = ch } }));
            try std.testing.expectEqualStrings("alpha", query.value(.search));
            try wb.commands.execute("rerunSearchEditorSearch");
            try std.testing.expect(!input.search_editor.reset_cursor);
            try waitForSearch(wb);
            const title = wb.activePane().?.title_control.primaryActions();
            try std.testing.expectEqual(1, title.len);
            try std.testing.expectEqualStrings("rerunSearchEditorSearch", title[0].id());
            try input.editor.setCursorPosition(.{ .lineNumber = 1, .column = 2 });
            try title[0].execute(null);
            try std.testing.expect(!input.search_editor.reset_cursor);
            try waitForSearch(wb);
            try std.testing.expectEqual(2, input.editor.modelCursorPosition().column);
            const matches = try input.getMatchRanges(allocator);
            defer allocator.free(matches);
            try std.testing.expectEqual(1, matches.len);
            // doRunSearch returns before replacing results or publishing an empty
            // configuration. The last submitted query still names this editor.
            try input.search_editor.form.setValue(.search, "");
            try wb.commands.execute("rerunSearchEditorSearch");
            try waitForSearch(wb);
            try std.testing.expectEqualStrings("Search: alpha", input.base.getName());
            try std.testing.expectEqualStrings("alpha", input.search_editor.configuration_model.config.query);
            const retained = try input.getMatchRanges(allocator);
            defer allocator.free(retained);
            try std.testing.expectEqualSlices(@TypeOf(matches[0]), matches, retained);
            try std.testing.expect(wb.search_window.view == null);
            const service = wb.search_window.service.?;
            try wb.findInFiles();
            try std.testing.expectEqual(service, wb.search_window.service.?);
        }

        test "Workbench: search editor shows query controls and reruns with independent context" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const source = try seedFile(allocator, io, &tmp, "test.txt", "before\nalpha\nbetween\nbeta\nafter\n");
            defer allocator.free(source);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{source}, 95, 25);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.findInFiles();
            const sidebar = workbench.search_window.view.?;
            try sidebar.widget.setValue(.search, "alpha");
            try sidebar.startSearch();
            try waitForSearch(workbench);
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .enter, .mods = .{ .alt = true } }));
            try waitForSearch(workbench);
            const tab = workbench.activeTab().?;
            const input = SearchEditorInput.fromBase(tab.input).?;
            try std.testing.expectEqualStrings(SearchEditorInput.ID, input.base.editor_id.?);
            try std.testing.expectEqualStrings("workbench.editor.searchEditor", tab.interface().getId());
            const query = input.search_editor;
            try std.testing.expectEqualStrings("alpha", query.form.value(.search));
            try std.testing.expectEqual(@as(usize, 1), query.form.contextLines());
            {
                const matches = try input.getMatchRanges(allocator);
                defer allocator.free(matches);
                try std.testing.expectEqual(@as(usize, 1), matches.len);
                var match_text = try tab.editor.model.getValueInRange(matches[0], null);
                defer match_text.deinit();
                try std.testing.expectEqualStrings("alpha", match_text.items);
            }

            var rendered: std.Io.Writer.Allocating = .init(allocator);
            defer rendered.deinit();
            try renderFrame(workbench, &rendered.writer);
            try std.testing.expect(query.form.controlRect(.toggle_replace) == null);
            try std.testing.expect(query.form.controlRect(.context_lines) != null);
            try std.testing.expect(workbench.activePane().?.breadcrumbs_suppressed);
            var first = try tab.editor.model.getValue(null, false);
            defer first.deinit();
            try std.testing.expect(std.mem.indexOf(u8, first.items, "  1  before\n  2: alpha\n  3  between") != null);

            const pane = workbench.activePane().?;
            tab.editor.refreshFoldingIfDirty();
            const fold_click = ui.MouseEvent{
                .kind = .down,
                .button = .left,
                .x = pane.rect.x.snap() + tab.editor.foldCellColumn(),
                .y = pane.rect.y.snap() + pane.chromeHeight() + query.headerRows() + 2,
            };
            for ([_]bool{ false, true }) |visible| {
                try std.testing.expect(dispatchDomPointer(workbench, &fold_click));
                try std.testing.expectEqual(visible, tab.editor.isModelLineVisible(4));
                try renderFrame(workbench, &rendered.writer);
            }
            try std.testing.expect(workbench.activeTab() == tab);
            query.setQueryFocused(true);

            try query.form.setValue(.search, "beta");
            const query_node = query.form.search.currentNode().?;
            const toolbar = query.form.controls[@backingInt(search_widget_mod.Control.more)].?;
            try std.testing.expect(query.form.focused);
            const input_text = try query_node.textContentAlloc(allocator);
            defer allocator.free(input_text);
            try std.testing.expectEqualStrings("beta", input_text);
            try renderFrame(workbench, &rendered.writer);
            try std.testing.expectEqual(query_node, query.form.search.currentNode().?);
            try std.testing.expectEqual(toolbar, query.form.controls[@backingInt(search_widget_mod.Control.more)].?);
            var enter = ui.KeyEvent{ .key = .enter };
            workbench.setFocus(.sidebar);
            try std.testing.expect(!query.form.focused);
            try std.testing.expect(!query.form.element.?.contains(workbench.ui_window.document().focusedElement()));
            workbench.focusEditor();
            // The active query accepts input before another frame is presented.
            try std.testing.expect(query.form.focused);
            try std.testing.expect(query.form.search.currentNode().? == workbench.ui_window.document().focusedElement());
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &enter, null));
            try waitForSearch(workbench);
            try std.testing.expect(workbench.activeTab() == tab);
            try std.testing.expectEqualStrings("Search: beta", input.base.getName());
            try std.testing.expectEqualStrings("alpha", sidebar.widget.value(.search));
            var second = try tab.editor.model.getValue(null, false);
            defer second.deinit();
            try std.testing.expect(std.mem.indexOf(u8, second.items, "  3  between\n  4: beta\n  5  after") != null);
            {
                const matches = try input.getMatchRanges(allocator);
                defer allocator.free(matches);
                try std.testing.expectEqual(@as(usize, 1), matches.len);
                var match_text = try tab.editor.model.getValueInRange(matches[0], null);
                defer match_text.deinit();
                try std.testing.expectEqualStrings("beta", match_text.items);
            }

            const toggle = query.form.controls[@backingInt(search_widget_mod.Control.toggle_context)].?;
            const rect = toggle.boundingRect();
            const hit = try workbench.ui_window.elementFromPoint(rect.x.snap(), rect.y.snap());
            try std.testing.expect(toggle.contains(hit));
            try std.testing.expect(dispatchDomPointer(workbench, &.{
                .kind = .down,
                .button = .left,
                .x = rect.x.snap(),
                .y = rect.y.snap(),
            }));
            // The press belongs to the form even if group focus causes a
            // layout. It must not be redispatched as a results editor press.
            try std.testing.expect(query.form.focused);
            try std.testing.expectEqual(@as(usize, 0), query.form.contextLines());
            try std.testing.expect(query.isSearchPending());
            try waitForSearch(workbench);
            var no_context = try tab.editor.model.getValue(null, false);
            defer no_context.deinit();
            try std.testing.expect(std.mem.indexOf(u8, no_context.items, "  4: beta") != null);
            try std.testing.expect(std.mem.indexOf(u8, no_context.items, "between") == null);

            const collapsed = tab.top_view_zone_rows;
            query.form.setDetailsVisible(true);
            try std.testing.expectEqual(collapsed + 3, tab.top_view_zone_rows);
            query.form.setDetailsVisible(false);
            try std.testing.expectEqual(collapsed, tab.top_view_zone_rows);
            query.form.setDetailsVisible(true);
            try renderFrame(workbench, &rendered.writer);

            // The query-details gear is the ExcludePatternInputWidget toggle; the
            // search editor routes clicks on it through the shared search widget.
            const excludes = query.form.controlRect(.use_excludes).?;
            try std.testing.expect(query.form.use_excludes);
            try std.testing.expect(dispatchDomPointer(workbench, &.{
                .kind = .down,
                .button = .left,
                .x = ui.cell.snap(pane.rect.floatX() + excludes.floatX()),
                .y = ui.cell.snap(pane.rect.floatY() + excludes.floatY()) + pane.chromeHeight(),
            }));
            try std.testing.expect(!query.form.use_excludes);
            try renderFrame(workbench, &rendered.writer);

            query.form.focusField(.includes);
            try query.form.setValue(.includes, "*.zig");
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &enter, null));
            try waitForSearch(workbench);
            try renderFrame(workbench, &rendered.writer);
            tab.view.invalidate();
            try renderFrame(workbench, &rendered.writer);
            const results_y = pane.rect.y.snap() + pane.chromeHeight() + query.headerRows();
            const no_results_row = try workbench.ui_window.grid().rowText(allocator, results_y);
            defer allocator.free(no_results_row);
            try std.testing.expect(std.mem.indexOf(u8, no_results_row, "No Results") != null);
            try query.form.setValue(.includes, "");
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &enter, null));
            try waitForSearch(workbench);

            query.setQueryFocused(false);
            try std.testing.expect(!workbench.context_keys.getValue("inputFocus").boolean);
            try tab.editor.setCursorPosition(.{ .lineNumber = 4, .column = 6 });
            var previous = ui.KeyEvent{ .key = .backtab };
            try std.testing.expect(tab.view.dispatchKey(&previous));
            try std.testing.expect(query.form.focused);
            try std.testing.expect(workbench.context_keys.getValue("inputFocus").boolean);
            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &escape, null));
            try std.testing.expect(!query.form.focused);
            enter = .{ .key = .enter };
            try std.testing.expect(tab.view.dispatchKey(&enter));
            try std.testing.expect(workbench.activeTab() != tab);
            try std.testing.expectEqual(@as(usize, 4), workbench.activeTab().?.editor.modelCursorPosition().lineNumber);

            try workbench.commands.execute("workbench.action.nextEditorInGroup");
            try std.testing.expect(workbench.activeTab() == tab);
            query.setQueryFocused(true);
            query.form.focusField(.search);
            try query.form.setValue(.search, "");
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &enter, null));
            try waitForSearch(workbench);
            try std.testing.expect(sidebar.controller.refresh_at == null);
            try std.testing.expectEqualStrings("alpha", sidebar.widget.value(.search));
            try std.testing.expectEqual(@as(usize, 1), sidebar.matchCount());
        }

        test "SearchEditorModel: the submitted query names the tab before search starts" {
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const source = try seedFile(a, std.testing.io, &tmp, "source.txt", "result");
            defer a.free(source);
            const window = try TestWindow.init(a, std.testing.io, &.{source}, 90, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(std.fs.path.dirname(source).?);
            try wb.commands.execute("search.action.openNewEditor");
            const input = SearchEditorInput.fromBase(wb.activeTab().?.input).?;
            const Observer = struct {
                input: *SearchEditorInput,
                count: usize = 0,
                before_search: bool = false,
                fn changed(self: *@This()) !void {
                    self.count += 1;
                    self.before_search = self.input.search_editor.model.query == null;
                }
            };
            var observer = Observer{ .input = input };
            const subscription = try input.base.on_did_change_label.listenSignal(&observer, Observer.changed);
            defer subscription.dispose();
            try input.search_editor.form.setValue(.search, "  1234567😀abc  ");
            try wb.commands.execute("rerunSearchEditorSearch");
            try std.testing.expectEqualStrings("Search", input.base.getName());
            try waitForSearch(wb);
            try std.testing.expect(observer.before_search);
            try std.testing.expectEqual(1, observer.count);
            try std.testing.expectEqualStrings("Search: 1234567😀...", input.base.getName());

            // Different queries can have the same visible prefix.
            try input.search_editor.form.setValue(.search, "1234567😀xyz");
            try wb.commands.execute("rerunSearchEditorSearch");
            try waitForSearch(wb);
            try std.testing.expectEqual(1, observer.count);
            try std.testing.expectEqualStrings("1234567😀xyz", input.search_editor.configuration_model.config.query);
            for ([_]struct { []const u8, []const u8 }{
                .{ "\u{feff}abc\u{3000}", "Search: abc" },
                .{ "12345678901", "Search: 12345678901" },
                .{ "123456789012", "Search: 123456789..." },
                .{ "12345678😀xy", "Search: 12345678�..." },
                .{ "  \t", "Search" },
            }) |case| {
                try input.search_editor.configuration_model.updateConfig(.{ .query = case[0] });
                try std.testing.expectEqualStrings(case[1], input.base.getName());
            }
        }
    };
}
