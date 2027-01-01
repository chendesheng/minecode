// Reference data from @vscode/iconv-lite-umd 0.7.1 (iconv-lite 0.7.0).
const std = @import("std");
const testing = std.testing;
const iconv = @import("iconv_lite");
const reference = @import("vectors.zig");

test "all VS Code legacy encodings match the pinned JS encoder and decoder" {
    var bytes: [256]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @intCast(i);
    for (reference.vectors) |v| {
        errdefer std.debug.print("encoding {s}\n", .{v.id});
        const encoded = try iconv.encode(testing.allocator, reference.sample, v.id);
        defer testing.allocator.free(encoded);
        try testing.expectEqualSlices(u8, v.encoded, encoded);
        const decoded = try iconv.decode(testing.allocator, &bytes, v.id);
        defer testing.allocator.free(decoded);
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(decoded, &hash, .{});
        try testing.expectEqualStrings(v.decoded_hash, &std.fmt.bytesToHex(hash, .lower));
    }
}

test "canonical names, aliases, BOM and unknown encodings" {
    try testing.expect(iconv.encodingExists("ISO-8859-1:1987"));
    try testing.expect(iconv.encodingExists("sJiS"));
    try testing.expectError(error.UnknownEncoding, iconv.decode(testing.allocator, "", "unknown"));
    for ([_][]const u8{ "UTF-8", "utf16-le", "UTF16BE" }) |name| {
        const bytes = try iconv.encodeWithBOM(testing.allocator, "序幕😀", name, true);
        defer testing.allocator.free(bytes);
        const text = try iconv.decode(testing.allocator, bytes, name);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("序幕😀", text);
    }
}

test "Big5-HKSCS combines pairs and uses the default on an incomplete sequence" {
    const text = "Ê\u{304}ê\u{30c}Ê";
    const bytes = try iconv.encode(testing.allocator, text, "big5hkscs");
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, "\x88\x62\x88\xa5\x88\x66", bytes);
    const decoded = try iconv.decode(testing.allocator, bytes, "big5hkscs");
    defer testing.allocator.free(decoded);
    try testing.expectEqualStrings(text, decoded);
}

test "GB18030 encoder and decoder match iconv-lite across all Unicode scalars" {
    const a = testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(a);
    try input.ensureTotalCapacity(a, 4 * 0x110000);
    for (0..0x110000) |cp| {
        if (cp >= 0xd800 and cp <= 0xdfff) continue;
        var encoded: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(@intCast(cp), &encoded);
        input.appendSliceAssumeCapacity(encoded[0..n]);
    }
    const bytes = try iconv.encode(a, input.items, "GB-18030");
    defer a.free(bytes);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    try testing.expectEqualStrings(reference.gb_encoded_hash, &std.fmt.bytesToHex(hash, .lower));
    const decoded = try iconv.decode(a, bytes, "gb18030");
    defer a.free(decoded);
    std.crypto.hash.sha2.Sha256.hash(decoded, &hash, .{});
    try testing.expectEqualStrings(reference.gb_decoded_hash, &std.fmt.bytesToHex(hash, .lower));
}

test "truncated UTF-8 at end of input produces a single replacement" {
    const text = try iconv.decode(testing.allocator, "A\xf0\x9f\x92", "utf8");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("A�", text);
}

fn expectEverySplit(name: []const u8, input: []const u8, expected: []const u8, comptime direction: enum { encode, decode }) !void {
    var buffer: [2048]u8 = undefined;
    for (0..input.len + 1) |split| {
        errdefer std.debug.print("{s} {s} split at {d}\n", .{ name, @tagName(direction), split });
        var out = std.Io.Writer.fixed(&buffer);
        var stream = switch (direction) {
            .encode => try iconv.getEncoder(name, .{}),
            .decode => try iconv.getDecoder(name, .{}),
        };
        try stream.write(input[0..split], &out);
        try stream.write("", &out);
        try stream.write(input[split..], &out);
        try stream.end(&out);
        try testing.expectEqualSlices(u8, expected, out.buffered());
    }
}

test "every legacy codec handles split UTF-8 input and split encoded bytes" {
    for (reference.vectors) |v| {
        try expectEverySplit(v.id, reference.sample, v.encoded, .encode);
        const text = try iconv.decode(testing.allocator, v.encoded, v.id);
        defer testing.allocator.free(text);
        try expectEverySplit(v.id, v.encoded, text, .decode);
    }
}

