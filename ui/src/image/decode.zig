//! Image decoding for the terminal image loader and media preview.
//!
//! Port of the image branch of `src/vs/workbench/contrib/mediaPreview/` where
//! the browser's `HTMLImageElement` decoder is replaced by the pinned
//! MagickWand and LunaSVG libraries. The terminal speaks either PNG (`f=100`) or
//! raw RGBA (`f=32`):
//!
//!  * a PNG file is passed through unchanged (its IHDR gives the dimensions);
//!  * BMP/ICO/JPEG/TIFF are decoded by MagickWand, converted to PNG for a
//!    compact upload, with a raw-RGBA fallback when the PNG encoder fails for
//!    a recoverable reason;
//!  * animated GIFs decoded for the DOM `<img>` pipeline keep every coalesced
//!    frame, its display gap, and the loop count. `decode` keeps the first
//!    frame for the media preview; `initStream`/`Stream.nextFrame` let the DOM
//!    loader render the first frame and stream later frames while decoding;
//!  * static SVG is rasterized once at intrinsic size by LunaSVG, with
//!    installed fonts and no external image references. Browser scripting,
//!    filters and animation are unavailable. Zoom scales the resulting PNG;
//!  * WebP and AVIF report an unsupported-format message.
//!
//! ICO and TIFF files show their first image. This module only decodes bytes;
//! the image loader in `ui/src/image/loader.zig` decides where they come from.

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

/// Browsers substitute a standard delay for GIF frames that request no
/// measurable delay (most use 100 ms; delays under 20 ms are normalized the
/// same way). Kitty treats a zero gap as gapless, so every animation frame
/// must get a positive gap.
const min_frame_delay_ms: u32 = 20;
const default_frame_delay_ms: u32 = 100;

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
    payload: Payload,
    /// Display time of this frame before the next one is shown.
    delay_ms: u32,
};

/// Animated GIF frames after the root frame. Frames are fully coalesced by
/// ImageMagick so each PNG/RGBA payload is the whole canvas.
pub const Animation = struct {
    frames: []Frame,
    /// Number of initialized entries in `frames`. A streaming loader fills the
    /// preallocated slice incrementally; a complete decode sets this to
    /// `frames.len`.
    loaded: usize,
    /// Display time of the root frame before the next frame is shown.
    root_delay_ms: u32,
    /// GIF iterations: 0 loops forever, 1 plays once, N plays N times.
    iterations: u32,

    pub fn deinit(self: *Animation, allocator: Allocator) void {
        std.debug.assert(self.loaded <= self.frames.len);
        for (self.frames[0..self.loaded]) |*frame| freePayload(allocator, frame.payload);
        allocator.free(self.frames);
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
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return true;
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[4..8], "ftyp")) {
        const brand = bytes[8..12];
        if (std.mem.eql(u8, brand, "avif") or std.mem.eql(u8, brand, "avis")) return true;
    }
    return false;
}

const Format = enum { bmp, gif, ico, jpeg, png, tiff };

/// Restricts the decoder to the formats this build registered. MagickWand's
/// generic blob autodetection is wider, so an arbitrary byte string reaches
/// `CorruptImage` without invoking an unrelated coder.
fn formatOf(bytes: []const u8) ?Format {
    if (bytes.len >= 2 and bytes[0] == 'B' and bytes[1] == 'M') return .bmp;
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) return .gif;
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF) return .jpeg;
    if (isPng(bytes)) return .png;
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

