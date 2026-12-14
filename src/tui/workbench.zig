//! Terminal host for the workbench. Owns tty input bytes between reads,
//! dispatches file-descriptor readiness and updates the window document.
//! The UI library paints the document and presents the terminal output.
const SearchEditorInput = @import("../vs/workbench/contrib/searchEditor/browser/searchEditorInput.zig").SearchEditorInput;
const std = @import("std");
const terminal_markdown_preview = @import("../extensions/markdown-language-features/src/preview/previewTerminal.zig");
const builtin = @import("builtin");
const ui = @import("ui");
const tui = ui.tty;
const terminal_input = @import("../vs/workbench/contrib/terminal/browser/terminalInput.zig");
const time_compat = @import("../vs/base/common/timeCompat.zig");
const shell = @import("workbenchWindow.zig");
pub const TerminalWorkbench = shell.TerminalWorkbench;
pub const Workbench = TerminalWorkbench;
const TabKeyResult = shell.TabKeyResult;
const GroupPane = shell.GroupPane;
const Tab = @import("../vs/workbench/browser/parts/editor/editorPane.zig").Tab;
const terminal_service_mod = @import("../vs/workbench/contrib/terminal/browser/terminalService.zig");
const terminal_panel = @import("../vs/workbench/contrib/terminal/browser/terminalTabbedView.zig");
const view_pane_container_mod = @import("../vs/workbench/browser/parts/views/viewPaneContainer.zig");
const MenuAnchor = @import("../vs/platform/contextview/browser/contextMenuService.zig").Anchor;
const layout_service_mod = @import("../vs/workbench/services/layout/browser/layoutService.zig");
const WorkbenchGrid = @import("../vs/workbench/browser/layout.zig").WorkbenchGrid;
const activity_bar_mod = @import("../vs/workbench/browser/parts/activitybar/activitybarPart.zig");
const sidebar_part_mod = @import("../vs/workbench/browser/parts/sidebar/sidebarPart.zig");
const panel_part_mod = @import("../vs/workbench/browser/parts/panel/panelPart.zig");
const pane_composite_mod = @import("../vs/workbench/browser/parts/paneCompositePart.zig");
const tab_bar = @import("../vs/workbench/browser/parts/editor/multiEditorTabsControl.zig");
const editor_drop_target_mod = @import("../vs/workbench/browser/parts/editor/editorDropTarget.zig");
const search_view_mod = @import("../vs/workbench/contrib/search/browser/searchViewTerminal.zig");
const PROBLEMS_CONTAINER_ID = @import("../vs/workbench/contrib/markers/common/markers.zig").Markers.MARKERS_CONTAINER_ID;
const BulkEditPane = @import("../vs/workbench/contrib/bulkEdit/browser/preview/bulkEditPane.zig").BulkEditPane;
const TERMINAL_CONTAINER_ID = "terminal";
const DEBUG_PANEL_ID = @import("../vs/workbench/contrib/debug/browser/debug.contribution.zig").DEBUG_PANEL_ID;

/// Creates the terminal document and its window element at a stable address.
pub fn initUiWindow(surface: *ui.Window, allocator: std.mem.Allocator, cols: usize, rows: usize) !void {
    surface.* = try ui.Window.init(allocator, .{ .cols = @max(cols, 1), .rows = @max(rows, 1) });
    errdefer surface.deinit();
    const document = surface.document();
    document.setRoot(try document.createElement(.div));
}

pub const TerminalHostLoop = struct {
    loop: ui.HostLoop,
    workbench: *Workbench,
    output: *std.Io.Writer,
    failure: ?anyerror = null,
    extra_fds: std.ArrayList(ui.host_loop.ExtraFd) = .empty,
    extra_sources: std.ArrayList(ExtraSource) = .empty,

    const ExtraSource = union(enum) { terminal_output: usize, terminal_exit: usize, pty_host };

    pub fn init(workbench: *Workbench, output: *std.Io.Writer, border_probe_bytes: ?[]const u8, image_probe_bytes: ?[]const u8) !TerminalHostLoop {
        var loop = try ui.HostLoop.init(workbench.allocator, border_probe_bytes);
        errdefer loop.deinit();
        if (image_probe_bytes) |bytes| try loop.appendInitialBytes(bytes);
        workbench.window_events.setWake(.{ .context = loop.worker_wake, .signal = ui.WakeSignal.notify });
        workbench.clipboard_service.native_io = workbench.io;
        workbench.clipboard_service.attachOutput(output);
        return .{ .loop = loop, .workbench = workbench, .output = output };
    }

    pub fn setKeyboard(self: *TerminalHostLoop, keyboard: std.Io.File) void {
        self.loop.keyboard = keyboard;
    }

    pub fn scheduleFrames(self: *TerminalHostLoop, needs_render: *bool) void {
        self.workbench.frame_scheduler = .{ .context = needs_render, .request = requestFrame };
    }

    fn requestFrame(context: *anyopaque) void {
        const needs_render: *bool = @ptrCast(@alignCast(context));
        needs_render.* = true;
    }

    pub fn deinit(self: *TerminalHostLoop) void {
        self.workbench.clipboard_service.native_io = null;
        self.workbench.clipboard_service.attachOutput(null);
        self.workbench.window_events.setWake(null);
        self.workbench.frame_scheduler = null;
        self.extra_fds.deinit(self.workbench.allocator);
        self.extra_sources.deinit(self.workbench.allocator);
        self.loop.deinit();
    }

    pub fn hasBufferedInput(self: *const TerminalHostLoop) bool {
        return self.loop.hasBufferedInput();
    }

    const Readiness = struct { input: bool = false, redraw: bool = false };

    /// While a terminal or pty host process is live, poll the host at this
    /// cadence for output. Windows named-pipe handles are not readable wait
    /// objects, so the loop peeks at the pipe instead of waiting on it.
    const pty_host_poll_timeout_ms: i32 = 16;

    pub fn wait(self: *TerminalHostLoop, timeout: i32) !Readiness {
        const workbench = self.workbench;
        var result = Readiness{};
        if (builtin.os.tag == .windows) {
            // `WaitForMultipleObjects` reports a connected named-pipe client
            // handle as signaled even when the host has not queued a frame.
            // Peek in `pumpPtyHost` instead, and keep a short deadline while
            // terminal work is outstanding so output is picked up promptly.
            const effective = if (self.hostPollingRequired()) @min(timeout, pty_host_poll_timeout_ms) else timeout;
            const waited = try self.loop.wait(effective, &.{});
            result.input = waited.input;
            if (waited.worker) result.redraw = try workbench.window_events.dispatchChecked(time_compat.milliTimestamp(workbench.async_io));
            self.pumpPtyHost();
        } else {
            try self.waitPosix(timeout, &result);
        }
        return result;
    }

    fn hostPollingRequired(self: *TerminalHostLoop) bool {
        const service = self.workbench.terminal_service orelse return false;
        const host = service.options.pty_host orelse return false;
        if (!host.isStarted()) return false;
        return host.processCount() > 0 or service.instanceCount() > 0;
    }

    fn waitPosix(self: *TerminalHostLoop, timeout: i32, result: *Readiness) !void {
        const posix = std.posix;
        const workbench = self.workbench;
        self.extra_fds.clearRetainingCapacity();
        self.extra_sources.clearRetainingCapacity();
        if (workbench.terminal_service) |service| {
            if (service.options.pty_host) |host| if (host.fd()) |host_fd| try self.watchExtra(host_fd, posix.POLL.IN, .pty_host);
            for (0..service.instanceCount()) |index| {
                const instance = service.instanceAt(index).?;
                if (instance.fd()) |fd| {
                    const events: i16 = if (instance.hasPendingWrite()) posix.POLL.IN | posix.POLL.OUT else posix.POLL.IN;
                    try self.watchExtra(fd, events, .{ .terminal_output = instance.id });
                }
                if (instance.nativeExitFd()) |exit_fd| try self.watchExtra(exit_fd, posix.POLL.IN, .{ .terminal_exit = instance.id });
            }
        }
        const waited = try self.loop.wait(timeout, self.extra_fds.items);
        if (waited.input) result.input = true;
        if (waited.worker) {
            if (try workbench.window_events.dispatchChecked(time_compat.milliTimestamp(workbench.async_io))) result.redraw = true;
        }
        for (waited.ready_extra) |ready| {
            switch (self.extra_sources.items[ready.tag]) {
                .terminal_output => |id| try workbench.window_events.dispatchEvent(terminalOutput, .{ self, id, ready.revents }),
                .terminal_exit => |id| try workbench.window_events.dispatchEvent(terminalExit, .{ self, id }),
                .pty_host => self.pumpPtyHost(),
            }
        }
    }

    fn pumpPtyHost(self: *TerminalHostLoop) void {
        const service = self.workbench.terminal_service orelse return;
        const host = service.options.pty_host orelse return;
        if (!host.isStarted()) return;
        const polled = host.poll() catch |err| {
            self.failure = err;
            return;
        };
        if (!polled) {
            self.failure = error.PtyHostClosed;
            return;
        }
        var changed = false;
        var index: usize = 0;
        while (index < service.instanceCount()) {
            const instance = service.instanceAt(index).?;
            changed = (instance.feedOutput() catch false) or changed;
            if (instance.hostExitReady()) {
                instance.onProcessExit();
                self.workbench.disposeExitedTerminal(instance) catch |err| {
                    self.failure = err;
                };
                // A reusable task terminal stays mounted with its host exit
                // state intact, so this index must advance or the pump will
                // re-process the same exited process forever and starve the
                // window input loop. Disposal of a non-reused instance shifts
                // the next instance into this index, which must be checked.
                if (index < service.instanceCount() and service.instanceAt(index).? == instance) index += 1;
                continue;
            }
            index += 1;
        }
        if (changed) self.workbench.requestFrame();
    }

    fn terminalOutput(self: *TerminalHostLoop, id: usize, events: i16) void {
        const service = self.workbench.terminal_service orelse return;
        const instance = service.getInstanceFromId(id) orelse return;
        if (events & std.posix.POLL.OUT != 0) instance.flushInput();
        if (events & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) == 0) return;
        const changed = instance.feedOutput() catch |err| {
            self.failure = err;
            return;
        };
        if (changed) self.workbench.requestFrame();
    }

    fn terminalExit(self: *TerminalHostLoop, id: usize) void {
        const service = self.workbench.terminal_service orelse return;
        const instance = service.getInstanceFromId(id) orelse return;
        instance.onProcessExit();
        if (service.getInstanceFromId(id)) |exited| self.workbench.disposeExitedTerminal(exited) catch |err| {
            self.failure = err;
        };
        self.workbench.requestFrame();
    }

    fn watchExtra(self: *TerminalHostLoop, fd: std.posix.fd_t, events: i16, source: ExtraSource) !void {
        const tag = self.extra_sources.items.len;
        try self.extra_sources.append(self.workbench.allocator, source);
        try self.extra_fds.append(self.workbench.allocator, .{ .fd = fd, .events = events, .tag = tag });
    }

    pub fn resize(self: *TerminalHostLoop, size: tui.Size) void {
        self.applyResize(size) catch |err| {
            self.failure = err;
        };
    }

    fn applyResize(self: *TerminalHostLoop, size: tui.Size) !void {
        try self.workbench.resize(size.width, size.height);
        setCellPixelSize(self.workbench, size.cell_width_px, size.cell_height_px);
        try tui.clearScreen(self.output);
        self.workbench.requestFrame();
    }

    pub fn readEvents(self: *TerminalHostLoop, input_ready: bool) !ui.input.DecodeResult {
        const w = self.workbench;
        _ = try self.loop.readInput(w.io, input_ready);
        if (w.terminalAcceptsPaste()) {
            while (true) {
                switch (try terminal_input.takePaste(w.allocator, &self.loop.input_buffer)) {
                    .taken => |bytes| {
                        errdefer w.allocator.free(bytes);
                        try w.window_events.dispatchEvent(paste, .{ self, bytes });
                    },
                    .incomplete => return .{ .items = .empty, .consumed = 0 },
                    .none => break,
                }
            }
        }
        return self.loop.decode();
    }

    fn paste(self: *TerminalHostLoop, bytes: []u8) void {
        defer self.workbench.allocator.free(bytes);
        pasteTerminal(self.workbench, bytes) catch |err| {
            self.failure = err;
        };
        self.workbench.requestFrame();
    }

    /// Decoded events may borrow input bytes until dispatch finishes.
    pub fn consume(self: *TerminalHostLoop, count: usize) void {
        self.loop.consume(count);
    }

    pub fn render(self: *TerminalHostLoop) !void {
        try renderFrame(self.workbench, self.output);
        try self.output.flush();
    }
};

