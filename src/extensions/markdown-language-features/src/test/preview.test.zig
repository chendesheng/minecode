// Mounted integration coverage for extensions/markdown-language-features/src/test/preview.test.ts.
// Terminal previews use editor tabs and the window document in place of webviews.
const std = @import("std");
const ui = @import("ui");
const time_compat = @import("../../../../vs/base/common/timeCompat.zig");
const terminal_markdown_preview = @import("../preview/previewTerminal.zig");
const fixture = @import("../../../../vs/workbench/test/browser/workbenchTestServices.zig");
const seedFile = fixture.seedFile;
const seedBinary = fixture.seedBinary;
const test_png_1x1 = fixture.test_png_1x1;

pub fn Tests(comptime terminal_workbench: type, comptime createView: anytype) type {
    const Workbench = terminal_workbench.TerminalWorkbench;
    const TestWindow = fixture.TestWindow(Workbench, createView);
    const renderFrame = terminal_workbench.renderFrame;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    const dispatchDomPointer = TestWindow.dispatchDomPointer;
    const pumpOpenForTests = TestWindow.pumpOpenForTests;
    const chooseContextMenuItem = TestWindow.chooseContextMenuItem;
    return struct {
        test "Workbench: markdown reopen commands replace selected tabs and retain their inputs" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const a = try seedFile(allocator, io, &tmp, "first.md", "# First");
            defer allocator.free(a);
            const b = try seedFile(allocator, io, &tmp, "second.md", "# Second");
            defer allocator.free(b);
            const c = try seedFile(allocator, io, &tmp, "third.md", "# Third");
            defer allocator.free(c);
            const window = try TestWindow.init(allocator, io, &.{ a, b, c }, 90, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.group_actions.activateIndex(0);
            const pane = wb.activePane().?;
            const first = pane.activeTab().?;
            const second = pane.tabs.items[1];
            const third = pane.tabs.items[2];
            const input = first.input;
            try pane.group.model.setSelection(input, &.{second.input});
            try std.testing.expect(try wb.commands.platform.execute("markdown.reopenAsPreview"));
            try std.testing.expect(first.markdown_preview != null and second.markdown_preview != null);
            try std.testing.expect(third.markdown_preview == null);
            try std.testing.expect(try wb.commands.platform.execute("markdown.reopenAsSource"));
            try std.testing.expect(first.markdown_preview == null and second.markdown_preview == null);
            try std.testing.expect(pane.activeTab().?.input == input);
            try std.testing.expectEqual(3, pane.group.model.count());
        }

        test "Workbench: markdown preview toggle changes the current editor in place" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "preview.md", "# Title\n\nHello **world**\n");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 14);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            const pane = workbench.activePane().?;
            const tab = pane.activeTab().?;
            try std.testing.expect(tab.isMarkdown());

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(2, pane.toolbar_hits.items.len);
            const hit = pane.toolbar_hits.items[0];
            try std.testing.expectEqualStrings("markdown.showPreviewToSide", hit.id);
            try std.testing.expectEqualStrings("markdown.reopenAsPreview", pane.toolbar_hits.items[1].id);
            const row = pane.rect.y.snap();
            const grid = workbench.ui_window.grid();
            try std.testing.expectEqual(@as(u32, 0x25EB), grid.cluster[grid.index(hit.start + 1, row)]);
            try std.testing.expectEqual(@as(u32, 0x2315), grid.cluster[grid.index(hit.start + 2, row)]);

            try workbench.markdown_previews.togglePreview(pane);
            try std.testing.expect(tab.markdown_preview != null);
            try std.testing.expectEqual(@as(usize, 1), workbench.groupCount());
            try std.testing.expectEqualStrings("markdown.reopenAsSource", pane.title_control.primaryActions()[0].id());

            var close_key = ui.KeyEvent{ .key = .{ .char = 'v' }, .mods = .{ .ctrl = true, .shift = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &close_key));
            try std.testing.expect(tab.markdown_preview == null);
            try std.testing.expect(dispatchWindowKey(workbench, &close_key));
            try std.testing.expect(tab.markdown_preview != null);
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "Title") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "world") != null);

            const preview_surface = workbench.ui_window;
            var saw_title = false;
            var saw_world = false;
            var preview_row: usize = 0;
            while (preview_row < preview_surface.grid().rows) : (preview_row += 1) {
                const text = try preview_surface.grid().rowText(allocator, preview_row);
                defer allocator.free(text);
                if (std.mem.indexOf(u8, text, "Title") != null) saw_title = true;
                if (std.mem.indexOf(u8, text, "world") != null) saw_world = true;
            }
            try std.testing.expect(saw_title);
            try std.testing.expect(saw_world);
        }

        // Use the presented box so the real window resolves the group and target.
        fn previewPointer(wb: *Workbench, preview: *terminal_markdown_preview.MarkdownPreview, sample: ui.MouseEvent) !void {
            const rect = preview.body.element.?.boundingRect();
            var event = sample;
            event.x += rect.x.snap();
            event.y += rect.y.snap();
            try dispatchWindowPointer(wb, event);
        }

        fn clickMarkdownLink(wb: *Workbench, href: []const u8) !void {
            const tab = wb.activeTab().?;
            const preview = terminal_markdown_preview.fromTab(tab).?;
            var frame: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            for (preview.document.?.links) |link| {
                if (!std.mem.eql(u8, href, link.href)) continue;
                var event = ui.MouseEvent{ .kind = .down, .button = .left, .x = 1 + link.start, .y = link.row - preview.scroll };
                try previewPointer(wb, preview, event);
                event.kind = .up;
                try previewPointer(wb, preview, event);
                return;
            }
            return error.LinkNotRendered;
        }

        fn waitForMarkdownLink(wb: *Workbench) !void {
            const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (terminal_markdown_preview.fromTab(wb.activeTab().?)) |preview| {
                if (preview.pending_link == null) break;
                if (time_compat.milliTimestamp(std.testing.io) >= deadline) return error.LinkNavigationTimeout;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                try std.testing.io.sleep(.fromMilliseconds(1), .awake);
            }
            pumpOpenForTests(wb);
        }

        test "Workbench: markdown preview link follows relative files and fragments from both preview types" {
            const text_files = @import("../../../../vs/workbench/services/textfile/common/textFileService.zig");
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedBinary(a, io, &tmp, "README.md", "| Docs |\n| --- |\n| [Usage](guide%20file#usage) |");
            defer a.free(path);
            var content: std.Io.Writer.Allocating = .init(a);
            defer content.deinit();
            for (0..25) |_| try content.writer.writeAll("before\n\n");
            try content.writer.writeAll("# Usage\n\n[license](LICENSE#L2)\n\n");
            for (0..25) |_| try content.writer.writeAll("after\n\n");
            const guide = try seedBinary(a, io, &tmp, "guide file.md", content.written());
            defer a.free(guide);
            const license = try seedBinary(a, io, &tmp, "LICENSE", "one\ntwo\n");
            defer a.free(license);
            for ([_]bool{ false, true }) |side| {
                const window = try TestWindow.init(a, io, &.{path}, 100, 18);
                defer window.deinit();
                const wb = window.workbench;
                if (side) try wb.markdown_previews.openDynamicPreview(true) else try wb.markdown_previews.togglePreview(wb.activePane().?);
                const panel = wb.activeTab().?;
                try clickMarkdownLink(wb, "guide%20file#usage");
                try waitForMarkdownLink(wb);
                const target = wb.activeTab().?;
                if (side) try std.testing.expectEqual(panel, target);
                const preview = terminal_markdown_preview.fromTab(target) orelse return error.ExpectedPreview;
                try std.testing.expect(text_files.samePath(a, io, guide, preview.source_document.path));
                try std.testing.expectEqual(@as(usize, @intFromFloat(preview.document.?.anchorElement("usage").?.top)), preview.scroll);
                const before = preview.scroll;
                try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .up }));
                try std.testing.expectEqual(before - 1, preview.scroll);
                try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .down }));
                try std.testing.expectEqual(before, preview.scroll);
                try clickMarkdownLink(wb, "LICENSE#L2");
                try waitForMarkdownLink(wb);
                try std.testing.expect(text_files.samePath(a, io, license, wb.activeTab().?.editor.path));
                try std.testing.expectEqual(@as(usize, 2), wb.activeTab().?.editor.modelCursorPosition().lineNumber);
            }
        }

        test "Workbench: markdown preview sends external README links to the opener" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const notes = "https://example.org/releases?from=README&view=full#latest";
            const badge = "https://example.org/releases?ref=badge#latest";
            const path = try seedFile(a, io, &tmp, "README.md", "[Release notes](" ++ notes ++ ")\n\n[![Release](badge.svg)](" ++ badge ++ ")");
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 80, 15);
            defer window.deinit();
            const wb = window.workbench;
            try wb.markdown_previews.togglePreview(wb.activePane().?);
            const Capture = struct {
                expected: []const u8,
                calls: usize = 0,
                fn open(ctx: *anyopaque, url: []const u8, options: @import("../../../../vs/platform/opener/common/opener.zig").OpenOptions) !void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    try std.testing.expect(!options.allow_commands);
                    try std.testing.expectEqualStrings(self.expected, url);
                    self.calls += 1;
                }
            };
            var opened: Capture = .{ .expected = notes };
            const opener = @import("../../../../vs/platform/opener/common/opener.zig").IOpenerService{ .context = &opened, .open_url = Capture.open };
            wb.markdown_previews.link_host.opener = &opener;
            try clickMarkdownLink(wb, notes);
            try std.testing.expectEqual(@as(usize, 1), opened.calls);
            opened.expected = badge;
            try clickMarkdownLink(wb, badge);
            try std.testing.expectEqual(@as(usize, 2), opened.calls);
        }

        test "Workbench: markdown preview links honor inEditor and commands stay inert" {
            const text_files = @import("../../../../vs/workbench/services/textfile/common/textFileService.zig");
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedBinary(a, io, &tmp, "README.md", "[command](command:workbench.action.closeActiveEditor) [Guide](guide.md#usage)");
            defer a.free(path);
            const guide = try seedBinary(a, io, &tmp, "guide.md", "First\n\n# Usage\n");
            defer a.free(guide);
            const window = try TestWindow.init(a, io, &.{path}, 100, 20);
            defer window.deinit();
            const wb = window.workbench;
            const settings = try seedBinary(a, io, &tmp, "settings.json", "{}");
            defer a.free(settings);
            try wb.setUserSettingsPaths(&.{settings});
            try wb.setUserConfigurationValue("markdown.preview.openMarkdownLinks", .{ .string = "inEditor" });
            try wb.markdown_previews.togglePreview(wb.activePane().?);
            try clickMarkdownLink(wb, "command:workbench.action.closeActiveEditor");
            try std.testing.expectEqualStrings(path, wb.activeTab().?.editor.path);
            try clickMarkdownLink(wb, "guide.md#usage");
            try waitForMarkdownLink(wb);
            try std.testing.expect(wb.activeTab().?.markdown_preview == null);
            try std.testing.expect(text_files.samePath(a, io, guide, wb.activeTab().?.editor.path));
            try std.testing.expectEqual(@as(usize, 3), wb.activeTab().?.editor.modelCursorPosition().lineNumber);
        }

        test "Workbench: markdown preview title action is absent for plain text" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "plain.txt", "plain\n");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 50, 10);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const pane = workbench.activePane().?;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(0, pane.toolbar_hits.items.len);
            try workbench.markdown_previews.togglePreview(pane);
            try std.testing.expect(pane.activeTab().?.markdown_preview == null);
        }

        test "Workbench: markdown preview follows editor scroll and can reveal the editor" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            var body: std.Io.Writer.Allocating = .init(allocator);
            defer body.deinit();
            var line: usize = 0;
            while (line < 80) : (line += 1) {
                try body.writer.print("paragraph {d}\n\n", .{line});
            }
            const path = try seedFile(allocator, io, &tmp, "scroll.md", body.written());
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 18);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const pane = workbench.activePane().?;
            const tab = pane.activeTab().?;
            try workbench.markdown_previews.openDynamicPreview(true);
            const preview_tab = workbench.activeTab().?;
            try std.testing.expect(preview_tab.markdown_preview != null);

            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(workbench, &frame.writer);
            _ = tab.editor.setTopViewLine(31);
            const preview = terminal_markdown_preview.fromTab(preview_tab).?;
            const monitor_due = preview.monitor.due_ms;
            while (workbench.window_events.nextTimeout(monitor_due, 1) == 0) _ = workbench.window_events.dispatch(monitor_due);
            try std.testing.expect(preview.scroll > 0);
            // The monitor callback starts a second timer to re-enable preview input.
            const wheel_time = if (preview.scroll_disabled_timer.pending) |timer| @max(monitor_due, timer.deadline_ms) else monitor_due;
            while (workbench.window_events.nextTimeout(wheel_time, 1) == 0) _ = workbench.window_events.dispatch(wheel_time);

            const before = tab.editor.topViewLine();
            const wheel = ui.MouseEvent{
                .kind = .wheel,
                .x = 2,
                .y = 1,
                .delta_y = 20,
            };
            try previewPointer(workbench, preview, wheel);
            try std.testing.expect(tab.editor.topViewLine() != before);
        }

        test "Workbench: markdown preview shows displayable images" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const image_path = try seedBinary(allocator, io, &tmp, "shot.png", &test_png_1x1);
            defer allocator.free(image_path);
            const markdown_path = try seedFile(allocator, io, &tmp, "with-image.md", "# Title\n\n![shot](shot.png)\n");
            defer allocator.free(markdown_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{markdown_path}, 70, 18);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const pane = workbench.activePane().?;
            const tab = pane.activeTab().?;
            try workbench.markdown_previews.togglePreview(pane);
            try std.testing.expect(tab.markdown_preview != null);

            // Without placeholder support the alt text is preserved and no image is
            // loaded into the document.
            var plain: std.Io.Writer.Allocating = .init(allocator);
            defer plain.deinit();
            try renderFrame(workbench, &plain.writer);
            try std.testing.expectEqual(@as(usize, 0), terminal_markdown_preview.fromTab(tab).?.document.?.images.len);
            var saw_alt = false;
            const preview_surface = workbench.ui_window;
            var alt_row: usize = 0;
            while (alt_row < preview_surface.grid().rows) : (alt_row += 1) {
                const text = try preview_surface.grid().rowText(allocator, alt_row);
                defer allocator.free(text);
                if (std.mem.indexOf(u8, text, "shot") != null) saw_alt = true;
            }
            try std.testing.expect(saw_alt);

            terminal_workbench.setImageProtocol(workbench, .unicode_placeholders);
            terminal_workbench.setCellPixelSize(workbench, 8, 16);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            // The workbench loads preview images on its background I/O pool.
            for (0..2000) |_| {
                while (workbench.window_events.nextTimeout(time_compat.milliTimestamp(std.testing.io), 1) == 0) _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                try renderFrame(workbench, &out.writer);
                if (std.mem.indexOf(u8, out.written(), "\u{10EEEE}") != null) break;
                io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "\u{10EEEE}") != null);

            const preview = terminal_markdown_preview.fromTab(tab).?;
            try std.testing.expect(preview.document != null);
            try std.testing.expectEqual(@as(usize, 1), preview.document.?.images.len);

            // The placement is published as an `img` element whose explicit size is
            // the reserved grid; its source loads through the surface image store and
            // the ui painter writes the placeholder cells.
            const placement = preview.document.?.images[0];
            try std.testing.expectEqualStrings("shot.png", placement.url);
            try std.testing.expect(preview.images.entryForSrc("shot.png") != null);
            const preview_tree = preview.content_root.?;
            const ImgWalker = struct {
                fn collect(root_node: *ui.Node, count: *usize, tree_x: f64, p: anytype) !void {
                    var child = root_node.firstChild();
                    while (child) |node| : (child = node.next) {
                        if (node.isElement() and node.tag() == .img) {
                            count.* += 1;
                            const rect = node.boundingRect();
                            try std.testing.expectEqual(tree_x + @as(f64, @floatFromInt(1 + p.col)), rect.floatX());
                            try std.testing.expectEqual(@as(f64, @floatFromInt(p.cols)), rect.floatW());
                            try std.testing.expectEqual(@as(f64, @floatFromInt(p.rows)), rect.floatH());
                        }
                        try collect(node, count, tree_x, p);
                    }
                }
            };
            var image_nodes: usize = 0;
            try ImgWalker.collect(preview_tree, &image_nodes, preview_tree.boundingRect().floatX(), placement);
            try std.testing.expectEqual(@as(usize, 1), image_nodes);
        }

        fn findRenderedText(wb: *Workbench, preview: *terminal_markdown_preview.MarkdownPreview, needle: []const u8) !?struct { x: usize, y: usize } {
            const grid = wb.ui_window.grid();
            const origin = preview.body.element.?.boundingRect();
            for (0..preview.height) |row| {
                const start = grid.index(origin.x.snap(), origin.y.snap() + row);
                const slice = grid.cluster[start..][0..preview.width];
                for (0..slice.len -| needle.len) |col| {
                    var ok = true;
                    for (needle, 0..) |ch, index| {
                        if (slice[col + index] != ch) {
                            ok = false;
                            break;
                        }
                    }
                    if (ok) return .{ .x = col, .y = row };
                }
            }
            return null;
        }

        fn hasContextMenuItem(wb: *Workbench, label: []const u8) bool {
            const menu = wb.context_menu_service.current orelse return false;
            for (menu.items.items) |item| {
                if (std.mem.eql(u8, item.label, label)) return true;
            }
            return false;
        }

        test "Workbench: markdown preview context menu copies selection and offers image actions" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const image_path = try seedBinary(allocator, io, &tmp, "shot.png", &test_png_1x1);
            defer allocator.free(image_path);
            const path = try seedFile(allocator, io, &tmp, "menu.md", "# Heading\n\nHello world\n\n[Docs](https://example.com/docs)\n\n![shot](shot.png)\n");
            defer allocator.free(path);

            for ([_]bool{ false, true }) |dynamic| {
                const window = try TestWindow.init(allocator, io, &.{path}, 100, 18);
                defer window.deinit();
                const wb = window.workbench;
                if (dynamic) {
                    try wb.markdown_previews.openDynamicPreview(true);
                } else {
                    try wb.markdown_previews.togglePreview(wb.activePane().?);
                }
                const preview = terminal_markdown_preview.fromTab(wb.activeTab().?).?;
                var frame: std.Io.Writer.Allocating = .init(allocator);
                defer frame.deinit();
                try renderFrame(wb, &frame.writer);

                const text = (try findRenderedText(wb, preview, "Hello")) orelse return error.MissingPreviewText;
                try previewPointer(wb, preview, .{ .kind = .down, .button = .left, .x = text.x, .y = text.y });
                try previewPointer(wb, preview, .{ .kind = .move, .button = .left, .x = text.x + 5, .y = text.y });
                try previewPointer(wb, preview, .{ .kind = .up, .button = .left, .x = text.x + 5, .y = text.y });
                try previewPointer(wb, preview, .{ .kind = .down, .button = .right, .x = text.x + 1, .y = text.y });
                try std.testing.expect(wb.context_menu_service.current != null);
                try std.testing.expect(hasContextMenuItem(wb, "Cut"));
                try std.testing.expect(hasContextMenuItem(wb, "Copy"));
                try std.testing.expect(hasContextMenuItem(wb, "Paste"));
                try chooseContextMenuItem(wb, "Copy");
                try std.testing.expectEqualStrings("Hello", wb.clipboard_service.text.?);

                const Opened = struct {
                    calls: usize = 0,
                    fn open(ctx: *anyopaque, url: []const u8, options: @import("../../../../vs/platform/opener/common/opener.zig").OpenOptions) !void {
                        const self: *@This() = @ptrCast(@alignCast(ctx));
                        try std.testing.expect(!options.allow_commands);
                        try std.testing.expectEqualStrings("https://example.com/docs", url);
                        self.calls += 1;
                    }
                };
                var opened: Opened = .{};
                const opener = @import("../../../../vs/platform/opener/common/opener.zig").IOpenerService{ .context = &opened, .open_url = Opened.open };
                wb.markdown_previews.link_host.opener = &opener;
                const link = (try findRenderedText(wb, preview, "Docs")) orelse return error.MissingPreviewLink;
                try previewPointer(wb, preview, .{ .kind = .down, .button = .right, .x = link.x + 1, .y = link.y });
                try std.testing.expect(wb.context_menu_service.current != null);
                try std.testing.expect(hasContextMenuItem(wb, "Open Link"));
                try std.testing.expect(hasContextMenuItem(wb, "Copy Link"));
                try chooseContextMenuItem(wb, "Copy Link");
                try std.testing.expectEqualStrings("https://example.com/docs", wb.clipboard_service.text.?);
                try previewPointer(wb, preview, .{ .kind = .down, .button = .right, .x = link.x + 1, .y = link.y });
                try chooseContextMenuItem(wb, "Open Link");
                try std.testing.expectEqual(@as(usize, 1), opened.calls);

                const image = (try findRenderedText(wb, preview, "shot")) orelse return error.MissingPreviewImage;
                try previewPointer(wb, preview, .{ .kind = .down, .button = .right, .x = image.x + 1, .y = image.y });
                try std.testing.expect(wb.context_menu_service.current != null);
                try std.testing.expect(hasContextMenuItem(wb, "Copy Image"));
                try std.testing.expect(hasContextMenuItem(wb, "Open Image"));
                try std.testing.expect(!hasContextMenuItem(wb, "Paste"));
                try chooseContextMenuItem(wb, "Copy Image");
                try std.testing.expectEqualStrings("shot.png", wb.clipboard_service.text.?);
            }
        }

        test "Workbench: markdown preview to the side uses an ordinary editor group and sash" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "source.md", "# First");
            defer allocator.free(path);
            const other = try seedFile(allocator, io, &tmp, "other.md", "# Second");
            defer allocator.free(other);

            for ([_]bool{ false, true }) |borders| {
                const wb_window = try TestWindow.init(allocator, io, &.{path}, 100, 22);
                const wb = wb_window.workbench;
                defer wb_window.deinit();
                wb.setCellBorders(borders);
                const source_group = wb.activePane().?;
                const source = source_group.activeTab().?;
                var out: std.Io.Writer.Allocating = .init(allocator);
                defer out.deinit();
                try renderFrame(wb, &out.writer);
                const action = source_group.toolbar_hits.items[0];
                try std.testing.expectEqualStrings("markdown.showPreviewToSide", action.id);
                var click = ui.MouseEvent{ .kind = .down, .button = .left, .x = action.start, .y = source_group.rect.y.snap() };
                try std.testing.expect(dispatchDomPointer(wb, &click));
                try std.testing.expectEqual(@as(usize, 2), wb.groupCount());
                const target = wb.activePane().?;
                const preview = target.activeTab().?;
                try std.testing.expect(target != source_group and preview != source);
                try std.testing.expectEqualStrings("Preview source.md", preview.input.getName());
                try std.testing.expectEqualStrings("markdown.preview", preview.input.editor_id.?);
                try std.testing.expect(source.markdown_preview == null);
                try std.testing.expectEqual(source.editor, terminal_markdown_preview.fromTab(preview).?.editor);
                const boundary = source_group.rect.right().snap();
                const y = source_group.rect.y.snap() + source_group.chromeHeight() + 1;
                try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = boundary, .y = y });
                try std.testing.expect(wb.part.active_sash == wb.part.root);
                try dispatchWindowPointer(wb, .{ .kind = .move, .x = boundary + 6, .y = y });
                try dispatchWindowPointer(wb, .{ .kind = .up, .x = boundary + 6, .y = y });
                try std.testing.expectEqual(boundary + 6, source_group.rect.right().snap());
                try renderFrame(wb, &out.writer);
                try std.testing.expectEqual(target.rect.w.snap(), terminal_markdown_preview.fromTab(preview).?.width);

                try wb.commands.execute("markdown.showSource");
                try std.testing.expectEqual(source_group, wb.activePane().?);
                try source.editor.insertText("LiveEdit");
                while (wb.window_events.nextTimeout(time_compat.milliTimestamp(std.testing.io) + 350, 1) == 0) _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io) + 350);
                try renderFrame(wb, &out.writer);
                const rendered = try terminal_markdown_preview.fromTab(preview).?.body.element.?.textContentAlloc(allocator);
                defer allocator.free(rendered);
                try std.testing.expect(std.mem.indexOf(u8, rendered, "LiveEdit") != null);
                try wb.openPath(other);
                try std.testing.expectEqualStrings("Preview other.md", preview.input.getName());
                try wb.commands.execute("markdown.showPreviewToSide");
                try std.testing.expectEqual(preview, wb.activeTab().?);
                try std.testing.expectEqual(@as(usize, 1), target.count());
                // Closing the active source retargets the unlocked panel to the
                // remaining Markdown tab, just like selecting it explicitly.
                try wb.markdown_previews.showSource();
                _ = try wb.closeActive();
                wb.service.activateGroup(target.group);
                try wb.commands.execute("workbench.action.focusActiveEditorGroup");
                try std.testing.expectEqualStrings("Preview source.md", preview.input.getName());
                try wb.markdown_previews.showSource();
                try std.testing.expect(wb.activeTab().?.file_input != null);
                wb.service.activateGroup(target.group);
                try wb.commands.execute("workbench.action.focusActiveEditorGroup");
                _ = try wb.closeActive();
                try std.testing.expectEqual(@as(usize, 1), wb.groupCount());
                try std.testing.expect(wb.activeTab().?.isMarkdown());
            }
        }

        test "Workbench: markdown side preview reuses a group below and survives closing its only source" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "persist.md", "# Heading");
            defer allocator.free(path);
            const wb_window = try TestWindow.init(allocator, io, &.{path}, 100, 32);
            const wb = wb_window.workbench;
            defer wb_window.deinit();
            const settings = try seedFile(allocator, io, &tmp, "settings.json", "{\"workbench.editor.openSideBySideDirection\":\"down\"}");
            defer allocator.free(settings);
            try wb.setUserSettingsPaths(&.{settings});
            const source_group = wb.activePane().?;
            const below = try wb.group_actions.newEmptyGroup(.DOWN);
            wb.service.activateGroup(source_group.group);
            try wb.commands.execute("workbench.action.focusActiveEditorGroup");
            const ctrl_k = ui.KeyEvent{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } };
            const v = ui.KeyEvent{ .key = .{ .char = 'v' } };
            try std.testing.expect(dispatchWindowKey(wb, &ctrl_k));
            try std.testing.expect((try wb.window_keybindings.get()).inChordMode());
            try std.testing.expect(dispatchWindowKey(wb, &v));
            try std.testing.expectEqualStrings("markdown.showPreviewToSide", (try wb.window_keybindings.get()).lastCommand() orelse "<none>");
            try std.testing.expectEqual(below, wb.activePane().?);
            try std.testing.expectEqual(@as(usize, 2), wb.groupCount());
            const preview = wb.activeTab().?;
            try wb.markdown_previews.showSource();
            const document = wb.activeTab().?.editor.model;
            _ = try wb.closeActive();
            try std.testing.expectEqual(@as(usize, 1), wb.groupCount());
            try std.testing.expectEqual(preview, wb.activeTab().?);
            try std.testing.expectEqual(document, terminal_markdown_preview.fromTab(preview).?.source_document.model);
            try wb.markdown_previews.showSource();
            try std.testing.expect(wb.activeTab().?.isMarkdown());
            try std.testing.expectEqual(document, wb.activeTab().?.editor.model);
        }

        test "Workbench: markdown preview wordWrap ignores transient editor toggles" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "toggle.md",
                \\```
                \\alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu
                \\```
            );
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 96, 18);
            defer window.deinit();
            const wb = window.workbench;
            try wb.markdown_previews.openDynamicPreview(true);
            const preview = terminal_markdown_preview.fromTab(wb.activeTab().?).?;
            try wb.markdown_previews.showSource();
            const source = wb.activeTab().?.editor;
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            const alt_z = ui.KeyEvent{ .key = .{ .char = 'z' }, .mods = .{ .alt = true } };
            const before = source.viewLineCount();
            try std.testing.expect(preview.mounted.?.code_blocks.items[0].code.boundingRect().h.snap() > 1);
            try std.testing.expect(dispatchWindowKey(wb, &alt_z));
            try renderFrame(wb, &frame.writer);
            try std.testing.expect(source.viewLineCount() < before);
            try std.testing.expect(preview.mounted.?.code_blocks.items[0].code.boundingRect().h.snap() > 1);
        }

        test "Workbench: markdown preview wordWrap button toggles all code blocks" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const line = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu";
            const fence = "```\n" ++ line ++ "\n```";
            const path = try seedFile(allocator, io, &tmp, "buttons.md", fence ++ "\n\n" ++ fence ++ "\n\n" ++ line);
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 48, 21);
            defer window.deinit();
            const wb = window.workbench;
            wb.theme_controller.applyThemeSettings();
            try wb.markdown_previews.togglePreview(wb.activePane().?);
            const preview = terminal_markdown_preview.fromTab(wb.activeTab().?).?;
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);

            // Use the second block to turn off wrapping, then the first to restore it.
            for ([_]usize{ 1, 0 }, [_]u32{ '\u{f0bdf}', '\u{f05b6}' }) |index, glyph| {
                const block = preview.mounted.?.code_blocks.items[index];
                const copy = block.pre.firstChild().?.nextSibling().?;
                const button = copy.nextSibling() orelse return error.MissingWrapButton;
                try std.testing.expect(button.hasAttribute("data-code-block-wrap"));
                const rect = button.boundingRect();
                const x = rect.x.snap();
                const y = rect.y.snap();
                try std.testing.expectEqual(copy.boundingRect().x.snap(), x + rect.w.snap());
                try std.testing.expectEqual(copy.boundingRect().y.snap(), y);
                try std.testing.expectEqual(ui.Visibility.hidden, button.computedStyle().visibility);
                try dispatchWindowPointer(wb, .{ .kind = .move, .x = x, .y = y + 1 });
                try renderFrame(wb, &frame.writer);
                const grid = wb.ui_window.grid();
                try std.testing.expect(std.mem.indexOfScalar(u32, grid.cluster[grid.index(x, y)..][0..rect.w.snap()], glyph) != null);
                try dispatchWindowPointer(wb, .{ .kind = .move, .x = x, .y = y });
                try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = x, .y = y });
                try dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = x, .y = y });
                try renderFrame(wb, &frame.writer);

                try std.testing.expect(preview.options.word_wrap);
                try std.testing.expectEqual(2, preview.mounted.?.code_blocks.items.len);
                for (preview.mounted.?.code_blocks.items, preview.document.?.code_blocks) |mounted, projected| {
                    const expected: usize = if (index == 1) 1 else 2;
                    try std.testing.expectEqual(index == 1, mounted.scroll_view != null);
                    try std.testing.expectEqual(expected + 2, mounted.pre.boundingRect().h.snap());
                    try std.testing.expectEqual(expected, mounted.code.boundingRect().h.snap());
                    try std.testing.expectEqual(expected, projected.content_end_row - projected.content_start_row);
                    try std.testing.expectEqualStrings(line, mounted.text);
                }
                try std.testing.expect(preview.mounted.?.root.lastChild().?.boundingRect().h.snap() > 1);
            }
        }

        test "Workbench: markdown preview wordWrap respects the Markdown override" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const line = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu";
            const path = try seedFile(allocator, io, &tmp, "wrap.md", "```\n" ++ line ++ "\n```\n\n```\nshort\n```\n\n" ++ line);
            defer allocator.free(path);
            const settings = try seedFile(allocator, io, &tmp, "settings.json",
                \\{"editor.wordWrap":"on","[markdown]":{"editor.wordWrap":"off"}}
            );
            defer allocator.free(settings);
            const window = try TestWindow.init(allocator, io, &.{path}, 48, 18);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            try wb.markdown_previews.togglePreview(wb.activePane().?);
            const preview = terminal_markdown_preview.fromTab(wb.activeTab().?).?;
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            const block = preview.document.?.code_blocks[0];
            try std.testing.expectEqual(1, block.content_end_row - block.content_start_row);
            try std.testing.expectEqualStrings(line, block.text);
            const unwrapped = preview.mounted.?.code_blocks.items[0];
            const css = @import("../../../../vs/editor/common/markdown/markdown_css.zig");
            try std.testing.expect(!unwrapped.pre.hasClass(css.Class.markdown_word_wrap_pre));
            try std.testing.expectEqual(ui.WhiteSpace.pre, unwrapped.code.firstChild().?.computedStyle().white_space);
            try std.testing.expectEqual(1, unwrapped.code.boundingRect().h.snap());
            const prose = preview.mounted.?.root.lastChild().?;
            try std.testing.expect(prose.boundingRect().h.snap() > 1);

            try std.testing.expect(preview.mounted.?.code_blocks.items[1].scroll_view == null);
            const view = unwrapped.scroll_view orelse return error.MissingCodeScrollView;
            const thumb = view.horizontal_thumb orelse return error.MissingCodeScrollbar;
            const track = view.horizontal_track.?.boundingRect();
            const bar_y = track.y.snap();
            try std.testing.expectEqual(unwrapped.code.boundingRect().y.snap() + 1, bar_y);
            const start = thumb.boundingRect().x.snap();
            const end = start + track.w.snap() - 1;
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = start, .y = bar_y });
            try dispatchWindowPointer(wb, .{ .kind = .move, .button = .left, .x = end, .y = bar_y });
            try dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = end, .y = bar_y });
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(view.maxScrollX(), view.scrollLeft());
            try std.testing.expect(view.scrollToX(0));

            // Shift+wheel is decoded as a horizontal wheel event by the terminal.
            const y = unwrapped.code.boundingRect().y.snap();
            try previewPointer(wb, preview, .{ .kind = .wheel, .delta_x = 100, .x = 5, .y = block.content_start_row });
            try renderFrame(wb, &frame.writer);
            const scrolled = try wb.ui_window.grid().rowText(allocator, y);
            defer allocator.free(scrolled);
            try std.testing.expect(std.mem.indexOf(u8, scrolled, "lambda mu") != null);
            try std.testing.expectEqual(0, preview.scroll);

            // VS Code maps every non-off mode to pre-wrap at the viewport width.
            const wrapped_settings = try seedFile(allocator, io, &tmp, "wrapped.json",
                \\{"editor.wordWrap":"off","[markdown]":{"editor.wordWrap":"wordWrapColumn","editor.wordWrapColumn":120}}
            );
            defer allocator.free(wrapped_settings);
            try wb.setUserSettingsPaths(&.{wrapped_settings});
            try std.testing.expect(preview.options.word_wrap);
            const due = time_compat.milliTimestamp(io) + 350;
            while (wb.window_events.nextTimeout(due, 1) == 0) _ = wb.window_events.dispatch(due);
            try renderFrame(wb, &frame.writer);
            const wrapped = preview.mounted.?.code_blocks.items[0];
            try std.testing.expectEqual(ui.WhiteSpace.pre_wrap, wrapped.code.firstChild().?.computedStyle().white_space);
            try std.testing.expect(wrapped.pre.hasClass(css.Class.markdown_word_wrap_pre));
            try std.testing.expectEqual(2, wrapped.code.boundingRect().h.snap());
            const updated = preview.document.?.code_blocks[0];
            try std.testing.expectEqual(2, updated.content_end_row - updated.content_start_row);
            try std.testing.expectEqualStrings(line, wrapped.text);
        }

        test "Workbench: configuration events update a mounted markdown preview" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "preview.md", "# Preview");
            defer allocator.free(path);
            const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
            defer allocator.free(settings);
            const window = try TestWindow.init(allocator, io, &.{path}, 60, 15);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            const pane = wb.activePane().?;
            try wb.markdown_previews.togglePreview(pane);
            const preview = terminal_markdown_preview.fromTab(pane.activeTab().?).?;
            try std.testing.expect(preview.options.scroll_preview_with_editor);
            try wb.setUserConfigurationValue("markdown.preview.scrollPreviewWithEditor", .{ .bool = false });
            try std.testing.expect(!preview.options.scroll_preview_with_editor);
            try wb.setUserConfigurationValue("markdown.preview.scrollPreviewWithEditor", null);
            try std.testing.expect(preview.options.scroll_preview_with_editor);
        }

        test "Workbench: markdown selection in rendered preview copies only rendered text" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "selection-preview.md", "Hello **world**!\n\nSecond line.");
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.markdown_previews.openDynamicPreview(true);
            const preview = terminal_markdown_preview.fromTab(wb.activeTab().?).?;
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 7, .y = 0 };
            const move: ui.MouseEvent = .{ .kind = .move, .button = .left, .x = 12, .y = 0 };
            var up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = 12, .y = 0 };
            try previewPointer(wb, preview, down);
            try previewPointer(wb, preview, move);
            try previewPointer(wb, preview, up);
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(preview, terminal_markdown_preview.fromTab(wb.activeTab().?).?);
            const copy: ui.KeyEvent = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
            try std.testing.expectEqual(preview.body.element, wb.ui_window.document().focusedElement());
            try std.testing.expect(dispatchWindowKey(wb, &copy));
            try std.testing.expectEqualStrings("world", wb.clipboard_service.text.?);
            const grid = wb.ui_window.grid();
            const origin = preview.body.element.?.boundingRect();
            try std.testing.expect(grid.bg[grid.index(origin.x.snap() + 7, origin.y.snap())] != grid.bg[grid.index(origin.x.snap() + 6, origin.y.snap())]);
            // A later plain click collapses the selection.
            down.x = 1;
            try previewPointer(wb, preview, down);
            up.x = 1;
            try previewPointer(wb, preview, up);
            try std.testing.expect(!preview.selection.selection.nonempty());
            try std.testing.expect(!wb.ui_window.document().text_selection.hasSelectionWithin(preview.body.element.?));
        }

        test "Workbench: markdown preview selects scrolled text and code blocks" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const readme =
                \\<div align="center">
                \\
                \\**VSCode editor in terminal.**
                \\
                \\</div>
                \\
                \\Line 1
                \\
                \\Line 2
                \\
                \\Line 3
                \\
                \\Line 4
                \\
                \\Line 5
                \\
                \\## Quick start
                \\
                \\```sh
                \\git clone https://example.org/repo.git
                \\cd repo
                \\```
            ;
            const path = try seedFile(a, io, &tmp, "README.md", readme);
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 80, 14);
            defer window.deinit();
            const wb = window.workbench;
            try wb.markdown_previews.openDynamicPreview(true);
            const preview = terminal_markdown_preview.fromTab(wb.activeTab().?).?;
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);

            // Scroll down so the code block is in view and scroll > 0.
            for (0..6) |_| {
                try previewPointer(wb, preview, .{ .kind = .wheel, .x = 4, .y = 2, .delta_y = 3 });
                try renderFrame(wb, &frame.writer);
            }
            try std.testing.expect(preview.scroll > 0);
            const grid = wb.ui_window.grid();
            const origin = preview.body.element.?.boundingRect();
            var git_row: ?usize = null;
            var git_col: ?usize = null;
            for (0..preview.height) |row| {
                const start_idx = grid.index(origin.x.snap(), origin.y.snap() + row);
                const slice = grid.cluster[start_idx..][0..preview.width];
                for (0..slice.len -| 9) |col| {
                    var ok = true;
                    for ("git clone", 0..) |ch, k| {
                        if (slice[col + k] != ch) {
                            ok = false;
                            break;
                        }
                    }
                    if (ok) {
                        git_row = row;
                        git_col = col;
                        break;
                    }
                }
                if (git_row != null) break;
            }
            const r = git_row orelse return error.MissingScrolledCodeRow;
            const c = git_col.?;
            try previewPointer(wb, preview, .{ .kind = .down, .button = .left, .x = c, .y = r });
            try previewPointer(wb, preview, .{ .kind = .move, .button = .left, .x = c + 9, .y = r });
            try previewPointer(wb, preview, .{ .kind = .up, .button = .left, .x = c + 9, .y = r });
            try renderFrame(wb, &frame.writer);
            const copy: ui.KeyEvent = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(wb, &copy));
            try std.testing.expectEqualStrings("git clone", wb.clipboard_service.text.?);
            const after = wb.ui_window.grid();
            try std.testing.expect(after.bg[after.index(origin.x.snap() + c, origin.y.snap() + r)] !=
                after.bg[after.index(origin.x.snap() + c + 10, origin.y.snap() + r)]);

            // Custom editor.selectionBackground applies to native DOM double/triple-click selection.
            wb.ui_window.document().text_selection.clear();
            preview.options.double_click_to_switch_to_editor = false;
            wb.copy_support.selection_background = .{ .r = 0x34, .g = 0x56, .b = 0x78 };
            try previewPointer(wb, preview, .{ .kind = .down, .button = .left, .x = c + 1, .y = r, .detail = 1 });
            try previewPointer(wb, preview, .{ .kind = .up, .button = .left, .x = c + 1, .y = r, .detail = 1 });
            try previewPointer(wb, preview, .{ .kind = .down, .button = .left, .x = c + 1, .y = r, .detail = 2 });
            try previewPointer(wb, preview, .{ .kind = .up, .button = .left, .x = c + 1, .y = r, .detail = 2 });
            try renderFrame(wb, &frame.writer);
            const themed = wb.ui_window.grid();
            const expected_bg = ui.cell.packColor(.{ .r = 0x34, .g = 0x56, .b = 0x78 });
            try std.testing.expectEqual(expected_bg, themed.bg[themed.index(origin.x.snap() + c, origin.y.snap() + r)]);
            try std.testing.expect(themed.bg[themed.index(origin.x.snap() + c + 5, origin.y.snap() + r)] != expected_bg);

            try previewPointer(wb, preview, .{ .kind = .down, .button = .left, .x = c + 1, .y = r, .detail = 3 });
            try previewPointer(wb, preview, .{ .kind = .up, .button = .left, .x = c + 1, .y = r, .detail = 3 });
            try renderFrame(wb, &frame.writer);
            const triple = wb.ui_window.grid();
            try std.testing.expectEqual(expected_bg, triple.bg[triple.index(origin.x.snap() + c, origin.y.snap() + r)]);
            try std.testing.expectEqual(expected_bg, triple.bg[triple.index(origin.x.snap() + c + 5, origin.y.snap() + r)]);
        }

        test "Workbench: markdown code blocks pad, reveal copy and flash copied code" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "code-preview.md", "# Code\n\n```zig\nconst x = 1;\n\nconst y = 2;\n```\n\nAfter\n");
            defer allocator.free(path);

            const window = try TestWindow.init(allocator, io, &.{path}, 40, 14);
            defer window.deinit();
            const wb = window.workbench;
            wb.theme_controller.applyThemeSettings();
            try wb.markdown_previews.togglePreview(wb.activePane().?);
            const preview = terminal_markdown_preview.fromTab(wb.activeTab().?).?;
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);

            const Find = struct {
                fn copyButton(root: *ui.Node) ?*ui.Node {
                    if (root.getAttribute("data-code-block-copy")) |value| {
                        if (std.mem.eql(u8, value, "true")) return root;
                    }
                    var child = root.firstChild();
                    while (child) |node| : (child = node.nextSibling()) if (copyButton(node)) |found| return found;
                    return null;
                }
            };

            const document = &preview.document.?;
            try std.testing.expectEqual(@as(usize, 1), document.code_blocks.len);
            const block = document.code_blocks[0];
            try std.testing.expectEqualStrings("const x = 1;\n\nconst y = 2;", block.text);
            const copy = Find.copyButton(preview.content_root.?) orelse return error.MissingCopyButton;
            try std.testing.expectEqual(ui.Visibility.hidden, copy.computedStyle().visibility);
            try std.testing.expect(std.mem.indexOfScalar(u32, wb.ui_window.grid().cluster, '\u{ebcc}') == null);

            // The button sits at the top-right corner of the padded code block.
            const container = copy.parent.?;
            try std.testing.expect(container.isTag(.pre));
            const code = container.firstChild().?;
            try std.testing.expect(code.isTag(.code));
            try std.testing.expectEqual(copy, code.nextSibling().?);
            const block_rect = container.boundingRect();
            const copy_rect = copy.boundingRect();
            try std.testing.expectEqual(block_rect.floatY(), copy_rect.floatY());
            try std.testing.expectEqual(block_rect.floatX() + block_rect.floatW() - 3, copy_rect.floatX());
            try std.testing.expectEqual(@as(f64, 2), copy_rect.floatW());
            try std.testing.expectEqual(@as(f64, 1), copy_rect.floatH());

            // Padding rows reserve one cell above and below the code text.
            const code_top = block.content_start_row - preview.scroll;
            const body_rect = preview.body.element.?.boundingRect();
            try std.testing.expectEqual(1, code_top -| (block.start_row -| preview.scroll));
            const top_row = try wb.ui_window.grid().rowText(allocator, body_rect.y.snap() + (block.start_row - preview.scroll));
            defer allocator.free(top_row);
            try std.testing.expectEqual(@as(usize, 0), std.mem.trim(u8, top_row, " ").len);
            const first_text = try wb.ui_window.grid().rowText(allocator, body_rect.y.snap() + code_top);
            defer allocator.free(first_text);
            try std.testing.expect(std.mem.indexOf(u8, first_text, "const x = 1;") != null);
            // One-cell padding: the first glyph starts two cells inside the pane.
            try std.testing.expectEqual(@as(u32, 'c'), wb.ui_window.grid().cluster[wb.ui_window.grid().index(body_rect.x.snap() + 2, body_rect.y.snap() + code_top)]);

            try dispatchWindowPointer(wb, .{ .kind = .move, .x = body_rect.x.snap() + 2, .y = body_rect.y.snap() + code_top });
            try renderFrame(wb, &frame.writer);
            const click_x = copy_rect.x.snap();
            const click_y = copy_rect.y.snap();
            const hovered = wb.ui_window.grid();
            const start = hovered.index(click_x, click_y);
            const glyph = start + (std.mem.indexOfScalar(u32, hovered.cluster[start..][0..2], '\u{ebcc}') orelse return error.MissingCopyIcon);
            const normal = hovered.fg[glyph];

            try dispatchWindowPointer(wb, .{ .kind = .move, .x = click_x, .y = click_y });
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = click_x, .y = click_y });
            try dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = click_x, .y = click_y });
            try std.testing.expectEqualStrings(block.text, wb.clipboard_service.text orelse return error.MissingClipboardText);
            try renderFrame(wb, &frame.writer);

            const flash = if (preview.selection.feedback) |feedback| feedback.colors.background else (ui.SelectionFlash.Colors{}).background;
            const grid = wb.ui_window.grid();
            try std.testing.expectEqual(ui.cell.packColor(flash), grid.bg[grid.index(body_rect.x.snap() + 2, body_rect.y.snap() + code_top)]);
            try std.testing.expectEqual(@as(u32, '\u{eab2}'), grid.cluster[glyph]);
            try std.testing.expectEqual(ui.cell.packColor(.{ .r = 0x73, .g = 0xc9, .b = 0x91 }), grid.fg[glyph]);

            // The row flash remounts the virtual block. Its end must not reset the check.
            preview.selection.flash.cancel();
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(u32, '\u{eab2}'), wb.ui_window.grid().cluster[glyph]);
            // A newly loaded grammar can also reparse the unchanged document.
            try preview.forceRefresh();
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(u32, '\u{eab2}'), wb.ui_window.grid().cluster[glyph]);
            // Moving from the button into the code stays inside the same pre.
            try dispatchWindowPointer(wb, .{ .kind = .move, .x = body_rect.x.snap() + 2, .y = body_rect.y.snap() + code_top });
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(u32, '\u{eab2}'), wb.ui_window.grid().cluster[glyph]);
            try dispatchWindowPointer(wb, .{ .kind = .move, .x = body_rect.x.snap() + 2, .y = body_rect.y.snap() });
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(u32, ' '), wb.ui_window.grid().cluster[glyph]);
            try dispatchWindowPointer(wb, .{ .kind = .move, .x = body_rect.x.snap() + 2, .y = body_rect.y.snap() + code_top });
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(u32, '\u{ebcc}'), wb.ui_window.grid().cluster[glyph]);
            try std.testing.expectEqual(normal, wb.ui_window.grid().fg[glyph]);
        }

        test "Workbench: find in a markdown preview highlights, navigates and keeps selection" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "find-preview.md", "# Alpha\n\nBeta alpha ALPHA\n\nTail");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 70, 16);
            defer window.deinit();
            const wb = window.workbench;
            const pane = wb.activePane().?;
            try wb.markdown_previews.togglePreview(pane);
            const preview = terminal_markdown_preview.fromTab(pane.activeTab().?).?;
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            try std.testing.expect(wb.context_keys.getValue("webviewFindWidgetEnabled").boolean);

            const ctrl_f = ui.KeyEvent{ .key = .{ .char = 'f' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(wb, &ctrl_f));
            try std.testing.expect(preview.findWidgetVisible());
            try std.testing.expect(preview.findWidgetFocused());
            try std.testing.expect(wb.context_keys.getValue("webviewFindWidgetVisible").boolean);
            try std.testing.expect(wb.context_keys.getValue("webviewFindWidgetFocused").boolean);
            const input_node = preview.find_widget.?.focusInputNode().?;
            try std.testing.expectEqual(input_node, wb.ui_window.document().focusedElement());

            for ("alpha") |character| {
                const key = ui.KeyEvent{ .key = .{ .char = character } };
                _ = dispatchWindowKey(wb, &key);
            }
            _ = preview.find_debounce_timer.tick(time_compat.milliTimestamp(io) + 1000);
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(usize, 3), preview.find_matches.items.len);
            try std.testing.expectEqual(@as(?usize, 0), preview.find_current);
            try std.testing.expectEqualStrings("alpha", preview.find_widget.?.inputValue());

            const grid = wb.ui_window.grid();
            const origin = preview.body.element.?.boundingRect();
            const base_bg = grid.bg[grid.index(origin.x.snap(), origin.y.snap())];
            const first_span = preview.find_matches.items[0].spans[0];
            const first_x = origin.x.snap() + 1 + first_span.start;
            const first_y = origin.y.snap() + first_span.row -| preview.scroll;
            const current_bg = grid.bg[grid.index(first_x, first_y)];
            try std.testing.expect(current_bg != base_bg);

            const enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(dispatchWindowKey(wb, &enter));
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(?usize, 1), preview.find_current);
            const second_span = preview.find_matches.items[1].spans[0];
            const second_x = origin.x.snap() + 1 + second_span.start;
            const second_y = origin.y.snap() + second_span.row -| preview.scroll;
            try std.testing.expectEqual(current_bg, grid.bg[grid.index(second_x, second_y)]);

            const shift_enter = ui.KeyEvent{ .key = .enter, .mods = .{ .shift = true } };
            try std.testing.expect(dispatchWindowKey(wb, &shift_enter));
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(?usize, 0), preview.find_current);

            const escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(dispatchWindowKey(wb, &escape));
            try renderFrame(wb, &frame.writer);
            try std.testing.expect(!preview.findWidgetVisible());
            try std.testing.expect(!wb.context_keys.getValue("webviewFindWidgetVisible").boolean);
            try std.testing.expect(!wb.context_keys.getValue("webviewFindWidgetFocused").boolean);
            try std.testing.expect(preview.find_matches.items.len == 0);
            const selected = try preview.selection.copyText(preview.document.?.rowSource(), allocator);
            defer allocator.free(selected);
            try std.testing.expectEqualStrings("Alpha", selected);

            // A source edit stops the active search, matching webview HTML
            // changes calling stopFind(false).
            try std.testing.expect(dispatchWindowKey(wb, &ctrl_f));
            for ("alpha") |character| {
                const key = ui.KeyEvent{ .key = .{ .char = character } };
                _ = dispatchWindowKey(wb, &key);
            }
            _ = preview.find_debounce_timer.tick(time_compat.milliTimestamp(io) + 1000);
            try std.testing.expect(preview.find_started);
            try pane.activeTab().?.editor.document.applyFileOperationContents("# Alpha\n\nUpdated alpha", false);
            _ = preview.refresh_timer.tick(time_compat.milliTimestamp(io) + 1000);
            try std.testing.expect(!preview.find_started);
            try std.testing.expect(preview.find_matches.items.len == 0);
            try std.testing.expect(preview.findWidgetVisible());
        }

        test "Workbench: dynamic markdown preview owns webview find while source uses editor find" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "dynamic-find.md", "# Title\n\nSearch target here");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 90, 20);
            defer window.deinit();
            const wb = window.workbench;
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            const source_tab = wb.activeTab().?;
            const ctrl_f = ui.KeyEvent{ .key = .{ .char = 'f' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(wb, &ctrl_f));
            const FindController = @import("../../../../vs/editor/contrib/find/browser/findController.zig").FindController;
            try std.testing.expect(source_tab.editor.getContribution(FindController).?.isOpen());
            try std.testing.expect(!wb.context_keys.getValue("webviewFindWidgetEnabled").boolean);

            const escape = ui.KeyEvent{ .key = .escape };
            _ = dispatchWindowKey(wb, &escape);
            try wb.markdown_previews.openDynamicPreview(true);
            const preview_tab = wb.activeTab().?;
            const preview = terminal_markdown_preview.fromTab(preview_tab).?;
            try renderFrame(wb, &frame.writer);
            try std.testing.expect(wb.context_keys.getValue("webviewFindWidgetEnabled").boolean);
            try std.testing.expect(dispatchWindowKey(wb, &ctrl_f));
            try std.testing.expect(preview.findWidgetVisible());
            for ("target") |character| {
                const key = ui.KeyEvent{ .key = .{ .char = character } };
                _ = dispatchWindowKey(wb, &key);
            }
            _ = preview.find_debounce_timer.tick(time_compat.milliTimestamp(io) + 1000);
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(usize, 1), preview.find_matches.items.len);
            try std.testing.expectEqual(@as(?usize, 0), preview.find_current);

            // Switching back to the source resets the active webview find keys.
            try wb.markdown_previews.showSource();
            try renderFrame(wb, &frame.writer);
            try std.testing.expect(!wb.context_keys.getValue("webviewFindWidgetEnabled").boolean);
            try std.testing.expect(!preview.findWidgetVisible());
            try std.testing.expect(!wb.activeTab().?.editor.getContribution(FindController).?.isOpen());
        }

        test "Workbench: markdown preview find scrolls to an offscreen match and matches case-insensitively" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "scroll-find.md", "# Top\n\nLine 1\n\nLine 2\n\nLine 3\n\nLine 4\n\nLine 5\n\nLine 6\n\nLine 7\n\nLine 8\n\nLine 9\n\nLine 10\n\nUnique Needle\n\nTail");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
            defer window.deinit();
            const wb = window.workbench;
            try wb.markdown_previews.openDynamicPreview(false);
            const preview = terminal_markdown_preview.fromTab(wb.activeTab().?).?;
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(usize, 0), preview.scroll);
            const ctrl_f = ui.KeyEvent{ .key = .{ .char = 'f' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(wb, &ctrl_f));
            for ("needle") |character| {
                const key = ui.KeyEvent{ .key = .{ .char = character } };
                _ = dispatchWindowKey(wb, &key);
            }
            _ = preview.find_debounce_timer.tick(time_compat.milliTimestamp(io) + 1000);
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(usize, 1), preview.find_matches.items.len);
            try std.testing.expect(preview.scroll > 0);
            const origin = preview.body.element.?.boundingRect();
            const match = preview.find_matches.items[0].spans[0];
            const screen_row = origin.y.snap() + match.row - preview.scroll;
            const row_text = try wb.ui_window.grid().rowText(allocator, screen_row);
            defer allocator.free(row_text);
            try std.testing.expect(std.mem.indexOf(u8, row_text, "Unique Needle") != null);
        }

        test "Workbench: markdown preview find controls click and sash drags" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "controls-find.md", "# Alpha\n\nAlpha beta alpha");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 70, 14);
            defer window.deinit();
            const wb = window.workbench;
            try wb.markdown_previews.togglePreview(wb.activePane().?);
            const preview = terminal_markdown_preview.fromTab(wb.activeTab().?).?;
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            const ctrl_f = ui.KeyEvent{ .key = .{ .char = 'f' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(wb, &ctrl_f));
            for ("alpha") |character| {
                const key = ui.KeyEvent{ .key = .{ .char = character } };
                _ = dispatchWindowKey(wb, &key);
            }
            _ = preview.find_debounce_timer.tick(time_compat.milliTimestamp(io) + 1000);
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(?usize, 0), preview.find_current);

            const widget = preview.find_widget.?;
            const next_rect = widget.base.button_nodes[1].?.boundingRect();
            const next_x = next_rect.x.snap();
            const next_y = next_rect.y.snap();
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = next_x, .y = next_y });
            try dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = next_x, .y = next_y });
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(?usize, 1), preview.find_current);

            const prev_rect = widget.base.button_nodes[0].?.boundingRect();
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = prev_rect.x.snap(), .y = prev_rect.y.snap() });
            try dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = prev_rect.x.snap(), .y = prev_rect.y.snap() });
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(@as(?usize, 0), preview.find_current);

            const sash_rect = widget.base.sash.?.boundingRect();
            const sash_x = sash_rect.x.snap();
            const sash_y = sash_rect.y.snap();
            const before_width = widget.base.bar_width;
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = sash_x, .y = sash_y });
            try dispatchWindowPointer(wb, .{ .kind = .move, .button = .left, .x = sash_x -| 5, .y = sash_y });
            try dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = sash_x -| 5, .y = sash_y });
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(before_width + 5, widget.base.bar_width);
            try std.testing.expect(widget.isVisible());

            const close_rect = widget.base.button_nodes[2].?.boundingRect();
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = close_rect.x.snap(), .y = close_rect.y.snap() });
            try dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = close_rect.x.snap(), .y = close_rect.y.snap() });
            try renderFrame(wb, &frame.writer);
            try std.testing.expect(!widget.isVisible());
        }
    };
}