/// Like `decode`, but an animated GIF keeps all of its coalesced frames and
/// timing metadata. Other formats return the same single-frame result as
/// `decode`.
pub fn decodeAnimated(allocator: Allocator, bytes: []const u8) (Allocator.Error || DecodeError)!Decoded {
    return decodeInternal(allocator, bytes, true);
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

/// Incremental animated-GIF decoder for the DOM image loader. `initStream`
/// reads and coalesces the GIF once; `nextFrame` encodes one frame per call on
/// a worker and yields its payload and display gap. The root frame is frame 0;
/// `skipRoot` lets a loader that already rendered frame 0 stream frames 1..N.
pub const Stream = struct {
    wand: *c.MagickWand,
    width: usize,
    height: usize,
    frame_count: usize,
    next_index: usize = 0,
    root_delay_ms: u32,
    iterations: u32,

    pub fn deinit(self: *Stream) void {
        _ = c.DestroyMagickWand(self.wand);
        self.* = undefined;
    }

    pub fn skipRoot(self: *Stream) void {
        if (self.frame_count > 0 and self.next_index == 0) self.next_index = 1;
    }

    pub fn nextFrame(self: *Stream, allocator: Allocator) StreamError!?Frame {
        if (self.next_index >= self.frame_count) return null;
        if (c.MagickSetIteratorIndex(self.wand, @intCast(self.next_index)) == c.MagickFalse) return error.CorruptImage;
        const delay_ms = frameDelayMs(self.wand);
        const payload = try encodeFrame(allocator, self.wand, self.width, self.height);
        self.next_index += 1;
        return .{ .payload = payload, .delay_ms = delay_ms };
    }
};

pub fn initStream(bytes: []const u8) StreamError!Stream {
    if (bytes.len > max_file_bytes) return error.ImageTooLarge;
    if (bytes.len == 0) return error.CorruptImage;
    if (!isGif(bytes)) return error.UnsupportedFormat;
    if (comptime !magickwand_available) return error.UnsupportedFormat;
    ensureInitialized();

    const wand = c.NewMagickWand() orelse return error.OutOfMemory;
    var input_owned: ?*c.MagickWand = wand;
    errdefer if (input_owned) |value| {
        _ = c.DestroyMagickWand(value);
    };
    if (c.MagickReadImageBlob(wand, bytes.ptr, bytes.len) == c.MagickFalse) return mapException(wand);
    const coalesced = c.MagickCoalesceImages(wand) orelse return mapException(wand);
    errdefer _ = c.DestroyMagickWand(coalesced);
    _ = c.DestroyMagickWand(wand);
    input_owned = null;

    c.MagickSetFirstIterator(coalesced);
    const width: usize = @intCast(c.MagickGetImageWidth(coalesced));
    const height: usize = @intCast(c.MagickGetImageHeight(coalesced));
    try checkSize(width, height);
    const frame_count: usize = @intCast(c.MagickGetNumberImages(coalesced));
    if (frame_count == 0) return error.CorruptImage;
    if (frame_count > max_animation_frames) return error.ImageTooLarge;
    const frame_pixels = std.math.mul(usize, width, height) catch return error.ImageTooLarge;
    const total_pixels = std.math.mul(usize, frame_pixels, frame_count) catch return error.ImageTooLarge;
    if (total_pixels > max_animation_pixels) return error.ImageTooLarge;

    c.MagickSetFirstIterator(coalesced);
    const raw_iterations = c.MagickGetImageIterations(coalesced);
    const iterations: u32 = @intCast(@min(raw_iterations, @as(usize, std.math.maxInt(u32))));
    return .{
        .wand = coalesced,
        .width = width,
        .height = height,
        .frame_count = frame_count,
        .root_delay_ms = frameDelayMs(coalesced),
        .iterations = iterations,
    };
}

fn decodeGifAnimated(allocator: Allocator, bytes: []const u8) StreamError!Decoded {
    var stream = try initStream(bytes);
    defer stream.deinit();
    if (stream.frame_count <= 1) {
        const frame = (try stream.nextFrame(allocator)) orelse return error.CorruptImage;
        return .{ .width = stream.width, .height = stream.height, .payload = frame.payload };
    }

    const frames = try allocator.alloc(Frame, stream.frame_count - 1);
    var stored: usize = 0;
    errdefer {
        for (frames[0..stored]) |*frame| freePayload(allocator, frame.payload);
        allocator.free(frames);
    }
    var root_payload: ?Payload = null;
    errdefer if (root_payload) |payload| freePayload(allocator, payload);
    const root = (try stream.nextFrame(allocator)) orelse return error.CorruptImage;
    root_payload = root.payload;
    while (try stream.nextFrame(allocator)) |frame| {
        if (stored >= frames.len) {
            freePayload(allocator, frame.payload);
            return error.CorruptImage;
        }
        frames[stored] = frame;
        stored += 1;
    }
    if (stored != frames.len) return error.CorruptImage;
    return .{
        .width = stream.width,
        .height = stream.height,
        .payload = root_payload.?,
        .animation = .{
            .frames = frames,
            .loaded = frames.len,
            .root_delay_ms = root.delay_ms,
            .iterations = stream.iterations,
        },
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

fn frameDelayMs(wand: *c.MagickWand) u32 {
    const delay = c.MagickGetImageDelay(wand);
    const ticks_per_second = c.MagickGetImageTicksPerSecond(wand);
    if (ticks_per_second == 0) return default_frame_delay_ms;
    const milliseconds = (@as(u64, @intCast(delay)) * 1000) / @as(u64, @intCast(ticks_per_second));
    if (milliseconds < min_frame_delay_ms) return default_frame_delay_ms;
    return @intCast(@min(milliseconds, std.math.maxInt(u32)));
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
