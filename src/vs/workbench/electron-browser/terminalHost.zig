//! Terminal host for the workbench. Owns tty input bytes between reads,
//! dispatches file-descriptor readiness and updates the window document.
//! The UI library paints the document and presents the terminal output.
//! Unlike browser layout, a PTY can report a resize after reflowing back
//! to the same grid. Invalidate the frame independently of DOM layout.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("ui");
const tui = ui.tty;
const time_compat = @import("../../base/common/timeCompat.zig");
const shell = @import("./terminalWorkbench.zig");
pub const TerminalWorkbench = shell.TerminalWorkbench;
pub const Workbench = TerminalWorkbench;
const WorkbenchGrid = @import("../browser/layout.zig").WorkbenchGrid;

/// Creates the terminal document and its window element at a stable address.
pub fn initUiWindow(surface: *ui.Window, allocator: std.mem.Allocator, cols: usize, rows: usize) !void {
    return initUiWindowWithOptions(surface, allocator, cols, rows, .{});
}

pub const UiWindowOptions = struct {
    /// Enable the built-in `Node.setTestId` feature for e2e launches.
    test_ids: bool = false,
};

pub fn initUiWindowWithOptions(
    surface: *ui.Window,
    allocator: std.mem.Allocator,
    cols: usize,
    rows: usize,
    options: UiWindowOptions,
) !void {
    surface.* = try ui.Window.init(allocator, .{
        .cols = @max(cols, 1),
        .rows = @max(rows, 1),
        .test_ids = options.test_ids,
    });
    errdefer surface.deinit();
    const document = surface.document();
    document.setRoot(try document.createElement(.div));
}

