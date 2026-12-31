//! Deterministic headless GUI platform backend.
//!
//! Implements the full comptime `Platform` contract (`App`, `Window`,
//! `Renderer`, `Text`, `ImageSink`) without requiring an OS windowing system
//! or GPU. Used for cross-OS CI unit tests verifying GUI layout, proportional
//! text shaping, `DisplayList` generation, hit-testing, cursors, and IME state.

const std = @import("std");
const Allocator = std.mem.Allocator;
const decode = @import("../../image/decode.zig");
const display_list = @import("../../render/display_list.zig");
const fd_watcher = @import("../../runtime/fd_watcher.zig");
const image_loader = @import("../../image/loader.zig");
const style_mod = @import("../../style/style.zig");
const text_engine = @import("../../text/engine.zig");
const types = @import("../types.zig");

const Unit = style_mod.LayoutUnit;

pub const App = struct {
    allocator: Allocator,
    callbacks: types.AppCallbacks,
    running: bool = false,
    wake_count: usize = 0,
    scheduled_wake_ms: ?u64 = null,
    clipboard: ?[]u8 = null,
    last_opened_url: ?[]u8 = null,
    menu_installed: bool = false,
    next_fd_gen: u32 = 1,
    active_fd_watches: usize = 0,

    pub fn init(allocator: Allocator, callbacks: types.AppCallbacks) !App {
        return .{ .allocator = allocator, .callbacks = callbacks };
    }

    pub fn deinit(self: *App) void {
        if (self.clipboard) |buf| self.allocator.free(buf);
        self.clipboard = null;
        if (self.last_opened_url) |url| self.allocator.free(url);
        self.last_opened_url = null;
    }

    pub fn run(self: *App) void {
        self.running = true;
    }

    pub fn stop(self: *App) void {
        self.running = false;
    }

    pub fn wake(self: *App) void {
        self.wake_count += 1;
        _ = self.callbacks.on_event(self.callbacks.context, .wake);
    }

    pub fn fdWatcher(self: *App) fd_watcher.FdWatcher {
        return .{
            .context = self,
            .register_fd = registerFdCb,
            .update_fd = updateFdCb,
            .unregister_fd = unregisterFdCb,
        };
    }

    fn registerFdCb(ctx: *anyopaque, _: fd_watcher.Fd, _: i16, _: *anyopaque, _: fd_watcher.FdCallback) anyerror!fd_watcher.FdRegistration {
        const self: *App = @ptrCast(@alignCast(ctx));
        const gen = self.next_fd_gen;
        self.next_fd_gen +%= 1;
        self.active_fd_watches += 1;
        return .{ .index = 0, .generation = gen };
    }

    fn updateFdCb(_: *anyopaque, _: fd_watcher.FdRegistration, _: i16) void {}

    fn unregisterFdCb(ctx: *anyopaque, _: fd_watcher.FdRegistration) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (self.active_fd_watches > 0) self.active_fd_watches -= 1;
    }

    pub fn wakeAfter(self: *App, delay_ms: ?u64) void {
        self.scheduled_wake_ms = delay_ms;
    }

    pub fn installDefaultMenu(self: *App, _: []const u8) void {
        self.menu_installed = true;
    }

    pub fn clipboardRead(self: *App, allocator: Allocator) !?[]u8 {
        const buf = self.clipboard orelse return null;
        return try allocator.dupe(u8, buf);
    }

    pub fn clipboardWrite(self: *App, text: []const u8) !void {
        const copy = try self.allocator.dupe(u8, text);
        if (self.clipboard) |old| self.allocator.free(old);
        self.clipboard = copy;
    }

    pub fn openUrl(self: *App, url: []const u8) bool {
        if (url.len == 0) return false;
        const copy = self.allocator.dupe(u8, url) catch return false;
        if (self.last_opened_url) |old| self.allocator.free(old);
        self.last_opened_url = copy;
        return true;
    }
};

