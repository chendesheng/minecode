// Adapted from `src/vs/editor/contrib/find/test/browser/findController.test.ts`.
//
// The upstream test drives a browser editor through the find controller and
// asserts widget DOM state. This terminal harness drives the same controller
// through `View.dispatchKey`, asserts the rendered cells, the editor selection
// and the decoration ranges.

// The test root injects the real terminal View; the tests keep their
// upstream contribution path and all existing rendering assertions.
const editor_all = @import("../../../../editor.all.zig");
pub fn Tests(comptime ViewType: type) type {
    return struct {
        const View = ViewType;
        const Allocator = std.mem.Allocator;

        const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

        const editorBrowser = @import("../../../../browser/editorBrowser.zig");
        const Position = @import("../../../../common/core/position.zig").Position;
        const Range = @import("../../../../common/core/range.zig").Range;
        const FindController = @import("../../browser/findController.zig").FindController;
        const FindWidgetTheme = @import("../../browser/findWidget.zig").Theme;

        fn createEditor(allocator: Allocator) !*Editor {
            const io = std.testing.io;
            return editor_all.createFromText(allocator, io, "alpha\nbeta alpha\ngamma", "test.txt", 60, 8);
        }

        fn setDecorations(context: ?*anyopaque, decorations: []const editorBrowser.Decoration) void {
            const view: *View = @ptrCast(@alignCast(context orelse return));
            view.setDecorations(decorations) catch {};
        }

        fn rowText(view: *View, allocator: Allocator, row: usize) ![]u8 {
            return view.surface.grid().rowText(allocator, row);
        }

        test "FindController: opens, searches incrementally and closes" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const editor_view = @import("../../../../browser/widget/codeEditor/terminalEditorView.zig");
            const handle = try View.createHandle(allocator, editor);
            const view = View.nativeView(handle);
            defer view.deinit();
            try editor_view.ViewBinding.setView(editor, handle);
            defer editor_view.ViewBinding.setView(editor, null) catch {};

            const controller = editor.getContribution(FindController).?;
            controller.setSeedSearchStringFromSelection(.never);
            view.focusEditor();
            const editor_root = view.root_node.?;

            try controller.open(false);
            try view.refresh();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try view.renderAnsi(&out.writer);

            const open_row = try rowText(view, allocator, 0);
            defer allocator.free(open_row);
            try std.testing.expect(std.mem.indexOf(u8, open_row, "Find") != null);
            try std.testing.expect(std.mem.indexOf(u8, open_row, "0/0") == null);
            try std.testing.expect(view.surface.document().activeElement() != editor_root);
            try std.testing.expect(!editor.hasViewFocus());

            var type_event = ui.KeyEvent{ .key = .{ .text = "alpha" } };
            try std.testing.expect(view.dispatchKey(&type_event));
            try std.testing.expectEqualStrings("alpha", controller.state.search_string);
            try std.testing.expectEqual(@as(usize, 2), controller.state.matches_count);
            try std.testing.expectEqual(@as(usize, 2), controller.model.getDecorations().getCount());

            const selection = editor.modelSelection();
            try std.testing.expectEqual(@as(usize, 1), selection.startLineNumber);
            try std.testing.expectEqual(@as(usize, 1), selection.startColumn);
            try std.testing.expectEqual(@as(usize, 6), selection.endColumn);

            try view.refresh();
            try view.renderAnsi(&out.writer);
            const count_row = try rowText(view, allocator, 0);
            defer allocator.free(count_row);
            try std.testing.expect(std.mem.indexOf(u8, count_row, "1 of 2") != null);

            var enter_event = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(view.dispatchKey(&enter_event));
            const next_selection = editor.modelSelection();
            try std.testing.expectEqual(@as(usize, 2), next_selection.startLineNumber);
            try std.testing.expectEqual(@as(usize, 6), next_selection.startColumn);

            var escape_event = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(view.dispatchKey(&escape_event));
            try std.testing.expect(!controller.isOpen());
            const find_decorations = try editor.model.getAllDecorations(1, false);
            defer allocator.free(find_decorations);
            for (find_decorations) |decoration| {
                try std.testing.expect(std.mem.startsWith(u8, decoration.options.description, "tracked-range-"));
            }

            try view.refresh();
            try view.renderAnsi(&out.writer);
            const closed_row = try rowText(view, allocator, 0);
            defer allocator.free(closed_row);
            try std.testing.expect(std.mem.indexOf(u8, closed_row, "Find") == null);
            try std.testing.expectEqual(editor_root, view.surface.document().focusedElement().?);
            try std.testing.expect(editor.hasViewFocus());
        }

        test "FindController: replace row replaces the current match" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const view = try View.init(allocator, editor);
            defer view.deinit();

            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

            try controller.open(false);
            try view.refresh();
            var type_event = ui.KeyEvent{ .key = .{ .text = "alpha" } };
            try std.testing.expect(view.dispatchKey(&type_event));

            try controller.startReplace();
            try view.refresh();
            try std.testing.expect(controller.state.is_replace_revealed);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try view.renderAnsi(&out.writer);
            const replace_row = try rowText(view, allocator, 1);
            defer allocator.free(replace_row);
            try std.testing.expect(std.mem.indexOf(u8, replace_row, "Repl") != null);

            var replace_text = ui.KeyEvent{ .key = .{ .text = "omega" } };
            try std.testing.expect(view.dispatchKey(&replace_text));
            try std.testing.expectEqualStrings("omega", controller.state.replace_string);

            var enter_event = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(view.dispatchKey(&enter_event));

            const first_line = try editor.model.getLineContent(1);
            defer first_line.deinit();
            try std.testing.expectEqualStrings("omega", first_line.items);
            try std.testing.expectEqual(@as(usize, 1), controller.state.matches_count);

            var escape_event = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(view.dispatchKey(&escape_event));
            try std.testing.expect(!controller.isOpen());
        }

        test "FindController: decorations paint the match cells" {
            const allocator = std.testing.allocator;
            const editor = try editor_all.createFromText(
                allocator,
                std.testing.io,
                "alpha\nbeta alpha\ngamma",
                "test.txt",
                100,
                8,
            );
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const view = try View.init(allocator, editor);
            defer view.deinit();

            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

            try controller.open(false);
            try view.refresh();
            var type_event = ui.KeyEvent{ .key = .{ .text = "alpha" } };
            try std.testing.expect(view.dispatchKey(&type_event));
            try view.refresh();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try view.renderAnsi(&out.writer);

            const grid = view.surface.grid();
            const gutter = editor.gutterWidth();
            // The current match is the first word on line 1, and find moves the
            // selection onto it. The fallback current-match color is opaque, so
            // the selection keeps the cell instead of the highlight covering it
            // (see `applyFlagPaint`).
            const index = grid.index(gutter, 0);
            try std.testing.expect(grid.bg[index] != 0);
            try std.testing.expectEqual(ui.cell.packColor(.{ .r = 0x26, .g = 0x4f, .b = 0x78 }), grid.bg[index]);

            // The second match is unselected, so it paints the non-current
            // find-match color.
            const other_index = grid.index(gutter + 5, 1);
            try std.testing.expectEqual(ui.cell.packColor(.{ .r = 80, .g = 70, .b = 20 }), grid.bg[other_index]);

            var escape_event = ui.KeyEvent{ .key = .escape };
            _ = view.dispatchKey(&escape_event);
            try view.refresh();
            try view.renderAnsi(&out.writer);
            const cleared = view.surface.grid();
            try std.testing.expect(cleared.bg[cleared.index(gutter, 0)] != ui.cell.packColor(.{ .r = 200, .g = 120, .b = 0 }));
            try std.testing.expect(cleared.bg[cleared.index(gutter + 5, 1)] != ui.cell.packColor(.{ .r = 80, .g = 70, .b = 20 }));
        }

        test "FindController: Alt-L limits the search to the selection" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const view = try View.init(allocator, editor);
            defer view.deinit();

            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

            try controller.open(false);
            try view.refresh();
            var type_event = ui.KeyEvent{ .key = .{ .text = "alpha" } };
            try std.testing.expect(view.dispatchKey(&type_event));
            try std.testing.expectEqual(@as(usize, 2), controller.state.matches_count);

            // Find in the second word only.
            try editor.setSelection(@import("../../../../common/core/range.zig").Range.init(2, 6, 2, 11));
            var scope_event = ui.KeyEvent{ .key = .{ .char = 'l' }, .mods = .{ .alt = true } };
            try std.testing.expect(view.dispatchKey(&scope_event));
            try std.testing.expect(controller.state.search_scope != null);
            try std.testing.expectEqual(@as(usize, 1), controller.state.matches_count);

            // Toggling again clears the scope.
            var unscoped_event = ui.KeyEvent{ .key = .{ .char = 'l' }, .mods = .{ .alt = true } };
            try std.testing.expect(view.dispatchKey(&unscoped_event));
            try std.testing.expect(controller.state.search_scope == null);
            try std.testing.expectEqual(@as(usize, 2), controller.state.matches_count);

            // Alt+Enter selects all matches.
            var select_all_event = ui.KeyEvent{ .key = .enter, .mods = .{ .alt = true } };
            try std.testing.expect(view.dispatchKey(&select_all_event));
            try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());

            var escape_event = ui.KeyEvent{ .key = .escape };
            _ = view.dispatchKey(&escape_event);
        }

        test "FindController: reopening keeps the current match" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const view = try View.init(allocator, editor);
            defer view.deinit();

            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

            try controller.open(false);
            try view.refresh();
            var type_event = ui.KeyEvent{ .key = .{ .text = "alpha" } };
            try std.testing.expect(view.dispatchKey(&type_event));

            var escape_event = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(view.dispatchKey(&escape_event));
            try std.testing.expect(!controller.isOpen());

            const before = editor.modelSelection();
            try std.testing.expectEqual(@as(usize, 1), before.startLineNumber);

            try controller.startFind();
            try std.testing.expect(controller.isOpen());
            const after = editor.modelSelection();
            try std.testing.expectEqual(@as(usize, 1), after.startLineNumber);
            try std.testing.expectEqual(@as(usize, 1), after.startColumn);

            var close_event = ui.KeyEvent{ .key = .escape };
            _ = view.dispatchKey(&close_event);
        }

        test "FindController: clicking the input focuses it and clicking the editor blurs it" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const view = try View.init(allocator, editor);
            defer view.deinit();

            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

            try controller.open(false);
            try view.refresh();

            const iface = controller.widget().interface();
            const width_cells = iface.width(iface.context, 60);
            const left = 60 - width_cells;
            // The find input starts six cells into the bar; click inside its text.
            var click = ui.MouseEvent{
                .kind = .down,
                .x = left + 8,
                .y = 0,
                .button = .left,
            };
            _ = try view.dispatchMouse(&click);
            try std.testing.expectEqual(
                iface.focus_node(iface.context).?,
                view.surface.document().activeElement().?,
            );
            try std.testing.expect(iface.is_focused(iface.context));

            // The widget restores its input after the per-frame rebuild.
            try view.refresh();
            try std.testing.expect(view.surface.document().focusedElement() != null);
            try std.testing.expect(iface.is_focused(iface.context));

            // A click on the editor text blurs the widget; the next rebuild does not
            // take focus back, so keys reach the editor.
            var away = ui.MouseEvent{
                .kind = .down,
                .x = editor.gutterWidth(),
                .y = 2,
                .button = .left,
            };
            try std.testing.expect(try view.dispatchMouse(&away));
            try std.testing.expect(!iface.is_focused(iface.context));
            try std.testing.expectEqual(view.root_node.?, view.surface.document().focusedElement().?);
            try view.refresh();
            try std.testing.expectEqual(view.root_node.?, view.surface.document().focusedElement().?);
        }

        test "FindController: find toggles hover and click from the mouse" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const view = try View.init(allocator, editor);
            defer view.deinit();

            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

            try controller.open(false);
            try view.refresh();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try view.renderAnsi(&out.writer);

            const iface = controller.widget().interface();
            const width_cells = iface.width(iface.context, 60);
            const left = 60 - width_cells;
            // The Aa toggle is the first of the four 2-cell toggles, just before the
            // close cell at the right edge.
            const toggle_x = left + width_cells - 14;
            const grid = view.surface.grid();
            const normal_bg = grid.bg[grid.index(toggle_x, 0)];

            // Idle motion over the toggle highlights it; mode 1003 delivers this.
            var hover = ui.MouseEvent{ .kind = .move, .x = toggle_x, .y = 0 };
            _ = try view.dispatchMouse(&hover);
            try std.testing.expect(controller.widget().hover_control != null);
            try view.refresh();
            try view.renderAnsi(&out.writer);
            const hovered_bg = view.surface.grid().bg[view.surface.grid().index(toggle_x, 0)];
            try std.testing.expect(hovered_bg != normal_bg);

            // Moving back to the editor clears the control hover.
            var away = ui.MouseEvent{ .kind = .move, .x = editor.gutterWidth(), .y = 2 };
            _ = try view.dispatchMouse(&away);
            try std.testing.expect(controller.widget().hover_control == null);
            try view.refresh();
            try view.renderAnsi(&out.writer);
            try std.testing.expectEqual(
                normal_bg,
                view.surface.grid().bg[view.surface.grid().index(toggle_x, 0)],
            );

            // Clicking the toggle changes the option and keeps the input focused.
            var down = ui.MouseEvent{ .kind = .down, .x = toggle_x, .y = 0, .button = .left };
            _ = try view.dispatchMouse(&down);
            var up = ui.MouseEvent{ .kind = .up, .x = toggle_x, .y = 0, .button = .left };
            _ = try view.dispatchMouse(&up);
            try std.testing.expect(controller.state.matchCase());
            try std.testing.expect(view.surface.document().focusedElement() != null);

            _ = try view.dispatchMouse(&down);
            _ = try view.dispatchMouse(&up);
            try std.testing.expect(!controller.state.matchCase());
        }

        test "FindController: clicking All runs replace-all" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const view = try View.init(allocator, editor);
            defer view.deinit();

            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

            try controller.open(false);
            try view.refresh();
            var type_event = ui.KeyEvent{ .key = .{ .text = "alpha" } };
            try std.testing.expect(view.dispatchKey(&type_event));
            try controller.startReplace();
            try view.refresh();
            var replace_text = ui.KeyEvent{ .key = .{ .text = "omega" } };
            try std.testing.expect(view.dispatchKey(&replace_text));

            const iface = controller.widget().interface();
            const width_cells = iface.width(iface.context, 60);
            const left = 60 - width_cells;
            const all_x = left + width_cells - 4;
            var down = ui.MouseEvent{ .kind = .down, .x = all_x, .y = 1, .button = .left };
            _ = try view.dispatchMouse(&down);
            var up = ui.MouseEvent{ .kind = .up, .x = all_x, .y = 1, .button = .left };
            _ = try view.dispatchMouse(&up);

            const first_line = try editor.model.getLineContent(1);
            defer first_line.deinit();
            try std.testing.expectEqualStrings("omega", first_line.items);
            const second_line = try editor.model.getLineContent(2);
            defer second_line.deinit();
            try std.testing.expectEqualStrings("beta omega", second_line.items);
            try std.testing.expect(view.surface.document().focusedElement() != null);
        }

        test "FindController: the host theme reaches the find bar" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const view = try View.init(allocator, editor);
            defer view.deinit();

            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

            const theme = FindWidgetTheme{
                .background = ui.Color{ .r = 1, .g = 2, .b = 3 },
                .input_background = ui.Color{ .r = 4, .g = 5, .b = 6 },
                .input_foreground = ui.Color{ .r = 7, .g = 8, .b = 9 },
            };
            controller.setTheme(theme);

            try controller.open(false);
            try view.refresh();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try view.renderAnsi(&out.writer);

            const grid = view.surface.grid();
            try std.testing.expectEqual(
                ui.cell.packColor(theme.background),
                grid.bg[grid.index(grid.cols - 1, 0)],
            );
        }

        test "FindController: visible controls toggle replace and close the bar" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const view = try View.init(allocator, editor);
            defer view.deinit();

            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

            try controller.open(false);
            try view.refresh();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try view.renderAnsi(&out.writer);

            const iface = controller.widget().interface();
            const width_cells = iface.width(iface.context, 60);
            const left = 60 - width_cells;

            // The toggle is the first cell of the bar.
            var down = ui.MouseEvent{ .kind = .down, .x = left + 1, .y = 0, .button = .left };
            var up = ui.MouseEvent{ .kind = .up, .x = left + 1, .y = 0, .button = .left };
            _ = try view.dispatchMouse(&down);
            _ = try view.dispatchMouse(&up);
            try std.testing.expect(controller.state.is_replace_revealed);

            _ = try view.dispatchMouse(&down);
            _ = try view.dispatchMouse(&up);
            try std.testing.expect(!controller.state.is_replace_revealed);

            // The close cell is the last cell of the find row.
            down = .{ .kind = .down, .x = left + width_cells - 1, .y = 0, .button = .left };
            up = .{ .kind = .up, .x = left + width_cells - 1, .y = 0, .button = .left };
            _ = try view.dispatchMouse(&down);
            _ = try view.dispatchMouse(&up);
            try std.testing.expect(!controller.isOpen());
        }

        test "FindController: replace-row controls preserve case and replace one" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const view = try View.init(allocator, editor);
            defer view.deinit();

            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

            try controller.open(false);
            try view.refresh();
            var type_event = ui.KeyEvent{ .key = .{ .text = "alpha" } };
            try std.testing.expect(view.dispatchKey(&type_event));
            try controller.startReplace();
            try view.refresh();
            var replace_text = ui.KeyEvent{ .key = .{ .text = "omega" } };
            try std.testing.expect(view.dispatchKey(&replace_text));

            const iface = controller.widget().interface();
            const width_cells = iface.width(iface.context, 60);
            const left = 60 - width_cells;
            const row = 1;
            // Replace row: label 4, input, AB 2, replace 1, All 3.
            const preserve_x = left + width_cells - 9;
            var down = ui.MouseEvent{ .kind = .down, .x = preserve_x, .y = row, .button = .left };
            var up = ui.MouseEvent{ .kind = .up, .x = preserve_x, .y = row, .button = .left };
            _ = try view.dispatchMouse(&down);
            _ = try view.dispatchMouse(&up);
            try std.testing.expect(controller.state.preserveCase());

            const replace_x = left + width_cells - 6;
            down = .{ .kind = .down, .x = replace_x, .y = row, .button = .left };
            up = .{ .kind = .up, .x = replace_x, .y = row, .button = .left };
            _ = try view.dispatchMouse(&down);
            _ = try view.dispatchMouse(&up);

            const first_line = try editor.model.getLineContent(1);
            defer first_line.deinit();
            try std.testing.expectEqualStrings("omega", first_line.items);
        }

        test "FindController: addExtraSpaceOnTop controls the view-zone rows" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const view = try View.init(allocator, editor);
            defer view.deinit();
            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();

            const widget = controller.widget();
            widget.attachViewZones(editor, view.terminal_view_host, view.viewZones());
            try controller.open(false);
            try std.testing.expectEqual(@as(usize, 1), widget.viewZoneRows());
            try std.testing.expect(widget.view_zone_id != null);
            try std.testing.expectEqual(@as(usize, 1), widget.view_zone_height);
            widget.toggleReplace();
            try std.testing.expectEqual(@as(usize, 2), widget.viewZoneRows());
            try std.testing.expectEqual(@as(usize, 2), widget.view_zone_height);

            widget.setAddExtraSpaceOnTop(false);
            try std.testing.expectEqual(@as(usize, 0), widget.viewZoneRows());
            try std.testing.expect(widget.view_zone_id == null);
            widget.setAddExtraSpaceOnTop(true);
            try std.testing.expectEqual(@as(usize, 2), widget.viewZoneRows());
            try std.testing.expectEqual(@as(usize, 2), widget.view_zone_height);
        }

        test "FindController: Up/Down navigate find input history" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const view = try View.init(allocator, editor);
            defer view.deinit();
            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};
            try controller.open(false);

            var alpha = ui.KeyEvent{ .key = .{ .text = "alpha" } };
            try std.testing.expect(view.dispatchKey(&alpha));
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(view.dispatchKey(&enter));
            try controller.widget().find_input.clear();

            var beta = ui.KeyEvent{ .key = .{ .text = "beta" } };
            try std.testing.expect(view.dispatchKey(&beta));
            try std.testing.expect(view.dispatchKey(&enter));

            try controller.widget().find_input.clear();
            var up = ui.KeyEvent{ .key = .up };
            try std.testing.expect(view.dispatchKey(&up));
            try std.testing.expectEqualStrings("beta", controller.widget().find_input.getValue());
            try std.testing.expect(view.dispatchKey(&up));
            try std.testing.expectEqualStrings("alpha", controller.widget().find_input.getValue());

            var down = ui.KeyEvent{ .key = .down };
            try std.testing.expect(view.dispatchKey(&down));
            try std.testing.expectEqualStrings("beta", controller.widget().find_input.getValue());
            try std.testing.expect(view.dispatchKey(&down));
            try std.testing.expectEqualStrings("", controller.widget().find_input.getValue());
        }

        test "FindController: find history records after the 500 ms debounce" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const view = try View.init(allocator, editor);
            defer view.deinit();
            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            var queue = @import("../../../../../base/common/windowDispatch.zig").Queue{ .io = std.testing.io };
            defer queue.deinitWindowEvents();
            try controller.open(false);
            controller.attachWindow(&queue);

            try controller.widget().find_input.setValue("alpha");
            try std.testing.expectEqual(@as(usize, 0), controller.widget().history.items.len);
            const deadline = @import("../../../../../base/common/timeCompat.zig").milliTimestamp(queue.io) + 500;
            try std.testing.expect(queue.dispatch(deadline - 1) == false);
            _ = queue.dispatch(deadline);
            try std.testing.expectEqual(@as(usize, 1), controller.widget().history.items.len);
            try std.testing.expectEqualStrings("alpha", controller.widget().history.items[0]);
        }

        test "FindController: replace input history survives close/reopen" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const view = try View.init(allocator, editor);
            defer view.deinit();
            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

            controller.widget().openReplace();
            try view.refresh();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try view.renderAnsi(&out.writer);
            try controller.widget().replace_input.setValue("replacement");
            controller.widget().close();

            controller.widget().openReplace();
            try view.refresh();
            try view.renderAnsi(&out.writer);
            try controller.widget().replace_input.clear();
            var up = ui.KeyEvent{ .key = .up };
            try std.testing.expect(view.dispatchKey(&up));
            try std.testing.expectEqualStrings("replacement", controller.widget().replace_input.getValue());
        }

        test "FindController: findOnType and closeOnResult options" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const view = try View.init(allocator, editor);
            defer view.deinit();
            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};
            try controller.open(false);

            const widget = controller.widget();
            widget.setFindOnType(false);
            var alpha = ui.KeyEvent{ .key = .{ .text = "alpha" } };
            try std.testing.expect(view.dispatchKey(&alpha));
            try std.testing.expectEqual(@as(usize, 0), controller.state.matches_count);

            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(view.dispatchKey(&enter));
            try std.testing.expectEqual(@as(usize, 2), controller.state.matches_count);

            widget.setCloseOnResult(true);
            try std.testing.expect(view.dispatchKey(&enter));
            try std.testing.expect(!widget.state.is_revealed);
        }

        test "FindController: seedSearchStringFromSelection modes" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const view = try View.init(allocator, editor);
            defer view.deinit();
            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            defer controller.deinit();

            try editor.setCursorPosition(Position.init(1, 2));
            try controller.open(false);
            try std.testing.expectEqualStrings("alpha", controller.widget().find_input.getValue());
            controller.close();
            try controller.widget().find_input.clear();

            controller.setSeedSearchStringFromSelection(.selection);
            try editor.setCursorPosition(Position.init(1, 2));
            try controller.open(false);
            try std.testing.expectEqualStrings("", controller.widget().find_input.getValue());
            controller.close();
            try controller.widget().find_input.clear();

            controller.setSeedSearchStringFromSelection(.never);
            try editor.setSelection(Range.init(1, 1, 1, 6));
            try controller.open(false);
            try std.testing.expectEqualStrings("", controller.widget().find_input.getValue());
            controller.close();
            try controller.widget().find_input.clear();

            controller.setSeedSearchStringFromSelection(.always);
            try editor.setSelection(Range.init(1, 1, 1, 6));
            try controller.open(false);
            try std.testing.expectEqualStrings("alpha", controller.widget().find_input.getValue());
        }

        test "FindController: autoFindInSelection scopes the search" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const view = try View.init(allocator, editor);
            defer view.deinit();
            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            defer controller.deinit();
            controller.setSeedSearchStringFromSelection(.never);
            try controller.widget().find_input.setValue("alpha");

            try editor.setSelection(Range.init(2, 1, 2, 11));
            controller.setAutoFindInSelection(.never);
            try controller.open(false);
            try std.testing.expect(controller.state.search_scope == null);
            controller.close();

            controller.setAutoFindInSelection(.always);
            try editor.setSelection(Range.init(2, 1, 2, 11));
            try controller.open(false);
            try std.testing.expect(controller.state.search_scope != null);
            try std.testing.expectEqual(@as(usize, 1), controller.state.matches_count);
        }

        test "FindController: find history can be disabled" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const view = try View.init(allocator, editor);
            defer view.deinit();
            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            defer controller.deinit();
            controller.setSeedSearchStringFromSelection(.never);
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};
            controller.widget().setHistorySettings(false, false);
            try controller.open(false);

            var alpha = ui.KeyEvent{ .key = .{ .text = "alpha" } };
            try std.testing.expect(view.dispatchKey(&alpha));
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(view.dispatchKey(&enter));
            try controller.widget().find_input.clear();

            var up = ui.KeyEvent{ .key = .up };
            try std.testing.expect(view.dispatchKey(&up));
            try std.testing.expectEqualStrings("", controller.widget().find_input.getValue());
        }

        test "FindController: dragging the sash resizes the find widget" {
            const allocator = std.testing.allocator;
            const editor = try createEditor(allocator);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const view = try View.init(allocator, editor);
            defer view.deinit();
            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            defer controller.deinit();
            controller.setSeedSearchStringFromSelection(.never);
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};
            try controller.open(false);
            try view.refresh();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try view.renderAnsi(&out.writer);

            const widget = controller.widget();
            const iface = widget.interface();
            const width_cells = iface.width(iface.context, 60);
            const initial_preferred = widget.preferred_width;
            const left = 60 - width_cells;

            try std.testing.expectEqual(ui.Pointer.ew_resize, try view.pointerAt(left, 0));
            const grid = view.surface.grid();
            const index = grid.index(left, 0);
            const idle_background = grid.bg[index];
            var hover = ui.MouseEvent{ .kind = .move, .x = left, .y = 0 };
            _ = try view.dispatchMouse(&hover);
            try view.refresh();
            try view.renderAnsi(&out.writer);
            try std.testing.expectEqual(idle_background, grid.bg[index]);

            hover.x = left + 1;
            _ = try view.dispatchMouse(&hover);
            try view.refresh();
            try view.renderAnsi(&out.writer);
            try std.testing.expectEqual(idle_background, grid.bg[index]);

            var down = ui.MouseEvent{ .kind = .down, .x = left, .y = 0, .button = .left };
            _ = try view.dispatchMouse(&down);
            try std.testing.expect(widget.resizing);
            var move = ui.MouseEvent{ .kind = .move, .x = left + 10, .y = 0 };
            _ = try view.dispatchMouse(&move);
            try std.testing.expect(widget.resizing);
            try std.testing.expect(widget.preferred_width != initial_preferred);
            var up = ui.MouseEvent{ .kind = .up, .x = left + 10, .y = 0, .button = .left };
            _ = try view.dispatchMouse(&up);

            try std.testing.expectEqual(width_cells -| 10, widget.preferred_width);
        }

        test "FindController: closing restores scroll after a reveal that did not shift" {
            const allocator = std.testing.allocator;
            const editor = try editor_all.createFromText(
                allocator,
                std.testing.io,
                "match 0\nmatch 1\nmatch 2\nmatch 3\nmatch 4\nmatch 5\nmatch 6\nmatch 7\nmatch 8\nmatch 9",
                "test.txt",
                60,
                8,
            );
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            const view = try View.init(allocator, editor);
            defer view.deinit();
            const controller = try FindController.init(allocator, editor, .{
                .context = view,
                .set = setDecorations,
            });
            controller.setSeedSearchStringFromSelection(.never);
            defer controller.deinit();
            try view.addOverlayWidget(controller.widget().interface());
            defer view.removeOverlayWidget("editor.widget.findWidget") catch {};
            controller.widget().attachViewZones(editor, view.terminal_view_host, view.viewZones());

            try editor.setCursorPosition(Position.init(4, 3));
            _ = editor.setScrollTop(3);
            try std.testing.expectEqual(@as(?usize, 0), editor.visibleRowOfViewLine(4));

            try controller.open(false);
            try view.refresh();
            try std.testing.expectEqual(@as(usize, 3), editor.scrollTop());
            try std.testing.expectEqual(@as(?usize, 1), editor.visibleRowOfViewLine(4));
            var type_event = ui.KeyEvent{ .key = .{ .text = "match" } };
            _ = view.dispatchKey(&type_event);
            controller.widget().toggleReplace();
            try std.testing.expectEqual(@as(usize, 4), editor.scrollTop());

            var escape_event = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(view.dispatchKey(&escape_event));
            try std.testing.expect(!controller.isOpen());
            try std.testing.expect(controller.widget().view_zone_id == null);
            try std.testing.expectEqual(@as(usize, 3), editor.scrollTop());
            try std.testing.expectEqual(@as(?usize, 0), editor.visibleRowOfViewLine(4));
            const selection = editor.modelSelection();
            try std.testing.expectEqual(@as(usize, 5), selection.startLineNumber);
            try std.testing.expectEqual(@as(usize, 1), selection.startColumn);
            try std.testing.expectEqual(@as(usize, 6), selection.endColumn);
        }
    };
}