pub const TerminalHostLoop = struct {
    loop: ui.HostLoop,
    workbench: *Workbench,
    output: *std.Io.Writer,
    failure: ?anyerror = null,
    click_tracker: ui.ClickTracker = .{},
    frame_requested: bool = false,
    animation_task: ui.WindowEventTask = .{},

    pub fn init(workbench: *Workbench, output: *std.Io.Writer, border_probe_bytes: ?[]const u8, image_probe_bytes: ?[]const u8) !TerminalHostLoop {
        var loop = try ui.HostLoop.init(workbench.allocator, border_probe_bytes);
        errdefer loop.deinit();
        if (image_probe_bytes) |bytes| try loop.appendInitialBytes(bytes);
        workbench.window_events.setWake(.{ .context = loop.worker_wake, .signal = ui.WakeSignal.notify });
        workbench.clipboard_service.native_io = workbench.io;
        workbench.clipboard_service.attachOutput(output);
        return .{ .loop = loop, .workbench = workbench, .output = output };
    }

    /// Attaches the positioned host loop to the terminal service so its
    /// instances register their own descriptor sources.
    pub fn attachReadiness(self: *TerminalHostLoop) !void {
        try self.workbench.terminal_controller.attachReadiness(.{
            .loop = self.loop.fdWatcher(),
            .window = &self.workbench.window_events,
            .failure = &self.failure,
        });
    }

    pub fn setKeyboard(self: *TerminalHostLoop, keyboard: std.Io.File) void {
        self.loop.keyboard = keyboard;
    }

    /// Install only once the loop has a stable address.
    pub fn scheduleFrames(self: *TerminalHostLoop) void {
        self.workbench.ui_window.setPresentationScheduler(.{ .context = self, .request = requestFrame });
        self.animation_task = .{
            .queue = &self.workbench.window_events,
            .context = self,
            .run = animationDeadline,
        };
        self.workbench.ui_window.setAnimationScheduler(.{ .context = self, .schedule = scheduleAnimationWake });
    }

    fn requestFrame(context: *anyopaque) void {
        const self: *TerminalHostLoop = @ptrCast(@alignCast(context));
        self.frame_requested = true;
    }

    fn scheduleAnimationWake(context: *anyopaque, delay_ms: ?u64) void {
        const self: *TerminalHostLoop = @ptrCast(@alignCast(context));
        if (delay_ms) |delay| {
            const now = time_compat.milliTimestamp(self.workbench.async_io);
            self.animation_task.schedule(now + @as(i64, @intCast(delay)));
        } else {
            self.animation_task.schedule(null);
        }
    }

    fn animationDeadline(context: *anyopaque, _: i64, _: bool) bool {
        const self: *TerminalHostLoop = @ptrCast(@alignCast(context));
        self.workbench.ui_window.tickAnimations();
        return true;
    }

    pub fn deinit(self: *TerminalHostLoop) void {
        self.workbench.terminal_controller.detachReadinessIf(&self.loop);
        self.workbench.clipboard_service.native_io = null;
        self.workbench.clipboard_service.attachOutput(null);
        self.workbench.ui_window.setAnimationScheduler(null);
        self.animation_task.cancel();
        self.workbench.window_events.setWake(null);
        self.workbench.ui_window.setPresentationScheduler(null);
        self.loop.deinit();
    }

    const WindowTimer = @import("../../base/common/async.zig").WindowTimer;

    fn restore(self: *TerminalHostLoop, timer: *WindowTimer, idle: bool) void {
        timer.dispatch(idle) catch |err| {
            self.failure = err;
        };
    }

    /// Wait on the native handles until the lifecycle has finished shutdown.
    /// Drain handlers before returning so suspended events cannot outlive the host.
    pub fn run(self: *TerminalHostLoop, session: *ui.TerminalSession, restore_timer: *WindowTimer, shutdown: *const bool) !void {
        const workbench = self.workbench;
        var suspend_host = SuspendHost{ .terminal_session = session, .terminal_host = self };
        const previous_suspend = workbench.host_api.request_suspend;
        workbench.host_api.request_suspend = .{ .context = &suspend_host, .run = suspendToBackground };
        defer workbench.host_api.request_suspend = previous_suspend;
        const previous_failure = workbench.input_failure;
        workbench.input_failure = &self.failure;
        defer workbench.input_failure = previous_failure;
        defer workbench.window_events.joinHandlers();
        while (true) {
            const now_ms = time_compat.milliTimestamp(workbench.async_io);
            if (try workbench.window_events.dispatchChecked(now_ms)) workbench.ui_window.requestPresentation();
            if (self.failure) |err| return err;
            if (shutdown.*) return;
            var timeout = workbench.window_events.nextTimeout(now_ms, 250);
            timeout = restore_timer.nextTimeout(timeout);
            const polled = try self.wait(if (self.frame_requested) 0 else timeout);
            if (self.failure) |err| return err;
            if (shutdown.*) return;
            if (polled.redraw) workbench.ui_window.requestPresentation();
            const ready = polled.input or self.hasBufferedInput();
            if (restore_timer.callback != null) try workbench.window_events.dispatchEvent(restore, .{ self, restore_timer, !ready and !self.frame_requested });
            if (try tui.resizedSize()) |new_size| try workbench.window_events.dispatchEvent(TerminalHostLoop.resize, .{ self, new_size });

            if (ready) {
                const batch = try self.readEvents(polled.input);
                var events = batch.items;
                defer events.deinit(workbench.allocator);
                for (events.items) |item| {
                    try self.dispatchInput(item, now_ms);
                    if (self.failure != null or shutdown.*) break;
                }
                self.consume(batch.consumed);
                workbench.ui_window.requestPresentation();
            }
            if (self.failure) |err| return err;
            if (shutdown.*) return;
            if (self.frame_requested) try self.render();
        }
    }

    /// The decoder borrows the read buffer. Only text can outlive that
    /// buffer when a listener suspends and the next read replaces its bytes.
    pub fn dispatchInput(self: *TerminalHostLoop, decoded: ui.input.Item, now_ms: i64) !void {
        var item = decoded;
        if (item == .key and item.key.key == .text)
            item.key.key.text = try self.workbench.allocator.dupe(u8, item.key.key.text);
        errdefer if (item == .key and item.key.key == .text) self.workbench.allocator.free(item.key.key.text);
        try self.workbench.window_events.dispatchEvent(handleInput, .{ self, item, now_ms });
    }

    fn handleInput(self: *TerminalHostLoop, decoded: ui.input.Item, now_ms: i64) void {
        defer if (decoded == .key and decoded.key.key == .text) self.workbench.allocator.free(decoded.key.key.text);
        var item = decoded;
        if (item == .mouse) self.click_tracker.stamp(now_ms, &item.mouse);
        var context = @import("../../base/common/windowDispatch.zig").Queue.InputContext{ .source = switch (item) {
            .key => .keyboard,
            .mouse => .mouse,
            .focus => null,
        } };
        const scheduler = &self.workbench.async_io_state;
        scheduler.setEventContext(&context);
        defer scheduler.setEventContext(null);
        defer self.workbench.ui_window.requestPresentation();
        const workbench = self.workbench;
        switch (item) {
            .focus => |focused| {
                if (!focused) self.click_tracker.reset();
                workbench.host_service.setFocus(focused) catch |err| {
                    self.failure = err;
                };
            },
            .key => |*event| workbench.ui_window.document().dispatchEvent(event),
            .mouse => |*event| {
                _ = workbench.window_events.dispatchPointerInput(workbench.ui_window, event) catch |err| {
                    self.failure = err;
                    return;
                };
            },
        }
    }

    pub fn hasBufferedInput(self: *const TerminalHostLoop) bool {
        return self.loop.hasBufferedInput();
    }

    const Readiness = struct { input: bool = false, redraw: bool = false };

    pub fn wait(self: *TerminalHostLoop, timeout: i32) !Readiness {
        const workbench = self.workbench;
        const waited = try self.loop.wait(timeout, &.{});
        return .{
            .input = waited.input,
            .redraw = waited.worker and try workbench.window_events.dispatchChecked(time_compat.milliTimestamp(workbench.async_io)),
        };
    }

    pub fn resize(self: *TerminalHostLoop, size: tui.Size) void {
        self.applyResize(size) catch |err| {
            self.failure = err;
        };
    }

    fn applyResize(self: *TerminalHostLoop, size: tui.Size) !void {
        try self.workbench.resize(size.width, size.height);
        setCellPixelSize(self.workbench, size.cell_width_px, size.cell_height_px);
        // SIGWINCH can report only a pixel change or coalesce multiple sizes.
        // Window.resize owns the clear on grid changes. Never erase the PTY
        // behind its diff buffer, even when the final rows and columns match.
        self.workbench.ui_window.invalidate();
        self.workbench.requestFrame();
    }

    pub fn readEvents(self: *TerminalHostLoop, input_ready: bool) !ui.input.DecodeResult {
        _ = try self.loop.readInput(self.workbench.io, input_ready);
        return self.loop.decode();
    }

    /// Decoded events may borrow input bytes until dispatch finishes.
    pub fn consume(self: *TerminalHostLoop, count: usize) void {
        self.loop.consume(count);
    }

    pub fn render(self: *TerminalHostLoop) !void {
        // Preparation or presentation can schedule the next frame.
        self.frame_requested = false;
        self.workbench.preparePresentation();
        if (self.workbench.ui_window.testIdsEnabled())
            try writeTestIdMetadataRecord(self.workbench.allocator, self.workbench.ui_window, self.output);
        try self.workbench.ui_window.render(self.output, .{});
        try self.output.flush();
    }
};

