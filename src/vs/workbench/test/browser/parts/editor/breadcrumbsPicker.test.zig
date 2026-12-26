// Port of the file-picker decisions used by
// `src/vs/workbench/browser/parts/editor/breadcrumbsPicker.ts`.
//
// Painting is a `ui` DOM overlay (`renderDom`); the tests read the composited
// `ui.Window` grid, exactly like the context-menu and dialog tests.

const std = @import("std");
const ui = @import("ui");
const picker = @import("../../../../browser/parts/editor/breadcrumbsPicker.zig");
const FileElement = @import("../../../../browser/parts/editor/breadcrumbsModel.zig").FileElement;
const file_icon = @import("../../../../services/themes/browser/fileIconThemeData.zig");
const outline_mod = @import("../../../../services/outline/browser/outline.zig");
const list_service = @import("../../../../../platform/list/browser/listService.zig");
const abstract_tree = @import("../../../../../base/browser/ui/tree/abstractTree.zig");
const configuration_service_mod = @import("../../../../../platform/configuration/common/configurationService.zig");
const configuration_registry = @import("../../../../../platform/configuration/common/configurationRegistry.zig");
const inputDirectory = picker.inputDirectory;
const list = picker.list;
const freeEntries = picker.freeEntries;

fn findText(node: *ui.Node, needle: []const u8) ?*ui.Node {
    switch (node.kind()) {
        .text => {
            if (std.mem.eql(u8, node.textData(), needle)) return node;
        },
        .element => {
            var child = node.firstChild();
            while (child) |current| : (child = current.next) {
                if (findText(current, needle)) |found| return found;
            }
        },
    }
    return null;
}

test "breadcrumbsPicker: input directory and sorted children" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "picker");
    var file = try tmp.dir.createFile(io, "picker/b.txt", .{});
    file.close(io);
    try tmp.dir.createDirPath(io, "picker/a-dir");

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..root_len], "picker" });
    defer allocator.free(root);

    const file_path = try std.fs.path.join(allocator, &.{ root, "b.txt" });
    defer allocator.free(file_path);
    const file_element = FileElement{ .path = file_path, .kind = .FILE };
    try std.testing.expectEqualStrings(root, inputDirectory(&file_element));

    const entries = try list(allocator, io, root);
    defer freeEntries(allocator, entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expect(entries[0].is_dir);
    try std.testing.expectEqualStrings("a-dir", entries[0].name);
    try std.testing.expectEqualStrings("b.txt", entries[1].name);
}