const std = @import("std");
const RegisteredFind = @import("../../browser/findController.zig").FindController;
const Io = std.Io;
const ui = @import("ui");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime window_fixture: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const seedFile = window_fixture.seedFile;
    return struct {
        test "Find reads language options before paint and observes settings changes immediately" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "file.json", "{}");
            defer allocator.free(path);
            const settings = try seedFile(allocator, io, &tmp, "settings.json",
                \\{
                \\    "[json]": { "editor.find.cursorMoveOnType": false, "editor.find.history": "never" },
                \\    "editor.find.seedSearchStringFromSelection": false,
                \\    "editor.find.autoFindInSelection": true
                \\}
            );
            defer allocator.free(settings);
            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings});
            const find = workbench.activeTab().?.editor.getContribution(RegisteredFind).?;
            try std.testing.expect(!find.model.cursor_move_on_type);
            try std.testing.expect(!find.widget().history_enabled);
            try std.testing.expectEqual(.never, find.seed_search_string_from_selection);
            try std.testing.expectEqual(.always, find.auto_find_in_selection);

            try workbench.setUserConfigurationValue("editor.find.loop", .{ .bool = false });
            try std.testing.expect(!find.state.loop);
            try workbench.setUserConfigurationValue("editor.find.loop", null);
            try std.testing.expect(find.state.loop);
        }

        test "Workbench: the find bar reserves a view-zone row" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "find_zone.txt", "alpha\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            const find = tab.editor.getContribution(RegisteredFind).?.widget();
            find.open();
            // The model-anchored zone is present before the next paint, rather than
            // being discovered by a top-inset comparison during Tab.paint.
            const zone = find.view_zone_id orelse return error.TestExpectedFindZone;
            try std.testing.expectEqual(@as(usize, 1), find.view_zone_height);
            try std.testing.expectEqual(@as(usize, 1), tab.editor.visibleRowOfViewLine(1).?);
            try std.testing.expectEqual(@as(usize, 0), tab.top_view_zone_rows);
            var saved = try tab.editor.saveViewState(allocator);
            defer saved.deinit(allocator);
            const find_json = (try saved.contributionsState.getJson(allocator, @import("../../browser/findController.zig").FindController.ID)) orelse return error.MissingFindState;
            defer allocator.free(find_json);
            const find_state = try std.json.parseFromSlice(struct { widgetViewZoneVisible: bool, scrollTop: usize }, allocator, find_json, .{});
            defer find_state.deinit();
            try std.testing.expect(find_state.value.widgetViewZoneVisible);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const pane = workbench.part.group_views.items[0];
            const top = pane.rect.y.snap() + pane.chromeHeight();
            const row = try workbench.ui_window.grid().rowText(allocator, top + 1);
            defer allocator.free(row);
            try std.testing.expect(std.mem.indexOf(u8, row, "alpha") != null);
            try std.testing.expectEqual(@as(usize, 0), tab.top_view_zone_rows);

            _ = tab.editor.scrollViewLines(3);
            try std.testing.expectEqualStrings(zone, find.view_zone_id.?);
            try std.testing.expect(!find.getViewState().widgetViewZoneVisible);
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(@as(usize, 0), tab.top_view_zone_rows);
            try tab.editor.restoreViewState(saved);
            try std.testing.expect(find.getViewState().widgetViewZoneVisible);
            try std.testing.expectEqual(@as(usize, 1), tab.editor.visibleRowOfViewLine(1).?);

            find.toggleReplace();
            try std.testing.expectEqualStrings(zone, find.view_zone_id.?);
            try std.testing.expectEqual(@as(usize, 2), find.view_zone_height);
            find.setAddExtraSpaceOnTop(false);
            try std.testing.expect(find.view_zone_id == null);
            try std.testing.expectEqual(@as(usize, 0), tab.editor.visibleRowOfViewLine(1).?);
            find.close();
        }

        test "Remaining commands: find navigation and replacement share the find controller" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "find.txt", "one ONE one");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            const editor = wb.activeTab().?.editor;
            const FindController = @import("../../browser/findController.zig").FindController;
            try editor.setSelection(.{ .startLineNumber = 1, .startColumn = 1, .endLineNumber = 1, .endColumn = 4 });
            try wb.commands.execute("actions.findWithSelection");
            const controller = editor.getContribution(FindController).?;
            try std.testing.expectEqualStrings("one", controller.state.search_string);
            try wb.commands.execute("toggleFindCaseSensitive");
            try std.testing.expect(controller.state.matchCase());
            try wb.commands.execute("editor.action.selectAllMatches");
            try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
            try controller.find_widget.replace_input.setValue("two");
            try wb.commands.execute("editor.action.replaceAll");
            const line = try editor.model.getLineContent(1);
            defer line.deinit();
            try std.testing.expectEqualStrings("two ONE two", line.items);
            try wb.commands.execute("closeFindWidget");
            try std.testing.expect(!controller.isOpen());
        }

        test "Remaining commands: find with arguments and match picker navigate live" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "findargs.txt", "one ONE one\none");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            const editor = wb.activeTab().?.editor;
            const FindController = @import("../../browser/findController.zig").FindController;
            const args = try std.json.parseFromSlice([]const std.json.Value, allocator, "[{\"searchString\":\"one\",\"replaceString\":\"two\",\"isCaseSensitive\":true}]", .{});
            defer args.deinit();
            const argument = @import("../../../../../platform/commands/common/commands.zig").CommandArgument;
            try std.testing.expect(try wb.commands.platform.executeWithArgument("editor.actions.findWithArgs", argument.from([]const std.json.Value, &args.value)));
            const controller = editor.getContribution(FindController).?;
            try std.testing.expect(controller.isOpen());
            try std.testing.expect(controller.state.is_replace_revealed);
            try std.testing.expectEqualStrings("one", controller.find_widget.find_input.getValue());
            try std.testing.expectEqualStrings("two", controller.find_widget.replace_input.getValue());
            try std.testing.expectEqual(@as(usize, 3), controller.state.matches_count);
            const keys = &wb.context_keys;
            try std.testing.expect(keys.getValue("findWidgetVisible").boolean);
            try wb.commands.execute("editor.action.goToMatchFindAction");
            const picker = wb.quick_access.inputService().pickerRef();
            try picker.setValue("99");
            try std.testing.expect(picker.validation_message.len != 0);
            try picker.setValue("-1");
            try std.testing.expectEqual(@as(usize, 2), editor.getSelection().positionLineNumber);
            try std.testing.expectEqualStrings("", picker.validation_message);
            var enter = ui.KeyEvent{ .key = .enter };
            wb.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(!wb.quick_access.isOpen());
            try wb.commands.execute("closeFindWidget");
            try std.testing.expect(!keys.getValue("findWidgetVisible").boolean);
        }
    };
}