pub const Window = struct {
    allocator: Allocator,
    title: []u8,
    viewport: style_mod.ViewportMetrics,
    cursor: style_mod.Pointer = .default,
    redraw_requests: usize = 0,
    ime_enabled: bool = false,
    ime_cursor_rect: style_mod.Rect = .{},
    ime_cancel_count: usize = 0,

    pub fn create(app: *App, config: types.WindowConfig) !Window {
        return .{
            .allocator = app.allocator,
            .title = try app.allocator.dupe(u8, config.title),
            .viewport = style_mod.ViewportMetrics.gui(
                config.width,
                config.height,
                2.0,
                config.cell_width_px,
                config.cell_height_px,
            ),
        };
    }

    pub fn destroy(self: *Window) void {
        self.allocator.free(self.title);
        self.* = undefined;
    }

    pub fn setTitle(self: *Window, title: []const u8) void {
        const copy = self.allocator.dupe(u8, title) catch return;
        self.allocator.free(self.title);
        self.title = copy;
    }

    pub fn metrics(self: *const Window) style_mod.ViewportMetrics {
        return self.viewport;
    }

    pub fn requestRedraw(self: *Window) void {
        self.redraw_requests += 1;
    }

    pub fn setCursor(self: *Window, pointer: style_mod.Pointer) void {
        self.cursor = pointer;
    }

    pub fn setImeEnabled(self: *Window, enabled: bool) void {
        self.ime_enabled = enabled;
    }

    pub fn setImeCursorRect(self: *Window, rect: style_mod.Rect) void {
        self.ime_cursor_rect = rect;
    }

    pub fn cancelImeComposition(self: *Window) void {
        self.ime_cancel_count += 1;
    }
};

pub const Renderer = struct {
    allocator: Allocator,
    width_px: u32 = 0,
    height_px: u32 = 0,
    scale: f32 = 1.0,
    submitted_frames: usize = 0,
    last_command_count: usize = 0,
    last_clear_color: style_mod.Color = .{ .r = 0, .g = 0, .b = 0 },
    atlas_uploads: usize = 0,
    uploaded_images: std.AutoHashMapUnmanaged(u32, [2]u32) = .empty,

    pub fn init(allocator: Allocator, window: *Window) !Renderer {
        const m = window.metrics();
        return .{
            .allocator = allocator,
            .width_px = @intFromFloat(@round(m.width.toFloat() * m.scale_factor)),
            .height_px = @intFromFloat(@round(m.height.toFloat() * m.scale_factor)),
            .scale = m.scale_factor,
        };
    }

    pub fn deinit(self: *Renderer) void {
        self.uploaded_images.deinit(self.allocator);
    }

    pub fn resize(self: *Renderer, width_px: u32, height_px: u32, scale: f32) void {
        self.width_px = width_px;
        self.height_px = height_px;
        self.scale = scale;
    }

    pub fn uploadAtlasRegion(self: *Renderer, _: types.AtlasKind, _: u32, _: u32, _: u32, _: u32, _: []const u8) !void {
        self.atlas_uploads += 1;
    }

    pub fn uploadImage(self: *Renderer, id: u32, w: u32, h: u32, _: []const u8) !void {
        try self.uploaded_images.put(self.allocator, id, .{ w, h });
    }

    pub fn releaseImage(self: *Renderer, id: u32) void {
        _ = self.uploaded_images.remove(id);
    }

    pub fn submitFrame(self: *Renderer, list: *const display_list.DisplayList, clear_color: style_mod.Color) !void {
        self.submitted_frames += 1;
        self.last_command_count = list.items().len;
        self.last_clear_color = clear_color;
    }
};