test "multibyte decoder retains only unfinished input and retries malformed tails" {
    var buffer: [80]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var decoder = try iconv.getDecoder("gb18030", .{});
    try decoder.write("A\xd0", &out);
    try testing.expectEqualStrings("A", out.buffered());
    try decoder.write("\xf2\x94", &out);
    try testing.expectEqualStrings("A序", out.buffered());
    for ("\x39\xfc\x36\x81\x30\x81") |byte| try decoder.write(&.{byte}, &out);
    try testing.expectEqualStrings("A序😀", out.buffered());
    try decoder.end(&out);
    try decoder.end(&out);
    try testing.expectEqualStrings("A序😀�0�", out.buffered());
    try testing.expectError(error.StreamEnded, decoder.write("x", &out));
    try expectEverySplit("gb18030", "\x81\x30\x81\x41", "�0丄", .decode);
    try expectEverySplit("big5hkscs", "\x88\x62\x88\xa5", "Ê\u{304}ê\u{30c}", .decode);
    try expectEverySplit("big5hkscs", "Ê\u{304}ê\u{30c}Ê", "\x88\x62\x88\xa5\x88\x66", .encode);
}

test "UTF byte order marks, surrogate pairs and incomplete final sequences" {
    const text = "中😀\u{feff}a";
    for ([_][]const u8{ "utf8", "utf16le", "utf16be" }) |name| {
        const bytes = try iconv.encodeWithBOM(testing.allocator, text, name, true);
        defer testing.allocator.free(bytes);
        try expectEverySplit(name, bytes, text, .decode);
        var buffer: [64]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        var enc = try iconv.getEncoder(name, .{ .add_bom = true });
        try enc.write("", &out);
        for (text) |byte| try enc.write(&.{byte}, &out);
        try enc.end(&out);
        try testing.expectEqualSlices(u8, bytes, out.buffered());
        var dec = try iconv.getDecoder(name, .{ .strip_bom = false });
        out = std.Io.Writer.fixed(&buffer);
        for (bytes) |byte| try dec.write(&.{byte}, &out);
        try dec.end(&out);
        try testing.expectEqualStrings("\u{feff}" ++ text, out.buffered());
    }
    try expectEverySplit("utf8", "\xf0\x9f\x92X\xe2\x82", "�X�", .decode);
    try expectEverySplit("utf8", "\xed\xa0\x80\xc0\x80", "�����", .decode);
    try expectEverySplit("utf16le", "\x3d\xd8X\x00\x3d\xd8\x00", "�X�", .decode);
}

test "Big5-HKSCS encoder emits fallback at end and replays unrelated characters" {
    var buffer: [32]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var enc = try iconv.getEncoder("big5hkscs", .{});
    try enc.write("Ê", &out);
    try testing.expectEqual(0, out.end);
    try enc.write("Xê", &out);
    try testing.expectEqualSlices(u8, "\x88\x66X", out.buffered());
    try enc.end(&out);
    try testing.expectEqualSlices(u8, "\x88\x66X\x88\xa7", out.buffered());
}

test "reader and writer adapters stream across internal buffers and propagate failures" {
    const a = testing.allocator;
    const text = try a.alloc(u8, 8195);
    defer a.free(text);
    @memset(text, 'x');
    @memcpy(text[8191..], "😀");
    var source = std.Io.Reader.fixed(text);
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    try iconv.encodeStream(&source, &out.writer, "gb18030", .{});
    try testing.expectEqualSlices(u8, "\x94\x39\xfc\x36", out.written()[8191..]);
    var encoded = std.Io.Reader.fixed(out.written());
    var decoded = std.Io.Writer.Allocating.init(a);
    defer decoded.deinit();
    try iconv.decodeStream(&encoded, &decoded.writer, "gb18030", .{});
    try testing.expectEqualStrings(text, decoded.written());

    var broken = std.Io.Reader.fixed("\xf0\x9f");
    try testing.expectError(error.InvalidUtf8, iconv.encodeStream(&broken, &out.writer, "gbk", .{}));
    var full = std.Io.Writer.fixed(&.{});
    var input = std.Io.Reader.fixed("x");
    try testing.expectError(error.WriteFailed, iconv.decodeStream(&input, &full, "utf8", .{}));
}