test "breadcrumbsPicker: file tree expands folders inline" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "picker");
    try tmp.dir.createDirPath(io, "picker/a-dir");
    var nested = try tmp.dir.createFile(io, "picker/a-dir/nested.txt", .{});
    nested.close(io);
    var file = try tmp.dir.createFile(io, "picker/b.txt", .{});
    file.close(io);

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..root_len], "picker" });
    defer allocator.free(root);

    var surface = try ui.Window.init(allocator, .{ .cols = 40, .rows = 12 });
    defer surface.deinit();
    surface.document().setRoot(try surface.document().createElement(.div));

    const State = struct {
        var opened: usize = 0;
        fn open(_: *anyopaque, _: []const u8) !void {
            opened += 1;
        }
    };
    const json = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"iconDefinitions":{"_git":{}},"folderNamesExpanded":{"a-dir":"_git"}}
    , .{});
    defer json.deinit();
    var icons = file_icon.FileIconThemeData{ .theme = json.value };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const file_picker = try picker.FilePicker.init(allocator, .{
        .context = &icons,
        .io = io,
        .arena = arena.allocator(),
        .open_file = State.open,
        .file_icons = &icons,
    });
    defer file_picker.deinit();

    try file_picker.showDirectory(root, null);
    try std.testing.expectEqual(@as(usize, 2), file_picker.count());
    const folder = file_picker.tree.renderedItem(0).?;
    try std.testing.expect(folder.is_dir);
    file_picker.tree.setSelectionElement(folder);
    try std.testing.expect(file_picker.handleKey(&.{ .key = .right }));
    try std.testing.expectEqual(@as(usize, 3), file_picker.count());

    file_picker.anchor = .{ .start = 3, .end = 10, .cursor = 8 };
    try file_picker.renderDom(surface.document().root.?, false);
    try surface.paintFrame();
    const grid = surface.grid();
    try std.testing.expectEqual(@as(usize, 30), ui.cell.snap(file_picker.rect.w));
    try std.testing.expectEqual(@as(usize, 5), ui.cell.snap(file_picker.rect.h));
    // The overlay is anchored to the breadcrumb item's left edge and has a
    // continuous top border under the cursor.
    try std.testing.expectEqual(@as(usize, 3), ui.cell.snap(file_picker.rect.x));
    const frame_x = ui.cell.snap(file_picker.rect.x);
    const frame_y = ui.cell.snap(file_picker.rect.y);
    try std.testing.expectEqual(@as(u32, '─'), grid.cluster[grid.index(8, frame_y)]);

    // The DOM subtree has one frame and one text span per visible glyph/label.
    const layer = file_picker.rootNode() orelse return error.TestUnexpectedResult;
    const frame = layer.firstChild() orelse return error.TestUnexpectedResult;
    _ = frame.retain();
    defer frame.release();
    try std.testing.expect(frame.next == null);
    const icon_col = std.mem.indexOfScalar(u32, grid.cluster[grid.index(0, frame_y + 1)..][0..grid.cols], 0xE65D) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(frame_x + 3, icon_col);
    try std.testing.expectEqual(@as(u32, '▾'), grid.cluster[grid.index(frame_x + 1, frame_y + 1)]);
    const expanded_row = try grid.rowText(allocator, frame_y + 1);
    defer allocator.free(expanded_row);
    try std.testing.expect(std.mem.indexOf(u8, expanded_row, "\u{E65D} a-dir") != null);
    try std.testing.expect(findText(frame, "nested.txt") != null);
    try std.testing.expect(findText(frame, "b.txt") != null);
    try std.testing.expect(findText(frame, "▾") != null);

    // The selected row paints list.activeSelectionBackground; unselected rows
    // keep the menu background. Row 0 starts under the frame's top border.
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 4, .g = 57, .b = 94 }),
        grid.bg[grid.index(frame_x + 2, frame_y + 1)],
    );
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 37, .g = 37, .b = 38 }),
        grid.bg[grid.index(frame_x + 2, frame_y + 3)],
    );

    // Hovering the tree paints the ancestor guide under the parent's twistie
    // and the hovered row background.
    _ = file_picker.handleMouse(&.{ .kind = .move, .x = frame_x + 1, .y = frame_y + 2 });
    try file_picker.renderDom(surface.document().root.?, false);
    try surface.paintFrame();
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(frame_x + 1, frame_y + 2)]);
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 42, .g = 45, .b = 46 }),
        grid.bg[grid.index(frame_x + 1, frame_y + 2)],
    );

    try std.testing.expect(file_picker.handleKey(&.{ .key = .left }));
    try std.testing.expectEqual(@as(usize, 2), file_picker.count());
    icons.disabled = true;
    try file_picker.renderDom(surface.document().root.?, false);
    try surface.paintFrame();
    try std.testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(icon_col, frame_y + 1)]);

    // The painted twistie, not the indentation gutter, toggles the folder.
    try std.testing.expect(file_picker.handleMouse(&.{ .kind = .down, .button = .left, .x = frame_x + 1, .y = frame_y + 1 }));
    try std.testing.expectEqual(@as(usize, 3), file_picker.count());
    try file_picker.renderDom(surface.document().root.?, false);
    try std.testing.expect(file_picker.handleMouse(&.{ .kind = .down, .button = .left, .x = frame_x + 5, .y = frame_y + 2 }));
    try std.testing.expectEqual(@as(usize, 1), State.opened);
    try std.testing.expect(!file_picker.isVisible());
}

