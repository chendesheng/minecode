// Port of the multi-diff model/widget contracts tested by
// `src/vs/editor/test/browser/widget/multiDiffEditorWidget.test.ts`.
// Model lifecycle and the real terminal widget are tested independently.
const editor_all = @import("../../../editor.all.zig");
const std = @import("std");
const testing = std.testing;
const model = @import("../../../browser/widget/multiDiffEditor/model.zig");
const view_model = @import("../../../browser/widget/multiDiffEditor/multiDiffEditorViewModel.zig");
const EditorDocument = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
const dispatch = @import("../../../../base/common/windowDispatch.zig");

fn doc(path: []const u8, text: []const u8) !*EditorDocument {
    return EditorDocument.createFromText(testing.allocator, testing.io, path, text, null);
}

fn source(document: *EditorDocument) model.DiffItemSource {
    return .{ .uri = document.model.uri(), .textModel = document };
}

test "MultiDiffEditorWidget: model retains real document identities, synthetic missing sides and active item" {
    var original = try doc("original.txt", "before\nold\na\nb\nc\nd\ne\nf\ng\nend");
    defer original.release();
    var modified = try doc("modified.txt", "before\nnew\na\nb\nc\nd\ne\nf\ng\nend");
    defer modified.release();
    const deleted = try doc("deleted.txt", "deleted");
    defer deleted.release();
    const a = try model.IDocumentDiffItem.create(testing.allocator, source(original), source(modified), .{});
    defer a.release();
    const b = try model.IDocumentDiffItem.create(testing.allocator, source(deleted), null, .{});
    defer b.release();
    var documents = model.MultiDiffEditorModel.init(testing.allocator);
    defer documents.deinit();
    var queue: dispatch.Queue = .{ .io = testing.io };
    const vm = try view_model.MultiDiffEditorViewModel.create(testing.allocator, testing.io, documents.interface(), &queue, null);
    defer vm.destroy();
    try testing.expect(vm.isLoading());
    try documents.setDocuments(.{ .items = &.{ a, b } });
    try testing.expect(!vm.isLoading());
    try testing.expectEqual(@as(usize, 2), vm.items().len);
    const va = vm.items()[0];
    const vb = vm.items()[1];
    try testing.expectEqual(original, va.original);
    try testing.expectEqual(modified, va.modified);
    try testing.expect(va.options.hide_unchanged_regions);
    try testing.expect(va.diffEditorViewModel.isDiffUpToDate());
    try testing.expect(va.diffEditorViewModel.unchangedRegions().len != 0);
    try testing.expect(vb.documentDiffItem.modified == null);
    try testing.expect(!vb.isBinary());
    {
        const line = try vb.modified.model.getLineContent(1);
        defer line.deinit();
        try testing.expectEqualStrings("", line.items);
    }
    try testing.expect(va.isFirst());
    var active_changes: usize = 0;
    const subscription = try @import("../../../../base/common/observableInternal/utils/runOnChange.zig").runOnChange(
        void,
        void,
        testing.allocator,
        vm.on_did_change_active_item.observable(),
        &active_changes,
        struct {
            fn changed(count: *usize, _: void, _: void, _: []const void) !void {
                count.* += 1;
            }
        }.changed,
    );
    defer subscription.destroy();
    try va.setFocused(true);
    try testing.expectEqual(va, vm.activeDiffItem().?);
    try testing.expectEqual(@as(usize, 1), active_changes);
    try va.setFocused(false);
    try testing.expect(vm.focusedDiffItem() == null);
    try testing.expectEqual(va, vm.activeDiffItem().?);
    try testing.expectEqual(@as(usize, 1), active_changes);
    try vm.collapseAll();
    try testing.expect(va.collapsed() and vb.collapsed());
    try vm.expandAll();
    try testing.expect(!va.collapsed() and !vb.collapsed());
    try documents.setDocuments(.{ .items = &.{ b, a } });
    try testing.expectEqual(va, vm.items()[1]);
    try testing.expectEqual(vb, vm.items()[0]);
    try testing.expect(vb.isFirst() and va.isActive());
    try documents.setDocuments(.{ .items = &.{b} });
    try testing.expect(vm.activeDiffItem() == null);
    try testing.expectEqual(vb, vm.items()[0]);
}

test "MultiDiffEditorWidget: binary sources and option updates are distinct from missing text sides" {
    const original = try doc("original.txt", "old");
    defer original.release();
    const modified = try doc("modified.txt", "new");
    defer modified.release();
    const binary = try model.IDocumentDiffItem.create(testing.allocator, null, .{ .uri = .{ .scheme = "file", .path = .{ .raw = "/image.png" } } }, .{});
    defer binary.release();
    const text = try model.IDocumentDiffItem.create(testing.allocator, source(original), source(modified), .{});
    defer text.release();
    var documents = model.MultiDiffEditorModel.init(testing.allocator);
    defer documents.deinit();
    try documents.setDocuments(.{ .items = &.{ binary, text } });
    var queue: dispatch.Queue = .{ .io = testing.io };
    const vm = try view_model.MultiDiffEditorViewModel.create(testing.allocator, testing.io, documents.interface(), &queue, null);
    defer vm.destroy();
    try testing.expect(vm.items()[0].isBinary());
    const item = vm.items()[1];
    var options = text.options;
    options.ignore_trim_whitespace = false;
    options.render_side_by_side = false;
    try text.updateOptions(options);
    try testing.expect(!item.options.render_side_by_side);
    try testing.expect(!item.diffEditorViewModel.options().ignore_trim_whitespace);
    try testing.expect(item.diffEditorViewModel.isDiffUpToDate());
    try testing.expect(item.options.hide_unchanged_regions);
}

const ui = @import("ui");
const widget_mod = @import("../../../browser/widget/multiDiffEditor/multiDiffEditorWidget.zig");
const variant_mod = @import("../../../browser/widget/multiDiffEditor/multiDiffEditorOptions.zig");

