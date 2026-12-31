//! macOS native GUI platform backend (AppKit + Metal + CoreText + IME).
//!
//! Satisfies `ui.platform.validatePlatform` at comptime and bridges to the
//! thin ARC Objective-C shims (`app_window.m`, `metal_renderer.m`,
//! `coretext_bridge.m`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const box = @import("../../layout/box.zig");
const decode = @import("../../image/decode.zig");
const display_list = @import("../../render/display_list.zig");
const event_mod = @import("../../dom/event.zig");
const fd_watcher = @import("../../runtime/fd_watcher.zig");
const image_loader = @import("../../image/loader.zig");
const metal_mod = @import("metal.zig");
const style_mod = @import("../../style/style.zig");
const text_mod = @import("text.zig");
const types = @import("../types.zig");
const utf8_utf16 = @import("utf8_utf16.zig");

const Unit = style_mod.LayoutUnit;

pub const Text = text_mod.Text;

const UiMacApp = opaque {};
const UiMacWindow = opaque {};
const UiMacFdSource = opaque {};

const UiMacCallbacks = extern struct {
    context: ?*anyopaque,
    on_resize: ?*const fn (?*anyopaque, f32, f32, f32) callconv(.c) void,
    on_close: ?*const fn (?*anyopaque) callconv(.c) void,
    on_focus: ?*const fn (?*anyopaque, bool) callconv(.c) void,
    on_redraw: ?*const fn (?*anyopaque) callconv(.c) void,
    on_wake: ?*const fn (?*anyopaque) callconv(.c) void,
    on_key: ?*const fn (?*anyopaque, bool, u16, u8, bool, bool, ?[*]const u8, usize) callconv(.c) bool,
    on_mouse: ?*const fn (?*anyopaque, u8, u8, f32, f32, u8, u32, f32, f32, bool) callconv(.c) void,
    on_ime_marked: ?*const fn (?*anyopaque, ?[*]const u8, usize, u32, u32) callconv(.c) void,
    on_ime_insert: ?*const fn (?*anyopaque, ?[*]const u8, usize) callconv(.c) void,
    on_ime_unmark: ?*const fn (?*anyopaque) callconv(.c) void,
    on_menu_command: ?*const fn (?*anyopaque, u32) callconv(.c) void,
};

extern "c" fn ui_mac_app_create(callbacks: UiMacCallbacks) ?*UiMacApp;
extern "c" fn ui_mac_app_destroy(app: *UiMacApp) void;
extern "c" fn ui_mac_app_install_default_menu(app: *UiMacApp, app_name_utf8: [*:0]const u8) void;
extern "c" fn ui_mac_app_run(app: *UiMacApp) void;
extern "c" fn ui_mac_app_stop(app: *UiMacApp) void;
extern "c" fn ui_mac_app_wake(app: *UiMacApp) void;
extern "c" fn ui_mac_app_wake_after(app: *UiMacApp, delay_ms: u64) void;
extern "c" fn ui_mac_app_cancel_wake_timer(app: *UiMacApp) void;
extern "c" fn ui_mac_clipboard_read(out_len: *usize) ?[*]u8;
extern "c" fn ui_mac_clipboard_write(utf8: [*]const u8, len: usize) bool;
extern "c" fn ui_mac_open_url(utf8: [*]const u8, len: usize) bool;
extern "c" fn ui_mac_free(ptr: ?*anyopaque) void;
extern "c" fn ui_mac_fd_watch(
    fd: c_int,
    read_ev: bool,
    write_ev: bool,
    ctx: ?*anyopaque,
    on_ready: *const fn (?*anyopaque, i16) callconv(.c) void,
) ?*UiMacFdSource;
extern "c" fn ui_mac_fd_update(src: *UiMacFdSource, read_ev: bool, write_ev: bool) void;
extern "c" fn ui_mac_fd_unwatch(src: *UiMacFdSource) void;

