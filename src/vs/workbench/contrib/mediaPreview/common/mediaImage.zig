//! Image decoding for the terminal media preview.
//!
//! The implementation moved into the standalone `ui` package
//! (`ui/src/image/decode.zig`, exported as `ui.image_decode`) so the terminal
//! image loader and the media preview share one decoder and the ui library
//! owns the decode step of the browser's image pipeline. This module keeps the
//! existing `mediaImage` import path for the preview and its tests.

const impl = @import("ui").image_decode;

/// False when the ui package was built with `-Dmagickwand=false`.
pub const magickwand_available = impl.magickwand_available;

pub const max_file_bytes = impl.max_file_bytes;
pub const max_pixels = impl.max_pixels;
pub const max_dimension = impl.max_dimension;

pub const DecodeError = impl.DecodeError;
pub const Payload = impl.Payload;
pub const Decoded = impl.Decoded;
pub const Size = impl.Size;

pub const isPng = impl.isPng;
pub const pngSize = impl.pngSize;
pub const unsupportedFormat = impl.unsupportedFormat;
/// Like ImageViewer.setSource, retain the animated source for the lifetime
/// of the displayed image. The shared loader advances it while visible.
pub const decode = impl.decodeForDisplay;