const ViewPaneContainer = @import("../vs/workbench/browser/parts/views/viewPaneContainer.zig").ViewPaneContainer;
const sash_css = @import("../vs/base/browser/ui/sash/sash_css.zig");
/// Update the mounted parts. The window paints one document in DOM stacking order.
pub fn renderFrame(workbench: *Workbench, writer: *std.Io.Writer) !void {
    const ui_window = try synchronizeEditorDom(workbench);
    ui_window.setCellBorders(workbench.part.cell_borders);
    ui_window.setPointerShapes(workbench.pointer_shapes);
    _ = ui_window.setPointer(workbench.pointer);
    const main = workbench.layout.main_container.?;
    var style = main.style();
    style.background = if (workbench.theme_palette) |palette| palette.background else null;
    if (!std.meta.eql(style, main.style())) try main.setStyle(style);
    workbench.removeHostLabels();
    try renderActivityBar(workbench);
    if (workbench.geometry().sidebarShown()) try renderSidebarContents(workbench);
    if (workbench.layout.isVisible(.editor)) try renderEditorGroups(workbench);
    if (workbench.geometry().panelShown()) try renderPanel(workbench);
    try renderPartDecorations(workbench);
    try workbench.titlebar_part.render(workbench.theme_palette);
    try renderOverlaysAndStatus(workbench);
    try ui_window.render(writer, .{
        .cursor = .{ .context = workbench, .resolve = resolveCursor },
        .images = &workbench.images,
        .menu = if (workbench.context_menu_service.current) |menu| menu.popup else null,
        .dialog = workbench.dialog_handler.current,
        .drag_image = workbench.panel_part.drag.dragImage(workbench.cols, workbench.rows, true),
    });
}

pub fn cursorCell(workbench: *Workbench) ?@import("../vs/editor/standalone/browser/terminalEditorView.zig").Cell {
    if (workbench.list_search.active) return listSearchCursor(workbench);
    if (workbench.core.notification_controller) |controller| if (controller.focusedItem() != null or (controller.center.is_visible and controller.center_focus)) return null;
    if (workbench.isDialogOpen() or workbench.context_menu_service.current != null) return null;
    if (workbench.breadcrumbs.pickerVisible()) return null;
    if (workbench.accessible_view.visible() and !workbench.quick_access.isOpen()) return workbench.accessible_view.cursorCell();
    if (workbench.ui_window.textCursor()) |caret| return .{ .row = caret.row, .col = caret.col };
    if (workbench.statusbar.main_part.activeInput() != null) return null;
    if (workbench.quick_access.isOpen()) return null;
    if (workbench.focus == .terminal) {
        if (!workbench.terminalVisible()) return null;
        const service = workbench.terminal_service orelse return null;
        const instance = service.active() orelse return null;
        if (workbench.terminal_tabbed_view.tab_list.focused) return null;
        const content = workbench.terminal_tabbed_view.layoutForService(workbench.geometry().panelRect(), service).terminal;
        const cursor = @import("../vs/workbench/contrib/terminal/browser/terminalRenderer.zig").cursorCell(&instance.emulator, service.group.paneRect(content, service.group.active)) orelse return null;
        return .{ .row = cursor.row, .col = cursor.col };
    }
    if (workbench.focus != .editor or !workbench.layout.isVisible(.editor)) return null;
    const pane = workbench.activePane() orelse return null;
    const active = pane.activeTab() orelse return null;
    const cell = active.cursorCell() orelse return null;
    const row = pane.rect.y.snap() + pane.chromeHeight() + cell.row;
    const col = pane.rect.x.snap() + cell.col;
    const rect = workbench.geometry().workbenchGridLayout().editor;
    if (workbench.part.modal.view == pane) {
        if (row >= pane.rect.bottom().snap() or col >= pane.rect.right().snap()) return null;
    } else if (row < rect.y.snap() or row >= rect.bottom().snap() or col >= workbench.cols) return null;
    return .{ .row = row, .col = col };
}

/// Caret cell for the `/` title-row input.
fn listSearchCursor(workbench: *Workbench) ?@import("../vs/editor/standalone/browser/terminalEditorView.zig").Cell {
    const title = sidebar_part_mod.layout(&workbench.sidebar_part, workbench.geometry().sidebarRect()).title;
    if (title.floatH() == 0) return null;
    const x = title.x.snap();
    const y = title.y.snap();
    const width = title.w.snap();
    var col = x + 2;
    const query = workbench.list_search.query[0..workbench.list_search.query_len];
    var offset: usize = 0;
    while (offset < query.len) {
        const decoded = ui.dom.decodeAt(query, offset);
        offset += decoded.len;
        col += ui.dom.defaultMeasureWidth(decoded.cp);
    }
    if (col >= x + width) return null;
    return .{ .row = y, .col = col };
}

fn resolveCursor(context: *anyopaque) ?ui.screen.TextCursor {
    const workbench: *Workbench = @ptrCast(@alignCast(context));
    const cell = cursorCell(workbench) orelse return null;
    var caret = ui.screen.TextCursor{ .row = cell.row, .col = cell.col };
    if (workbench.list_search.active or workbench.ui_window.textCursor() != null) return caret;
    caret.shape = .block;
    if (workbench.focus == .editor) {
        // Read the style from the same pane that owns the caret. Multi-diff
        // tabs keep an unmounted placeholder view.
        const pane = workbench.activePane() orelse return null;
        const tab = pane.activeTab() orelse return null;
        const view = if (tab.activeDiffWidget()) |diff| diff.focusedView() else tab.view;
        const style = view.cursorStyle() orelse return null;
        caret.shape = style.shape;
        caret.blinking = style.blinking;
    }
    return caret;
}

fn renderActivityBar(self: *Workbench) !void {
    // The activity bar is a part of its own: it stays visible when the
    // side bar is hidden (default location) and moves into the side bar
    // title area for the top/bottom locations.
    if (self.geometry().workbenchGridLayout().activity_bar.floatW() > 0) {
        try activity_bar_mod.renderDom(
            &self.activity_bar_part,
            &self.activity_service,
            self.ui_window.document(),
            self.geometry().workbenchGridLayout().activity_bar,
            self.activeActivity(),
            self.focus == .sidebar,
            self.theme_palette,
        );
    }
}

/// Paints the `/` type-navigation query over the side bar title row, keeping
/// the input on top of the section header as requested.
fn renderListSearch(self: *Workbench, sidebar_rect: ui.Rect) !void {
    const title = sidebar_part_mod.layout(&self.sidebar_part, sidebar_rect).title;
    if (title.floatH() == 0) return;
    const x = title.x.snap();
    const y = title.y.snap();
    const width = title.w.snap();
    if (width == 0) return;
    const foreground = self.themeColor("input.foreground", .{ 204, 204, 204 });
    const background = self.themeColor("input.background", .{ 60, 60, 60 });
    const query = self.list_search.query[0..self.list_search.query_len];
    const segments = [_]HostTextSegment{
        .{ .x = 1, .text = "/", .color = foreground },
        .{ .x = 2, .text = query, .color = foreground },
    };
    self.list_search_label = try createHostLabel(self, .sidebar, x, y, width, 1, background, &segments);
}

const HostTextSegment = struct { x: usize, text: []const u8, color: ui.Color };

/// Mount the visible native label in the part that owns its rectangle.
fn createHostLabel(
    self: *Workbench,
    part: layout_service_mod.Parts,
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    background: ui.Color,
    segments: []const HostTextSegment,
) !?*ui.Node {
    const parent = self.layout.getContainer(part) orelse return null;
    const bounds = (try self.layout.getPart(part)).bounds orelse return null;
    const doc = parent.ownerDocument();
    const root = try doc.createElement(.div);
    errdefer root.remove();
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(x -| bounds.x.snap()) },
        .top = .{ .cells = @floatFromInt(y -| bounds.y.snap()) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = @floatFromInt(height) },
        .background = background,
    });
    _ = try parent.appendChild(root);
    for (segments) |segment| {
        if (segment.x >= width) continue;
        const node = try doc.createElement(.div);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(segment.x) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width -| segment.x) },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .color = segment.color,
        });
        if (segment.text.len > 0) _ = try node.appendChild(try doc.createText(segment.text));
        _ = try root.appendChild(node);
    }
    return root.retain();
}

fn renderSidebarContents(self: *Workbench) !void {
    const focused = self.focus == .sidebar;
    const rect = self.geometry().sidebarRect();

    // The side bar part paints its own title chrome and background;
    // the active view pane container renders into the content area
    // below the title, like upstream.
    var badge_texts: [8][24]u8 = undefined;
    var badges: [8]pane_composite_mod.Badge = undefined;
    try sidebar_part_mod.render(
        &self.sidebar_part,
        rect,
        self.theme_palette,
        sidebarBadges(self, &badge_texts, &badges),
    );
    if (self.list_search.active) try renderListSearch(self, rect);
    const content = sidebar_part_mod.contentRect(&self.sidebar_part, rect);
    const parent = self.sidebar_part.pane.activeContainer() orelse return renderPlaceholder(self, .sidebar, content);
    const active_id = self.activity_bar_part.active_id orelse "";
    if (std.mem.eql(u8, active_id, "explorer")) {
        if (self.explorer_container) |container| {
            container.native_outline = self.part.cell_borders and self.part.cell_border_capabilities.has(.rect);
            container.always_show_header_actions = if (self.configuration) |config| config.getBool("workbench.view.alwaysShowHeaderActions", false) else false;
            try container.create(parent);
            try container.render(null, content, focused, self.theme_palette);
        } else if (self.sidebar) |sidebar| {
            try sidebar.mount(parent);
            try sidebar.render(null, content, focused, .{
                .show_header = false,
                .cell_borders = self.part.cell_borders,
            });
        } else {
            try renderPlaceholder(self, .sidebar, content);
        }
    } else if (std.mem.eql(u8, active_id, "search")) {
        if (self.search_window.view) |view| {
            try view.render(parent, null, content, .{
                .show_header = false,
                .cell_borders = self.part.cell_borders,
                .border_capabilities = self.part.cell_border_capabilities,
            });
        } else {
            try renderPlaceholder(self, .sidebar, content);
        }
    } else if (self.activeSidebarViewContainer()) |container| {
        // Every other side-bar container (Source Control, Extensions, …)
        // renders through its registered view-pane container.
        container.native_outline = self.part.cell_borders and self.part.cell_border_capabilities.has(.rect);
        container.always_show_header_actions = if (self.configuration) |config| config.getBool("workbench.view.alwaysShowHeaderActions", false) else false;
        try container.create(parent);
        try container.render(null, content, focused, self.theme_palette);
    } else {
        try renderPlaceholder(self, .sidebar, content);
    }
}

fn renderEditorGroups(self: *Workbench) !void {
    if (self.part.maximized_group) |expanded| {
        try renderPane(self, expanded);
    } else {
        for (self.part.group_views.items) |pane| {
            if (pane == self.part.modal.view) continue;
            try renderPane(self, pane);
        }
    }
    try renderSearchEditorQueries(self);
}

fn renderOverlaysAndStatus(self: *Workbench) !void {
    if (self.geometry().statusBarVisible()) {
        try self.statusbar.main_part.render(null, self.geometry().statusBarRect(), .{
            .no_folder = self.workspace.getWorkbenchState() == .EMPTY,
            .part_focused = self.focus == .statusbar,
        });
    }
    if (self.part.modal.view) |view| {
        try self.part.modal.render(self.ui_window, self.theme_palette);
        try renderPane(self, view);
    }
    if (self.core.notification_controller) |controller| try controller.render(self.layout.main_container.?, null, self.theme_palette);
    if (self.scm.history) |graph| try graph.renderHover(self.layout.main_container.?, self.geometry().workbenchGridLayout().editor_column, self.layout_api.getSideBarPosition(), self.part.cell_borders, self.part.cell_border_capabilities);
    if (self.layout.main_container) |container| try self.accessible_view.render(container, null);
    if (self.quick_access.isOpen()) {
        const widget = self.quick_access.widget;
        widget.caps = if (self.part.cell_borders) self.part.cell_border_capabilities else .{};
        widget.open_to_bottom = self.preferredSideBySideDirection() == .DOWN;
        try self.quick_access.render(self.layout.main_container.?);
    }
    if (self.context_view_service.delegate) |delegate| {
        const view = self.context_view_service.element.?;
        try delegate.render(delegate.context, view);
    }
    self.editor_drop_target.renderDom(
        self.part.cell_borders,
        editor_drop_target_mod.animationsEnabled(if (self.configuration) |config| config.interface() else null),
        time_compat.milliTimestamp(self.async_io),
    ) catch |err| std.log.scoped(.workbench).err("drag overlay render failed: {s}", .{@errorName(err)});
}

