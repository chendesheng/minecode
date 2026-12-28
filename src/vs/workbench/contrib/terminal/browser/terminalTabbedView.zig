// Port of src/vs/workbench/contrib/terminal/browser/terminalTabbedView.ts.
// SplitView is measured in cells. PanelPart supplies the title area.
// The tab list, toolbar and vertical dividers share the window document
// with the emulator text runs. Mouse reporting to the PTY uses coordinates
// relative to the targeted pane. The active emulator publishes its caret
// in cells relative to the focused terminal container. The tab strip scrolls
// through a retained `ui.ScrollView` below the terminal toolbar.

const std = @import("std");
const ui = @import("ui");
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;
const panel_part = @import("../../../browser/parts/panel/panelPart.zig");
const TerminalService = @import("./terminalService.zig").TerminalService;
const Config = @import("../common/terminalConfiguration.zig").Config;
const sash_ui = @import("../../../../base/browser/ui/sash/sash.zig");
const split_view = @import("../../../../base/browser/ui/splitview/splitview.zig");
const tabs = @import("./terminalTabsList.zig");
const terminal_view = @import("./terminalRenderer.zig");
const list_service = @import("../../../../platform/list/browser/listService.zig");

pub const TerminalTabbedView = struct {
    const Capture = sash_ui.MouseEventFactory;
    capture: ?Capture = null,
    host: ?MouseHost = null,
    service: ?*TerminalService = null,
    panel_rect: ui.Rect = .{},
    visible_tabs: usize = 0,
    tab_list: tabs.TerminalTabList = .{},
    list_focus: ?list_service.ListFocus = null,
    list_service: ?*list_service.ListService = null,
    width_storage_path: ?[]u8 = null,
    on_list_focus: ?struct { context: *anyopaque, changed: *const fn (*anyopaque) void } = null,

    // Emulator output and retained toolbar, tabs and dividers are sibling
    // subtrees. Only changes to the chrome invalidate its signature.
    terminals: @import("../../../../base/browser/ui/viewBody.zig").ViewBody = .{},
    body: @import("../../../../base/browser/ui/viewBody.zig").ViewBody = .{},
    dom_signature: ?u64 = null,
    tabs_scroll: ?*ui.ScrollView = null,
    tabs_scroll_allocator: ?std.mem.Allocator = null,

    pub fn mount(self: *TerminalTabbedView, parent: *ui.Node) !void {
        try self.terminals.mountWithListener(parent, self.inputListener());
        try self.body.mountWithListener(parent, self.inputListener());
        for ([_]*ui.Node{ self.terminals.element.?, self.body.element.? }) |element| {
            if (!element.isFocusableFlag()) {
                element.setFocusable(true);
                try element.setTabIndex(-1);
            }
        }
    }

    pub fn focusActive(self: *TerminalTabbedView) void {
        const target = if (self.tab_list.focused) self.body.element else self.terminals.element;
        if (target) |element| _ = element.focus();
    }

    pub fn setListFocused(self: *TerminalTabbedView, focused: bool) void {
        if (self.tab_list.focused == focused) return;
        self.tab_list.focused = focused;
        if (self.list_focus) |*focus| focus.setFocused(focused);
        if (focused) {
            if (self.service) |service| self.syncListSelection(service);
            self.tab_list.focus_index = self.tab_list.selection_index;
        }
        if (focused) {
            self.focusActive();
        } else if (self.body.element) |node| {
            if (node.contains(node.ownerDocument().focusedElement())) self.focusActive();
        }
        if (self.on_list_focus) |listener| listener.changed(listener.context);
    }

    pub fn attachList(self: *TerminalTabbedView, service: *list_service.ListService) !void {
        if (self.list_focus != null) return;
        self.list_service = service;
        self.list_focus = .init(service.allocator);
        errdefer {
            self.list_focus.?.deinit();
            self.list_focus = null;
        }
        const focus = if (self.list_focus) |*value| value else unreachable;
        try service.register(.{
            .context = self,
            .focus = focus,
            .run = runListCommand,
            .selection_count = listSelectionCount,
            .multiple_selection_support = true,
            .selection_navigation = true,
            .scroll_boundary = listScrollBoundary,
            .has_focus = listHasFocus,
            .focus_index = listFocusIndex,
            .selection_indices = listSelectionIndices,
            .set_selection_indices = setListSelectionIndices,
            .clear_selection = clearListSelection,
        });
        if (self.tab_list.focused) self.list_focus.?.setFocused(true);
    }

    fn listSelectionCount(context: *anyopaque) usize {
        const self: *TerminalTabbedView = @ptrCast(@alignCast(context));
        const service = self.service orelse return 0;
        self.syncListSelection(service);
        return if (self.tab_list.selection_index != null) 1 else 0;
    }

    fn syncListSelection(self: *TerminalTabbedView, service: *const TerminalService) void {
        const count = service.count();
        if (count == 0) {
            self.tab_list.selection_index = null;
            self.tab_list.focus_index = null;
            self.tab_list.last_active_index = null;
            return;
        }
        const active = @min(service.group.active, count - 1);
        if (self.tab_list.last_active_index == null or self.tab_list.last_active_index.? != active) {
            self.tab_list.selection_index = active;
        }
        self.tab_list.last_active_index = active;
        if (self.tab_list.selection_index) |selected| {
            if (selected >= count) self.tab_list.selection_index = active;
        }
        if (self.tab_list.focus_index) |focused| {
            if (focused >= count) self.tab_list.focus_index = self.tab_list.selection_index;
        } else if (self.tab_list.focused) {
            self.tab_list.focus_index = self.tab_list.selection_index;
        }
    }

    fn listHasFocus(context: *anyopaque) bool {
        const self: *TerminalTabbedView = @ptrCast(@alignCast(context));
        const service = self.service orelse return false;
        self.syncListSelection(service);
        return if (self.tab_list.focus_index) |index| index < service.count() else false;
    }

    fn listFocusIndex(context: *anyopaque) ?usize {
        const self: *TerminalTabbedView = @ptrCast(@alignCast(context));
        const service = self.service orelse return null;
        self.syncListSelection(service);
        const index = self.tab_list.focus_index orelse return null;
        return if (index < service.count()) index else null;
    }

    fn listSelectionIndices(context: *anyopaque) []const usize {
        const self: *TerminalTabbedView = @ptrCast(@alignCast(context));
        const service = self.service orelse return &.{};
        self.syncListSelection(service);
        const index = self.tab_list.selection_index orelse return &.{};
        self.tab_list.selection_buffer[0] = index;
        return self.tab_list.selection_buffer[0..1];
    }

    fn setListSelectionIndices(context: *anyopaque, indices: []const usize) void {
        const self: *TerminalTabbedView = @ptrCast(@alignCast(context));
        const service = self.service orelse return;
        const count = service.count();
        const next: ?usize = if (indices.len > 0 and indices[0] < count) indices[0] else null;
        self.syncListSelection(service);
        if (self.tab_list.selection_index == next) return;
        self.tab_list.selection_index = next;
        if (self.list_focus) |*focus| focus.notifySelectionChanged();
    }

    fn clearListSelection(context: *anyopaque, _: bool) void {
        const self: *TerminalTabbedView = @ptrCast(@alignCast(context));
        const service = self.service orelse return;
        if (self.tab_list.selection_index == null and self.tab_list.focus_index == null) return;
        self.tab_list.selection_index = null;
        self.tab_list.focus_index = null;
        service.group.clearTabSelection();
        if (self.list_focus) |*focus| focus.notifySelectionChanged();
    }

    fn listScrollBoundary(context: *anyopaque) list_service.ListScrollBoundary {
        const self: *TerminalTabbedView = @ptrCast(@alignCast(context));
        const service = self.service orelse return .none;
        return list_service.scrollBoundaryFor(
            @floatFromInt(self.tab_list.first_visible),
            @floatFromInt(service.count()),
            @floatFromInt(self.visible_tabs),
        );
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
        if (self.list_focus) |*focus| focus.deinit();
        self.list_focus = null;
        self.list_service = null;
        self.unmount();
    }

    pub fn unmount(self: *TerminalTabbedView) void {
        self.cancelDrag();
        self.service = null;
        if (self.tabs_scroll) |view| if (self.tabs_scroll_allocator) |allocator| allocator.destroy(view);
        self.tabs_scroll = null;
        self.tabs_scroll_allocator = null;
        self.terminals.deinit();
        self.body.deinit();
        self.dom_signature = null;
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
        const width = result.terminal.w.snap();
        if (width < tabs.narrow_view_width + 2 or !shouldShowTabs(config, instances, groups)) return result;
        const list_width = @min(self.tab_list.width, width - tabs.narrow_view_width - 1);
        const cells = ui.LayoutUnit.fromUsize(list_width);
        result.tabs = result.terminal;
        result.tabs.w = cells;
        result.terminal.w = result.terminal.w.sub(cells.add(ui.LayoutUnit.one));
        if (config.tabs_location == .left) {
            result.terminal.x = result.terminal.x.add(cells.add(ui.LayoutUnit.one));
        } else {
            result.tabs.x = result.tabs.x.add(result.terminal.w).add(ui.LayoutUnit.one);
        }
        result.sash_x = if (config.tabs_location == .left)
            ui.cell.snap(result.tabs.floatX() + result.tabs.floatW())
        else
            result.tabs.x.snap() - 1;
        return result;
    }

    fn tabSashState(l: Layout, config: Config) sash_ui.SashState {
        const tab_width = l.tabs.w.snap();
        const terminal_width = l.terminal.w.snap();
        const total = tab_width + terminal_width;
        const tab_size: split_view.ViewSize = .{
            .size = tab_width,
            .minimum = tabs.narrow_view_width,
            .maximum = @min(tabs.maximum_width, total -| tabs.narrow_view_width),
        };
        const terminal_size: split_view.ViewSize = .{
            .size = terminal_width,
            .minimum = tabs.narrow_view_width,
            .maximum = total -| tabs.narrow_view_width,
        };
        return split_view.sashState(if (config.tabs_location == .left) .{ tab_size, terminal_size } else .{ terminal_size, tab_size });
    }

    fn paneSashState(service: *const TerminalService, l: Layout, index: usize) sash_ui.SashState {
        if (index == 0 or index >= service.count() or service.group.groupRange(index).first == index) return .disabled;
        const left = service.group.paneRect(l.terminal, index - 1);
        const right = service.group.paneRect(l.terminal, index);
        const left_width = left.w.snap();
        const right_width = right.w.snap();
        const total = left_width + right_width;
        return split_view.sashState(.{
            .{ .size = left_width, .minimum = 2, .maximum = total -| 2 },
            .{ .size = right_width, .minimum = 2, .maximum = total -| 2 },
        });
    }

    /// Only PTY mouse reporting, terminal resize and OSC pointer output
    /// depend on the native window. Commands use the terminal contribution.
    pub const MouseHost = struct {
        context: *anyopaque,
        pointer: *ui.Pointer,
        actions: *@import("terminalActions.zig").TerminalActionServices,
        menus: @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService,
        sync_size: *const fn (*anyopaque) void,
        report_mouse: *const fn (*anyopaque, usize, ui.Rect, *const ui.MouseEvent) bool,

        fn kill(self: MouseHost, index: usize, selected: bool) void {
            const service = self.actions.slot.* orelse return;
            if (selected) service.killSelectedTabs(index) else service.kill(index);
            self.actions.panel_instances_removed(self.actions.context, service) catch {};
        }

        fn split(self: MouseHost, index: usize) void {
            const service = self.actions.slot.* orelse return;
            service.splitSelectedTabs(index) catch return;
            self.actions.reveal_panel(self.actions.context) catch {};
        }
    };

    pub fn cancelDrag(self: *TerminalTabbedView) void {
        if (self.capture) |events| events.dispose();
        self.capture = null;
        self.tab_list.dragging_sash = false;
        self.tab_list.dragging_pane_sash = null;
        self.tab_list.dragged_instance = null;
        self.tab_list.drag_target = null;
    }

    fn isContextClick(event: *const ui.MouseEvent) bool {
        if (event.kind != .down) return false;
        return event.button == .right or (event.button == .left and @import("builtin").os.tag == .macos and event.mods.ctrl);
    }

    fn inputListener(self: *TerminalTabbedView) ui.Listener {
        return .{ .context = self, .mouse_down = onMouse, .mouse_up = onMouse, .mouse_move = onMouse, .mouse_leave = onMouseLeave, .wheel = onMouse, .key_down = onKey };
    }

    fn onKey(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *TerminalTabbedView = @ptrCast(@alignCast(ctx.?));
        const service = self.service orelse return;
        if (self.tab_list.focused) {
            switch (event.key) {
                .up, .down => {
                    if (self.list_service) |lists| {
                        lists.navigate(if (event.key == .down) .focus_next else .focus_previous) catch {};
                    } else self.focusListRow(service, self.panel_rect, event.key == .down);
                },
                .delete => if (self.host) |host| host.kill(self.tab_list.focus_index orelse service.group.active, true),
                .enter => self.activateFocusedTab(service),
                .escape, .tab => self.setListFocused(false),
                else => {},
            }
        } else {
            if (!self.handleNavigation(event)) {
                const instance = service.active() orelse return;
                if (!instance.handleKey(event)) return;
            }
        }
        event.preventDefault();
        event.stopPropagation();
    }

    fn handleNavigation(self: *TerminalTabbedView, event: *const ui.KeyEvent) bool {
        const actions = (self.host orelse return false).actions;
        if (event.mods.alt and !event.mods.shift) {
            switch (event.key) {
                .left, .up, .right, .down => return actions.focusPane(event.key == .right or event.key == .down),
                else => {},
            }
        } else if (event.mods.ctrl and !event.mods.shift) {
            switch (event.key) {
                .page_up, .page_down => {
                    actions.run(if (event.key == .page_down) .focus_next else .focus_previous) catch return false;
                    return true;
                },
                else => {},
            }
        }
        return false;
    }

    fn onMouseLeave(ctx: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *TerminalTabbedView = @ptrCast(@alignCast(ctx.?));
        self.tab_list.hovered = null;
    }

    fn onMouse(ctx: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *TerminalTabbedView = @ptrCast(@alignCast(ctx.?));
        if (event.kind == .cancel) {
            self.cancelDrag();
            event.stopPropagation();
            return;
        }
        const service = self.service orelse return;
        const host = self.host orelse return;
        const root = self.body.element orelse return;
        const window = root.ownerDocument().defaultView() orelse return;
        const target = if (self.capture != null) window.elementFromPoint(event.x, event.y) catch null else event.target;
        const hit = self.resolveTarget(service, target);
        const now = @import("../../../../base/common/timeCompat.zig").milliTimestamp(service.io);
        const handled = self.handleTarget(service, self.panel_rect, hit, event, now, host) orelse false;
        if (event.kind == .up) self.cancelDrag();
        const list = &self.tab_list;
        if (self.capture == null and (list.dragged_instance != null or list.dragging_sash or list.dragging_pane_sash != null)) {
            self.capture = Capture.init(root, self, onMouse) catch {
                self.cancelDrag();
                return;
            };
        }
        if (handled) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn handleTarget(self: *TerminalTabbedView, service: *TerminalService, rect: ui.Rect, hit: Hit, event: *const ui.MouseEvent, now_ms: i64, host: MouseHost) ?bool {
        const config = Config.load(service.options.configuration);
        const left_press = event.kind == .down and event.button == .left;
        var geometry = self.layoutForService(rect, service);
        const list = &self.tab_list;
        if (list.dragging_pane_sash) |index| {
            if (event.kind == .up or service.at(index) == null) list.dragging_pane_sash = null;
            if (event.kind == .move and service.at(index) != null) {
                service.group.resizePaneBoundary(geometry.terminal, index, event.x);
                host.sync_size(host.context);
                geometry = self.layoutForService(rect, service);
            }
            host.pointer.* = sash_ui.pointerFor(.vertical, paneSashState(service, geometry, index));
            return true;
        }
        if (list.dragging_sash) {
            if (event.kind == .up) {
                list.dragging_sash = false;
                self.storeListWidth(service.io) catch {};
            }
            if (event.kind == .move) {
                const width = if (config.tabs_location == .left)
                    event.x -| rect.x.snap()
                else
                    ui.cell.snap(rect.floatX() + rect.floatW()) -| event.x -| 1;
                list.resize(width);
                host.sync_size(host.context);
                geometry = self.layoutForService(rect, service);
            }
            host.pointer.* = sash_ui.pointerFor(.vertical, tabSashState(geometry, config));
            return true;
        }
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
                .tab, .split, .kill => |index| if (event.y > rect.y.snap()) index else null,
                else => null,
            };
        }
        if (event.kind == .wheel and (hit == .tab or hit == .empty_tabs or hit == .split or hit == .kill) and event.y != rect.y.snap()) {
            if (self.tabs_scroll) |view| {
                if (view.handleWheel(event)) return true;
            }
            list.scroll(event.delta_y, service.count(), geometry.tabs.h.snap());
            if (self.list_focus) |*focus| focus.notifyScrollChanged();
            return true;
        }
        switch (hit) {
            .none => {},
            .tab => |index| {
                host.pointer.* = .pointer;
                if (event.kind == .down and event.button == .middle) host.kill(index, false);
                if (event.kind == .down and event.button == .right) host.actions.showMenu(.{ .tab = index }, host.menus, .mouse(event)) catch {};
                if (left_press) {
                    if (event.mods.alt) {
                        host.split(index);
                        return true;
                    }
                    const anchor = if (event.mods.shift) service.group.active else null;
                    service.group.selectTab(index, anchor, event.mods.ctrl);
                    self.tab_list.selection_index = index;
                    self.tab_list.focus_index = index;
                    self.tab_list.last_active_index = service.group.active;
                    if (self.list_focus) |*focus| focus.notifySelectionChanged();
                    const id = service.at(index).?.id;
                    const now = now_ms;
                    const double_click = list.last_clicked == id and now - list.last_click_ms <= 400;
                    list.last_clicked = id;
                    list.last_click_ms = now;
                    list.dragged_instance = id;
                    list.drag_start_y = event.y;
                    self.setListFocused(!double_click and config.tabs_focus_mode == .doubleClick);
                    host.actions.focus_panel(host.actions.context);
                }
                return true;
            },
            .new_terminal, .profiles, .terminal_picker, .split, .kill => {
                host.pointer.* = .pointer;
                if (event.y > rect.y.snap() and event.kind == .down) {
                    switch (hit) {
                        .split, .kill => |index| {
                            if (event.button == .middle) host.kill(index, false);
                            if (event.button == .right) host.actions.showMenu(.{ .tab = index }, host.menus, .mouse(event)) catch {};
                        },
                        else => {},
                    }
                }
                if (left_press) switch (hit) {
                    .new_terminal => host.actions.newPanelTerminal() catch {},
                    .profiles => host.actions.showMenu(.{ .profiles = null }, host.menus, .mouse(event)) catch {},
                    .terminal_picker => host.actions.showMenu(.switch_instance, host.menus, .mouse(event)) catch {},
                    .split => |index| host.split(index),
                    .kill => |index| host.kill(index, true),
                    else => unreachable,
                };
                return true;
            },
            .sash => {
                const state = tabSashState(geometry, config);
                if (state == .disabled) return null;
                host.pointer.* = sash_ui.pointerFor(.vertical, state);
                if (event.kind == .down and event.button == .right) host.actions.showMenu(.tab_list, host.menus, .mouse(event)) catch {};
                if (left_press) {
                    const now = now_ms;
                    const double_click = if (list.last_sash_click_ms) |previous| now - previous <= 400 else false;
                    list.last_sash_click_ms = if (double_click) null else now;
                    if (double_click) {
                        const ideal = tabs.TerminalTabList.idealWidth(service);
                        list.resize(if (list.width == ideal) tabs.narrow_view_width else ideal);
                        self.storeListWidth(service.io) catch {};
                        host.sync_size(host.context);
                    } else {
                        list.dragging_sash = true;
                    }
                }
                return true;
            },
            .pane_sash => |index| {
                const state = paneSashState(service, geometry, index);
                if (state == .disabled) return null;
                host.pointer.* = sash_ui.pointerFor(.vertical, state);
                if (left_press) list.dragging_pane_sash = index;
                return true;
            },
            .empty_tabs => {
                if (event.kind == .down and event.button == .right) host.actions.showMenu(.tab_list, host.menus, .mouse(event)) catch {};
                if (left_press) {
                    const now = now_ms;
                    if (list.last_clicked == null and now - list.last_click_ms <= 400) host.actions.newPanelTerminal() catch {};
                    list.last_clicked = null;
                    list.last_click_ms = now;
                }
                return true;
            },
            .content => |pane| {
                if (left_press) {
                    host.actions.focus_panel(host.actions.context);
                    self.setListFocused(false);
                    _ = service.setActive(pane.index);
                }
                if (isContextClick(event)) {
                    // Shift forces the context menu for applications that
                    // asked for mouse reporting; otherwise a captured right
                    // click belongs to the application.
                    const instance = service.at(pane.index) orelse return true;
                    if (event.mods.shift or !instance.emulator.mouseReporting()) {
                        host.actions.showMenu(.{ .instance = instance.id }, host.menus, .mouse(event)) catch {};
                        return true;
                    }
                }
                return host.report_mouse(host.context, pane.index, pane.rect, event);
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
                .none => if (host.actions.part.viewAt(event.x, event.y)) |pane| {
                    service.moveToEditor(pane, source) catch return;
                    host.actions.reveal_editor(host.actions.context, true) catch {};
                    return;
                },
                else => {},
            }
            self.revealActive(service, rect);
            return;
        }
    }

    pub fn revealActive(self: *TerminalTabbedView, service: *TerminalService, rect: ui.Rect) void {
        const l = self.layoutForService(rect, service);
        const visible_tabs = if (l.sash_x != null) l.tabs.h.snap() else 0;
        const tabs_resized = self.visible_tabs != visible_tabs;
        self.visible_tabs = visible_tabs;
        self.tab_list.reveal(service.group.active, service.count(), l.tabs.h.snap());
        if (tabs_resized) if (self.list_focus) |*focus| focus.notifyScrollChanged();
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
        self.syncListSelection(service);
        const current = self.tab_list.focus_index orelse self.tab_list.selection_index orelse service.group.active;
        const index = if (next) @min(service.count() - 1, current + 1) else current -| 1;
        self.tab_list.focus_index = index;
        self.revealFocused(service, rect);
        if (self.list_focus) |*focus| focus.notifySelectionChanged();
    }

    fn revealFocused(self: *TerminalTabbedView, service: *TerminalService, rect: ui.Rect) void {
        const l = self.layoutForService(rect, service);
        const visible_tabs = if (l.sash_x != null) l.tabs.h.snap() else 0;
        const tabs_resized = self.visible_tabs != visible_tabs;
        self.visible_tabs = visible_tabs;
        self.tab_list.reveal(self.tab_list.focus_index orelse service.group.active, service.count(), l.tabs.h.snap());
        if (tabs_resized) if (self.list_focus) |*focus| focus.notifyScrollChanged();
    }

    fn activateFocusedTab(self: *TerminalTabbedView, service: *TerminalService) void {
        const index = self.tab_list.focus_index orelse self.tab_list.selection_index orelse return;
        if (index >= service.count()) return;
        service.group.selectTab(index, null, false);
        self.tab_list.selection_index = index;
        self.tab_list.last_active_index = service.group.active;
        self.tab_list.focus_index = index;
        self.revealActive(service, self.panel_rect);
        self.setListFocused(false);
    }

    fn runListCommand(context: *anyopaque, operation: list_service.Navigation) !void {
        const self: *TerminalTabbedView = @ptrCast(@alignCast(context));
        const service = self.service orelse return;
        const count = service.count();
        switch (operation) {
            .focus_previous => self.focusListRow(service, self.panel_rect, false),
            .focus_next => self.focusListRow(service, self.panel_rect, true),
            .focus_first, .focus_last => {
                if (count == 0) return;
                const index = if (operation == .focus_first) 0 else count - 1;
                self.tab_list.focus_index = index;
                self.revealFocused(service, self.panel_rect);
            },
            .focus_previous_page, .focus_next_page => {
                if (count == 0) return;
                self.syncListSelection(service);
                const current: isize = @intCast(self.tab_list.focus_index orelse self.tab_list.selection_index orelse service.group.active);
                const amount: isize = @intCast(@max(self.visible_tabs, 1));
                const delta: isize = if (operation == .focus_next_page) amount else -amount;
                const target = std.math.clamp(current + delta, 0, @as(isize, @intCast(count - 1)));
                self.tab_list.focus_index = @intCast(target);
                self.revealFocused(service, self.panel_rect);
            },
            .select => self.activateFocusedTab(service),
            else => {},
        }
    }

    pub fn focusPane(self: *TerminalTabbedView, service: *TerminalService, rect: ui.Rect, next: bool) bool {
        if (!service.group.focusPane(next)) return false;
        self.setListFocused(false);
        self.revealActive(service, rect);
        return true;
    }

    pub fn layoutForService(self: *const TerminalTabbedView, rect: ui.Rect, service: *const TerminalService) Layout {
        const config = Config.load(service.options.configuration);
        return self.layout(rect, config, service.count(), service.group.groupCount());
    }

    /// The terminal container and tabs are siblings under the panel.
    pub fn render(self: *TerminalTabbedView, parent: *ui.Node, service: *TerminalService, rect: ui.Rect, title_end: usize, title_right: usize, palette: ?*const ThemeColors) !void {
        try self.layoutDom(parent, service, rect, title_end, title_right, palette, true);
    }

    pub fn layoutDom(self: *TerminalTabbedView, parent: *ui.Node, service: *TerminalService, rect: ui.Rect, title_end: usize, title_right: usize, palette: ?*const ThemeColors, paint: bool) !void {
        self.service = service;
        self.panel_rect = rect;
        self.syncListSelection(service);
        const l = self.layoutForService(rect, service);
        if (!paint) {
            if (l.sash_x == null) self.setListFocused(false);
            service.layout(l.terminal);
        }
        const visible_tabs = if (l.sash_x != null) l.tabs.h.snap() else 0;
        const tabs_resized = self.visible_tabs != visible_tabs;
        self.visible_tabs = visible_tabs;
        const panel_bg = tabs.color(palette, "panel.background", .{ 30, 30, 33 });
        const terminal_bg = if (palette) |colors| colors.colorOr("terminal.background", panel_bg) else panel_bg;
        try self.mount(parent);
        const container = try self.terminals.layout(l.terminal.x.snap(), l.terminal.y.snap(), l.terminal.w.snap(), l.terminal.h.snap(), terminal_bg);
        const doc = container.ownerDocument();
        if (paint) doc.clearTextCursor(container);
        // A pane is visible only while its active group's split contains it.
        // Hide first and let the loop below restore the retained nodes that
        // are still in that range; no terminal output nodes are recreated.
        var existing = container.firstChild();
        while (existing) |node| : (existing = node.nextSibling()) node.setStyle(.{ .display = .none }) catch {};
        if (service.active() != null) {
            const group = service.group.groupRange(service.group.active);
            for (group.first..group.end) |index| {
                const pane = service.group.paneRect(l.terminal, index);
                if (pane.floatW() > 0 and pane.floatH() > 0) {
                    const node = findTerminalContentNode(container, index) orelse blk: {
                        const created = try parent.ownerDocument().createElement(.div);
                        try created.setAttribute("data-terminal", "content");
                        _ = try container.appendChild(created);
                        break :blk created;
                    };
                    var buf: [32]u8 = undefined;
                    try node.setAttribute("data-index", try std.fmt.bufPrint(&buf, "{d}", .{index}));
                    try node.setStyle(.{ .position = .absolute, .left = .{ .cells = @floatFromInt(pane.x.snap() -| l.terminal.x.snap()) }, .top = .{ .cells = @floatFromInt(pane.y.snap() -| l.terminal.y.snap()) }, .width = .{ .cells = @floatCast(pane.floatW()) }, .height = .{ .cells = @floatCast(pane.floatH()) }, .overflow = .hidden, .pointer = .text });
                    if (paint) {
                        const emulator = &service.at(index).?.emulator;
                        try terminal_view.render(emulator, node, 0, 0, pane.w.snap(), pane.h.snap());
                        if (index == service.group.active) {
                            terminal_view.publishCursor(emulator, container, pane.x.snap() -| l.terminal.x.snap(), pane.y.snap() -| l.terminal.y.snap(), pane.w.snap(), pane.h.snap());
                        }
                    }
                }
            }
        }
        try self.renderChromeDom(service, rect, l, title_end, title_right, palette, panel_bg, terminal_bg);
        if (tabs_resized) if (self.list_focus) |*focus| focus.notifyScrollChanged();
    }

    fn configureTabsScroll(
        self: *TerminalTabbedView,
        doc: *ui.Document,
        parent: *ui.Node,
        service: *const TerminalService,
        left: usize,
        top: usize,
        width: usize,
        height: usize,
        palette: ?*const ThemeColors,
    ) !*ui.ScrollView {
        const style = @import("../../../browser/themeColors.zig").scrollbarStyle(palette);
        const panel_bg = tabs.color(palette, "panel.background", .{ 30, 30, 33 });
        const options: ui.ScrollViewOptions = .{
            .left = @floatFromInt(left),
            .top = @floatFromInt(top),
            .width = width,
            .height = height,
            .content_height = service.count(),
            .initial_scroll = @min(self.tab_list.first_visible, service.count() -| height),
            .scrollbar = true,
            .track_color = style.track,
            .thumb_color = style.thumb,
            .thumb_hover_color = style.hover,
            .thumb_active_color = style.active,
            .always_consume_mouse_wheel = true,
            .wheel_scroll_scale = 1,
            .background = panel_bg,
            .on_scroll = .{ .context = self, .callback = onTabsScroll },
        };
        if (self.tabs_scroll) |view| {
            if (view.doc == doc) {
                if (view.root.parent != parent) _ = try parent.appendChild(view.root);
                view.contentNode().clearChildren();
                try view.reconfigure(options);
                try view.root.setAttribute("role", "listbox");
                try view.root.setAttribute("data-terminal", "empty_tabs");
                return view;
            }
            if (self.tabs_scroll_allocator) |allocator| allocator.destroy(view);
            self.tabs_scroll = null;
            self.tabs_scroll_allocator = null;
        }
        const allocator = doc.allocator;
        const view = try allocator.create(ui.ScrollView);
        errdefer allocator.destroy(view);
        try view.init(doc, parent, options);
        try view.root.setAttribute("role", "listbox");
        try view.root.setAttribute("data-terminal", "empty_tabs");
        self.tabs_scroll = view;
        self.tabs_scroll_allocator = allocator;
        return view;
    }

    fn onTabsScroll(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *TerminalTabbedView = @ptrCast(@alignCast(context orelse return));
        const service = self.service orelse return;
        const height = self.visible_tabs;
        const next = @min(top, service.count() -| height);
        if (self.tab_list.first_visible == next) return;
        self.tab_list.first_visible = next;
        if (self.list_focus) |*focus| focus.notifyScrollChanged();
        if (self.body.element) |element| if (element.ownerDocument().defaultView()) |window| window.requestPresentation();
    }

    fn renderChromeDom(
        self: *TerminalTabbedView,
        service: *const TerminalService,
        rect: ui.Rect,
        l: Layout,
        title_end: usize,
        title_right: usize,
        palette: ?*const ThemeColors,
        panel_bg: ui.Color,
        terminal_bg: ui.Color,
    ) !void {
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        const config = Config.load(service.options.configuration);
        const chrome_toolbar = toolbar(rect, title_end, title_right, toolbarItems(service, l));
        const active_title = if (service.active()) |instance| instance.displayTitle() else null;
        const signature = self.chromeSignature(service, rect, l, chrome_toolbar, active_title, palette);

        const root = try self.body.layout(rect.x.snap(), rect.y.snap(), width, height, null);
        root.setPointerEvents(false);
        if (self.dom_signature != signature or root.firstChild() == null) {
            const doc = root.ownerDocument();
            const origin_x = rect.x.snap();
            const origin_y = rect.y.snap();
            const tabs_scroll_root: ?*ui.Node = if (self.tabs_scroll) |view| view.root else null;
            var existing = root.firstChild();
            while (existing) |node| {
                existing = node.next;
                if (node != tabs_scroll_root) node.remove();
            }
            if (l.sash_x) |sash| {
                const tabs_left = l.tabs.x.snap() -| origin_x;
                const tabs_top = l.tabs.y.snap() -| origin_y;
                const tabs_width = l.tabs.w.snap();
                const tabs_height = l.tabs.h.snap();
                const tabs_view = try self.configureTabsScroll(doc, root, service, tabs_left, tabs_top, tabs_width, tabs_height, palette);
                try tabs.renderRows(doc, tabs_view.contentNode(), service, &self.tab_list, tabs_view.viewportWidth(), tabs_height, palette);
                try appendDivider(doc, root, sash -| origin_x, tabs_top, tabs_height, panel_bg, palette, null, tabSashState(l, config));
            } else if (tabs_scroll_root) |scroll_root| {
                var style_value = scroll_root.style();
                style_value.display = .none;
                try scroll_root.setStyle(style_value);
            }
            if (chrome_toolbar) |t| {
                try appendToolbarDom(doc, root, t, active_title, rect, palette);
            }
            if (service.active() != null) {
                const group = service.group.groupRange(service.group.active);
                for (group.first + 1..group.end) |index| {
                    const pane = service.group.paneRect(l.terminal, index);
                    const previous = service.group.paneRect(l.terminal, index - 1);
                    if (pane.floatX() <= previous.floatX() + previous.floatW()) continue;
                    const divider_x = pane.x.snap() - 1;
                    try appendDivider(doc, root, divider_x -| origin_x, pane.y.snap() -| origin_y, pane.h.snap(), terminal_bg, palette, index, paneSashState(service, l, index));
                }
            }
            self.dom_signature = signature;
        }
    }

    /// The active terminal name is the flexible child of its picker. Each
    /// action keeps its full cell box, including the dropdown and its padding.
    fn appendToolbarDom(doc: *ui.Document, root: *ui.Node, t: Toolbar, title: ?[]const u8, rect: ui.Rect, palette: ?*const ThemeColors) !void {
        const row = try doc.createElement(.div);
        try row.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(t.left - rect.x.snap()) },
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
            try picker.setAttribute("data-terminal", "terminal_picker");
            try picker.setAttribute("role", "button");
            try picker.setStyle(.{ .display = .flex, .width = .{ .cells = @floatFromInt(t.newStart() - t.left) }, .flex_shrink = 0, .overflow = .hidden });
            _ = try row.appendChild(picker);
            try appendToolbarIcon(doc, picker, tabs.runningIcon(palette), 1, null);
            const label = try doc.createElement(.span);
            try label.setStyle(.{ .flex_grow = 1, .padding = .{ .left = 1 }, .white_space = .nowrap, .overflow = .hidden, .text_overflow = .ellipsis });
            _ = try label.appendText(title orelse "");
            _ = try picker.appendChild(label);
            try appendToolbarIcon(doc, picker, tabs.dropdownIcon(palette), 2, null);
        }
        try appendToolbarIcon(doc, row, tabs.addIcon(palette), action_width, "new_terminal");
        try appendToolbarIcon(doc, row, tabs.dropdownIcon(palette), dropdown_width, "profiles");
        if (t.items.split) {
            try appendToolbarIcon(doc, row, tabs.splitIcon(palette), action_width, "split");
            try appendToolbarIcon(doc, row, tabs.killIcon(palette), action_width, "kill");
        }
    }

    fn appendToolbarIcon(doc: *ui.Document, row: *ui.Node, text: []const u8, width: usize, action: ?[]const u8) !void {
        const button = try doc.createElement(.div);
        if (action) |name| {
            try button.setAttribute("role", "button");
            try button.setAttribute("data-terminal", name);
        }
        try button.setStyle(.{ .pointer = .pointer, .display = .flex, .align_items = .center, .justify_content = .center, .width = .{ .cells = @floatFromInt(width) }, .height = .{ .cells = 1 }, .flex_shrink = 0 });
        _ = try button.appendText(text);
        _ = try row.appendChild(button);
    }

    /// Retained-DOM signature: every input that changes a node, a node
    /// position or a color. Terminal output is deliberately absent; emulator
    /// content lives in the separate terminal container.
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
            rect.x.snap(),                          rect.y.snap(),
            rect.w.snap(),                          rect.h.snap(),
            l.terminal.x.snap(),                    l.terminal.y.snap(),
            l.terminal.w.snap(),                    l.terminal.h.snap(),
            l.tabs.x.snap(),                        l.tabs.y.snap(),
            l.tabs.w.snap(),                        l.tabs.h.snap(),
            l.sash_x orelse std.math.maxInt(usize),
        };
        hasher.update(std.mem.asBytes(&geometry));
        const list_state = [_]usize{
            self.tab_list.width,
            self.tab_list.first_visible,
            self.tab_list.hovered orelse std.math.maxInt(usize),
            self.tab_list.drag_target orelse std.math.maxInt(usize),
            self.tab_list.dragged_instance orelse std.math.maxInt(usize),
            self.tab_list.selection_index orelse std.math.maxInt(usize),
            self.tab_list.focus_index orelse std.math.maxInt(usize),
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

    pub fn hitTest(self: *const TerminalTabbedView, service: *const TerminalService, x: usize, y: usize) Hit {
        const node = self.body.element orelse return .none;
        const window = node.ownerDocument().defaultView() orelse return .none;
        return self.resolveTarget(service, window.elementFromPoint(x, y) catch null);
    }

    fn resolveTarget(self: *const TerminalTabbedView, service: *const TerminalService, target: ?*ui.Node) Hit {
        const root = self.body.element orelse return .none;
        const terminal = self.terminals.element orelse return .none;
        if (!root.contains(target) and !terminal.contains(target)) return .none;
        var current = target;
        var action: ?[]const u8 = null;
        var index: ?usize = null;
        while (current) |node| : (current = node.parent) {
            if (node == root or node == terminal) break;
            if (!node.isElement()) continue;
            if (action == null) action = node.getAttribute("data-terminal");
            if (node.getAttribute("data-index")) |value| {
                index = std.fmt.parseUnsigned(usize, value, 10) catch return .none;
                if (index.? >= service.count()) return .none;
                if (std.mem.eql(u8, action orelse "", "content")) return .{ .content = .{ .index = index.?, .rect = node.boundingRect() } };
                break;
            }
        }
        const name = action orelse return .none;
        inline for (.{ "new_terminal", "terminal_picker", "profiles", "sash", "empty_tabs" }) |id| {
            if (std.mem.eql(u8, name, id)) return @unionInit(Hit, id, {});
        }
        inline for (.{ "split", "kill", "tab", "pane_sash" }) |id| {
            if (std.mem.eql(u8, name, id)) return @unionInit(Hit, id, index orelse service.group.active);
        }
        return .none;
    }

    fn toolbarItems(service: *const TerminalService, l: Layout) ToolbarItems {
        const config = Config.load(service.options.configuration);
        const count = service.count();
        const narrow = l.sash_x != null and l.tabs.w.snap() < tabs.midpoint_view_width;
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
        const right = @min(rect.right().snap(), title_right) -| 1;
        const left = @max(title_end + 1, right -| (items.picker_width + items.buttonsWidth()));
        if (right <= left or rect.h.snap() == 0) return null;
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

fn findTerminalContentNode(container: *ui.Node, index: usize) ?*ui.Node {
    var child = container.firstChild();
    while (child) |node| : (child = node.nextSibling()) {
        if (!node.isElement()) continue;
        const kind = node.getAttribute("data-terminal") orelse continue;
        if (!std.mem.eql(u8, kind, "content")) continue;
        const raw = node.getAttribute("data-index") orelse continue;
        if (std.fmt.parseUnsigned(usize, raw, 10) catch continue == index) return node;
    }
    return null;
}

pub const contains = @import("../../../../base/browser/ui/geometry.zig").contains;

/// Vertical split divider as DOM: a one-cell column with the panel/terminal
/// background and one `│` glyph per row, matching the former per-cell paint.
fn appendDivider(doc: *ui.Document, parent: *ui.Node, left: usize, top: usize, height: usize, background: ui.Color, palette: ?*const ThemeColors, index: ?usize, state: sash_ui.SashState) !void {
    if (height == 0) return;
    const foreground = tabs.color(palette, "terminal.border", .{ 69, 69, 69 });
    const column = try doc.createElement(.div);
    try column.setAttribute("role", "separator");
    try column.setAttribute("data-hint-ignore-self", "");
    try column.setAttribute("data-terminal", if (index == null) "sash" else "pane_sash");
    var buf: [32]u8 = undefined;
    if (index) |i| try column.setAttribute("data-index", try std.fmt.bufPrint(&buf, "{d}", .{i}));
    try column.setStyle(.{
        .pointer = sash_ui.pointerFor(.vertical, state),
        .pointer_events = if (state == .disabled) .none else null,
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = 1 },
        .height = .{ .cells = @floatFromInt(height) },
        .display = .flex,
        .flex_direction = .column,
        .background = background,
        .color = foreground,
        .overflow = .hidden,
    });
    _ = try parent.appendChild(column);
    var row: usize = 0;
    while (row < height) : (row += 1) {
        const line = try doc.createElement(.span);
        try line.setStyle(.{ .height = .{ .cells = 1 }, .white_space = .pre, .color = foreground });
        _ = try line.appendChild(try doc.createText("│"));
        _ = try column.appendChild(line);
    }
}
