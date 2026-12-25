//! Image decoding for the terminal image loader and media preview.
//!
//! Port of the image branch of `src/vs/workbench/contrib/mediaPreview/` where
//! the browser's `HTMLImageElement` decoder is replaced by the pinned
//! MagickWand and LunaSVG libraries. The terminal speaks either PNG (`f=100`) or
//! raw RGBA (`f=32`):
//!
//!  * a PNG file is passed through unchanged (its IHDR gives the dimensions);
//!  * BMP/ICO/JPEG/TIFF/WebP are decoded by MagickWand, converted to PNG for a
//!    compact upload, with a raw-RGBA fallback when the PNG encoder fails for
//!    a recoverable reason;
//!  * animated GIFs keep the root and compressed source for bounded replay.
//!    Image previews and DOM images use the same Stream
//!    to decode one frame ahead while the image is visible.
//!    MagickWand decodes and composites each scene. The terminal upload path
//!    uses libpng to encode changed rectangles for kitty animation frames.
//!  * static SVG is rasterized once at intrinsic size by LunaSVG, with
//!    installed fonts and no external image references. Browser scripting,
//!    filters and animation are unavailable. Zoom scales the resulting PNG;
//!  * AVIF reports an unsupported-format message.
//!
//! ICO, TIFF and animated WebP files show their first image. This module only
//! decodes bytes; the image loader in `ui/src/image/loader.zig` decides where
//! they come from.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("magickwand");

/// False for the `-Dmagickwand=false` text-only build. PNG pass-through still
/// works; every other format reports `UnsupportedFormat`.
pub const magickwand_available = !@hasDecl(c, "minecode_stub");

pub const max_file_bytes: usize = 32 * 1024 * 1024;
pub const max_pixels: usize = 16 * 1024 * 1024;
pub const max_dimension: usize = 16384;
pub const max_animation_frames: usize = 1024;
pub const max_animation_pixels: usize = 128 * 1024 * 1024;

/// ImageMagick keeps a process-wide pixel cache. Reserve enough for one
/// near-limit RGBA image plus decode overhead, but never let the cache fall
/// back to disk for this in-memory preview path. The explicit Zig dimension
/// checks remain the authority; these values only bound native work.
const native_memory_limit: c.MagickSizeType = 512 * 1024 * 1024;
const native_map_limit: c.MagickSizeType = 512 * 1024 * 1024;
const native_area_limit: c.MagickSizeType = max_pixels + 1;
const native_dimension_limit: c.MagickSizeType = max_dimension + 1;

pub const DecodeError = error{
    UnsupportedFormat,
    CorruptImage,
    ImageTooLarge,
};

pub const Payload = union(enum) {
    png: []u8,
    rgba: []u8,

    pub fn bytes(self: Payload) []const u8 {
        return switch (self) {
            .png => |value| value,
            .rgba => |value| value,
        };
    }
};

pub const Frame = struct {
    /// A cropped PNG replaces this rectangle of the preceding terminal frame.
    /// Standalone frames and the RGBA fallback always contain the full canvas.
    patch: ?Rect = null,
    payload: Payload,
    /// Display time of this frame before the next one is shown.
    delay_ms: u32,

    pub const Rect = struct { x: usize, y: usize, width: usize, height: usize };
};

/// Replays start from the compressed file. No decoded frame list is cached.
pub const Animation = struct {
    source: []u8,
    frame_count: usize,
    /// Number of non-root frames displayed in the current pass.
    loaded: usize = 0,
    /// Display time of the root frame before the next frame is shown.
    root_delay_ms: u32,
    /// GIF iterations: 0 loops forever, 1 plays once, N plays N times.
    iterations: u32,

    pub fn deinit(self: *Animation, allocator: Allocator) void {
        allocator.free(self.source);
        self.* = undefined;
    }
};

pub const Decoded = struct {
    width: usize,
    height: usize,
    payload: Payload,
    animation: ?Animation = null,

    pub fn deinit(self: *Decoded, allocator: Allocator) void {
        freePayload(allocator, self.payload);
        if (self.animation) |*animation| animation.deinit(allocator);
        self.* = undefined;
    }
};

