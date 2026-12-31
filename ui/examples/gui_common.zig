//! Shared runner for launching any `common.Example` inside a native GUI
//! window (`ui.GuiHost(ui.platform.Native)`).
//!
//! Translates the GUI viewport's logical size and cell metrics into the
//! `common.Size` contract used by the gallery examples, routes `example.overlay`
//! events (e.g. `ContextMenu`), drives `WorkerIo` and `Window` animation timers
//! through the native runloop wake mechanism, handles `Cmd+Q` / `Ctrl+Q` exit,
//! and rebuilds scenes that opt into `rebuild_after_event`.

const std = @import("std");
const ui = @import("ui");
const common = @import("common.zig");

const Allocator = std.mem.Allocator;

pub const GuiExampleOptions = struct {
    title: ?[]const u8 = null,
    width: f32 = 960,
    height: f32 = 680,
    min_width: f32 = 420,
    min_height: f32 = 300,
    font_family: ui.FontFamilyId = .monospace,
    font_size_px: f32 = 14.0,
    clear_color: ui.Color = .{ .r = 14, .g = 14, .b = 20 },
    io: ?std.Io = null,
};

const HostType = ui.GuiHost(ui.platform.Native);

const Runner = struct {
    host: *HostType,
    example: *common.Example,
    options: GuiExampleOptions,
    worker_io: ?*ui.WorkerIo = null,
    animation_scheduled: bool = false,
    spinner_delay_ms: ?u64 = null,

    fn currentSize(self: *const Runner) common.Size {
        const doc = self.host.document();
        const vp = doc.viewport;
        return .{
            .width = @max(doc.cols, 1),
            .height = @max(doc.rows, 1),
            .cell = .{
                .width_px = @max(1, @as(u16, @intFromFloat(@round(vp.cell_width.toFloat())))),
                .height_px = @max(1, @as(u16, @intFromFloat(@round(vp.cell_height.toFloat())))),
            },
        };
    }

    fn rebuild(self: *Runner) !void {
        const doc = self.host.document();
        doc.clear();
        const root = try doc.createElement(.div);
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .font_family = self.options.font_family,
            .font_size = self.options.font_size_px,
            .background = self.options.clear_color,
            .overflow = .hidden,
        });
        doc.setRoot(root);
        try self.example.build(self.example.context, doc, root, self.currentSize());
        self.host.window().requestPresentation();
    }

    fn wakeFromWorker(context: *anyopaque) void {
        const host: *HostType = @ptrCast(@alignCast(context));
        host.app.wake();
    }

    fn scheduleAnimation(context: *anyopaque, delay_ms: ?u64) void {
        const self: *Runner = @ptrCast(@alignCast(context));
        self.animation_scheduled = delay_ms != null;
        self.spinner_delay_ms = delay_ms;
        self.syncWakeTimer();
    }

    fn syncWakeTimer(self: *Runner) void {
        const worker_ms: ?u64 = if (self.worker_io) |worker|
            if (worker.nextTimeoutMs(-1)) |ms| @intCast(@max(ms, 0)) else null
        else
            null;
        const delay_ms: ?u64 = if (self.spinner_delay_ms) |s|
            (if (worker_ms) |w| @min(s, w) else s)
        else
            worker_ms;
        self.host.app.wakeAfter(delay_ms);
    }

    fn isQuitKey(event: ui.KeyEvent) bool {
        if (event.kind != .down) return false;
        if (!(event.mods.meta or event.mods.ctrl) or event.mods.alt) return false;
        return switch (event.key) {
            .char => |ch| ch == 'q' or ch == 'Q',
            else => false,
        };
    }

    fn beforeEvent(context: *anyopaque, os_event: ui.platform.types.OsEvent) bool {
        const self: *Runner = @ptrCast(@alignCast(context));
        switch (os_event) {
            .key => |key_ev| {
                if (isQuitKey(key_ev)) {
                    self.host.stop();
                    return true;
                }
                if (key_ev.kind == .down) {
                    if (self.example.overlay) |overlay| {
                        if (overlay.key_down) |handler| {
                            var copy = key_ev;
                            if (handler(overlay.context, &copy)) {
                                self.host.window().requestPresentation();
                                return true;
                            }
                        }
                    }
                }
            },
            .mouse => |mouse_ev| {
                if (self.example.overlay) |overlay| {
                    if (overlay.mouse) |handler| {
                        var copy = mouse_ev;
                        if (handler(overlay.context, &copy)) {
                            self.host.window().requestPresentation();
                            return true;
                        }
                    }
                }
            },
            else => {},
        }
        return false;
    }

    fn afterEvent(context: *anyopaque, os_event: ui.platform.types.OsEvent) void {
        const self: *Runner = @ptrCast(@alignCast(context));
        switch (os_event) {
            .resize => {
                self.rebuild() catch {};
            },
            .key => |key_ev| {
                if (key_ev.kind == .down and self.example.rebuild_after_event) {
                    self.rebuild() catch {};
                }
            },
            .mouse => |mouse_ev| {
                if (self.example.rebuild_after_event and mouse_ev.kind != .move) {
                    self.rebuild() catch {};
                }
            },
            .composition => {
                if (self.example.rebuild_after_event) {
                    self.rebuild() catch {};
                }
            },
            .redraw => {
                self.syncWakeTimer();
            },
            .wake => {
                var drained = false;
                if (self.worker_io) |worker| {
                    while (worker.dispatch()) drained = true;
                }
                if (self.animation_scheduled) {
                    self.animation_scheduled = false;
                    self.spinner_delay_ms = null;
                    self.host.window().tickAnimations();
                    drained = true;
                }
                if (drained) self.host.window().requestPresentation();
                self.syncWakeTimer();
            },
            else => {},
        }
    }
};

pub fn runGuiExample(
    allocator: Allocator,
    example: *common.Example,
    options: GuiExampleOptions,
) !void {
    var worker_io: ?ui.WorkerIo = null;
    if (options.io) |backing_io| {
        worker_io = try ui.WorkerIo.init(allocator, backing_io, .{});
    }
    defer if (worker_io) |*worker| worker.deinit();

    defer if (example.deinit) |deinit_fn| deinit_fn(example.context);

    const host = try HostType.create(allocator, .{
        .title = options.title orelse example.title,
        .width = options.width,
        .height = options.height,
        .min_width = options.min_width,
        .min_height = options.min_height,
        .resizable = true,
    });
    defer host.destroy();
    host.clear_color = options.clear_color;

    if (worker_io) |*worker| {
        worker.setWake(.{ .context = host, .notify = Runner.wakeFromWorker });
        if (example.provide_io) |provide| provide(example.context, worker.io());
    }
    defer if (worker_io) |*worker| worker.setWake(null);

    var runner = Runner{
        .host = host,
        .example = example,
        .options = options,
        .worker_io = if (worker_io) |*worker| worker else null,
    };
    host.window().setAnimationScheduler(.{ .context = &runner, .schedule = Runner.scheduleAnimation });
    defer host.window().setAnimationScheduler(null);
    defer host.app.wakeAfter(null);

    host.setEventHook(.{
        .context = &runner,
        .before_event = Runner.beforeEvent,
        .after_event = Runner.afterEvent,
    });
    defer host.setEventHook(null);

    try runner.rebuild();
    _ = try host.renderFrame();
    host.run();

    if (example.shutdown) |shutdown_fn| shutdown_fn(example.context);
}
