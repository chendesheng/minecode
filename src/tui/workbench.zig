//! Terminal host for the workbench. Owns tty input bytes between reads,
//! dispatches file-descriptor readiness, composites the parts and overlays,
//! and writes completed frames.
const SearchEditorInput = @import("../vs/workbench/contrib/searchEditor/browser/searchEditorInput.zig").SearchEditorInput;
const std = @import("std");
const terminal_markdown_preview = @import("../vs/workbench/contrib/markdown/browser/markdownPreview.zig");
const builtin = @import("builtin");
const ui = @import("ui");
const tui = @import("tui.zig");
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

const WakeSignal = @import("wakeSignal.zig").Signal;

pub const TerminalHostLoop = struct {
    keyboard: std.Io.File,
    worker_wake: *WakeSignal,
    workbench: *Workbench,
    output: *std.Io.Writer,
    input_buffer: std.ArrayList(u8),
    awaiting_continuation: bool = false,
    failure: ?anyerror = null,
    watched: std.MultiArrayList(Watch) = .empty,

    const Watch = struct {
        descriptor: if (builtin.os.tag == .windows) void else std.posix.pollfd,
        source: union(enum) { input, worker_completion, terminal_output: usize, terminal_exit: usize, pty_host },
    };

    pub fn init(workbench: *Workbench, output: *std.Io.Writer, border_probe_bytes: ?[]const u8, image_probe_bytes: ?[]const u8) !TerminalHostLoop {
        var buffer = try std.ArrayList(u8).initCapacity(workbench.allocator, 4096);
        errdefer buffer.deinit(workbench.allocator);
        if (border_probe_bytes) |bytes| try buffer.appendSlice(workbench.allocator, bytes);
        if (image_probe_bytes) |bytes| try buffer.appendSlice(workbench.allocator, bytes);
        const wake = try workbench.allocator.create(WakeSignal);
        errdefer workbench.allocator.destroy(wake);
        wake.* = try WakeSignal.init();
        workbench.window_events.setWake(.{ .context = wake, .signal = WakeSignal.notify });
        workbench.clipboard_service.native_io = workbench.io;
        workbench.clipboard_service.attachOutput(output);
        return .{ .keyboard = .stdin(), .worker_wake = wake, .workbench = workbench, .output = output, .input_buffer = buffer };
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
        self.worker_wake.deinit();
        self.workbench.allocator.destroy(self.worker_wake);
        self.workbench.frame_scheduler = null;
        self.watched.deinit(self.workbench.allocator);
        self.input_buffer.deinit(self.workbench.allocator);
    }

    pub fn hasBufferedInput(self: *const TerminalHostLoop) bool {
        return self.input_buffer.items.len != 0 and !self.awaiting_continuation;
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
            // Including it made every turn call `poll` and block in
            // `readValue` waiting for a frame, freezing the window as soon as
            // the pty host started. Peek in `pumpPtyHost` instead, and keep a
            // short deadline while terminal work is outstanding so that
            // output is still picked up promptly.
            const effective = if (self.hostPollingRequired()) @min(timeout, pty_host_poll_timeout_ms) else timeout;
            const polled = try tui.pollConsole(self.keyboard.handle, null, self.worker_wake.handles, effective);
            result.input = polled.input;
            if (polled.worker) result.redraw = try workbench.window_events.dispatchChecked(time_compat.milliTimestamp(workbench.async_io));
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
        self.watched.len = 0;
        try self.watch(self.keyboard.handle, posix.POLL.IN, .input);
        try self.watch(self.worker_wake.handles[0], posix.POLL.IN, .worker_completion);
        if (workbench.terminal_service) |service| {
            if (service.options.pty_host) |host| if (host.fd()) |host_fd| try self.watch(host_fd, posix.POLL.IN, .pty_host);
            for (0..service.instanceCount()) |index| {
                const instance = service.instanceAt(index).?;
                if (instance.fd()) |fd| {
                    const events: i16 = if (instance.hasPendingWrite()) posix.POLL.IN | posix.POLL.OUT else posix.POLL.IN;
                    try self.watch(fd, events, .{ .terminal_output = instance.id });
                }
                if (instance.nativeExitFd()) |exit_fd| try self.watch(exit_fd, posix.POLL.IN, .{ .terminal_exit = instance.id });
            }
        }
        const descriptors = self.watched.items(.descriptor);
        if (try posix.poll(descriptors, timeout) == 0) return;
        for (descriptors, self.watched.items(.source)) |descriptor, source| {
            if (descriptor.revents == 0) continue;
            switch (source) {
                .input => result.input = true,
                .worker_completion => {
                    self.worker_wake.drain();
                    if (try workbench.window_events.dispatchChecked(time_compat.milliTimestamp(workbench.async_io))) result.redraw = true;
                },
                .terminal_output => |id| try workbench.window_events.dispatchEvent(terminalOutput, .{ self, id, descriptor.revents }),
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

    fn watch(self: *TerminalHostLoop, fd: std.posix.fd_t, events: i16, source: @FieldType(Watch, "source")) !void {
        try self.watched.append(self.workbench.allocator, .{
            .descriptor = .{ .fd = fd, .events = events, .revents = 0 },
            .source = source,
        });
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
        if (input_ready or self.input_buffer.items.len == 0) _ = try tui.readFd(w.allocator, w.io, self.keyboard.handle, &self.input_buffer);
        if (w.terminalAcceptsPaste()) {
            while (true) {
                switch (try terminal_input.takePaste(w.allocator, &self.input_buffer)) {
                    .taken => |bytes| {
                        errdefer w.allocator.free(bytes);
                        try w.window_events.dispatchEvent(paste, .{ self, bytes });
                    },
                    .incomplete => return .{ .items = .empty, .consumed = 0 },
                    .none => break,
                }
            }
        }
        return ui.input.decodeWithRemainder(w.allocator, self.input_buffer.items);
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
        const remaining = self.input_buffer.items[count..];
        std.mem.copyForwards(u8, self.input_buffer.items[0..remaining.len], remaining);
        self.input_buffer.shrinkRetainingCapacity(remaining.len);
        self.awaiting_continuation = remaining.len != 0;
    }

    pub fn render(self: *TerminalHostLoop) !void {
        try renderFrame(self.workbench, self.output);
        try syncCursor(self.workbench, self.output);
        try self.output.flush();
    }
};

const ViewPaneContainer = @import("../vs/workbench/browser/parts/views/viewPaneContainer.zig").ViewPaneContainer;
const LayoutNode = @import("../vs/base/browser/ui/grid/grid.zig").Node(*shell.GroupPane);
const sash_css = @import("../vs/base/browser/ui/sash/sash_css.zig");
const frame_border_width: u8 = 32;
const divider_width: u8 = 16;
const sash_highlight_width: u8 = 64;

/// Composite the registered parts in terminal paint order, then present the
/// resulting frame. The benchmark and host integration tests use this path.
pub fn renderFrame(workbench: *Workbench, writer: *std.Io.Writer) !void {
    if (workbench.pointer_shapes) try workbench.pointer_state.update(writer, workbench.pointer);
    const ui_window = try synchronizeEditorDom(workbench);
    if (workbench.quick_access.isOpen()) {
        const widget = workbench.quick_access.widget;
        widget.caps = if (workbench.part.cell_borders) workbench.part.cell_border_capabilities else .{};
        widget.open_to_bottom = workbench.preferredSideBySideDirection() == .DOWN;
        if (workbench.layout.main_container) |container| try workbench.quick_access.render(container);
    }
    workbench.removeHostLabels();
    workbench.frame.begin();
    if (workbench.theme_palette) |palette| {
        workbench.frame.next.fillRect(
            0,
            0,
            @floatFromInt(workbench.cols),
            @floatFromInt(workbench.rows),
            .{ .bg = ui.cell.packColor(palette.background) },
        );
    }
    paintActivityBar(workbench);
    if (workbench.layout.getContainer(.activitybar)) |activitybar| try ui_window.paintElementInto(activitybar, &workbench.frame.next);
    if (workbench.geometry().sidebarShown()) {
        try paintSidebarContents(workbench);
        renderSidebarFrame(workbench);
        if (workbench.activeSidebarViewContainer()) |container| {
            if (container.drop_activity) |drop_rect| {
                ViewPaneContainer.paintDropOverlay(&workbench.frame.next, drop_rect, workbench.theme_palette);
            }
        }
    }
    if (workbench.layout.isVisible(.editor)) {
        renderCenteredLayoutMargins(workbench);
        try paintEditorGroups(workbench, ui_window);
        renderEditorFrame(workbench);
        if (workbench.part.maximized_group == null) renderDividers(workbench, workbench.part.root);
    }
    if (workbench.geometry().panelShown()) {
        try renderPanel(workbench);
        renderPanelFrame(workbench);
    }
    if (!workbench.geometry().sidebarShown() and workbenchSashHighlighted(workbench, .sidebar)) {
        const rects = workbench.geometry().workbenchGridLayout();
        const side = rects.sidebar;
        const x = rects.sidebarSashCell();
        if (x < workbench.cols) for (ui.cell.snap(side.y)..ui.cell.snap(side.bottom())) |y| {
            paintSashBackground(&workbench.frame.next, x, y, ui.cell.packColor(sashHoverStyle(workbench).background.?));
        };
    }
    workbench.titlebar_part.paint(&workbench.frame.next, workbench.theme_palette);
    try paintOverlaysAndStatus(workbench);
    // Native drag images and select popups are siblings of the workbench.
    // Their cells cover native pane output as well as the workbench DOM.
    try ui_window.ensureLayout();
    if (ui_window.document().root) |viewport| {
        var children = ui.dom.children(viewport);
        while (children.next()) |child| {
            if (child != workbench.layout.main_container)
                try ui_window.paintElementInto(child, &workbench.frame.next);
        }
    }
    // The composite-tab drag image is a terminal cell image like the editor
    // tab ghost; it follows the pointer above all workbench surfaces.
    try workbench.panel_part.paintDragImage(&workbench.frame.next);
    // Image uploads/placements must reach the terminal before the frame
    // body, in the same synchronized update, so a frame never shows
    // placeholder cells without their image data.
    const image_output = workbench.images.hasPending();
    if (image_output) try writer.writeAll("\x1b[?2026h");
    try workbench.images.flush(writer);
    try ui_window.present(writer, .{ .synchronized = !image_output });
    if (image_output) try writer.writeAll("\x1b[?2026l");
}

pub fn cursorCell(workbench: *Workbench) ?@import("editorView.zig").Cell {
    if (workbench.list_search.active) return listSearchCursor(workbench);
    if (workbench.core.notification_controller) |controller| if (controller.focusedItem() != null or (controller.center.is_visible and controller.center_focus)) return null;
    if (workbench.isDialogOpen() or workbench.context_menu_service.current != null) return null;
    if (workbench.breadcrumbs.pickerVisible()) return null;
    if (workbench.accessible_view.visible() and !workbench.quick_access.isOpen()) return workbench.accessible_view.cursorCell();
    if (workbench.frame.prev.text_cursor) |caret| return .{ .row = caret.row, .col = caret.col };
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
fn listSearchCursor(workbench: *Workbench) ?@import("editorView.zig").Cell {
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

fn syncCursor(workbench: *Workbench, out: *std.Io.Writer) !void {
    if (cursorCell(workbench)) |cell| {
        if (workbench.list_search.active or workbench.frame.prev.text_cursor != null) {
            const bar = ui.screen.TextCursor{ .row = cell.row, .col = cell.col };
            return bar.show(out);
        }
        var shape: ui.screen.CursorShape = .block;
        var blinking = true;
        if (workbench.focus == .editor) {
            if (workbench.activePane()) |pane| {
                if (pane.activeTab()) |tab| {
                    // The cursor style is null when the caret is hidden (blur,
                    // `cursorBlinking: hidden` or an off-screen caret).
                    // Multi-diff tabs keep an unmounted placeholder view.
                    // Read the style from the same pane that owns the cell.
                    const view = if (tab.activeDiffWidget()) |diff| diff.focusedView() else tab.view;
                    const style = view.cursorStyle() orelse {
                        try ui.screen.hideCursor(out);
                        return;
                    };
                    shape = style.shape;
                    blinking = style.blinking;
                }
            }
        }
        try ui.screen.moveCursor(out, cell.row + 1, cell.col + 1);
        try ui.screen.setCursorStyle(out, shape, blinking);
        try ui.screen.showCursor(out);
    } else {
        try ui.screen.hideCursor(out);
    }
}

fn paintActivityBar(self: *Workbench) void {
    // The activity bar is a part of its own: it stays visible when the
    // side bar is hidden (default location) and moves into the side bar
    // title area for the top/bottom locations.
    if (self.geometry().workbenchGridLayout().activity_bar.floatW() > 0) {
        activity_bar_mod.renderDom(
            &self.activity_bar_part,
            &self.activity_service,
            self.ui_window.document(),
            self.geometry().workbenchGridLayout().activity_bar,
            self.activeActivity(),
            self.focus == .sidebar,
            self.theme_palette,
        ) catch |err| std.log.scoped(.workbench).err("activity bar render failed: {s}", .{@errorName(err)});
    }
}

/// Paints the `/` type-navigation query over the side bar title row, keeping
/// the input on top of the section header as requested.
fn paintListSearch(self: *Workbench, sidebar_rect: ui.Rect) !void {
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
    self.list_search_label = try paintHostLabel(self, .sidebar, x, y, width, 1, background, &segments);
}

const HostTextSegment = struct { x: usize, text: []const u8, color: ui.Color };

/// Mount the visible native label in the part that owns its rectangle.
fn paintHostLabel(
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
    try self.ui_window.paintElementInto(root, &self.frame.next);
    return root.retain();
}

/// Draws UTF-8 text and returns the next cell column.
fn paintText(grid: *ui.CellGrid, start: usize, row: usize, max: usize, text: []const u8, style: ui.cell.PaintStyle) usize {
    var col = start;
    var offset: usize = 0;
    while (offset < text.len and col < max) {
        const decoded = ui.dom.decodeAt(text, offset);
        offset += decoded.len;
        const width = ui.dom.defaultMeasureWidth(decoded.cp);
        if (col + width > max) break;
        grid.putCodepoint(col, row, decoded.cp, width, style);
        col += width;
    }
    return col;
}

fn paintSidebarContents(self: *Workbench) !void {
    const focused = self.focus == .sidebar;
    const rect = self.geometry().sidebarRect();

    // The side bar part paints its own title chrome and background;
    // the active view pane container renders into the content area
    // below the title, like upstream.
    var badge_texts: [8][24]u8 = undefined;
    var badges: [8]pane_composite_mod.Badge = undefined;
    try sidebar_part_mod.render(
        &self.sidebar_part,
        &self.frame.next,
        rect,
        self.theme_palette,
        sidebarBadges(self, &badge_texts, &badges),
    );
    if (self.list_search.active) try paintListSearch(self, rect);
    const content = sidebar_part_mod.contentRect(&self.sidebar_part, rect);
    const active_id = self.activity_bar_part.active_id orelse "";
    if (std.mem.eql(u8, active_id, "explorer")) {
        if (self.explorer_container) |container| {
            container.native_outline = self.part.cell_borders and self.part.cell_border_capabilities.has(.rect);
            container.always_show_header_actions = if (self.configuration) |config| config.getBool("workbench.view.alwaysShowHeaderActions", false) else false;
            if (self.layout.getContainer(.sidebar)) |parent| try container.create(parent);
            try container.render(&self.frame.next, content, focused, self.theme_palette);
        } else if (self.sidebar) |sidebar| {
            try sidebar.mount(self.layout.getContainer(.sidebar).?);
            try sidebar.render(&self.frame.next, content, focused, .{
                .show_header = false,
                .cell_borders = self.part.cell_borders,
            });
        } else {
            try renderPlaceholder(self, .sidebar, content);
        }
    } else if (std.mem.eql(u8, active_id, "search")) {
        if (self.search_window.view) |view| {
            const parent = self.layout.getContainer(.sidebar) orelse return;
            try view.render(parent, &self.frame.next, content, .{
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
        if (self.layout.getContainer(.sidebar)) |parent| try container.create(parent);
        try container.render(&self.frame.next, content, focused, self.theme_palette);
    } else {
        try renderPlaceholder(self, .sidebar, content);
    }
}

fn paintEditorGroups(self: *Workbench, ui_window: *ui.Window) !void {
    if (self.part.maximized_group) |expanded| {
        try renderPane(self, expanded);
    } else {
        for (self.part.group_views.items) |pane| {
            if (pane == self.part.modal.view) continue;
            try renderPane(self, pane);
        }
    }
    if (self.layout.getContainer(.editor)) |editor| try ui_window.paintElementInto(editor, &self.frame.next);
    try renderSearchEditorQueries(self);
}

fn paintOverlaysAndStatus(self: *Workbench) !void {
    if (self.geometry().statusBarVisible()) {
        try self.statusbar.main_part.render(&self.frame.next, self.geometry().statusBarRect(), .{
            .no_folder = self.workspace.getWorkbenchState() == .EMPTY,
            .part_focused = self.focus == .statusbar,
        });
    }
    if (self.part.modal.view) |view| {
        try self.part.modal.paint(self.ui_window, &self.frame.next, self.theme_palette);
        try renderPane(self, view);
        try self.ui_window.paintElementInto(view.dom.?.split_view, &self.frame.next);
    }
    if (self.core.notification_controller) |controller| try controller.render(self.layout.main_container.?, &self.frame.next, self.theme_palette);
    if (self.scm.history) |graph| try graph.renderHover(self.layout.main_container.?, &self.frame.next, self.geometry().workbenchGridLayout().editor_column, self.layout_api.getSideBarPosition(), self.part.cell_borders, self.part.cell_border_capabilities);
    if (self.layout.main_container) |container| try self.accessible_view.render(container, &self.frame.next);
    if (self.quick_access.isOpen()) {
        const widget = self.quick_access.widget;
        if (widget.controller.container) |container| {
            try self.ui_window.paintElementInto(container, &self.frame.next);
            widget.paintProgressFallback(&self.frame.next, widget.layout);
        }
    }
    if (self.context_view_service.delegate) |delegate| {
        const view = self.context_view_service.element.?;
        try delegate.render(delegate.context, view);
        try self.ui_window.paintElementInto(view, &self.frame.next);
    }
    // Upstream context menus and confirm dialogs are native OS surfaces, not
    // DOM; the terminal keeps them as host-composited cell widgets.
    if (self.context_menu_service.current) |menu| menu.popup.?.renderWithBorderCapabilities(&self.frame.next, self.part.cell_border_capabilities);
    if (self.dialog_handler.current) |dialog| dialog.renderWithBorderCapabilities(&self.frame.next, self.part.cell_border_capabilities);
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
        &self.frame.next,
        rect,
        focused,
        self.theme_palette,
        badge_slice,
        toolbar_width,
    );

    const content = panel_part_mod.contentRect(rect);
    if (terminal_active) {
        if (self.terminal_service) |service| {
            try self.terminal_tabbed_view.render(self.layout.getContainer(.panel).?, &self.frame.next, service, rect, panel_part_mod.titleContentEnd(&self.panel_part, rect), panel_part_mod.titleActionsStart(&self.panel_part, rect), self.theme_palette);
        } else {
            try renderPlaceholder(self, .panel, content);
        }
    } else if (std.mem.eql(u8, active_id, @import("../vs/workbench/services/output/common/output.zig").OUTPUT_VIEW_ID)) {
        if (self.output_view) |*view| {
            try view.body.mount(self.layout.getContainer(.panel).?);
            view.render(&self.frame.next, content, self.focus == .output, self.theme_palette);
        }
    } else if (std.mem.eql(u8, active_id, DEBUG_PANEL_ID)) {
        if (self.repl_view) |*view| {
            try view.body.mount(self.layout.getContainer(.panel).?);
            view.render(&self.frame.next, content, self.focus == .repl, self.theme_palette);
        } else try renderPlaceholder(self, .panel, content);
    } else if (std.mem.eql(u8, active_id, BulkEditPane.ID)) {
        if (self.bulk_edit_preview) |*view| {
            try view.body.mount(self.layout.getContainer(.panel).?);
            view.render(&self.frame.next, content, self.focus == .bulk_edit, self.theme_palette);
        } else try renderPlaceholder(self, .panel, content);
    } else if (std.mem.eql(u8, active_id, PROBLEMS_CONTAINER_ID)) {
        if (self.problems_view) |*view| {
            try view.body.mount(self.layout.getContainer(.panel).?);
            try view.render(&self.frame.next, content, self.focus == .problems, .{ .show_header = false });
        } else {
            try renderPlaceholder(self, .panel, content);
        }
    } else if (self.panel_part.getViewPaneContainer(active_id)) |container| {
        if (self.layout.getContainer(.panel)) |parent| try container.create(parent);
        try container.render(&self.frame.next, content, self.focus == .panel, self.theme_palette);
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
        try parent.ownerDocument().defaultView().?.paintElementInto(query.form.element.?, &self.frame.next);
    }
}

fn renderPane(self: *Workbench, pane: *shell.GroupPane) !void {
    const x = pane.rect.x.snap();
    const y = pane.rect.y.snap();
    const width = pane.rect.w.snap();
    const height = pane.rect.h.snap();
    if (width == 0 or height == 0) return;
    // The tab strip draws its active/drop borders through the cell-border
    // protocol; the surface must paint borders the same way the frame grid did.
    self.ui_window.setCellBorders(self.part.cell_borders);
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
        try active.paint(self.frame, x, y + chrome, width, height -| chrome);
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
    const node = try paintHostLabel(self, part, x, y, width, height, background, &segments);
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

fn drawPlainText(grid: *ui.CellGrid, x: usize, y: usize, max_width: usize, text: []const u8, paint: ui.cell.PaintStyle) void {
    var col = x;
    var offset: usize = 0;
    while (offset < text.len and col < x + max_width) {
        const decoded = ui.dom.decodeAt(text, offset);
        const width = ui.dom.defaultMeasureWidth(decoded.cp);
        if (col + width > x + max_width) break;
        grid.putCodepoint(col, y, decoded.cp, width, paint);
        col += width;
        offset += decoded.len;
    }
}

fn renderCenteredLayoutMargins(workbench: *Workbench) void {
    if (!workbench.layout.isMainEditorCenteredEffective()) return;
    const area = workbench.geometry().workbenchGridLayout().editor;
    const centered = workbench.layout.centeredEditorRect(area);
    if (centered.floatX() <= area.floatX() and centered.floatW() >= area.floatW()) return;
    const editor_background = workbench.themeColor("editor.background", .{ 30, 30, 33 });
    const background = if (workbench.theme_palette) |palette|
        palette.colorOr("editorPane.background", editor_background)
    else
        editor_background;
    const style = ui.cell.PaintStyle{ .bg = ui.cell.packColor(background) };
    const centered_left = centered.x.snap();
    const area_left = area.x.snap();
    const area_width = area.w.snap();
    const centered_width = centered.w.snap();
    if (centered_left > area_left) {
        workbench.frame.next.fillRect(
            @floatFromInt(area_left),
            area.floatY(),
            @floatFromInt(centered_left - area_left),
            area.floatH(),
            style,
        );
    }
    const right_start = centered_left + centered_width;
    const area_right = area_left + area_width;
    if (area_right > right_start) {
        workbench.frame.next.fillRect(
            @floatFromInt(right_start),
            area.floatY(),
            @floatFromInt(area_right - right_start),
            area.floatH(),
            style,
        );
    }
}

fn renderDividers(workbench: *Workbench, node: *LayoutNode) void {
    switch (node.kind) {
        .leaf => {},
        .split => |split| {
            renderSash(workbench, node);
            renderDividers(workbench, split.first);
            renderDividers(workbench, split.second);
        },
    }
}

/// Paints the sash.css hover or active highlight across one cell.
fn renderSash(workbench: *Workbench, node: *LayoutNode) void {
    const split = node.kind.split;
    const cell_borders = workbench.part.cell_borders;
    if (!cell_borders and workbench.part.gap(split.direction, node.rect) == 0) return;
    const active = workbench.part.active_sash == node;
    const hovered = if (workbench.hovered_sash) |sash| sash == .editor and sash.editor == node else false;
    const highlighted = active or hovered;
    const color = if (highlighted) sashHoverStyle(workbench).background.? else workbench.themeColor("editorGroup.border", .{ 70, 70, 70 });
    const editor_bg = ui.cell.packColor(workbench.themeColor("editor.background", .{ 30, 30, 33 }));
    const sash_color = ui.cell.packColor(color);
    const style: ui.cell.PaintStyle = .{
        .fg = if (highlighted) editor_bg else sash_color,
        .bg = if (highlighted) sash_color else editor_bg,
    };
    const stroke: ui.cell_border.Stroke = .{
        .width = if (highlighted) sash_highlight_width else divider_width,
        .color = .{ .rgb = color },
        .layer = if (highlighted) .above_text else .below_text,
        .priority = if (highlighted) 3 else 0,
    };
    const edge = ui.cell_border.Segment;
    const cells = &workbench.frame.next;
    const left = node.rect.x.snap();
    const right = node.rect.right().snap();
    const top = node.rect.y.snap();
    const bottom = node.rect.bottom().snap();
    switch (split.direction) {
        .horizontal => {
            const x = split.first.rect.right().snap();
            if (x <= left or x >= right or top == bottom) return;
            for (top..bottom) |y| {
                if (cell_borders) {
                    cells.addBorder(x - 1, y, edge.right, stroke);
                    cells.addBorder(x, y, edge.left, stroke);
                    if (highlighted) paintSashBackground(cells, x - 1, y, sash_color);
                } else {
                    cells.putCodepoint(x, y, '│', 1, style);
                }
            }
            if (!cell_borders) {
                if (top > 0) joinGlyphSash(workbench, x, top - 1, .down);
                joinGlyphSash(workbench, x, bottom, .up);
            }
        },
        .vertical => {
            const y = split.first.rect.bottom().snap();
            if (y <= top or y >= bottom or left == right) return;
            for (left..right) |x| {
                if (cell_borders) {
                    cells.addBorder(x, y - 1, edge.bottom, stroke);
                    cells.addBorder(x, y, edge.top, stroke);
                    if (highlighted) paintSashBackground(cells, x, y - 1, sash_color);
                } else {
                    cells.putCodepoint(x, y, '─', 1, style);
                }
            }
            if (!cell_borders) {
                if (left > 0) joinGlyphSash(workbench, left - 1, y, .right);
                joinGlyphSash(workbench, right, y, .left);
            }
        },
    }
}

/// The outer frame and parent sash are painted before their children.
/// Add a stem at each end of a glyph sash that meets one of those lines.
fn joinGlyphSash(workbench: *Workbench, x: usize, y: usize, stem: enum { up, right, down, left }) void {
    const cells = &workbench.frame.next;
    if (x >= cells.cols or y >= workbench.part.viewport.bottom().snap()) return;
    if (x < workbench.part.viewport.x.snap()) return;
    const at = cells.index(x, y);
    const junction: u32 = switch (cells.cluster[at]) {
        '─' => switch (stem) {
            .up => '┴',
            .down => '┬',
            else => return,
        },
        '│' => switch (stem) {
            .left => '┤',
            .right => '├',
            else => return,
        },
        '┬' => if (stem == .up) '┼' else return,
        '┴' => if (stem == .down) '┼' else return,
        '├' => if (stem == .left) '┼' else return,
        '┤' => if (stem == .right) '┼' else return,
        else => return,
    };
    // In a compact grid a zero-width split may have editor text here.
    if (workbench.part.viewAt(x, y) != null) return;
    cells.cluster[at] = junction;
}

fn paintSashBackground(cells: *ui.CellGrid, x: usize, y: usize, color: u32) void {
    const at = cells.index(x, y);
    cells.bg[at] = color;
    // ANSI output writes a wide glyph with one style for both cells.
    if (x + 1 < cells.cols and cells.widthAt(x, y) == 2) {
        cells.bg[at + 1] = color;
    } else if (x > 0 and cells.widthAt(x - 1, y) == 2) {
        cells.bg[at - 1] = color;
    }
}

fn sashHoverStyle(workbench: *const Workbench) ui.HoverStyle {
    return sash_css.hoverStyle(if (workbench.theme_palette) |palette| palette.sashHoverBorder() else null);
}

fn renderSidebarFrame(workbench: *Workbench) void {
    const rects = workbench.geometry().workbenchGridLayout();
    const rect = rects.sidebar;
    const color = workbench.themeColor("sideBar.border", .{ 70, 70, 70 });
    const cells = &workbench.frame.next;
    const edge = rects.sidebarSashCell();
    const start = rect.y.snap();
    const end = rect.bottom().snap();
    const highlighted = workbenchSashHighlighted(workbench, .sidebar);
    const sash_color = if (highlighted) sashHoverStyle(workbench).background.? else color;
    const sash_bg = ui.cell.packColor(sash_color);
    if (workbench.part.cell_borders) {
        paintPaneCompositeCellFrame(workbench, rect, color);
        if (highlighted) {
            for (start..end) |row| {
                cells.addBorder(edge, row, if (rects.sidebar_position == .left) ui.cell_border.Segment.right else ui.cell_border.Segment.left, .{
                    .width = sash_highlight_width,
                    .color = .{ .rgb = sash_color },
                    .placement = .inside,
                    .layer = .above_text,
                    .priority = 3,
                });
                paintSashBackground(cells, edge, row, sash_bg);
            }
        }
        return;
    }

    const paint: ui.cell.PaintStyle = .{
        .fg = ui.cell.packColor(color),
        .bg = ui.cell.packColor(workbench.themeColor("sideBar.background", .{ 30, 30, 33 })),
    };
    const sash_paint: ui.cell.PaintStyle = if (highlighted) .{ .fg = paint.bg, .bg = sash_bg } else paint;
    if (workbench.geometry().glyphSidebarFrame()) {
        cells.paintRoundedFrame(rect, paint);
        if (highlighted) {
            for (start..end) |row| {
                const at = cells.index(edge, row);
                cells.fg[at] = sash_paint.fg;
                cells.bg[at] = sash_paint.bg;
            }
        }
    } else {
        for (start..end) |row| cells.putCodepoint(edge, row, '│', 1, sash_paint);
    }
}

fn renderPanelFrame(workbench: *Workbench) void {
    const rect = workbench.geometry().workbenchGridLayout().panel;
    const color = workbench.themeColor("panel.border", .{ 70, 70, 70 });
    if (workbench.part.cell_borders) {
        if (rect.floatW() >= 2 and rect.floatH() >= 2) paintPaneCompositeCellFrame(workbench, rect, color);
    } else if (workbench.geometry().glyphPanelFrame(rect)) {
        workbench.frame.next.paintRoundedFrame(rect, .{
            .fg = ui.cell.packColor(color),
            .bg = ui.cell.packColor(workbench.themeColor("panel.background", .{ 30, 30, 33 })),
        });
    }

    if (!workbenchSashHighlighted(workbench, .panel)) return;
    const sash_color = sashHoverStyle(workbench).background.?;
    const background = ui.cell.packColor(sash_color);
    const panel_background = ui.cell.packColor(workbench.themeColor("panel.background", .{ 30, 30, 33 }));
    const cells = &workbench.frame.next;
    const position = workbench.layout_api.getPanelPosition();
    const horizontal = layout_service_mod.isHorizontal(position);
    const edge = switch (position) {
        .bottom => rect.y.snap(),
        .top => rect.bottom().snap() -| 1,
        .right => rect.x.snap(),
        .left => rect.right().snap() -| 1,
    };
    const segment: u12 = switch (position) {
        .bottom => ui.cell_border.Segment.top,
        .top => ui.cell_border.Segment.bottom,
        .right => ui.cell_border.Segment.left,
        .left => ui.cell_border.Segment.right,
    };
    const start = ui.cell.snap(if (horizontal) rect.floatX() else rect.floatY());
    const end = ui.cell.snap(if (horizontal) rect.floatRight() else rect.floatBottom());
    const glyphs = workbench.geometry().glyphPanelFrame(rect);
    for (start..end) |along| {
        const x = if (horizontal) along else edge;
        const y = if (horizontal) edge else along;
        if (workbench.part.cell_borders) {
            cells.addBorder(x, y, segment, .{
                .width = sash_highlight_width,
                .color = .{ .rgb = sash_color },
                .placement = .inside,
                .layer = .above_text,
                .priority = 3,
            });
        } else if (glyphs) {
            cells.fg[cells.index(x, y)] = panel_background;
        }
        paintSashBackground(cells, x, y, background);
    }
}

fn paintPaneCompositeCellFrame(workbench: *Workbench, rect: ui.Rect, color: ui.Color) void {
    paintCellFrame(workbench, rect, .{
        .width = if (workbench.part.cell_border_capabilities.has(.round)) 16 else frame_border_width,
        .color = .{ .rgb = color },
        .placement = .inside,
    });
}

fn renderEditorFrame(workbench: *Workbench) void {
    const color = workbench.themeColor("editorGroup.border", .{ 70, 70, 70 });
    const rect = workbench.part.viewport;
    if (!workbench.part.cell_borders) {
        if (!workbench.part.glyphFrame()) return;
        workbench.frame.next.paintRoundedFrame(rect, .{
            .fg = ui.cell.packColor(color),
            .bg = ui.cell.packColor(workbench.themeColor("editor.background", .{ 30, 30, 33 })),
        });
        return;
    }
    const rounded = workbench.part.cell_border_capabilities.has(.round);
    paintCellFrame(workbench, rect, .{
        .width = if (rounded) 16 else frame_border_width,
        .color = .{ .rgb = color },
        .placement = if (rounded) .inside else .centered,
    });
}

fn paintCellFrame(workbench: *Workbench, rect: ui.Rect, stroke: ui.cell_border.Stroke) void {
    const x0 = rect.x.snap();
    const y0 = rect.y.snap();
    const x1 = rect.right().snap();
    const y1 = rect.bottom().snap();
    if (x1 <= x0 or y1 <= y0) return;

    var col = x0;
    while (col < x1) : (col += 1) {
        workbench.frame.next.addBorder(col, y0, ui.cell_border.Segment.top, stroke);
        workbench.frame.next.addBorder(col, y1 - 1, ui.cell_border.Segment.bottom, stroke);
    }
    var row = y0;
    while (row < y1) : (row += 1) {
        workbench.frame.next.addBorder(x0, row, ui.cell_border.Segment.left, stroke);
        workbench.frame.next.addBorder(x1 - 1, row, ui.cell_border.Segment.right, stroke);
    }

    if (!workbench.part.cell_border_capabilities.has(.round)) return;
    const joint = ui.cell_border.Joint;
    const outside_left: ?usize = if (x0 > 0) x0 - 1 else null;
    const outside_right: ?usize = if (x1 < workbench.frame.next.cols) x1 else null;
    roundFrameCorner(workbench, x0, y0, joint.top_left, outside_left);
    roundFrameCorner(workbench, x1 - 1, y0, joint.top_right, outside_right);
    roundFrameCorner(workbench, x0, y1 - 1, joint.bottom_left, outside_left);
    roundFrameCorner(workbench, x1 - 1, y1 - 1, joint.bottom_right, outside_right);
}

fn roundFrameCorner(workbench: *Workbench, x: usize, y: usize, joint: u8, outside_x: ?usize) void {
    const caps = workbench.part.cell_border_capabilities;
    const cells = &workbench.frame.next;
    if (x >= cells.cols or y >= cells.rows) return;
    var round_style: ui.cell_border.RoundStyle = .{
        .radius = if (caps.has(.radius)) 128 else null,
    };
    if (caps.has(.outside) and outside_x != null) {
        const bg = cells.bg[cells.index(outside_x.?, y)];
        round_style.outside = if (bg == 0) .terminal_background else .{ .rgb = ui.cell.unpackColor(bg) };
    } else if (caps.has(.outside)) {
        round_style.outside = .terminal_background;
    }
    cells.roundBorder(x, y, joint, round_style);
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
        const suggest = "workbench.action.terminal.requestCompletions";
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
    if (!self.geometry().statusBarVisible()) return false;
    const rect = self.geometry().statusBarRect();
    const part = self.statusbar.main_part;
    if (part.inputAt(event.x, event.y)) |input| {
        var pointer = event.*;
        _ = input.handleMouse(&pointer);
        self.pointer = .text;
        self.leaveEditorHover();
        return true;
    }
    if (event.y != rect.y.snap()) {
        if (event.kind == .move) part.clearHover();
        return false;
    }
    switch (event.kind) {
        .move => {
            const hit = part.hitAt(event.x, event.y) catch null;
            if (hit) |value| {
                switch (value) {
                    .entry => |handle| part.setHovered(handle),
                    .part => part.clearHover(),
                }
            } else {
                part.clearHover();
            }
            self.pointer = part.pointerAt(event.x, event.y) catch .default;
            self.leaveEditorHover();
            return true;
        },
        .down => {
            self.leaveEditorHover();
            if (event.button == .right) {
                part.clearHover();
                const hit = part.hitAt(event.x, event.y) catch null;
                part.showContextMenu(if (hit != null and hit.? == .entry) hit.?.entry else null, self.context_menu_api, .mouse(event), .{ .layout_service = self.layout_api, .configuration_service = self.configuration_api }) catch {};
                return true;
            }
            part.clearHover();
            self.focusStatusBar();
            self.pointer = part.pointerAt(event.x, event.y) catch .default;
            if (part.hitAt(event.x, event.y) catch null) |hit| {
                switch (hit) {
                    .entry => |handle| {
                        part.setFocused(handle);
                        _ = part.executeEntry(handle) catch |err| {
                            if (self.activeTab()) |tab| {
                                tab.editor.setMessage("status bar: {s}", .{@errorName(err)});
                            }
                        };
                    },
                    .part => part.clearFocus(),
                }
            } else {
                part.clearFocus();
            }
            return true;
        },
        .up, .click, .dblclick => {
            self.pointer = part.pointerAt(event.x, event.y) catch .default;
            return true;
        },
        .wheel => return true,
    }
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
        self.sidebar_part.dropDestination(self.geometry().sidebarRect(), self.geometry().activityRect(), event.x, event.y)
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
        .action => |id| self.runSidebarTitleAction(id, event),
        .context_menu => |id| self.sidebar_menus.show(container, .header, id, MenuAnchor.mouse(event)) catch {},
    }
    return true;
}

pub fn handleTitlebarMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    const action = self.titlebar_part.manageRect();
    if (action.floatH() == 0 or event.y != action.y.snap()) {
        self.titlebar_part.setHovered(false);
        return false;
    }
    const on_manage = WorkbenchGrid.Rects.inColumn(action, event.x);
    self.pointer = if (on_manage) .pointer else .default;
    self.titlebar_part.setHovered(on_manage);
    if (on_manage and event.kind == .down and event.button == .left) {
        showManageMenu(self, MenuAnchor{
            .x = action.x.snap(),
            .y = action.y.snap(),
            .width = action.w.snap(),
            .height = 1,
            .opening_press = true,
        }) catch {};
    }
    return true;
}

/// Upstream's activity-bar gear opens the `workbench.actions.manage` menu.
/// The terminal keeps the two actions that have a ported destination. The
/// anchor is the gear cell rect, so the popup is laid out below the title-bar
/// icon (or beside the rail) instead of covering it.
pub fn showManageMenu(self: *Workbench, anchor: MenuAnchor) !void {
    const Menu = @import("../vs/platform/contextview/browser/contextMenuHandler.zig").Menu;
    const commands_mod = @import("../vs/workbench/browser/commands.zig");
    const CommandAction = struct {
        commands: *commands_mod.CommandRegistry,
        id: []const u8,

        pub fn run(action: *@This()) !void {
            _ = try action.commands.execute(action.id);
        }
    };
    const menu = try Menu.init(self.allocator, @as(u8, 0), struct {
        fn run(_: *u8, _: []const u8) !void {}
    }.run);
    errdefer menu.deinit();
    try menu.addAction("workbench.action.openSettings", "Settings", null, CommandAction{ .commands = &self.commands, .id = "workbench.action.openSettings" });
    try menu.addAction("workbench.action.openGlobalKeybindingsFile", "Keyboard Shortcuts (JSON)", null, CommandAction{ .commands = &self.commands, .id = "workbench.action.openGlobalKeybindingsFile" });
    try self.context_menu_api.showContextMenu(menu, anchor);
}

pub fn handleSidebarMouse(self: *Workbench, event: *const ui.MouseEvent) bool {
    // The activity bar stays clickable while the side bar is hidden; an
    // entry click reveals the side bar again, like upstream.
    if (WorkbenchGrid.Rects.inColumn(self.geometry().activityRect(), event.x)) {
        if (event.kind == .wheel) return true;
        if (event.kind == .move) self.clearSidebarViewHover();
        const activity_rect = self.geometry().activityRect();
        const hit = activity_bar_mod.hitAt(&self.activity_bar_part, event.x, event.y, activity_rect);
        const gear_hit = activity_bar_mod.gearHitAt(&self.activity_bar_part, event.x, event.y, activity_rect);
        self.pointer = if (hit != null or gear_hit) .pointer else .default;
        if (event.kind == .down) {
            if (activity_bar_mod.overflowHitAt(&self.activity_bar_part, event.x, event.y, activity_rect)) {
                self.activity_bar_part.showOverflowMenu(self.geometry().activityRect(), self.pane_composite_api, self.context_menu_api, .mouse(event)) catch {};
            } else if (gear_hit) {
                var anchor = MenuAnchor.rect(activity_bar_mod.gearRect(&self.activity_bar_part, activity_rect), event.kind == .down);
                anchor.axis = .horizontal;
                anchor.alignment = .right;
                showManageMenu(self, anchor) catch {};
            } else if (hit) |index| {
                self.showActivity(index) catch {};
            }
        }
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

    // The side bar title chrome (header composite bar, title and footer):
    // title actions and the composite bar items only exist there, so the
    // rest of the side bar keeps routing events to its view.
    const rect = self.geometry().sidebarRect();
    if (event.x < rect.x.snap() or event.x >= rect.right().snap() or
        event.y < rect.y.snap() or event.y >= rect.bottom().snap())
    {
        if (event.kind == .move) {
            self.clearSidebarViewHover();
            sidebar_part_mod.setHovered(&self.sidebar_part, null);
        }
        return true;
    }
    const content = sidebar_part_mod.contentRect(&self.sidebar_part, rect);
    const content_top = content.y.snap();
    const content_height = content.h.snap();
    const in_chrome = content_height == 0 or
        event.y < content_top or
        event.y >= content_top + content_height;
    if (in_chrome) {
        if (event.kind == .down and event.button == .right) {
            if (self.activeSidebarViewContainer()) |container| self.sidebar_menus.show(container, .container, null, MenuAnchor.mouse(event)) catch {};
            return true;
        }
        if (event.kind == .move) {
            self.clearSidebarViewHover();
            const hit = sidebar_part_mod.hitTest(&self.sidebar_part, rect, event.x, event.y);
            sidebar_part_mod.setHovered(&self.sidebar_part, hit);
            self.pointer = if (hit != null) .pointer else .default;
            return true;
        }
        if (sidebar_part_mod.hitTest(&self.sidebar_part, rect, event.x, event.y)) |hit| {
            self.pointer = .pointer;
            if (event.kind == .down) switch (hit) {
                .action => |id| self.runSidebarTitleAction(id, event),
                .composite => |id| {
                    _ = self.showActivityById(id) catch {};
                },
            };
            return true;
        }
        // A click on the chrome without an action only moves focus into
        // the part, like the browser title area.
        if (event.kind != .wheel) self.pointer = .default;
        if (event.kind == .down) self.setFocus(.sidebar);
        return true;
    }

    if (event.kind == .move) sidebar_part_mod.setHovered(&self.sidebar_part, null);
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
