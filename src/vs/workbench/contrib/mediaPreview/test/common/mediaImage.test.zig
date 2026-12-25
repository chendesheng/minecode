// Tests for the terminal image decoder in `common/mediaImage.zig`. The PNG,
// unsupported-format and size-limit cases exercise the same paths as the
// browser preview's `HTMLImageElement` decode checks.

const std = @import("std");
const mediaImage = @import("../../common/mediaImage.zig");
const png_reader = @import("png_reader.zig");
const decode = mediaImage.decode;
const pngSize = mediaImage.pngSize;
const unsupportedFormat = mediaImage.unsupportedFormat;

const png_signature = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A };

/// Non-PNG decode paths need the static MagickWand binding.
fn requireMagickWand() !void {
    if (!mediaImage.magickwand_available) return error.SkipZigTest;
}

fn writeU16(buffer: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, buffer[offset..][0..2], value, .little);
}

fn writeU32(buffer: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, buffer[offset..][0..4], value, .little);
}

test "mediaImage: PNG dimensions are read from IHDR and the bytes pass through" {
    // A valid 1x1 RGB PNG.
    const png = [_]u8{
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
        0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
        0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
        0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
        0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
        0x44, 0xAE, 0x42, 0x60, 0x82,
    };
    const size = pngSize(&png) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), size.width);
    try std.testing.expectEqual(@as(usize, 1), size.height);

    var decoded = try decode(std.testing.allocator, &png);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expect(decoded.payload == .png);
    try std.testing.expectEqualSlices(u8, &png, decoded.payload.bytes());
}

test "mediaImage: BMP is decoded and re-encoded as PNG" {
    try requireMagickWand();
    // 14-byte file header + a 108-byte V4 info header + 16 bytes of bottom-up
    // 24-bit pixels.
    var bmp: [138]u8 = @splat(0);
    bmp[0] = 'B';
    bmp[1] = 'M';
    writeU32(&bmp, 2, @intCast(bmp.len));
    writeU32(&bmp, 10, 122);
    writeU32(&bmp, 14, 108);
    writeU32(&bmp, 18, 2);
    writeU32(&bmp, 22, 2);
    writeU16(&bmp, 26, 1);
    writeU16(&bmp, 28, 24);
    writeU32(&bmp, 34, 16);
    // Bottom-up rows: blue, green / red, white (BGR order).
    bmp[122..128].* = .{ 255, 0, 0, 0, 255, 0 };
    bmp[130..136].* = .{ 0, 0, 255, 255, 255, 255 };

    var decoded = try decode(std.testing.allocator, &bmp);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), decoded.width);
    try std.testing.expectEqual(@as(usize, 2), decoded.height);
    try std.testing.expect(decoded.payload == .png);
    const size = pngSize(decoded.payload.bytes()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), size.width);
}

test "mediaImage: unsupported formats are distinguished from corrupt data" {
    try std.testing.expect(unsupportedFormat("\x00\x00\x00\x18ftypavif"));
    try std.testing.expect(!unsupportedFormat("RIFF\x00\x00\x00\x00WEBPVP8 "));
    try std.testing.expectError(error.UnsupportedFormat, decode(std.testing.allocator, "\x00\x00\x00\x18ftypavif"));
    try std.testing.expectError(
        if (mediaImage.magickwand_available) error.CorruptImage else error.UnsupportedFormat,
        decode(std.testing.allocator, "RIFF\x00\x00\x00\x00WEBPVP8 "),
    );
    try std.testing.expectError(error.CorruptImage, decode(std.testing.allocator, "not an image at all"));
}

test "mediaImage: lossless WebP preserves color and alpha" {
    try requireMagickWand();
    const fixture = @embedFile("fixtures/rgba-lossless.webp");
    var decoded = try decode(std.testing.allocator, fixture);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), decoded.width);
    try std.testing.expectEqual(@as(usize, 2), decoded.height);
    var image = try pngPixels(std.testing.allocator, &decoded);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &.{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 255, 128,
    }, image.rgba);
}

