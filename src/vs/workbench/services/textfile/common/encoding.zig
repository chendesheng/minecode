// Port of src/vs/workbench/services/textfile/common/encoding.ts.
// The worker uses std.Io readers and writers for the native equivalent of
// VS Code's stream events. Heuristic guessing via jschardet is not ported.
const iconv = @import("iconv_lite");
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Encoding = enum {
    utf8,
    utf8_with_bom,
    utf16le,
    utf16be,
    utf16le_with_bom,
    utf16be_with_bom,
    windows1252,
    iso88591,
    iso88593,
    iso885915,
    macroman,
    cp437,
    windows1256,
    iso88596,
    windows1257,
    iso88594,
    iso885914,
    windows1250,
    iso88592,
    cp852,
    windows1251,
    cp866,
    cp1125,
    iso88595,
    koi8r,
    koi8u,
    iso885913,
    windows1253,
    iso88597,
    windows1255,
    iso88598,
    iso885910,
    iso885916,
    windows1254,
    iso88599,
    cp857,
    windows1258,
    gbk,
    gb18030,
    cp950,
    big5hkscs,
    shiftjis,
    eucjp,
    euckr,
    windows874,
    iso885911,
    koi8ru,
    koi8t,
    gb2312,
    cp865,
    cp850,

    pub fn fromId(id: []const u8) ?Encoding {
        for (supported_encodings) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.id, id)) return entry.encoding;
        }
        return null;
    }

    pub fn info(self: Encoding) EncodingInfo {
        for (supported_encodings) |entry| {
            if (entry.encoding == self or (isUTF16(self) and baseEncoding(entry.encoding) == self)) return entry;
        }
        unreachable;
    }
};

pub const EncodingInfo = struct {
    encoding: Encoding,
    id: []const u8,
    label: []const u8,
    short: []const u8,
    encode_only: bool = false,
};

