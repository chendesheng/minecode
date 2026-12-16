//! Terminal host for the workbench. Owns tty input bytes between reads,
//! dispatches file-descriptor readiness and updates the window document.
//! The UI library paints the document and presents the terminal output.
const SearchEditorInput = @import("../contrib/searchEditor/browser/searchEditorInput.zig").SearchEditorInput;
const std = @import("std");
const terminal_markdown_preview = @import("../../../extensions/markdown-language-features/src/preview/previewTerminal.zig");
const builtin = @import("builtin");
const ui = @import("ui");
const tui = ui.tty;
const terminal_input = @import("../contrib/terminal/browser/terminalInput.zig");
const time_compat = @import("../../base/common/timeCompat.zig");
const shell = @import("./terminalWorkbench.zig");
pub const TerminalWorkbench = shell.TerminalWorkbench;
pub const Workbench = TerminalWorkbench;
const GroupPane = shell.GroupPane;
const Tab = @import("../browser/parts/editor/editorPane.zig").Tab;
const terminal_service_mod = @import("../contrib/terminal/browser/terminalService.zig");
const terminal_panel = @import("../contrib/terminal/browser/terminalTabbedView.zig");
const layout_service_mod = @import("../services/layout/browser/layoutService.zig");
const WorkbenchGrid = @import("../browser/layout.zig").WorkbenchGrid;
const activity_bar_mod = @import("../browser/parts/activitybar/activitybarPart.zig");
const sidebar_part_mod = @import("../browser/parts/sidebar/sidebarPart.zig");
const panel_part_mod = @import("../browser/parts/panel/panelPart.zig");
const pane_composite_mod = @import("../browser/parts/paneCompositePart.zig");
const tab_bar = @import("../browser/parts/editor/multiEditorTabsControl.zig");
const editor_drop_target_mod = @import("../browser/parts/editor/editorDropTarget.zig");
const search_view_mod = @import("../contrib/search/browser/searchViewTerminal.zig");
const PROBLEMS_CONTAINER_ID = @import("../contrib/markers/common/markers.zig").Markers.MARKERS_CONTAINER_ID;
const BulkEditPane = @import("../contrib/bulkEdit/browser/preview/bulkEditPane.zig").BulkEditPane;
const TERMINAL_CONTAINER_ID = "terminal";
const DEBUG_PANEL_ID = @import("../contrib/debug/browser/debug.contribution.zig").DEBUG_PANEL_ID;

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
        self.workbench.ui_window.setPresentationScheduler(.{ .context = needs_render, .request = requestFrame });
    }

    fn requestFrame(context: *anyopaque) void {
        const needs_render: *bool = @ptrCast(@alignCast(context));
        needs_render.* = true;
    }

    pub fn deinit(self: *TerminalHostLoop) void {
        self.workbench.clipboard_service.native_io = null;
        self.workbench.clipboard_service.attachOutput(null);
        self.workbench.window_events.setWake(null);
        self.workbench.ui_window.setPresentationScheduler(null);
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

    pub fn renderFirst(self: *TerminalHostLoop) !void {
        // Use the same pane dispatch as later frames. A registered pane owns
        // its surface and has no mounted text view.
        if (self.workbench.activeTab()) |active| try active.refresh();
        try self.render();
    }
};

