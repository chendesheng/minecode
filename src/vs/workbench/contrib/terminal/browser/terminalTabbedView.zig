// Port of terminalTabbedView.ts. Its horizontal SplitView is measured in
// cells. The enclosing PanelPart supplies the view title and terminal toolbar.
//
// Terminal adaptation: the tab strip, the terminal action strip and the
// vertical split dividers are retained DOM nodes built under the view's own
// surface; the terminal emulator's content cells remain cell-painted (the pty
// grid is a documented cell exception). Layout, hit testing, dragging,
// scrolling and focus stay in this file and `terminalTabsList.zig`.

const std = @import("std");
const ui = @import("ui");
const domText = @import("../../../../base/browser/ui/domText.zig");
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;
const panel_part = @import("../../../browser/parts/panel/panelPart.zig");
const TerminalService = @import("./terminalService.zig").TerminalService;
const Config = @import("../common/terminalConfiguration.zig").Config;
const sash_css = @import("../../../../base/browser/ui/sash/sash_css.zig");
const tabs = @import("./terminalTabsList.zig");
const terminal_view = @import("./terminalRenderer.zig");

pub const TerminalTabbedView = struct {
    tab_list: tabs.TerminalTabList = .{},
    width_storage_path: ?[]u8 = null,
    on_list_focus: ?struct { context: *anyopaque, changed: *const fn (*anyopaque) void } = null,

    // Retained tab-strip/toolbar/divider DOM. The surface is recreated only on
    // a panel size change; `dom_signature` skips the rebuild when the layout,
    // tab list state, terminal labels or theme did not change. `dom_blits`
    // records the rectangles the tree painted so the frame compositor never
    // has to blit (and thus overpaint) the terminal emulator's cells.
    dom_surface: ?ui.Surface = null,
    dom_signature: ?u64 = null,
    dom_root: ?*ui.Node = null,
    dom_allocator: ?std.mem.Allocator = null,
    dom_blits: [16]ui.Rect = undefined,
    dom_blit_count: usize = 0,

    pub fn setListFocused(self: *TerminalTabbedView, focused: bool) void {
        if (self.tab_list.focused == focused) return;
        self.tab_list.focused = focused;
        if (self.on_list_focus) |listener| listener.changed(listener.context);
    }

    pub fn setProfileStorage(self: *TerminalTabbedView, allocator: std.mem.Allocator, io: std.Io, user_data_dir: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ user_data_dir, "User", "globalStorage", "tabs-list-width-horizontal" });
        if (self.width_storage_path) |old| allocator.free(old);
        self.width_storage_path = path;
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return;
        defer file.close(io);
        var buffer: [32]u8 = undefined;
        const len = file.readPositionalAll(io, &buffer, 0) catch return;
        const width = std.fmt.parseUnsigned(usize, std.mem.trim(u8, buffer[0..len], " \r\n"), 10) catch return;
        if (width > 0) self.tab_list.resize(width);
    }

    pub fn storeListWidth(self: *const TerminalTabbedView, io: std.Io) !void {
        const path = self.width_storage_path orelse return;
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |directory| try cwd.createDirPath(io, directory);
        var buffer: [32]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&buffer, "{d}\n", .{self.tab_list.width});
        var atomic = try cwd.createFileAtomic(io, path, .{ .replace = true });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, bytes);
        try atomic.replace(io);
    }

    pub fn deinit(self: *TerminalTabbedView, allocator: std.mem.Allocator) void {
        if (self.width_storage_path) |path| allocator.free(path);
        if (self.dom_surface) |*surface| surface.deinit();
        self.dom_surface = null;
        self.dom_root = null;
        self.dom_signature = null;
        self.dom_blit_count = 0;
    }

    pub fn shouldShowTabs(config: Config, instances: usize, groups: usize) bool {
        if (!config.tabs_enabled) return false;
        return switch (config.tabs_hide_condition) {
            .never => true,
            .singleTerminal => instances > 1,
            .singleGroup => groups > 1,
        };
    }

    pub fn layout(self: *const TerminalTabbedView, rect: ui.Rect, config: Config, instances: usize, groups: usize) Layout {
        var result: Layout = .{ .terminal = panel_part.contentRect(rect) };
        const width = ui.cell.snap(result.terminal.w);
        if (width < tabs.narrow_view_width + 2 or !shouldShowTabs(config, instances, groups)) return result;
        const list_width = @min(self.tab_list.width, width - tabs.narrow_view_width - 1);
        const cells: f64 = @floatFromInt(list_width);
        result.tabs = result.terminal;
        result.tabs.w = cells;
        result.terminal.w -= cells + 1;
        if (config.tabs_location == .left) {
            result.terminal.x += cells + 1;
        } else {
            result.tabs.x += result.terminal.w + 1;
        }
        result.sash_x = if (config.tabs_location == .left)
            ui.cell.snap(result.tabs.x + result.tabs.w)
        else
            ui.cell.snap(result.tabs.x) - 1;
        return result;
    }

    /// Terminal event adaptation of TerminalTabbedView's tab list, split view
    /// and sash listeners. The panel owns the selection and hit decisions;
    /// cross-part commands and PTY mouse input cross the host boundary.
    pub const MouseAction = union(enum) {
        sync_size,
        move_to_editor: usize,
        kill_panel: usize,
        tab_menu: usize,
        new_terminal,
        profiles,
        terminal_picker,
        split_tabs: usize,
        kill_tabs: usize,
        tab_list_menu,
        content: struct { index: usize, rect: ui.Rect },
    };

    pub const MouseHost = struct {
        context: *anyopaque,
        pointer: *ui.Pointer,
        focus_panel: *const fn (*anyopaque) void,
        dispatch: *const fn (*anyopaque, MouseAction, *const ui.MouseEvent) bool,
    };

    /// Null means the mouse is outside the terminal panel. The encoded
    /// terminal mouse path may explicitly decline a content event.
    pub fn handleMouse(self: *TerminalTabbedView, service: *TerminalService, rect: ui.Rect, title_end: usize, title_right: usize, event: *const ui.MouseEvent, now_ms: i64, host: MouseHost) ?bool {
        const config = Config.load(service.options.configuration);
        const left_press = event.kind == .down and event.button == .left;
        const geometry = self.layoutForService(rect, service);
        const list = &self.tab_list;
        if (list.dragging_pane_sash) |index| {
            if (event.kind == .up or service.at(index) == null) list.dragging_pane_sash = null;
            if (event.kind == .move and service.at(index) != null) {
                service.group.resizePaneBoundary(geometry.terminal, index, event.x);
                _ = host.dispatch(host.context, .sync_size, event);
            }
            host.pointer.* = sash_css.pointer(.vertical);
            return true;
        }
        if (list.dragging_sash) {
            if (event.kind == .up) {
                list.dragging_sash = false;
                self.storeListWidth(service.io) catch {};
            }
            if (event.kind == .move) {
                const width = if (config.tabs_location == .left)
                    event.x -| ui.cell.snap(rect.x)
                else
                    ui.cell.snap(rect.x + rect.w) -| event.x -| 1;
                list.resize(width);
                _ = host.dispatch(host.context, .sync_size, event);
            }
            host.pointer.* = sash_css.pointer(.vertical);
            return true;
        }
        const hit = self.hitTest(service, rect, title_end, title_right, event.x, event.y);
        if (list.dragged_instance) |id| {
            if (event.kind == .up) {
                const was_dragging = list.drag_target != null or list.drag_start_y != event.y;
                list.dragged_instance = null;
                list.drag_target = null;
                if (was_dragging) {
                    self.finishListDrag(service, rect, id, hit, event, host);
                    return true;
                }
            } else if (event.kind == .move and event.button == .left and event.y != list.drag_start_y) {
                list.drag_target = switch (hit) {
                    .tab, .split, .kill => |index| index,
                    else => null,
                };
                host.pointer.* = .grabbing;
                return true;
            }
        }
        if (event.kind == .move) {
            list.hovered = switch (hit) {
                .tab, .split, .kill => |index| if (event.y > ui.cell.snap(rect.y)) index else null,
                else => null,
            };
        }
        if (event.kind == .wheel and contains(geometry.tabs, event.x, event.y)) {
            list.scroll(event.delta_y, service.count(), ui.cell.snap(geometry.tabs.h));
            return true;
        }
        switch (hit) {
            .none => {},
            .tab => |index| {
                host.pointer.* = .pointer;
                if (event.kind == .down and event.button == .middle) _ = host.dispatch(host.context, .{ .kill_panel = index }, event);
                if (event.kind == .down and event.button == .right) _ = host.dispatch(host.context, .{ .tab_menu = index }, event);
                if (left_press) {
                    const anchor = if (event.mods.shift) service.group.active else null;
                    service.group.selectTab(index, anchor, event.mods.ctrl);
                    const id = service.at(index).?.id;
                    const now = now_ms;
                    const double_click = list.last_clicked == id and now - list.last_click_ms <= 400;
                    list.last_clicked = id;
                    list.last_click_ms = now;
                    list.dragged_instance = id;
                    list.drag_start_y = event.y;
                    self.setListFocused(!double_click and config.tabs_focus_mode == .doubleClick);
                    host.focus_panel(host.context);
                }
                return true;
            },
            .new_terminal, .profiles, .terminal_picker, .split, .kill => {
                host.pointer.* = .pointer;
                if (event.y > ui.cell.snap(rect.y) and event.kind == .down) {
                    switch (hit) {
                        .split, .kill => |index| {
                            if (event.button == .middle) _ = host.dispatch(host.context, .{ .kill_panel = index }, event);
                            if (event.button == .right) _ = host.dispatch(host.context, .{ .tab_menu = index }, event);
                        },
                        else => {},
                    }
                }
                if (left_press) switch (hit) {
                    .new_terminal => _ = host.dispatch(host.context, .new_terminal, event),
                    .profiles => _ = host.dispatch(host.context, .profiles, event),
                    .terminal_picker => _ = host.dispatch(host.context, .terminal_picker, event),
                    .split => |index| _ = host.dispatch(host.context, .{ .split_tabs = index }, event),
                    .kill => |index| _ = host.dispatch(host.context, .{ .kill_tabs = index }, event),
                    else => unreachable,
                };
                return true;
            },
            .sash => {
                host.pointer.* = sash_css.pointer(.vertical);
                if (event.kind == .down and event.button == .right) _ = host.dispatch(host.context, .tab_list_menu, event);
                if (left_press) {
                    const now = now_ms;
                    const double_click = if (list.last_sash_click_ms) |previous| now - previous <= 400 else false;
                    list.last_sash_click_ms = if (double_click) null else now;
                    if (double_click) {
                        const ideal = tabs.TerminalTabList.idealWidth(service);
                        list.resize(if (list.width == ideal) tabs.narrow_view_width else ideal);
                        self.storeListWidth(service.io) catch {};
                        _ = host.dispatch(host.context, .sync_size, event);
                    } else {
                        list.dragging_sash = true;
                    }
                }
                return true;
            },
            .pane_sash => |index| {
                host.pointer.* = sash_css.pointer(.vertical);
                if (left_press) list.dragging_pane_sash = index;
                return true;
            },
            .empty_tabs => {
                if (event.kind == .down and event.button == .right) _ = host.dispatch(host.context, .tab_list_menu, event);
                if (left_press) {
                    const now = now_ms;
                    if (list.last_clicked == null and now - list.last_click_ms <= 400) _ = host.dispatch(host.context, .new_terminal, event);
                    list.last_clicked = null;
                    list.last_click_ms = now;
                }
                return true;
            },
            .content => |pane| {
                if (left_press) {
                    host.focus_panel(host.context);
                    self.setListFocused(false);
                    _ = service.setActive(pane.index);
                }
                return host.dispatch(host.context, .{ .content = .{ .index = pane.index, .rect = pane.rect } }, event);
            },
        }
        return null;
    }

    fn finishListDrag(self: *TerminalTabbedView, service: *TerminalService, rect: ui.Rect, id: usize, hit: Hit, event: *const ui.MouseEvent, host: MouseHost) void {
        for (0..service.count()) |source| {
            const instance = service.at(source).?;
            if (instance.id != id) continue;
            switch (hit) {
                .tab, .split, .kill => |target| service.group.moveGroup(source, target),
                .empty_tabs => service.group.moveGroup(source, null),
                .none => if (host.dispatch(host.context, .{ .move_to_editor = source }, event)) return,
                else => {},
            }
            self.revealActive(service, rect);
            return;
        }
    }

    pub fn revealActive(self: *TerminalTabbedView, service: *TerminalService, rect: ui.Rect) void {
        const l = self.layoutForService(rect, service);
        self.tab_list.reveal(service.group.active, service.count(), ui.cell.snap(l.tabs.h));
    }

    pub fn focusedInstance(self: *const TerminalTabbedView, service: *TerminalService) ?*@import("terminalInstance.zig").TerminalInstance {
        return if (self.tab_list.focused) null else service.active();
    }

    pub fn focusAdjacentGroup(self: *TerminalTabbedView, service: *TerminalService, rect: ui.Rect, next: bool) void {
        if (next) service.next() else service.previous();
        self.revealActive(service, rect);
    }

    pub fn focusListRow(self: *TerminalTabbedView, service: *TerminalService, rect: ui.Rect, next: bool) void {
        if (service.count() == 0) return;
        const index = if (next) @min(service.count() - 1, service.group.active + 1) else service.group.active -| 1;
        service.group.selectTab(index, null, false);
        self.revealActive(service, rect);
    }

    pub fn focusPane(self: *TerminalTabbedView, service: *TerminalService, rect: ui.Rect, next: bool) bool {
        if (!service.group.focusPane(next)) return false;
        self.setListFocused(false);
        self.revealActive(service, rect);
        return true;
    }

    pub fn layoutInstances(self: *TerminalTabbedView, rect: ui.Rect, service: *TerminalService) void {
        const geometry = self.layoutForService(rect, service);
        if (geometry.sash_x == null) self.setListFocused(false);
        service.layout(geometry.terminal);
    }

    pub fn layoutForService(self: *const TerminalTabbedView, rect: ui.Rect, service: *const TerminalService) Layout {
        const config = Config.load(service.options.configuration);
        return self.layout(rect, config, service.count(), service.group.groupCount());
    }

    /// Paints the terminal panel. The emulator's own cells stay cell-based (a
    /// documented exception: the pty grid is not DOM content); the tab strip,
    /// toolbar action strip and every divider are built once as retained DOM
    /// nodes and blitted into the frame at their own rectangles, after the
    /// emulator cells so a chrome blit never overpaints them.
    pub fn render(self: *TerminalTabbedView, grid: *ui.CellGrid, service: *TerminalService, rect: ui.Rect, title_end: usize, title_right: usize, palette: ?*const ThemeColors) !void {
        const l = self.layoutForService(rect, service);
        const panel_bg = tabs.color(palette, "panel.background", .{ 30, 30, 33 });
        const terminal_bg = if (palette) |colors| colors.colorOr("terminal.background", panel_bg) else panel_bg;
        grid.fillRect(l.terminal.x, l.terminal.y, l.terminal.w, l.terminal.h, .{ .bg = ui.cell.packColor(terminal_bg) });
        if (service.active() != null) {
            const group = service.group.groupRange(service.group.active);
            for (group.first..group.end) |index| {
                const pane = service.group.paneRect(l.terminal, index);
                if (pane.w > 0 and pane.h > 0) {
                    try terminal_view.paint(&service.at(index).?.emulator, grid, pane);
                }
            }
        }
        try self.renderChromeDom(grid, service, rect, l, title_end, title_right, palette, panel_bg, terminal_bg);
    }

    fn renderChromeDom(
        self: *TerminalTabbedView,
        grid: *ui.CellGrid,
        service: *const TerminalService,
        rect: ui.Rect,
        l: Layout,
        title_end: usize,
        title_right: usize,
        palette: ?*const ThemeColors,
        panel_bg: ui.Color,
        terminal_bg: ui.Color,
    ) !void {
        const width = ui.cell.snap(rect.w);
        const height = ui.cell.snap(rect.h);
        if (width == 0 or height == 0) return;
        const chrome_toolbar = toolbar(rect, title_end, title_right, toolbarItems(service, l));
        const active_title = if (service.active()) |instance| instance.displayTitle() else null;
        const signature = self.chromeSignature(service, rect, l, chrome_toolbar, active_title, palette);

        const allocator = self.dom_allocator orelse grid.allocator;
        if (self.dom_surface == null or self.dom_surface.?.doc.cols != width or self.dom_surface.?.doc.rows != height) {
            if (self.dom_surface) |*surface| surface.deinit();
            self.dom_surface = try ui.Surface.init(allocator, .{ .cols = width, .rows = height });
            self.dom_allocator = allocator;
            self.dom_root = null;
            self.dom_signature = null;
        }
        if (self.dom_signature != signature) {
            const doc = self.dom_surface.?.document();
            doc.clear();
            self.dom_blit_count = 0;
            const root = try doc.createElement(.div);
            try root.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(width) },
                .height = .{ .cells = @floatFromInt(height) },
            });
            doc.setRoot(root);
            self.dom_root = root;

            const origin_x = ui.cell.snap(rect.x);
            const origin_y = ui.cell.snap(rect.y);
            if (l.sash_x) |sash| {
                const tabs_left = ui.cell.snap(l.tabs.x) -| origin_x;
                const tabs_top = ui.cell.snap(l.tabs.y) -| origin_y;
                const tabs_width = ui.cell.snap(l.tabs.w);
                const tabs_height = ui.cell.snap(l.tabs.h);
                try tabs.renderDom(doc, root, service, &self.tab_list, tabs_left, tabs_top, tabs_width, tabs_height, palette);
                self.pushBlit(l.tabs);
                try appendDivider(doc, root, sash -| origin_x, tabs_top, tabs_height, panel_bg, palette);
                self.pushBlit(.{
                    .x = @floatFromInt(sash),
                    .y = l.tabs.y,
                    .w = 1,
                    .h = l.tabs.h,
                });
            }
            if (chrome_toolbar) |t| {
                try self.appendToolbarDom(doc, root, t, active_title, rect, palette);
            }
            if (service.active() != null) {
                const group = service.group.groupRange(service.group.active);
                for (group.first + 1..group.end) |index| {
                    const pane = service.group.paneRect(l.terminal, index);
                    const previous = service.group.paneRect(l.terminal, index - 1);
                    if (pane.x <= previous.x + previous.w) continue;
                    const divider_x = ui.cell.snap(pane.x) - 1;
                    try appendDivider(doc, root, divider_x -| origin_x, ui.cell.snap(pane.y) -| origin_y, ui.cell.snap(pane.h), terminal_bg, palette);
                    self.pushBlit(.{
                        .x = @floatFromInt(divider_x),
                        .y = pane.y,
                        .w = 1,
                        .h = pane.h,
                    });
                }
            }
            try self.dom_surface.?.paintFrame();
            self.dom_signature = signature;
        }
        const surface = &self.dom_surface.?;
        const origin_x = ui.cell.snap(rect.x);
        const origin_y = ui.cell.snap(rect.y);
        for (self.dom_blits[0..self.dom_blit_count]) |blit| {
            // The chrome surface is panel-sized, so each blit copies the cells
            // from its own source rectangle instead of the top-left corner.
            try grid.blitSub(
                surface.grid(),
                ui.cell.snap(blit.x),
                ui.cell.snap(blit.y),
                ui.cell.snap(blit.x) -| origin_x,
                ui.cell.snap(blit.y) -| origin_y,
                ui.cell.snap(blit.w),
                ui.cell.snap(blit.h),
            );
        }
    }

    fn pushBlit(self: *TerminalTabbedView, rect: ui.Rect) void {
        if (self.dom_blit_count >= self.dom_blits.len) return;
        self.dom_blits[self.dom_blit_count] = rect;
        self.dom_blit_count += 1;
    }

    /// The active terminal name is the flexible child of its picker. Each
    /// action keeps its full cell box, including the dropdown and its padding.
    fn appendToolbarDom(self: *TerminalTabbedView, doc: *ui.Document, root: *ui.Node, t: Toolbar, title: ?[]const u8, rect: ui.Rect, palette: ?*const ThemeColors) !void {
        const row = try doc.createElement(.div);
        try row.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(t.left - ui.cell.snap(rect.x)) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(t.right - t.left) },
            .height = .{ .cells = 1 },
            .display = .flex,
            .overflow = .hidden,
            .color = tabs.color(palette, "foreground", .{ 204, 204, 204 }),
            .background = tabs.color(palette, "panel.background", .{ 30, 30, 33 }),
        });
        _ = try root.appendChild(row);
        if (t.items.picker_width > 0) {
            const picker = try doc.createElement(.div);
            try picker.setStyle(.{ .display = .flex, .width = .{ .cells = @floatFromInt(t.newStart() - t.left) }, .flex_shrink = 0, .overflow = .hidden });
            _ = try row.appendChild(picker);
            try appendToolbarIcon(doc, picker, tabs.runningIcon(palette), 1);
            const label = try doc.createElement(.span);
            try label.setStyle(.{ .flex_grow = 1, .padding = .{ .left = 1 }, .white_space = .nowrap, .overflow = .hidden, .text_overflow = .ellipsis });
            _ = try label.appendText(title orelse "");
            _ = try picker.appendChild(label);
            try appendToolbarIcon(doc, picker, tabs.dropdownIcon(palette), 2);
        }
        try appendToolbarIcon(doc, row, tabs.addIcon(palette), action_width);
        try appendToolbarIcon(doc, row, tabs.dropdownIcon(palette), dropdown_width);
        if (t.items.split) {
            try appendToolbarIcon(doc, row, tabs.splitIcon(palette), action_width);
            try appendToolbarIcon(doc, row, tabs.killIcon(palette), action_width);
        }
        self.pushBlit(.{ .x = @floatFromInt(t.left), .y = rect.y, .w = @floatFromInt(t.right - t.left), .h = 1 });
    }

    fn appendToolbarIcon(doc: *ui.Document, row: *ui.Node, text: []const u8, width: usize) !void {
        const button = try doc.createElement(.div);
        try button.setStyle(.{ .display = .flex, .align_items = .center, .justify_content = .center, .width = .{ .cells = @floatFromInt(width) }, .height = .{ .cells = 1 }, .flex_shrink = 0 });
        _ = try button.appendText(text);
        _ = try row.appendChild(button);
    }

    /// Retained-DOM signature: every input that changes a node, a node
    /// position or a color. Terminal output is deliberately absent; emulator
    /// content is painted by `terminal_view.paint` and never enters this tree.
    fn chromeSignature(
        self: *const TerminalTabbedView,
        service: *const TerminalService,
        rect: ui.Rect,
        l: Layout,
        chrome_toolbar: ?Toolbar,
        active_title: ?[]const u8,
        palette: ?*const ThemeColors,
    ) u64 {
        var hasher = std.hash.Wyhash.init(0);
        const geometry = [_]usize{
            ui.cell.snap(rect.x),                   ui.cell.snap(rect.y),
            ui.cell.snap(rect.w),                   ui.cell.snap(rect.h),
            ui.cell.snap(l.terminal.x),             ui.cell.snap(l.terminal.y),
            ui.cell.snap(l.terminal.w),             ui.cell.snap(l.terminal.h),
            ui.cell.snap(l.tabs.x),                 ui.cell.snap(l.tabs.y),
            ui.cell.snap(l.tabs.w),                 ui.cell.snap(l.tabs.h),
            l.sash_x orelse std.math.maxInt(usize),
        };
        hasher.update(std.mem.asBytes(&geometry));
        const list_state = [_]usize{
            self.tab_list.width,
            self.tab_list.first_visible,
            self.tab_list.hovered orelse std.math.maxInt(usize),
            self.tab_list.drag_target orelse std.math.maxInt(usize),
            self.tab_list.dragged_instance orelse std.math.maxInt(usize),
        };
        hasher.update(std.mem.asBytes(&list_state));
        hasher.update(&[_]u8{@intFromBool(self.tab_list.focused)});
        if (chrome_toolbar) |t| {
            const fields = [_]usize{ t.left, t.right, t.items.picker_width, @intFromBool(t.items.split) };
            hasher.update(std.mem.asBytes(&fields));
        }
        if (active_title) |title| {
            hasher.update(title);
            hasher.update(&[_]u8{0});
        }
        const active = service.group.active;
        hasher.update(std.mem.asBytes(&active));
        const count = service.count();
        hasher.update(std.mem.asBytes(&count));
        for (0..count) |index| {
            const instance = service.at(index).?;
            hasher.update(instance.displayTitle());
            hasher.update(&[_]u8{0});
            hasher.update(instance.labels.description);
            hasher.update(&[_]u8{0});
            const row = [_]u8{ @intFromBool(instance.isRunning()), @intFromBool(instance.tab_selected) };
            hasher.update(&row);
            hasher.update(std.mem.asBytes(&instance.split_weight));
            const group = service.group.groupRange(index);
            const range = [_]usize{ group.first, group.end };
            hasher.update(std.mem.asBytes(&range));
        }
        if (palette) |colors| {
            const pointer = @intFromPtr(colors);
            hasher.update(std.mem.asBytes(&pointer));
        }
        return hasher.final();
    }

    pub fn hitTest(self: *const TerminalTabbedView, service: *const TerminalService, rect: ui.Rect, title_end: usize, title_right: usize, x: usize, y: usize) Hit {
        const l = self.layoutForService(rect, service);
        if (y == ui.cell.snap(rect.y)) {
            if (toolbar(rect, title_end, title_right, toolbarItems(service, l))) |t| {
                if (x < t.left or x >= t.right) return .none;
                const start = t.newStart();
                if (x < start) return .terminal_picker;
                if (x < start + action_width) return .new_terminal;
                if (x < start + action_width + dropdown_width) return .profiles;
                if (x < start + 2 * action_width + dropdown_width) return .{ .split = service.group.active };
                return .{ .kill = service.group.active };
            }
            return .none;
        }
        if (l.sash_x == x and y >= ui.cell.snap(l.tabs.y) and y < ui.cell.snap(l.tabs.y + l.tabs.h)) return .sash;
        if (contains(l.tabs, x, y)) {
            const first = @min(self.tab_list.first_visible, service.count() -| ui.cell.snap(l.tabs.h));
            const index = first + y - ui.cell.snap(l.tabs.y);
            if (index >= service.count()) return .empty_tabs;
            const width = ui.cell.snap(l.tabs.w);
            if (tabs.TerminalTabList.hasActionBar(width)) {
                const end = ui.cell.snap(l.tabs.x) + width;
                if (x == end - 4) return .{ .split = index };
                if (x == end - 2) return .{ .kill = index };
            }
            return .{ .tab = index };
        }
        if (contains(l.terminal, x, y) and service.active() != null) {
            const group = service.group.groupRange(service.group.active);
            for (group.first..group.end) |index| {
                const pane = service.group.paneRect(l.terminal, index);
                if (index > group.first and x + 1 == ui.cell.snap(pane.x)) return .{ .pane_sash = index };
                if (contains(pane, x, y)) return .{ .content = .{ .index = index, .rect = pane } };
            }
        }
        return .none;
    }

    fn toolbarItems(service: *const TerminalService, l: Layout) ToolbarItems {
        const config = Config.load(service.options.configuration);
        const count = service.count();
        const narrow = l.sash_x != null and ui.cell.snap(l.tabs.w) < tabs.midpoint_view_width;
        const active = service.active();
        return .{
            .split = count > 0 and show(config.tabs_show_actions, count, narrow),
            .picker_width = if (active != null and (show(config.tabs_show_active_terminal, count, narrow) or !config.tabs_enabled))
                @min(16, 4 + ui.text.width(active.?.displayTitle()))
            else
                0,
        };
    }

    /// Corresponds to AbstractPaneCompositePart.getToolbarWidth. Panel tabs
    /// get the remaining columns after the active view's toolbar is measured.
    pub fn toolbarWidth(self: *const TerminalTabbedView, rect: ui.Rect, service: *const TerminalService) usize {
        const items = toolbarItems(service, self.layoutForService(rect, service));
        return items.picker_width + items.buttonsWidth() + 2;
    }

    fn toolbar(rect: ui.Rect, title_end: usize, title_right: usize, items: ToolbarItems) ?Toolbar {
        const right = @min(ui.cell.snap(rect.right()), title_right) -| 1;
        const left = @max(title_end + 1, right -| (items.picker_width + items.buttonsWidth()));
        if (right <= left or ui.cell.snap(rect.h) == 0) return null;
        return .{ .left = left, .right = right, .items = items };
    }
};