/// Paints the panel title (composite bar) and the active container's
/// content. The terminal keeps its own tab strip inside the content area,
/// like the upstream panel's container hosting the terminal view.
fn renderPanel(self: *Workbench) !void {
    const rect = self.geometry().panelRect();
    const focused = self.focus == .terminal or self.focus == .problems or self.focus == .bulk_edit or self.focus == .output or self.focus == .repl or self.focus == .panel;
    var badge_buf: [48]u8 = undefined;
    var badges: [1]panel_part_mod.Badge = undefined;
    const badge_slice = panelBadges(self, &badge_buf, &badges);
    const active_id = self.geometry().activePanelId();
    const terminal_active = std.mem.eql(u8, active_id, TERMINAL_CONTAINER_ID);
    const toolbar_width = if (terminal_active and self.terminal_service != null)
        self.terminal_tabbed_view.toolbarWidth(rect, self.terminal_service.?)
    else
        0;
    try panel_part_mod.renderTitle(
        &self.panel_part,
        rect,
        focused,
        self.theme_palette,
        badge_slice,
        toolbar_width,
    );

    const panel_container = self.panel_part.pane.activeContainer() orelse return error.ViewNotMounted;
    const content = panel_part_mod.contentRect(rect);
    if (terminal_active) {
        if (self.terminal_service) |service| {
            try self.terminal_tabbed_view.render(panel_container, service, rect, panel_part_mod.titleContentEnd(&self.panel_part, rect), panel_part_mod.titleActionsStart(&self.panel_part, rect), self.theme_palette);
        } else {
            try renderPlaceholder(self, .panel, content);
        }
    } else if (std.mem.eql(u8, active_id, @import("../vs/workbench/services/output/common/output.zig").OUTPUT_VIEW_ID)) {
        if (self.output_view) |*view| {
            try view.body.mount(panel_container);
            view.render(null, content, self.focus == .output, self.theme_palette);
        }
    } else if (std.mem.eql(u8, active_id, DEBUG_PANEL_ID)) {
        if (self.repl_view) |*view| {
            try view.body.mount(panel_container);
            view.render(null, content, self.focus == .repl, self.theme_palette);
        } else try renderPlaceholder(self, .panel, content);
    } else if (std.mem.eql(u8, active_id, BulkEditPane.ID)) {
        if (self.bulk_edit_preview) |*view| {
            try view.body.mount(panel_container);
            view.render(null, content, self.focus == .bulk_edit, self.theme_palette);
        } else try renderPlaceholder(self, .panel, content);
    } else if (std.mem.eql(u8, active_id, PROBLEMS_CONTAINER_ID)) {
        if (self.problems_view) |*view| {
            try view.body.mount(panel_container);
            try view.render(null, content, self.focus == .problems, .{ .show_header = false });
        } else {
            try renderPlaceholder(self, .panel, content);
        }
    } else if (self.panel_part.getViewPaneContainer(active_id)) |container| {
        try container.create(panel_container);
        try container.render(null, content, self.focus == .panel, self.theme_palette);
    } else {
        try renderPlaceholder(self, .panel, content);
    }
}

fn renderSearchEditorQueries(self: *Workbench) !void {
    const palette = self.theme_palette;
    const bg = self.themeColor("editor.background", .{ 30, 30, 33 });
    const fg = self.themeColor("editor.foreground", .{ 210, 210, 210 });
    for (self.part.group_views.items) |pane| {
        if (self.part.maximized_group != null and self.part.maximized_group != pane) continue;
        const tab = pane.activeTab() orelse continue;
        const input = SearchEditorInput.fromBase(tab.input) orelse continue;
        const query = input.search_editor;
        const width = pane.rect.w.snap();
        const height = pane.rect.h.snap() -| pane.chromeHeight();
        if (width == 0 or height == 0) continue;
        query.form.colors = search_view_mod.resolveWidgetColors(palette, bg, fg);
        if (palette) |colors| query.form.colors.border = colors.colorOr("searchEditor.textInputBorder", query.form.colors.border);
        query.form.cell_borders = self.part.cell_borders;
        query.form.setFocused(self.focus == .editor and pane == self.activePane() and query.query_focused);
        const parent = tab.element orelse continue;
        const origin = parent.boundingRect();
        try query.form.render(parent, pane.rect.x.snap() -| origin.x.snap(), pane.rect.y.snap() + pane.chromeHeight() -| origin.y.snap(), width, height);
    }
}

fn renderPane(self: *Workbench, pane: *shell.GroupPane) !void {
    const x = pane.rect.x.snap();
    const y = pane.rect.y.snap();
    const width = pane.rect.w.snap();
    const height = pane.rect.h.snap();
    if (width == 0 or height == 0) return;
    if (pane.isEmpty()) {
        tab_bar.clearDom(pane.tabStrip());
        return;
    }

    const active_group = pane.group == self.service.activeGroup();
    try tab_bar.redraw(pane.tabStrip(), self.ui_window.document(), .{
        .configuration = self.configuration,
        .workspace = self.workspace.getWorkspace(),
        .theme_service = self.theme_service,
        .palette = self.theme_palette,
        .group_active = active_group,
        .hovered_tab = if (self.hovered_pane == pane) self.hovered_tab else null,
        .title_hovered = self.hovered_title_action_pane == pane,
        .toolbar_hovered = if (self.hovered_title_action_pane == pane) self.hovered_title_toolbar_id else null,
        .drop_index = if (self.editor_drop_target.drag_tab_drop) |drop| (if (drop.pane == pane) drop.index else null) else null,
        .cell_borders = self.part.cell_borders,
    });
    const chrome = pane.chromeHeight();
    if (chrome > height) return;
    if (chrome > pane.titleHeight()) {
        try self.breadcrumbs.drawDom(self.ui_window.document(), pane, ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(y + pane.titleHeight()), @floatFromInt(width), 1), active_group);
    }
    if (pane.activeTab()) |active| {
        try active.paint(null, x, y + chrome, width, height -| chrome);
    }
}

fn renderPlaceholder(self: *Workbench, part: layout_service_mod.Parts, rect: ui.Rect) !void {
    const x = rect.x.snap();
    const y = rect.y.snap();
    const width = rect.w.snap();
    const height = rect.h.snap();
    if (width == 0 or height == 0) return;

    const foreground = self.themeColor("sideBar.foreground", .{ 190, 190, 190 });
    const background = self.themeColor("sideBar.background", .{ 30, 30, 33 });
    const active_id = self.activity_bar_part.active_id orelse "";
    const title = if (std.mem.eql(u8, active_id, "scm"))
        "Source Control is unavailable (no Git repository)"
    else if (std.mem.eql(u8, active_id, "explorer") or std.mem.eql(u8, active_id, "search"))
        // Both views are created with the workspace file tree.
        "No folder is open"
    else
        "Nothing to show here";
    const segments = [_]HostTextSegment{.{ .x = 1, .text = title, .color = foreground }};
    const node = try createHostLabel(self, part, x, y, width, height, background, &segments);
    if (part == .sidebar) self.sidebar_placeholder = node else self.panel_placeholder = node;
}

/// Badges for the side bar composite bar (activity bar top/bottom), built
/// from the same activity service the rail uses.
fn sidebarBadges(
    self: *Workbench,
    texts: *[8][24]u8,
    badges: *[8]pane_composite_mod.Badge,
) []const pane_composite_mod.Badge {
    var count: usize = 0;
    for (self.activity_bar_part.activities.items) |activity| {
        if (count >= badges.len) break;
        const description = self.activity_service.getContainerBadgeDescription(activity.id) orelse continue;
        if (description.len == 0) continue;
        const len = @min(description.len, texts[count].len);
        @memcpy(texts[count][0..len], description[0..len]);
        badges[count] = .{ .id = activity.id, .text = texts[count][0..len] };
        count += 1;
    }
    return badges[0..count];
}

/// Builds the Problems badge for the panel title. The caller owns the
/// buffers, so the returned slice is valid for one render or hit test.
fn panelBadges(self: *Workbench, buf: *[48]u8, badges: *[1]panel_part_mod.Badge) []const panel_part_mod.Badge {
    const service = self.marker_service orelse return &.{};
    const stats = service.getStatistics();
    if (stats.errors + stats.warnings + stats.infos == 0) return &.{};
    const text = std.fmt.bufPrint(buf, "\u{2716} {d} \u{26A0} {d}", .{
        stats.errors,
        stats.warnings,
    }) catch return &.{};
    badges[0] = .{ .id = PROBLEMS_CONTAINER_ID, .text = text };
    return badges[0..1];
}

fn sashHoverStyle(workbench: *const Workbench) ui.HoverStyle {
    return sash_css.hoverStyle(if (workbench.theme_palette) |palette| palette.sashHoverBorder() else null);
}

fn renderPartDecorations(w: *Workbench) !void {
    const geometry = w.geometry();
    const rects = geometry.workbenchGridLayout();
    const native = w.part.cell_borders;
    const hover = sashHoverStyle(w).background.?;
    const editor = &w.part.base;
    const editor_bg = w.themeColor("editor.background", .{ 30, 30, 33 });
    const editor_border = w.themeColor("editorGroup.border", .{ 70, 70, 70 });
    const element = editor.parent.?;
    var style = element.style();
    style.display = if (w.layout.isVisible(.editor)) null else .none;
    style.background = if (w.layout.isMainEditorCenteredEffective()) w.themeColor("editorPane.background", .{ editor_bg.r, editor_bg.g, editor_bg.b }) else null;
    if (!std.meta.eql(style, element.style())) try element.setStyle(style);
    const hovered = if (w.hovered_sash) |sash| (if (sash == .editor) sash.editor else null) else null;
    // A collapsed sidebar leaves its resize target on the editor edge.
    const highlighted = workbenchSashHighlighted(w, .sidebar);
    try w.part.renderOutline(hovered, .{
        .border = editor_border,
        .background = editor_bg,
        .hover = hover,
        .collapsed_sash = if (highlighted and !geometry.sidebarShown())
            ui.Rect.fromFloats(@floatFromInt(rects.sidebarSashCell()), rects.sidebar.floatY(), 1, rects.sidebar.floatH())
        else
            null,
    });
    const side = &w.sidebar_part.base;
    try side.beginDecorations();
    defer side.endDecorations();
    const sidebar = rects.sidebar;
    const color = w.themeColor("sideBar.border", .{ 70, 70, 70 });
    const bg = w.themeColor("sideBar.background", .{ 30, 30, 33 });
    if (geometry.sidebarShown()) {
        const framed = native or geometry.glyphSidebarFrame();
        if (framed) try side.decorate(sidebar, .{ .outline = .{ .color = color, .background = bg } });
        if (!framed or highlighted) try side.decorate(sidebar, .{ .rule = .{
            .edge = if (rects.sidebar_position == .left) .right else .left,
            .color = if (highlighted) hover else color,
            .background = bg,
            .highlighted = highlighted,
            .preserve_text = framed,
        } });
        if (w.activeSidebarViewContainer()) |container| if (container.drop_activity) |rect| try side.decorate(rect, ViewPaneContainer.dropDecoration(w.theme_palette));
    }
    const panel = &w.panel_part.base;
    try panel.beginDecorations();
    defer panel.endDecorations();
    if (geometry.panelShown()) {
        const rect = rects.panel;
        const panel_bg = w.themeColor("panel.background", .{ 30, 30, 33 });
        const framed = if (native) rect.floatW() >= 2 and rect.floatH() >= 2 else geometry.glyphPanelFrame(rect);
        if (framed) try panel.decorate(rect, .{ .outline = .{
            .color = w.themeColor("panel.border", .{ 70, 70, 70 }),
            .background = panel_bg,
        } });
        if (workbenchSashHighlighted(w, .panel)) try panel.decorate(rect, .{ .rule = .{ .edge = switch (w.layout_api.getPanelPosition()) {
            .bottom => .top,
            .left => .right,
            .top => .bottom,
            .right => .left,
        }, .color = hover, .background = panel_bg, .highlighted = true, .preserve_text = true } });
    }
}

// Native input and terminal-capability adapters.
pub fn handleQuickAccessKey(self: *Workbench, event: *ui.KeyEvent) !bool {
    const was_open = self.quick_access.isOpen();
    const handled = try self.quick_access.handleKey(event);
    // A keyboard-opened picker covers whatever the pointer was over; reset
    // until the next mouse move resolves the new target.
    if (handled and !was_open and self.quick_access.isOpen()) beginMousePointer(self);
    return handled;
}

pub fn handleQuickAccessMouse(self: *Workbench, event: *ui.MouseEvent) bool {
    const handled = self.quick_access.handleMouse(event);
    if (handled) self.pointer = self.quick_access.pointerAt(event.x, event.y);
    return handled;
}

