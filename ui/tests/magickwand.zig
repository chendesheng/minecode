//! Build-time verification that the pinned MagickWand static libraries link
//! and register their coders without host ImageMagick configuration.

const std = @import("std");
const c = @import("magickwand");

test "magickwand: Q8 static build initializes" {
    c.MagickWandGenesis();
    defer c.MagickWandTerminus();

    const wand = c.NewMagickWand() orelse return error.NewMagickWandFailed;
    defer _ = c.DestroyMagickWand(wand);

    try std.testing.expectEqual(@as(c_int, 8), c.MAGICKCORE_QUANTUM_DEPTH);
}
