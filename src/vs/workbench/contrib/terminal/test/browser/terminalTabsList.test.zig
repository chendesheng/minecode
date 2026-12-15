const std = @import("std");
const Config = @import("../../common/terminalConfiguration.zig").Config;
const TerminalTabbedView = @import("../../browser/terminalTabbedView.zig").TerminalTabbedView;
const TerminalTabList = @import("../../browser/terminalTabsList.zig").TerminalTabList;
const tabs_mod = @import("../../browser/terminalTabsList.zig");
const ui = @import("ui");
const list_service = @import("../../../../../platform/list/browser/listService.zig");

test "terminal tabs live beside the terminal and hide for a single instance by default" {
    const view: TerminalTabbedView = .{};
    const rect: ui.Rect = ui.Rect.fromFloats(3, 8, 70, 9);

    const single = view.layout(rect, .{}, 1, 1);
    try std.testing.expectEqual(@as(?usize, null), single.sash_x);
    try std.testing.expectEqual(ui.Rect.fromFloats(3, 9, 70, 8), single.terminal);

    const right = view.layout(rect, .{}, 2, 1);
    try std.testing.expectEqual(ui.Rect.fromFloats(57, 9, 16, 8), right.tabs);
    try std.testing.expectEqual(ui.Rect.fromFloats(3, 9, 53, 8), right.terminal);
    try std.testing.expectEqual(@as(?usize, 56), right.sash_x);

    const left = view.layout(rect, .{ .tabs_location = .left }, 2, 2);
    try std.testing.expectEqual(ui.Rect.fromFloats(3, 9, 16, 8), left.tabs);
    try std.testing.expectEqual(ui.Rect.fromFloats(20, 9, 53, 8), left.terminal);
    try std.testing.expectEqual(@as(?usize, 19), left.sash_x);
}

test "terminal tab sash state selects its pointer cursor" {
    const allocator = std.testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 80, .rows = 20 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const service = try TerminalService.init(allocator, std.testing.io, .{ .launch = launchFakeTerminal });
    defer service.deinit();
    _ = try service.create();
    _ = try service.create();
    var view: TerminalTabbedView = .{};
    defer view.deinit(allocator);
    const rect: ui.Rect = ui.Rect.fromFloats(3, 8, 70, 9);
    const Divider = struct {
        fn find(root: *ui.Node) ?*ui.Node {
            var child = root.firstChild();
            while (child) |node| : (child = node.nextSibling()) {
                if (node.isElement() and std.mem.eql(u8, node.getAttribute("data-terminal") orelse "", "sash")) return node;
            }
            return null;
        }
    };

    try view.render(parent, service, rect, 10, 73, null);
    const divider = Divider.find(view.body.element.?) orelse return error.MissingSash;
    try std.testing.expectEqual(ui.Pointer.ew_resize, divider.style().pointer.?);

    view.tab_list.width = tabs_mod.narrow_view_width;
    try view.render(parent, service, rect, 10, 73, null);
    const narrow = Divider.find(view.body.element.?) orelse return error.MissingSash;
    try std.testing.expectEqual(ui.Pointer.w_resize, narrow.style().pointer.?);

    view.tab_list.width = tabs_mod.maximum_width;
    try view.render(parent, service, rect, 10, 73, null);
    const wide = Divider.find(view.body.element.?) orelse return error.MissingSash;
    try std.testing.expectEqual(ui.Pointer.e_resize, wide.style().pointer.?);
}

test "terminal tabs register their list focus with IListService" {
    var lists = list_service.ListService.init(std.testing.allocator);
    defer lists.deinit();
    var view: TerminalTabbedView = .{};
    defer view.deinit(std.testing.allocator);
    try view.attachList(&lists);
    view.setListFocused(true);
    try std.testing.expect(lists.lastFocusedList() != null);
    try std.testing.expect(lists.lastFocusedList().?.focus == &view.list_focus.?);
    try std.testing.expect(lists.lastFocusedList().?.focus.focused);
    view.setListFocused(false);
    try std.testing.expect(!lists.lastFocusedList().?.focus.focused);
}