test "breadcrumbsPicker: dispatched DOM targets drive hover and activation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "picker/a-dir");
    var file = try tmp.dir.createFile(io, "picker/b.txt", .{});
    file.close(io);

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..root_len], "picker" });
    defer allocator.free(root);

    var surface = try ui.Window.init(allocator, .{ .cols = 40, .rows = 12 });
    defer surface.deinit();
    surface.document().setRoot(try surface.document().createElement(.div));

    const State = struct {
        var opened: usize = 0;
        fn open(_: *anyopaque, _: []const u8) !void {
            opened += 1;
        }
    };
    var context: u8 = 0;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const file_picker = try picker.FilePicker.init(allocator, .{
        .context = @ptrCast(&context),
        .io = io,
        .arena = arena.allocator(),
        .open_file = State.open,
    });
    defer file_picker.deinit();

    try file_picker.showDirectory(root, null);
    try file_picker.renderDom(surface.document().root.?, false);
    try surface.paintFrame();
    const frame_x = ui.cell.snap(file_picker.rect.x);
    const frame_y = ui.cell.snap(file_picker.rect.y);
    const layer = file_picker.rootNode() orelse return error.TestUnexpectedResult;
    const frame = layer.firstChild() orelse return error.TestUnexpectedResult;
    _ = frame.retain();
    defer frame.release();
    const target = findText(frame, "b.txt") orelse return error.TestUnexpectedResult;

    // A real window dispatch supplies the hit text node; the picker renders
    // its rows outside ListView's own DOM host.
    var move = ui.MouseEvent{ .kind = .move, .x = frame_x + 5, .y = frame_y + 2, .target = target, .current_target = layer };
    try std.testing.expect(file_picker.handleMouse(&move));
    try file_picker.renderDom(surface.document().root.?, false);
    try surface.paintFrame();
    const grid = surface.grid();
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 42, .g = 45, .b = 46 }),
        grid.bg[grid.index(frame_x + 2, frame_y + 2)],
    );

    const clicked = findText(file_picker.rootNode().?.firstChild().?, "b.txt") orelse return error.TestUnexpectedResult;
    State.opened = 0;
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = frame_x + 5, .y = frame_y + 2, .target = clicked, .current_target = layer };
    try std.testing.expect(file_picker.handleMouse(&down));
    try std.testing.expectEqual(@as(usize, 1), State.opened);
}

test "breadcrumbsPicker: scrollByPage controls scrollbar track clicks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "scroll");
    for (0..30) |index| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "scroll/f{d:0>2}.txt", .{index});
        var file = try tmp.dir.createFile(io, name, .{});
        file.close(io);
    }
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..root_len], "scroll" });
    defer allocator.free(root);

    var surface = try ui.Window.init(allocator, .{ .cols = 40, .rows = 14 });
    defer surface.deinit();
    surface.document().setRoot(try surface.document().createElement(.div));

    const State = struct {
        fn open(_: *anyopaque, _: []const u8) !void {}
    };
    var context: u8 = 0;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const file_picker = try picker.FilePicker.init(allocator, .{
        .context = &context,
        .io = io,
        .arena = arena.allocator(),
        .open_file = State.open,
    });
    defer file_picker.deinit();
    try file_picker.showDirectory(root, null);
    try file_picker.renderDom(surface.document().root.?, false);

    const view = &file_picker.tree.tree.view.widget.view;
    const scroll = file_picker.dom.scroll_view.?;
    try std.testing.expect(scroll.hasVerticalScrollbar());
    try std.testing.expect(!view.scroll_by_page);
    const top = file_picker.rect.y.snap() + 1;
    const bar_x = file_picker.rect.right().snap() -| 2;
    const click_y = top + scroll.viewport_height - 1;
    var click = ui.MouseEvent{ .kind = .down, .x = bar_x, .y = click_y, .button = .left };
    try std.testing.expect(file_picker.handleMouse(&click));
    try std.testing.expectEqual(@as(f64, @floatFromInt(scroll.maxScroll())), view.scroll_top);
    try std.testing.expect(file_picker.handleMouse(&.{ .kind = .up, .x = bar_x, .y = click_y, .button = .left }));

    _ = scroll.scrollTo(0);
    view.setScrollTop(0);
    view.scroll_by_page = true;
    try std.testing.expect(file_picker.handleMouse(&click));
    try std.testing.expectEqual(@as(f64, @floatFromInt(scroll.viewport_height)), view.scroll_top);
}

