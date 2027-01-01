// Port of the BOM/decode/encode subset of
// `src/vs/workbench/services/textfile/test/node/encoding/encoding.test.ts`.
//
// Includes the picker encodings, BOM detection and the GBK boundary case.
// The native stream uses std.Io readers and writers. Heuristic guessing is omitted.
const std = @import("std");
const testing = std.testing;
const encoding = @import("../../../common/encoding.zig");
const ReadEncoding = @import("../../../common/textFileService.zig").ReadEncoding;

fn utf16Bytes(allocator: std.mem.Allocator, text: []const u8, endian: std.builtin.Endian, bom: bool) ![]u8 {
    var units: std.ArrayList(u16) = .empty;
    defer units.deinit(allocator);
    if (bom) try units.append(allocator, 0xFEFF);
    for (text) |byte| try units.append(allocator, byte);
    const result = try allocator.alloc(u8, units.items.len * 2);
    for (units.items, 0..) |unit, index| {
        std.mem.writeInt(u16, result[index * 2 ..][0..2], unit, endian);
    }
    return result;
}

test "encoding: detectBOM UTF-8, UTF-16 LE and UTF-16 BE" {
    const utf8 = "\xEF\xBB\xBFHello";
    const result = encoding.detectBOM(utf8).?;
    try testing.expectEqual(encoding.Encoding.utf8_with_bom, result.encoding);
    try testing.expectEqual(@as(usize, 3), result.length);

    const le = try utf16Bytes(testing.allocator, "Hello", .little, true);
    defer testing.allocator.free(le);
    const le_result = encoding.detectBOM(le).?;
    try testing.expectEqual(encoding.Encoding.utf16le_with_bom, le_result.encoding);
    try testing.expectEqual(@as(usize, 2), le_result.length);

    const be = try utf16Bytes(testing.allocator, "Hello", .big, true);
    defer testing.allocator.free(be);
    const be_result = encoding.detectBOM(be).?;
    try testing.expectEqual(encoding.Encoding.utf16be_with_bom, be_result.encoding);
    try testing.expectEqual(@as(usize, 2), be_result.length);

    try testing.expect(encoding.detectBOM("Hello") == null);
    try testing.expect(encoding.detectBOM("") == null);
}

test "encoding: decode strips BOMs and handles UTF-16" {
    const utf8 = "\xEF\xBB\xBFHello";
    const decoded_utf8 = try encoding.decode(testing.allocator, utf8, .utf8_with_bom);
    defer testing.allocator.free(decoded_utf8);
    try testing.expectEqualStrings("Hello", decoded_utf8);

    const le = try utf16Bytes(testing.allocator, "Hello", .little, true);
    defer testing.allocator.free(le);
    const decoded_le = try encoding.decode(testing.allocator, le, .utf16le_with_bom);
    defer testing.allocator.free(decoded_le);
    try testing.expectEqualStrings("Hello", decoded_le);

    const be = try utf16Bytes(testing.allocator, "Hello", .big, true);
    defer testing.allocator.free(be);
    const decoded_be = try encoding.decode(testing.allocator, be, .utf16be_with_bom);
    defer testing.allocator.free(decoded_be);
    try testing.expectEqualStrings("Hello", decoded_be);
}

test "encoding: encode/decode round-trips UTF encodings with and without BOM" {
    const encodings = [_]encoding.Encoding{
        .utf8,
        .utf8_with_bom,
        .utf16le,
        .utf16be,
        .utf16le_with_bom,
        .utf16be_with_bom,
    };
    for (encodings) |value| {
        const encoded = try encoding.encode(testing.allocator, "Hello \u{1F600}", value);
        defer testing.allocator.free(encoded);
        const decoded = try encoding.decode(testing.allocator, encoded, value);
        defer testing.allocator.free(decoded);
        try testing.expectEqualStrings("Hello \u{1F600}", decoded);
        try testing.expectEqual(encoding.hasBOM(value), encoding.detectBOM(encoded) != null);
        if (encoding.detectBOM(encoded)) |bom| {
            try testing.expectEqual(encoding.isUTF16(value), bom.length == 2);
        }
    }
}