/// Deterministic proportional/monospace mock shaper for headless GUI tests.
pub const Text = struct {
    allocator: Allocator,

    pub fn init(allocator: Allocator) !Text {
        return .{ .allocator = allocator };
    }

    pub fn deinit(_: *Text) void {}

    pub fn textEngine(self: *Text) text_engine.TextEngine {
        return .{
            .context = self,
            .font_metrics = fontMetricsCb,
            .measure_span = measureSpanCb,
            .shape_fragment = shapeFragmentCb,
            .caret_offset_for_byte = caretOffsetCb,
            .byte_index_for_x = byteIndexCb,
            .is_cell_based = false,
        };
    }

    fn glyphAdvancePx(font: text_engine.FontDesc, cp: u21) f32 {
        const base = font.size_px * 0.6;
        if (font.family == .monospace) {
            return if (cp >= 0x1100) base * 2.0 else base;
        }
        return switch (cp) {
            'i', 'l', 'I', '!', '.', ',', ':', ';', '|', '\'' => base * 0.5,
            'm', 'w', 'M', 'W' => base * 1.35,
            else => if (cp >= 0x1100) base * 2.0 else base,
        };
    }

    fn computeMetrics(font: text_engine.FontDesc) text_engine.LineMetrics {
        const size = if (font.size_px > 0) font.size_px else 13.0;
        const lh_px: f32 = switch (font.line_height) {
            .normal => @ceil(size * 1.25),
            .multiplier => |m| size * m,
            .px => |p| p,
        };
        const ascent_px = @round(size * 0.8);
        const descent_px = @max(size - ascent_px, 0.0);
        const leading_px = @max(lh_px - ascent_px - descent_px, 0.0);
        return .{
            .ascent = Unit.fromFloat(ascent_px),
            .descent = Unit.fromFloat(descent_px),
            .leading = Unit.fromFloat(leading_px),
            .line_height = Unit.fromFloat(@max(lh_px, 1.0)),
        };
    }

    fn fontMetricsCb(_: *anyopaque, font: text_engine.FontDesc) text_engine.LineMetrics {
        return computeMetrics(font);
    }

    fn measureSpanCb(_: *anyopaque, font: text_engine.FontDesc, utf8: []const u8) Unit {
        var total: f32 = 0;
        var i: usize = 0;
        while (i < utf8.len) {
            const len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch 1;
            const end = @min(i + len, utf8.len);
            const cp = std.unicode.utf8Decode(utf8[i..end]) catch utf8[i];
            total += glyphAdvancePx(font, cp);
            i = end;
        }
        return Unit.fromFloat(total);
    }

    fn shapeFragmentCb(_: *anyopaque, allocator: Allocator, font: text_engine.FontDesc, utf8: []const u8) Allocator.Error!text_engine.ShapedRun {
        var glyphs: std.ArrayList(text_engine.PositionedGlyph) = .empty;
        errdefer glyphs.deinit(allocator);
        var x: f32 = 0;
        var i: usize = 0;
        const font_id: u32 = @intFromEnum(font.family);
        while (i < utf8.len) {
            const len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch 1;
            const end = @min(i + len, utf8.len);
            const cp = std.unicode.utf8Decode(utf8[i..end]) catch utf8[i];
            const adv = glyphAdvancePx(font, cp);
            try glyphs.append(allocator, .{
                .glyph_id = @truncate(cp),
                .font_id = font_id,
                .x_offset = x,
                .y_offset = 0,
                .x_advance = adv,
                .utf8_offset = @intCast(i),
            });
            x += adv;
            i = end;
        }
        return .{
            .glyphs = try glyphs.toOwnedSlice(allocator),
            .metrics = computeMetrics(font),
            .width = Unit.fromFloat(x),
            .font = font,
            .byte_start = 0,
            .byte_end = utf8.len,
        };
    }

    fn caretOffsetCb(ctx: *anyopaque, font: text_engine.FontDesc, utf8: []const u8, byte_index: usize) Unit {
        const clamped = @min(byte_index, utf8.len);
        return measureSpanCb(ctx, font, utf8[0..clamped]);
    }

    fn byteIndexCb(_: *anyopaque, font: text_engine.FontDesc, utf8: []const u8, local_x: Unit) usize {
        if (local_x.raw <= 0 or utf8.len == 0) return 0;
        const target: f32 = @floatCast(local_x.toFloat());
        var x: f32 = 0;
        var i: usize = 0;
        while (i < utf8.len) {
            const len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch 1;
            const end = @min(i + len, utf8.len);
            const cp = std.unicode.utf8Decode(utf8[i..end]) catch utf8[i];
            const adv = glyphAdvancePx(font, cp);
            if (target < x + adv * 0.5) return i;
            x += adv;
            i = end;
        }
        return utf8.len;
    }

    pub fn rasterizeGlyph(_: *Text, allocator: Allocator, _: u32, _: u16, scale: f32) !types.RasterizedGlyph {
        const size: u32 = @max(1, @as(u32, @intFromFloat(@round(8.0 * scale))));
        const pixels = try allocator.alloc(u8, size * size);
        @memset(pixels, 255);
        return .{
            .width = size,
            .height = size,
            .bearing_x = 0,
            .bearing_y = @intCast(size),
            .is_color = false,
            .pixels = pixels,
        };
    }
};

/// GUI-mode `ImageSink` that reports decoded pixel dimensions directly and
/// tracks ready/destroyed entries for headless verification.
pub const ImageSink = struct {
    ready_count: usize = 0,
    frame_update_count: usize = 0,
    destroyed_count: usize = 0,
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
        entry.uploaded = true;
        self.ready_count += 1;
    }

    fn onFrameUpdate(context: *anyopaque, entry: *image_loader.Entry, _: decode.Payload, _: ?decode.Frame.Rect) anyerror!void {
        const self = fromCtx(context);
        entry.client.queued = true;
        self.frame_update_count += 1;
    }

    fn onEntryDestroyed(context: *anyopaque, _: *image_loader.Entry) void {
        const self = fromCtx(context);
        self.destroyed_count += 1;
    }
};