const ViewPaneContainer = @import("../browser/parts/views/viewPaneContainer.zig").ViewPaneContainer;
const sash_css = @import("../../base/browser/ui/sash/sash_css.zig");
/// Update the mounted parts. The window paints one document in DOM stacking order.
pub fn renderFrame(workbench: *Workbench, writer: *std.Io.Writer) !void {
    const ui_window = try synchronizeEditorDom(workbench);
    ui_window.setCellBorders(workbench.part.cell_borders);
    ui_window.setPointerShapes(workbench.pointer_shapes);
    _ = ui_window.setPointer(workbench.pointer);
    const main = workbench.layout.main_container.?;
    var style = main.style();
    style.background = if (workbench.theme_controller.theme_palette) |palette| palette.background else null;
    if (!std.meta.eql(style, main.style())) try main.setStyle(style);
    workbench.removeHostLabels();
    // The activity bar is a part of its own: it stays visible when the
    // side bar is hidden (default location) and moves into the side bar
    // title area for the top/bottom locations.
    if (workbench.geometry().workbenchGridLayout().activity_bar.floatW() > 0) {
        try activity_bar_mod.renderDom(
            &workbench.activity_bar_part,
            &workbench.activity_service,
            ui_window.document(),
            workbench.geometry().workbenchGridLayout().activity_bar,
            workbench.activeActivity(),
            workbench.focus == .sidebar,
            workbench.theme_controller.theme_palette,
        );
    }
    if (workbench.geometry().sidebarShown()) try renderSidebarContents(workbench);
    if (workbench.layout.isVisible(.editor)) try renderEditorGroups(workbench);
    if (workbench.geometry().panelShown()) try renderPanel(workbench);
    try renderPartDecorations(workbench);
    try workbench.titlebar_part.render(workbench.theme_controller.theme_palette);
    try renderOverlaysAndStatus(workbench);
    try ui_window.render(writer, .{
        .cursor = .{ .context = workbench, .resolve = resolveCursor },
        .images = &workbench.images,
        .menu = if (workbench.context_menu_service.current) |menu| menu.popup else null,
        .dialog = workbench.dialog_handler.current,
        .drag_image = workbench.panel_part.drag.dragImage(workbench.cols, workbench.rows, true),
    });
}

pub fn cursorCell(workbench: *Workbench) ?@import("../../editor/standalone/browser/terminalEditorView.zig").Cell {
    if (workbench.list_search_controller.tree_find.active) return treeFindCursor(workbench);
    if (workbench.list_search_controller.list_search.active) return listSearchCursor(workbench);
    if (workbench.problems_view) |*view| if (view.filter_editing) return markersFilterCursor(workbench);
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
        const cursor = @import("../contrib/terminal/browser/terminalRenderer.zig").cursorCell(&instance.emulator, service.group.paneRect(content, service.group.active)) orelse return null;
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

fn searchCursor(
    workbench: *Workbench,
    query: []const u8,
    start_col: usize,
) ?@import("../../editor/standalone/browser/terminalEditorView.zig").Cell {
    const title = sidebar_part_mod.layout(&workbench.sidebar_part, workbench.geometry().sidebarRect()).title;
    if (title.floatH() == 0) return null;
    const x = title.x.snap();
    const y = title.y.snap();
    const width = title.w.snap();
    var col = x + start_col;
    var offset: usize = 0;
    while (offset < query.len) {
        const decoded = ui.dom.decodeAt(query, offset);
        offset += decoded.len;
        col += ui.dom.defaultMeasureWidth(decoded.cp);
    }
    if (col >= x + width) return null;
    return .{ .row = y, .col = col };
}

/// Caret cell for the `/` title-row input.
fn listSearchCursor(workbench: *Workbench) ?@import("../../editor/standalone/browser/terminalEditorView.zig").Cell {
    const query = workbench.list_search_controller.list_search.query[0..workbench.list_search_controller.list_search.query_len];
    return searchCursor(workbench, query, 2);
}

/// Caret cell for the `Find: ` tree find input.
fn treeFindCursor(workbench: *Workbench) ?@import("../../editor/standalone/browser/terminalEditorView.zig").Cell {
    const query = workbench.list_search_controller.tree_find.query[0..workbench.list_search_controller.tree_find.query_len];
    return searchCursor(workbench, query, 7);
}

/// Caret cell for the Problems filter overlay at the top of panel content.
fn markersFilterCursor(workbench: *Workbench) ?@import("../../editor/standalone/browser/terminalEditorView.zig").Cell {
    const view = if (workbench.problems_view) |*value| value else return null;
    const content = panel_part_mod.contentRect(workbench.geometry().panelRect());
    const width = content.w.snap();
    if (width == 0) return null;
    var col = content.x.snap() + 9;
    var offset: usize = 0;
    while (offset < view.filter_text.len) {
        const decoded = ui.dom.decodeAt(view.filter_text, offset);
        offset += decoded.len;
        col += ui.dom.defaultMeasureWidth(decoded.cp);
    }
    if (col >= content.x.snap() + width) return null;
    return .{ .row = content.y.snap(), .col = col };
}

fn resolveCursor(context: *anyopaque) ?ui.screen.TextCursor {
    const workbench: *Workbench = @ptrCast(@alignCast(context));
    const cell = cursorCell(workbench) orelse return null;
    var caret = ui.screen.TextCursor{ .row = cell.row, .col = cell.col };
    if (workbench.list_search_controller.list_search.active or workbench.list_search_controller.tree_find.active or workbench.ui_window.textCursor() != null) return caret;
    if (workbench.problems_view) |*view| if (view.filter_editing) return caret;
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
    const query = self.list_search_controller.list_search.query[0..self.list_search_controller.list_search.query_len];
    const segments = [_]HostTextSegment{
        .{ .x = 1, .text = "/", .color = foreground },
        .{ .x = 2, .text = query, .color = foreground },
    };
    self.list_search_label = try createHostLabel(self, .sidebar, x, y, width, 1, background, &segments);
}

fn textCellWidth(text: []const u8) usize {
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        offset += decoded.len;
        width += ui.dom.defaultMeasureWidth(decoded.cp);
    }
    return width;
}