test "breadcrumbsPicker: selection defers DOM refresh until presentation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "refresh");
    for ([_][]const u8{ "refresh/a.txt", "refresh/b.txt" }) |name| {
        var file = try tmp.dir.createFile(io, name, .{});
        file.close(io);
    }

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..root_len], "refresh" });
    defer allocator.free(root);

    var window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 12 });
    defer window.deinit();
    window.document().setRoot(try window.document().createElement(.div));

    const State = struct {
        fn open(_: *anyopaque, _: []const u8) !void {}
        fn reveal(_: *anyopaque, _: *outline_mod.IOutline, _: *anyopaque) !void {}
    };
    var context: u8 = 0;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const host_picker = try picker.Picker.init(allocator, .{
        .context = &context,
        .io = io,
        .arena = arena.allocator(),
        .open_file = State.open,
    }, .{
        .context = &context,
        .arena = arena.allocator(),
        .reveal = State.reveal,
    });
    defer host_picker.deinit();
    try host_picker.showFileDirectory(root, null, .{ .start = 0, .end = 0 }, 0);
    try host_picker.renderDom(window.document().root.?, false);
    const layer = host_picker.file.?.rootNode() orelse return error.TestUnexpectedResult;
    const frame = layer.firstChild() orelse return error.TestUnexpectedResult;
    _ = frame.retain();
    defer frame.release();

    const selected = host_picker.file.?.tree.renderedItem(1) orelse return error.TestUnexpectedResult;
    host_picker.file.?.tree.setSelectionElement(selected);
    // Selection runs inside input dispatch; the retained DOM and the event
    // target stay alive until the host flushes presentation.
    try std.testing.expectEqual(frame, layer.firstChild().?);
    host_picker.renderForPresentation();
    try std.testing.expect(layer.firstChild().? != frame);
}