test "terminal tabs navigate focus independently from the active terminal" {
    const allocator = std.testing.allocator;
    var lists = list_service.ListService.init(allocator);
    defer lists.deinit();
    const service = try TerminalService.init(allocator, std.testing.io, .{ .launch = launchFakeTerminal });
    defer service.deinit();
    _ = try service.create();
    _ = try service.create();
    _ = try service.create();
    _ = service.setActive(0);

    var view: TerminalTabbedView = .{};
    defer view.deinit(allocator);
    view.service = service;
    view.panel_rect = ui.Rect.fromFloats(3, 8, 70, 9);
    try view.attachList(&lists);
    view.setListFocused(true);
    try std.testing.expectEqual(@as(?usize, 0), view.tab_list.focus_index);
    try std.testing.expectEqual(@as(?usize, 0), view.tab_list.selection_index);

    try lists.navigate(.focus_next);
    try std.testing.expectEqual(@as(?usize, 1), view.tab_list.focus_index);
    try std.testing.expectEqual(@as(?usize, 1), view.tab_list.selection_index);
    try std.testing.expectEqual(@as(usize, 0), service.group.active);

    try lists.navigate(.focus_next);
    try std.testing.expectEqual(@as(?usize, 2), view.tab_list.focus_index);
    try std.testing.expectEqual(@as(?usize, 2), view.tab_list.selection_index);
    try std.testing.expectEqual(@as(usize, 0), service.group.active);

    try lists.navigate(.focus_previous);
    try std.testing.expectEqual(@as(?usize, 1), view.tab_list.focus_index);
    try std.testing.expectEqual(@as(?usize, 1), view.tab_list.selection_index);
    try std.testing.expectEqual(@as(usize, 0), service.group.active);

    // Activating the selected row changes the active terminal and leaves
    // terminal-tab focus as before activation.
    try lists.navigate(.select);
    try std.testing.expectEqual(@as(usize, 1), service.group.active);
    try std.testing.expectEqual(@as(?usize, 1), view.tab_list.focus_index);
    try std.testing.expect(!view.tab_list.focused);

    lists.clearSelection();
    try std.testing.expectEqual(@as(usize, 0), lists.selectionCount());
    try std.testing.expect(!lists.hasSelectionOrFocus());
    try std.testing.expect(view.tab_list.selection_index == null);
    try std.testing.expect(view.tab_list.focus_index == null);
    try std.testing.expectEqual(@as(usize, 1), service.group.active);

    // Changing the active terminal establishes its row as the new selection
    // after an explicit clear.
    _ = service.setActive(2);
    try std.testing.expectEqual(@as(usize, 1), lists.selectionCount());
    try std.testing.expectEqual(@as(?usize, 2), view.tab_list.selection_index);
}

test "terminal tabs apply the configured hide condition to groups and instances" {
    var config: Config = .{ .tabs_hide_condition = .singleGroup };
    try std.testing.expect(!TerminalTabbedView.shouldShowTabs(config, 2, 1));
    try std.testing.expect(TerminalTabbedView.shouldShowTabs(config, 2, 2));

    config.tabs_hide_condition = .never;
    try std.testing.expect(TerminalTabbedView.shouldShowTabs(config, 1, 1));
    config.tabs_enabled = false;
    try std.testing.expect(!TerminalTabbedView.shouldShowTabs(config, 3, 2));
}

test "terminal tab list reveals selection and snaps between narrow and text widths" {
    var list: TerminalTabList = .{};
    list.reveal(8, 10, 3);
    try std.testing.expectEqual(@as(usize, 6), list.first_visible);
    list.scroll(10, 10, 3);
    try std.testing.expectEqual(@as(usize, 7), list.first_visible);
    list.reveal(1, 10, 3);
    try std.testing.expectEqual(@as(usize, 1), list.first_visible);

    list.resize(6);
    try std.testing.expectEqual(@as(usize, 5), list.width);
    list.resize(8);
    try std.testing.expectEqual(@as(usize, 10), list.width);
    list.resize(40);
    try std.testing.expectEqual(@as(usize, 40), list.width);
}

test "terminal tab list restores its width from the user profile" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(profile);

    var original: TerminalTabbedView = .{};
    defer original.deinit(allocator);
    try original.setProfileStorage(allocator, io, profile);
    original.tab_list.resize(23);
    try original.storeListWidth(io);

    var restored: TerminalTabbedView = .{};
    defer restored.deinit(allocator);
    try restored.setProfileStorage(allocator, io, profile);
    try std.testing.expectEqual(@as(usize, 23), restored.tab_list.width);
}

const Allocator = std.mem.Allocator;
const TerminalService = @import("../../browser/terminalService.zig").TerminalService;
const TerminalInstance = @import("../../browser/terminalInstance.zig").TerminalInstance;
const ext_host = @import("../../browser/terminalProcessExtHostProxy.zig");

fn launchFakeTerminal(service: *TerminalService, allocator: Allocator) anyerror!*TerminalInstance {
    const instance = try TerminalInstance.create(allocator, service.io, service.next_id, .{
        .shell = "shell",
        .profile_name = "shell",
        .extension_pty = .{ .context = undefined, .request = noopHostRequest },
    });
    service.next_id += 1;
    return instance;
}