test "encoding: GB18030 matches iconv-lite for two-byte, four-byte and malformed input" {
    const raw = "X\xd0\xf2\xc4\xbb\r\n\x81\x30\x81\x30\xa2\xe3\x94\x39\xfc\x36\xe3\x32\x9a\x35";
    const text = "X序幕\r\n\u{80}€😀\u{10ffff}";
    const decoded = try encoding.decode(testing.allocator, raw, .gb18030);
    defer testing.allocator.free(decoded);
    try testing.expectEqualStrings(text, decoded);
    const encoded = try encoding.encode(testing.allocator, text, .gb18030);
    defer testing.allocator.free(encoded);
    try testing.expectEqualStrings(raw, encoded);
    const malformed = try encoding.decode(testing.allocator, "\xff\x81 \x81\x30\x81", .gb18030);
    defer testing.allocator.free(malformed);
    try testing.expectEqualStrings("�� �0�", malformed);
    const gbk = try encoding.encode(testing.allocator, "序幕€😀", .gbk);
    defer testing.allocator.free(gbk);
    try testing.expectEqualStrings("\xd0\xf2\xc4\xbb\x80?", gbk);
}

test "encoding: GBK with a two-byte character at the 64 KiB boundary (#101856)" {
    const raw = try testing.allocator.alloc(u8, 65538);
    defer testing.allocator.free(raw);
    @memset(raw, 'a');
    @memcpy(raw[65535..65537], "\xd0\xf2");
    var source = std.Io.Reader.fixed(raw);
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    const selected = try encoding.toDecodeStream(&source, &out.writer, ReadEncoding{ .preferred = .gbk });
    try testing.expectEqual(encoding.Encoding.gbk, selected);
    const text = out.written();
    try testing.expectEqual(@as(usize, 65537), try std.unicode.utf8CountCodepoints(text));
    try testing.expectEqualStrings("序a", text[65535..]);
}

test "encoding: every VS Code picker entry can read and write ASCII" {
    try testing.expectEqual(49, encoding.supported_encodings.len);
    for (encoding.supported_encodings) |entry| {
        try testing.expectEqual(entry.encoding, encoding.Encoding.fromId(entry.id).?);
        const encoded = try encoding.encode(testing.allocator, "abc\r\n", entry.encoding);
        defer testing.allocator.free(encoded);
        const decoded = try encoding.decode(testing.allocator, encoded, entry.encoding);
        defer testing.allocator.free(decoded);
        try testing.expectEqualStrings("abc\r\n", decoded);
    }
}

test "encoding: toDecodeStream keeps partial GB18030 bytes at the detection boundary" {
    var bytes: [515]u8 = @splat('a');
    @memcpy(bytes[511..], "\x94\x39\xfc\x36");
    var source = std.Io.Reader.fixed(&bytes);
    var output: [515]u8 = undefined;
    var out = std.Io.Writer.fixed(&output);
    const selected = try encoding.toDecodeStream(&source, &out, ReadEncoding{ .configured = .gb18030 });
    try testing.expectEqual(encoding.Encoding.gb18030, selected);
    try testing.expectEqualStrings("😀", out.buffered()[511..]);
}

test "encoding: toDecodeStream flushes incomplete emoji like TextDecoder" {
    const emojis = "🖥️💻💾";
    var source = std.Io.Reader.fixed(emojis[0 .. emojis.len - 1]);
    var output: [32]u8 = undefined;
    var out = std.Io.Writer.fixed(&output);
    _ = try encoding.toDecodeStream(&source, &out, ReadEncoding{});
    try testing.expectEqualStrings("🖥️💻�", out.buffered());
}

test "encoding: toEncodeReadable writes the requested BOM on an empty snapshot" {
    for ([_]encoding.Encoding{ .utf8_with_bom, .utf16le_with_bom, .utf16be_with_bom }) |value| {
        var source = std.Io.Reader.fixed("");
        var output: [3]u8 = undefined;
        var out = std.Io.Writer.fixed(&output);
        try encoding.toEncodeReadable(&source, &out, value);
        const bom = encoding.detectBOM(out.buffered()).?;
        try testing.expectEqual(value, bom.encoding);
        try testing.expectEqual(out.end, bom.length);
    }
}