test "breadcrumbsPicker: registered list runs the Vim list navigation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "nav/folder");
    var nested = try tmp.dir.createFile(io, "nav/folder/inner.txt", .{});
    nested.close(io);
    var first = try tmp.dir.createFile(io, "nav/a.txt", .{});
    first.close(io);
    var last = try tmp.dir.createFile(io, "nav/z.txt", .{});
    last.close(io);

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..root_len], "nav" });
    defer allocator.free(root);

    const FileState = struct {
        opened: usize = 0,
        fn open(context: *anyopaque, _: []const u8) anyerror!void {
            const state: *@This() = @ptrCast(@alignCast(context));
            state.opened += 1;
        }
    };
    const OutlineState = struct {
        revealed: usize = 0,
        fn reveal(context: *anyopaque, _: *outline_mod.IOutline, _: *anyopaque) anyerror!void {
            const state: *@This() = @ptrCast(@alignCast(context));
            state.revealed += 1;
        }
    };
    const Fixture = struct {
        var token: u8 = 0;
        var child: [1]outline_mod.TreeElement = undefined;
        var roots: [2]outline_mod.TreeElement = undefined;

        fn getRoots(_: *anyopaque) []const outline_mod.TreeElement {
            child[0] = .{ .element = @ptrCast(&token), .label = "child" };
            roots[0] = .{ .element = @ptrCast(&token), .label = "parent", .children = &child };
            roots[1] = .{ .element = @ptrCast(&token), .label = "leaf" };
            return &roots;
        }
        fn breadcrumbs(_: *anyopaque) []const outline_mod.BreadcrumbsOutlineElement {
            return &.{};
        }
        fn revealOutline(_: *anyopaque, _: *anyopaque, _: outline_mod.RevealOptions) anyerror!void {}
        fn dispose(_: *anyopaque) void {}
    };

    var file_state = FileState{};
    var outline_state = OutlineState{};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const registry = try configuration_registry.ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerConfiguration("_breadcrumbsPickerTest", &.{
        .{ .key = list_service.scroll_by_page_setting_key, .default = .{ .bool = false } },
        .{ .key = list_service.tree_indent_setting_key, .default = .{ .integer = 2 } },
        .{ .key = list_service.tree_render_indent_guides_setting_key, .default = .{ .string = "onHover" } },
        .{ .key = list_service.tree_expand_mode_setting_key, .default = .{ .string = "singleClick" } },
    });
    const config = try configuration_service_mod.ConfigurationService.init(allocator, registry);
    defer config.deinit();
    try config.initialize();
    var config_api = config.interface();
    config_api.on_did_change_configuration = &config.onDidChange;
    var lists = list_service.ListService.init(allocator);
    defer lists.deinit();
    try lists.bindConfiguration(config_api);
    const popup = try picker.Picker.init(allocator, .{
        .context = &file_state,
        .io = io,
        .arena = arena.allocator(),
        .open_file = FileState.open,
    }, .{
        .context = &outline_state,
        .arena = arena.allocator(),
        .reveal = OutlineState.reveal,
    });
    var popup_deinited = false;
    defer if (!popup_deinited) popup.deinit();
    try popup.registerList(&lists);

    // The picker exposes the visible tree as the last-focused list, so the
    // shared `list.*` command handlers target it.
    try popup.showFileDirectory(root, null, .{ .start = 0, .end = 0 }, 0);
    const registered = lists.lastFocusedList() orelse return error.TestUnexpectedResult;
    try std.testing.expect(registered.focus.focused);
    const file_picker = popup.file.?;
    const collapsed_count = file_picker.count();
    try std.testing.expectEqual(@as(usize, 3), collapsed_count);
    try std.testing.expect(!file_picker.tree.tree.view.widget.view.scroll_by_page);
    try std.testing.expectEqual(@as(usize, 2), file_picker.tree.tree.view.options.indent);
    try config.updateValue(list_service.tree_indent_setting_key, .{ .integer = 4 }, .USER);
    try config.updateValue(list_service.tree_render_indent_guides_setting_key, .{ .string = "always" }, .USER);
    try config.updateValue(list_service.tree_expand_mode_setting_key, .{ .string = "doubleClick" }, .USER);
    try std.testing.expectEqual(@as(usize, 4), file_picker.tree.tree.view.options.indent);
    try std.testing.expectEqual(abstract_tree.RenderIndentGuides.always, file_picker.tree.tree.view.options.render_indent_guides);
    try config.updateValue(list_service.scroll_by_page_setting_key, .{ .bool = true }, .USER);
    try std.testing.expect(file_picker.tree.tree.view.widget.view.scroll_by_page);

    try registered.run(registered.context, .focus_first);
    try std.testing.expectEqualStrings("folder", std.fs.path.basename(file_picker.selectedPath().?));
    try registered.run(registered.context, .toggle_expand);
    try std.testing.expectEqual(collapsed_count + 1, file_picker.count());
    try registered.run(registered.context, .focus_next);
    try std.testing.expectEqualStrings("inner.txt", std.fs.path.basename(file_picker.selectedPath().?));
    try registered.run(registered.context, .collapse);
    try std.testing.expectEqualStrings("folder", std.fs.path.basename(file_picker.selectedPath().?));
    try registered.run(registered.context, .collapse);
    try std.testing.expectEqual(collapsed_count, file_picker.count());
    try registered.run(registered.context, .focus_last);
    try std.testing.expectEqualStrings("z.txt", std.fs.path.basename(file_picker.selectedPath().?));

    // `list.select` activates the focused file and hides the picker.
    try registered.run(registered.context, .select);
    try std.testing.expectEqual(@as(usize, 1), file_state.opened);
    try std.testing.expect(!popup.isVisible());
    try std.testing.expect(!registered.focus.focused);

    // The same registration drives the outline picker when it is the visible
    // one; `toggleExpand` expands a symbol group and `select` reveals it.
    var outline_token: u8 = 0;
    var outline = outline_mod.IOutline{
        .context = @ptrCast(&outline_token),
        .uri = null,
        .outline_kind = "test",
        .config = .{
            .breadcrumbs_data_source = .{ .context = @ptrCast(&outline_token), .get_breadcrumb_elements = Fixture.breadcrumbs },
            .tree_data_source = .{ .context = @ptrCast(&outline_token), .get_roots = Fixture.getRoots },
        },
        .revealFn = Fixture.revealOutline,
        .disposeFn = Fixture.dispose,
    };
    try popup.showOutline(&outline, null, .{ .start = 0, .end = 0 }, 0);
    const outline_picker = popup.outline.?;
    try std.testing.expect(outline_picker.tree.tree.view.widget.view.scroll_by_page);
    try std.testing.expectEqual(@as(usize, 4), outline_picker.tree.tree.view.options.indent);
    try config.updateValue(list_service.scroll_by_page_setting_key, .{ .bool = false }, .USER);
    try std.testing.expect(!file_picker.tree.tree.view.widget.view.scroll_by_page);
    try std.testing.expect(!outline_picker.tree.tree.view.widget.view.scroll_by_page);
    try std.testing.expect(registered.focus.focused);
    try std.testing.expectEqual(@as(usize, 2), outline_picker.count());
    try registered.run(registered.context, .focus_first);
    try registered.run(registered.context, .toggle_expand);
    try std.testing.expectEqual(@as(usize, 3), outline_picker.count());
    try registered.run(registered.context, .select);
    try std.testing.expectEqual(@as(usize, 1), outline_state.revealed);
    try std.testing.expect(!popup.isVisible());

    // Disposing the picker unregisters it from the list service.
    popup.deinit();
    popup_deinited = true;
    try std.testing.expect(lists.lastFocusedList() == null);
}

