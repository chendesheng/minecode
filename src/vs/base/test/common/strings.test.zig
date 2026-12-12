// Port of src/vs/base/test/common/strings.test.ts (ANSI removal).
const std = @import("std");
const strings = @import("../../common/strings.zig");

test "removeAnsiEscapeCodes: CSI, OSC and ESC sequences" {
    const a = std.testing.allocator;
    inline for (.{ "\x1b[42 @", "\x1b[?25l", "\x1b[38:2:0:1:2:3m", "\u{9b}0m", "\x1b]0;test\x07", "\u{9d}8;;url\u{9c}", "\x1b]8;;url\x1b\\", "\x1b#8", "\x1b(B", "\x1bM" }) |code| {
        const clean = try strings.removeAnsiEscapeCodes(a, "hello" ++ code ++ "world");
        defer a.free(clean);
        try std.testing.expectEqualStrings("helloworld", clean);
    }
}

test "ANSI decoder: every byte boundary, unicode and unterminated sequences" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var decoder: strings.AnsiDecoder = .{};
    for ("🎛\x1b[32m+東\x1b[0m\n\x1b]8;;link\x1b\\label\u{9d}8;;\x07\xff\x1b]unfinished") |byte|
        try decoder.append(a, &out, &.{byte});
    try decoder.finish(a, &out);
    try std.testing.expectEqualStrings("🎛+東\nlabel�", out.items);
}
