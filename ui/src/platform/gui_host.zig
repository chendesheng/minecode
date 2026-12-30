//! Comptime-parameterized single-window GUI host wiring a `Platform` backend
//! (`App`, `Window`, `Renderer`, `Text`, `ImageSink`) to a `ui.Window`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const display_list = @import("../render/display_list.zig");
const dom = @import("../dom/dom.zig");
const platform = @import("platform.zig");
const style_mod = @import("../style/style.zig");
const types = @import("types.zig");
const window_mod = @import("../window.zig");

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
        closed: bool = false,

        /// Heap-allocates a stable `GuiHost` so callbacks (`AppCallbacks`,
        /// `PresentationScheduler`, `TextEngine`, `ImageSink`) stay valid.
        pub fn create(allocator: Allocator, config: types.WindowConfig) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            var app = try P.App.init(allocator, .{
                .context = self,
                .on_event = onOsEvent,
            });
            errdefer app.deinit();

            var native_window = try P.Window.create(&app, config);
            errdefer native_window.destroy();

            var renderer = try P.Renderer.init(allocator, &native_window);
            errdefer renderer.deinit();

            var text = try P.Text.init(allocator);
            errdefer text.deinit();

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
            doc.setTextEngine(self.text.textEngine());
            doc.images.setSink(self.image_sink.imageSink());
            self.ui_window.setPresentationScheduler(.{
                .context = self,
                .request = requestPresentationCb,
            });
            return self;
        }

        pub fn destroy(self: *Self) void {
            self.ui_window.setPresentationScheduler(null);
            self.ui_window.document().setTextEngine(null);
            self.ui_window.document().images.setSink(null);
            self.ui_window.deinit();
            self.allocator.destroy(self.ui_window);
            self.text.deinit();
            self.renderer.deinit();
            self.native_window.destroy();
            self.app.deinit();
            self.allocator.destroy(self);
        }

        pub fn document(self: *Self) *dom.Document {
            return self.ui_window.document();
        }

        pub fn window(self: *Self) *window_mod.Window {
            return self.ui_window;
        }

        pub fn renderFrame(self: *Self) !*const display_list.DisplayList {
            const list = try self.ui_window.paintDisplayList();
            self.native_window.setCursor(self.ui_window.pointer);
            if (self.ui_window.document().textInputState()) |state| {
                self.native_window.setImeEnabled(true);
                self.native_window.setImeCursorRect(state.caret_rect);
            } else {
                self.native_window.setImeEnabled(false);
            }
            try self.renderer.submitFrame(list, self.clear_color);
            return list;
        }

        pub fn dispatchOsEvent(self: *Self, os_event: types.OsEvent) void {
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
                        self.native_window.cancelImeComposition();
                        _ = self.ui_window.cancelPointer();
                    }
                },
                .key => |key_ev| {
                    var copy = key_ev;
                    self.ui_window.document().dispatchEvent(&copy);
                },
                .mouse => |mouse_ev| {
                    var copy = mouse_ev;
                    _ = self.ui_window.dispatchMouseAt(&copy) catch {};
                    self.native_window.setCursor(self.ui_window.pointer);
                },
                .composition => |comp_ev| {
                    var copy = comp_ev;
                    _ = self.ui_window.document().dispatchComposition(&copy);
                },
                .redraw => {
                    _ = self.renderFrame() catch {};
                },
                .wake => {},
            }
        }

        fn onOsEvent(context: *anyopaque, os_event: types.OsEvent) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.dispatchOsEvent(os_event);
        }

        fn requestPresentationCb(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.native_window.requestRedraw();
        }
    };
}