fn noopHostRequest(_: *anyopaque, _: usize, _: ext_host.Request) anyerror!void {}

test "terminal tabbed view paints the tab strip, toolbar and split dividers as retained DOM" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 80, .rows = 20 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = std.testing.allocator;
    const service = try TerminalService.init(allocator, std.testing.io, .{ .launch = launchFakeTerminal });
    defer service.deinit();
    _ = try service.create();
    _ = try service.create();

    var view: TerminalTabbedView = .{};
    defer view.deinit(allocator);
    const rect: ui.Rect = ui.Rect.fromFloats(3, 8, 70, 9);
    const title_end: usize = 10;
    const title_right: usize = 73;

    try view.render(parent, service, rect, title_end, title_right, null);
    try ui_window.paintFrame();
    const layout = view.layoutForService(rect, service);
    const sash = layout.sash_x orelse return error.MissingSash;
    const tabs_row = ui.cell.snap(layout.tabs.y);
    const first_row = try ui_window.grid().rowText(allocator, tabs_row);
    defer allocator.free(first_row);
    try std.testing.expect(std.mem.indexOf(u8, first_row, "shell") != null);
    // The tab strip/sash divider is the DOM `│` column.
    try std.testing.expectEqual(@as(u32, '│'), ui_window.grid().cluster[ui_window.grid().index(sash, tabs_row)]);
    try std.testing.expectEqual(@as(u32, '│'), ui_window.grid().cluster[ui_window.grid().index(sash, tabs_row + 1)]);

    // The tree is retained across unchanged frames (same root node).
    const retained = view.body.element.?;
    const retained_terminal = view.terminals.element.?.firstChild();
    try view.render(parent, service, rect, title_end, title_right, null);
    try ui_window.paintFrame();
    try std.testing.expectEqual(retained, view.body.element.?);
    try std.testing.expectEqual(retained_terminal, view.terminals.element.?.firstChild());

    // Hover repaints the hovered, not-active tab row with the list hover
    // color; the active row keeps the active-selection background.
    view.tab_list.hovered = 0;
    try view.render(parent, service, rect, title_end, title_right, null);
    try ui_window.paintFrame();
    const hover_bg = ui.cell.packColor(ui.Color{ .r = 41, .g = 45, .b = 46 });
    const active_bg = ui.cell.packColor(ui.Color{ .r = 55, .g = 55, .b = 60 });
    try std.testing.expectEqual(hover_bg, ui_window.grid().bg[ui_window.grid().index(ui.cell.snap(layout.tabs.x), tabs_row)]);
    try std.testing.expectEqual(active_bg, ui_window.grid().bg[ui_window.grid().index(ui.cell.snap(layout.tabs.x), tabs_row + 1)]);
    try std.testing.expectEqual(ui.Pointer.pointer, view.body.element.?.firstChild().?.firstChild().?.computedStyle().pointer);
    view.tab_list.hovered = null;

    // Splitting the two instances adds a DOM pane divider inside the terminal
    // area and enables the narrow tab list's action toolbar.
    const first = service.at(0).?;
    const second = service.at(1).?;
    try service.group.joinInstances(&.{ first, second });
    view.tab_list.resize(6);
    try view.render(parent, service, rect, title_end, title_right, null);
    try ui_window.paintFrame();
    const narrow = view.layoutForService(rect, service);
    try std.testing.expectEqual(retained_terminal, view.terminals.element.?.firstChild());
    const content = narrow.terminal;
    const first_pane = service.group.paneRect(content, service.group.groupRange(service.group.active).first);
    const divider = first_pane.right().snap();
    const divider_text = ui_window.grid().cluster[ui_window.grid().index(divider, ui.cell.snap(content.y))];
    try std.testing.expectEqual(@as(u32, '│'), divider_text);

    // The right-side action strip is a DOM span set: picker/title, new
    // terminal, profiles, split and kill, with the hit boxes unchanged.
    const title_row = try ui_window.grid().rowText(allocator, rect.y.snap());
    defer allocator.free(title_row);
    try std.testing.expect(std.mem.indexOf(u8, title_row, tabs_mod.terminal_icon) != null);
    try std.testing.expect(std.mem.indexOf(u8, title_row, "+") != null);
    try std.testing.expect(std.mem.indexOf(u8, title_row, tabs_mod.split_icon) != null);
    try std.testing.expect(std.mem.indexOf(u8, title_row, tabs_mod.kill_icon) != null);
    const end = title_right - 1;
    for ([_]usize{ end - 10, end - 7, end - 5, end - 2 }, [_]u32{ '+', try std.unicode.utf8Decode(tabs_mod.dropdownIcon(null)), try std.unicode.utf8Decode(tabs_mod.split_icon), try std.unicode.utf8Decode(tabs_mod.kill_icon) }, 0..) |x, glyph, index| {
        try std.testing.expectEqual(glyph, ui_window.grid().cluster[ui_window.grid().index(x, rect.y.snap())]);
        const hit = view.hitTest(service, x, rect.y.snap());
        try std.testing.expect(switch (index) {
            0 => hit == .new_terminal,
            1 => hit == .profiles,
            2 => hit == .split,
            else => hit == .kill,
        });
    }
}

