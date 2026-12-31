//! macOS Metal 2D renderer consuming `ui.DisplayList` commands and driving
//! `metal_renderer.m` + `shaders.metal`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const box = @import("../../layout/box.zig");
const display_list = @import("../../render/display_list.zig");
const glyph_atlas = @import("../../text/glyph_atlas.zig");
const style_mod = @import("../../style/style.zig");
const text_engine = @import("../../text/engine.zig");
const text_mod = @import("text.zig");
const types = @import("../types.zig");

const shader_source = @embedFile("shaders.metal");

pub const UiMacMetal = opaque {};

pub const UiMacQuadInstance = extern struct {
    rect: [4]f32,
    fill_color: [4]f32,
    border_color: [4]f32,
    border_widths: [4]f32,
    corner_radii: [4]f32,
    mode: u32 = 0,
    opacity: f32 = 1.0,
    _pad: [2]f32 = .{ 0, 0 },
};

pub const UiMacGlyphInstance = extern struct {
    rect: [4]f32,
    uv_rect: [4]f32,
    color: [4]f32,
    is_color: u32 = 0,
    _pad: [3]f32 = .{ 0, 0, 0 },
};

pub const UiMacImageInstance = extern struct {
    rect: [4]f32,
    uv_rect: [4]f32,
    corner_radii: [4]f32,
    opacity: f32 = 1.0,
    _pad: [3]f32 = .{ 0, 0, 0 },
};

pub const UiMacDrawBatch = extern struct {
    kind: u32,
    offset: u32,
    count: u32,
    image_id: u32 = 0,
    scissor_x: u32,
    scissor_y: u32,
    scissor_w: u32,
    scissor_h: u32,
};

const batch_quads: u32 = 0;
const batch_glyphs: u32 = 1;
const batch_image: u32 = 2;

const quad_solid: u32 = 0;
const quad_diagonal: u32 = 1;
const quad_curly: u32 = 2;
const quad_dotted: u32 = 3;
const quad_dashed: u32 = 4;
const quad_shadow: u32 = 5;
const quad_border_dashed: u32 = 6;
const quad_border_dotted: u32 = 7;
const quad_border_double: u32 = 8;

extern "c" fn ui_mac_metal_create(
    metal_layer: ?*anyopaque,
    src: [*]const u8,
    src_len: usize,
    alpha_atlas_size: u32,
    color_atlas_size: u32,
) ?*UiMacMetal;
extern "c" fn ui_mac_metal_destroy(metal: *UiMacMetal) void;
extern "c" fn ui_mac_metal_resize(metal: *UiMacMetal, width_px: u32, height_px: u32, scale: f32) void;
extern "c" fn ui_mac_metal_upload_atlas(
    metal: *UiMacMetal,
    is_color: bool,
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    pixels: [*]const u8,
) void;
extern "c" fn ui_mac_metal_clear_atlas(metal: *UiMacMetal) void;
extern "c" fn ui_mac_metal_upload_image(
    metal: *UiMacMetal,
    image_id: u32,
    width: u32,
    height: u32,
    rgba: [*]const u8,
) bool;
extern "c" fn ui_mac_metal_upload_image_png(
    metal: *UiMacMetal,
    image_id: u32,
    png_bytes: [*]const u8,
    png_len: usize,
) bool;
extern "c" fn ui_mac_metal_update_image_png_region(
    metal: *UiMacMetal,
    image_id: u32,
    x: u32,
    y: u32,
    png_bytes: [*]const u8,
    png_len: usize,
) bool;
extern "c" fn ui_mac_metal_release_image(metal: *UiMacMetal, image_id: u32) void;
extern "c" fn ui_mac_metal_submit(
    metal: *UiMacMetal,
    viewport_w: f32,
    viewport_h: f32,
    scale: f32,
    clear_r: f32,
    clear_g: f32,
    clear_b: f32,
    clear_a: f32,
    quads: ?[*]const UiMacQuadInstance,
    quad_count: usize,
    glyphs: ?[*]const UiMacGlyphInstance,
    glyph_count: usize,
    images: ?[*]const UiMacImageInstance,
    image_count: usize,
    batches: ?[*]const UiMacDrawBatch,
    batch_count: usize,
) bool;