extern "c" fn ui_mac_window_create(
    app: *UiMacApp,
    title_utf8: [*:0]const u8,
    width_pt: f32,
    height_pt: f32,
    min_width_pt: f32,
    min_height_pt: f32,
    resizable: bool,
) ?*UiMacWindow;
extern "c" fn ui_mac_window_destroy(win: *UiMacWindow) void;
extern "c" fn ui_mac_window_set_title(win: *UiMacWindow, title_utf8: [*:0]const u8) void;
extern "c" fn ui_mac_window_get_metrics(win: *UiMacWindow, out_w: *f32, out_h: *f32, out_scale: *f32) void;
extern "c" fn ui_mac_window_request_redraw(win: *UiMacWindow) void;
extern "c" fn ui_mac_window_set_cursor(win: *UiMacWindow, pointer_id: u8) void;
extern "c" fn ui_mac_window_set_ime_enabled(win: *UiMacWindow, enabled: bool) void;
extern "c" fn ui_mac_window_set_ime_cursor_rect(win: *UiMacWindow, x: f32, y: f32, w: f32, h: f32) void;
extern "c" fn ui_mac_window_cancel_ime(win: *UiMacWindow) void;
extern "c" fn ui_mac_window_metal_layer(win: *UiMacWindow) ?*anyopaque;

const CallbackState = struct {
    callbacks: types.AppCallbacks,
    cell_width_px: f32 = 8.0,
    cell_height_px: f32 = 16.0,
    scroll_accum_x: f32 = 0.0,
    scroll_accum_y: f32 = 0.0,
    composing: bool = false,
};

const FdSlot = struct {
    source: ?*UiMacFdSource = null,
    context: *anyopaque = undefined,
    on_ready: fd_watcher.FdCallback = undefined,
    generation: u32 = 0,
    active: bool = false,
};

const FdTrampoline = struct {
    app: *App,
    index: usize,
    generation: u32,
};