fn freePayload(allocator: Allocator, payload: Payload) void {
    switch (payload) {
        .png => |value| allocator.free(value),
        .rgba => |value| allocator.free(value),
    }
}

const png_signature = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A };

pub fn isPng(bytes: []const u8) bool {
    return bytes.len >= png_signature.len and std.mem.eql(u8, bytes[0..png_signature.len], &png_signature);
}

pub fn isGif(bytes: []const u8) bool {
    return bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"));
}

pub fn isWebp(bytes: []const u8) bool {
    return bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP");
}

pub const Size = struct { width: usize, height: usize };

/// Reads the IHDR dimensions from a PNG file without decoding pixels.
pub fn pngSize(bytes: []const u8) ?Size {
    if (!isPng(bytes) or bytes.len < 24) return null;
    if (!std.mem.eql(u8, bytes[12..16], "IHDR")) return null;
    const width = std.mem.readInt(u32, bytes[16..20], .big);
    const height = std.mem.readInt(u32, bytes[20..24], .big);
    if (width == 0 or height == 0) return null;
    return .{ .width = width, .height = height };
}

/// Recognises formats this port cannot display. Returning a distinct error lets
/// the UI show "format not supported" instead of "image is corrupt".
pub fn unsupportedFormat(bytes: []const u8) bool {
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[4..8], "ftyp")) {
        const brand = bytes[8..12];
        if (std.mem.eql(u8, brand, "avif") or std.mem.eql(u8, brand, "avis")) return true;
    }
    return false;
}

const Format = enum { bmp, gif, ico, jpeg, png, tiff, webp };

/// Restricts the decoder to the formats this build registered. MagickWand's
/// generic blob autodetection is wider, so an arbitrary byte string reaches
/// `CorruptImage` without invoking an unrelated coder.
fn formatOf(bytes: []const u8) ?Format {
    if (bytes.len >= 2 and bytes[0] == 'B' and bytes[1] == 'M') return .bmp;
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) return .gif;
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF) return .jpeg;
    if (isPng(bytes)) return .png;
    if (isWebp(bytes)) return .webp;
    if (bytes.len >= 4) {
        if (std.mem.eql(u8, bytes[0..4], "\x00\x00\x01\x00")) return .ico;
        if (std.mem.eql(u8, bytes[0..4], "II*\x00") or std.mem.eql(u8, bytes[0..4], "MM\x00*")) return .tiff;
        if (std.mem.eql(u8, bytes[0..4], "II+\x00") or std.mem.eql(u8, bytes[0..4], "MM\x00+")) return .tiff;
    }
    return null;
}

fn checkSize(width: usize, height: usize) DecodeError!void {
    if (width == 0 or height == 0 or width > max_dimension or height > max_dimension) return error.ImageTooLarge;
    if (width > max_pixels / height) return error.ImageTooLarge;
}

var init_lock: std.atomic.Mutex = .unlocked;
var initialized = false;

/// ImageMagick's resource policy is process-wide. Initialize it before any
/// concurrent wand is created, and never tear it down while decoding workers
/// may still be alive.
fn ensureInitialized() void {
    while (!init_lock.tryLock()) std.atomic.spinLoopHint();
    defer init_lock.unlock();
    if (initialized) return;
    c.MagickWandGenesis();
    _ = c.MagickSetResourceLimit(c.MemoryResource, native_memory_limit);
    _ = c.MagickSetResourceLimit(c.MapResource, native_map_limit);
    _ = c.MagickSetResourceLimit(c.DiskResource, 0);
    _ = c.MagickSetResourceLimit(c.AreaResource, native_area_limit);
    _ = c.MagickSetResourceLimit(c.WidthResource, native_dimension_limit);
    _ = c.MagickSetResourceLimit(c.HeightResource, native_dimension_limit);
    initialized = true;
}