/// Starts, updates and ends a sash drag. Called before tab and editor mouse
/// handling; a drag consumes every event until the button is released.
pub fn handleSashMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    if (self.editor_drop_target.editor_drag.source != null) return false;
    if (!self.quick_access.isOpen() and self.geometry().sidebarShown()) {
        if (self.activeSidebarViewContainer()) |container| {
            if (container.header_press != null and (event.kind == .move or event.kind == .up)) {
                return handleSidebarPaneHeader(self, container, event, .{});
            }
            if (container.sash_dragging != null and container.handleSashMouse(event)) {
                self.pointer = sash_css.pointer(.horizontal);
                return true;
            }
        }
    }
    if (self.layout.workbench_grid.activeSash() != null) return handleWorkbenchSashMouse(self, event);
    if (if (self.part.maximized_group == null) self.part.active_sash else null) |split| {
        switch (event.kind) {
            .move => {
                // Upstream's sash owns pointer capture, so motion while
                // the boundary is grabbed resizes it. Some terminals and
                // multiplexers report that motion without the held button
                // bits; relying on them here would drop the drag. A lost
                // release is healed by the next down or up event.
                self.part.resizeSash(split, event.x, event.y);
                self.pointer = self.part.sashPointer(split);
                return true;
            },
            .up, .click, .dblclick => {
                self.part.resizeSash(split, event.x, event.y);
                self.part.active_sash = null;
                if (self.part.dividerAt(event.x, event.y)) |still_over| {
                    self.hovered_sash = .{ .editor = still_over };
                    self.pointer = self.part.sashPointer(still_over);
                } else {
                    self.hovered_sash = null;
                    self.pointer = .default;
                }
                return true;
            },
            .down => {
                self.pointer = self.part.sashPointer(split);
                return true;
            },
            .wheel => return false,
        }
    }

    if (handleWorkbenchSashMouse(self, event)) return true;
    if (!self.quick_access.isOpen() and self.geometry().sidebarShown()) {
        if (self.activeSidebarViewContainer()) |container| {
            if (container.handleSashMouse(event)) {
                if (event.kind == .move) self.clearSidebarViewHover();
                self.pointer = if (container.sash_hovered != null or container.sash_dragging != null) sash_css.pointer(.horizontal) else .default;
                return true;
            }
        }
    }
    if (self.part.maximized_group != null or self.quick_access.isOpen()) return false;
    if (event.kind != .down or event.button != .left) {
        // Keep the editor from treating a click on the sash as a caret
        // placement; hover motion over the line is also consumed.
        if (event.kind != .wheel) {
            if (self.part.dividerAt(event.x, event.y)) |split| {
                if (event.kind == .move) self.hovered_sash = .{ .editor = split };
                self.pointer = self.part.sashPointer(split);
                return true;
            }
        }
        return false;
    }

    const split = self.part.dividerAt(event.x, event.y) orelse return false;
    self.pointer = self.part.sashPointer(split);
    self.part.active_sash = split;
    return true;
}

pub fn handleModalEditorMouse(self: *Workbench, event: *const ui.MouseEvent) !bool {
    const commands = @import("../vs/workbench/browser/parts/editor/editorCommands.zig");
    const view = self.part.modal.view orelse return false;
    switch (self.part.modal.handleMouse(event)) {
        .content => return if (event.y < view.rect.y.snap() + view.chromeHeight()) handleTabMouse(self, event) else false,
        .consume => {},
        .close => try self.commands.execute(commands.CLOSE_MODAL_EDITOR_COMMAND_ID),
        .maximize => try self.commands.execute(commands.TOGGLE_MODAL_EDITOR_MAXIMIZED_COMMAND_ID),
        .move_to_main => try self.commands.execute(commands.MOVE_MODAL_EDITOR_TO_MAIN_COMMAND_ID),
    }
    return true;
}

pub fn handleTabMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    if (!self.layout.isVisible(.editor)) return false;
    if (handleTabDragMouse(self, event)) return true;
    if (self.part.modal.view == null and !WorkbenchGrid.Rects.inColumn(self.geometry().workbenchGridLayout().editor, event.x)) return false;

    const pane = self.part.viewAt(event.x, event.y) orelse {
        self.clearTabHover();
        return false;
    };
    if (pane.isEmpty()) {
        self.clearTabHover();
        if (handleWatermarkMouse(self, pane, event)) return true;
        if (event.kind == .down) {
            pane.focus();
            self.focusEditor();
            if (pane.watermark) |*watermark| watermark.blur();
        }
        return false;
    }
    const pane_y = pane.rect.y.snap();
    const breadcrumb_y = pane_y + pane.titleHeight();

    // Hover tracking on the tab row and the breadcrumb row.
    if (event.kind == .move) {
        if (pane.tabs_visible and event.y == pane_y) {
            self.hovered_pane = pane;
            self.hovered_title_toolbar_id = null;
            if (@import("../vs/workbench/browser/parts/editor/editorTitleControl.zig").EditorTitleControl.hitAt(pane.toolbar_hits.items, event.x)) |hit| {
                self.hovered_title_action_pane = pane;
                self.hovered_title_toolbar_id = hit.id;
                self.hovered_tab = null;
                self.pointer = if (hit.enabled) .pointer else .default;
                return true;
            }
            if (pane.title_action_hit) |hit| {
                if (event.x >= hit.start and event.x < hit.end) {
                    self.hovered_title_action_pane = pane;
                    self.hovered_tab = null;
                    self.pointer = .pointer;
                    return true;
                }
            }
            self.hovered_title_action_pane = null;
            if (tab_bar.hitAt(pane.hits.items, event.x)) |index| {
                self.hovered_tab = pane.tabAtIndex(self.allocator, index);
                self.pointer = .pointer;
            } else {
                self.hovered_tab = null;
                self.pointer = .default;
            }
            return true;
        }
        self.clearTabHover();
        if (pane.breadcrumbsVisible() and event.y == breadcrumb_y and self.activePane() == pane) {
            if (self.ensureBreadcrumbsControl(pane)) |control| {
                control.hover(event.x);
                self.pointer = if (control.isHoveredItem(event.x)) .pointer else .default;
                return true;
            } else |_| {}
        }
        return false;
    }

    if (event.kind == .down) {
        if (pane.tabs_visible and event.y == pane_y) {
            self.focusEditor();
        }
    }

    if (event.y == breadcrumb_y and pane.breadcrumbsVisible()) {
        if (event.kind == .wheel) {
            if (self.breadcrumbs.getControl(pane)) |control| _ = control.handleWheel(event);
            return true;
        }
        if (event.kind == .down and pane.tabs.items.len > 0) {
            self.service.activateGroup(pane.group);
            if (self.ensureBreadcrumbsControl(pane)) |control| {
                // Populate the hit rectangles before handling the click;
                // the inactive pane's row was painted by a short-lived
                // control whose hits are gone.
                self.breadcrumbs.drawDom(self.ui_window.document(), pane, ui.Rect.fromFloats(pane.rect.floatX(), @floatFromInt(breadcrumb_y), pane.rect.floatW(), 1), true) catch {};
                if (event.button == .left and control.hitEditorTypeAt(event.x)) {
                    _ = control.clickEditorType(event.x, true) catch {};
                    self.requestFrame();
                    return true;
                }
                self.setFocus(.breadcrumbs);
                self.statusbar.main_part.clearFocus();
                if (self.search_window.view) |view| view.blur();
                control.setFocused(true);
                _ = control.click(event.x) catch {};
                self.requestFrame();
            } else |_| {}
        }
        return true;
    }

    if (!pane.tabs_visible or event.y != pane_y) {
        // Upstream: the browser focuses the editor pane on a body press,
        // and `EditorGroupView.onDidFocus` makes the group active
        // (`EditorPart.doSetGroupActive`). The terminal view has no DOM
        // focus-on-mousedown, so a press that brings focus into the group
        // calls the ported `focus()`; a press inside the already-active
        // group stays with the UI focus handling so clicks on its widgets
        // are not blurred first. This does not depend on the title row.
        if (event.kind == .down and pane.group != self.service.activeGroup()) pane.focus();
        return false;
    }

    // Every non-move event on the tab row resolves the shape here, before
    // the click paths below return early.
    {
        const over_toolbar = @import("../vs/workbench/browser/parts/editor/editorTitleControl.zig").EditorTitleControl.hitAt(pane.toolbar_hits.items, event.x);
        const over_legacy = if (pane.title_action_hit) |action_hit|
            event.x >= action_hit.start and event.x < action_hit.end
        else
            false;
        const over_action = over_legacy or (over_toolbar != null and over_toolbar.?.enabled);
        self.pointer = if (over_action or tab_bar.hitAt(pane.hits.items, event.x) != null)
            .pointer
        else
            .default;
    }

    if (event.kind == .down and pane.tabs.items.len > 0) {
        self.service.activateGroup(pane.group);

        // A double click is matched against the rectangle the first click
        // recorded. Activating a partially visible tab can scroll the
        // strip, so the second cell may now belong to a different tab.
        const now = time_compat.milliTimestamp(self.async_io);
        if (event.button == .left and !event.mods.shift and !event.mods.ctrl) {
            if (self.editor_drop_target.last_tab_click) |previous| {
                if (previous.pane == pane and event.y == previous.y and
                    event.x >= previous.start and event.x < previous.end and
                    now - previous.at_ms <= 800 and
                    pane.indexOfTab(previous.tab) != null)
                {
                    self.editor_drop_target.last_tab_click = null;
                    // Upstream: double click pins a preview tab; a pinned
                    // tab toggles the group size (default: expand).
                    if (pane.group.model.isPinned(.{ .editor = previous.tab.input })) {
                        self.toggleExpandGroup(pane);
                    } else {
                        _ = pane.group.model.pin(previous.tab.input) catch {};
                    }
                    self.focusEditor();
                    self.requestFrame();
                    return true;
                }
            }
        }

        if (event.button == .left) {
            if (@import("../vs/workbench/browser/parts/editor/editorTitleControl.zig").EditorTitleControl.hitAt(pane.toolbar_hits.items, event.x)) |hit| {
                pane.title_control.runAction(hit, self.context_menu_api, .mouse(event)) catch |err| self.setStatusHint("Editor title action failed: {s}", .{@errorName(err)});
                if (self.context_menu_service.current == null) self.focusEditor();
                self.requestFrame();
                return true;
            }
            if (pane.title_action_hit) |hit| {
                if (event.x >= hit.start and event.x < hit.end) {
                    if (pane.activeTab()) |tab| {
                        if (SearchEditorInput.fromBase(tab.input)) |input| {
                            input.search_editor.triggerSearch(0, true);
                            return true;
                        }
                        if (@import("../vs/workbench/contrib/terminal/browser/terminalEditorInput.zig").TerminalEditorInput.instanceOf(tab.input)) |instance| {
                            self.service.activateGroup(pane.group);
                            if (hit.dropdown_start != null and event.x >= hit.dropdown_start.?) {
                                self.terminal_action_services.showMenu(.{ .profiles = pane.group.id }, self.context_menu_api, .mouse(event)) catch {};
                            } else if (event.mods.alt) {
                                self.openTerminalEditorToSide(instance) catch {};
                            } else {
                                _ = self.createTerminalInEditor(pane, null) catch {};
                            }
                            return true;
                        }
                    }
                    if (pane.activeTab()) |tab| {
                        if (tab.markdown_preview != null) self.markdown_previews.showSource() catch {} else self.markdown_previews.openDynamicPreview(!event.mods.alt) catch {};
                    }
                    self.focusEditor();
                    return true;
                }
            }
        }
        if (event.button == .middle) {
            if (tab_bar.hitAt(pane.hits.items, event.x)) |index| {
                if (pane.tabAtIndex(self.allocator, index)) |tab| {
                    _ = self.closeTab(pane, tab) catch {};
                }
            }
            return true;
        }
        if (event.button == .right) {
            if (tab_bar.hitAt(pane.hits.items, event.x)) |index| {
                if (pane.tabAtIndex(self.allocator, index)) |tab| {
                    self.editor_tab_menus.onTabContextMenu(pane, tab, .mouse(event)) catch {};
                }
            }
            return true;
        }
        if (event.button != .left) return false;
        if (pane.hits.items.len > 0 and event.x < pane.hits.items[0].start) {
            if (self.editor_tab_menus.showOverflowMenu(pane, .mouse(event)) catch false) return true;
        }
        if (tab_bar.closeHitAt(pane.hits.items, event.x)) |index| {
            if (pane.tabAtIndex(self.allocator, index)) |tab| {
                _ = self.closeTab(pane, tab) catch {};
            }
            return true;
        }
        if (tab_bar.hitAt(pane.hits.items, event.x)) |index| {
            const tab = pane.tabAtIndex(self.allocator, index);
            var recorded_hit: ?tab_bar.Hit = null;
            if (tab != null and event.button == .left) {
                recorded_hit = for (pane.hits.items) |candidate| {
                    if (candidate.index == index) break candidate;
                } else null;
            }
            if (tab) |value| {
                if (builtin.os.tag == .macos and event.mods.ctrl) {
                    self.editor_tab_menus.onTabContextMenu(pane, value, .mouse(event)) catch {};
                    return true;
                }
                self.editor_drop_target.selectTabForDrag(pane, value, index, event.mods) catch return true;
                // Timestamp after activation: creating controllers or
                // revealing a large file can take long enough that the
                // second press would otherwise fall outside the window.
                if (recorded_hit != null and !event.mods.shift and !event.mods.ctrl) {
                    const entry = recorded_hit.?;
                    self.editor_drop_target.last_tab_click = .{
                        .pane = pane,
                        .tab = value,
                        .at_ms = time_compat.milliTimestamp(self.async_io),
                        .x = event.x,
                        .y = event.y,
                        .start = entry.start,
                        .end = entry.end,
                    };
                }
                self.editor_drop_target.editor_drag.arm(.{ .pane = pane, .tab = value }, event.*);
            }
        } else {
            self.editor_drop_target.last_tab_click = null;
            self.editor_drop_target.editor_drag.arm(.{ .pane = pane, .tab = null }, event.*);
        }
    }
    if (event.kind == .up and event.button == .left and !event.mods.shift and !event.mods.ctrl) {
        if (tab_bar.hitAt(pane.hits.items, event.x) != null) {
            if (pane.activeTab()) |active| pane.group.model.setSelection(active.input, &.{}) catch {};
        }
    }
    return true;
}

