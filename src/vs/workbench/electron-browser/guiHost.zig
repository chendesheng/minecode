//! Native GUI host for the workbench (`minecode-gui`).
//!
//! Counterpart of `terminalHost.zig` backed by `ui.GuiHost(Platform)` instead
//! of `TerminalSession` + `ui.HostLoop`. Drives `WindowQueue` / `WorkerIo`
//! completions, timers, animations, window resize, shutdown vetoes, keyboard,
//! mouse, IME composition, and theme clear colors on the native OS run loop.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const time_compat = @import("../../base/common/timeCompat.zig");
const WindowTimer = @import("../../base/common/async.zig").WindowTimer;
const window_dispatch = @import("../../base/common/windowDispatch.zig");
const SignalSubscription = @import("../../base/common/event.zig").SignalSubscription;
const config = @import("../../platform/configuration/common/configuration.zig");
const editor_options = @import("../../editor/common/config/editorOptions.zig");
const editor_css = @import("../../editor/browser/editorCss.zig");
const workbench_css = @import("../browser/workbenchCss.zig");
const theme_colors_mod = @import("../browser/themeColors.zig");
const shell = @import("./terminalWorkbench.zig");

pub const Workbench = shell.TerminalWorkbench;
pub const NativeGuiHostLoop = GuiHostLoop(ui.platform.Native);

pub const DefaultFontSizePx: f32 = 14.0;
pub const DefaultChromeFontSizePx: f32 = 13.0;

/// Mounts the root workbench container on a `GuiHost`'s document with
/// proportional UI chrome typography (`.system_ui`) and full-viewport sizing;
/// code editors and integrated terminals override to `.monospace`.
pub fn initGuiDocument(doc: *ui.Document, _: f32, background: ui.Color) !void {
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .font_family = .system_ui,
        .font_size = DefaultChromeFontSizePx,
        .background = background,
        .overflow = .hidden,
    });
    doc.setRoot(root);
}