test "mediaImage: lossy WebP decodes with alpha" {
    try requireMagickWand();
    const fixture = @embedFile("fixtures/rgba-lossy.webp");
    var decoded = try decode(std.testing.allocator, fixture);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 16), decoded.width);
    try std.testing.expectEqual(@as(usize, 16), decoded.height);
    var image = try pngPixels(std.testing.allocator, &decoded);
    defer image.deinit(std.testing.allocator);
    try expectApproxRgba(&.{ 255, 0, 2, 255 }, image.rgba[(3 * 16 + 3) * 4 ..][0..4], 4);
    try expectApproxRgba(&.{ 0, 255, 1, 255 }, image.rgba[(3 * 16 + 12) * 4 ..][0..4], 4);
    try expectApproxRgba(&.{ 0, 1, 253, 255 }, image.rgba[(12 * 16 + 3) * 4 ..][0..4], 4);
    try expectApproxRgba(&.{ 255, 255, 255, 128 }, image.rgba[(12 * 16 + 12) * 4 ..][0..4], 4);
}

test "mediaImage: lossless WebP preserves a transparent border" {
    try requireMagickWand();
    const fixture = @embedFile("fixtures/transparent-border.webp");
    var decoded = try decode(std.testing.allocator, fixture);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), decoded.width);
    try std.testing.expectEqual(@as(usize, 4), decoded.height);
    var image = try pngPixels(std.testing.allocator, &decoded);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), image.rgba[3]);
    try std.testing.expectEqual(@as(u8, 0), image.rgba[(3 * 4 + 3) * 4 + 3]);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, image.rgba[(1 * 4 + 1) * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, image.rgba[(1 * 4 + 2) * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 128 }, image.rgba[(2 * 4 + 1) * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 128 }, image.rgba[(2 * 4 + 2) * 4 ..][0..4]);
}

test "mediaImage: animated WebP shows its first frame" {
    try requireMagickWand();
    const fixture = @embedFile("fixtures/two-frame.webp");
    var decoded = try decode(std.testing.allocator, fixture);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expect(decoded.animation == null);
    try std.testing.expectEqual(@as(usize, 2), decoded.width);
    try std.testing.expectEqual(@as(usize, 2), decoded.height);
    var image = try pngPixels(std.testing.allocator, &decoded);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &.{
        255, 0, 0, 255,
        255, 0, 0, 255,
        255, 0, 0, 255,
        255, 0, 0, 255,
    }, image.rgba);
}

test "mediaImage: SVG uses its viewBox and preserves transparency" {
    const svg = "\xef\xbb\xbf<?xml version=\"1.0\"?>\n<!-- icon -->" ++
        "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 2 1\">" ++
        "<rect width=\"1\" height=\"1\" fill=\"#ff0000\"/></svg>";
    if (!mediaImage.magickwand_available) {
        try std.testing.expectError(error.UnsupportedFormat, decode(std.testing.allocator, svg));
        return;
    }
    var decoded = try decode(std.testing.allocator, svg);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), decoded.width);
    try std.testing.expectEqual(@as(usize, 1), decoded.height);
    var image = try pngPixels(std.testing.allocator, &decoded);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 0, 0, 0 }, image.rgba);
}

test "mediaImage: SVG rejects invalid and oversized images and propagates allocation failure" {
    try requireMagickWand();
    const a = std.testing.allocator;
    try std.testing.expectError(error.CorruptImage, decode(a, "<svg><g></svg>"));
    try std.testing.expectError(error.ImageTooLarge, decode(a, "<svg width='20000' height='1'/>"));
    try std.testing.expectError(error.ImageTooLarge, decode(a, "<svg width='4096' height='4097'/>"));
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, decode(failing.allocator(), "<svg width='2' height='2'/>"));
}