fn handleWatermarkMouse(self: *Workbench, pane: *shell.GroupPane, event: *const ui.MouseEvent) bool {
    switch (event.kind) {
        .move => {},
        .down, .up => if (event.button != .left) return false,
        else => return false,
    }
    const watermark = if (pane.watermark) |*view| view else return false;
    const surface = synchronizeEditorDom(self) catch return false;
    const target = (surface.elementFromPoint(event.x, event.y) catch null) orelse return false;
    if (watermark.rowAt(target) == null) return false;
    if (event.kind == .down) self.focusEditor();
    self.pointer = .pointer;
    var mouse = event.*;
    surface.document().dispatchMouse(target, &mouse);
    return true;
}

/// Resets the requested shape before one mouse-move is routed. Each
/// handler that recognizes a target sets its own shape; anything that
/// consumes the event without setting one leaves the terminal default.
/// Presses and releases keep the shape the last move established.
pub fn beginMousePointer(self: *Workbench) void {
    self.pointer = .default;
    self.hovered_sash = null;
    _ = self.ui_window.clearHover();
}

/// Match renderFrame's viewport overlays. A select popup is a sibling of
/// the workbench, so its rows have no editor group or pane-local coordinates.
pub fn handleOverlayMouse(self: *Workbench, event: *ui.MouseEvent) !bool {
    const surface = self.ui_window;
    const viewport = surface.document().root orelse return false;
    if (viewport.firstChild() == viewport.lastChild()) return false;

    const target = try surface.elementFromPoint(event.x, event.y) orelse return false;
    var layer = target;
    while (layer.parent != viewport) layer = layer.parent orelse return false;
    if (layer == self.layout.main_container) return false;

    if (event.kind == .move) self.pointer = target.computedStyle().pointer;
    _ = try surface.dispatchMouseAt(event);
    return true;
}

/// Resolves the pointer for the editor pane under a mouse cell. The tab
/// strip and breadcrumb row are handled by `handleTabMouse` before this is
/// reached, so only the pane content remains.
pub fn updateMousePointer(self: *Workbench, event: ui.MouseEvent) void {
    const pane = self.part.viewAt(event.x, event.y) orelse {
        self.pointer = .default;
        return;
    };
    const pane_x = pane.rect.x.snap();
    const pane_y = pane.rect.y.snap();
    if (event.x < pane_x or event.y < pane_y + pane.chromeHeight()) {
        self.pointer = .default;
        return;
    }
    const tab = pane.activeTab() orelse {
        self.pointer = .default;
        return;
    };
    self.pointer = tab.pointerAt(
        event.x - pane_x,
        event.y - (pane_y + pane.chromeHeight()),
    ) catch .default;
}

/// Hosts call this after the kitty graphics probe (and when it changes).
pub fn setImageProtocol(self: *Workbench, capability: ui.image.Capability) void {
    if (self.images.protocol == capability) return;
    self.images.setProtocol(capability);
    invalidateImageParts(self);
}

/// Terminal cell pixel size (from `TIOCGWINSZ`). Image row counts and the
/// image-preview fit depend on it.
pub fn setCellPixelSize(self: *Workbench, width_px: usize, height_px: usize) void {
    if (width_px == 0 or height_px == 0) return;
    if (width_px == self.images.cell_width_px and height_px == self.images.cell_height_px) return;
    self.images.setCellSize(width_px, height_px);
    invalidateImageParts(self);
}

fn invalidateImageParts(self: *Workbench) void {
    for (self.part.group_views.items) |pane| {
        for (pane.tabs.items) |tab| {
            tab.invalidateImages();
            if (tab.isImage()) continue;
            if (terminal_markdown_preview.fromTab(tab)) |preview| preview.forceRefresh() catch {};
        }
    }
}

// Terminal-only input routing. Portable actions and part state remain with
// the workbench services and view contributions.
pub fn handleTerminalKey(self: *Workbench, event: *const ui.KeyEvent) !bool {
    if (self.isDialogOpen() or self.quick_access.isOpen()) return false;
    if (self.focus == .terminal and self.terminalPanelActive()) {
        if (self.terminal_tabbed_view.tab_list.focused) {
            switch (event.key) {
                .up => self.focusTerminalListRow(false),
                .down => self.focusTerminalListRow(true),
                .delete => if (self.terminal_service) |service| try self.killTerminalTabs(service.group.active),
                .enter, .escape, .tab => self.terminal_tabbed_view.setListFocused(false),
                else => {},
            }
            return true;
        }
        if (event.mods.alt and !event.mods.shift) {
            switch (event.key) {
                .left, .up => if (self.focusPanelPane(false)) return true,
                .right, .down => if (self.focusPanelPane(true)) return true,
                else => {},
            }
        }
        if (event.mods.ctrl and !event.mods.alt and !event.mods.shift) {
            switch (event.key) {
                .page_up => {
                    self.focusPreviousTerminal();
                    return true;
                },
                .page_down => {
                    self.focusNextTerminal();
                    return true;
                },
                else => {},
            }
        }
    }
    const instance = self.focusedTerminal() orelse return self.focus == .terminal and self.terminalPanelActive();
    if (event.mods.ctrl and !event.mods.alt and event.key == .char and (event.key.char == ' ' or event.key.char == 0)) {
        const suggest = @import("../vs/workbench/contrib/terminalContrib/suggest/browser/terminalSuggestAddon.zig").command;
        const enabled = if (self.configuration) |config| config.getBool("terminal.integrated.suggest.enabled", true) else true;
        if (enabled and instance.shell_type != null and instance.emulator.isAtShellInput() and self.commands.get(suggest) != null) {
            try self.commands.execute(suggest);
            return true;
        }
    }

    if (event.mods.alt and event.mods.shift and !event.mods.ctrl) {
        switch (event.key) {
            .up => {
                self.layout_api.resizePart(.panel, 0, 1) catch {};
                return true;
            },
            .down => {
                self.layout_api.resizePart(.panel, 0, -1) catch {};
                return true;
            },
            .char => |ch| switch (ch) {
                'T' => {
                    self.toggleTerminal() catch {};
                    return true;
                },
                'N' => {
                    self.newTerminal() catch {};
                    return true;
                },
                'W' => {
                    self.killTerminal() catch {};
                    return true;
                },
                else => {},
            },
            else => {},
        }
    }

    if (try handleGlobalKey(self, event)) return true;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(self.allocator);
    self.terminal_input.key(self.allocator, &instance.emulator, event.*, &out) catch return true;
    if (out.items.len > 0) {
        instance.writeInput(out.items);
        instance.scrollToBottom();
    }
    // The shell owns the focused keyboard. Even keys that produce no bytes
    // (for example bracketed-paste markers) must not fall through to the
    // editor beneath the panel.
    return true;
}

pub fn handleTerminalMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    const service = self.terminal_service orelse return false;
    const left_press = event.kind == .down and event.button == .left;
    if (self.terminalPanelActive()) {
        const rect = self.geometry().panelRect();
        if (self.terminal_tabbed_view.handleMouse(service, rect, panel_part_mod.titleContentEnd(&self.panel_part, rect), panel_part_mod.titleActionsStart(&self.panel_part, rect), event, time_compat.milliTimestamp(self.async_io), .{
            .context = self,
            .pointer = &self.pointer,
            .focus_panel = focusTerminalTabbedView,
            .dispatch = dispatchTerminalTabbedViewAction,
        })) |handled| return handled;
    }
    const pane = self.part.viewAt(event.x, event.y) orelse return false;
    const tab = pane.activeTab() orelse return false;
    const instance = @import("../vs/workbench/contrib/terminal/browser/terminalEditorInput.zig").TerminalEditorInput.instanceOf(tab.input) orelse return false;
    const chrome: f64 = @floatFromInt(pane.chromeHeight());
    const rect: ui.Rect = ui.Rect.fromFloats(pane.rect.floatX(), pane.rect.floatY() + chrome, pane.rect.floatW(), @max(0, pane.rect.floatH() - chrome));
    if (!terminal_panel.contains(rect, event.x, event.y)) return false;
    if (left_press) {
        self.service.activateGroup(pane.group);
        self.focusEditor();
    }
    return routeTerminalMouse(self, instance, rect, event);
}

fn focusTerminalTabbedView(context: *anyopaque) void {
    const self: *Workbench = @ptrCast(@alignCast(context));
    self.setFocus(.terminal);
}

fn dispatchTerminalTabbedViewAction(context: *anyopaque, action: terminal_panel.TerminalTabbedView.MouseAction, event: *const ui.MouseEvent) bool {
    const self: *Workbench = @ptrCast(@alignCast(context));
    switch (action) {
        .sync_size => self.syncTerminalSize(),
        .move_to_editor => |source| {
            const pane = self.part.viewAt(event.x, event.y) orelse return false;
            const service = self.terminal_service orelse return false;
            if (service.at(source) == null) return false;
            self.movePanelInstanceToEditor(service, pane, source) catch {};
        },
        .kill_panel => |index| self.killPanelTerminal(index) catch {},
        .tab_menu => |index| self.terminal_action_services.showMenu(.{ .tab = index }, self.context_menu_api, .mouse(event)) catch {},
        .new_terminal => self.newPanelTerminal() catch {},
        .profiles => self.terminal_action_services.showMenu(.{ .profiles = null }, self.context_menu_api, .mouse(event)) catch {},
        .terminal_picker => self.terminal_action_services.showMenu(.switch_instance, self.context_menu_api, .mouse(event)) catch {},
        .split_tabs => |index| self.splitTerminalTabs(index) catch {},
        .kill_tabs => |index| self.killTerminalTabs(index) catch {},
        .tab_list_menu => self.terminal_action_services.showMenu(.tab_list, self.context_menu_api, .mouse(event)) catch {},
        .content => |pane| return routeTerminalMouse(self, self.terminal_service.?.at(pane.index).?, pane.rect, event),
    }
    return true;
}