pub const App = struct {
    allocator: Allocator,
    handle: *UiMacApp,
    state: *CallbackState,
    fd_slots: std.ArrayList(FdSlot) = .empty,
    fd_trampolines: std.ArrayList(?*FdTrampoline) = .empty,
    next_fd_generation: u32 = 1,

    pub fn init(allocator: Allocator, callbacks: types.AppCallbacks) !App {
        const state = try allocator.create(CallbackState);
        errdefer allocator.destroy(state);
        state.* = .{ .callbacks = callbacks };

        const handle = ui_mac_app_create(.{
            .context = state,
            .on_resize = onResize,
            .on_close = onClose,
            .on_focus = onFocus,
            .on_redraw = onRedraw,
            .on_wake = onWake,
            .on_key = onKey,
            .on_mouse = onMouse,
            .on_ime_marked = onImeMarked,
            .on_ime_insert = onImeInsert,
            .on_ime_unmark = onImeUnmark,
            .on_menu_command = onMenuCommand,
        }) orelse return error.AppInitFailed;

        return .{
            .allocator = allocator,
            .handle = handle,
            .state = state,
        };
    }

    pub fn deinit(self: *App) void {
        for (self.fd_slots.items) |*slot| {
            if (slot.active) {
                if (slot.source) |src| ui_mac_fd_unwatch(src);
                slot.source = null;
                slot.active = false;
            }
        }
        for (self.fd_trampolines.items) |maybe_tramp| {
            if (maybe_tramp) |tramp| self.allocator.destroy(tramp);
        }
        self.fd_trampolines.deinit(self.allocator);
        self.fd_slots.deinit(self.allocator);
        ui_mac_app_destroy(self.handle);
        self.allocator.destroy(self.state);
        self.* = undefined;
    }

    pub fn fdWatcher(self: *App) fd_watcher.FdWatcher {
        return .{
            .context = self,
            .register_fd = registerFdCb,
            .update_fd = updateFdCb,
            .unregister_fd = unregisterFdCb,
        };
    }

    fn onFdReadyC(ctx: ?*anyopaque, revents: i16) callconv(.c) void {
        const tramp: *FdTrampoline = @ptrCast(@alignCast(ctx orelse return));
        const self = tramp.app;
        if (tramp.index >= self.fd_slots.items.len) return;
        const slot = self.fd_slots.items[tramp.index];
        if (!slot.active or slot.generation != tramp.generation) return;
        slot.on_ready(slot.context, revents);
    }

    fn registerFdCb(
        ctx: *anyopaque,
        fd: fd_watcher.Fd,
        events: i16,
        cb_ctx: *anyopaque,
        on_ready: fd_watcher.FdCallback,
    ) anyerror!fd_watcher.FdRegistration {
        const self: *App = @ptrCast(@alignCast(ctx));
        const generation = self.next_fd_generation;
        self.next_fd_generation +%= 1;

        var index: usize = self.fd_slots.items.len;
        for (self.fd_slots.items, 0..) |slot, i| {
            if (!slot.active) {
                index = i;
                break;
            }
        }
        if (index == self.fd_slots.items.len) {
            try self.fd_slots.append(self.allocator, .{});
            try self.fd_trampolines.append(self.allocator, null);
        }

        const tramp = if (self.fd_trampolines.items[index]) |existing| existing else blk: {
            const created = try self.allocator.create(FdTrampoline);
            self.fd_trampolines.items[index] = created;
            break :blk created;
        };
        tramp.* = .{ .app = self, .index = index, .generation = generation };

        const read_ev = (events & std.posix.POLL.IN) != 0;
        const write_ev = (events & std.posix.POLL.OUT) != 0;
        const src = ui_mac_fd_watch(@intCast(fd), read_ev, write_ev, tramp, onFdReadyC) orelse return error.FdWatchFailed;

        self.fd_slots.items[index] = .{
            .source = src,
            .context = cb_ctx,
            .on_ready = on_ready,
            .generation = generation,
            .active = true,
        };
        return .{ .index = index, .generation = generation };
    }

    fn updateFdCb(ctx: *anyopaque, reg: fd_watcher.FdRegistration, events: i16) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (reg.index >= self.fd_slots.items.len) return;
        const slot = &self.fd_slots.items[reg.index];
        if (!slot.active or slot.generation != reg.generation) return;
        if (slot.source) |src| {
            const read_ev = (events & std.posix.POLL.IN) != 0;
            const write_ev = (events & std.posix.POLL.OUT) != 0;
            ui_mac_fd_update(src, read_ev, write_ev);
        }
    }

    fn unregisterFdCb(ctx: *anyopaque, reg: fd_watcher.FdRegistration) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (reg.index >= self.fd_slots.items.len) return;
        const slot = &self.fd_slots.items[reg.index];
        if (!slot.active or slot.generation != reg.generation) return;
        slot.active = false;
        if (slot.source) |src| {
            ui_mac_fd_unwatch(src);
            slot.source = null;
        }
    }

    pub fn installDefaultMenu(self: *App, app_name: []const u8) void {
        const name_z = self.allocator.dupeSentinel(u8, app_name, 0) catch return;
        defer self.allocator.free(name_z);
        ui_mac_app_install_default_menu(self.handle, name_z.ptr);
    }

    pub fn setCellMetrics(self: *App, cell_width_px: f32, cell_height_px: f32) void {
        self.state.cell_width_px = @max(cell_width_px, 1.0);
        self.state.cell_height_px = @max(cell_height_px, 1.0);
    }

    pub fn run(self: *App) void {
        ui_mac_app_run(self.handle);
    }

    pub fn stop(self: *App) void {
        ui_mac_app_stop(self.handle);
    }

    pub fn wake(self: *App) void {
        ui_mac_app_wake(self.handle);
    }

    pub fn wakeAfter(self: *App, delay_ms: ?u64) void {
        if (delay_ms) |ms| {
            ui_mac_app_wake_after(self.handle, ms);
        } else {
            ui_mac_app_cancel_wake_timer(self.handle);
        }
    }

    pub fn clipboardRead(_: *App, allocator: Allocator) !?[]u8 {
        var len: usize = 0;
        const ptr = ui_mac_clipboard_read(&len) orelse return null;
        defer ui_mac_free(ptr);
        const copy = try allocator.alloc(u8, len);
        @memcpy(copy, ptr[0..len]);
        return copy;
    }

    pub fn clipboardWrite(_: *App, text: []const u8) !void {
        if (!ui_mac_clipboard_write(text.ptr, text.len)) return error.ClipboardWriteFailed;
    }

    pub fn openUrl(_: *App, url: []const u8) bool {
        if (url.len == 0) return false;
        return ui_mac_open_url(url.ptr, url.len);
    }

    fn stateFrom(ctx: ?*anyopaque) *CallbackState {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn onResize(ctx: ?*anyopaque, w: f32, h: f32, scale: f32) callconv(.c) void {
        const st = stateFrom(ctx);
        const m = style_mod.ViewportMetrics.gui(w, h, scale, st.cell_width_px, st.cell_height_px);
        _ = st.callbacks.on_event(st.callbacks.context, .{ .resize = m });
    }

    fn onClose(ctx: ?*anyopaque) callconv(.c) void {
        const st = stateFrom(ctx);
        _ = st.callbacks.on_event(st.callbacks.context, .close_requested);
    }

    fn onFocus(ctx: ?*anyopaque, focused: bool) callconv(.c) void {
        const st = stateFrom(ctx);
        _ = st.callbacks.on_event(st.callbacks.context, .{ .focus_changed = focused });
    }

    fn onRedraw(ctx: ?*anyopaque) callconv(.c) void {
        const st = stateFrom(ctx);
        _ = st.callbacks.on_event(st.callbacks.context, .redraw);
    }

    fn onWake(ctx: ?*anyopaque) callconv(.c) void {
        const st = stateFrom(ctx);
        _ = st.callbacks.on_event(st.callbacks.context, .wake);
    }

    fn onKey(
        ctx: ?*anyopaque,
        is_up: bool,
        keycode: u16,
        mods_mask: u8,
        repeat: bool,
        is_composing: bool,
        utf8_ptr: ?[*]const u8,
        utf8_len: usize,
    ) callconv(.c) bool {
        const st = stateFrom(ctx);
        const mods = decodeMods(mods_mask);
        const slice: []const u8 = if (utf8_ptr) |p| p[0..utf8_len] else "";
        const mapped = mapKey(keycode, mods, slice) orelse return false;
        const key_ev = event_mod.KeyEvent{
            .kind = if (is_up) .up else .down,
            .key = mapped.key,
            .mods = mods,
            .repeat = repeat,
            .is_composing = is_composing,
            .physical_code = mapped.code,
        };
        return st.callbacks.on_event(st.callbacks.context, .{ .key = key_ev });
    }

    fn onMouse(
        ctx: ?*anyopaque,
        kind_raw: u8,
        btn_raw: u8,
        x_pt: f32,
        y_pt: f32,
        mods_mask: u8,
        click_count: u32,
        delta_x: f32,
        delta_y: f32,
        is_pixel_wheel: bool,
    ) callconv(.c) void {
        const st = stateFrom(ctx);
        const kind: event_mod.MouseKind = switch (kind_raw) {
            0 => .down,
            1 => .move,
            2 => .up,
            3 => .wheel,
            else => .cancel,
        };
        const button: event_mod.MouseButton = switch (btn_raw) {
            1 => .left,
            2 => .middle,
            3 => .right,
            else => .none,
        };
        const cell_x: usize = @intFromFloat(@max(0.0, @floor(x_pt / st.cell_width_px)));
        const cell_y: usize = @intFromFloat(@max(0.0, @floor(y_pt / st.cell_height_px)));
        var line_dx: i32 = 0;
        var line_dy: i32 = 0;
        if (kind == .wheel) {
            if (is_pixel_wheel) {
                st.scroll_accum_x += delta_x;
                st.scroll_accum_y += delta_y;
                const steps_x = @trunc(st.scroll_accum_x / st.cell_width_px);
                const steps_y = @trunc(st.scroll_accum_y / st.cell_height_px);
                st.scroll_accum_x -= steps_x * st.cell_width_px;
                st.scroll_accum_y -= steps_y * st.cell_height_px;
                line_dx = @intFromFloat(steps_x);
                line_dy = @intFromFloat(steps_y);
            } else {
                line_dx = @intFromFloat(@round(delta_x * 3.0));
                line_dy = @intFromFloat(@round(delta_y * 3.0));
            }
        }
        _ = st.callbacks.on_event(st.callbacks.context, .{ .mouse = .{
            .kind = kind,
            .is_trusted = true,
            .x = cell_x,
            .y = cell_y,
            .client_x = x_pt,
            .client_y = y_pt,
            .has_client_coords = true,
            .button = button,
            .mods = decodeMods(mods_mask),
            .detail = click_count,
            .delta_x = line_dx,
            .delta_y = line_dy,
            .wheel_mode = if (is_pixel_wheel) .pixel else .line,
            .wheel_delta_x_px = if (is_pixel_wheel) delta_x else delta_x * st.cell_width_px * 3.0,
            .wheel_delta_y_px = if (is_pixel_wheel) delta_y else delta_y * st.cell_height_px * 3.0,
        } });
    }

    fn onImeMarked(
        ctx: ?*anyopaque,
        utf8_ptr: ?[*]const u8,
        utf8_len: usize,
        sel_start_u16: u32,
        sel_len_u16: u32,
    ) callconv(.c) void {
        const st = stateFrom(ctx);
        const text: []const u8 = if (utf8_ptr) |p| p[0..utf8_len] else "";
        if (!st.composing) {
            st.composing = true;
            _ = st.callbacks.on_event(st.callbacks.context, .{ .composition = .{ .kind = .start } });
        }
        const sel_start = utf8_utf16.utf16OffsetToUtf8(text, sel_start_u16);
        const sel_end = utf8_utf16.utf16OffsetToUtf8(text, sel_start_u16 + sel_len_u16);
        _ = st.callbacks.on_event(st.callbacks.context, .{ .composition = .{
            .kind = .update,
            .data = text,
            .selected_start = sel_start,
            .selected_end = sel_end,
        } });
    }

    fn onImeInsert(ctx: ?*anyopaque, utf8_ptr: ?[*]const u8, utf8_len: usize) callconv(.c) void {
        const st = stateFrom(ctx);
        const text: []const u8 = if (utf8_ptr) |p| p[0..utf8_len] else "";
        if (st.composing) {
            st.composing = false;
            _ = st.callbacks.on_event(st.callbacks.context, .{ .composition = .{
                .kind = .end,
                .data = text,
            } });
        } else if (text.len > 0) {
            _ = st.callbacks.on_event(st.callbacks.context, .{ .key = .{
                .kind = .down,
                .key = .{ .text = text },
            } });
        }
    }

    fn onImeUnmark(ctx: ?*anyopaque) callconv(.c) void {
        const st = stateFrom(ctx);
        if (st.composing) {
            st.composing = false;
            _ = st.callbacks.on_event(st.callbacks.context, .{ .composition = .{
                .kind = .end,
                .data = "",
            } });
        }
    }

    fn onMenuCommand(ctx: ?*anyopaque, command_id: u32) callconv(.c) void {
        const st = stateFrom(ctx);
        _ = st.callbacks.on_event(st.callbacks.context, .{ .menu_command = command_id });
    }
};