test "mediaImage: SVG draws embedded pixels and ignores external file references" {
    try requireMagickWand();
    const a = std.testing.allocator;
    const io = std.testing.io;
    const png = @embedFile("fixtures/rgba.png");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "external.png", .data = png });
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPathFile(io, "external.png", &path);
    const encoder = std.base64.standard.Encoder;
    var encoded: [encoder.calcSize(png.len)]u8 = undefined;
    const svg = try std.fmt.allocPrint(a, "<svg width='4' height='2'>" ++
        "<image width='2' height='2' href='data:image/png;base64,{s}'/>" ++
        "<image x='2' width='2' height='2' href='{s}'/></svg>", .{
        encoder.encode(&encoded, png), path[0..length],
    });
    defer a.free(svg);
    var decoded = try decode(a, svg);
    defer decoded.deinit(a);
    var image = try pngPixels(a, &decoded);
    defer image.deinit(a);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, image.rgba[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, image.rgba[8..12]);
}

test "mediaImage: PNG inside an ICO preserves color and alpha" {
    const png = @embedFile("fixtures/rgba.png");
    var ico: [22 + png.len]u8 = @splat(0);
    writeU16(&ico, 2, 1); // Icon, one directory entry.
    writeU16(&ico, 4, 1);
    ico[6] = 2;
    ico[7] = 2;
    writeU16(&ico, 10, 1);
    writeU16(&ico, 12, 32);
    writeU32(&ico, 14, png.len);
    writeU32(&ico, 18, 22);
    @memcpy(ico[22..], png);

    if (!mediaImage.magickwand_available) {
        try std.testing.expectError(error.UnsupportedFormat, decode(std.testing.allocator, &ico));
        return;
    }
    try std.testing.expectError(error.CorruptImage, decode(std.testing.allocator, ico[0..6]));
    var decoded = try decode(std.testing.allocator, &ico);
    defer decoded.deinit(std.testing.allocator);
    var image = try pngPixels(std.testing.allocator, &decoded);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &.{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 255, 128,
    }, image.rgba);
}

test "mediaImage: oversized dimensions are rejected before decoding pixels" {
    var png: [33]u8 = @splat(0);
    @memcpy(png[0..8], &png_signature);
    @memcpy(png[12..16], "IHDR");
    std.mem.writeInt(u32, png[16..20], 20000, .big);
    std.mem.writeInt(u32, png[20..24], 20000, .big);
    try std.testing.expectError(error.ImageTooLarge, decode(std.testing.allocator, &png));
}

test "mediaImage: Windows 3.x top-down BMP decodes" {
    try requireMagickWand();
    var bmp: [70]u8 = @splat(0);
    bmp[0] = 'B';
    bmp[1] = 'M';
    writeU32(&bmp, 2, @intCast(bmp.len));
    writeU32(&bmp, 10, 54);
    writeU32(&bmp, 14, 40);
    writeU32(&bmp, 18, 2);
    // Negative height: rows are stored top-down.
    std.mem.writeInt(i32, bmp[22..26], -2, .little);
    writeU16(&bmp, 26, 1);
    writeU16(&bmp, 28, 24);
    writeU32(&bmp, 34, 16);
    bmp[54..60].* = .{ 0, 0, 255, 255, 255, 255 };
    bmp[62..68].* = .{ 255, 0, 0, 0, 255, 0 };

    var decoded = try decode(std.testing.allocator, &bmp);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), decoded.width);
    try std.testing.expectEqual(@as(usize, 2), decoded.height);
    try std.testing.expect(decoded.payload == .png);
}

fn pngPixels(allocator: std.mem.Allocator, decoded: *const mediaImage.Decoded) !png_reader.Image {
    try std.testing.expect(decoded.payload == .png);
    return png_reader.decode(allocator, decoded.payload.bytes());
}

fn expectApproxRgba(expected: []const u8, actual: []const u8, tolerance: u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        const diff = if (want > got) want - got else got - want;
        if (diff > tolerance) return error.PixelMismatch;
    }
}

test "mediaImage: PNG passthrough keeps ancillary chunks and known pixels" {
    const fixture = @embedFile("fixtures/rgba.png");
    var decoded = try decode(std.testing.allocator, fixture);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, fixture, decoded.payload.bytes());

    var image = try pngPixels(std.testing.allocator, &decoded);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), image.width);
    try std.testing.expectEqual(@as(usize, 2), image.height);
    try std.testing.expectEqualSlices(u8, &.{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 255, 128,
    }, image.rgba);
}