/// SUPPORTED_ENCODINGS, in upstream picker order.
/// UTF-16 writes include a BOM. Internal names preserve the BOM distinction.
pub const supported_encodings = [_]EncodingInfo{
    .{ .encoding = .utf8, .id = "utf8", .label = "UTF-8", .short = "UTF-8" },
    .{ .encoding = .utf8_with_bom, .id = "utf8bom", .label = "UTF-8 with BOM", .short = "UTF-8 with BOM", .encode_only = true },
    .{ .encoding = .utf16le_with_bom, .id = "utf16le", .label = "UTF-16 LE", .short = "UTF-16 LE" },
    .{ .encoding = .utf16be_with_bom, .id = "utf16be", .label = "UTF-16 BE", .short = "UTF-16 BE" },
    .{ .encoding = .windows1252, .id = "windows1252", .label = "Western (Windows 1252)", .short = "Windows 1252" },
    .{ .encoding = .iso88591, .id = "iso88591", .label = "Western (ISO 8859-1)", .short = "ISO 8859-1" },
    .{ .encoding = .iso88593, .id = "iso88593", .label = "Western (ISO 8859-3)", .short = "ISO 8859-3" },
    .{ .encoding = .iso885915, .id = "iso885915", .label = "Western (ISO 8859-15)", .short = "ISO 8859-15" },
    .{ .encoding = .macroman, .id = "macroman", .label = "Western (Mac Roman)", .short = "Mac Roman" },
    .{ .encoding = .cp437, .id = "cp437", .label = "DOS (CP 437)", .short = "CP437" },
    .{ .encoding = .windows1256, .id = "windows1256", .label = "Arabic (Windows 1256)", .short = "Windows 1256" },
    .{ .encoding = .iso88596, .id = "iso88596", .label = "Arabic (ISO 8859-6)", .short = "ISO 8859-6" },
    .{ .encoding = .windows1257, .id = "windows1257", .label = "Baltic (Windows 1257)", .short = "Windows 1257" },
    .{ .encoding = .iso88594, .id = "iso88594", .label = "Baltic (ISO 8859-4)", .short = "ISO 8859-4" },
    .{ .encoding = .iso885914, .id = "iso885914", .label = "Celtic (ISO 8859-14)", .short = "ISO 8859-14" },
    .{ .encoding = .windows1250, .id = "windows1250", .label = "Central European (Windows 1250)", .short = "Windows 1250" },
    .{ .encoding = .iso88592, .id = "iso88592", .label = "Central European (ISO 8859-2)", .short = "ISO 8859-2" },
    .{ .encoding = .cp852, .id = "cp852", .label = "Central European (CP 852)", .short = "CP 852" },
    .{ .encoding = .windows1251, .id = "windows1251", .label = "Cyrillic (Windows 1251)", .short = "Windows 1251" },
    .{ .encoding = .cp866, .id = "cp866", .label = "Cyrillic (CP 866)", .short = "CP 866" },
    .{ .encoding = .cp1125, .id = "cp1125", .label = "Cyrillic (CP 1125)", .short = "CP 1125" },
    .{ .encoding = .iso88595, .id = "iso88595", .label = "Cyrillic (ISO 8859-5)", .short = "ISO 8859-5" },
    .{ .encoding = .koi8r, .id = "koi8r", .label = "Cyrillic (KOI8-R)", .short = "KOI8-R" },
    .{ .encoding = .koi8u, .id = "koi8u", .label = "Cyrillic (KOI8-U)", .short = "KOI8-U" },
    .{ .encoding = .iso885913, .id = "iso885913", .label = "Estonian (ISO 8859-13)", .short = "ISO 8859-13" },
    .{ .encoding = .windows1253, .id = "windows1253", .label = "Greek (Windows 1253)", .short = "Windows 1253" },
    .{ .encoding = .iso88597, .id = "iso88597", .label = "Greek (ISO 8859-7)", .short = "ISO 8859-7" },
    .{ .encoding = .windows1255, .id = "windows1255", .label = "Hebrew (Windows 1255)", .short = "Windows 1255" },
    .{ .encoding = .iso88598, .id = "iso88598", .label = "Hebrew (ISO 8859-8)", .short = "ISO 8859-8" },
    .{ .encoding = .iso885910, .id = "iso885910", .label = "Nordic (ISO 8859-10)", .short = "ISO 8859-10" },
    .{ .encoding = .iso885916, .id = "iso885916", .label = "Romanian (ISO 8859-16)", .short = "ISO 8859-16" },
    .{ .encoding = .windows1254, .id = "windows1254", .label = "Turkish (Windows 1254)", .short = "Windows 1254" },
    .{ .encoding = .iso88599, .id = "iso88599", .label = "Turkish (ISO 8859-9)", .short = "ISO 8859-9" },
    .{ .encoding = .cp857, .id = "cp857", .label = "Turkish (CP 857)", .short = "CP 857" },
    .{ .encoding = .windows1258, .id = "windows1258", .label = "Vietnamese (Windows 1258)", .short = "Windows 1258" },
    .{ .encoding = .gbk, .id = "gbk", .label = "Simplified Chinese (GBK)", .short = "GBK" },
    .{ .encoding = .gb18030, .id = "gb18030", .label = "Simplified Chinese (GB18030)", .short = "GB18030" },
    .{ .encoding = .cp950, .id = "cp950", .label = "Traditional Chinese (Big5)", .short = "Big5" },
    .{ .encoding = .big5hkscs, .id = "big5hkscs", .label = "Traditional Chinese (Big5-HKSCS)", .short = "Big5-HKSCS" },
    .{ .encoding = .shiftjis, .id = "shiftjis", .label = "Japanese (Shift JIS)", .short = "Shift JIS" },
    .{ .encoding = .eucjp, .id = "eucjp", .label = "Japanese (EUC-JP)", .short = "EUC-JP" },
    .{ .encoding = .euckr, .id = "euckr", .label = "Korean (EUC-KR)", .short = "EUC-KR" },
    .{ .encoding = .windows874, .id = "windows874", .label = "Thai (Windows 874)", .short = "Windows 874" },
    .{ .encoding = .iso885911, .id = "iso885911", .label = "Latin/Thai (ISO 8859-11)", .short = "ISO 8859-11" },
    .{ .encoding = .koi8ru, .id = "koi8ru", .label = "Cyrillic (KOI8-RU)", .short = "KOI8-RU" },
    .{ .encoding = .koi8t, .id = "koi8t", .label = "Tajik (KOI8-T)", .short = "KOI8-T" },
    .{ .encoding = .gb2312, .id = "gb2312", .label = "Simplified Chinese (GB 2312)", .short = "GB 2312" },
    .{ .encoding = .cp865, .id = "cp865", .label = "Nordic DOS (CP 865)", .short = "CP 865" },
    .{ .encoding = .cp850, .id = "cp850", .label = "Western European DOS (CP 850)", .short = "CP 850" },
};

