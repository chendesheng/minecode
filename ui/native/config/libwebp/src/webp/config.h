/*
  Shared libwebp configuration for the static UI build.

  This is the subset of libwebp's generated configuration that the decoder and
  the ImageMagick coder need. Optional SIMD backends are left disabled: the
  pinned release builds as portable scalar C for every target without
  per-source ISA flags or compiler-specific target detection.
*/
#ifndef MINECODE_LIBWEBP_CONFIG_H
#define MINECODE_LIBWEBP_CONFIG_H

#define HAVE_BUILTIN_BSWAP16 1
#define HAVE_BUILTIN_BSWAP32 1
#define HAVE_BUILTIN_BSWAP64 1
#define WEBP_USE_THREAD 1
#define WEBP_NEAR_LOSSLESS 1

#endif