pub const Window = struct {
    allocator: Allocator,
    handle: *UiMacWindow,
    cell_width_px: f32,
    cell_height_px: f32,

    pub fn create(app: *App, config: types.WindowConfig) !Window {
        const title_z = try app.allocator.dupeSentinel(u8, config.title, 0);
        defer app.allocator.free(title_z);

        app.state.cell_width_px = config.cell_width_px;
        app.state.cell_height_px = config.cell_height_px;

        const handle = ui_mac_window_create(
            app.handle,
            title_z.ptr,
            config.width,
            config.height,
            config.min_width,
            config.min_height,
            config.resizable,
        ) orelse return error.WindowCreateFailed;

        return .{
            .allocator = app.allocator,
            .handle = handle,
            .cell_width_px = config.cell_width_px,
            .cell_height_px = config.cell_height_px,
        };
    }

    pub fn destroy(self: *Window) void {
        ui_mac_window_destroy(self.handle);
        self.* = undefined;
    }

    pub fn setTitle(self: *Window, title: []const u8) void {
        const title_z = self.allocator.dupeSentinel(u8, title, 0) catch return;
        defer self.allocator.free(title_z);
        ui_mac_window_set_title(self.handle, title_z.ptr);
    }

    pub fn metrics(self: *const Window) style_mod.ViewportMetrics {
        var w: f32 = 800;
        var h: f32 = 600;
        var scale: f32 = 1.0;
        ui_mac_window_get_metrics(self.handle, &w, &h, &scale);
        return style_mod.ViewportMetrics.gui(w, h, scale, self.cell_width_px, self.cell_height_px);
    }

    pub fn requestRedraw(self: *Window) void {
        ui_mac_window_request_redraw(self.handle);
    }

    pub fn setCursor(self: *Window, pointer: style_mod.Pointer) void {
        comptime {
            std.debug.assert(@intFromEnum(style_mod.Pointer.default) == 0);
            std.debug.assert(@intFromEnum(style_mod.Pointer.no_drop) == 14);
            std.debug.assert(@intFromEnum(style_mod.Pointer.not_allowed) == 15);
            std.debug.assert(@intFromEnum(style_mod.Pointer.ns_resize) == 16);
            std.debug.assert(@intFromEnum(style_mod.Pointer.pointer) == 19);
            std.debug.assert(@intFromEnum(style_mod.Pointer.s_resize) == 21);
            std.debug.assert(@intFromEnum(style_mod.Pointer.text) == 24);
            std.debug.assert(@intFromEnum(style_mod.Pointer.vertical_text) == 25);
            std.debug.assert(@intFromEnum(style_mod.Pointer.w_resize) == 26);
        }
        ui_mac_window_set_cursor(self.handle, @intFromEnum(pointer));
    }

    pub fn setImeEnabled(self: *Window, enabled: bool) void {
        ui_mac_window_set_ime_enabled(self.handle, enabled);
    }

    pub fn setImeCursorRect(self: *Window, rect: style_mod.Rect) void {
        ui_mac_window_set_ime_cursor_rect(
            self.handle,
            @floatCast(rect.floatX()),
            @floatCast(rect.floatY()),
            @floatCast(rect.floatW()),
            @floatCast(rect.floatH()),
        );
    }

    pub fn cancelImeComposition(self: *Window) void {
        ui_mac_window_cancel_ime(self.handle);
    }

    pub fn metalLayer(self: *const Window) ?*anyopaque {
        return ui_mac_window_metal_layer(self.handle);
    }
};