/// Writes the OSC 777 test-id record used by the installed e2e driver. The
/// payload is a JSON array of `[id, x, y, right, bottom]` cell rectangles.
pub fn writeTestIdMetadataRecord(allocator: std.mem.Allocator, window: *ui.Window, writer: *std.Io.Writer) !void {
    const rects = try window.testIdRects(allocator);
    defer allocator.free(rects);
    try writer.writeAll("\x1b]777;minecode-testids;[");
    for (rects, 0..) |entry, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.writeAll("[\"");
        for (entry.test_id) |byte| {
            switch (byte) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                0...8, 11...12, 14...0x1f => try writer.print("\\u{x:0>4}", .{byte}),
                else => try writer.writeByte(byte),
            }
        }
        try writer.writeByte('"');
        try writer.print(",{d},{d},{d},{d}]", .{ entry.rect.x, entry.rect.y, entry.rect.right, entry.rect.bottom });
    }
    try writer.writeAll("]\x07");
}

/// Presents the window directly through `ui.Window`. Mounted parts update their
/// retained DOM nodes from model/view events before this presentation.
pub fn renderFrame(workbench: *Workbench, writer: *std.Io.Writer) !void {
    workbench.preparePresentation();
    try workbench.ui_window.render(writer, .{});
}

pub fn cursorCell(workbench: *Workbench) ?@import("../../editor/standalone/browser/terminalEditorView.zig").Cell {
    const caret = workbench.ui_window.resolveCursor() orelse return null;
    return .{ .row = caret.row, .col = caret.col };
}

/// Hosts call this after the kitty graphics probe (and when it changes).
pub fn setImageProtocol(self: *Workbench, capability: ui.image.Capability) void {
    self.images.setProtocol(capability);
}

/// Terminal cell pixel size (from `TIOCGWINSZ`). Image row counts and the
/// image-preview fit depend on it.
pub fn setCellPixelSize(self: *Workbench, width_px: usize, height_px: usize) void {
    if (width_px == 0 or height_px == 0) return;
    self.images.setCellSize(width_px, height_px);
    self.terminal_controller.setCellPixelSize(@intCast(@min(width_px, std.math.maxInt(u16))), @intCast(@min(height_px, std.math.maxInt(u16))));
}

