// Reference cases from jschardet 3.1.4 detect().
const std = @import("std");
const chardet = @import("chardet");
const testing = std.testing;
test "detection and filtering" {
    try testing.expectEqualStrings("UTF-8", (try chardet.detect("一般中文", .{})).?.encoding);
    try testing.expectEqualStrings("ascii", (try chardet.detect("ascii", .{})).?.encoding);
    try testing.expectError(error.UnsupportedEncoding, chardet.detect("abc", .{ .detect_encodings = &.{"IBM1125"} }));
}

test "detector names and confidences from pinned reference" {
    const cases = [_]struct { []const u8, []const u8, f64 }{
        .{ "efbbbf41", "UTF-8", 1 },
        .{ "fffe000041000000", "UTF-32LE", 1 },
        .{ "feff0041", "UTF-16BE", 1 },
        .{ "1b2442242224241b2842", "ISO-2022-JP", 0.99 },
        .{ "d6d0cec4b2e2cad4d6d0cec4b2e2cad4", "GB2312", 0.99 },
        .{ "b36fac4fa440a5f7c163c5e9a4a4a4e5aabab4fab8d5a4e5a5f3", "Big5", 0.99 },
        .{ "82b182f182c982bf82cd814193fa967b8cea82cc95b68fcd82c582b78142", "SHIFT_JIS", 1 },
        .{ "a4b3a4f3a4cba4c1a4cfa1a2c6fccbdcb8eca4cecab8becfa4c7a4b9a1a3", "EUC-JP", 1 },
        .{ "bec8b3e7c7cfbcbcbfe420c7d1b1dbc0d4b4cfb4d92e", "EUC-KR", 0.99 },
        .{ "f9ece5ed20f2e5eced20e6e4e520e8f7f1e820e1f2e1f8e9fa", "windows-1255", 0.9527400295120751 },
        .{ "52e973756de920636166e92064e96ae0207675", "windows-1252", 0.95 },
        .{ "f0d2c9d7c5d420cdc9d22c20dcd4cf20d4c5d3d420c4ccd120d0d2cfd7c5d2cbc920d4c5cbd3d4c12e", "KOI8-R", 0.99 },
    };
    for (cases) |case| {
        var buffer: [64]u8 = undefined;
        const bytes = try std.fmt.hexToBytes(&buffer, case[0]);
        const result = (try chardet.detect(bytes, .{})).?;
        try testing.expectEqualStrings(case[1], result.encoding);
        try testing.expectApproxEqAbs(case[2], result.confidence, 1e-12);
    }
}

test "no result, candidate filtering and confidence threshold" {
    try testing.expect(try chardet.detect("", .{}) == null);
    try testing.expect(try chardet.detect("ascii", .{ .detect_encodings = &.{"UTF-8"} }) == null);
    try testing.expect(try chardet.detect("😀", .{ .minimum_threshold = 1 }) == null);
    const cp950 = "\xa4\x40\xaf\xeb\xa4\xa4\xa4\xe5\n";
    try testing.expect(try chardet.detect(cp950, .{ .detect_encodings = &.{"Big5"} }) == null);
    const win = (try chardet.detect(cp950, .{ .detect_encodings = &.{"windows-1250"} })).?;
    try testing.expectEqualStrings("windows-1250", win.encoding);
    try testing.expectApproxEqAbs(0.825, win.confidence, 1e-12);
}