fn isAllocationFailure(description: [*c]u8) bool {
    if (description == null) return false;
    const text = std.mem.span(description);
    return std.mem.indexOf(u8, text, "memory") != null or
        std.mem.indexOf(u8, text, "allocation") != null or
        std.mem.indexOf(u8, text, "cache resources exhausted") != null;
}

fn mapException(wand: *c.MagickWand) (Allocator.Error || DecodeError) {
    var severity: c.ExceptionType = c.UndefinedException;
    const description = c.MagickGetException(wand, &severity);
    defer {
        if (description != null) _ = c.MagickRelinquishMemory(@ptrCast(description));
    }
    if (severity == c.ResourceLimitError or severity == c.ResourceLimitFatalError or
        severity == c.CacheError or severity == c.CacheFatalError)
    {
        return if (isAllocationFailure(description)) error.OutOfMemory else error.ImageTooLarge;
    }
    return error.CorruptImage;
}

fn isResourceFailure(wand: *c.MagickWand) bool {
    var severity: c.ExceptionType = c.UndefinedException;
    const description = c.MagickGetException(wand, &severity);
    defer {
        if (description != null) _ = c.MagickRelinquishMemory(@ptrCast(description));
    }
    return severity == c.ResourceLimitError or severity == c.ResourceLimitFatalError or
        severity == c.CacheError or severity == c.CacheFatalError;
}

/// Decodes `bytes` (a complete local file) into a terminal-uploadable payload.
/// The returned payload is owned by the caller.
pub fn decode(allocator: Allocator, bytes: []const u8) (Allocator.Error || DecodeError)!Decoded {
    return decodeInternal(allocator, bytes, false);
}

/// Decode the root and retain the compressed source for animated GIFs.
pub fn decodeAnimated(allocator: Allocator, bytes: []const u8) (Allocator.Error || DecodeError)!Decoded {
    return decodeInternal(allocator, bytes, true);
}

/// Display a static root when an animation exceeds the streaming limits
/// or contains an invalid later scene. Preserve allocation failures.
pub fn decodeForDisplay(allocator: Allocator, bytes: []const u8) (Allocator.Error || DecodeError)!Decoded {
    return decodeAnimated(allocator, bytes) catch |err| {
        if (isGif(bytes) and err != error.OutOfMemory) return decode(allocator, bytes);
        return err;
    };
}

fn decodeInternal(allocator: Allocator, bytes: []const u8, want_animation: bool) (Allocator.Error || DecodeError)!Decoded {
    if (bytes.len > max_file_bytes) return error.ImageTooLarge;
    if (bytes.len == 0) return error.CorruptImage;

    if (pngSize(bytes)) |size| {
        try checkSize(size.width, size.height);
        const copy = try allocator.dupe(u8, bytes);
        return .{ .width = size.width, .height = size.height, .payload = .{ .png = copy } };
    }
    if (unsupportedFormat(bytes)) return error.UnsupportedFormat;
    // LunaSVG validates the XML root, including documents with long leading
    // comments, processing instructions or a doctype. Strip only a UTF-8 BOM.
    const xml = std.mem.trimStart(u8, if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes, " \t\r\n");
    if (std.mem.startsWith(u8, xml, "<svg") or std.mem.startsWith(u8, xml, "<?") or std.mem.startsWith(u8, xml, "<!")) {
        if (comptime !magickwand_available) return error.UnsupportedFormat;
        return decodeSvg(allocator, xml);
    }
    const format = formatOf(bytes) orelse return error.CorruptImage;
    if (comptime !magickwand_available) return error.UnsupportedFormat;

    if (want_animation and format == .gif) return decodeGifAnimated(allocator, bytes);
    return decodeWithMagickWand(allocator, bytes, format);
}

const SvgResult = enum(c_int) { ok, invalid, too_large, out_of_memory };
extern fn minecode_svg_render(
    data: [*]const u8,
    length: usize,
    dimension_limit: usize,
    pixel_limit: usize,
    write: *const fn (*anyopaque, [*]const u8, c_int) callconv(.c) void,
    context: *anyopaque,
) SvgResult;

