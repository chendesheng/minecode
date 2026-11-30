// Independent PNG reader for decoder parity tests.
//
// Only the subset produced by the terminal image path is supported: 8-bit
// non-interlaced RGB or RGBA. Keeping it independent of MagickWand means the
// tests compare decoded output rather than trusting the decoder under test.

const std = @import("std");

pub const Image = struct {
    width: usize,
    height: usize,
    rgba: []u8,

    pub fn deinit(self: *Image, allocator: std.mem.Allocator) void {
        allocator.free(self.rgba);
        self.* = undefined;
    }
};

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Image {
    const signature = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A };
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], &signature)) return error.NotPng;

    var width: usize = 0;
    var height: usize = 0;
    var color_type: u8 = 0;
    var bit_depth: u8 = 0;
    var palette: [256][3]u8 = undefined;
    var palette_count: usize = 0;
    var transparency: [256]u8 = @splat(255);
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(allocator);

    var offset: usize = 8;
    while (offset + 12 <= bytes.len) {
        const length = std.mem.readInt(u32, bytes[offset..][0..4], .big);
        const chunk_end = offset + 12 + @as(usize, length);
        if (chunk_end > bytes.len) return error.CorruptPng;
        const kind = bytes[offset + 4 .. offset + 8];
        const data = bytes[offset + 8 .. offset + 8 + length];
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (data.len != 13) return error.CorruptPng;
            width = std.mem.readInt(u32, data[0..4], .big);
            height = std.mem.readInt(u32, data[4..8], .big);
            if (data[10] != 0 or data[11] != 0 or data[12] != 0) return error.UnsupportedPng;
            color_type = data[9];
            bit_depth = data[8];
            if (color_type != 0 and color_type != 2 and color_type != 3 and color_type != 6) return error.UnsupportedPng;
            if (color_type == 2 or color_type == 6) {
                if (bit_depth != 8) return error.UnsupportedPng;
            } else if (bit_depth != 1 and bit_depth != 2 and bit_depth != 4 and bit_depth != 8) {
                return error.UnsupportedPng;
            }
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            if (data.len % 3 != 0 or data.len / 3 > palette.len) return error.CorruptPng;
            palette_count = data.len / 3;
            for (0..palette_count) |i| palette[i] = data[i * 3 ..][0..3].*;
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            const count = @min(data.len, transparency.len);
            @memcpy(transparency[0..count], data[0..count]);
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(allocator, data);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            break;
        }
        offset = chunk_end;
    }

    if (width == 0 or height == 0 or idat.items.len == 0) return error.CorruptPng;
    if (color_type == 3 and palette_count == 0) return error.CorruptPng;
    const channels: usize = switch (color_type) {
        0, 3 => 1,
        2 => 3,
        6 => 4,
        else => return error.UnsupportedPng,
    };
    const is_packed = color_type == 0 or color_type == 3;
    const row_len = if (is_packed)
        std.math.divCeil(usize, width * @as(usize, bit_depth), 8) catch return error.CorruptPng
    else
        std.math.mul(usize, width, channels) catch return error.CorruptPng;
    const filter_bpp: usize = if (is_packed) 1 else channels;
    const expected = std.math.mul(usize, height, row_len + 1) catch return error.CorruptPng;

    var compressed: std.Io.Reader = .fixed(idat.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate = std.compress.flate.Decompress.init(&compressed, .zlib, &window);
    const filtered = try inflate.reader.allocRemaining(allocator, .limited(expected + 1));
    defer allocator.free(filtered);
    if (filtered.len != expected) return error.CorruptPng;

    const rgba = try allocator.alloc(u8, @as(usize, width) * height * 4);
    errdefer allocator.free(rgba);
    const previous = try allocator.alloc(u8, row_len);
    defer allocator.free(previous);
    @memset(previous, 0);
    const current = try allocator.alloc(u8, row_len);
    defer allocator.free(current);

    var y: usize = 0;
    while (y < height) : (y += 1) {
        const row = filtered[y * (row_len + 1) ..][0 .. row_len + 1];
        const filter = row[0];
        @memcpy(current, row[1..]);
        var x: usize = 0;
        while (x < row_len) : (x += 1) {
            const left: u8 = if (x >= filter_bpp) current[x - filter_bpp] else 0;
            const above = previous[x];
            const upper_left: u8 = if (x >= filter_bpp) previous[x - filter_bpp] else 0;
            const predictor: u8 = switch (filter) {
                0 => 0,
                1 => left,
                2 => above,
                3 => @intCast((@as(u16, left) + above) / 2),
                4 => paeth(left, above, upper_left),
                else => return error.CorruptPng,
            };
            current[x] +%= predictor;
        }
        var pixel: usize = 0;
        while (pixel < width) : (pixel += 1) {
            const target = (y * width + pixel) * 4;
            switch (color_type) {
                0 => {
                    const sample = readSample(current, pixel, bit_depth);
                    const max = (@as(u16, 1) << @intCast(bit_depth)) - 1;
                    const value: u8 = @intCast(@as(u32, @intCast(sample)) * 255 / @as(u32, max));
                    rgba[target] = value;
                    rgba[target + 1] = value;
                    rgba[target + 2] = value;
                    rgba[target + 3] = 255;
                },
                3 => {
                    const index = readSample(current, pixel, bit_depth);
                    if (index >= palette_count) return error.CorruptPng;
                    rgba[target] = palette[index][0];
                    rgba[target + 1] = palette[index][1];
                    rgba[target + 2] = palette[index][2];
                    rgba[target + 3] = transparency[index];
                },
                else => {
                    const source = pixel * channels;
                    rgba[target] = current[source];
                    rgba[target + 1] = current[source + 1];
                    rgba[target + 2] = current[source + 2];
                    rgba[target + 3] = if (channels == 4) current[source + 3] else 255;
                },
            }
        }
        @memcpy(previous, current);
    }

    return .{ .width = width, .height = height, .rgba = rgba };
}

fn readSample(row: []const u8, index: usize, bit_depth: u8) usize {
    if (bit_depth == 8) return row[index];
    const per_byte = 8 / bit_depth;
    const used: u4 = @intCast(bit_depth * (index % per_byte + 1));
    const shift: u3 = @intCast(@as(u4, 8) - used);
    return (row[index / per_byte] >> shift) & ((@as(u8, 1) << @intCast(bit_depth)) - 1);
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i32, a) + @as(i32, b) - @as(i32, c);
    const pa = @abs(p - @as(i32, a));
    const pb = @abs(p - @as(i32, b));
    const pc = @abs(p - @as(i32, c));
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

test "png reader: decodes a known RGBA row" {
    const png = @embedFile("fixtures/rgba.png");
    const image = try decode(std.testing.allocator, png);
    defer {
        var owned = image;
        owned.deinit(std.testing.allocator);
    }
    try std.testing.expectEqual(@as(usize, 2), image.width);
    try std.testing.expectEqual(@as(usize, 2), image.height);
    try std.testing.expectEqualSlices(u8, &.{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 255, 128,
    }, image.rgba);
}