test "MultiDiffEditorWidget: uses closed variant configurations" {
    try testing.expectEqualSlices(variant_mod.MultiDiffEditorVariant, &.{ .cards, .noCards, .noCardsNonCompact }, &variant_mod.multiDiffEditorVariants);
    const cards = variant_mod.getMultiDiffEditorVariantConfiguration(.cards);
    const compact = variant_mod.getMultiDiffEditorVariantConfiguration(.noCards);
    const standard = variant_mod.getMultiDiffEditorVariantConfiguration(.noCardsNonCompact);
    try testing.expectEqual(.compact, cards.diffEditorVariant.?);
    try testing.expectEqualStrings("multiDiffEditor-card", cards.classNames[1]);
    try testing.expectEqual(@as(usize, 1), cards.horizontalInsets.left);
    for (variant_mod.multiDiffEditorVariants) |variant| try testing.expectEqual(@as(usize, 1), variant_mod.getMultiDiffEditorVariantConfiguration(variant).headerHeight);
    try testing.expect(cards.headerClickToCollapse and cards.hideOriginalLineNumbers);
    try testing.expectEqualStrings("multiDiffEditor-compact", compact.classNames[0]);
    try testing.expectEqual(@as(usize, 0), compact.horizontalInsets.left);
    try testing.expectEqual(@as(usize, 1), compact.contentBottomPadding);
    try testing.expect(compact.headerClickToCollapse and compact.hideOriginalLineNumbers);
    try testing.expectEqualStrings("multiDiffEditor-standard", standard.classNames[0]);
    try testing.expectEqual(@as(usize, 1), standard.horizontalInsets.left);
    try testing.expect(!standard.headerClickToCollapse and !standard.hideOriginalLineNumbers);
}

fn textItem(path: []const u8, original_text: []const u8, modified_text: []const u8) !*model.IDocumentDiffItem {
    const original = try EditorDocument.createFromText(testing.allocator, testing.io, path, original_text, .{ .scheme = "inmemory", .host = .{ .raw = "original" }, .path = .{ .raw = path } });
    defer original.release();
    const modified = try EditorDocument.createFromText(testing.allocator, testing.io, path, modified_text, .{ .scheme = "inmemory", .host = .{ .raw = "modified" }, .path = .{ .raw = path } });
    defer modified.release();
    return model.IDocumentDiffItem.create(testing.allocator, source(original), source(modified), .{});
}