fn decodeSvg(allocator: Allocator, xml: []const u8) (Allocator.Error || DecodeError)!Decoded {
    const Output = struct {
        allocator: Allocator,
        png: std.ArrayList(u8) = .empty,
        failed: bool = false,

        fn write(context: *anyopaque, data: [*]const u8, length: c_int) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.failed or length <= 0) return;
            self.png.appendSlice(self.allocator, data[0..@intCast(length)]) catch {
                self.failed = true;
            };
        }
    };
    var output = Output{ .allocator = allocator };
    defer output.png.deinit(allocator);
    const result = minecode_svg_render(xml.ptr, xml.len, max_dimension, max_pixels, Output.write, &output);
    if (output.failed) return error.OutOfMemory;
    switch (result) {
        .ok => {},
        .invalid => return error.CorruptImage,
        .too_large => return error.ImageTooLarge,
        .out_of_memory => return error.OutOfMemory,
    }
    const size = pngSize(output.png.items) orelse return error.CorruptImage;
    return .{ .width = size.width, .height = size.height, .payload = .{ .png = try output.png.toOwnedSlice(allocator) } };
}

pub const StreamError = Allocator.Error || DecodeError;

/// Frame boundaries for the pinned ImageMagick GIF reader. MagickWand's
/// scene selection still decodes all preceding scenes, and reading the whole
/// sequence keeps their pixel caches alive. Supply one scene at a time with
/// the original header and global color table. All extension interpretation,
/// palette expansion, interlacing and LZW decoding stay in ImageMagick.
const GifIndex = struct {
    width: usize,
    height: usize,
    header: []const u8,
    scenes: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *GifIndex, allocator: Allocator) void {
        self.scenes.deinit(allocator);
    }

    fn init(allocator: Allocator, bytes: []const u8) StreamError!GifIndex {
        if (bytes.len < 13) return error.CorruptImage;
        const width: usize = std.mem.readInt(u16, bytes[6..8], .little);
        const height: usize = std.mem.readInt(u16, bytes[8..10], .little);
        try checkSize(width, height);
        const limit = @min(max_animation_frames, max_animation_pixels / (width * height));

        const start = 13 + paletteSize(bytes[10]);
        if (start > bytes.len) return error.CorruptImage;
        var index = GifIndex{ .width = width, .height = height, .header = bytes[0..start] };
        errdefer index.deinit(allocator);
        var remaining_pixels: usize = max_animation_pixels;
        var scene = start;
        var pos = start;
        while (pos < bytes.len) {
            const marker = bytes[pos];
            pos += 1;
            switch (marker) {
                0x3b => break, // trailer
                0x21 => pos += 1, // extension label
                0x2c => {
                    if (index.scenes.items.len == limit) return error.ImageTooLarge;
                    if (bytes.len - pos < 9) return error.CorruptImage;
                    const descriptor = bytes[pos..][0..9];
                    const frame_width: usize = std.mem.readInt(u16, descriptor[4..6], .little);
                    const frame_height: usize = std.mem.readInt(u16, descriptor[6..8], .little);
                    try checkSize(frame_width, frame_height);
                    if (frame_width * frame_height > remaining_pixels) return error.ImageTooLarge;
                    remaining_pixels -= frame_width * frame_height;
                    pos += 9 + paletteSize(descriptor[8]) + 1; // descriptor, local table, code size
                },
                else => return error.CorruptImage,
            }
            // Both extensions and image data end with an empty sub-block.
            while (true) {
                if (pos >= bytes.len) return error.CorruptImage;
                const len = bytes[pos];
                pos += 1;
                if (len == 0) break;
                pos += len;
            }
            if (marker == 0x2c) {
                try index.scenes.append(allocator, bytes[scene..pos]);
                scene = pos;
            }
        }
        if (index.scenes.items.len == 0) return error.CorruptImage;
        return index;
    }

    fn paletteSize(flags: u8) usize {
        if (flags & 0x80 == 0) return 0;
        return @as(usize, 6) << @intCast(flags & 7);
    }
};

