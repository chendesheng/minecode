//! Built-in activity indicator frames for the `<spinner>` special element.
//!
//! Terminals cannot rotate a glyph in place, so the activity indicator swaps
//! between single-cell glyph frames. The window owns the timer; this module
//! only defines the variants and their frame tables.

const std = @import("std");

pub const SpinnerVariant = enum {
    braille,
    circle,
};

/// One shared cadence for both variants. Callers never schedule this
/// themselves; `Window.tickAnimations` advances frames from a host wakeup.
pub const frame_interval_ms: u64 = 100;

const braille_frames = [_][]const u8{
    "⠋",
    "⠙",
    "⠹",
    "⠸",
    "⠼",
    "⠴",
    "⠦",
    "⠧",
    "⠇",
    "⠏",
};

const circle_frames = [_][]const u8{
    "◐",
    "◓",
    "◑",
    "◒",
};

pub fn frames(variant: SpinnerVariant) []const []const u8 {
    return switch (variant) {
        .braille => &braille_frames,
        .circle => &circle_frames,
    };
}

pub fn frameCount(variant: SpinnerVariant) usize {
    return frames(variant).len;
}

pub fn frameGlyph(variant: SpinnerVariant, index: usize) []const u8 {
    const table = frames(variant);
    return table[index % table.len];
}

pub const State = struct {
    animate: bool = false,
    variant: SpinnerVariant = .braille,
    frame: usize = 0,
};

test "spinner frames wrap by variant" {
    try std.testing.expectEqualStrings("⠋", frameGlyph(.braille, 0));
    try std.testing.expectEqualStrings("⠋", frameGlyph(.braille, 10));
    try std.testing.expectEqualStrings("◐", frameGlyph(.circle, 0));
    try std.testing.expectEqualStrings("◐", frameGlyph(.circle, 4));
    try std.testing.expectEqual(@as(usize, 10), frameCount(.braille));
    try std.testing.expectEqual(@as(usize, 4), frameCount(.circle));
}
