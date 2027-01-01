// Port of the BOM/decode/encode subset of
// `src/vs/workbench/services/textfile/test/node/encoding/encoding.test.ts`.
//
// Includes the picker encodings, BOM detection and the GBK boundary case.
// The native stream uses std.Io readers and writers.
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
    const selected = try encoding.toDecodeStream(testing.allocator, &source, &out.writer, ReadEncoding{ .preferred = .gbk });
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
    const selected = try encoding.toDecodeStream(testing.allocator, &source, &out, ReadEncoding{ .configured = .gb18030 });
    try testing.expectEqual(encoding.Encoding.gb18030, selected);
    try testing.expectEqualStrings("😀", out.buffered()[511..]);
}

test "encoding: toDecodeStream flushes incomplete emoji like TextDecoder" {
    const emojis = "🖥️💻💾";
    var source = std.Io.Reader.fixed(emojis[0 .. emojis.len - 1]);
    var output: [32]u8 = undefined;
    var out = std.Io.Writer.fixed(&output);
    _ = try encoding.toDecodeStream(testing.allocator, &source, &out, ReadEncoding{});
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

fn checkGuess(bytes: []const u8, names: []const []const u8, expected: ?encoding.Encoding) !void {
    var candidates: encoding.Candidates = .{};
    for (names) |name| candidates.insert(encoding.guessableEncoding(name) orelse continue);
    const result = try encoding.detectEncodingFromBuffer(testing.allocator, bytes, true, candidates);
    try testing.expect(!result.seems_binary);
    try testing.expectEqual(expected, result.encoding);
}

test "encoding: autoGuessEncoding against VS Code samples" {
    const cases = [_]struct { []const u8, ?encoding.Encoding }{
        .{ "some_file.css", .utf8 },
        .{ "some_ansi.css", null },
        .{ "some.shiftjis.txt", .shiftjis },
        .{ "some.cp1252.txt", .windows1252 },
        .{ "some.shiftjis.1.txt", .shiftjis },
    };
    for (cases, 0..) |case, i| {
        const path = try std.fmt.allocPrint(testing.allocator, "vscode/src/vs/workbench/services/textfile/test/node/encoding/fixtures/{s}", .{case[0]});
        defer testing.allocator.free(path);
        var buffer: [4096]u8 = undefined;
        const bytes = try std.Io.Dir.cwd().readFile(testing.io, path, &buffer);
        try checkGuess(bytes, if (i == cases.len - 1) &.{ "utf8", "shiftjis", "eucjp" } else &.{}, case[1]);
    }
}

test "encoding: candidate fallback requires a unique lossless legacy codec" {
    const bytes = "\xa4\x40\xaf\xeb\xa4\xa4\xa4\xe5\n";
    const big5 = &[_][]const u8{"cp950"};
    try checkGuess(bytes, big5, .cp950);
    try checkGuess(bytes, &.{ "utf8", "cp950" }, .cp950);
    try checkGuess(bytes, &.{ "utf-8", "CP950" }, .cp950);
    try checkGuess(bytes, &.{ "cp950", "cp950" }, .cp950);
    try checkGuess(bytes, &.{ "shiftjis", "cp950", "eucjp" }, .cp950);
    var long: [5200]u8 = @splat('a');
    @memcpy(long[0..bytes.len], bytes);
    try checkGuess(&long, big5, .cp950);
    for ([_][]const u8{ "一般中文\n", "echo hello world\n", "", "\xe4\xb8", "\xff\xff", bytes[0..7] }) |input| {
        try checkGuess(input, big5, null);
    }
    try checkGuess("\xa4\xa4", &.{ "cp950", "eucjp" }, null);
    try checkGuess(bytes, &.{}, .windows1252);
    try checkGuess(bytes, &.{"unsupported"}, .windows1252);
    try checkGuess(bytes, &.{"cp1125"}, null);
    try checkGuess("\xef\xbb\xbfA", big5, .utf8_with_bom);
    const disabled = try encoding.detectEncodingFromBuffer(testing.allocator, bytes, false, .init(.{ .cp950 = true }));
    try testing.expectEqual(@as(?encoding.Encoding, null), disabled.encoding);
}

test "encoding: UTF-16 and binary checks precede automatic guessing" {
    try checkGuess("A\x00B\x00", &.{}, .utf16le_with_bom);
    try checkGuess("\x00A\x00B", &.{}, .utf16be_with_bom);
    const result = try encoding.detectEncodingFromBuffer(testing.allocator, "abc\x00\xff", true, .{});
    try testing.expect(result.seems_binary);
    try testing.expect(result.encoding == null);
}

test "encoding: auto guess uses the longer stream prefix and preserves explicit choices" {
    var bytes: [4097]u8 = @splat(' ');
    const sample = "\xd6\xd0\xce\xc4\xb2\xe2\xca\xd4";
    @memcpy(bytes[4081..], sample ++ sample);
    var source = std.Io.Reader.fixed(&bytes);
    var output: [4200]u8 = undefined;
    var out = std.Io.Writer.fixed(&output);
    var options: ReadEncoding = .{ .auto_guess = true, .configured = .windows1252 };
    try testing.expectEqual(encoding.Encoding.gb2312, try encoding.toDecodeStream(testing.allocator, &source, &out, options));
    try testing.expectEqualStrings("中文测试中文测试", out.buffered()[4081..]);
    options.preferred = .gb18030;
    try testing.expectEqual(encoding.Encoding.gb18030, try options.select(testing.allocator, &bytes));
}