test "breadcrumbsPicker: outline rows keep a trailing ellipsis" {
    const allocator = std.testing.allocator;
    const long_label = "setBoolean replaces and appends without wrapping the picker row";

    const Fixture = struct {
        var anchor: u8 = 0;
        var elements: [1]outline_mod.TreeElement = undefined;

        fn roots(_: *anyopaque) []const outline_mod.TreeElement {
            elements[0] = .{ .element = @ptrCast(&anchor), .label = long_label, .symbol_kind = 11 };
            return &elements;
        }
        fn reveal(_: *anyopaque, _: *outline_mod.IOutline, _: *anyopaque) anyerror!void {}
        fn revealElement(_: *anyopaque, _: *anyopaque, _: outline_mod.RevealOptions) anyerror!void {}
        fn breadcrumbElements(_: *anyopaque) []const outline_mod.BreadcrumbsOutlineElement {
            return &.{};
        }
    };

    var surface = try ui.Window.init(allocator, .{ .cols = 40, .rows = 12 });
    defer surface.deinit();
    surface.document().setRoot(try surface.document().createElement(.div));

    var context: u8 = 0;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const outline_picker = try picker.OutlinePicker.init(allocator, .{
        .context = @ptrCast(&context),
        .arena = arena.allocator(),
        .reveal = Fixture.reveal,
    });
    defer outline_picker.deinit();
    var outline = outline_mod.IOutline{
        .context = @ptrCast(&context),
        .uri = null,
        .outline_kind = "test",
        .config = .{
            .breadcrumbs_data_source = .{ .context = @ptrCast(&context), .get_breadcrumb_elements = Fixture.breadcrumbElements },
            .tree_data_source = .{ .context = @ptrCast(&context), .get_roots = Fixture.roots },
        },
        .revealFn = Fixture.revealElement,
        .disposeFn = struct {
            fn dispose(_: *anyopaque) void {}
        }.dispose,
    };
    try outline_picker.show(&outline, null);
    try outline_picker.renderDom(surface.document().root.?, false);
    try surface.paintFrame();

    const grid = surface.grid();
    const frame_y = ui.cell.snap(outline_picker.rect.y);
    const row = try grid.rowText(allocator, frame_y + 1);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "setBoolean replaces") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "\u{2026}") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, long_label) == null);
    try std.testing.expect(findText(outline_picker.rootNode().?, long_label) != null);
}