/// The source bytes are borrowed until deinit. Each worker turn decodes a
/// single GIF scene and composites it onto a reusable transparent canvas.
pub const Stream = struct {
    allocator: Allocator,
    index: GifIndex,
    blob: std.ArrayList(u8) = .empty,
    canvas: *c.MagickWand,
    scene: *c.MagickWand,
    previous: ?[]align(4) u8 = null,
    rgba: []align(4) u8,
    png: []u8,
    width: usize,
    height: usize,
    frame_count: usize,
    next_index: usize = 0,
    root_delay_ms: u32,
    iterations: u32,

    pub fn deinit(self: *Stream) void {
        self.index.deinit(self.allocator);
        self.blob.deinit(self.allocator);
        _ = c.DestroyMagickWand(self.scene);
        _ = c.DestroyMagickWand(self.canvas);
        if (self.previous) |prev| self.allocator.free(prev);
        self.allocator.free(self.rgba);
        self.allocator.free(self.png);
        self.* = undefined;
    }

    pub fn skipRoot(self: *Stream) void {
        if (self.next_index == 0) self.next_index = 1;
    }

    pub fn nextFrame(self: *Stream, allocator: Allocator) StreamError!?Frame {
        return self.advance(allocator, false);
    }

    /// Terminal uploads can refer to a previous frame. Compare displayed
    /// canvases after composition so disposal and transparent clears are included.
    pub fn nextUpload(self: *Stream, allocator: Allocator) StreamError!?Frame {
        return self.advance(allocator, true);
    }

    fn advance(self: *Stream, allocator: Allocator, upload: bool) StreamError!?Frame {
        if (comptime !magickwand_available) return error.UnsupportedFormat;
        if (self.next_index >= self.frame_count) return null;
        const delta = upload and self.next_index != 0;
        if (self.next_index != 0) {
            if (delta) {
                if (self.previous == null) self.previous = try self.allocator.alignedAlloc(u8, .of(u32), self.rgba.len);
                std.mem.swap([]align(4) u8, &self.previous.?, &self.rgba);
            }
            self.blob.clearRetainingCapacity();
            try self.blob.appendSlice(self.allocator, self.index.header);
            try self.blob.appendSlice(self.allocator, self.index.scenes.items[self.next_index]);
            try self.blob.append(self.allocator, 0x3b);
            c.ClearMagickWand(self.scene);
            if (c.MagickReadImageBlob(self.scene, self.blob.items.ptr, self.blob.items.len) == c.MagickFalse)
                return mapException(self.scene);
            try self.composite();
        }
        self.next_index += 1;
        const rect = if (delta) self.changedRect() else Frame.Rect{ .x = 0, .y = 0, .width = self.width, .height = self.height };
        const payload = try self.encodeCanvas(allocator, rect);
        return .{
            .payload = payload,
            .delay_ms = frameDelayMs(self.scene),
            .patch = if (payload == .png and (rect.width != self.width or rect.height != self.height)) rect else null,
        };
    }

    fn composite(self: *Stream) StreamError!void {
        var width: usize = 0;
        var height: usize = 0;
        var x: isize = 0;
        var y: isize = 0;
        if (c.MagickGetImagePage(self.scene, &width, &height, &x, &y) == c.MagickFalse)
            return mapException(self.scene);
        const disposal = c.MagickGetImageDispose(self.scene);
        const target = if (disposal == c.PreviousDispose)
            c.CloneMagickWand(self.canvas) orelse return error.OutOfMemory
        else
            self.canvas;
        defer if (target != self.canvas) {
            _ = c.DestroyMagickWand(target);
        };
        if (c.MagickCompositeImage(target, self.scene, c.OverCompositeOp, c.MagickTrue, x, y) == c.MagickFalse)
            return mapException(target);
        if (c.MagickExportImagePixels(target, 0, 0, self.width, self.height, "RGBA", c.CharPixel, self.rgba.ptr) == c.MagickFalse)
            return mapException(target);
        if (disposal == c.BackgroundDispose and
            c.MagickCompositeImage(target, self.scene, c.ClearCompositeOp, c.MagickTrue, x, y) == c.MagickFalse)
            return mapException(target);
    }

    // The native byte comparison keeps row scans fast even on Zig Debug
    // backends without vectorized std.mem.eql.
    extern "c" fn memcmp(a: *const anyopaque, b: *const anyopaque, n: usize) c_int;

    fn changedRect(self: *const Stream) Frame.Rect {
        const current = std.mem.bytesAsSlice(u32, self.rgba);
        const previous = std.mem.bytesAsSlice(u32, self.previous.?);
        var left = self.width;
        var right: usize = 0;
        var top = self.height;
        var bottom: usize = 0;
        for (0..self.height) |y| {
            const start = y * self.width;
            const row = current[start..][0..self.width];
            const old = previous[start..][0..self.width];
            if (memcmp(row.ptr, old.ptr, self.width * 4) == 0) continue;
            top = @min(top, y);
            bottom = y + 1;
            if (memcmp(row.ptr, old.ptr, left * 4) != 0)
                left = std.mem.findDiff(u32, row[0..left], old[0..left]).?;
            if (memcmp(row.ptr + right, old.ptr + right, (self.width - right) * 4) != 0) {
                var x = self.width;
                while (x > right and row[x - 1] == old[x - 1]) x -= 1;
                right = x;
            }
        }
        // An identical frame still has its own gap and frame number.
        if (bottom == 0) return .{ .x = 0, .y = 0, .width = 1, .height = 1 };
        return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
    }

    // Encode directly with the pinned libpng. Reuse the output buffer between
    // frames and copy only the bytes needed by the current upload.
    fn encodeCanvas(self: *Stream, allocator: Allocator, rect: Frame.Rect) StreamError!Payload {
        var image = std.mem.zeroes(c.png_image);
        image.version = c.PNG_IMAGE_VERSION;
        image.width = @intCast(rect.width);
        image.height = @intCast(rect.height);
        image.format = c.PNG_FORMAT_RGBA;
        image.flags = c.PNG_IMAGE_FLAG_FAST;
        const pixels = self.rgba.ptr + (rect.y * self.width + rect.x) * 4;
        var len = self.png.len;
        while (c.png_image_write_to_memory(&image, self.png.ptr, &len, 0, pixels, @intCast(self.width * 4), null) == 0) {
            if (len <= self.png.len) return .{ .rgba = try allocator.dupe(u8, self.rgba) };
            self.png = try self.allocator.realloc(self.png, len);
        }
        return .{ .png = try allocator.dupe(u8, self.png[0..len]) };
    }
};