/// Paints the interactive tree find input on the side bar title row. The
/// query text is owned by `TreeFindInput`; the match count/current index and
/// filter mode come from the tree's find controller state.
fn renderTreeFind(self: *Workbench, sidebar_rect: ui.Rect) !void {
    const title = sidebar_part_mod.layout(&self.sidebar_part, sidebar_rect).title;
    if (title.floatH() == 0) return;
    const x = title.x.snap();
    const y = title.y.snap();
    const width = title.w.snap();
    if (width == 0) return;
    const widget = self.list_search_controller.tree_find.widget orelse return;
    const tree_find = widget.tree_find orelse return;
    const foreground = self.themeColor("input.foreground", .{ 204, 204, 204 });
    const background = self.themeColor("input.background", .{ 60, 60, 60 });
    const query = self.list_search_controller.tree_find.query[0..self.list_search_controller.tree_find.query_len];
    var status_buffer: [96]u8 = undefined;
    var status: []const u8 = "";
    if (query.len > 0) {
        const match_count = tree_find.get_match_count(tree_find.context);
        const current = tree_find.get_current_match(tree_find.context);
        const filter = tree_find.get_mode(tree_find.context) == .filter;
        if (match_count == 0) {
            status = if (filter) "  filter 0" else "  no results";
        } else if (current > 0) {
            status = std.fmt.bufPrint(&status_buffer, "  {d}/{d}{s}", .{ current, match_count, if (filter) " filter" else "" }) catch "";
        } else {
            status = std.fmt.bufPrint(&status_buffer, "  {d}{s}", .{ match_count, if (filter) " filter" else "" }) catch "";
        }
    }
    const status_x = 7 + textCellWidth(query) + 1;
    const segments = [_]HostTextSegment{
        .{ .x = 1, .text = "Find: ", .color = foreground },
        .{ .x = 7, .text = query, .color = foreground },
        .{ .x = status_x, .text = status, .color = .{ .r = 150, .g = 150, .b = 150 } },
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
        self.theme_controller.theme_palette,
        sidebarBadges(self, &badge_texts, &badges),
    );
    if (self.list_search_controller.tree_find.active) {
        try renderTreeFind(self, rect);
    } else if (self.list_search_controller.list_search.active) {
        try renderListSearch(self, rect);
    }
    const content = sidebar_part_mod.contentRect(&self.sidebar_part, rect);
    const parent = self.sidebar_part.pane.activeContainer() orelse return renderPlaceholder(self, .sidebar, content);
    const active_id = self.activity_bar_part.active_id orelse "";
    if (std.mem.eql(u8, active_id, "explorer")) {
        if (self.explorer_container) |container| {
            container.native_outline = self.part.cell_borders and self.part.cell_border_capabilities.has(.rect);
            container.always_show_header_actions = if (self.configuration) |config| config.getBool("workbench.view.alwaysShowHeaderActions", false) else false;
            try container.create(parent);
            try container.render(content, focused, self.theme_controller.theme_palette);
        } else if (self.sidebar) |sidebar| {
            try sidebar.mount(parent);
            try sidebar.render(content, focused, .{
                .show_header = false,
                .cell_borders = self.part.cell_borders,
            });
        } else {
            try renderPlaceholder(self, .sidebar, content);
        }
    } else if (std.mem.eql(u8, active_id, "search")) {
        if (self.search_window.view) |view| {
            try view.render(parent, content, .{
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
        try container.render(content, focused, self.theme_controller.theme_palette);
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
        try self.statusbar.main_part.render(self.geometry().statusBarRect(), .{
            .no_folder = self.workspace.getWorkbenchState() == .EMPTY,
            .part_focused = self.focus == .statusbar,
        });
    }
    if (self.part.modal.view) |view| {
        try self.part.modal.render(self.ui_window, self.theme_controller.theme_palette);
        try renderPane(self, view);
    }
    if (self.core.notification_controller) |controller| try controller.render(self.layout.main_container.?, self.theme_controller.theme_palette);
    if (self.scm.history) |graph| try graph.renderHover(self.layout.main_container.?, self.geometry().workbenchGridLayout().editor_column, self.layout_api.getSideBarPosition());
    if (self.layout.main_container) |container| try self.accessible_view.render(container);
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
        self.theme_controller.theme_palette,
        badge_slice,
        toolbar_width,
    );
    try self.layout.layoutSashes(toolbar_width);

    const panel_container = self.panel_part.pane.activeContainer() orelse return error.ViewNotMounted;
    const content = panel_part_mod.contentRect(rect);
    if (terminal_active) {
        if (self.terminal_service) |service| {
            try self.terminal_tabbed_view.render(panel_container, service, rect, panel_part_mod.titleContentEnd(&self.panel_part, rect), panel_part_mod.titleActionsStart(&self.panel_part, rect), self.theme_controller.theme_palette);
        } else {
            try renderPlaceholder(self, .panel, content);
        }
    } else if (std.mem.eql(u8, active_id, @import("../services/output/common/output.zig").OUTPUT_VIEW_ID)) {
        if (self.output_view) |*view| {
            try view.mount(panel_container);
            view.render(content, self.focus == .output, self.theme_controller.theme_palette);
        }
    } else if (std.mem.eql(u8, active_id, DEBUG_PANEL_ID)) {
        if (self.repl_view) |*view| {
            try view.mount(panel_container);
            view.render(content, self.focus == .repl, self.theme_controller.theme_palette);
        } else try renderPlaceholder(self, .panel, content);
    } else if (std.mem.eql(u8, active_id, BulkEditPane.ID)) {
        if (self.bulk_edit_preview) |*view| {
            try view.mount(panel_container);
            view.render(content, self.focus == .bulk_edit, self.theme_controller.theme_palette);
        } else try renderPlaceholder(self, .panel, content);
    } else if (std.mem.eql(u8, active_id, PROBLEMS_CONTAINER_ID)) {
        if (self.problems_view) |*view| {
            try view.mount(panel_container);
            try view.render(content, self.focus == .problems, .{ .show_header = false });
            if (view.filter_editing) try renderMarkersFilter(self, content);
        } else {
            try renderPlaceholder(self, .panel, content);
        }
    } else if (self.panel_part.getViewPaneContainer(active_id)) |container| {
        try container.create(panel_container);
        try container.render(content, self.focus == .panel, self.theme_controller.theme_palette);
    } else {
        try renderPlaceholder(self, .panel, content);
    }
}

fn renderMarkersFilter(self: *Workbench, content: ui.Rect) !void {
    const width = content.w.snap();
    if (width == 0) return;
    const view = if (self.problems_view) |*value| value else return;
    const foreground = self.themeColor("input.foreground", .{ 204, 204, 204 });
    const background = self.themeColor("input.background", .{ 60, 60, 60 });
    const query = view.filter_text;
    const suffix_x = 9 + textCellWidth(query) + 2;
    const segments = [_]HostTextSegment{
        .{ .x = 1, .text = "Filter: ", .color = foreground },
        .{ .x = 9, .text = query, .color = foreground },
        .{ .x = suffix_x, .text = "Esc clears", .color = .{ .r = 150, .g = 150, .b = 150 } },
    };
    self.markers_filter_label = try createHostLabel(
        self,
        .panel,
        content.x.snap(),
        content.y.snap(),
        width,
        1,
        background,
        &segments,
    );
}

fn renderSearchEditorQueries(self: *Workbench) !void {
    const palette = self.theme_controller.theme_palette;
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
        try query.renderForm(parent, pane.rect.x.snap() -| origin.x.snap(), pane.rect.y.snap() + pane.chromeHeight() -| origin.y.snap(), width, height);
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
    const hover = &self.tabs_input;
    try tab_bar.redraw(pane.tabStrip(), self.ui_window.document(), .{
        .input = &self.tabs_input,
        .configuration = self.configuration,
        .workspace = self.workspace.getWorkspace(),
        .theme_service = self.theme_controller.theme_service,
        .palette = self.theme_controller.theme_palette,
        .group_active = active_group,
        .hovered_tab = if (hover.hovered_pane == pane) hover.hovered_tab else null,
        .title_hovered = hover.hovered_pane == pane and hover.hovered_title,
        .toolbar_hovered = if (hover.hovered_pane == pane) hover.hovered_toolbar else null,
        .drop_index = if (self.editor_drop_target.drag_tab_drop) |drop| (if (drop.pane == pane) drop.index else null) else null,
        .cell_borders = self.part.cell_borders,
    });
    const chrome = pane.chromeHeight();
    if (chrome > height) return;
    if (chrome > pane.titleHeight()) {
        try self.breadcrumbs.drawDom(self.ui_window.document(), pane, ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(y + pane.titleHeight()), @floatFromInt(width), 1), active_group);
    }
    if (pane.activeTab()) |active| {
        try active.paint(x, y + chrome, width, height -| chrome);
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
    return sash_css.hoverStyle(if (workbench.theme_controller.theme_palette) |palette| palette.sashHoverBorder() else null);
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
    const hovered = w.part.sashes.hovered;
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
        if (w.activeSidebarViewContainer()) |container| if (container.drop_activity) |rect| try side.decorate(rect, ViewPaneContainer.dropDecoration(w.theme_controller.theme_palette));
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

/// Deliver window-level listeners before hit testing an unrelated part.
/// Mouse reporting can continue outside the terminal viewport.
pub fn handleCapturedMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    if (event.kind != .move and event.kind != .up and event.kind != .click and event.kind != .dblclick) return false;
    const window = self.ui_window;
    if (window.document().pointer_capture == null) return false;
    var mouse = event.*;
    if (mouse.kind != .move) mouse.kind = .up;
    _ = window.dispatchMouseAt(&mouse) catch return false;
    if (self.activeSidebarViewContainer()) |view| {
        if (view.dragging_header) self.pointer = .grabbing;
        if (view.sashPointer()) |pointer| self.pointer = pointer;
    }
    self.pointer = self.layout.workbench_grid.sashes.pointer() orelse self.part.sashes.pointer() orelse self.pointer;
    return true;
}

pub fn handleSashMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    if (self.editor_drop_target.editor_drag.source != null or self.quick_access.isOpen() or event.kind == .wheel) return false;
    if (handleCapturedMouse(self, event)) return true;
    const pane = self.activeSidebarViewContainer();
    if (pane) |view| view.sash_hovered = null;
    const node = (self.ui_window.elementFromPoint(event.x, event.y) catch null) orelse return false;
    var current: ?*ui.Node = node;
    while (current) |element| : (current = element.parent) {
        if (element.isElement() and element.hasClass(sash_css.Class.sash) and
            std.mem.eql(u8, element.getAttribute("role") orelse "", "separator")) break;
    } else return false;
    var mouse = event.*;
    _ = self.ui_window.dispatchMouseAt(&mouse) catch return false;
    if (!mouse.default_prevented) return false;
    if (event.kind == .move) {
        if (self.layout.workbench_grid.sashes.hovered == .panel) self.panel_part.setHovered(null);
        if (pane) |view| if (view.sash_hovered != null) self.clearSidebarViewHover();
    }
    self.pointer = self.layout.workbench_grid.sashes.pointer() orelse self.part.sashes.pointer() orelse
        (self.ui_window.pointerAt(event.x, event.y) catch null) orelse .default;
    return true;
}

pub fn handleModalEditorMouse(self: *Workbench, event: *const ui.MouseEvent) !bool {
    const commands = @import("../browser/parts/editor/editorCommands.zig");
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

    if (pane.tabs_visible and dispatchPartMouse(self, pane.tab_dom_root, event)) return true;
    if (event.kind == .move) self.clearTabHover();
    if (pane.breadcrumbsVisible() and event.y == breadcrumb_y) {
        if (event.kind == .down) self.service.activateGroup(pane.group);
        const control = self.breadcrumbs.getControl(pane) orelse return false;
        if (event.kind == .down and !(event.button == .left and control.hitEditorTypeAt(event.x))) {
            self.setFocus(.breadcrumbs);
            self.statusbar.main_part.clearFocus();
            if (self.search_window.view) |view| view.blur();
        }
        if (!dispatchPartMouse(self, control.dom_row, event)) return false;
        if (event.kind == .move and control.isHoveredItem(event.x)) self.pointer = .pointer;
        if (event.kind == .down) self.requestFrame();
        return true;
    }

    // A body press gives focus to an inactive group. Widgets in the
    // already-active group retain their own focus handling.
    if (event.kind == .down and pane.group != self.service.activeGroup()) pane.focus();
    return false;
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
    self.layout.workbench_grid.sashes.hovered = null;
    self.part.sashes.hovered = null;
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
    const in_panel = self.focus == .terminal and self.terminalPanelActive();
    if (in_panel and self.terminal_tabbed_view.tab_list.focused) return self.terminal_tabbed_view.dispatchKey(event);
    const instance = self.focusedTerminal() orelse return self.focus == .terminal and self.terminalPanelActive();
    if (in_panel) {
        _ = try self.ensureGlobalService();
        self.suppress_global_command = false;
        const handled = self.terminal_tabbed_view.dispatchKey(event);
        if (handled and !self.suppress_global_command) return true;
        self.suppress_global_command = false;
    } else if (try handleGlobalKey(self, event)) return true;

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
    if (self.terminal_service == null) return false;
    const left_press = event.kind == .down and event.button == .left;
    if (self.terminalPanelActive()) {
        if (self.terminal_tabbed_view.dispatchMouse(self.ui_window, event)) |handled| return handled;
    }
    const pane = self.part.viewAt(event.x, event.y) orelse return false;
    const tab = pane.activeTab() orelse return false;
    const instance = @import("../contrib/terminal/browser/terminalEditorInput.zig").TerminalEditorInput.instanceOf(tab.input) orelse return false;
    const chrome: f64 = @floatFromInt(pane.chromeHeight());
    const rect: ui.Rect = ui.Rect.fromFloats(pane.rect.floatX(), pane.rect.floatY() + chrome, pane.rect.floatW(), @max(0, pane.rect.floatH() - chrome));
    if (!terminal_panel.contains(rect, event.x, event.y)) return false;
    if (left_press) {
        self.service.activateGroup(pane.group);
        self.focusEditor();
    }
    return routeTerminalMouse(self, instance, rect, event);
}

pub fn terminalMouseHost(self: *Workbench) terminal_panel.TerminalTabbedView.MouseHost {
    return .{ .context = self, .pointer = &self.pointer, .actions = &self.terminal_action_services, .menus = self.context_menu_api, .sync_size = struct {
        fn resize(ctx: *anyopaque) void {
            const window: *Workbench = @ptrCast(@alignCast(ctx));
            window.syncTerminalSize();
        }
    }.resize, .report_mouse = struct {
        fn send(ctx: *anyopaque, index: usize, rect: ui.Rect, event: *const ui.MouseEvent) bool {
            const window: *Workbench = @ptrCast(@alignCast(ctx));
            const service = window.terminal_service orelse return false;
            return routeTerminalMouse(window, service.at(index) orelse return false, rect, event);
        }
    }.send };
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
    if (!std.mem.eql(u8, command, @import("./desktop.contribution.zig").quit_id)) return false;
    return service.dispatchWindow(event.*);
}

/// Workbench-global shortcuts through the abstract keybinding service.
/// Skipped while quick access owns the keyboard so Ctrl+P keeps cycling
/// the open picker.
pub fn handleGlobalKey(self: *Workbench, event: *const ui.KeyEvent) !bool {
    _ = try self.ensureContextKeys();
    if (self.quick_access.isOpen()) return false;
    self.suppress_global_command = false;
    const service = try self.ensureGlobalService();
    const handled = service.dispatchWindow(event.*);
    if (self.suppress_global_command) {
        self.suppress_global_command = false;
        return false;
    }
    return handled;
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
/// TUI-specific shortcut for the upstream `focusStatusBar` command.
pub fn handleStatusbarKey(self: *Workbench, event: *const ui.KeyEvent) !bool {
    if (self.focus != .statusbar) {
        const service = try self.ensureGlobalService();
        const id = service.softDispatch(event.*).commandId orelse return false;
        if (!std.mem.eql(u8, id, "workbench.action.focusStatusBar")) return false;
    }
    _ = try handleGlobalKey(self, event);
    return true;
}

pub fn handleSidebarKey(self: *Workbench, event: *const ui.KeyEvent) !bool {
    if (self.list_search_controller.tree_find.active and shell.handleTreeFindKey(self, event)) return true;
    if (self.list_search_controller.list_search.active and shell.handleListSearchKey(self, event)) return true;
    const service = try self.ensureGlobalService();
    const resolution = service.softDispatch(event.*);
    if (resolution.commandId) |id| {
        if (std.mem.eql(u8, id, "workbench.action.toggleSidebarVisibility") or
            std.mem.eql(u8, id, "workbench.action.findInFiles")) return handleGlobalKey(self, event);
    }
    if (self.focus != .sidebar or !self.geometry().sidebarShown()) return false;
    if (event.key == .escape and self.layout.isZenModeActive()) return false;
    if (try shell.maybeStartAutomaticListSearch(self, event, resolution.kind)) return true;
    const pane_handled = self.sidebar_part.pane.dispatchKey(event);
    if (!pane_handled and event.key == .escape) {
        self.layout_api.focusPart(.editor);
    }
    // Sticky-scroll focus transitions happen inside tree key handling without
    // a selection/focus notification; refresh their window context state.
    self.refreshListContextKeys();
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
    if (self.activeSidebarViewContainer()) |container| {
        _ = dispatchPartMouse(self, container.element, event);
        if (event.kind == .move) self.pointer = container.pointer;
    } else {
        _ = dispatchPartMouse(self, self.sidebar_part.pane.activeContainer(), event);
        if (event.kind == .move) if (self.search_window.view) |view| {
            self.pointer = view.pointerAt(event.x, event.y);
        };
    }
    return true;
}

/// The panel title and the active panel view's input. Terminal content is
/// left to `handleTerminalMouse` so the emulator keeps mouse reporting.
pub fn handlePanelMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    if (!self.geometry().panelShown()) return false;
    if (self.terminal_tabbed_view.capture != null and handleCapturedMouse(self, event)) return true;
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
        if (!self.panel_part.hasTitleControlAt(event.x, event.y) and self.terminalPanelActive() and handleTerminalMouse(self, event)) return true;
        return dispatchPartMouse(self, self.panel_part.base.title_area, event);
    }

    self.panel_part.setHovered(null);
    if (self.terminalPanelActive()) return false;
    if (event.kind == .down) self.layout_api.focusPart(.panel);
    return dispatchPartMouse(self, self.panel_part.pane.activeContainer(), event);
}