fn routeTerminalMouse(self: *Workbench, instance: *terminal_service_mod.TerminalInstance, content: ui.Rect, event: *const ui.MouseEvent) bool {
    self.pointer = .text;
    var local = event.*;
    local.x -= content.x.snap();
    local.y -= content.y.snap();
    if ((event.kind == .wheel or event.kind == .down or event.kind == .up or event.kind == .move) and
        !instance.emulator.mouseReporting())
    {
        if (event.kind == .wheel) {
            instance.scroll(event.delta_y);
        }
        return true;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(self.allocator);
    const written = self.terminal_input.mouse(
        self.allocator,
        &instance.emulator,
        local,
        instance.cols,
        instance.rows,
        &out,
    ) catch false;
    if (written) instance.writeInput(out.items);
    return true;
}

/// Resolve the window quit binding before a picker, shell, or modal editing
/// extension consumes the event. The save dialog receives input first.
pub fn handleQuitKeybinding(self: *Workbench, event: *const ui.KeyEvent) !bool {
    const service = try self.ensureGlobalService();
    const command = service.softDispatch(event.*).commandId orelse return false;
    if (!std.mem.eql(u8, command, @import("../vs/workbench/electron-browser/desktop.contribution.zig").quit_id)) return false;
    return service.dispatch(event.*);
}

/// Workbench-global shortcuts through the abstract keybinding service.
/// Skipped while quick access owns the keyboard so Ctrl+P keeps cycling
/// the open picker.
pub fn handleGlobalKey(self: *Workbench, event: *const ui.KeyEvent) !bool {
    _ = try self.ensureContextKeys();
    if (self.quick_access.isOpen()) return false;
    self.suppress_global_command = false;
    // Ctrl-] is the TUI-specific definition alias. F12 and its modified
    // variants are registered in the global keybinding rules below.
    if (!self.terminalFocused() and isCtrlChar(event, ']')) {
        if (try self.revealDefinition()) return true;
    }
    const service = try self.ensureGlobalService();
    const handled = service.dispatch(event.*);
    if (self.suppress_global_command) {
        self.suppress_global_command = false;
        return false;
    }
    return handled;
}

pub fn handleTabKey(self: *Workbench, event: *const ui.KeyEvent) !TabKeyResult {
    self.tab_command_result = null;
    const service = try self.ensureTabService();
    if (service.dispatch(event.*)) {
        if (self.tab_command_result) |result| return result;
        return .handled;
    }

    if (isCtrlChar(event, 'w')) {
        return if (try self.closeActive()) .quit else .handled;
    }

    if (event.mods.alt and !event.mods.ctrl and !event.mods.shift) {
        switch (event.key) {
            .down => {
                if (self.activeTab()) |tab| {
                    if (tab.nextDiffChange()) return .handled;
                }
            },
            .up => {
                if (self.activeTab()) |tab| {
                    if (tab.previousDiffChange()) return .handled;
                }
            },
            .char => |ch| {
                if (ch == '\\') {
                    try self.splitActive(.horizontal);
                    return .handled;
                }
            },
            else => {},
        }
    }
    if (event.mods.alt and event.mods.shift and !event.mods.ctrl) {
        switch (event.key) {
            .char => |ch| {
                if (ch == '|' or ch == '\\') {
                    try self.splitActive(.vertical);
                    return .handled;
                }
            },
            else => {},
        }
    }

    if (event.mods.ctrl and !event.mods.alt and !event.mods.shift) {
        switch (event.key) {
            .page_up => {
                try self.switchTab(-1);
                return .handled;
            },
            .page_down => {
                try self.switchTab(1);
                return .handled;
            },
            else => {},
        }
    }

    if (event.mods.ctrl and event.mods.alt and !event.mods.shift) {
        switch (event.key) {
            .left => {
                try self.switchGroup(-1);
                return .handled;
            },
            .right => {
                try self.switchGroup(1);
                return .handled;
            },
            else => {},
        }
    }

    if (event.mods.alt and !event.mods.ctrl and !event.mods.shift) {
        switch (event.key) {
            .char => |ch| {
                if (ch >= '1' and ch <= '9') {
                    try self.activateIndex(ch - '1');
                    return .handled;
                }
            },
            else => {},
        }
    }

    return .unhandled;
}

/// Mouse adapter for the workbench grid's SplitView boundaries.
pub fn handleWorkbenchSashMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    if (self.quick_access.isOpen() or event.kind == .wheel) return false;
    const grid = &self.layout.workbench_grid;
    if (grid.activeSash()) |sash| {
        if (event.kind == .down) return true;
        if (grid.drag.?.click_y != event.y) grid.drag.?.click_y = null;
        if (sash == .sidebar and event.kind == .move and grid.drag.?.state.alt != event.mods.alt) {
            // Terminals report modifier changes with the next mouse motion.
            const previous = grid.drag.?.current;
            startWorkbenchSash(self, sash, previous, event.mods.alt);
        }
        const size = grid.onSashChange(sash.coordinate(event.x, event.y, self.layout_api.getPanelPosition()));
        switch (sash) {
            .sidebar => {
                const visible = size != 0;
                const changed = self.layout.isVisible(.sidebar) != visible;
                if (changed) {
                    // ViewItem.setVisible caches the size at pointer-down.
                    if (!visible) {
                        self.layout.setSize(.sidebar, grid.drag.?.state.sizes[grid.drag.?.fixed_index] -| self.geometry().sidebarFrameInset()) catch return true;
                        if (self.focus == .sidebar) self.focusEditor();
                    }
                    self.setSidebarVisible(visible) catch return true;
                }
                const width = size -| self.geometry().sidebarFrameInset();
                if (visible and width != self.layout.size(.sidebar)) {
                    self.layout.setSize(.sidebar, width) catch return true;
                    self.layoutAll();
                } else if (changed) self.layoutAll();
            },
            .panel => {
                const value: layout_service_mod.IViewSize = if (layout_service_mod.isHorizontal(self.layout_api.getPanelPosition())) .{ .height = size } else .{ .width = size };
                self.layout_api.setSize(.panel, value) catch return true;
            },
        }
        if (event.kind == .up or event.kind == .click) {
            const click = sash == .sidebar and grid.drag.?.click_y != null and self.geometry().sidebarShown();
            grid.onSashEnd();
            const last = grid.last_sidebar_click;
            grid.last_sidebar_click = null;
            if (click) {
                const now = time_compat.milliTimestamp(self.async_io);
                if (last != null and last.?.x == event.x and last.?.y == event.y and now - last.?.time <= 400) {
                    resetSidebarSash(
                        self,
                    ) catch return true;
                } else grid.last_sidebar_click = .{ .x = event.x, .y = event.y, .time = now };
            }
            const hovered = workbenchSashAt(self, event.x, event.y);
            self.hovered_sash = if (hovered) |hit| .{ .workbench = hit } else null;
            self.pointer = if (hovered) |hit| workbenchSashPointer(self, hit) else .default;
        } else {
            self.pointer = workbenchSashPointer(self, sash);
        }
        return true;
    }

    const sash = workbenchSashAt(self, event.x, event.y) orelse return false;
    self.pointer = workbenchSashPointer(self, sash);
    if (event.kind == .move) {
        self.hovered_sash = .{ .workbench = sash };
        if (sash == .panel) self.panel_part.setHovered(null);
    }
    if (event.kind == .down and event.button == .left) {
        startWorkbenchSash(self, sash, sash.coordinate(event.x, event.y, self.layout_api.getPanelPosition()), event.mods.alt);
        grid.drag.?.click_y = event.y;
    }
    return true;
}

fn startWorkbenchSash(self: *Workbench, sash: WorkbenchGrid.Sash, coordinate: usize, alt: bool) void {
    const limits: WorkbenchGrid.Limits = switch (sash) {
        .sidebar => .{ .minimum = self.geometry().sidebarMinimum(), .maximum = self.sidebar_part.maximum_width +| self.geometry().sidebarFrameInset() },
        .panel => self.geometry().panelPrimaryLimits(),
    };
    self.layout.workbench_grid.onSashStart(sash, coordinate, self.geometry().workbenchGridLayout(), limits, if (sash == .sidebar) self.geometry().editorColumnMinimum() else 0, alt);
}

/// Routes pointer input on the workbench status row. The row is outside
/// every editor pane, so it is handled before sash/sidebar/editor routing.
pub fn handleStatusbarMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    const part = self.statusbar.main_part;
    if (!part.visible or !dispatchPartMouse(self, part.element, event)) {
        if (event.kind == .move) part.clearHover();
        return false;
    }
    self.leaveEditorHover();
    return true;
}

/// Keyboard input while the status bar owns focus. `Ctrl-Alt-S` is a
/// TUI-specific shortcut for the upstream `focusStatusBar` command because
/// the TUI does not port F6 part navigation.
pub fn handleStatusbarKey(self: *Workbench, event: *const ui.KeyEvent) !bool {
    if (event.mods.ctrl and event.mods.alt and !event.mods.shift) {
        if (event.key == .char and (event.key.char == 's' or event.key.char == 'S')) {
            if (self.focus == .statusbar) {
                self.focusEditor();
            } else {
                self.focusStatusBar();
            }
            return true;
        }
    }
    if (self.focus != .statusbar) return false;

    // StatusBarFocused selects the upstream keybinding rules in the shared
    // resolver. Unmatched keys remain consumed by the focused status bar.
    _ = try handleGlobalKey(self, event);
    return true;
}

pub fn handleSidebarKey(self: *Workbench, event: *const ui.KeyEvent) !bool {
    // The `/` input owns text, Backspace, Enter and Escape while it is open.
    if (self.list_search.active and shell.handleListSearchKey(self, event)) return true;
    if (isCtrlChar(event, 'b')) {
        try self.toggleSidebar();
        return true;
    }

    // A normal terminal cannot distinguish Ctrl-Shift-F from Ctrl-F, so
    // the TUI exposes Find in Files as Alt-F.
    if (event.mods.alt and !event.mods.ctrl and !event.mods.shift and event.key == .char) {
        const ch = event.key.char;
        if (ch == 'f' or ch == 'F') {
            try self.showActivity(1);
            if (self.search_window.view) |view| {
                view.seedFromSelection() catch {};
                view.focus();
            }
            return true;
        }
    }

    if (self.focus != .sidebar or !self.geometry().sidebarShown()) return false;

    // Let the global Escape Escape chord exit zen mode when the side bar
    // was reopened while zen mode is active.
    if (event.key == .escape and self.layout.isZenModeActive()) return false;
    if (event.key == .escape) {
        if (self.activeSidebarViewContainer()) |container| {
            if (container.header_press != null) {
                container.cancelHeaderDrag();
                return true;
            }
        }
        // The Extensions search box consumes Escape while it has text or the
        // list owns focus; a second Escape leaves the side bar.
        if (std.mem.eql(u8, self.activity_bar_part.active_id orelse "", "extensions")) {
            if (self.extensions_view) |view| {
                if (view.handleEscape()) return true;
            }
        }
    }
    if (event.key == .escape and !std.mem.eql(u8, self.activity_bar_part.active_id orelse "", "search")) {
        // A focused sticky-scroll widget is the innermost focus target;
        // Escape leaves it before leaving the side bar (upstream leaves it
        // with Tab, which is the same terminal focus-traversal key).
        const active = self.activity_bar_part.active_id orelse "";
        if (std.mem.eql(u8, active, "explorer")) {
            if (self.sidebar) |sidebar| {
                if (sidebar.tree.stickyScrollFocused()) {
                    sidebar.tree.clearStickyScrollFocus();
                    return true;
                }
            }
        }
        self.focusEditor();
        if (self.activeTab()) |tab| tab.focusEditor();
        return true;
    }

    if (event.mods.alt and !event.mods.ctrl and !event.mods.shift) {
        switch (event.key) {
            .char => |ch| {
                if (ch >= '1' and ch <= '9') {
                    try self.showActivity(ch - '1');
                    return true;
                }
            },
            else => {},
        }
    }

    const active_id = self.activity_bar_part.active_id orelse "";
    if (!std.mem.eql(u8, active_id, "explorer") and !std.mem.eql(u8, active_id, "search")) {
        if (self.activeSidebarViewContainer()) |container| {
            if (!(container.handleKey(@constCast(event)) catch false)) _ = try handleGlobalKey(self, event);
            return true;
        }
        const current = self.activeActivity();
        if (event.key == .up) try self.showActivity(self.activity_bar_part.next(current, -1));
        if (event.key == .down) try self.showActivity(self.activity_bar_part.next(current, 1));
        return true;
    }
    if (std.mem.eql(u8, active_id, "search")) {
        if (self.search_window.view) |view| {
            switch (view.handleKey(event)) {
                .handled => return true,
                .focus_editor => {
                    self.focusEditor();
                    if (self.activeTab()) |tab| tab.focusEditor();
                    return true;
                },
                .unhandled => {
                    _ = try handleGlobalKey(self, event);
                    return true;
                },
            }
        }
        return true;
    }
    if (self.explorer_container) |container| {
        if (!(container.handleKey(@constCast(event)) catch false)) _ = try handleGlobalKey(self, event);
        return true;
    }
    if (self.sidebar == null) return false;
    switch (try self.sidebar.?.handleKey(event)) {
        .open => |path| {
            self.requestOpenPath(path);
            self.setFocus(.editor);
            return true;
        },
        .handled => return true,
        .none => {
            _ = try handleGlobalKey(self, event);
            return true;
        },
    }
}

pub fn handleSidebarPaneHeader(
    self: *Workbench,
    container: *view_pane_container_mod.ViewPaneContainer,
    event: *const ui.MouseEvent,
    content: ui.Rect,
) bool {
    const target = if (event.kind == .move or event.kind == .up)
        self.sidebar_part.dropDestination(self.geometry().sidebarRect(), event.x, event.y)
    else
        null;
    if (event.kind == .up and container.handleHeaderDrop(event, target, &self.view_descriptor_service)) {
        self.pointer = .default;
        return true;
    }
    const outcome = container.handleHeaderMouse(event, content) orelse return false;
    if (event.kind == .move) _ = container.handleHeaderDrop(event, target, &self.view_descriptor_service);
    if (event.kind == .down) {
        self.setFocus(.sidebar);
        if (self.scm.changes) |view| view.blurInput();
    }
    switch (outcome) {
        .handled => self.pointer = if (container.dragging_header) .grabbing else .pointer,
        .action => |id| self.sidebar_menus.runTitleAction(id, .mouse(event)),
        .context_menu => |id| self.sidebar_menus.show(container, .header, id, MenuAnchor.mouse(event)) catch {},
    }
    return true;
}

fn dispatchPartMouse(self: *Workbench, root: ?*ui.Node, event: *const ui.MouseEvent) bool {
    const container = root orelse return false;
    const window = self.ui_window;
    if (!container.contains(window.elementFromPoint(event.x, event.y) catch return false)) return false;
    var mouse = event.*;
    _ = window.dispatchMouseAt(&mouse) catch return false;
    self.pointer = (window.pointerAt(mouse.x, mouse.y) catch null) orelse .default;
    return true;
}

pub fn handleTitlebarMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    return self.titlebar_part.visible and dispatchPartMouse(self, self.titlebar_part.base.parent, event);
}

