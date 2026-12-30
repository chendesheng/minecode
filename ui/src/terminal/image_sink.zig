//! Terminal kitty-graphics implementation of `ui.image.loader.ImageSink`.
//!
//! Keeps kitty protocol uploads, virtual placements, cell-size fitting, and
//! kitty animation callbacks in `ui/src/terminal/` so `ui/src/image/loader.zig`
//! can serve both terminal and GPU/GUI texture sinks through one backend-neutral
//! contract.

const std = @import("std");
const Io = std.Io;
const decode = @import("../image/decode.zig");
const http_cache = @import("../net/http_cache.zig");
const kitty = @import("image.zig");
const loader = @import("../image/loader.zig");
const style_mod = @import("../style/style.zig");

pub const KittyImageSink = struct {
    runtime_listener: kitty.RuntimeListener = .{
        .changed = onRuntimeChanged,
        .will_destroy = onRuntimeWillDestroy,
    },
    store: *loader.Store,

    pub fn initInPlace(self: *KittyImageSink, store: *loader.Store, rt: ?*kitty.Runtime) void {
        self.* = .{ .store = store };
        self.runtime_listener.attach(rt);
    }

    pub fn deinit(self: *KittyImageSink) void {
        self.runtime_listener.attach(null);
    }

    pub fn attach(self: *KittyImageSink, rt: ?*kitty.Runtime) void {
        self.runtime_listener.attach(rt);
    }

    pub fn runtime(self: *const KittyImageSink) ?*kitty.Runtime {
        return self.runtime_listener.runtime;
    }

    pub fn sink(self: *KittyImageSink) loader.ImageSink {
        return .{
            .context = self,
            .is_enabled = isEnabled,
            .intrinsic_size = intrinsicSize,
            .on_entry_ready = onEntryReady,
            .on_frame_update = onFrameUpdate,
            .on_entry_destroyed = onEntryDestroyed,
            .http_cache = getHttpCache,
        };
    }

    fn fromCtx(context: *anyopaque) *KittyImageSink {
        return @ptrCast(@alignCast(context));
    }

    fn onRuntimeChanged(listener: *kitty.RuntimeListener) void {
        const self: *KittyImageSink = @fieldParentPtr("runtime_listener", listener);
        self.store.onSinkChanged();
    }

    fn onRuntimeWillDestroy(listener: *kitty.RuntimeListener) void {
        const self: *KittyImageSink = @fieldParentPtr("runtime_listener", listener);
        self.store.onSinkWillDestroy();
    }

    fn isEnabled(context: *anyopaque) bool {
        const self = fromCtx(context);
        const rt = self.runtime() orelse return false;
        return rt.enabled();
    }

    fn intrinsicSize(context: *anyopaque, entry: *const loader.Entry) ?loader.IntrinsicSize {
        const self = fromCtx(context);
        const rt = self.runtime() orelse return null;
        if (!rt.enabled()) return null;
        const cells = kitty.fitCells(entry.width_px, entry.height_px, rt.cell_width_px, rt.cell_height_px, kitty.max_grid_index + 1);
        return .{
            .width = style_mod.LayoutUnit.fromUsize(cells.width),
            .height = style_mod.LayoutUnit.fromUsize(cells.height),
        };
    }

    fn onEntryReady(context: *anyopaque, entry: *loader.Entry) void {
        const self = fromCtx(context);
        const rt = self.runtime() orelse return;
        if (rt.enabled() and entry.animation == null) {
            _ = self.ensureUploaded(entry) catch {};
        }
    }

    fn onFrameUpdate(context: *anyopaque, entry: *loader.Entry, payload: decode.Payload, patch: ?decode.Frame.Rect) anyerror!void {
        const self = fromCtx(context);
        const rt = self.runtime() orelse return error.Detached;
        switch (payload) {
            .png => |bytes| try rt.updatePng(entry.image_id, bytes, if (patch) |r| r.x else 0, if (patch) |r| r.y else 0),
            .rgba => |bytes| try rt.updateRgba(entry.image_id, entry.width_px, entry.height_px, bytes),
        }
        rt.afterFlush(&entry.client);
    }

    fn onEntryDestroyed(context: *anyopaque, entry: *loader.Entry) void {
        const self = fromCtx(context);
        const rt = self.runtime() orelse return;
        if (entry.animation != null) rt.untrackAnimation(entry.image_id);
        if (rt.enabled()) {
            if (entry.has_placement) rt.removePlacement(entry.image_id, entry.placement_id) catch {};
            if (entry.uploaded) rt.deleteImage(entry.image_id) catch {};
        }
    }

    fn getHttpCache(context: *anyopaque, io: Io) Io.Cancelable!?*http_cache.Cache {
        const self = fromCtx(context);
        const rt = self.runtime() orelse return null;
        if (@atomicLoad(?*http_cache.Cache, &rt.http_cache, .acquire)) |cache| return cache;
        const created = http_cache.Cache.init(rt.allocator, http_cache.default_max_bytes, io) catch return null;
        errdefer created.deinit();
        if (@import("../runtime/worker_io.zig").WorkerIo.isWorkerIo(io)) try io.checkCancel();
        return rt.publishHttpCache(created);
    }

    pub fn ensureUploaded(self: *KittyImageSink, entry: *loader.Entry) !u32 {
        const rt = self.runtime() orelse return 0;
        if (!rt.enabled()) return 0;
        if (entry.image_id == 0) entry.image_id = rt.allocId();
        if (entry.placement_id == 0) entry.placement_id = rt.allocId();
        if (!entry.uploaded) {
            switch (entry.payload) {
                .png => |bytes| try rt.transmitPng(entry.image_id, bytes),
                .rgba => |bytes| try rt.transmitRgba(entry.image_id, entry.width_px, entry.height_px, bytes),
            }
            entry.uploaded = true;
            if (entry.animation != null and self.store.group_io != null)
                try rt.animations.put(rt.allocator, entry.image_id, &entry.client);
        }
        return entry.image_id;
    }

    pub fn ensurePlaced(self: *KittyImageSink, entry: *loader.Entry, cols: usize, rows: usize) !void {
        const rt = self.runtime() orelse return;
        if (!rt.enabled() or entry.image_id == 0) return;
        const max_cells = kitty.max_grid_index + 1;
        const wanted_cols = std.math.clamp(cols, 1, max_cells);
        const wanted_rows = std.math.clamp(rows, 1, max_cells);
        if (entry.has_placement and entry.placed_cols == wanted_cols and entry.placed_rows == wanted_rows) return;
        if (entry.has_placement) try rt.removePlacement(entry.image_id, entry.placement_id);
        try rt.placeVirtual(entry.image_id, entry.placement_id, wanted_cols, wanted_rows);
        entry.has_placement = true;
        entry.placed_cols = wanted_cols;
        entry.placed_rows = wanted_rows;
    }
};
