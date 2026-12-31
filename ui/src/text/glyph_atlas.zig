//! Skyline rectangle packer and glyph cache for GPU text atlases.
//!
//! Shared across all GUI backends (Metal on macOS, Vulkan on Linux, Direct3D
//! on Windows). Manages separate packing states for 1-byte monochrome glyph
//! masks (`alpha8`) and 4-byte color emoji bitmaps (`bgra8`), adding a 1-pixel
//! gutter around every glyph so UV sampling never bleeds across neighbors.

const std = @import("std");
const Allocator = std.mem.Allocator;
const platform_types = @import("../platform/types.zig");

pub const AtlasKind = platform_types.AtlasKind;

pub const GlyphKey = struct {
    font_id: u32,
    glyph_id: u16,
    /// Quantized scale factor (`@round(scale * 16.0)`), separating 1x and 2x Retina glyphs.
    scale_q4: u8,
    _pad: u8 = 0,
};

pub const AtlasRect = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
};

pub const CachedGlyph = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,
    bearing_x: i16 = 0,
    bearing_y: i16 = 0,
    atlas_kind: AtlasKind = .alpha8,
    is_empty: bool = true,
};

const SkylineNode = struct {
    x: u32,
    y: u32,
    width: u32,
};

/// Skyline bottom-left rectangle packer for a single 2D texture page.
pub const SkylinePacker = struct {
    allocator: Allocator,
    width: u32,
    height: u32,
    nodes: std.ArrayList(SkylineNode) = .empty,

    pub fn init(allocator: Allocator, width: u32, height: u32) !SkylinePacker {
        var self = SkylinePacker{
            .allocator = allocator,
            .width = width,
            .height = height,
        };
        try self.nodes.append(allocator, .{ .x = 0, .y = 0, .width = width });
        return self;
    }

    pub fn deinit(self: *SkylinePacker) void {
        self.nodes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn reset(self: *SkylinePacker) !void {
        self.nodes.clearRetainingCapacity();
        try self.nodes.append(self.allocator, .{ .x = 0, .y = 0, .width = self.width });
    }

    /// Allocates a `(w, h)` rectangle with a 1px padding gutter on right/bottom.
    /// Returns null when the page is full.
    pub fn alloc(self: *SkylinePacker, w: u32, h: u32) !?AtlasRect {
        if (w == 0 or h == 0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        const padded_w = w + 1;
        const padded_h = h + 1;
        if (padded_w > self.width or padded_h > self.height) return null;

        var best_y: u32 = std.math.maxInt(u32);
        var best_width: u32 = std.math.maxInt(u32);
        var best_idx: ?usize = null;
        var best_x: u32 = 0;

        for (0..self.nodes.items.len) |i| {
            const fit_y = self.fitAt(i, padded_w, padded_h) orelse continue;
            const node = self.nodes.items[i];
            if (fit_y + padded_h < best_y or (fit_y + padded_h == best_y and node.width < best_width)) {
                best_y = fit_y + padded_h;
                best_width = node.width;
                best_idx = i;
                best_x = node.x;
            }
        }

        const idx = best_idx orelse return null;
        const placed_y = best_y - padded_h;
        try self.addLevel(idx, best_x, placed_y, padded_w, padded_h);
        return .{ .x = best_x, .y = placed_y, .w = w, .h = h };
    }

    fn fitAt(self: *const SkylinePacker, start_idx: usize, w: u32, h: u32) ?u32 {
        const x = self.nodes.items[start_idx].x;
        if (x + w > self.width) return null;
        var remaining = w;
        var i = start_idx;
        var y = self.nodes.items[i].y;
        while (remaining > 0) {
            if (i >= self.nodes.items.len) return null;
            const node = self.nodes.items[i];
            if (node.y > y) y = node.y;
            if (y + h > self.height) return null;
            if (node.width >= remaining) return y;
            remaining -= node.width;
            i += 1;
        }
        return y;
    }

    fn addLevel(self: *SkylinePacker, idx: usize, x: u32, y: u32, w: u32, h: u32) !void {
        try self.nodes.insert(self.allocator, idx, .{
            .x = x,
            .y = y + h,
            .width = w,
        });
        const i = idx + 1;
        while (i < self.nodes.items.len) {
            const prev = self.nodes.items[i - 1];
            const cur = &self.nodes.items[i];
            const prev_right = prev.x + prev.width;
            if (cur.x < prev_right) {
                const shrink = prev_right - cur.x;
                if (cur.width <= shrink) {
                    _ = self.nodes.orderedRemove(i);
                    continue;
                }
                cur.x += shrink;
                cur.width -= shrink;
                break;
            }
            break;
        }
        // Merge adjacent nodes at the same height.
        var j: usize = 0;
        while (j + 1 < self.nodes.items.len) {
            if (self.nodes.items[j].y == self.nodes.items[j + 1].y) {
                self.nodes.items[j].width += self.nodes.items[j + 1].width;
                _ = self.nodes.orderedRemove(j + 1);
                continue;
            }
            j += 1;
        }
    }
};

/// Dual-page (alpha8 + bgra8) glyph cache backed by `SkylinePacker`.
pub const GlyphAtlas = struct {
    allocator: Allocator,
    alpha_packer: SkylinePacker,
    color_packer: SkylinePacker,
    entries: std.AutoHashMapUnmanaged(GlyphKey, CachedGlyph) = .empty,
    epoch: u64 = 1,

    pub fn init(allocator: Allocator, alpha_size: u32, color_size: u32) !GlyphAtlas {
        var alpha_packer = try SkylinePacker.init(allocator, alpha_size, alpha_size);
        errdefer alpha_packer.deinit();
        const color_packer = try SkylinePacker.init(allocator, color_size, color_size);
        return .{
            .allocator = allocator,
            .alpha_packer = alpha_packer,
            .color_packer = color_packer,
        };
    }

    pub fn deinit(self: *GlyphAtlas) void {
        self.entries.deinit(self.allocator);
        self.alpha_packer.deinit();
        self.color_packer.deinit();
        self.* = undefined;
    }

    pub fn get(self: *const GlyphAtlas, key: GlyphKey) ?CachedGlyph {
        return self.entries.get(key);
    }

    pub fn reset(self: *GlyphAtlas) !void {
        self.entries.clearRetainingCapacity();
        try self.alpha_packer.reset();
        try self.color_packer.reset();
        self.epoch +%= 1;
    }

    pub fn insertEmpty(self: *GlyphAtlas, key: GlyphKey, kind: AtlasKind) !CachedGlyph {
        const entry = CachedGlyph{ .atlas_kind = kind, .is_empty = true };
        try self.entries.put(self.allocator, key, entry);
        return entry;
    }

    /// Allocates space in the appropriate texture page and caches the entry.
    /// Returns null if the page is full (caller can `reset()` and retry).
    pub fn reserve(
        self: *GlyphAtlas,
        key: GlyphKey,
        kind: AtlasKind,
        w: u32,
        h: u32,
        bearing_x: i32,
        bearing_y: i32,
    ) !?CachedGlyph {
        if (w == 0 or h == 0) return try self.insertEmpty(key, kind);
        const packer = switch (kind) {
            .alpha8 => &self.alpha_packer,
            .bgra8 => &self.color_packer,
        };
        const rect = (try packer.alloc(w, h)) orelse return null;
        const entry = CachedGlyph{
            .x = @intCast(rect.x),
            .y = @intCast(rect.y),
            .w = @intCast(rect.w),
            .h = @intCast(rect.h),
            .bearing_x = @intCast(std.math.clamp(bearing_x, std.math.minInt(i16), std.math.maxInt(i16))),
            .bearing_y = @intCast(std.math.clamp(bearing_y, std.math.minInt(i16), std.math.maxInt(i16))),
            .atlas_kind = kind,
            .is_empty = false,
        };
        try self.entries.put(self.allocator, key, entry);
        return entry;
    }

    pub fn pageSize(self: *const GlyphAtlas, kind: AtlasKind) u32 {
        return switch (kind) {
            .alpha8 => self.alpha_packer.width,
            .bgra8 => self.color_packer.width,
        };
    }

    pub fn quantizeScale(scale: f32) u8 {
        const clamped = std.math.clamp(scale, 0.25, 15.0);
        return @intFromFloat(@round(clamped * 16.0));
    }
};