pub const BomInfo = struct {
    encoding: Encoding,
    /// Number of bytes occupied by the BOM.
    length: usize,
};

pub const UTF8_BOM = [_]u8{ 0xEF, 0xBB, 0xBF };
pub const UTF16LE_BOM = [_]u8{ 0xFF, 0xFE };
pub const UTF16BE_BOM = [_]u8{ 0xFE, 0xFF };

/// Detects a byte-order mark at the start of `bytes`.
pub fn detectBOM(bytes: []const u8) ?BomInfo {
    if (bytes.len >= 3 and std.mem.eql(u8, bytes[0..3], &UTF8_BOM)) {
        return .{ .encoding = .utf8_with_bom, .length = 3 };
    }
    if (bytes.len >= 2 and std.mem.eql(u8, bytes[0..2], &UTF16LE_BOM)) {
        return .{ .encoding = .utf16le_with_bom, .length = 2 };
    }
    if (bytes.len >= 2 and std.mem.eql(u8, bytes[0..2], &UTF16BE_BOM)) {
        return .{ .encoding = .utf16be_with_bom, .length = 2 };
    }
    return null;
}

pub fn isUTF16(encoding: Encoding) bool {
    return switch (encoding) {
        .utf16le, .utf16be, .utf16le_with_bom, .utf16be_with_bom => true,
        else => false,
    };
}

pub fn hasBOM(encoding: Encoding) bool {
    return switch (encoding) {
        .utf8_with_bom, .utf16le_with_bom, .utf16be_with_bom => true,
        else => false,
    };
}

fn baseEncoding(encoding: Encoding) Encoding {
    return switch (encoding) {
        .utf8_with_bom => .utf8,
        .utf16le_with_bom => .utf16le,
        .utf16be_with_bom => .utf16be,
        else => encoding,
    };
}

pub const DecodedText = struct { text: []u8, encoding: Encoding };

/// The native text-file boundary for reads that require text. A NUL outside
/// UTF-16 identifies binary data. Both disk and registered virtual
/// providers use the same decoding policy.
pub fn decodeText(allocator: Allocator, bytes: []const u8) !?DecodedText {
    const detected = if (detectBOM(bytes)) |bom| bom.encoding else Encoding.utf8;
    return decodeTextWithEncoding(allocator, bytes, detected);
}

pub fn decodeTextWithEncoding(allocator: Allocator, bytes: []const u8, detected: Encoding) !?DecodedText {
    if (!isUTF16(detected) and std.mem.indexOfScalar(u8, bytes, 0) != null) return null;
    return .{ .text = try decode(allocator, bytes, detected), .encoding = detected };
}

/// Same contract as `decodeText`, taking ownership of `bytes` (allocated with
/// `allocator`). Reuses `bytes` in place without copying when it is already
/// valid UTF-8 without a BOM; otherwise frees `bytes` and returns a freshly
/// allocated decoded buffer (or `null` for binary data).
pub fn decodeTextOwned(allocator: Allocator, bytes: []u8) !?DecodedText {
    const detected = if (detectBOM(bytes)) |bom| bom.encoding else Encoding.utf8;
    if (!isUTF16(detected) and std.mem.indexOfScalar(u8, bytes, 0) != null) {
        allocator.free(bytes);
        return null;
    }
    if (detected == .utf8 and std.unicode.utf8ValidateSlice(bytes)) {
        return .{ .text = bytes, .encoding = .utf8 };
    }
    defer allocator.free(bytes);
    return .{ .text = try decode(allocator, bytes, detected), .encoding = detected };
}