pub fn Tests(comptime View: type) type {
    return struct {
        const Widget = widget_mod.MultiDiffEditorWidget;
        const Grid = @TypeOf(@as(*ui.Window, undefined).grid());

        fn findByClass(node: *ui.Node, class_name: []const u8) ?*ui.Node {
            if (node.getAttribute("class")) |class| {
                if (std.mem.eql(u8, class, class_name)) return node;
            }
            var child = node.firstChild();
            while (child) |current| : (child = current.next) {
                if (findByClass(current, class_name)) |found| return found;
            }
            return null;
        }
        const Fixture = struct {
            window: ui.Window = undefined,
            documents: model.MultiDiffEditorModel = undefined,
            queue: dispatch.Queue = .{ .io = testing.io },
            widget: *Widget = undefined,
            vm: *view_model.MultiDiffEditorViewModel = undefined,
            opened_binary: usize = 0,
            opened_file: usize = 0,

            fn init(self: *@This(), items: []const *model.IDocumentDiffItem, variant: variant_mod.MultiDiffEditorVariant, width: usize, height: usize) !void {
                self.window = try ui.Window.init(testing.allocator, .{ .cols = width, .rows = height });
                errdefer self.window.deinit();
                const parent = try self.window.document().createElement(.div);
                self.window.document().setRoot(parent);
                self.documents = .init(testing.allocator);
                errdefer self.documents.deinit();
                try self.documents.setDocuments(.{ .items = items });
                self.widget = try Widget.create(testing.allocator, testing.io, &self.queue, .{ .context = self, .install_contributions = editor_all.installContributions, .parent = parent, .view_factory = View.createHandle, .open_file = openFile, .open_binary_diff = openBinaryDiff }, variant);
                errdefer self.widget.destroy();
                self.vm = try self.widget.createViewModel(self.documents.interface(), null);
                errdefer self.vm.destroy();
                errdefer self.widget.setViewModel(null, .{}) catch {};
                try self.widget.layout(width, height);
                try self.widget.setViewModel(self.vm, .{ .preserveFocus = true });
                try testing.expect(self.widget.impl.last_error == null);
            }
            fn deinit(self: *@This()) void {
                defer self.window.deinit();
                self.widget.destroy();
                self.vm.destroy();
                self.documents.deinit();
            }
            fn openFile(context: *anyopaque, _: std.Uri) !void {
                const self: *@This() = @ptrCast(@alignCast(context));
                self.opened_file += 1;
            }
            fn openBinaryDiff(context: *anyopaque, _: std.Uri, _: std.Uri) !void {
                const self: *@This() = @ptrCast(@alignCast(context));
                self.opened_binary += 1;
            }
            fn scroll(self: *@This(), top: isize) !void {
                try self.widget.impl.setScrollState(top, null);
                try testing.expect(self.widget.impl.last_error == null);
            }
            fn draw(self: *@This(), width: usize, height: usize) !Grid {
                try self.widget.paint(0, 0, width, height);
                try self.window.paintFrame();
                return self.window.grid();
            }
        };

        test "View: MultiDiffEditorWidget resolves original line number visibility from variant and explicit options" {
            const item = try textItem("/line-numbers.js", "const value = 1;", "const value = 2;");
            defer item.release();
            var f: Fixture = .{};
            try f.init(&.{item}, .noCards, 80, 15);
            defer f.deinit();
            try f.widget.setRenderSideBySide(false);
            try testing.expectEqual(@as(usize, 0), f.widget.activeControl().?.paneWidths().original);
            try item.setHideOriginalLineNumbers(false);
            try testing.expect(f.widget.activeControl().?.paneWidths().original > 0);
            try item.setHideOriginalLineNumbers(true);
            try testing.expectEqual(@as(usize, 0), f.widget.activeControl().?.paneWidths().original);
            try item.setHideOriginalLineNumbers(null);
            try f.widget.setVariant(.cards);
            try testing.expectEqual(@as(usize, 0), f.widget.activeControl().?.paneWidths().original);
            try f.widget.setVariant(.noCardsNonCompact);
            try testing.expect(f.widget.activeControl().?.paneWidths().original > 0);
        }

        test "View: MultiDiffEditorWidget shows file actions only on entry hover or focus" {
            const a = try textItem("/first.txt", "old", "new");
            defer a.release();
            const b = try textItem("/second.txt", "before", "after");
            defer b.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b }, .noCards, 80, 12);
            defer f.deinit();
            const first = f.widget.impl.bindingFor(f.vm.items()[0]).?;
            const second = f.widget.impl.bindingFor(f.vm.items()[1]).?;
            for (0..5) |step| {
                switch (step) {
                    1, 2 => {
                        var move = ui.MouseEvent{ .kind = .move, .x = 6, .y = if (step == 1) first.bodyRange().start else second.headerRange().start };
                        _ = try f.widget.dispatchMouse(&move);
                    },
                    3 => {
                        f.widget.impl.leaveEditorHover();
                        try f.widget.setFocused(true);
                    },
                    4 => try f.widget.setFocused(false),
                    else => {},
                }
                const grid = try f.draw(80, 12);
                for ([_]*@TypeOf(first.*){ first, second }, 0..) |binding, index| {
                    const text = try grid.rowText(testing.allocator, binding.headerRange().start);
                    defer testing.allocator.free(text);
                    try testing.expectEqual(if (index == 0) step == 1 or step == 3 else step == 2, std.mem.indexOf(u8, text, "↗") != null);
                }
            }
        }

        test "View: MultiDiffEditorWidget restores text navigation after expansion and file removal" {
            const a = try textItem("/a.txt", "old\nnext", "new\nnext");
            defer a.release();
            const b = try textItem("/b.txt", "old\nnext", "new\nnext");
            defer b.release();
            var f: Fixture = .{};
            try f.init(&.{}, .noCards, 80, 12);
            defer f.deinit();
            try f.widget.setFocused(true);
            try f.documents.setDocuments(.{ .items = &.{ a, b } });
            for ([_]bool{ true, false }) |side_by_side| {
                try f.widget.setRenderSideBySide(side_by_side);
                _ = try f.draw(80, 12);
                const item = f.vm.items()[0];
                try testing.expect(item.isFocused());
                var click = ui.MouseEvent{ .kind = .down, .button = .left, .x = 1, .y = 0 };
                try testing.expect(try f.widget.dispatchMouse(&click));
                try testing.expect(item.collapsed() and f.widget.cursorCell() == null);
                click = .{ .kind = .down, .button = .left, .x = 1, .y = 0 };
                try testing.expect(try f.widget.dispatchMouse(&click));
                const start = f.widget.cursorCell() orelse return error.MissingCursor;
                const grid = try f.draw(80, 12);
                try testing.expectEqual(@as(u32, 'n'), grid.cluster[grid.index(start.col, start.row)]);
                try testing.expectEqual(@as(u32, '1'), grid.cluster[grid.index(start.col - 2, start.row)]);
                const sign = grid.index(start.col - 1, start.row);
                try testing.expectEqual(@as(u32, '+'), grid.cluster[sign]);
                try testing.expect(grid.fg[sign] != grid.bg[sign]);
                var arrow: ui.KeyEvent = .{ .key = .down };
                try testing.expect(try f.widget.dispatchKey(&arrow));
                try testing.expectEqual(start.row + 1, (f.widget.cursorCell() orelse return error.MissingCursor).row);
                if (side_by_side) try f.documents.setDocuments(.{ .items = &.{b} });
            }
        }

        test "View: MultiDiffEditorWidget paints and drags a scrollbar" {
            const a = try textItem("/first.txt", "a\nb\nc", "A\nB\nC");
            defer a.release();
            const b = try textItem("/second.txt", "x\ny\nz", "X\nY\nZ");
            defer b.release();
            const c = try textItem("/third.txt", "one\ntwo\nthree", "ONE\nTWO\nTHREE");
            defer c.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b, c }, .noCardsNonCompact, 80, 5);
            defer f.deinit();
            const grid = try f.draw(80, 5);
            const thumb = grid.bg[grid.index(79, 0)];
            const background = grid.bg[grid.index(78, 0)];
            try testing.expect(thumb != background);
            var down = ui.MouseEvent{ .kind = .down, .x = 79, .y = 4, .button = .left };
            try testing.expect(try f.widget.dispatchMouse(&down));
            try testing.expect(f.widget.impl.scroll_view.layout.scrollTop > 0);
            var up = ui.MouseEvent{ .kind = .up, .x = 79, .y = 4, .button = .left };
            try testing.expect(try f.widget.dispatchMouse(&up));
        }

        test "View: MultiDiffEditorWidget captures scrollbar drags beyond the pane" {
            const a = try textItem("/first.txt", "a\nb\nc", "A\nB\nC");
            defer a.release();
            const b = try textItem("/second.txt", "x\ny\nz", "X\nY\nZ");
            defer b.release();
            const c = try textItem("/third.txt", "one\ntwo\nthree", "ONE\nTWO\nTHREE");
            defer c.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b, c }, .noCardsNonCompact, 80, 5);
            defer f.deinit();
            _ = try f.draw(80, 5);
            var down = ui.MouseEvent{ .kind = .down, .x = 79, .y = 0, .button = .left };
            try testing.expect(try f.widget.dispatchMouse(&down));
            try testing.expect(f.widget.impl.scrollbar_drag);
            try testing.expect(f.queue.pointer_capture != null);
            const before = f.widget.impl.scroll_view.layout.scrollTop;
            // Captured motion outside the pane still scrolls to the requested row.
            try testing.expect(f.queue.beginPointerInput(.{ .kind = .move, .x = 0, .y = 100 }));
            try testing.expect(f.widget.impl.scrollbar_drag);
            try testing.expect(f.widget.impl.scroll_view.layout.scrollTop > before);
            // Releasing outside the pane ends the drag and clears capture.
            try testing.expect(f.queue.beginPointerInput(.{ .kind = .up, .x = 0, .y = 100 }));
            try testing.expect(!f.widget.impl.scrollbar_drag);
            try testing.expect(f.queue.pointer_capture == null);

            // Losing capture also ends the drag.
            _ = try f.widget.dispatchMouse(&down);
            try testing.expect(f.queue.cancelPointerCapture());
            try testing.expect(!f.widget.impl.scrollbar_drag);
        }

        test "View: MultiDiffEditorWidget exposes host view model and only visible templates" {
            const a = try textItem("/first.txt", "a\nb\nc\nd\ne\nf", "A\nB\nC\nD\nE\nF");
            defer a.release();
            const b = try textItem("/second.txt", "x\ny\nz", "X\nY\nZ");
            defer b.release();
            const c = try textItem("/third.txt", "one\ntwo\nthree", "ONE\nTWO\nTHREE");
            defer c.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b, c }, .noCardsNonCompact, 80, 5);
            defer f.deinit();
            try testing.expectEqual(f.vm, f.widget.getViewModel().?);
            try testing.expect(f.widget.impl.bindingFor(f.vm.items()[0]) != null);
            try testing.expect(f.widget.impl.bindingFor(f.vm.items()[2]) == null);
            const first = f.widget.activeControl().?;
            const first_original = first.original_editor;
            const first_modified = first.modified_editor;
            const Selection = @import("../../../common/core/selection.zig").Selection;
            try first_modified.setSelections(&.{Selection.init(3, 1, 3, 1)});
            var model_changes: usize = 0;
            _ = try first.on_did_change_model.listen(&model_changes, struct {
                fn changed(_: void, count: *usize) !void {
                    count.* += 1;
                }
            }.changed);
            try testing.expectEqual(a.original.?.textModel.?.model, first.originalModel());
            try testing.expectEqual(a.modified.?.textModel.?.model, first.modifiedModel());
            const grid = try f.draw(80, 5);
            var header_found = false;
            for (0..5) |row| {
                const text = try grid.rowText(testing.allocator, row);
                defer testing.allocator.free(text);
                header_found = header_found or std.mem.indexOf(u8, text, "first.txt") != null;
            }
            try testing.expect(header_found);
            try f.scroll(@intCast(f.widget.impl.scroll_view.layout.scrollHeight));
            try testing.expect(f.widget.impl.bindingFor(f.vm.items()[0]) == null);
            const third = f.widget.impl.bindingFor(f.vm.items()[2]).?.editor.?;
            // Evicting the first item releases its model attachments, not its
            // diff editor or either of its child code editor widgets.
            try testing.expectEqual(first, third);
            try testing.expectEqual(first_original, third.original_editor);
            try testing.expectEqual(first_modified, third.modified_editor);
            try testing.expectEqual(@as(usize, 2), model_changes);
            try testing.expectEqual(@as(usize, 0), a.original.?.textModel.?.views.items.len);
            try testing.expectEqual(@as(usize, 0), a.modified.?.textModel.?.views.items.len);
            try testing.expectEqual(c.original.?.textModel.?.model, third.originalModel());
            try testing.expectEqual(c.modified.?.textModel.?.model, third.modifiedModel());
            try testing.expectEqual(&f.vm.items()[2].diffEditorViewModel, third.getViewModel().?);
            try testing.expectEqual(Selection.init(3, 1, 3, 1), f.vm.items()[0].lastTemplateData().selections.?[0]);
            try testing.expect(third.modified_editor.modelCursorPosition().lineNumber != 3);
            try testing.expectEqual(@as(usize, 0), f.vm.items()[0].diffEditorViewModel.mounted_view_count);
            try testing.expect(f.vm.items()[0].diffEditorViewModel.isDiffUpToDate());
        }

        test "View: MultiDiffEditorWidget scrolling away releases hidden areas before reusing a pane" {
            const middle = "\n0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n";
            const a = try textItem("/first.txt", "old" ++ middle ++ "old", "new" ++ middle ++ "new");
            defer a.release();
            const b = try textItem("/second.txt", "x\ny\nz", "X\nY\nZ");
            defer b.release();
            const c = try textItem("/third.txt", "one\ntwo\nthree", "ONE\nTWO\nTHREE");
            defer c.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b, c }, .noCards, 120, 5);
            defer f.deinit();
            const item = f.vm.items()[0];
            for (0..3) |_| {
                const widget = f.widget.impl.bindingFor(item).?.editor.?;
                try widget.collapseAllUnchangedRegions();
                const left = widget.original_editor.view_lines.hidden_decoration_ids;
                const right = widget.modified_editor.view_lines.hidden_decoration_ids;
                try testing.expect(left.len != 0 and right.len != 0);
                const left_id = left[0];
                const right_id = right[0];
                try f.scroll(@intCast(f.widget.impl.scroll_view.layout.scrollHeight));
                try testing.expect(f.widget.impl.bindingFor(item) == null);
                try testing.expect(item.original.model.getDecorationRange(left_id) == null);
                try testing.expect(item.modified.model.getDecorationRange(right_id) == null);
                try f.scroll(0);
                try testing.expect(f.widget.impl.bindingFor(item) != null);
            }
        }

        test "View: MultiDiffEditorWidget keeps leading unchanged lines collapsed when a pane is recycled" {
            try checkLeadingRegionOnRecycle(20, 0);
            try checkLeadingRegionOnRecycle(1, 0);
            // Restoring a different model cursor really does reveal it.
            try checkLeadingRegionOnRecycle(4, 4);
        }

        fn checkLeadingRegionOnRecycle(caret: usize, revealed: usize) !void {
            const prefix = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n";
            const first = try textItem("/first.txt", prefix ++ "old", prefix ++ "new");
            defer first.release();
            const second = try textItem("/second.txt", "a\nb\nc\nd\ne\nf\ng\nh", "A\nB\nC\nD\nE\nF\nG\nH");
            defer second.release();
            var f: Fixture = .{};
            try f.init(&.{ first, second }, .noCards, 120, 8);
            defer f.deinit();
            try f.widget.setRenderSideBySide(true);
            _ = try f.draw(120, 8);

            const item = f.vm.items()[0];
            const editor = f.widget.impl.bindingFor(item).?.editor.?;
            try editor.showAllUnchangedRegions();
            try testing.expect(editor.modified_editor.isModelLineVisible(1));
            try editor.modified_editor.setCursorPosition(.{ .lineNumber = caret, .column = 1 });
            try editor.collapseAllUnchangedRegions();
            const hidden = item.diffEditorViewModel.unchangedRegions()[0].getHiddenModifiedRange();
            try testing.expectEqual(@as(usize, 16), hidden.length());

            try f.scroll(@intCast(f.widget.impl.scroll_view.layout.scrollHeight));
            try testing.expect(f.widget.impl.bindingFor(item) == null);
            try f.scroll(0);
            const restored = f.widget.impl.bindingFor(item).?.editor.?;
            const expected = @TypeOf(hidden).init(hidden.startLineNumber + revealed, hidden.endLineNumberExclusive);
            try testing.expectEqual(expected, item.diffEditorViewModel.unchangedRegions()[0].getHiddenModifiedRange());
            _ = try f.draw(120, 8);
            try testing.expectEqual(expected, item.diffEditorViewModel.unchangedRegions()[0].getHiddenModifiedRange());
            try testing.expectEqual(caret, restored.modified_editor.modelCursorPosition().lineNumber);
            try testing.expectEqual(revealed > 0, restored.original_editor.isModelLineVisible(1));
            try testing.expectEqual(revealed > 0, restored.modified_editor.isModelLineVisible(1));
            try testing.expect(restored.modified_editor.isModelLineVisible(20));
        }

        test "View: MultiDiffEditorWidget highlights the focused header with a background" {
            try checkHeaderFocus(true);
            try checkHeaderFocus(false);
        }

        fn checkHeaderFocus(cell_borders: bool) !void {
            const item = try textItem("/header.txt", "old", "new");
            defer item.release();
            var f: Fixture = .{};
            try f.init(&.{item}, .noCards, 80, 12);
            defer f.deinit();
            f.window.setCellBorders(cell_borders);
            const binding = f.widget.impl.bindingFor(f.vm.items()[0]).?;
            const first_grid = try f.draw(80, 12);
            const normal = first_grid.bg[first_grid.index(5, 0)];
            const label_y = binding.template.primary_path.boundingRect().y;
            const focused = ui.cell.packColor(.{ .r = 55, .g = 55, .b = 61 });
            try testing.expect(normal != focused);
            try testing.expect(try f.widget.focusTabEdge(.forward));
            for ([_]*ui.Node{ binding.template.root, binding.template.collapse_button, binding.template.actions }) |stop| {
                try testing.expectEqual(stop, f.window.document().focusedElement().?);
                const grid = try f.draw(80, 12);
                try testing.expectEqual(label_y, binding.template.primary_path.boundingRect().y);
                for (0..binding.headerRange().length()) |row| {
                    for (0..binding.width) |col| {
                        const i = grid.index(col, row);
                        try testing.expectEqual(focused, grid.bg[i]);
                        try testing.expectEqual(@as(u16, 0), grid.attrs[i] & ui.cell.Attr.underline);
                        try testing.expectEqual(@as(u16, 0), grid.border[i]);
                    }
                }
                var tab: ui.KeyEvent = .{ .key = .tab };
                try testing.expect(try f.widget.dispatchKey(&tab));
            }
            try testing.expect(!binding.hasHeaderFocus());
            const final_grid = try f.draw(80, 12);
            try testing.expectEqual(normal, final_grid.bg[final_grid.index(5, 0)]);
        }

        test "View: MultiDiffEditorWidget standalone Go to File hover stays within the button" {
            const item = try textItem("/hover.txt", "old", "new");
            defer item.release();
            var f: Fixture = .{};
            try f.init(&.{item}, .noCards, 80, 12);
            defer f.deinit();
            try testing.expect(try f.widget.focusTabEdge(.forward));
            const first_grid = try f.draw(80, 12);
            const binding = f.widget.impl.bindingFor(f.vm.items()[0]).?;
            const rect = binding.template.actions.boundingRect();
            const x = rect.x.snap() + 1;
            const y = rect.y.snap();
            const icon = first_grid.index(x, y);
            const idle = first_grid.bg[icon];
            var move = ui.MouseEvent{ .kind = .move, .x = x, .y = y };
            _ = try f.widget.dispatchMouse(&move);
            const hovered_grid = try f.draw(80, 12);
            try testing.expectEqual(ui.cell.packColor(.{ .r = 64, .g = 64, .b = 64 }), hovered_grid.bg[icon]);
            try testing.expectEqual(idle, hovered_grid.bg[hovered_grid.index(x - 2, y)]);
            move.x -= 2;
            _ = try f.widget.dispatchMouse(&move);
            const restored_grid = try f.draw(80, 12);
            try testing.expectEqual(idle, restored_grid.bg[icon]);
        }

        test "View: MultiDiffEditorWidget header disclosure, action and body follow DOM keyboard focus" {
            const item = try textItem("/header.txt", "old\nnext", "new\nnext");
            defer item.release();
            var f: Fixture = .{};
            try f.init(&.{item}, .noCards, 80, 12);
            defer f.deinit();
            const vm_item = f.vm.items()[0];
            const binding = f.widget.impl.bindingFor(vm_item).?;
            _ = try f.draw(80, 12);
            const header = binding.headerRange();
            const button = binding.template.collapse_button;
            var click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = ui.cell.snap(button.boundingRect().floatX()) + 1, .y = header.start - binding.rendered_viewport.start + ui.cell.snap(button.boundingRect().floatY()) };
            try testing.expect(try f.widget.dispatchMouse(&click));
            try testing.expect(vm_item.collapsed());
            try testing.expect(vm_item.isFocused());
            try testing.expectEqual(button, binding.template.root.ownerDocument().focusedElement().?);
            var key: ui.KeyEvent = .{ .key = .enter };
            f.window.document().dispatchEvent(&key);
            try testing.expect(key.default_prevented);
            try testing.expect(!vm_item.collapsed());
            key = .{ .key = .tab };
            try testing.expect(try f.widget.dispatchKey(&key));
            try testing.expectEqual(binding.template.actions, binding.template.root.ownerDocument().focusedElement().?);
            key = .{ .key = .enter };
            f.window.document().dispatchEvent(&key);
            try testing.expect(key.default_prevented);
            try testing.expectEqual(@as(usize, 1), f.opened_file);
            key = .{ .key = .tab };
            try testing.expect(try f.widget.dispatchKey(&key));
            try testing.expect(!binding.hasHeaderFocus());
            try testing.expect(binding.editor.?.focusedView().isFocused());
        }

        test "View: MultiDiffEditorWidget renders the empty state on the DOM chrome surface" {
            var f: Fixture = .{};
            try f.init(&.{}, .noCardsNonCompact, 60, 8);
            defer f.deinit();
            const grid = try f.draw(60, 8);
            var found = false;
            for (0..8) |row| {
                const text = try grid.rowText(testing.allocator, row);
                defer testing.allocator.free(text);
                found = found or std.mem.indexOf(u8, text, "No Changed Files") != null;
            }
            try testing.expect(found);
            try testing.expect(f.widget.impl.body.element.?.ownerDocument() == f.window.document());
        }

        test "View: MultiDiffEditorWidget renders binary files as a placeholder" {
            const binary = try model.IDocumentDiffItem.create(testing.allocator, .{ .uri = .{ .scheme = "git", .path = .{ .raw = "/image.png" } } }, .{ .uri = .{ .scheme = "file", .path = .{ .raw = "/image.png" } } }, .{});
            defer binary.release();
            var f: Fixture = .{};
            try f.init(&.{binary}, .noCardsNonCompact, 70, 12);
            defer f.deinit();
            const binding = f.widget.impl.bindingFor(f.vm.items()[0]).?;
            try testing.expect(binding.editor == null);
            const grid = try f.draw(70, 12);
            const Point = struct { x: usize, y: usize };
            var placeholder: ?Point = null;
            var open_diff: ?Point = null;
            for (0..12) |row| {
                const text = try grid.rowText(testing.allocator, row);
                defer testing.allocator.free(text);
                if (std.mem.indexOf(u8, text, "Binary file changed")) |col| placeholder = .{ .x = col, .y = row };
                if (std.mem.indexOf(u8, text, "Open Diff")) |col| open_diff = .{ .x = col, .y = row };
            }
            try testing.expect(placeholder != null and open_diff != null);
            // The binary placeholder body is a DOM subtree on its own surface:
            // the label and Open Diff action are text nodes and the action is
            // a pointer target through the surface hit test.
            const placeholder_doc = binding.template.body.element.?.ownerDocument();
            const open_node = findByClass(placeholder_doc.root.?, "diff-binary-open-diff") orelse return error.BinaryPlaceholderNodeMissing;
            const open_text = try open_node.textContentAlloc(testing.allocator);
            defer testing.allocator.free(open_text);
            try testing.expectEqualStrings("Open Diff", open_text);
            try testing.expectEqual(ui.Pointer.pointer, (try f.window.pointerAt(ui.cell.snap(open_node.boundingRect().floatX()), ui.cell.snap(open_node.boundingRect().floatY()))).?);
            var click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = placeholder.?.x, .y = placeholder.?.y };
            _ = try f.widget.dispatchMouse(&click);
            try testing.expectEqual(@as(usize, 0), f.opened_binary);
            try testing.expectEqual(.pointer, try f.widget.pointerAt(open_diff.?.x, open_diff.?.y));
            click = .{ .kind = .down, .button = .left, .x = open_diff.?.x, .y = open_diff.?.y };
            try testing.expect(try f.widget.dispatchMouse(&click));
            try testing.expectEqual(@as(usize, 1), f.opened_binary);
            var enter: ui.KeyEvent = .{ .key = .enter };
            try testing.expect(try f.widget.dispatchKey(&enter));
            try testing.expectEqual(@as(usize, 2), f.opened_binary);
        }

        test "View: MultiDiffEditorWidget anchors the outer viewport during bottom unchanged-region reveal" {
            const a = testing.allocator;
            var original: std.ArrayList(u8) = .empty;
            defer original.deinit(a);
            var modified: std.ArrayList(u8) = .empty;
            defer modified.deinit(a);
            try original.appendSlice(a, "old\n");
            try modified.appendSlice(a, "new\n");
            for (0..40) |index| {
                var buffer: [48]u8 = undefined;
                const line = try std.fmt.bufPrint(&buffer, "unchanged line {d}\n", .{index});
                try original.appendSlice(a, line);
                try modified.appendSlice(a, line);
            }
            try original.appendSlice(a, "old end");
            try modified.appendSlice(a, "new end");
            const first = try textItem("/first.txt", original.items, modified.items);
            defer first.release();
            var options = first.options;
            options.hide_unchanged_regions_reveal_line_count = 2;
            try first.updateOptions(options);
            const second = try textItem("/second.txt", original.items, modified.items);
            defer second.release();
            var f: Fixture = .{};
            try f.init(&.{ first, second }, .noCardsNonCompact, 120, 9);
            defer f.deinit();
            try f.widget.setRenderSideBySide(true);
            try f.scroll(2);
            const binding = f.widget.impl.bindingFor(f.vm.items()[0]) orelse return error.BindingMissing;
            const editor = binding.editor.?;
            const region = &f.vm.items()[0].diffEditorViewModel.unchangedRegions()[0];
            const line = region.modifiedUnchangedRange().endLineNumberExclusive;
            const top_before = f.widget.impl.scroll_view.layout.scrollTop;
            const outer_before = f.widget.impl.scroll_view.layout.contentViewport.start;
            const view_line_before = editor.modified_editor.viewPositionOfModelPosition(.{ .lineNumber = line, .column = 1 }).lineNumber;
            const line_top_before: isize = @intFromFloat(editor.modified_editor.viewLayout().getVerticalOffsetForLineNumber(view_line_before, false));
            const grid = try f.draw(120, 9);
            const column_start = binding.template.config.variant.horizontalInsets.left + editor.paneWidths().modifiedLeft();
            const Hit = struct { row: usize, col: usize };
            const hit: Hit = blk: {
                for (0..9) |row| for (column_start..120) |col| {
                    if (grid.cluster[grid.index(col, row)] == '↓') break :blk .{ .row = row, .col = col };
                };
                return error.DisclosureMissing;
            };
            var event: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = hit.col, .y = hit.row };
            _ = try f.widget.dispatchMouse(&event);
            try testing.expect(editor.hide_unchanged.drag != null);
            event.kind = .up;
            try testing.expect(try f.widget.dispatchMouse(&event));
            try testing.expectEqual(@as(usize, 2), region.visible_line_count_bottom);
            const layout = &f.widget.impl.scroll_view.layout;
            try testing.expectEqual(top_before + 2, layout.scrollTop);
            const edit = f.widget.impl.scroll_view.last_geometry_edit orelse return error.AnchorMissing;
            try testing.expectEqual(.item, edit.anchorKind);
            const view_line_after = editor.modified_editor.viewPositionOfModelPosition(.{ .lineNumber = line, .column = 1 }).lineNumber;
            const line_top_after: isize = @intFromFloat(editor.modified_editor.viewLayout().getVerticalOffsetForLineNumber(view_line_after, false));
            try testing.expectEqual(line_top_before - outer_before, line_top_after - layout.contentViewport.start);
        }

        test "View: MultiDiffEditorWidget models bottom padding as trailing scroll content" {
            const item = try textItem("/one", "abc", "xyz");
            defer item.release();
            var f: Fixture = .{};
            try f.init(&.{item}, .noCardsNonCompact, 80, 8);
            defer f.deinit();
            const before = f.widget.impl.scroll_view.layout.logicalScrollHeight;
            try f.widget.setPaddingBottom(13);
            const layout = &f.widget.impl.scroll_view.layout;
            try testing.expectEqual(@as(usize, 2), layout.items.len);
            try testing.expectEqual(before + 13, layout.logicalScrollHeight);
            try testing.expectEqual(@as(usize, 13), layout.items[1].contentRange.length());
        }

        test "View: MultiDiffEditorWidget uses the taller side while binding a deleted file" {
            const doc_a = try doc("/deleted.txt", "a\nb\nc\nd\ne\nf\ng\nh\ni\nj");
            defer doc_a.release();
            const deleted = try model.IDocumentDiffItem.create(testing.allocator, source(doc_a), null, .{});
            defer deleted.release();
            var f: Fixture = .{};
            try f.init(&.{deleted}, .noCardsNonCompact, 100, 6);
            defer f.deinit();
            const binding = f.widget.impl.bindingFor(f.vm.items()[0]).?;
            try testing.expectEqual(@as(usize, 10), binding.measured_height);
            try testing.expectEqual(@as(usize, 11), binding.getExpandedContentHeight());
        }

        test "View: MultiDiffEditorWidget switches variants while preserving state and focus" {
            const a = try textItem("/variant-switch.js", "const value = 1;\nconst other = 1;", "const value = 2;\nconst other = 1;");
            defer a.release();
            const b = try textItem("/variant-switch-second.js", "const second = 1;", "const second = 2;");
            defer b.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b }, .noCards, 80, 4);
            defer f.deinit();
            try f.widget.setRenderSideBySide(false);
            try f.vm.items()[1].setCollapsed(true);
            try f.widget.setFocused(true);
            const active = f.widget.activeControl().?;
            const Selection = @import("../../../common/core/selection.zig").Selection;
            try active.modified_editor.setSelections(&.{Selection.init(1, 7, 1, 12)});
            try f.scroll(1);
            var saved = try f.widget.getViewState(testing.allocator);
            defer saved.deinit();
            const old_impl = @intFromPtr(f.widget.impl);
            try f.widget.setVariant(.cards);
            try testing.expect(old_impl != @intFromPtr(f.widget.impl));
            try testing.expectEqual(.cards, f.widget.impl.variant);
            try testing.expect(f.vm.items()[1].collapsed());
            try testing.expect(f.widget.activeControl().?.modified_view.isFocused());
            var after = try f.widget.getViewState(testing.allocator);
            defer after.deinit();
            try testing.expectEqualStrings(saved.activeDiffItemKey.?, after.activeDiffItemKey.?);
            try testing.expectEqualSlices(Selection, saved.docStates[0].selections.?, after.docStates[0].selections.?);
            try testing.expectEqual(saved.scrollState, after.scrollState);
        }

        test "View: MultiDiffEditorWidget user navigation supersedes clamped restored scroll state" {
            const first = try model.IDocumentDiffItem.create(testing.allocator, .{ .uri = .{ .scheme = "git", .path = .{ .raw = "/first.png" } } }, .{ .uri = .{ .scheme = "file", .path = .{ .raw = "/first.png" } } }, .{});
            defer first.release();
            const second = try model.IDocumentDiffItem.create(testing.allocator, .{ .uri = .{ .scheme = "git", .path = .{ .raw = "/second.png" } } }, .{ .uri = .{ .scheme = "file", .path = .{ .raw = "/second.png" } } }, .{});
            defer second.release();
            var f: Fixture = .{};
            try f.init(&.{ first, second }, .noCardsNonCompact, 80, 4);
            defer f.deinit();
            const restore: widget_mod.IMultiDiffEditorViewState = .{ .allocator = testing.allocator, .scrollState = .{ .scrollTop = 1000, .scrollLeft = 0 }, .docStates = &.{}, .activeDiffItemKey = null };
            try f.widget.setViewState(restore);
            const restored = f.widget.impl.scroll_view.getScrollPosition().scrollTop;
            try testing.expectEqual(@as(usize, 8), restored);
            try f.widget.setPaddingBottom(2);
            try testing.expectEqual(restored + 2, f.widget.impl.scroll_view.getScrollPosition().scrollTop);
            try f.widget.reveal(.{ .original = first.original.?.uri, .modified = first.modified.?.uri }, null);
            try testing.expectEqual(@as(usize, 0), f.widget.impl.scroll_view.getScrollPosition().scrollTop);
            try f.widget.setPaddingBottom(6);
            try testing.expectEqual(@as(usize, 0), f.widget.impl.scroll_view.getScrollPosition().scrollTop);
        }

        test "View: MultiDiffEditorWidget applies document and responsive options before binding the shared diff model" {
            const item = try textItem("/test.js", "const value = 1;", "const value = 2;");
            defer item.release();
            var options = item.options;
            options.original_editable = true;
            options.sticky_scroll_enabled = false;
            try item.updateOptions(options);
            var f: Fixture = .{};
            try f.init(&.{item}, .noCardsNonCompact, 40, 10);
            defer f.deinit();
            try f.widget.setDiffLayoutOptions(.automatic, null);
            const control = f.widget.activeControl().?;
            try testing.expectEqual(&f.vm.items()[0].diffEditorViewModel, control.view_model);
            try testing.expect(!control.original_editor.isReadOnly());
            try testing.expectEqual(@as(?bool, false), control.currentOptions().sticky_scroll_enabled);
            try testing.expect(control.currentOptions().render_side_by_side and control.currentOptions().use_inline_view_when_space_is_limited);
            try testing.expect(!control.sideBySide());
            try f.widget.layout(80, 10);
            try testing.expect(!control.sideBySide());
            try f.widget.layout(100, 10);
            try testing.expect(control.sideBySide());
            try testing.expectEqual(control, f.widget.activeControl().?);
        }

        test "View: MultiDiffEditorWidget preserves expanded height when a collapsed template is recycled" {
            const a = try textItem("/first.txt", "a\nb\nc\nd\ne\nf\ng\nh", "A\nB\nC\nD\nE\nF\nG\nH");
            defer a.release();
            const b = try textItem("/second.txt", "a\nb\nc\nd\ne\nf\ng\nh", "A\nB\nC\nD\nE\nF\nG\nH");
            defer b.release();
            var f: Fixture = .{};
            try f.init(&.{ a, b }, .noCardsNonCompact, 80, 5);
            defer f.deinit();
            const first = f.vm.items()[0];
            const expanded = f.widget.impl.bindingFor(first).?.getExpandedContentHeight();
            try first.setCollapsed(true);
            try testing.expectEqual(@as(usize, 1), f.widget.impl.manager.items[0].size());
            try f.scroll(@intCast(f.widget.impl.scroll_view.layout.scrollHeight));
            try testing.expect(f.widget.impl.bindingFor(first) == null);
            try testing.expectEqual(expanded, first.lastTemplateData().expandedContentHeight);
            try f.scroll(0);
            try first.setCollapsed(false);
            try testing.expectEqual(expanded, f.widget.impl.bindingFor(first).?.getExpandedContentHeight());
        }

        test "View: MultiDiffEditorWidget keeps the item header sticky while its body scrolls" {
            const lines = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9";
            const first = try textItem("/sticky-first.txt", "old\n" ++ lines, "new\n" ++ lines);
            defer first.release();
            const second = try textItem("/sticky-second.txt", "old\n" ++ lines, "new\n" ++ lines);
            defer second.release();
            const third = try textItem("/sticky-third.txt", "old\n" ++ lines, "new\n" ++ lines);
            defer third.release();
            const last = try textItem("/sticky-last.txt", "old\n" ++ lines, "new\n" ++ lines);
            defer last.release();
            var f: Fixture = .{};
            try f.init(&.{ first, second, third, last }, .noCardsNonCompact, 80, 6);
            defer f.deinit();
            try f.widget.setRenderSideBySide(true);
            try f.scroll(3);
            const grid = try f.draw(80, 6);
            const binding = f.widget.impl.bindingFor(f.vm.items()[0]).?;
            try testing.expectEqual(binding.rendered_viewport.start, binding.headerRange().start);
            try testing.expectEqual(@as(usize, 3), binding.rendered_viewport.start);
            const top = try grid.rowText(testing.allocator, 0);
            defer testing.allocator.free(top);
            try testing.expect(std.mem.indexOf(u8, top, "sticky-first.txt") != null);
            try testing.expect(std.mem.indexOf(u8, top, "sticky-second.txt") == null);
            // Scrolled away items do not leave their header behind.
            try f.scroll(@intCast(f.widget.impl.scroll_view.layout.scrollHeight));
            const bottom = try f.draw(80, 6);
            var found_last = false;
            var found_first = false;
            for (0..6) |row| {
                const text = try bottom.rowText(testing.allocator, row);
                defer testing.allocator.free(text);
                found_last = found_last or std.mem.indexOf(u8, text, "sticky-last.txt") != null;
                found_first = found_first or std.mem.indexOf(u8, text, "sticky-first.txt") != null;
            }
            try testing.expect(found_last);
            try testing.expect(!found_first);
        }

        test "View: MultiDiffEditorWidget repaints after rapid input switches" {
            const stale = try textItem("/stale-a.txt", "stale\nold", "STALE\nOLD");
            defer stale.release();
            const middle = try textItem("/middle-b.txt", "middle\nold", "MIDDLE\nOLD");
            defer middle.release();
            const fresh = try textItem("/fresh-c.txt", "fresh\nnew", "FRESH\nNEW");
            defer fresh.release();
            var f: Fixture = .{};
            try f.init(&.{stale}, .noCardsNonCompact, 80, 8);
            defer f.deinit();
            _ = try f.draw(80, 8);
            try f.documents.setDocuments(.{ .items = &.{middle} });
            try f.documents.setDocuments(.{ .items = &.{fresh} });
            const grid = try f.draw(80, 8);
            var found_fresh = false;
            var found_stale = false;
            var found_middle = false;
            for (0..8) |row| {
                const text = try grid.rowText(testing.allocator, row);
                defer testing.allocator.free(text);
                found_fresh = found_fresh or std.mem.indexOf(u8, text, "fresh-c.txt") != null;
                found_stale = found_stale or std.mem.indexOf(u8, text, "stale-a.txt") != null;
                found_middle = found_middle or std.mem.indexOf(u8, text, "middle-b.txt") != null;
            }
            try testing.expect(found_fresh);
            try testing.expect(!found_stale);
            try testing.expect(!found_middle);
            try testing.expectEqual(@as(usize, 1), f.vm.items().len);
            try testing.expect(f.widget.impl.bindingFor(f.vm.items()[0]) != null);
        }
    };
}