pub fn GuiHostLoop(comptime Platform: type) type {
    const HostType = ui.GuiHost(Platform);

    return struct {
        const Self = @This();

        host: *HostType,
        workbench: *Workbench,
        restore_timer: ?*WindowTimer = null,
        shutdown: *const bool,
        failure: ?anyerror = null,
        animation_task: ui.WindowEventTask = .{},
        theme_subscription: ?SignalSubscription = null,
        config_subscription: ?SignalSubscription = null,
        active_editor_subscription: ?SignalSubscription = null,
        dirty_subscription: ?SignalSubscription = null,
        workspace_subscription: ?SignalSubscription = null,
        font_family_id: ui.FontFamilyId = .monospace,
        font_size_px: f32 = DefaultFontSizePx,
        last_title: ?[]u8 = null,
        last_key_consumed: bool = false,
        attached: bool = false,

        pub fn init(
            workbench: *Workbench,
            host: *HostType,
            shutdown: *const bool,
        ) Self {
            return .{
                .host = host,
                .workbench = workbench,
                .shutdown = shutdown,
            };
        }

        /// Install callbacks once `self` has a stable address.
        pub fn attach(self: *Self, restore_timer: ?*WindowTimer) !void {
            self.restore_timer = restore_timer;
            self.workbench.window_events.setWake(.{ .context = self.host, .signal = wakeFromWorker });
            self.workbench.clipboard_service.attachNativeClipboard(.{
                .context = self.host,
                .read_text = readClipboard,
                .write_text = writeClipboard,
            });
            try self.workbench.terminal_controller.attachReadiness(.{
                .loop = self.host.fdWatcher(),
                .window = &self.workbench.window_events,
                .failure = &self.failure,
            });
            self.workbench.ui_window.setPresentationScheduler(.{ .context = self, .request = requestFrame });
            self.animation_task = .{
                .queue = &self.workbench.window_events,
                .context = self,
                .run = animationDeadline,
            };
            self.workbench.ui_window.setAnimationScheduler(.{ .context = self, .schedule = scheduleAnimationWake });
            self.host.setEventHook(.{
                .context = self,
                .before_event = beforeEvent,
                .after_event = afterEvent,
            });
            self.theme_subscription = try self.workbench.theme_controller.on_did_change_colors.listenDisposable(self, onThemeColorsChanged);
            if (self.workbench.configuration_api.on_did_change_configuration) |emitter| {
                self.config_subscription = try emitter.listenDisposable(self, onConfigurationChanged);
            }
            self.active_editor_subscription = try self.workbench.service.on_did_active_editor_change.listenSignal(self, onTitleSourceChanged);
            self.dirty_subscription = try self.workbench.working_copy_service.on_did_change_dirty.listenSignal(self, onTitleSourceChanged);
            self.workspace_subscription = try self.workbench.workspace.on_did_change_workspace_folders.listenSignal(self, onTitleSourceChanged);
            self.host.installDefaultMenu("Minecode");
            self.workbench.setCellBorders(true);
            workbench_css.registerGuiChrome(self.host.document()) catch {};
            editor_css.registerGuiFont(self.host.document(), self.font_family_id, self.font_size_px) catch {};
            self.syncFontSettings();
            self.syncWindowTitle();
            self.syncThemeColors();
            self.syncCellPixelSize();
            self.syncImeSuppressed();
            self.attached = true;
        }

        pub fn deinit(self: *Self) void {
            if (!self.attached) return;
            self.attached = false;
            if (self.theme_subscription) |sub| sub.dispose();
            self.theme_subscription = null;
            if (self.config_subscription) |sub| sub.dispose();
            self.config_subscription = null;
            if (self.active_editor_subscription) |sub| sub.dispose();
            self.active_editor_subscription = null;
            if (self.dirty_subscription) |sub| sub.dispose();
            self.dirty_subscription = null;
            if (self.workspace_subscription) |sub| sub.dispose();
            self.workspace_subscription = null;
            if (self.last_title) |old| self.workbench.allocator.free(old);
            self.last_title = null;
            self.host.setEventHook(null);
            self.host.app.wakeAfter(null);
            self.workbench.ui_window.setAnimationScheduler(null);
            self.animation_task.cancel();
            self.workbench.terminal_controller.detachReadinessIf(&self.host.app);
            self.workbench.clipboard_service.attachNativeClipboard(null);
            self.workbench.window_events.setWake(null);
            self.workbench.ui_window.setPresentationScheduler(null);
        }

        fn readClipboard(context: *anyopaque, allocator: Allocator) anyerror!?[]u8 {
            const host: *HostType = @ptrCast(@alignCast(context));
            return host.clipboardRead(allocator);
        }

        fn writeClipboard(context: *anyopaque, text: []const u8) anyerror!void {
            const host: *HostType = @ptrCast(@alignCast(context));
            try host.clipboardWrite(text);
        }

        pub fn run(self: *Self) !void {
            const workbench = self.workbench;
            const previous_failure = workbench.input_failure;
            workbench.input_failure = &self.failure;
            defer workbench.input_failure = previous_failure;
            defer workbench.window_events.joinHandlers();

            try self.renderFrame();
            self.syncWakeTimer();
            if (!self.shutdown.* and self.failure == null) {
                self.host.run();
            }
            if (self.failure) |err| return err;
        }

        pub fn renderFrame(self: *Self) !void {
            self.workbench.preparePresentation();
            self.syncImeSuppressed();
            _ = try self.host.renderFrame();
            if (self.shutdown.* or self.failure != null) {
                self.host.stop();
            } else {
                self.syncWakeTimer();
            }
        }

        fn syncThemeColors(self: *Self) void {
            const bg = self.workbench.windowBackgroundColor();
            self.host.clear_color = bg;
            if (self.host.document().root) |root| {
                var s = root.style();
                s.background = bg;
                root.setStyle(s) catch {};
            }
        }

        fn onThemeColorsChanged(_: ?*const theme_colors_mod.ThemeColors, self: *Self) !void {
            self.syncThemeColors();
            self.workbench.requestFrame();
        }

        fn onConfigurationChanged(change: config.Change, self: *Self) !void {
            if (config.affectsConfiguration(change, "editor.fontFamily") or
                config.affectsConfiguration(change, "editor.fontSize") or
                (change.source == .DEFAULT and change.keys.len == 0))
            {
                self.syncFontSettings();
                self.workbench.requestFrame();
            }
        }

        fn onTitleSourceChanged(self: *Self) !void {
            self.syncWindowTitle();
        }

        fn firstCustomFontFamily(raw: []const u8) ?[]const u8 {
            var it = std.mem.splitScalar(u8, raw, ',');
            while (it.next()) |part| {
                const trimmed = std.mem.trim(u8, part, " \t\r\n'\"");
                if (trimmed.len == 0) continue;
                if (std.ascii.eqlIgnoreCase(trimmed, "monospace") or
                    std.ascii.eqlIgnoreCase(trimmed, "sans-serif") or
                    std.ascii.eqlIgnoreCase(trimmed, "serif") or
                    std.ascii.eqlIgnoreCase(trimmed, "system-ui")) continue;
                return trimmed;
            }
            return null;
        }

        pub fn syncFontSettings(self: *Self) void {
            const overrides: config.Overrides = if (self.workbench.activeTab()) |tab|
                .{ .resource = tab.editor.path, .override_identifier = tab.editor.languageId() }
            else
                .{};
            const raw_size = self.workbench.configuration_api.getValueWithOverrides("editor.fontSize", overrides);
            const resolved_size: f32 = if (raw_size != null)
                @floatCast(editor_options.validatedFontSize(raw_size))
            else
                DefaultFontSizePx;

            var family_id: ui.FontFamilyId = .monospace;
            if (self.workbench.configuration_api.getValueWithOverrides("editor.fontFamily", overrides)) |val| {
                if (val.* == .string) {
                    if (firstCustomFontFamily(val.string)) |name| {
                        family_id = self.host.document().registerFontFamily(name) catch .monospace;
                    }
                }
            }
            self.applyMonospaceFont(family_id, resolved_size);
        }

        pub fn applyMonospaceFont(self: *Self, family_id: ui.FontFamilyId, size_pt: f32) void {
            const clamped = std.math.clamp(size_pt, 6.0, 100.0);
            if (self.font_family_id == family_id and @abs(self.font_size_px - clamped) < 0.01) return;
            self.font_family_id = family_id;
            self.font_size_px = clamped;
            editor_css.registerGuiFont(self.host.document(), family_id, clamped) catch {};
            _ = self.host.setMonospaceFont(family_id, clamped);
            self.workbench.resizeFromViewport() catch |err| {
                self.failure = err;
            };
            self.syncCellPixelSize();
        }

        pub fn syncWindowTitle(self: *Self) void {
            const allocator = self.workbench.allocator;
            const active_name: ?[]const u8 = if (self.workbench.activeTab()) |tab|
                std.fs.path.basename(tab.input.getName())
            else
                null;
            const is_dirty = if (self.workbench.activeTab()) |tab| tab.input.isDirty() else false;
            const workspace_name: ?[]const u8 = blk: {
                const folders = self.workbench.workspace.getWorkspace().folders.items;
                if (folders.len == 0) break :blk null;
                break :blk if (folders[0].name.len > 0) folders[0].name else std.fs.path.basename(folders[0].resource);
            };

            const dirty_prefix: []const u8 = if (is_dirty) "● " else "";
            const title = blk: {
                if (active_name) |file| {
                    if (workspace_name) |ws| {
                        break :blk std.fmt.allocPrint(allocator, "{s}{s} — {s} — Minecode", .{ dirty_prefix, file, ws }) catch return;
                    }
                    break :blk std.fmt.allocPrint(allocator, "{s}{s} — Minecode", .{ dirty_prefix, file }) catch return;
                }
                if (workspace_name) |ws| {
                    break :blk std.fmt.allocPrint(allocator, "{s} — Minecode", .{ws}) catch return;
                }
                break :blk allocator.dupe(u8, "Minecode") catch return;
            };
            if (self.last_title) |prev| {
                if (std.mem.eql(u8, prev, title)) {
                    allocator.free(title);
                    return;
                }
                allocator.free(prev);
            }
            self.last_title = title;
            self.host.native_window.setTitle(title);
        }

        fn syncCellPixelSize(self: *Self) void {
            const vp = self.host.document().viewport;
            const cw: u16 = @max(1, @as(u16, @intFromFloat(@round(vp.cell_width.toFloat()))));
            const ch: u16 = @max(1, @as(u16, @intFromFloat(@round(vp.cell_height.toFloat()))));
            self.workbench.terminal_controller.setCellPixelSize(cw, ch);
        }

        fn syncImeSuppressed(self: *Self) void {
            // Suppress macOS IME while a modal extension (Vim/Helix normal mode)
            // captures keys so navigation keys do not trigger CJK composition.
            const modal_capture = self.workbench.window_keybindings.key_capture != null;
            const modal_overlay = self.workbench.isDialogOpen() or self.workbench.ui_window.hasModalOverlay();
            self.host.setImeSuppressed(modal_capture or modal_overlay);
        }

        fn wakeFromWorker(context: *anyopaque) void {
            const host: *HostType = @ptrCast(@alignCast(context));
            host.app.wake();
        }

        fn requestFrame(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.host.native_window.requestRedraw();
        }

        fn scheduleAnimationWake(context: *anyopaque, delay_ms: ?u64) void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (delay_ms) |delay| {
                const now = time_compat.milliTimestamp(self.workbench.async_io);
                self.animation_task.schedule(now + @as(i64, @intCast(delay)));
            } else {
                self.animation_task.schedule(null);
            }
            self.syncWakeTimer();
        }

        fn animationDeadline(context: *anyopaque, _: i64, _: bool) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            self.workbench.ui_window.tickAnimations();
            return true;
        }

        fn syncWakeTimer(self: *Self) void {
            if (self.shutdown.* or self.failure != null) {
                self.host.app.wakeAfter(null);
                return;
            }
            const now_ms = time_compat.milliTimestamp(self.workbench.async_io);
            var timeout = self.workbench.window_events.nextTimeout(now_ms, std.math.maxInt(i32));
            if (self.restore_timer) |timer| {
                timeout = timer.nextTimeout(timeout);
            }
            if (timeout == std.math.maxInt(i32)) {
                self.host.app.wakeAfter(null);
            } else {
                self.host.app.wakeAfter(@intCast(@max(timeout, 0)));
            }
        }

        fn beforeEvent(context: *anyopaque, os_event: ui.OsEvent) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            switch (os_event) {
                .close_requested => {
                    self.workbench.window_events.dispatchEvent(handleCloseRequest, .{self}) catch |err| {
                        self.failure = err;
                        self.host.stop();
                    };
                    if (self.shutdown.* or self.failure != null) self.host.stop();
                    self.syncWakeTimer();
                    return true;
                },
                .resize => |metrics| {
                    self.host.ui_window.resizeViewport(metrics);
                    const w_px: u32 = @max(1, @as(u32, @intFromFloat(@round(metrics.width.toFloat() * metrics.scale_factor))));
                    const h_px: u32 = @max(1, @as(u32, @intFromFloat(@round(metrics.height.toFloat() * metrics.scale_factor))));
                    self.host.renderer.resize(w_px, h_px, metrics.scale_factor);
                    self.workbench.resizeFromViewport() catch |err| {
                        self.failure = err;
                    };
                    self.syncCellPixelSize();
                    self.workbench.requestFrame();
                    return true;
                },
                .focus_changed => |focused| {
                    if (!focused) {
                        self.host.native_window.cancelImeComposition();
                    }
                    self.workbench.window_events.dispatchEvent(handleFocusChanged, .{ self, focused }) catch |err| {
                        self.failure = err;
                    };
                    self.syncWakeTimer();
                    return true;
                },
                .key => |key_ev| {
                    self.last_key_consumed = false;
                    self.dispatchKey(key_ev) catch |err| {
                        self.failure = err;
                    };
                    self.syncImeSuppressed();
                    self.host.syncImeState();
                    if (self.shutdown.* or self.failure != null) self.host.stop();
                    self.syncWakeTimer();
                    self.host.override_consumed = self.last_key_consumed;
                    return true;
                },
                .mouse => |mouse_ev| {
                    self.workbench.window_events.dispatchEvent(handleMouse, .{ self, mouse_ev }) catch |err| {
                        self.failure = err;
                    };
                    self.host.native_window.setCursor(self.workbench.ui_window.pointer);
                    self.syncImeSuppressed();
                    self.host.syncImeState();
                    if (self.shutdown.* or self.failure != null) self.host.stop();
                    self.syncWakeTimer();
                    return true;
                },
                .composition => |comp_ev| {
                    self.dispatchComposition(comp_ev) catch |err| {
                        self.failure = err;
                    };
                    self.host.syncImeState();
                    if (self.shutdown.* or self.failure != null) self.host.stop();
                    self.syncWakeTimer();
                    return true;
                },
                .redraw => {
                    self.renderFrame() catch |err| {
                        self.failure = err;
                        self.host.stop();
                    };
                    return true;
                },
                .menu_command => |cmd_id| {
                    self.workbench.window_events.dispatchEvent(handleMenuCommand, .{ self, cmd_id }) catch |err| {
                        self.failure = err;
                    };
                    if (self.shutdown.* or self.failure != null) self.host.stop();
                    self.syncWakeTimer();
                    return true;
                },
                .wake => {
                    self.drainQueue();
                    return true;
                },
            }
        }

        fn afterEvent(_: *anyopaque, _: ui.OsEvent) void {}

        fn dispatchKey(self: *Self, incoming: ui.KeyEvent) !void {
            var owned = incoming;
            if (owned.key == .text and owned.key.text.len > 0) {
                owned.key.text = try self.workbench.allocator.dupe(u8, owned.key.text);
            }
            errdefer if (owned.key == .text and owned.key.text.len > 0) self.workbench.allocator.free(owned.key.text);
            try self.workbench.window_events.dispatchEvent(handleKey, .{ self, owned });
        }

        fn handleKey(self: *Self, incoming: ui.KeyEvent) void {
            defer if (incoming.key == .text and incoming.key.text.len > 0) self.workbench.allocator.free(incoming.key.text);
            var event = incoming;
            var context = window_dispatch.Queue.InputContext{ .source = .keyboard };
            self.workbench.async_io_state.setEventContext(&context);
            defer self.workbench.async_io_state.setEventContext(null);
            self.workbench.ui_window.document().dispatchEvent(&event);
            self.last_key_consumed = event.default_prevented;
            if (event.kind == .down) self.workbench.requestFrame();
        }

        fn handleMouse(self: *Self, incoming: ui.MouseEvent) void {
            var event = incoming;
            var context = window_dispatch.Queue.InputContext{ .source = .mouse };
            self.workbench.async_io_state.setEventContext(&context);
            defer self.workbench.async_io_state.setEventContext(null);
            const hover_changed = self.workbench.window_events.dispatchPointerInput(self.workbench.ui_window, &event) catch |err| {
                self.failure = err;
                return;
            };
            if (hover_changed or event.kind != .move or event.button != .none) {
                self.workbench.requestFrame();
            }
        }

        fn dispatchComposition(self: *Self, incoming: ui.CompositionEvent) !void {
            var owned = incoming;
            if (owned.data.len > 0) {
                owned.data = try self.workbench.allocator.dupe(u8, owned.data);
            }
            errdefer if (owned.data.len > 0) self.workbench.allocator.free(owned.data);
            try self.workbench.window_events.dispatchEvent(handleComposition, .{ self, owned });
        }

        fn handleComposition(self: *Self, incoming: ui.CompositionEvent) void {
            defer if (incoming.data.len > 0) self.workbench.allocator.free(incoming.data);
            var event = incoming;
            var context = window_dispatch.Queue.InputContext{ .source = .keyboard };
            self.workbench.async_io_state.setEventContext(&context);
            defer self.workbench.async_io_state.setEventContext(null);
            _ = self.workbench.ui_window.document().dispatchComposition(&event);
            self.workbench.requestFrame();
        }

        fn handleFocusChanged(self: *Self, focused: bool) void {
            self.workbench.host_service.setFocus(focused) catch |err| {
                self.failure = err;
            };
            self.workbench.requestFrame();
        }

        fn handleCloseRequest(self: *Self) void {
            const quit_id = @import("./desktop.contribution.zig").quit_id;
            self.workbench.commands.execute(quit_id) catch |err| {
                self.failure = err;
            };
            self.workbench.requestFrame();
        }

        fn menuCommandId(tag: u32) ?[]const u8 {
            return switch (tag) {
                1 => "workbench.action.showAboutDialog",
                2 => "workbench.action.openSettings",
                3 => @import("./desktop.contribution.zig").quit_id,
                10 => "workbench.action.files.newUntitledFile",
                11 => "workbench.action.files.save",
                12 => "workbench.action.closeActiveEditor",
                20 => "undo",
                21 => "redo",
                22 => "editor.action.clipboardCutAction",
                23 => "editor.action.clipboardCopyAction",
                24 => "editor.action.clipboardPasteAction",
                25 => "editor.action.selectAll",
                26 => "actions.find",
                30 => "workbench.action.showCommands",
                31 => "workbench.view.explorer",
                32 => "workbench.view.search",
                33 => "workbench.action.toggleSidebarVisibility",
                34 => "workbench.action.togglePanel",
                35 => "workbench.action.terminal.toggleTerminal",
                36 => "workbench.action.toggleZenMode",
                else => null,
            };
        }

        fn handleMenuCommand(self: *Self, cmd_id: u32) void {
            const id = menuCommandId(cmd_id) orelse return;
            self.workbench.commands.execute(id) catch |err| {
                std.log.warn("GUI menu command {s} failed: {s}", .{ id, @errorName(err) });
            };
            self.syncWindowTitle();
            self.workbench.requestFrame();
        }

        fn dispatchRestore(self: *Self, timer: *WindowTimer) void {
            timer.dispatch(true) catch |err| {
                self.failure = err;
            };
        }

        fn drainQueue(self: *Self) void {
            const now_ms = time_compat.milliTimestamp(self.workbench.async_io);
            const did_work = self.workbench.window_events.dispatchChecked(now_ms) catch |err| blk: {
                self.failure = err;
                break :blk false;
            };
            if (self.restore_timer) |timer| {
                if (timer.callback != null) {
                    self.workbench.window_events.dispatchEvent(dispatchRestore, .{ self, timer }) catch |err| {
                        self.failure = err;
                    };
                }
            }
            if (did_work) self.workbench.requestFrame();
            if (self.shutdown.* or self.failure != null) {
                self.host.stop();
            } else {
                self.syncWakeTimer();
            }
        }
    };
}
