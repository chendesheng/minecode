# Pinned native image build

The UI package builds LunaSVG, ImageMagick 7 and its codecs from pinned git
submodules under `ui/third_party/`:

| Dependency | Version | Commit | Path |
| --- | --- | --- | --- |
| LunaSVG (includes PlutoVG 1.3.1) | 3.5.0 | `83c58df` | `third_party/lunasvg` |
| ImageMagick | 7.1.2-36 | `dcec873` | `third_party/ImageMagick` |
| libjpeg-turbo | 3.2.1 | `7b49937` | `third_party/libjpeg-turbo` |
| libpng | 1.6.59 | `cd952f4` | `third_party/libpng` |
| libtiff | 4.7.2 | `d01a94b` | `third_party/libtiff` |
| libwebp | 1.6.0 | `4fa2191` | `third_party/libwebp` |
| zlib | 1.3.1 | `51b7f2a` | `third_party/zlib` |

`lunasvg.zig` and `magickwand.zig` compile the sources directly with Zig. The
editor, standalone UI tests, examples and release builds share one static
build per target. There is no configure step and no runtime ImageMagick
configuration or module directory.

## Configuration

Zig compiles LunaSVG as C++17 and PlutoVG as C. The C ABI wrapper in
`src/image/lunasvg_shim.cpp` renders PNG in memory, using only installed
system fonts. The build redirects external image loads to an empty result.
Embedded data images remain available. `-Dmagickwand=false` omits both native
decoders and keeps PNG pass-through.

ImageMagick is built as **Q8 with HDRI disabled**, `MAGICKCORE_CHANNEL_MASK_DEPTH=32`,
no modules, no OpenMP, and no external delegates other than JPEG, PNG, TIFF,
WebP and zlib. `config/common/coders/coders-list.h` registers BMP, GIF, ICON
(ICO), JPEG, PNG, TIFF and WEBP. The WebP coder is linked against the pinned
libwebp release, including its demux and mux components for animated files.
Its shared `config/libwebp/src/webp/config.h` leaves the optional SIMD backends
disabled so all targets use the same portable scalar C build.
`config/common/MagickCore/threshold-map.h` and
`config/common/pnglibconf.h` are shared; the remaining headers in
`config/<target>/` are generated configuration for:

- `linux-x86_64` (GNU libc)
- `linux-aarch64-musl`
- `macos-arm64`
- `windows-x86_64`

The headers were produced with the pinned sources using
`--disable-shared --enable-static --with-quantum-depth=8 --disable-hdri
--without-modules --disable-openmp --enable-zero-configuration`, and then
trimmed to the delegates above. Regenerate them from the same pinned commits
when a dependency version changes; do not edit the generated headers by hand.

The static MagickWand codec libraries (ImageMagick, zlib, libpng,
libjpeg-turbo, libtiff and libwebp) are compiled with `ReleaseFast` when the
application is built in Debug mode. Without native optimization, decoding and PNG-encoding
the 117-frame walkthrough GIF in `example-image` takes about 39 seconds;
optimizing these pinned libraries reduces that to about 2 seconds while Zig
sources keep their Debug checks.

MagickWand decodes and composites one GIF scene at a time. The pinned
MagickCore `ReadStream` API delivers scanlines during a single read. The
loader needs to return to the window between frames, so `GifIndex` in
`src/image/decode.zig` locates compressed scene boundaries and supplies
the GIF header and one scene to each read. This avoids retaining a sequence
of ImageMagick pixel caches. The same pinned libpng encodes the displayed
canvas or its changed rectangle directly from RGBA.

## Rebuilding

```sh
git submodule update --init --depth 1 ui/third_party/ImageMagick ui/third_party/zlib ui/third_party/libpng ui/third_party/libjpeg-turbo ui/third_party/libtiff ui/third_party/libwebp ui/third_party/lunasvg
zig build ui-test
```

`zig build ui-check-magickwand -Dtarget=...` links the test binary without running
it, and is the cross-target build proof.