pub const Renderer = struct {
    metal: metal_mod.MetalRenderer,

    pub fn init(allocator: Allocator, window: *Window) !Renderer {
        const m = window.metrics();
        const w_px: u32 = @max(1, @as(u32, @intFromFloat(@round(m.width.toFloat() * m.scale_factor))));
        const h_px: u32 = @max(1, @as(u32, @intFromFloat(@round(m.height.toFloat() * m.scale_factor))));
        return .{
            .metal = try metal_mod.MetalRenderer.init(allocator, window.metalLayer(), w_px, h_px, m.scale_factor),
        };
    }

    pub fn deinit(self: *Renderer) void {
        self.metal.deinit();
    }

    pub fn attachContext(self: *Renderer, text: *Text, box_tree: *const box.BoxTree) void {
        self.metal.attachContext(text, box_tree);
    }

    pub fn resize(self: *Renderer, width_px: u32, height_px: u32, scale: f32) void {
        self.metal.resize(width_px, height_px, scale);
    }

    pub fn uploadAtlasRegion(self: *Renderer, kind: types.AtlasKind, x: u32, y: u32, w: u32, h: u32, pixels: []const u8) !void {
        try self.metal.uploadAtlasRegion(kind, x, y, w, h, pixels);
    }

    pub fn uploadImage(self: *Renderer, id: u32, w: u32, h: u32, rgba: []const u8) !void {
        try self.metal.uploadImage(id, w, h, rgba);
    }

    pub fn uploadImagePng(self: *Renderer, id: u32, png_bytes: []const u8) !void {
        try self.metal.uploadImagePng(id, png_bytes);
    }

    pub fn updateImagePngRegion(self: *Renderer, id: u32, x: u32, y: u32, png_bytes: []const u8) !void {
        try self.metal.updateImagePngRegion(id, x, y, png_bytes);
    }

    pub fn releaseImage(self: *Renderer, id: u32) void {
        self.metal.releaseImage(id);
    }

    pub fn submitFrame(self: *Renderer, list: *const display_list.DisplayList, clear_color: style_mod.Color) !void {
        try self.metal.submitFrame(list, clear_color);
    }
};