const Scissor = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,

    fn eql(a: Scissor, b: Scissor) bool {
        return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h;
    }
};

pub const MetalRenderer = struct {
    allocator: Allocator,
    handle: *UiMacMetal,
    atlas: glyph_atlas.GlyphAtlas,
    width_px: u32 = 1,
    height_px: u32 = 1,
    scale: f32 = 1.0,
    text: ?*text_mod.Text = null,
    box_tree: ?*const box.BoxTree = null,
    quads: std.ArrayList(UiMacQuadInstance) = .empty,
    glyphs: std.ArrayList(UiMacGlyphInstance) = .empty,
    images: std.ArrayList(UiMacImageInstance) = .empty,
    batches: std.ArrayList(UiMacDrawBatch) = .empty,
    clip_stack: std.ArrayList(style_mod.Rect) = .empty,
    opacity_stack: std.ArrayList(f32) = .empty,

    const default_alpha_atlas_size: u32 = 1024;
    const default_color_atlas_size: u32 = 512;

    pub fn init(allocator: Allocator, metal_layer: ?*anyopaque, width_px: u32, height_px: u32, scale: f32) !MetalRenderer {
        const handle = ui_mac_metal_create(
            metal_layer,
            shader_source.ptr,
            shader_source.len,
            default_alpha_atlas_size,
            default_color_atlas_size,
        ) orelse return error.MetalInitFailed;
        errdefer ui_mac_metal_destroy(handle);

        const atlas = try glyph_atlas.GlyphAtlas.init(allocator, default_alpha_atlas_size, default_color_atlas_size);
        ui_mac_metal_resize(handle, @max(width_px, 1), @max(height_px, 1), scale);
        return .{
            .allocator = allocator,
            .handle = handle,
            .atlas = atlas,
            .width_px = @max(width_px, 1),
            .height_px = @max(height_px, 1),
            .scale = if (scale > 0) scale else 1.0,
        };
    }

    pub fn deinit(self: *MetalRenderer) void {
        self.quads.deinit(self.allocator);
        self.glyphs.deinit(self.allocator);
        self.images.deinit(self.allocator);
        self.batches.deinit(self.allocator);
        self.clip_stack.deinit(self.allocator);
        self.opacity_stack.deinit(self.allocator);
        self.atlas.deinit();
        ui_mac_metal_destroy(self.handle);
        self.* = undefined;
    }

    pub fn attachContext(self: *MetalRenderer, text: *text_mod.Text, box_tree: *const box.BoxTree) void {
        self.text = text;
        self.box_tree = box_tree;
    }

    pub fn resize(self: *MetalRenderer, width_px: u32, height_px: u32, scale: f32) void {
        self.width_px = @max(width_px, 1);
        self.height_px = @max(height_px, 1);
        self.scale = if (scale > 0) scale else 1.0;
        ui_mac_metal_resize(self.handle, self.width_px, self.height_px, self.scale);
    }

    pub fn uploadAtlasRegion(self: *MetalRenderer, kind: types.AtlasKind, x: u32, y: u32, w: u32, h: u32, pixels: []const u8) !void {
        if (w == 0 or h == 0 or pixels.len == 0) return;
        ui_mac_metal_upload_atlas(self.handle, kind == .bgra8, x, y, w, h, pixels.ptr);
    }

    pub fn uploadImage(self: *MetalRenderer, id: u32, w: u32, h: u32, rgba: []const u8) !void {
        if (w == 0 or h == 0 or rgba.len == 0) return;
        if (!ui_mac_metal_upload_image(self.handle, id, w, h, rgba.ptr)) return error.ImageUploadFailed;
    }

    pub fn uploadImagePng(self: *MetalRenderer, id: u32, png_bytes: []const u8) !void {
        if (png_bytes.len == 0) return;
        if (!ui_mac_metal_upload_image_png(self.handle, id, png_bytes.ptr, png_bytes.len)) return error.ImageUploadFailed;
    }

    pub fn updateImagePngRegion(self: *MetalRenderer, id: u32, x: u32, y: u32, png_bytes: []const u8) !void {
        if (png_bytes.len == 0) return;
        if (!ui_mac_metal_update_image_png_region(self.handle, id, x, y, png_bytes.ptr, png_bytes.len)) return error.ImageUploadFailed;
    }

    pub fn releaseImage(self: *MetalRenderer, id: u32) void {
        ui_mac_metal_release_image(self.handle, id);
    }

    pub fn submitFrame(self: *MetalRenderer, list: *const display_list.DisplayList, clear_color: style_mod.Color) !void {
        self.quads.clearRetainingCapacity();
        self.glyphs.clearRetainingCapacity();
        self.images.clearRetainingCapacity();
        self.batches.clearRetainingCapacity();
        self.clip_stack.clearRetainingCapacity();
        self.opacity_stack.clearRetainingCapacity();

        const vp_w: f32 = @max(1.0, @as(f32, @floatCast(list.viewport.floatW())));
        const vp_h: f32 = @max(1.0, @as(f32, @floatCast(list.viewport.floatH())));
        try self.clip_stack.append(self.allocator, list.viewport);
        try self.opacity_stack.append(self.allocator, 1.0);

        for (list.items()) |cmd| {
            switch (cmd) {
                .push_clip => |c| {
                    const top = self.clip_stack.items[self.clip_stack.items.len - 1];
                    try self.clip_stack.append(self.allocator, style_mod.Rect.intersect(top, c.rect));
                },
                .pop_clip => {
                    if (self.clip_stack.items.len > 1) _ = self.clip_stack.pop();
                },
                .push_opacity => |op| {
                    const top = self.opacity_stack.items[self.opacity_stack.items.len - 1];
                    try self.opacity_stack.append(self.allocator, top * std.math.clamp(op, 0.0, 1.0));
                },
                .pop_opacity => {
                    if (self.opacity_stack.items.len > 1) _ = self.opacity_stack.pop();
                },
                .draw_shadow => |sh| {
                    const spread = sh.shadow.spread_radius;
                    const sigma = @max(@as(f32, 0.0), sh.shadow.blur_radius * 0.5);
                    const pad = @ceil(sigma * 3.0) + 1.0;
                    const cx: f32 = @as(f32, @floatCast(sh.rect.floatX())) + sh.shadow.offset_x - spread;
                    const cy: f32 = @as(f32, @floatCast(sh.rect.floatY())) + sh.shadow.offset_y - spread;
                    const cw: f32 = @max(@as(f32, 0.0), @as(f32, @floatCast(sh.rect.floatW())) + spread * 2.0);
                    const ch: f32 = @max(@as(f32, 0.0), @as(f32, @floatCast(sh.rect.floatH())) + spread * 2.0);
                    if (cw > 0.0 and ch > 0.0) {
                        const r = sh.corner_radii;
                        const adj = struct {
                            fn f(rad: f32, sp: f32) f32 {
                                if (rad <= 0.0 and sp <= 0.0) return 0.0;
                                return @max(@as(f32, 0.0), rad + sp);
                            }
                        }.f;
                        try self.pushQuad(.{
                            .rect = .{ cx - pad, cy - pad, cw + pad * 2.0, ch + pad * 2.0 },
                            .fill_color = colorToF32(sh.shadow.color),
                            .border_color = .{ 0, 0, 0, 0 },
                            .border_widths = .{ cw * 0.5, ch * 0.5, sigma, 0.0 },
                            .corner_radii = .{
                                adj(r.top_left, spread),
                                adj(r.top_right, spread),
                                adj(r.bottom_right, spread),
                                adj(r.bottom_left, spread),
                            },
                            .mode = quad_shadow,
                            .opacity = self.currentOpacity(),
                        });
                    }
                },
                .fill_rect => |r| {
                    try self.pushQuad(.{
                        .rect = rectToF32(r.rect),
                        .fill_color = colorToF32(r.color),
                        .border_color = .{ 0, 0, 0, 0 },
                        .border_widths = .{ 0, 0, 0, 0 },
                        .corner_radii = radiiToF32(r.corner_radii),
                        .mode = if (r.diagonal) quad_diagonal else quad_solid,
                        .opacity = self.currentOpacity(),
                    });
                },
                .stroke_border => |b| {
                    const border_mode: u32 = switch (b.style) {
                        .dashed => quad_border_dashed,
                        .dotted => quad_border_dotted,
                        .double => quad_border_double,
                        else => quad_solid,
                    };
                    try self.pushQuad(.{
                        .rect = rectToF32(b.rect),
                        .fill_color = .{ 0, 0, 0, 0 },
                        .border_color = colorToF32(b.color),
                        .border_widths = .{
                            @floatCast(b.widths.top.toFloat()),
                            @floatCast(b.widths.right.toFloat()),
                            @floatCast(b.widths.bottom.toFloat()),
                            @floatCast(b.widths.left.toFloat()),
                        },
                        .corner_radii = radiiToF32(b.corner_radii),
                        .mode = border_mode,
                        .opacity = self.currentOpacity(),
                    });
                },
                .draw_rule => |r| {
                    const x: f32 = @floatCast(r.rect.floatX());
                    const y: f32 = @floatCast(r.rect.floatY());
                    const w: f32 = @floatCast(r.rect.floatW());
                    const h: f32 = @floatCast(r.rect.floatH());
                    const is_horizontal = w >= h;
                    const rule_rect: [4]f32 = if (is_horizontal)
                        .{ x, y + @max(0.0, (h - 1.0) * 0.5), w, 1.0 }
                    else
                        .{ x + @max(0.0, (w - 1.0) * 0.5), y, 1.0, h };
                    try self.pushQuad(.{
                        .rect = rule_rect,
                        .fill_color = colorToF32(r.color),
                        .border_color = .{ 0, 0, 0, 0 },
                        .border_widths = .{ 0, 0, 0, 0 },
                        .corner_radii = .{ 0, 0, 0, 0 },
                        .mode = quad_solid,
                        .opacity = self.currentOpacity(),
                    });
                },
                .draw_caret => |c| {
                    try self.pushQuad(.{
                        .rect = rectToF32(c.rect),
                        .fill_color = colorToF32(c.color),
                        .border_color = .{ 0, 0, 0, 0 },
                        .border_widths = .{ 0, 0, 0, 0 },
                        .corner_radii = .{ 0, 0, 0, 0 },
                        .mode = quad_solid,
                        .opacity = self.currentOpacity(),
                    });
                },
                .draw_spinner => |s| {
                    const glyph = @import("../../spinner.zig").frameGlyph(s.variant, s.frame);
                    const rect_h: f32 = @floatCast(s.rect.floatH());
                    const baseline: f32 = if (self.text) |text| blk: {
                        const metrics = text.textEngine().fontMetrics(s.font);
                        const line_h: f32 = @floatCast(metrics.line_height.toFloat());
                        const ascent: f32 = @floatCast(metrics.ascent.toFloat());
                        break :blk @max(0.0, (rect_h - line_h) * 0.5) + ascent;
                    } else rect_h * 0.8;
                    try self.emitTextRun(
                        @floatCast(s.rect.floatX()),
                        @floatCast(s.rect.floatY()),
                        @floatCast(s.rect.floatW()),
                        rect_h,
                        baseline,
                        glyph,
                        text_engine.no_shaped_run,
                        s.font,
                        s.color,
                        null,
                        false,
                        .single,
                        null,
                        false,
                        false,
                    );
                },
                .draw_text => |t| {
                    try self.emitTextRun(
                        @floatCast(t.x.toFloat()),
                        @floatCast(t.y.toFloat()),
                        @floatCast(t.width.toFloat()),
                        @floatCast(t.height.toFloat()),
                        @floatCast(t.baseline.toFloat()),
                        t.text,
                        t.shaped_run,
                        t.font,
                        t.color,
                        t.background,
                        t.underline,
                        t.underline_style,
                        t.underline_color,
                        t.strikethrough,
                        t.dim,
                    );
                },
                .draw_image => |img| {
                    if (img.image_id != 0) {
                        try self.pushImage(img.image_id, .{
                            .rect = rectToF32(img.dest),
                            .uv_rect = .{ 0, 0, 1, 1 },
                            .corner_radii = radiiToF32(img.corner_radii),
                            .opacity = img.opacity * self.currentOpacity(),
                        });
                    }
                },
            }
        }

        const c = colorToF32(clear_color);
        _ = ui_mac_metal_submit(
            self.handle,
            vp_w,
            vp_h,
            self.scale,
            c[0],
            c[1],
            c[2],
            c[3],
            if (self.quads.items.len > 0) self.quads.items.ptr else null,
            self.quads.items.len,
            if (self.glyphs.items.len > 0) self.glyphs.items.ptr else null,
            self.glyphs.items.len,
            if (self.images.items.len > 0) self.images.items.ptr else null,
            self.images.items.len,
            if (self.batches.items.len > 0) self.batches.items.ptr else null,
            self.batches.items.len,
        );
    }

    fn emitTextRun(
        self: *MetalRenderer,
        x: f32,
        y: f32,
        width: f32,
        height: f32,
        baseline: f32,
        utf8: []const u8,
        shaped_run_idx: u32,
        font: text_engine.FontDesc,
        color: style_mod.Color,
        background: ?style_mod.Color,
        underline: bool,
        underline_style: style_mod.UnderlineStyle,
        underline_color: ?style_mod.Color,
        strikethrough: bool,
        dim: bool,
    ) !void {
        const op = self.currentOpacity() * (if (dim) @as(f32, 0.65) else 1.0);
        if (background) |bg| {
            try self.pushQuad(.{
                .rect = .{ x, y, width, height },
                .fill_color = colorToF32(bg),
                .border_color = .{ 0, 0, 0, 0 },
                .border_widths = .{ 0, 0, 0, 0 },
                .corner_radii = .{ 0, 0, 0, 0 },
                .mode = quad_solid,
                .opacity = self.currentOpacity(),
            });
        }

        const text_ctx = self.text orelse return;
        var owned_glyphs: ?[]const text_engine.PositionedGlyph = null;
        defer if (owned_glyphs) |g| self.allocator.free(g);

        const run: text_engine.ShapedRun = blk: {
            if (self.box_tree) |tree| {
                if (tree.shapedRun(shaped_run_idx)) |cached| break :blk cached;
            }
            const shaped = try text_ctx.shapeRun(self.allocator, font, utf8);
            owned_glyphs = shaped.glyphs;
            break :blk shaped;
        };

        const fg = blk: {
            var rgba = colorToF32(color);
            rgba[3] *= op;
            break :blk rgba;
        };
        const scale = self.scale;
        const scale_q4 = glyph_atlas.GlyphAtlas.quantizeScale(scale);
        const baseline_y = y + @as(f32, @floatCast(run.metrics.ascent.toFloat()));
        const effective_baseline_y = if (baseline > 0) y + baseline else baseline_y;

        for (run.glyphs) |g| {
            const entry = try self.ensureGlyph(text_ctx, g.font_id, g.glyph_id, g.flags.is_color, scale, scale_q4);
            if (entry.is_empty) continue;

            const atlas_size: f32 = @floatFromInt(self.atlas.pageSize(entry.atlas_kind));
            const gx = @round((x + g.x_offset) * scale + @as(f32, @floatFromInt(entry.bearing_x))) / scale;
            const gy = @round((effective_baseline_y - g.y_offset) * scale - @as(f32, @floatFromInt(entry.bearing_y))) / scale;
            const gw = @as(f32, @floatFromInt(entry.w)) / scale;
            const gh = @as(f32, @floatFromInt(entry.h)) / scale;

            const uv_left = @as(f32, @floatFromInt(entry.x)) / atlas_size;
            const uv_top = @as(f32, @floatFromInt(entry.y)) / atlas_size;
            const uv_right = @as(f32, @floatFromInt(entry.x + entry.w)) / atlas_size;
            const uv_bottom = @as(f32, @floatFromInt(entry.y + entry.h)) / atlas_size;

            try self.pushGlyph(.{
                .rect = .{ gx, gy, gw, gh },
                .uv_rect = .{ uv_left, uv_top, uv_right, uv_bottom },
                .color = fg,
                .is_color = if (entry.atlas_kind == .bgra8) 1 else 0,
            });
        }

        const run_w = if (width > 0) width else @as(f32, @floatCast(run.width.toFloat()));
        if (underline and run_w > 0) {
            const u_col = colorToF32(underline_color orelse color);
            const u_mode: u32 = switch (underline_style) {
                .single, .double => quad_solid,
                .curly => quad_curly,
                .dotted => quad_dotted,
                .dashed => quad_dashed,
            };
            const u_h: f32 = if (underline_style == .curly) 3.0 else 1.0;
            try self.pushQuad(.{
                .rect = .{ x, effective_baseline_y + 1.5, run_w, u_h },
                .fill_color = u_col,
                .border_color = .{ 0, 0, 0, 0 },
                .border_widths = .{ 0, 0, 0, 0 },
                .corner_radii = .{ 0, 0, 0, 0 },
                .mode = u_mode,
                .opacity = op,
            });
            if (underline_style == .double) {
                try self.pushQuad(.{
                    .rect = .{ x, effective_baseline_y + 3.5, run_w, 1.0 },
                    .fill_color = u_col,
                    .border_color = .{ 0, 0, 0, 0 },
                    .border_widths = .{ 0, 0, 0, 0 },
                    .corner_radii = .{ 0, 0, 0, 0 },
                    .mode = quad_solid,
                    .opacity = op,
                });
            }
        }
        if (strikethrough and run_w > 0) {
            try self.pushQuad(.{
                .rect = .{ x, y + height * 0.52, run_w, 1.0 },
                .fill_color = colorToF32(color),
                .border_color = .{ 0, 0, 0, 0 },
                .border_widths = .{ 0, 0, 0, 0 },
                .corner_radii = .{ 0, 0, 0, 0 },
                .mode = quad_solid,
                .opacity = op,
            });
        }
    }

    fn ensureGlyph(
        self: *MetalRenderer,
        text_ctx: *text_mod.Text,
        font_id: u32,
        glyph_id: u16,
        is_color_hint: bool,
        scale: f32,
        scale_q4: u8,
    ) !glyph_atlas.CachedGlyph {
        const key = glyph_atlas.GlyphKey{ .font_id = font_id, .glyph_id = glyph_id, .scale_q4 = scale_q4 };
        if (self.atlas.get(key)) |cached| return cached;

        var rast = try text_ctx.rasterizeGlyph(self.allocator, font_id, glyph_id, scale);
        defer rast.deinit(self.allocator);

        const kind: types.AtlasKind = if (rast.is_color or is_color_hint) .bgra8 else .alpha8;
        if (rast.width == 0 or rast.height == 0 or rast.pixels.len == 0) {
            return try self.atlas.insertEmpty(key, kind);
        }

        const reserved = (try self.atlas.reserve(key, kind, rast.width, rast.height, rast.bearing_x, rast.bearing_y)) orelse blk: {
            try self.atlas.reset();
            ui_mac_metal_clear_atlas(self.handle);
            break :blk (try self.atlas.reserve(key, kind, rast.width, rast.height, rast.bearing_x, rast.bearing_y)) orelse return glyph_atlas.CachedGlyph{ .is_empty = true };
        };
        if (!reserved.is_empty) {
            try self.uploadAtlasRegion(kind, reserved.x, reserved.y, reserved.w, reserved.h, rast.pixels);
        }
        return reserved;
    }

    fn currentScissor(self: *const MetalRenderer) Scissor {
        const clip = self.clip_stack.items[self.clip_stack.items.len - 1];
        const s: f64 = self.scale;
        const x0 = @max(@as(i64, 0), @as(i64, @intFromFloat(@floor(clip.floatX() * s))));
        const y0 = @max(@as(i64, 0), @as(i64, @intFromFloat(@floor(clip.floatY() * s))));
        const x1 = @min(@as(i64, self.width_px), @as(i64, @intFromFloat(@ceil(clip.floatRight() * s))));
        const y1 = @min(@as(i64, self.height_px), @as(i64, @intFromFloat(@ceil(clip.floatBottom() * s))));
        if (x1 <= x0 or y1 <= y0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        return .{
            .x = @intCast(x0),
            .y = @intCast(y0),
            .w = @intCast(x1 - x0),
            .h = @intCast(y1 - y0),
        };
    }

    fn currentOpacity(self: *const MetalRenderer) f32 {
        return self.opacity_stack.items[self.opacity_stack.items.len - 1];
    }

    fn pushQuad(self: *MetalRenderer, inst: UiMacQuadInstance) !void {
        const scissor = self.currentScissor();
        if (scissor.w == 0 or scissor.h == 0) return;
        const offset: u32 = @intCast(self.quads.items.len);
        try self.quads.append(self.allocator, inst);
        if (self.batches.items.len > 0) {
            const last = &self.batches.items[self.batches.items.len - 1];
            if (last.kind == batch_quads and
                Scissor.eql(.{ .x = last.scissor_x, .y = last.scissor_y, .w = last.scissor_w, .h = last.scissor_h }, scissor))
            {
                last.count += 1;
                return;
            }
        }
        try self.batches.append(self.allocator, .{
            .kind = batch_quads,
            .offset = offset,
            .count = 1,
            .scissor_x = scissor.x,
            .scissor_y = scissor.y,
            .scissor_w = scissor.w,
            .scissor_h = scissor.h,
        });
    }

    fn pushGlyph(self: *MetalRenderer, inst: UiMacGlyphInstance) !void {
        const scissor = self.currentScissor();
        if (scissor.w == 0 or scissor.h == 0) return;
        const offset: u32 = @intCast(self.glyphs.items.len);
        try self.glyphs.append(self.allocator, inst);
        if (self.batches.items.len > 0) {
            const last = &self.batches.items[self.batches.items.len - 1];
            if (last.kind == batch_glyphs and
                Scissor.eql(.{ .x = last.scissor_x, .y = last.scissor_y, .w = last.scissor_w, .h = last.scissor_h }, scissor))
            {
                last.count += 1;
                return;
            }
        }
        try self.batches.append(self.allocator, .{
            .kind = batch_glyphs,
            .offset = offset,
            .count = 1,
            .scissor_x = scissor.x,
            .scissor_y = scissor.y,
            .scissor_w = scissor.w,
            .scissor_h = scissor.h,
        });
    }

    fn pushImage(self: *MetalRenderer, image_id: u32, inst: UiMacImageInstance) !void {
        const scissor = self.currentScissor();
        if (scissor.w == 0 or scissor.h == 0) return;
        const offset: u32 = @intCast(self.images.items.len);
        try self.images.append(self.allocator, inst);
        if (self.batches.items.len > 0) {
            const last = &self.batches.items[self.batches.items.len - 1];
            if (last.kind == batch_image and last.image_id == image_id and
                Scissor.eql(.{ .x = last.scissor_x, .y = last.scissor_y, .w = last.scissor_w, .h = last.scissor_h }, scissor))
            {
                last.count += 1;
                return;
            }
        }
        try self.batches.append(self.allocator, .{
            .kind = batch_image,
            .offset = offset,
            .count = 1,
            .image_id = image_id,
            .scissor_x = scissor.x,
            .scissor_y = scissor.y,
            .scissor_w = scissor.w,
            .scissor_h = scissor.h,
        });
    }
};

fn rectToF32(r: style_mod.Rect) [4]f32 {
    return .{
        @floatCast(r.floatX()),
        @floatCast(r.floatY()),
        @floatCast(r.floatW()),
        @floatCast(r.floatH()),
    };
}

fn colorToF32(c: style_mod.Color) [4]f32 {
    return .{
        @as(f32, @floatFromInt(c.r)) / 255.0,
        @as(f32, @floatFromInt(c.g)) / 255.0,
        @as(f32, @floatFromInt(c.b)) / 255.0,
        @as(f32, @floatFromInt(c.a)) / 255.0,
    };
}

fn radiiToF32(r: style_mod.CornerRadii) [4]f32 {
    return .{ r.top_left, r.top_right, r.bottom_right, r.bottom_left };
}
