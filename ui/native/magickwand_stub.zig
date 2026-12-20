//! MagickWand-free stub for `zig build -Dmagickwand=false`.
//!
//! The terminal image path still compiles, but only PNG pass-through works;
//! all other formats report `UnsupportedFormat` before any symbol is called.
//! `image/decode.zig` checks `minecode_stub` at comptime and never reaches the
//! functions below, which exist so the decoder's C calls type-check.
const std = @import("std");

pub const minecode_stub = true;
pub const image_magick_version = "stub";

pub const MagickWand = opaque {};
pub const MagickSizeType = u64;
pub const ExceptionType = c_int;
pub const ResourceType = c_int;
pub const StorageType = c_int;

pub const MagickFalse: c_int = 0;
pub const MagickTrue: c_int = 1;
pub const UndefinedException: ExceptionType = 0;
pub const ResourceLimitError: ExceptionType = 400;
pub const ResourceLimitFatalError: ExceptionType = 405;
pub const CacheError: ExceptionType = 450;
pub const CacheFatalError: ExceptionType = 455;
pub const UndefinedResource: ResourceType = 0;
pub const AreaResource: ResourceType = 3;
pub const DiskResource: ResourceType = 4;
pub const MapResource: ResourceType = 5;
pub const MemoryResource: ResourceType = 6;
pub const WidthResource: ResourceType = 10;
pub const HeightResource: ResourceType = 11;
pub const CharPixel: StorageType = 1;

pub const MAGICKCORE_QUANTUM_DEPTH: c_int = 8;

pub fn MagickWandGenesis() void {}
pub fn MagickWandTerminus() void {}
pub fn MagickSetResourceLimit(_: ResourceType, _: MagickSizeType) c_int {
    return MagickFalse;
}
pub fn MagickGetException(_: *MagickWand, severity: *ExceptionType) [*c]u8 {
    severity.* = UndefinedException;
    return null;
}
pub fn MagickRelinquishMemory(_: ?*anyopaque) ?*anyopaque {
    return null;
}
pub fn NewMagickWand() ?*MagickWand {
    return null;
}
pub fn DestroyMagickWand(_: *MagickWand) c_int {
    return MagickFalse;
}
pub fn MinecodeMagickSetFirstFrame(_: *MagickWand) void {}
pub fn MagickCoalesceImages(_: *MagickWand) ?*MagickWand {
    return null;
}
pub fn MagickSetFormat(_: *MagickWand, _: [*c]const u8) c_int {
    return MagickFalse;
}
pub fn MagickReadImageBlob(_: *MagickWand, _: [*c]const u8, _: usize) c_int {
    return MagickFalse;
}
pub fn MagickSetFirstIterator(_: *MagickWand) void {}
pub fn MagickSetIteratorIndex(_: *MagickWand, _: isize) c_int {
    return MagickFalse;
}
pub fn MagickGetNumberImages(_: *MagickWand) usize {
    return 0;
}
pub fn MagickGetImageWidth(_: *MagickWand) usize {
    return 0;
}
pub fn MagickGetImageHeight(_: *MagickWand) usize {
    return 0;
}
pub fn MagickGetImageDelay(_: *MagickWand) usize {
    return 0;
}
pub fn MagickGetImageTicksPerSecond(_: *MagickWand) usize {
    return 0;
}
pub fn MagickGetImageIterations(_: *MagickWand) usize {
    return 0;
}
pub fn MagickSetImageFormat(_: *MagickWand, _: [*c]const u8) c_int {
    return MagickFalse;
}
pub fn MagickGetImageBlob(_: *MagickWand, length: *usize) ?[*]u8 {
    length.* = 0;
    return null;
}
pub fn MagickExportImagePixels(_: *MagickWand, _: isize, _: isize, _: usize, _: usize, _: [*c]const u8, _: StorageType, _: [*]u8) c_int {
    return MagickFalse;
}