/// macOS GPU `ImageSink` (assigns image IDs and uploads RGBA payloads to Metal;
/// Phase 4 extends PNG->RGBA decoding for full `example-markdown` SVG/PNG icons).
pub const ImageSink = struct {
    renderer: ?*Renderer = null,
    next_id: u32 = 1,

    pub fn imageSink(self: *ImageSink) image_loader.ImageSink {
        return .{
            .context = self,
            .is_enabled = isEnabled,
            .intrinsic_size = intrinsicSize,
            .on_entry_ready = onEntryReady,
            .on_frame_update = onFrameUpdate,
            .on_entry_destroyed = onEntryDestroyed,
        };
    }

    fn fromCtx(context: *anyopaque) *ImageSink {
        return @ptrCast(@alignCast(context));
    }

    fn isEnabled(_: *anyopaque) bool {
        return true;
    }

    fn intrinsicSize(_: *anyopaque, entry: *const image_loader.Entry) ?image_loader.IntrinsicSize {
        if (entry.width_px == 0 or entry.height_px == 0) return null;
        return .{
            .width = Unit.fromUsize(entry.width_px),
            .height = Unit.fromUsize(entry.height_px),
        };
    }

    fn onEntryReady(context: *anyopaque, entry: *image_loader.Entry) void {
        const self = fromCtx(context);
        if (entry.image_id == 0) {
            entry.image_id = self.next_id;
            self.next_id +%= 1;
            if (self.next_id == 0) self.next_id = 1;
        }
        if (self.renderer) |r| {
            switch (entry.payload) {
                .rgba => |bytes| r.uploadImage(entry.image_id, @intCast(entry.width_px), @intCast(entry.height_px), bytes) catch {},
                .png => |bytes| r.uploadImagePng(entry.image_id, bytes) catch {},
            }
        }
        entry.uploaded = true;
    }

    fn onFrameUpdate(context: *anyopaque, entry: *image_loader.Entry, payload: decode.Payload, patch: ?decode.Frame.Rect) anyerror!void {
        const self = fromCtx(context);
        if (self.renderer) |r| {
            switch (payload) {
                .rgba => |bytes| try r.uploadImage(entry.image_id, @intCast(entry.width_px), @intCast(entry.height_px), bytes),
                .png => |bytes| if (patch) |rect|
                    try r.updateImagePngRegion(entry.image_id, @intCast(rect.x), @intCast(rect.y), bytes)
                else
                    try r.uploadImagePng(entry.image_id, bytes),
            }
        }
        entry.client.queued = true;
    }

    fn onEntryDestroyed(context: *anyopaque, entry: *image_loader.Entry) void {
        const self = fromCtx(context);
        if (self.renderer) |r| {
            if (entry.image_id != 0) r.releaseImage(entry.image_id);
        }
    }
};