pub fn handleSidebarMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    if (dispatchPartMouse(self, self.activity_bar_part.dom_root, event)) {
        if (event.kind == .move) self.clearSidebarViewHover();
        return true;
    }

    if (!self.geometry().sidebarShown()) {
        if (event.kind == .move) self.clearSidebarViewHover();
        return false;
    }

    if (!WorkbenchGrid.Rects.inColumn(self.geometry().sidebarFrameRect(), event.x) or event.y >= self.geometry().workbenchRows()) {
        if (event.kind == .move) self.clearSidebarViewHover();
        return false;
    }

    if (dispatchPartMouse(self, self.sidebar_part.bar_element, event) or
        dispatchPartMouse(self, self.sidebar_part.base.title_area, event))
    {
        if (event.kind == .move) self.clearSidebarViewHover();
        return true;
    }

    const rect = self.geometry().sidebarRect();
    const content = sidebar_part_mod.contentRect(&self.sidebar_part, rect);
    if (event.x < content.x.snap() or event.x >= content.right().snap() or
        event.y < content.y.snap() or event.y >= content.bottom().snap())
    {
        if (event.kind == .move) self.clearSidebarViewHover();
        return true;
    }
    if (event.kind == .down) self.setFocus(.sidebar);
    const active_id = self.activity_bar_part.active_id orelse "";
    if (self.activeSidebarViewContainer()) |container| {
        if (handleSidebarPaneHeader(self, container, event, content)) return true;
        const hit = container.hitTest(content, event.x, event.y);
        const body_id = if (hit != null and hit.? == .body) hit.?.body else "";
        if (event.kind == .move) {
            container.setHoveredAt(event.x, event.y);
            updateSidebarBodyHover(self, body_id, event, container);
            if (hit != null and (hit.? == .action or hit.? == .toggle)) self.pointer = .pointer;
            return true;
        }
        if (std.mem.eql(u8, body_id, "explorer")) {
            if (explorerPreviewPress(event)) container.setActive(body_id);
            return handleExplorerBodyMouse(self, event);
        }
        if (body_id.len > 0) _ = container.handleMouse(event, content) catch false;
        return true;
    }
    if (std.mem.eql(u8, active_id, "scm")) {
        if (self.scm.changes) |view| _ = view.handleMouse(@constCast(event), content) catch false;
        return true;
    }
    if (std.mem.eql(u8, active_id, "search")) {
        if (self.search_window.view) |view| {
            _ = view.handleMouse(event);
            if (event.kind == .move) self.pointer = view.pointerAt(event.x, event.y);
        }
        return true;
    }
    if (std.mem.eql(u8, active_id, "explorer")) return handleExplorerBodyMouse(self, event);
    return true;
}

fn updateSidebarBodyHover(
    self: *Workbench,
    id: []const u8,
    event: *const ui.MouseEvent,
    container: *view_pane_container_mod.ViewPaneContainer,
) void {
    self.pointer = .default;
    if (self.sidebar) |sidebar| {
        if (!std.mem.eql(u8, id, "explorer")) sidebar.clearHover();
    }
    if (self.outline_view) |view| {
        if (!std.mem.eql(u8, id, "outline")) view.clearHover();
    }
    if (self.scm.changes) |view| {
        if (!std.mem.eql(u8, id, "changes")) view.clearHover();
    }
    if (self.scm.history) |view| {
        if (!std.mem.eql(u8, id, "graph")) view.clearHover();
    }
    const rect = container.bodyRect(id) orelse return;
    _ = container.handleMouse(event, rect) catch false;
    if (std.mem.eql(u8, id, "explorer")) {
        if (self.sidebar) |sidebar| self.pointer = if (sidebar.hasHoveredRow()) .pointer else .default;
    } else if (std.mem.eql(u8, id, "outline")) {
        if (self.outline_view) |view| self.pointer = if (view.hasHoveredRow()) .pointer else .default;
    } else if (std.mem.eql(u8, id, "changes")) {
        if (self.scm.changes) |view| self.pointer = view.pointerAt(event, rect);
    } else if (std.mem.eql(u8, id, "graph")) {
        if (self.scm.history) |view| self.pointer = view.pointerAt();
    } else if (std.mem.eql(u8, container.model.container.id, "extensions")) {
        if (self.extensions_view) |view| self.pointer = view.pointerAt(id, event, rect);
    }
}

fn handleExplorerBodyMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    const sidebar = self.sidebar orelse return false;
    if (event.kind == .move) {
        _ = sidebar.handleMouse(event);
        self.pointer = if (sidebar.hasHoveredRow()) .pointer else .default;
        return true;
    }
    if (event.kind == .wheel) {
        _ = sidebar.handleMouse(event);
        return true;
    }
    if (explorerPreviewPress(event)) {
        if (sidebar.handleClickPreview(event.x, event.y) catch null) |path| {
            // A single Explorer click opens a preview through the async
            // text-open job. Upstream keeps the tree's keyboard focus on a
            // single click (only an explicit open focuses the editor), so the
            // side bar stays focused for list navigation. The same option also
            // covers clicking an already-open input and image previews, whose
            // open paths focus the editor unless `preserve_focus` is set.
            self.requestOpenPathWithOptions(path, .{ .pinned = false, .preserve_focus = true });
        }
    }
    return true;
}

fn explorerPreviewPress(event: *const ui.MouseEvent) bool {
    return event.kind == .down and (event.button == .left or event.button == .none);
}

/// The panel title and the active panel view's input. Terminal content is
/// left to `handleTerminalMouse` so the emulator keeps mouse reporting.
pub fn handlePanelMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    if (!self.geometry().panelShown()) return false;
    const list = &self.terminal_tabbed_view.tab_list;
    if ((list.dragged_instance != null or list.dragging_sash or list.dragging_pane_sash != null) and
        (event.kind == .up or event.kind == .move))
    {
        if (handleTerminalMouse(self, event)) return true;
    }
    const rect = self.geometry().panelRect();
    const rect_x = rect.x.snap();
    const rect_y = rect.y.snap();
    const rect_width = rect.w.snap();
    const rect_height = rect.h.snap();
    if (rect_width == 0 or rect_height == 0) return false;
    if (event.x < rect_x or event.x >= rect_x + rect_width) {
        self.panel_part.setHovered(null);
        return false;
    }
    if (event.y < rect_y or event.y >= rect_y + rect_height) {
        self.panel_part.setHovered(null);
        return false;
    }

    if (event.y == rect_y) {
        if (panel_part_mod.hitTitleAction(&self.panel_part, rect, event.x, event.y)) |id| {
            if (event.kind == .move) self.panel_part.setHovered(id);
            self.pointer = .pointer;
            if (event.kind == .down and event.button == .left) self.panel_part.runTitleAction(id) catch {};
            return true;
        }
        if (self.terminalPanelActive() and handleTerminalMouse(self, event)) return true;
        const hit = panel_part_mod.hitTest(&self.panel_part, rect, event.x, event.y);
        if (event.kind == .move) self.panel_part.setHovered(hit);
        if (event.kind != .wheel) self.pointer = if (hit != null) .pointer else .default;
        if (event.kind == .down and event.button == .left) {
            // Upstream action bars activate on click, not on press: arm the
            // tab drag now and open it on release unless a drag started.
            if (hit) |id| self.panel_part.pressTitleTab(id, event);
        } else if (event.kind == .up and event.button == .left) {
            if (hit) |id| {
                if (self.panel_part.releaseTitleTab(id)) _ = self.openPanelContainer(id) catch {};
            } else self.panel_part.cancelPressedTab();
        }
        return true;
    }

    self.panel_part.setHovered(null);
    if (std.mem.eql(u8, self.geometry().activePanelId(), BulkEditPane.ID)) {
        if (event.kind == .down) self.setFocus(.bulk_edit);
        if (self.bulk_edit_preview) |*view| _ = view.handleMouse(event);
        return true;
    }
    if (std.mem.eql(u8, self.geometry().activePanelId(), @import("../vs/workbench/services/output/common/output.zig").OUTPUT_VIEW_ID)) {
        if (event.kind == .down) self.setFocus(.output);
        if (self.output_view) |*view| {
            if (event.kind == .wheel) view.scrollBy(-@as(isize, event.delta_y));
            if (view.handleMouse(event, panel_part_mod.contentRect(rect))) return true;
        }
        return true;
    }
    if (std.mem.eql(u8, self.geometry().activePanelId(), DEBUG_PANEL_ID)) {
        if (event.kind == .down) self.setFocus(.repl);
        return true;
    }
    if (std.mem.eql(u8, self.geometry().activePanelId(), PROBLEMS_CONTAINER_ID)) {
        if (event.kind == .down) {
            self.setFocus(.problems);
            self.updateProblemsHighlight();
        }
        const content = panel_part_mod.contentRect(rect);
        if (self.problems_view) |*view| _ = view.handleMouse(event, content, .{ .show_header = false }) catch false;
        return true;
    }
    if (self.panel_part.activeViewPaneContainer()) |container| {
        if (event.kind == .down) self.setFocus(.panel);
        _ = container.handleMouse(event, panel_part_mod.contentRect(rect)) catch false;
        return true;
    }
    return false;
}

/// Key routing for the Problems list in the panel. Terminal keys stay with
/// `handleTerminalKey`.
pub fn handlePanelKey(self: *Workbench, event: *const ui.KeyEvent) !bool {
    if (!self.geometry().panelShown()) return false;
    if (event.key == .escape and self.panel_part.dragActive()) {
        self.panel_part.cancelDrag();
        return true;
    }
    if (self.focus == .bulk_edit and std.mem.eql(u8, self.geometry().activePanelId(), BulkEditPane.ID)) {
        if (event.key == .escape) {
            if (self.layout.isZenModeActive()) return false;
            self.focusEditor();
            return true;
        }
        if (self.bulk_edit_preview) |*view| return view.handleKey(event);
        return false;
    }
    if (self.focus == .output and std.mem.eql(u8, self.geometry().activePanelId(), @import("../vs/workbench/services/output/common/output.zig").OUTPUT_VIEW_ID)) {
        if (event.key == .escape) {
            if (self.output_view) |*view| if (view.service.filterText() != null) return view.handleKey(event);
            if (self.layout.isZenModeActive()) return false;
            self.focusEditor();
            return true;
        }
        if (self.output_view) |*view| return view.handleKey(event);
        return false;
    }
    if (self.focus == .repl and std.mem.eql(u8, self.geometry().activePanelId(), DEBUG_PANEL_ID)) {
        if (event.key == .escape) {
            if (self.layout.isZenModeActive()) return false;
            self.focusEditor();
            return true;
        }
        if (self.repl_view) |*view| return view.handleKey(event);
        return false;
    }
    if (self.focus == .panel) {
        if (event.key == .escape) {
            if (self.layout.isZenModeActive()) return false;
            self.focusEditor();
            return true;
        }
        if (self.panel_part.activeViewPaneContainer()) |container| return container.handleKey(@constCast(event));
        return false;
    }
    if (self.focus != .problems) return false;
    if (!std.mem.eql(u8, self.geometry().activePanelId(), PROBLEMS_CONTAINER_ID)) return false;
    if (event.key == .escape) {
        // Let the global Escape Escape chord exit zen mode when the panel
        // was reopened while zen mode is active.
        if (self.layout.isZenModeActive()) return false;
        self.focusEditor();
        if (self.activeTab()) |tab| tab.focusEditor();
        return true;
    }
    if (self.problems_view) |*view| {
        _ = view.handleKey(@constCast(event)) catch {};
    }
    return true;
}

/// Resolves the editor instance through the workbench's shared box tree.
/// Editors still consume mouse coordinates relative to their own viewport.
pub fn handleSearchEditorKey(self: *Workbench, event: *ui.KeyEvent) bool {
    if (self.focus != .editor) return false;
    const tab = self.activeTab() orelse return false;
    const input = SearchEditorInput.fromBase(tab.input) orelse return false;
    const query = input.search_editor;
    if (event.key == .enter and !event.mods.alt and !event.mods.ctrl and !query.query_focused) {
        return self.search_window.factory.openTarget(tab);
    }
    return query.handleKey(event);
}

pub fn handleSearchEditorMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    const pane = self.part.viewAt(event.x, event.y) orelse return false;
    const tab = pane.activeTab() orelse return false;
    const input = SearchEditorInput.fromBase(tab.input) orelse return false;
    const query = input.search_editor;
    const top = pane.rect.y.snap() + pane.chromeHeight();
    if (event.y < top) return false;
    const activate = event.kind == .down and event.button == .left;
    if (event.y >= top + query.headerRows()) {
        query.form.clearHover();
        if (activate) {
            query.setQueryFocused(false);
            if (event.x -| pane.rect.x.snap() < tab.editor.gutterWidth()) {
                query.last_result_click = null;
                return false;
            }
            const now = time_compat.milliTimestamp(self.async_io);
            const previous = query.last_result_click;
            query.last_result_click = .{ .x = event.x, .y = event.y, .at = now };
            const behavior = if (self.configuration) |configuration|
                configuration.getValue("search.searchEditor.doubleClickBehaviour", .{})
            else
                null;
            const go_to_location = behavior == null or behavior.?.* != .string or
                std.mem.eql(u8, behavior.?.string, "goToLocation");
            if (go_to_location and previous != null and previous.?.x == event.x and previous.?.y == event.y and now - previous.?.at <= 500) {
                query.last_result_click = null;
                return self.search_window.factory.openTarget(tab);
            }
        }
        return false;
    }
    if (event.kind == .wheel) return false;
    var local = event.*;
    local.x -|= pane.rect.x.snap();
    local.y -= top;
    if (activate) {
        self.service.activateGroup(pane.group);
        self.focusEditor();
        query.setQueryFocused(true);
    }
    _ = query.form.handleMouse(local.x, local.y, &local);
    self.pointer = query.form.pointerAt(local.x, local.y);
    return true;
}

