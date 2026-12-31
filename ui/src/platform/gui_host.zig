//! Comptime-parameterized single-window GUI host wiring a `Platform` backend
//! (`App`, `Window`, `Renderer`, `Text`, `ImageSink`) to a `ui.Window`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const display_list = @import("../render/display_list.zig");
const dom = @import("../dom/dom.zig");
const event_mod = @import("../dom/event.zig");
const fd_watcher = @import("../runtime/fd_watcher.zig");
const platform = @import("platform.zig");
const selection = @import("../dom/selection.zig");
const style_mod = @import("../style/style.zig");
const types = @import("types.zig");
const window_mod = @import("../window.zig");

pub const EventHook = struct {
    context: *anyopaque,
    /// Optional pre-dispatch interceptor. Return true to consume the event.
    before_event: ?*const fn (context: *anyopaque, os_event: types.OsEvent) bool = null,
    /// Optional post-dispatch notification (for example rebuilding a retained scene).
    after_event: ?*const fn (context: *anyopaque, os_event: types.OsEvent) void = null,
};

pub fn GuiHost(comptime P: type) type {
    platform.validatePlatform(P);

    return struct {
        const Self = @This();

        allocator: Allocator,
        app: P.App,
        native_window: P.Window,
        renderer: P.Renderer,
        text: P.Text,
        image_sink: P.ImageSink,
        ui_window: *window_mod.Window,
        clear_color: style_mod.Color = .{ .r = 14, .g = 14, .b = 20 },
        event_hook: ?EventHook = null,
        mouse_press: ?struct {
            x: f32,
            y: f32,
            had_activation_control: bool,
        } = null,
        mouse_moved: bool = false,
        ime_suppressed: bool = false,
        override_consumed: ?bool = null,
        ready: bool = false,
        closed: bool = false,

        /// Heap-allocates a stable `GuiHost` so callbacks (`AppCallbacks`,
        /// `PresentationScheduler`, `TextEngine`, `ImageSink`) stay valid.
        pub fn create(allocator: Allocator, config: types.WindowConfig) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.ready = false;

            var app = try P.App.init(allocator, .{
                .context = self,
                .on_event = onOsEvent,
            });
            errdefer app.deinit();

            var text = try P.Text.init(allocator);
            errdefer text.deinit();

            var effective_config = config;
            if (@hasDecl(P.Text, "monospaceCellMetrics")) {
                const cell_m = text.monospaceCellMetrics(14.0);
                if (effective_config.cell_width_px == 8.0 and effective_config.cell_height_px == 16.0) {
                    effective_config.cell_width_px = cell_m.width;
                    effective_config.cell_height_px = cell_m.height;
                }
            }

            var native_window = try P.Window.create(&app, effective_config);
            errdefer native_window.destroy();

            var renderer = try P.Renderer.init(allocator, &native_window);
            errdefer renderer.deinit();

            const ui_window = try allocator.create(window_mod.Window);
            errdefer allocator.destroy(ui_window);
            ui_window.* = try window_mod.Window.initGui(allocator, .{
                .viewport = native_window.metrics(),
            });
            errdefer ui_window.deinit();

            self.* = .{
                .allocator = allocator,
                .app = app,
                .native_window = native_window,
                .renderer = renderer,
                .text = text,
                .image_sink = .{},
                .ui_window = ui_window,
            };

            const doc = self.ui_window.document();
            if (@hasField(P.Text, "doc")) self.text.doc = doc;
            doc.setTextEngine(self.text.textEngine());
            if (@hasDecl(P.Renderer, "attachContext")) {
                self.renderer.attachContext(&self.text, self.ui_window.box_tree);
            }
            if (@hasField(P.ImageSink, "renderer")) {
                self.image_sink.renderer = &self.renderer;
            }
            doc.images.setSink(self.image_sink.imageSink());
            doc.selection_clipboard = .{
                .context = self,
                .write = writeClipboardCb,
                .read = readClipboardCb,
            };
            self.ui_window.setPresentationScheduler(.{
                .context = self,
                .request = requestPresentationCb,
            });
            self.ready = true;
            return self;
        }

        pub fn destroy(self: *Self) void {
            self.ready = false;
            self.event_hook = null;
            self.ui_window.setPresentationScheduler(null);
            self.ui_window.document().selection_clipboard = null;
            self.ui_window.document().setTextEngine(null);
            self.ui_window.document().images.setSink(null);
            if (@hasField(P.ImageSink, "renderer")) {
                self.image_sink.renderer = null;
            }
            self.ui_window.deinit();
            self.allocator.destroy(self.ui_window);
            self.text.deinit();
            self.renderer.deinit();
            self.native_window.destroy();
            self.app.deinit();
            self.allocator.destroy(self);
        }

        pub fn setEventHook(self: *Self, hook: ?EventHook) void {
            self.event_hook = hook;
        }

        pub fn run(self: *Self) void {
            self.app.run();
        }

        pub fn stop(self: *Self) void {
            self.closed = true;
            self.app.stop();
        }

        pub fn clipboardRead(self: *Self, allocator: Allocator) !?[]u8 {
            return self.app.clipboardRead(allocator);
        }

        pub fn clipboardWrite(self: *Self, text: []const u8) !void {
            try self.app.clipboardWrite(text);
        }

        fn writeClipboardCb(context: *anyopaque, text: []const u8) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            try self.app.clipboardWrite(text);
        }

        fn readClipboardCb(context: *anyopaque, allocator: Allocator) anyerror!?[]u8 {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.app.clipboardRead(allocator);
        }

        pub fn document(self: *Self) *dom.Document {
            return self.ui_window.document();
        }

        pub fn window(self: *Self) *window_mod.Window {
            return self.ui_window;
        }

        pub fn fdWatcher(self: *Self) fd_watcher.FdWatcher {
            return self.app.fdWatcher();
        }

        pub fn installDefaultMenu(self: *Self, app_name: []const u8) void {
            if (@hasDecl(P.App, "installDefaultMenu")) {
                self.app.installDefaultMenu(app_name);
            }
        }

        pub fn setMonospaceFont(self: *Self, family: style_mod.FontFamilyId, size_pt: f32) style_mod.ViewportMetrics {
            const clamped = std.math.clamp(size_pt, 6.0, 100.0);
            if (@hasDecl(P.Text, "cellMetricsForFont")) {
                const m = self.text.cellMetricsForFont(.{ .family = family, .size_px = clamped });
                return self.updateCellMetrics(m.width, m.height);
            }
            const m = self.text.textEngine().fontMetrics(.{ .family = family, .size_px = clamped });
            const w = self.text.textEngine().measureSpan(.{ .family = family, .size_px = clamped }, "M");
            return self.updateCellMetrics(
                @max(1.0, @as(f32, @floatCast(w.toFloat()))),
                @max(1.0, @as(f32, @floatCast(m.line_height.toFloat()))),
            );
        }

        pub fn setImeSuppressed(self: *Self, suppressed: bool) void {
            if (self.ime_suppressed == suppressed) return;
            self.ime_suppressed = suppressed;
            if (suppressed) self.native_window.cancelImeComposition();
            self.syncImeState();
        }

        pub fn updateCellMetrics(self: *Self, cell_width_px: f32, cell_height_px: f32) style_mod.ViewportMetrics {
            const cw = @max(cell_width_px, 1.0);
            const ch = @max(cell_height_px, 1.0);
            if (@hasDecl(P.App, "setCellMetrics")) {
                self.app.setCellMetrics(cw, ch);
            }
            if (@hasField(P.Window, "cell_width_px")) {
                self.native_window.cell_width_px = cw;
                self.native_window.cell_height_px = ch;
            }
            const cur = self.native_window.metrics();
            const next = style_mod.ViewportMetrics.gui(
                @floatCast(cur.width.toFloat()),
                @floatCast(cur.height.toFloat()),
                cur.scale_factor,
                cw,
                ch,
            );
            self.ui_window.resizeViewport(next);
            return next;
        }

        pub fn syncImeState(self: *Self) void {
            if (self.ime_suppressed) {
                self.native_window.setImeEnabled(false);
                return;
            }
            if (self.ui_window.resolveImeCursorRect()) |rect| {
                self.native_window.setImeEnabled(true);
                self.native_window.setImeCursorRect(rect);
                return;
            }
            const doc = self.ui_window.document();
            const focused_input = if (doc.focusedElement()) |node| node.isTag(.input) else false;
            self.native_window.setImeEnabled(focused_input);
        }

        pub fn renderFrame(self: *Self) !*const display_list.DisplayList {
            const list = try self.ui_window.paintDisplayList();
            self.native_window.setCursor(self.ui_window.pointer);
            self.syncImeState();
            try self.renderer.submitFrame(list, self.clear_color);
            const images = self.ui_window.document().images;
            images.beginPresented();
            for (list.items()) |cmd| {
                if (cmd == .draw_image) {
                    if (cmd.draw_image.entry) |entry| images.markPresented(entry);
                }
            }
            images.endPresented();
            return list;
        }

        pub fn dispatchOsEvent(self: *Self, os_event: types.OsEvent) void {
            _ = self.dispatchOsEventConsumed(os_event);
        }

        pub fn dispatchOsEventConsumed(self: *Self, os_event: types.OsEvent) bool {
            self.override_consumed = null;
            if (self.event_hook) |hook| {
                if (hook.before_event) |before| {
                    if (before(hook.context, os_event)) {
                        const result = self.override_consumed orelse true;
                        self.override_consumed = null;
                        return result;
                    }
                }
            }
            var consumed = false;
            switch (os_event) {
                .resize => |metrics| {
                    self.ui_window.resizeViewport(metrics);
                    const w_px: u32 = @max(1, @as(u32, @intFromFloat(@round(metrics.width.toFloat() * metrics.scale_factor))));
                    const h_px: u32 = @max(1, @as(u32, @intFromFloat(@round(metrics.height.toFloat() * metrics.scale_factor))));
                    self.renderer.resize(w_px, h_px, metrics.scale_factor);
                    self.ui_window.requestPresentation();
                },
                .close_requested => {
                    self.closed = true;
                    self.app.stop();
                },
                .focus_changed => |focused| {
                    if (!focused) {
                        self.mouse_press = null;
                        self.mouse_moved = false;
                        self.native_window.cancelImeComposition();
                        _ = self.ui_window.cancelPointer();
                    }
                },
                .key => |key_ev| {
                    var copy = key_ev;
                    self.ui_window.document().dispatchEvent(&copy);
                    consumed = copy.default_prevented;
                    self.syncImeState();
                    if (copy.kind == .down) self.ui_window.requestPresentation();
                },
                .mouse => |mouse_ev| {
                    var copy = mouse_ev;
                    const doc = self.ui_window.document();
                    const generation = doc.currentGeneration();
                    if (copy.kind == .down and copy.button == .left) {
                        const hit = self.ui_window.elementFromPointLogical(copy.logicalX(), copy.logicalY()) catch null;
                        self.mouse_press = .{
                            .x = copy.client_x,
                            .y = copy.client_y,
                            .had_activation_control = if (hit) |node| window_mod.Window.activationControl(node) != null else false,
                        };
                        self.mouse_moved = false;
                    } else if (copy.kind == .move and copy.button == .left) {
                        if (self.mouse_press) |press| {
                            if (@abs(copy.client_x - press.x) > 4.0 or @abs(copy.client_y - press.y) > 4.0) {
                                self.mouse_moved = true;
                            }
                        }
                    }
                    const hover_changed = self.ui_window.dispatchMouseAt(&copy) catch false;
                    if (copy.kind == .up and copy.button == .left) {
                        if (self.mouse_press) |press| {
                            if (!self.mouse_moved and !press.had_activation_control and !copy.default_prevented and generation.isCurrent()) {
                                const press_target = self.ui_window.elementFromPointLogical(
                                    style_mod.LayoutUnit.fromFloat(press.x),
                                    style_mod.LayoutUnit.fromFloat(press.y),
                                ) catch null;
                                const release_target = self.ui_window.elementFromPointLogical(copy.logicalX(), copy.logicalY()) catch null;
                                if (release_target orelse press_target) |fallback| {
                                    const click_target = if (press_target != null and release_target != null)
                                        event_mod.commonInclusiveAncestor(press_target.?, release_target.?) orelse fallback
                                    else
                                        fallback;
                                    var click = event_mod.MouseEvent{
                                        .kind = .click,
                                        .is_trusted = true,
                                        .button = .left,
                                        .x = copy.x,
                                        .y = copy.y,
                                        .client_x = copy.client_x,
                                        .client_y = copy.client_y,
                                        .has_client_coords = copy.has_client_coords,
                                        .mods = copy.mods,
                                        .detail = copy.detail,
                                    };
                                    doc.dispatchMouse(click_target, &click);
                                    if (!click.default_prevented and generation.isCurrent()) {
                                        if (anchorHref(click_target)) |href| {
                                            if (@hasDecl(P.App, "openUrl")) {
                                                _ = self.app.openUrl(href);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        self.mouse_press = null;
                        self.mouse_moved = false;
                    }
                    self.native_window.setCursor(self.ui_window.pointer);
                    self.syncImeState();
                    if (hover_changed or copy.kind != .move or copy.button != .none) self.ui_window.requestPresentation();
                },
                .composition => |comp_ev| {
                    var copy = comp_ev;
                    _ = self.ui_window.document().dispatchComposition(&copy);
                    self.syncImeState();
                    self.ui_window.requestPresentation();
                },
                .redraw => {
                    _ = self.renderFrame() catch {};
                },
                .menu_command, .wake => {},
            }
            if (self.event_hook) |hook| {
                if (hook.after_event) |after| after(hook.context, os_event);
            }
            return consumed;
        }

        fn onOsEvent(context: *anyopaque, os_event: types.OsEvent) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            if (!self.ready) return false;
            return self.dispatchOsEventConsumed(os_event);
        }

        fn requestPresentationCb(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.native_window.requestRedraw();
        }
    };
}

fn anchorHref(target: *dom.Node) ?[]const u8 {
    var cur: ?*dom.Node = target;
    while (cur) |node| : (cur = node.parent) {
        if (node.isTag(.a)) {
            if (node.getAttribute("href")) |href| {
                const trimmed = std.mem.trim(u8, href, " \t\r\n");
                if (trimmed.len > 0) return trimmed;
            }
        }
    }
    return null;
}