/// Native terminal state for the POSIX job-control stop behind
/// `workbench.action.suspend`.
const SuspendHost = struct {
    terminal_session: *ui.TerminalSession,
    terminal_host: *TerminalHostLoop,
};

/// Returns the terminal to the shell, stops the process with `SIGTSTP` and
/// rebuilds the interactive screen when `fg` resumes it.
fn suspendToBackground(context: *anyopaque) !void {
    const host: *SuspendHost = @ptrCast(@alignCast(context));
    if (builtin.os.tag == .windows) return;
    const surface = host.terminal_host.workbench.ui_window;
    try surface.resetPointer(host.terminal_session.writer());
    if (try host.terminal_session.suspendAndResume()) |size| host.terminal_host.resize(size);
    // The terminal no longer holds the previous frame; present every cell.
    surface.invalidate();
    surface.requestPresentation();
}

pub fn workbenchSashHighlighted(self: *const Workbench, sash: WorkbenchGrid.Sash) bool {
    return self.layout.isSashHighlighted(sash);
}

test "terminal host: test-id metadata record carries duplicate ids and coordinates" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 12, .rows = 4, .test_ids = true });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const first = try doc.createElement(.div);
    try first.setStyle(.{ .position = .absolute, .left = .{ .cells = 1 }, .top = .{ .cells = 0 }, .width = .{ .cells = 3 }, .height = .{ .cells = 1 } });
    _ = try root.appendChild(first);
    try first.setTestId("picker");
    const second = try doc.createElement(.div);
    try second.setStyle(.{ .position = .absolute, .left = .{ .cells = 5 }, .top = .{ .cells = 1 }, .width = .{ .cells = 2 }, .height = .{ .cells = 1 } });
    _ = try root.appendChild(second);
    try second.setTestId("picker");
    try first.setTestId("a\"b");
    try window.ensureLayout();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try writeTestIdMetadataRecord(allocator, &window, &out.writer);
    try std.testing.expectEqualStrings(
        "\x1b]777;minecode-testids;[[\"a\\\"b\",1,0,4,1],[\"picker\",5,1,7,2]]\x07",
        out.written(),
    );
}