fn frameDelayMs(wand: *c.MagickWand) u32 {
    // The pinned GIF coder reports delays in hundredths of a second.
    const ms = c.MagickGetImageDelay(wand) * 10;
    return if (ms < 20) 100 else @intCast(ms);
}

pub fn initStream(allocator: Allocator, bytes: []const u8) StreamError!Stream {
    if (bytes.len > max_file_bytes) return error.ImageTooLarge;
    if (bytes.len == 0) return error.CorruptImage;
    if (!isGif(bytes)) return error.UnsupportedFormat;
    if (comptime !magickwand_available) return error.UnsupportedFormat;
    var index = try GifIndex.init(allocator, bytes);
    errdefer index.deinit(allocator);
    ensureInitialized();
    const scene = c.NewMagickWand() orelse return error.OutOfMemory;
    errdefer _ = c.DestroyMagickWand(scene);
    c.MinecodeMagickSetFirstFrame(scene);
    if (c.MagickReadImageBlob(scene, bytes.ptr, bytes.len) == c.MagickFalse) return mapException(scene);
    const width = index.width;
    const height = index.height;
    const canvas = c.NewMagickWand() orelse return error.OutOfMemory;
    errdefer _ = c.DestroyMagickWand(canvas);
    const transparent = c.NewPixelWand() orelse return error.OutOfMemory;
    defer _ = c.DestroyPixelWand(transparent);
    if (c.PixelSetColor(transparent, "none") == c.MagickFalse) return error.CorruptImage;
    if (c.MagickNewImage(canvas, width, height, transparent) == c.MagickFalse) return mapException(canvas);
    const rgba = try allocator.alignedAlloc(u8, .of(u32), width * height * 4);
    errdefer allocator.free(rgba);
    var stream = Stream{
        .allocator = allocator,
        .index = index,
        .scene = scene,
        .canvas = canvas,
        .rgba = rgba,
        .png = try allocator.alloc(u8, @min(rgba.len + 256, 65536)),
        .width = width,
        .height = height,
        .frame_count = index.scenes.items.len,
        .root_delay_ms = frameDelayMs(scene),
        .iterations = @intCast(c.MagickGetImageIterations(scene)),
    };
    errdefer allocator.free(stream.png);
    try stream.composite();
    return stream;
}

