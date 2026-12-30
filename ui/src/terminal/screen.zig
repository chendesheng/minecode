//! ANSI screen-control sequences shared by the terminal host and its examples.
//!
//! These are the portable escape strings only; raw mode, reading, polling and
//! signal handling stay in the host. `std.Io.Writer` is the boundary so the
//! same helpers work for a terminal, a pipe or a test buffer.

const std = @import("std");

/// Moves the hardware cursor to a one-based terminal position.
pub fn moveCursor(out: *std.Io.Writer, row: usize, col: usize) !void {
    try out.print("\x1b[{d};{d}H", .{ row, col });
}

pub fn hideCursor(out: *std.Io.Writer) !void {
    try out.writeAll("\x1b[?25l");
}

pub fn showCursor(out: *std.Io.Writer) !void {
    try out.writeAll("\x1b[?25h");
}

/// Hardware caret in zero-based cells. Text inputs use a blinking bar.
pub const TextCursor = struct {
    row: usize,
    col: usize,
    shape: CursorShape = .bar,
    blinking: bool = true,

    pub fn show(self: TextCursor, out: *std.Io.Writer) !void {
        try moveCursor(out, self.row + 1, self.col + 1);
        try setCursorStyle(out, self.shape, self.blinking);
        try showCursor(out);
    }
};

/// DECSCUSR cursor shapes supported by terminal emulators (shared with GUI).
pub const CursorShape = @import("../style/style.zig").CursorShape;

/// Selects the hardware cursor shape and whether the terminal blinks it.
/// Uses DECSCUSR (`CSI Ps SP q`); terminals that do not support it keep their
/// configured cursor.
pub fn setCursorStyle(out: *std.Io.Writer, shape: CursorShape, blinking: bool) !void {
    const ps: u8 = switch (shape) {
        .block => if (blinking) 1 else 2,
        .underline => if (blinking) 3 else 4,
        .bar => if (blinking) 5 else 6,
    };
    try out.print("\x1b[{d} q", .{ps});
}

test "screen: DECSCUSR cursor style sequences" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try setCursorStyle(&out.writer, .block, true);
    try setCursorStyle(&out.writer, .block, false);
    try setCursorStyle(&out.writer, .underline, true);
    try setCursorStyle(&out.writer, .underline, false);
    try setCursorStyle(&out.writer, .bar, true);
    try setCursorStyle(&out.writer, .bar, false);
    try std.testing.expectEqualStrings(
        "\x1b[1 q\x1b[2 q\x1b[3 q\x1b[4 q\x1b[5 q\x1b[6 q",
        out.written(),
    );
}