/// AppKit adaptation of the native window IPC boundary. One-byte requests
/// avoid parsing untrusted command IDs. Responses are newline-delimited JSON.
/// A single terminal grid follows the active editor's effective font.
/// The native title bar exposes the primary sidebar and panel toggles from
/// VS Code's LayoutControlMenu, with visibility owned by the workbench.
pub const AppChannel = struct {
    const Connection = @import("../../base/parts/ipc/node/ipc.net.zig").Connection;
    const Subscription = @import("../../base/common/event.zig").SignalSubscription;
    const config = @import("../../platform/configuration/common/configuration.zig");
    host: *TerminalHostLoop,
    connection: Connection,
    registration: ?ui.host_loop.FdRegistration = null,
    active: ?Subscription = null,
    language: ?Subscription = null,
    disposing: ?Subscription = null,
    settings: ?Subscription = null,
    colors: ?Subscription = null,
    visibility: ?Subscription = null,
    veto: ?Subscription = null,

    pub fn attach(self: *AppChannel, host: *TerminalHostLoop, connection: Connection) !void {
        if (comptime builtin.os.tag != .macos) return error.UnsupportedPlatform;
        self.* = .{ .host = host, .connection = connection };
        errdefer self.detach();
        const wb = host.workbench;
        self.registration = try host.loop.registerFd(connection.stream.socket.handle, std.posix.POLL.IN, self, ready);
        self.active = try wb.service.on_did_active_editor_change.listenSignal(self, activeChanged);
        self.settings = try wb.configuration_api.on_did_change_configuration.?.listenDisposable(self, configurationChanged);
        self.colors = try wb.theme_controller.on_did_change_colors.listenSignal(self, sendAppearance);
        self.visibility = try wb.layout.on_did_change_part_visibility.listenSignal(self, sendLayout);
        self.veto = try wb.lifecycle.on_shutdown_veto.listenSignal(self, cancelled);
        try self.activeChanged();
        try self.sendLayout();
    }

    pub fn detach(self: *AppChannel) void {
        self.stopListening();
        self.detachEditor() catch {};
        if (self.active) |sub| sub.dispose();
        if (self.settings) |sub| sub.dispose();
        if (self.colors) |sub| sub.dispose();
        if (self.visibility) |sub| sub.dispose();
        if (self.veto) |sub| sub.dispose();
    }

    fn stopListening(self: *AppChannel) void {
        if (self.registration) |id| self.host.loop.unregisterFd(id);
        self.registration = null;
    }

    fn ready(context: *anyopaque, _: i16) void {
        const self: *AppChannel = @ptrCast(@alignCast(context));
        const wb = self.host.workbench;
        var buffer: [32]u8 = undefined;
        const n = self.connection.read(wb.io, &buffer) catch 0;
        if (n == 0) return self.stopListening();
        for (buffer[0..n]) |request| {
            wb.window_events.dispatchEvent(runRequest, .{ self, request }) catch |err| {
                self.host.failure = err;
                return;
            };
        }
    }

    fn runRequest(self: *AppChannel, request: u8) void {
        const wb = self.host.workbench;
        defer wb.ui_window.requestPresentation();
        // WindowChannel reports the native controls and title bar in cells.
        if (request >= 0x80) {
            if (request < 0xc0) {
                wb.layout.titlebar_rows = request & 0x3f;
            } else {
                wb.layout.window_controls_width = request & 0x3f;
            }
            wb.layout.layout();
            return;
        }
        const id: []const u8 = switch (request) {
            'B' => @import("../browser/actions/layoutActions.zig").toggle_sidebar_visibility_action.command.id,
            'P' => @import("../browser/parts/panel/panelActions.zig").toggle_panel_action.command.id,
            'S' => "workbench.action.openSettings",
            'Q' => @import("desktop.contribution.zig").quit_id,
            else => return,
        };
        wb.commands.execute(id) catch |err| {
            std.log.err("App menu {s}: {s}", .{ id, @errorName(err) });
            if (request == 'Q') self.cancelled() catch {};
        };
    }

    fn send(self: *AppChannel, message: anytype) !void {
        if (self.registration == null) return;
        const wb = self.host.workbench;
        var out: std.Io.Writer.Allocating = .init(wb.allocator);
        defer out.deinit();
        try std.json.Stringify.value(message, .{}, &out.writer);
        try out.writer.writeByte('\n');
        self.connection.writeAll(wb.io, out.written()) catch self.stopListening();
    }

    fn cancelled(self: *AppChannel) !void {
        try self.send(.{ .cancelled = true });
    }

    fn detachEditor(self: *AppChannel) !void {
        if (self.language) |sub| sub.dispose();
        if (self.disposing) |sub| sub.dispose();
        self.language = null;
        self.disposing = null;
    }

    fn activeChanged(self: *AppChannel) !void {
        try self.detachEditor();
        if (self.host.workbench.activeTab()) |tab| {
            self.disposing = try tab.editor.on_will_dispose.listenSignal(self, detachEditor);
            self.language = try tab.editor.on_did_change_model_language.listenSignal(self, sendAppearance);
        }
        try self.sendAppearance();
    }

    fn configurationChanged(change: config.Change, self: *AppChannel) !void {
        if (config.affectsConfiguration(change, "workbench.sideBar.location")) try self.sendLayout();
        if (config.affectsConfiguration(change, "editor.fontFamily") or config.affectsConfiguration(change, "editor.fontSize") or (change.source == .DEFAULT and change.keys.len == 0)) try self.sendAppearance();
    }

    fn sendLayout(self: *AppChannel) !void {
        const layout = self.host.workbench.layout;
        try self.send(.{
            .sidebarVisible = layout.isVisible(.sidebar),
            .sidebarRight = layout.getSideBarPosition() == .right,
            .panelVisible = layout.isVisible(.panel),
        });
    }

    fn sendAppearance(self: *AppChannel) !void {
        const wb = self.host.workbench;
        const overrides: config.Overrides = if (wb.activeTab()) |tab|
            .{ .resource = tab.editor.path, .override_identifier = tab.editor.languageId() }
        else
            .{};
        const family = wb.configuration_api.getValueWithOverrides("editor.fontFamily", overrides);
        const size = wb.configuration_api.getValueWithOverrides("editor.fontSize", overrides);
        const background = @import("../browser/themeColors.zig").windowBackground(wb.theme_controller.theme_palette);
        try self.send(.{
            .background = (@as(u32, background.r) << 16) | (@as(u32, background.g) << 8) | background.b,
            .family = if (family != null and family.?.* == .string) family.?.string else @import("../../editor/common/config/fontInfo.zig").EDITOR_FONT_DEFAULTS.fontFamily,
            .size = @import("../../editor/common/config/editorOptions.zig").validatedFontSize(size),
        });
    }
};