fn toNodeEncoding(encoding: Encoding) []const u8 {
    return if (encoding == .utf8_with_bom) "utf8" else encoding.info().id;
}

/// As in toDecodeStream, collect the detection prefix, apply the caller's
/// encoding policy, then feed the prefix and remaining chunks to one decoder.
/// The caller supplies ReadEncoding.select as the overwriteEncoding hook.
pub fn toDecodeStream(reader: *std.Io.Reader, out: *std.Io.Writer, options: anytype) !Encoding {
    const no_encoding_guess_min_bytes = 512;
    var prefix: [no_encoding_guess_min_bytes]u8 = undefined;
    const n = try reader.readSliceShort(&prefix);
    const encoding = options.select(prefix[0..n]);
    var decoder = try iconv.getDecoder(toNodeEncoding(encoding), .{});
    try decoder.write(prefix[0..n], out);
    try decoder.stream(reader, out);
    return encoding;
}

/// Port of toEncodeReadable. An empty snapshot still writes its requested
/// BOM. UTF-8 snapshots without a BOM already contain the desired bytes.
pub fn toEncodeReadable(reader: *std.Io.Reader, out: *std.Io.Writer, encoding: Encoding) !void {
    if (encoding == .utf8) {
        _ = try reader.streamRemaining(out);
        return;
    }
    var encoder = try iconv.getEncoder(toNodeEncoding(encoding), .{ .add_bom = hasBOM(encoding) });
    if (hasBOM(encoding)) try encoder.write("", out);
    try encoder.stream(reader, out);
}

pub fn decode(allocator: Allocator, bytes: []const u8, encoding: Encoding) ![]u8 {
    return iconv.decode(allocator, bytes, toNodeEncoding(encoding));
}

pub fn encode(allocator: Allocator, text: []const u8, encoding: Encoding) ![]u8 {
    return iconv.encodeWithBOM(allocator, text, toNodeEncoding(encoding), hasBOM(encoding));
}

test "encoding: invalid UTF-8 is decoded with replacement characters" {
    const allocator = std.testing.allocator;
    const decoded = try decode(allocator, &.{ 'a', 0x89, 0xFF, 'b' }, .utf8);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("a\u{FFFD}\u{FFFD}b", decoded);

    const valid = try decode(allocator, "caf\u{00E9}", .utf8);
    defer allocator.free(valid);
    try std.testing.expectEqualStrings("caf\u{00E9}", valid);
}

test "encoding: decodeTextOwned reuses valid UTF-8 buffer without copying" {
    const allocator = std.testing.allocator;

    const raw = try allocator.dupe(u8, "hello caf\u{00E9}\n");
    const raw_ptr = raw.ptr;
    const decoded = (try decodeTextOwned(allocator, raw)).?;
    defer allocator.free(decoded.text);
    try std.testing.expectEqual(Encoding.utf8, decoded.encoding);
    try std.testing.expectEqual(raw_ptr, decoded.text.ptr);
    try std.testing.expectEqualStrings("hello caf\u{00E9}\n", decoded.text);

    const bom_raw = try allocator.dupe(u8, "\xEF\xBB\xBFhello");
    const bom_decoded = (try decodeTextOwned(allocator, bom_raw)).?;
    defer allocator.free(bom_decoded.text);
    try std.testing.expectEqual(Encoding.utf8_with_bom, bom_decoded.encoding);
    try std.testing.expectEqualStrings("hello", bom_decoded.text);

    const bin_raw = try allocator.dupe(u8, "ab\x00cd");
    try std.testing.expect((try decodeTextOwned(allocator, bin_raw)) == null);
}