/// Route through the mounted composite, including its focused descendants.
pub fn handlePanelKey(self: *Workbench, event: *const ui.KeyEvent) !bool {
    if (!self.geometry().panelShown()) return false;
    if (event.key == .escape and self.panel_part.dragActive()) {
        self.panel_part.cancelDrag();
        return true;
    }
    switch (self.focus) {
        .bulk_edit, .output, .repl, .problems, .panel => {},
        else => return false,
    }
    if (self.problems_view) |*view| {
        if (view.filter_editing and try view.filterInputKey(event)) return true;
    }
    if (event.key == .escape and self.layout.isZenModeActive()) return false;
    _ = try self.ensureGlobalService();
    if (self.panel_part.pane.dispatchKey(event)) return true;
    if (event.key == .escape) {
        self.layout_api.focusPart(.editor);
        return true;
    }
    return self.focus == .problems;
}

pub fn handleSearchEditorKey(self: *Workbench, event: *ui.KeyEvent) bool {
    if (self.focus != .editor) return false;
    const tab = self.activeTab() orelse return false;
    const input = SearchEditorInput.fromBase(tab.input) orelse return false;
    return input.search_editor.dispatchKey(event);
}

pub fn handleSearchEditorMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    const pane = self.part.viewAt(event.x, event.y) orelse return false;
    const tab = pane.activeTab() orelse return false;
    const input = SearchEditorInput.fromBase(tab.input) orelse return false;
    const form = input.search_editor.form.element orelse return false;
    if (event.kind == .wheel or !form.contains(self.ui_window.elementFromPoint(event.x, event.y) catch null)) return false;
    if (event.kind == .down and event.button == .left) {
        self.service.activateGroup(pane.group);
        self.focusEditor();
    }
    return dispatchPartMouse(self, form, event);
}