fn decodeGifAnimated(allocator: Allocator, bytes: []const u8) StreamError!Decoded {
    var stream = try initStream(allocator, bytes);
    defer stream.deinit();
    const root = (try stream.nextFrame(allocator)) orelse return error.CorruptImage;
    errdefer freePayload(allocator, root.payload);
    return .{
        .width = stream.width,
        .height = stream.height,
        .payload = root.payload,
        .animation = if (stream.frame_count > 1) .{
            .source = try allocator.dupe(u8, bytes),
            .frame_count = stream.frame_count,
            .root_delay_ms = root.delay_ms,
            .iterations = stream.iterations,
        } else null,
    };
}

fn decodeWithMagickWand(
    allocator: Allocator,
    bytes: []const u8,
    format: Format,
) (Allocator.Error || DecodeError)!Decoded {
    ensureInitialized();
    const wand = c.NewMagickWand() orelse return error.OutOfMemory;
    defer _ = c.DestroyMagickWand(wand);
    c.MinecodeMagickSetFirstFrame(wand);

    // The ICON coder registers no magic header. A blob has no filename to
    // select its decoder, so supply the format identified by the ICO header.
    if (format == .ico and c.MagickSetFormat(wand, "ICO") == c.MagickFalse) return mapException(wand);
    if (c.MagickReadImageBlob(wand, bytes.ptr, bytes.len) == c.MagickFalse) {
        return mapException(wand);
    }
    // ImageToBlob gives the wand's format precedence over the image's PNG format.
    if (format == .ico) _ = c.MagickSetFormat(wand, null);

    c.MagickSetFirstIterator(wand);
    const width: usize = @intCast(c.MagickGetImageWidth(wand));
    const height: usize = @intCast(c.MagickGetImageHeight(wand));
    try checkSize(width, height);
    const payload = try encodeFrame(allocator, wand, width, height);
    return .{ .width = width, .height = height, .payload = payload };
}

fn encodeFrame(allocator: Allocator, wand: *c.MagickWand, width: usize, height: usize) (Allocator.Error || DecodeError)!Payload {
    if (c.MagickSetImageFormat(wand, "PNG") == c.MagickFalse and isResourceFailure(wand)) {
        return mapException(wand);
    }

    var png_length: usize = 0;
    const blob = c.MagickGetImageBlob(wand, &png_length);
    if (blob != null) {
        defer _ = c.MagickRelinquishMemory(@ptrCast(blob));
        const copy = allocator.dupe(u8, blob[0..png_length]) catch |err| {
            return err;
        };
        return .{ .png = copy };
    }
    if (isResourceFailure(wand)) return mapException(wand);

    // The PNG encoder failed for a recoverable reason: upload RGBA directly.
    const rgba_len = std.math.mul(usize, width, height) catch return error.ImageTooLarge;
    const byte_len = std.math.mul(usize, rgba_len, 4) catch return error.ImageTooLarge;
    const rgba = try allocator.alloc(u8, byte_len);
    errdefer allocator.free(rgba);
    if (c.MagickExportImagePixels(wand, 0, 0, width, height, "RGBA", c.CharPixel, rgba.ptr) == c.MagickFalse) {
        return mapException(wand);
    }
    return .{ .rgba = rgba };
}
