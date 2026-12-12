// Port of `vscode-json-languageservice/src/utils/colors.ts`.

const types = @import("../jsonLanguageTypes.zig");
const Color = types.Color;

pub fn hexDigit(ch: u8) u32 {
    if (ch < '0') return 0;
    if (ch <= '9') return ch - '0';
    var c = ch;
    if (c < 'a') c +%= ('a' - 'A');
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    return 0;
}

pub fn colorFromHex(text: []const u8) ?Color {
    if (text.len == 0 or text[0] != '#') return null;
    return switch (text.len) {
        4 => .{
            .red = @as(f64, @floatFromInt(hexDigit(text[1]) * 0x11)) / 255.0,
            .green = @as(f64, @floatFromInt(hexDigit(text[2]) * 0x11)) / 255.0,
            .blue = @as(f64, @floatFromInt(hexDigit(text[3]) * 0x11)) / 255.0,
            .alpha = 1.0,
        },
        5 => .{
            .red = @as(f64, @floatFromInt(hexDigit(text[1]) * 0x11)) / 255.0,
            .green = @as(f64, @floatFromInt(hexDigit(text[2]) * 0x11)) / 255.0,
            .blue = @as(f64, @floatFromInt(hexDigit(text[3]) * 0x11)) / 255.0,
            .alpha = @as(f64, @floatFromInt(hexDigit(text[4]) * 0x11)) / 255.0,
        },
        7 => .{
            .red = @as(f64, @floatFromInt(hexDigit(text[1]) * 0x10 + hexDigit(text[2]))) / 255.0,
            .green = @as(f64, @floatFromInt(hexDigit(text[3]) * 0x10 + hexDigit(text[4]))) / 255.0,
            .blue = @as(f64, @floatFromInt(hexDigit(text[5]) * 0x10 + hexDigit(text[6]))) / 255.0,
            .alpha = 1.0,
        },
        9 => .{
            .red = @as(f64, @floatFromInt(hexDigit(text[1]) * 0x10 + hexDigit(text[2]))) / 255.0,
            .green = @as(f64, @floatFromInt(hexDigit(text[3]) * 0x10 + hexDigit(text[4]))) / 255.0,
            .blue = @as(f64, @floatFromInt(hexDigit(text[5]) * 0x10 + hexDigit(text[6]))) / 255.0,
            .alpha = @as(f64, @floatFromInt(hexDigit(text[7]) * 0x10 + hexDigit(text[8]))) / 255.0,
        },
        else => null,
    };
}

pub fn colorFrom256RGB(red: f64, green: f64, blue: f64, alpha: f64) Color {
    return .{
        .red = red / 255.0,
        .green = green / 255.0,
        .blue = blue / 255.0,
        .alpha = alpha,
    };
}