fn decodeMods(mask: u8) event_mod.Modifiers {
    return .{
        .shift = (mask & 1) != 0,
        .ctrl = (mask & 2) != 0,
        .alt = (mask & 4) != 0,
        .meta = (mask & 8) != 0,
    };
}

const MappedKey = struct {
    key: event_mod.Key,
    code: []const u8 = "",
};

fn mapKey(keycode: u16, mods: event_mod.Modifiers, utf8: []const u8) ?MappedKey {
    switch (keycode) {
        36, 76 => return .{ .key = .enter, .code = "Enter" },
        48 => return .{ .key = if (mods.shift) .backtab else .tab, .code = "Tab" },
        51 => return .{ .key = .backspace, .code = "Backspace" },
        53 => return .{ .key = .escape, .code = "Escape" },
        115 => return .{ .key = .home, .code = "Home" },
        116 => return .{ .key = .page_up, .code = "PageUp" },
        117 => return .{ .key = .delete, .code = "Delete" },
        119 => return .{ .key = .end, .code = "End" },
        121 => return .{ .key = .page_down, .code = "PageDown" },
        123 => return .{ .key = .left, .code = "ArrowLeft" },
        124 => return .{ .key = .right, .code = "ArrowRight" },
        125 => return .{ .key = .down, .code = "ArrowDown" },
        126 => return .{ .key = .up, .code = "ArrowUp" },
        122 => return .{ .key = .f1, .code = "F1" },
        120 => return .{ .key = .f2, .code = "F2" },
        99 => return .{ .key = .f3, .code = "F3" },
        118 => return .{ .key = .f4, .code = "F4" },
        96 => return .{ .key = .f5, .code = "F5" },
        97 => return .{ .key = .f6, .code = "F6" },
        98 => return .{ .key = .f7, .code = "F7" },
        100 => return .{ .key = .f8, .code = "F8" },
        101 => return .{ .key = .f9, .code = "F9" },
        109 => return .{ .key = .f10, .code = "F10" },
        103 => return .{ .key = .f11, .code = "F11" },
        111 => return .{ .key = .f12, .code = "F12" },
        else => {},
    }
    if (utf8.len == 0) return null;
    const len = std.unicode.utf8ByteSequenceLength(utf8[0]) catch 1;
    if (len <= utf8.len) {
        const cp = std.unicode.utf8Decode(utf8[0..len]) catch utf8[0];
        return .{ .key = .{ .char = cp }, .code = physicalCodeForKeycode(keycode) };
    }
    return .{ .key = .{ .text = utf8 }, .code = physicalCodeForKeycode(keycode) };
}

fn physicalCodeForKeycode(kc: u16) []const u8 {
    return switch (kc) {
        0 => "KeyA",
        11 => "KeyB",
        8 => "KeyC",
        2 => "KeyD",
        14 => "KeyE",
        3 => "KeyF",
        5 => "KeyG",
        4 => "KeyH",
        34 => "KeyI",
        38 => "KeyJ",
        40 => "KeyK",
        37 => "KeyL",
        46 => "KeyM",
        45 => "KeyN",
        31 => "KeyO",
        35 => "KeyP",
        12 => "KeyQ",
        15 => "KeyR",
        1 => "KeyS",
        17 => "KeyT",
        32 => "KeyU",
        9 => "KeyV",
        13 => "KeyW",
        7 => "KeyX",
        16 => "KeyY",
        6 => "KeyZ",
        29 => "Digit0",
        18 => "Digit1",
        19 => "Digit2",
        20 => "Digit3",
        21 => "Digit4",
        23 => "Digit5",
        22 => "Digit6",
        26 => "Digit7",
        28 => "Digit8",
        25 => "Digit9",
        49 => "Space",
        else => "",
    };
}