test "mediaImage: top-down 32-bit BMP keeps row order and alpha" {
    try requireMagickWand();
    const fixture = @embedFile("fixtures/top-down-32.bmp");
    var decoded = try decode(std.testing.allocator, fixture);
    defer decoded.deinit(std.testing.allocator);
    var image = try pngPixels(std.testing.allocator, &decoded);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &.{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 255, 128,
    }, image.rgba);
}

test "mediaImage: Windows 3.x 24-bit BMP row order" {
    try requireMagickWand();
    const fixture = @embedFile("fixtures/windows3-24.bmp");
    var decoded = try decode(std.testing.allocator, fixture);
    defer decoded.deinit(std.testing.allocator);
    var image = try pngPixels(std.testing.allocator, &decoded);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &.{
        255, 0,   0,   255,
        255, 255, 255, 255,
        0,   0,   255, 255,
        0,   255, 0,   255,
    }, image.rgba);
}

test "mediaImage: animated GIF keeps the source and displays the first frame" {
    try requireMagickWand();
    const fixture = @embedFile("fixtures/two-frame.gif");
    var decoded = try decode(std.testing.allocator, fixture);
    defer decoded.deinit(std.testing.allocator);
    const animation = decoded.animation orelse return error.MissingAnimation;
    try std.testing.expectEqual(2, animation.frame_count);
    try std.testing.expectEqualSlices(u8, fixture, animation.source);
    try std.testing.expectEqual(@as(usize, 2), decoded.width);
    try std.testing.expectEqual(@as(usize, 2), decoded.height);
    var image = try pngPixels(std.testing.allocator, &decoded);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &.{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 255, 255,
    }, image.rgba);
}

test "mediaImage: TIFF decodes its first page" {
    try requireMagickWand();
    const fixture = @embedFile("fixtures/one-page.tiff");
    var decoded = try decode(std.testing.allocator, fixture);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), decoded.width);
    try std.testing.expectEqual(@as(usize, 2), decoded.height);
    var image = try pngPixels(std.testing.allocator, &decoded);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &.{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 255, 128,
    }, image.rgba);
}

test "mediaImage: JPEG decodes with orientation and tolerant color" {
    try requireMagickWand();
    const fixture = @embedFile("fixtures/photo.jpg");
    var decoded = try decode(std.testing.allocator, fixture);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), decoded.width);
    try std.testing.expectEqual(@as(usize, 2), decoded.height);
    var image = try pngPixels(std.testing.allocator, &decoded);
    defer image.deinit(std.testing.allocator);
    try expectApproxRgba(&.{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 255, 255,
    }, image.rgba, 24);
}

test "mediaImage: two-page TIFF returns the first page" {
    try requireMagickWand();
    const fixture = @embedFile("fixtures/two-pages.tiff");
    var decoded = try decode(std.testing.allocator, fixture);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), decoded.width);
    try std.testing.expectEqual(@as(usize, 2), decoded.height);
    var image = try pngPixels(std.testing.allocator, &decoded);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &.{
        0,   0,   0,   255,
        64,  64,  64,  255,
        128, 128, 128, 255,
        255, 255, 255, 255,
    }, image.rgba);
}

test "mediaImage: allocation failure while copying decoded output is OutOfMemory" {
    try requireMagickWand();
    const fixture = @embedFile("fixtures/photo.jpg");
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, decode(failing.allocator(), fixture));
}

test "mediaImage: truncated and unrecognized data are CorruptImage" {
    try requireMagickWand();
    const jpeg = @embedFile("fixtures/photo.jpg");
    try std.testing.expectError(error.CorruptImage, decode(std.testing.allocator, jpeg[0..16]));
    try std.testing.expectError(error.CorruptImage, decode(std.testing.allocator, "BMnot a bitmap"));
    try std.testing.expectError(error.CorruptImage, decode(std.testing.allocator, "GIF89a"));
    try std.testing.expectError(error.CorruptImage, decode(std.testing.allocator, ""));

    const oversized = try std.testing.allocator.alloc(u8, mediaImage.max_file_bytes + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 0);
    try std.testing.expectError(error.ImageTooLarge, decode(std.testing.allocator, oversized));
}