pub fn handleBreadcrumbsKey(self: *Workbench, event: *const ui.KeyEvent) !bool {
    if (self.focus != .breadcrumbs) return false;
    const control = self.breadcrumbs.activeControl() orelse {
        self.focusEditor();
        return false;
    };
    switch (event.key) {
        .left => {
            control.focusPrevious();
            return true;
        },
        .right => {
            control.focusNext();
            return true;
        },
        .enter, .down => {
            _ = control.selectFocused() catch {};
            return true;
        },
        .escape => {
            _ = control.escapeFocus();
            return true;
        },
        .char => |ch| {
            if (ch == ' ') {
                _ = control.revealFocused() catch {};
                return true;
            }
            return true;
        },
        else => return true,
    }
}

pub fn handleDialogKey(self: *Workbench, event: *ui.KeyEvent) bool {
    return self.dialog_handler.handleKey(event);
}

pub fn handleDialogMouse(self: *Workbench, event: *ui.MouseEvent) bool {
    if (!self.isDialogOpen()) return false;
    self.pointer = self.dialog_handler.pointerAt(event.x, event.y);
    return self.dialog_handler.handleMouse(event);
}

/// Routes one key to the visible breadcrumb picker. The tree owns its own
/// navigation keys, then unhandled keys bubble to the shared keybinding
/// resolver (like the side bar), where the registered picker list receives the
/// ported VSCodeVim `list.*` defaults.
pub fn handleBreadcrumbPopupKey(self: *Workbench, event: *const ui.KeyEvent) !bool {
    // The quick pick is a modal input above the picker and keeps the keyboard.
    if (self.quick_access.isOpen()) return false;
    const popup = self.breadcrumbs.picker orelse return false;
    if (!popup.isVisible()) return false;

    // A partially typed chord owns the next key, like the browser keybinding
    // service: it must resolve or cancel before the tree sees Enter/Escape.
    if (self.global_service) |service| {
        if (service.inChordMode()) {
            _ = service.dispatch(event.*);
            self.requestFrame();
            return true;
        }
    }

    if (!popup.handleKey(event)) {
        if (try handleGlobalKey(self, event)) {
            self.requestFrame();
            return true;
        }
    }
    // A global command can replace or destroy the picker; re-read the
    // collection instead of using the captured pointer.
    if (!self.breadcrumbs.pickerVisible() and self.focus == .breadcrumbs) self.focusEditor();
    self.requestFrame();
    return true;
}

pub fn handleBreadcrumbPopupMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    const popup = self.breadcrumbs.picker orelse return false;
    if (!popup.isVisible()) return false;
    _ = popup.handleMouse(event);
    if (!popup.isVisible() and self.focus == .breadcrumbs) self.focusEditor();
    self.requestFrame();
    return true;
}

/// Routes a claimed drag before ordinary workbench mouse targets.
pub fn handleTabDragMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    return self.editor_drop_target.editor_drag.handleMouse(&self.editor_drop_target, event.*);
}

/// Routes an armed/composite-tab drag before ordinary workbench mouse targets.
pub fn handlePanelDragMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    const handled = self.panel_part.handleDragMouse(event);
    if (self.panel_part.dragActive()) {
        self.pointer = if (self.panel_part.drag_target != null) .grabbing else .no_drop;
    } else if (event.kind == .up or event.kind == .click) {
        self.pointer = .default;
    }
    return handled;
}

pub fn editorMouseEvent(self: *Workbench, event: ui.MouseEvent) ?struct { tab: *Tab, event: ui.MouseEvent } {
    if (!self.layout.isVisible(.editor)) return null;
    const rect = if (self.part.modal.view) |modal| modal.rect else self.geometry().workbenchGridLayout().editor;
    if (event.x >= self.cols or event.y >= self.rows or !WorkbenchGrid.Rects.inColumn(rect, event.x) or event.y < rect.y.snap() or event.y >= rect.bottom().snap()) return null;
    const surface = synchronizeEditorDom(self) catch return null;
    const target = (surface.elementFromPoint(event.x, event.y) catch null) orelse return null;
    const pane = editorGroupAtNode(self, target) orelse return null;
    if (event.kind != .wheel and pane.group != self.service.activeGroup()) return null;
    const y = pane.rect.y.snap();
    const chrome = pane.chromeHeight();
    if (event.y >= y and event.y < y + chrome) return null;
    const tab = pane.activeTab() orelse return null;

    var adjusted = event;
    adjusted.x -|= pane.rect.x.snap();
    adjusted.y -|= y + chrome;
    return .{ .tab = tab, .event = adjusted };
}

fn editorGroupAtNode(self: *Workbench, target: *ui.Node) ?*GroupPane {
    var current: ?*ui.Node = target;
    while (current) |node| : (current = node.parent) {
        if (!node.hasClass(@import("../vs/workbench/browser/workbenchCss.zig").editor_group.Class.editor_group_container)) continue;
        for (self.part.group_views.items) |pane| {
            if (pane.dom.?.group == node) return pane;
        }
    }
    return null;
}

pub fn handleWatermarkKey(self: *Workbench, event: *const ui.KeyEvent) bool {
    if (self.focus != .editor or self.quick_access.isOpen()) return false;
    const pane = self.activePane() orelse return false;
    if (!pane.isEmpty()) return false;
    const watermark = if (pane.watermark) |*view| view else return false;
    return watermark.handleKey(event);
}

pub fn pasteTerminal(self: *Workbench, content: []const u8) !void {
    const instance = self.focusedTerminal() orelse return;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(self.allocator);
    try self.terminal_input.paste(&instance.emulator, self.allocator, content, &out);
    if (out.items.len == 0) return;
    instance.writeInput(out.items);
    instance.scrollToBottom();
}

fn isCtrlChar(event: *const ui.KeyEvent, wanted: u21) bool {
    if (!event.mods.ctrl or event.mods.alt or event.mods.shift) return false;
    return switch (event.key) {
        .char => |ch| ch == wanted,
        else => false,
    };
}

fn sidebarSashAt(self: *const Workbench, x: usize, y: usize) bool {
    if (self.sidebar == null or y >= self.geometry().workbenchRows() or
        self.cols <= self.geometry().activityBarWidth() + self.geometry().sidebarMinimum()) return false;
    if (self.geometry().sidebarShown() and self.geometry().clampSidebarWidth(self.sidebar_part.maximum_width) == self.sidebar_part.minimum_width) return false;
    if (!self.geometry().sidebarShown() and self.layout.isZenModeActive()) return false;
    const rects = self.geometry().workbenchGridLayout();
    if (y < ui.cell.snap(rects.sidebar.y) or y >= ui.cell.snap(rects.sidebar.bottom())) return false;
    const on_editor_row = y >= ui.cell.snap(rects.editor.y) and y < ui.cell.snap(rects.editor.bottom());
    return rects.hitsSidebarSash(x, self.part.cell_borders or (self.part.glyphFrame() and on_editor_row));
}

fn panelSashAt(self: *const Workbench, x: usize, y: usize) bool {
    const frame = self.geometry().panelFrameRect();
    const sizes = self.geometry().panelPrimaryLimits();
    if (sizes.minimum == sizes.maximum) return false;
    const position = self.layout_api.getPanelPosition();
    if (position != .bottom) {
        if (position == .top) {
            if (!WorkbenchGrid.Rects.inColumn(frame, x)) return false;
            const bottom = frame.bottom().snap();
            return y == bottom -| 1 or ((self.part.cell_borders or self.part.glyphFrame()) and y == bottom);
        }
        if (y < frame.y.snap() or y >= frame.bottom().snap()) return false;
        const boundary = ui.cell.snap(if (position == .left) frame.floatRight() else frame.floatX());
        const edge = if (position == .left) boundary -| 1 else boundary;
        const adjacent = if (position == .left) boundary else boundary -| 1;
        if (x != edge and !((self.part.cell_borders or self.part.glyphFrame()) and x == adjacent)) return false;
        const title = self.geometry().panelRect();
        if (panel_part_mod.hitTitleAction(&self.panel_part, title, x, y) != null or panel_part_mod.hitTest(&self.panel_part, title, x, y) != null) return false;
        return true;
    }
    const top = frame.y.snap();
    if (x < frame.x.snap() or x >= frame.right().snap()) return false;
    if (top > 0 and y == top - 1) {
        const editor = self.part.viewport;
        return (self.part.cell_borders or self.part.glyphFrame()) and
            x >= ui.cell.snap(editor.x) and x < ui.cell.snap(editor.right());
    }
    if (y != top) return false;
    if (self.geometry().glyphPanelFrame(frame)) return true;

    // Native borders share their row with the title. Compact terminals
    // also use this row, so leave composite tabs and actions clickable.
    const title = self.geometry().panelRect();
    if (panel_part_mod.hitTitleAction(&self.panel_part, title, x, y) != null or panel_part_mod.hitTest(&self.panel_part, title, x, y) != null) return false;
    if (self.terminalPanelActive()) {
        if (self.terminal_service) |service| {
            const title_end = panel_part_mod.titleContentEnd(&self.panel_part, title);
            return self.terminal_tabbed_view.hitTest(service, title, title_end, panel_part_mod.titleActionsStart(&self.panel_part, title), x, y) == .none;
        }
    }
    return true;
}

pub fn workbenchSashAt(self: *const Workbench, x: usize, y: usize) ?WorkbenchGrid.Sash {
    if (sidebarSashAt(self, x, y)) return .sidebar;
    const list = &self.terminal_tabbed_view.tab_list;
    if (list.dragged_instance != null or list.dragging_sash or list.dragging_pane_sash != null) return null;
    return if (self.geometry().panelShown() and panelSashAt(self, x, y)) .panel else null;
}

pub fn workbenchSashPointer(self: *const Workbench, sash: WorkbenchGrid.Sash) ui.Pointer {
    if (sash == .panel) return sash_css.pointer(if (layout_service_mod.isHorizontal(self.layout_api.getPanelPosition())) .horizontal else .vertical);
    if (!self.geometry().sidebarShown() or self.geometry().sidebarWidth() == self.sidebar_part.minimum_width) return sash_css.pointer(if (self.layout_api.getSideBarPosition() == .left) .vertical_minimum else .vertical_maximum);
    if (self.geometry().sidebarWidth() == self.geometry().clampSidebarWidth(self.sidebar_part.maximum_width)) return sash_css.pointer(if (self.layout_api.getSideBarPosition() == .left) .vertical_maximum else .vertical_minimum);
    return sash_css.pointer(.vertical);
}

/// Grid.onDidSashReset first asks the adjacent view for its preferred size.
pub fn resetSidebarSash(self: *Workbench) !void {
    const id = self.sidebar_part.pane.active_id orelse "";
    var optimal: usize = 0;
    if (std.mem.eql(u8, id, "scm")) {
        optimal = layout_service_mod.widthInCells(400);
    } else if (self.activeSidebarViewContainer()) |container| {
        if (container.bodyRect("explorer")) |body| {
            optimal = self.sidebar.?.getOptimalWidth(ui.cell.snap(body.h)) + layout_service_mod.widthInCells(16);
        }
    }
    const available = self.cols -| self.geometry().activityBarWidth();
    const preferred = self.sidebar_part.preferredWidth(optimal) orelse (available / 2 -| self.geometry().sidebarFrameInset());
    try self.layout.setSize(.sidebar, self.geometry().clampSidebarWidth(preferred));
    self.layoutAll();
}

pub fn workbenchSashHighlighted(self: *const Workbench, sash: WorkbenchGrid.Sash) bool {
    if (self.layout.workbench_grid.activeSash() == sash) return true;
    const hovered = self.hovered_sash orelse return false;
    return hovered == .workbench and hovered.workbench == sash;
}

fn synchronizeEditorDom(self: *Workbench) !*ui.Window {
    const surface = self.ui_window;
    try surface.resize(self.cols, self.rows);
    surface.border_capabilities = self.part.cell_border_capabilities;
    const watermark = @import("../vs/workbench/browser/parts/editor/editorGroupWatermark.zig");
    const colors = watermark.Colors.fromTheme(self.theme_palette);
    const show_tips = self.part.count() == 1 and (if (self.configuration) |config| config.getBool(watermark.settings_key, true) else true);
    try self.part.layoutEditorArea(show_tips, colors, self.watermarkShortcuts());
    return surface;
}