test "narrow toolbar reserves terminal actions before panel tab text" {
    const panel = @import("../../../../browser/parts/panel/panelPart.zig");
    const allocator = std.testing.allocator;
    const service = try TerminalService.init(allocator, std.testing.io, .{ .launch = launchFakeTerminal });
    defer service.deinit();
    _ = try service.create();
    var window = try ui.Window.init(allocator, .{ .cols = 70, .rows = 8 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = panel.PanelPart.init(allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);
    try part.pane.addPaneComposite(.{ .id = "output", .name = "Output", .order = 1 });
    try part.pane.addPaneComposite(.{ .id = "terminal", .name = "Terminal", .order = 2 });
    _ = try part.openPaneComposite("terminal");
    var view: TerminalTabbedView = .{};
    defer view.deinit(allocator);

    for ([_]usize{ 64, 35, 27, 64 }) |width| {
        const rect: ui.Rect = ui.Rect.fromFloats(2, 0, @floatFromInt(width), 8);
        try panel.renderTitle(&part, rect, true, null, &.{}, view.toolbarWidth(rect, service));
        const left = panel.titleContentEnd(&part, rect);
        const right = panel.titleActionsStart(&part, rect);
        try view.render(part.pane.activeContainer().?, service, rect, left, right, null);
        try window.paintFrame();
        const expected = [_]struct { glyph: u32, hit: std.meta.Tag(@import("../../browser/terminalTabbedView.zig").Hit), width: usize }{
            .{ .glyph = '+', .hit = .new_terminal, .width = 3 },
            .{ .glyph = try std.unicode.utf8Decode(tabs_mod.dropdownIcon(null)), .hit = .profiles, .width = 2 },
            .{ .glyph = try std.unicode.utf8Decode(tabs_mod.split_icon), .hit = .split, .width = 3 },
            .{ .glyph = try std.unicode.utf8Decode(tabs_mod.kill_icon), .hit = .kill, .width = 3 },
        };
        for (expected) |action| {
            var cells: usize = 0;
            var painted = false;
            for (left..right) |col| {
                if (std.meta.activeTag(view.hitTest(service, col, 0)) != action.hit) continue;
                try std.testing.expect(panel.hitTest(&part, rect, col, 0) == null);
                painted = painted or window.grid().cluster[col] == action.glyph;
                cells += 1;
            }
            try std.testing.expect(painted);
            try std.testing.expectEqual(action.width, cells);
        }
    }
}

test "terminal tabs accessibility labels name remote hosts and splits" {
    const allocator = std.testing.allocator;
    const service = try TerminalService.init(allocator, std.testing.io, .{ .launch = launchFakeTerminal });
    defer service.deinit();
    for (0..4) |_| _ = try service.create();
    const local = service.at(0).?;
    const remote = service.at(1).?;
    const split_one = service.at(2).?;
    const split_two = service.at(3).?;
    try local.rename("zsh");
    try remote.rename("bash");
    remote.host_label = "devbox";
    try split_one.rename("node");
    split_one.host_label = "devbox";
    try split_two.rename("zsh");
    try service.group.joinInstances(&.{ split_one, split_two });

    const provider: tabs_mod.TerminalTabsAccessibilityProvider = .{ .service = service };
    try std.testing.expectEqualStrings("Terminal tabs", provider.getWidgetAriaLabel());
    const labels = [_][]const u8{
        try provider.getAriaLabel(local, allocator),
        try provider.getAriaLabel(remote, allocator),
        try provider.getAriaLabel(split_one, allocator),
        try provider.getAriaLabel(split_two, allocator),
    };
    defer for (labels) |label| allocator.free(label);
    try std.testing.expectEqualStrings("Terminal 1 zsh", labels[0]);
    try std.testing.expectEqualStrings("Terminal 2 bash on devbox", labels[1]);
    try std.testing.expectEqualStrings("Terminal 3 node on devbox, split 1 of 2", labels[2]);
    try std.testing.expectEqualStrings("Terminal 4 zsh, split 2 of 2", labels[3]);
}