pub const Layout = struct { terminal: ui.Rect, tabs: ui.Rect = .{}, sash_x: ?usize = null };
const action_width = 3;
const dropdown_width = 2;

const ToolbarItems = struct {
    picker_width: usize,
    split: bool,

    fn buttonsWidth(self: ToolbarItems) usize {
        return action_width + dropdown_width + @as(usize, @intFromBool(self.split)) * 2 * action_width;
    }
};

const Toolbar = struct {
    left: usize,
    right: usize,
    items: ToolbarItems,

    fn newStart(self: Toolbar) usize {
        const picker = if (self.items.picker_width > 0) @max(4, (self.right - self.left) -| self.items.buttonsWidth()) else 0;
        return self.left + picker;
    }
};

pub const Hit = union(enum) {
    none,
    tab: usize,
    new_terminal,
    profiles,
    terminal_picker,
    split: usize,
    kill: usize,
    sash,
    pane_sash: usize,
    empty_tabs,
    content: struct { index: usize, rect: ui.Rect },
};

fn show(setting: Config.Show, count: usize, narrow: bool) bool {
    return switch (setting) {
        .always => true,
        .singleTerminal => count == 1,
        .singleTerminalOrNarrow => count == 1 or narrow,
        .never => false,
    };
}

pub const contains = @import("../../../../base/browser/ui/geometry.zig").contains;

/// Vertical split divider as DOM: a one-cell column with the panel/terminal
/// background and one `│` glyph per row, matching the former per-cell paint.
fn appendDivider(doc: *ui.Document, parent: *ui.Node, left: usize, top: usize, height: usize, background: ui.Color, palette: ?*const ThemeColors) !void {
    if (height == 0) return;
    const foreground = tabs.color(palette, "terminal.border", .{ 69, 69, 69 });
    const column = try doc.createElement(.div);
    try column.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = 1 },
        .height = .{ .cells = @floatFromInt(height) },
        .background = background,
        .color = foreground,
        .overflow = .hidden,
    });
    _ = try parent.appendChild(column);
    var row: usize = 0;
    while (row < height) : (row += 1) {
        _ = try domText.append(doc, column, 0, row, 1, "│", .{ .color = foreground });
    }
}