pub fn handleBreadcrumbsKey(self: *Workbench, event: *const ui.KeyEvent) !bool {
    if (self.focus != .breadcrumbs) return false;
    const control = self.breadcrumbs.activeControl() orelse {
        self.focusEditor();
        return false;
    };
    return control.dispatchKey(event);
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

    if (!popup.dispatchKey(event)) {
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
    popup.dispatchMouse(event);
    if (!self.breadcrumbs.pickerVisible() and self.focus == .breadcrumbs) self.focusEditor();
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
        if (!node.hasClass(@import("../browser/workbenchCss.zig").editor_group.Class.editor_group_container)) continue;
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

/// Native terminal state for the POSIX job-control stop behind
/// `workbench.action.suspend`.
pub const SuspendHost = struct {
    terminal_session: *ui.TerminalSession,
    workbench: *Workbench,
    terminal_host: *TerminalHostLoop,
    needs_render: *bool,
};

/// Returns the terminal to the shell, stops the process with `SIGTSTP` and
/// rebuilds the interactive screen when `fg` resumes it.
pub fn suspendToBackground(context: *anyopaque) !void {
    const host: *SuspendHost = @ptrCast(@alignCast(context));
    if (builtin.os.tag == .windows) return;
    try host.workbench.ui_window.resetPointer(host.terminal_session.writer());
    if (try host.terminal_session.suspendAndResume()) |size| host.terminal_host.resize(size);
    // The terminal no longer holds the previous frame; present every cell.
    host.workbench.ui_window.invalidate();
    host.needs_render.* = true;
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

pub fn workbenchSashHighlighted(self: *const Workbench, sash: WorkbenchGrid.Sash) bool {
    if (self.layout.workbench_grid.activeSash() == sash) return true;
    return self.layout.workbench_grid.sashes.hovered == sash;
}

fn synchronizeEditorDom(self: *Workbench) !*ui.Window {
    const surface = self.ui_window;
    try surface.resize(self.cols, self.rows);
    surface.border_capabilities = self.part.cell_border_capabilities;
    const watermark = @import("../browser/parts/editor/editorGroupWatermark.zig");
    const colors = watermark.Colors.fromTheme(self.theme_controller.theme_palette);
    const show_tips = self.part.count() == 1 and (if (self.configuration) |config| config.getBool(watermark.settings_key, true) else true);
    try self.part.layoutEditorArea(show_tips, colors, self.watermarkShortcuts());
    return surface;
}