test "breadcrumbsPicker: outline symbol icons use their symbol colors" {
    const allocator = std.testing.allocator;
    const color_utils = @import("../../../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../../../services/themes/common/colorThemeData.zig");
    const symbol_icons = @import("../../../../../editor/contrib/symbolIcons/browser/symbolIcons.zig");
    const theme_colors_mod = @import("../../../../browser/themeColors.zig");

    const Fixture = struct {
        var nodes: [4]u8 = .{ 1, 2, 3, 4 };
        var roots: [4]outline_mod.TreeElement = undefined;

        fn rootsFor(_: *anyopaque) []const outline_mod.TreeElement {
            return roots[0..];
        }
        fn reveal(_: *anyopaque, _: *outline_mod.IOutline, _: *anyopaque) anyerror!void {}
        fn revealElement(_: *anyopaque, _: *anyopaque, _: outline_mod.RevealOptions) anyerror!void {}
        fn breadcrumbElements(_: *anyopaque) []const outline_mod.BreadcrumbsOutlineElement {
            return &.{};
        }
    };
    const labels = [_][]const u8{ "class", "method", "field", "property" };
    const kinds = [_]u32{ 4, 5, 7, 6 };
    for (labels, kinds, 0..) |label, kind, index| {
        Fixture.roots[index] = .{
            .element = @ptrCast(&Fixture.nodes[index]),
            .label = label,
            .symbol_kind = kind,
        };
    }

    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    try symbol_icons.register(&registry);
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "vs-dark", &.{
        .{ "editor.background", "#1e1e1e" },
        .{ "sideBar.background", "#181818" },
        .{ "sideBar.foreground", "#cccccc" },
        .{ "list.activeSelectionBackground", "#04395e" },
        .{ "list.activeSelectionForeground", "#ffffff" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    var surface = try ui.Window.init(allocator, .{ .cols = 40, .rows = 12 });
    defer surface.deinit();
    surface.document().setRoot(try surface.document().createElement(.div));

    var context: u8 = 0;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const outline_picker = try picker.OutlinePicker.init(allocator, .{
        .context = @ptrCast(&context),
        .arena = arena.allocator(),
        .reveal = Fixture.reveal,
    });
    defer outline_picker.deinit();
    outline_picker.setThemeColors(&palette);
    var outline = outline_mod.IOutline{
        .context = @ptrCast(&context),
        .uri = null,
        .outline_kind = "test",
        .config = .{
            .breadcrumbs_data_source = .{ .context = @ptrCast(&context), .get_breadcrumb_elements = Fixture.breadcrumbElements },
            .tree_data_source = .{ .context = @ptrCast(&context), .get_roots = Fixture.rootsFor },
        },
        .revealFn = Fixture.revealElement,
        .disposeFn = struct {
            fn dispose(_: *anyopaque) void {}
        }.dispose,
    };
    try outline_picker.show(&outline, null);
    try outline_picker.renderDom(surface.document().root.?, false);
    try surface.paintFrame();

    const expected_colors = [_]ui.Color{
        .{ .r = 0xEE, .g = 0x9D, .b = 0x28 }, // class
        .{ .r = 0xB1, .g = 0x80, .b = 0xD7 }, // method
        .{ .r = 0x75, .g = 0xBE, .b = 0xFF }, // field
        .{ .r = 0xCC, .g = 0xCC, .b = 0xCC }, // property (foreground alias)
    };
    const glyphs = [_]u32{ 0x25C7, 0x192, 0xB7, 0xB7 };
    const grid = surface.grid();
    const frame_y = ui.cell.snap(outline_picker.rect.y);
    for (expected_colors, glyphs, 0..) |expected, glyph, row| {
        var found = false;
        for (0..40) |col| {
            const index = grid.index(col, frame_y + 1 + row);
            if (grid.cluster[index] != glyph) continue;
            try std.testing.expectEqual(ui.cell.packColor(expected), grid.fg[index]);
            found = true;
            break;
        }
        try std.testing.expect(found);
    }
}

test "breadcrumbsPicker: cell borders round the DOM frame" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "picker/a-dir");
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..root_len], "picker" });
    defer allocator.free(root);

    var surface = try ui.Window.init(allocator, .{ .cols = 40, .rows = 12, .cell_borders = true });
    defer surface.deinit();
    surface.document().setRoot(try surface.document().createElement(.div));
    surface.border_capabilities = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,round,outside,radius\x1b\\").?;

    const State = struct {
        fn open(_: *anyopaque, _: []const u8) !void {}
    };
    var context: u8 = 0;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const file_picker = try picker.FilePicker.init(allocator, .{
        .context = @ptrCast(&context),
        .io = io,
        .arena = arena.allocator(),
        .open_file = State.open,
    });
    defer file_picker.deinit();

    try file_picker.showDirectory(root, null);
    try file_picker.renderDom(surface.document().root.?, true);
    try surface.paintFrame();

    const x = ui.cell.snap(file_picker.rect.x);
    const y = ui.cell.snap(file_picker.rect.y);
    const right = ui.cell.snap(file_picker.rect.right()) - 1;
    const bottom = ui.cell.snap(file_picker.rect.bottom()) - 1;
    const grid = surface.grid();
    const joint = ui.cell_border.Joint;
    try std.testing.expectEqual(joint.top_left, grid.borderSetAt(x, y).joints);
    try std.testing.expectEqual(joint.top_right, grid.borderSetAt(right, y).joints);
    try std.testing.expectEqual(joint.bottom_left, grid.borderSetAt(x, bottom).joints);
    try std.testing.expectEqual(joint.bottom_right, grid.borderSetAt(right, bottom).joints);
    try std.testing.expectEqual(@as(u32, '▸'), grid.cluster[grid.index(x + 1, y + 1)]);

    // Switching back to glyph corners reuses the retained layer and rebuilds
    // its frame content.
    surface.setCellBorders(false);
    try file_picker.renderDom(surface.document().root.?, false);
    try surface.paintFrame();
    try std.testing.expectEqual(@as(u32, '╭'), grid.cluster[grid.index(x, y)]);
    try std.testing.expectEqual(@as(u32, '╯'), grid.cluster[grid.index(right, bottom)]);
    try std.testing.expectEqual(@as(u32, '▸'), grid.cluster[grid.index(x + 1, y + 1)]);
}
