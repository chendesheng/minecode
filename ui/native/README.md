# Pinned native image build

The UI package builds ImageMagick 7's MagickWand and its codecs from pinned git
submodules under `ui/third_party/`:

| Dependency | Version | Commit | Path |
| --- | --- | --- | --- |
| ImageMagick | 7.1.2-36 | `dcec873` | `third_party/ImageMagick` |
| libjpeg-turbo | 3.2.1 | `7b49937` | `third_party/libjpeg-turbo` |
| libpng | 1.6.59 | `cd952f4` | `third_party/libpng` |
| libtiff | 4.7.2 | `d01a94b` | `third_party/libtiff` |
| zlib | 1.3.1 | `51b7f2a` | `third_party/zlib` |

`magickwand.zig` compiles those sources directly with the Zig toolchain, so
the editor, standalone UI tests, examples and release builds share one static
build per target. There is no configure step and no runtime ImageMagick
configuration or module directory.

## Configuration

ImageMagick is built as **Q8 with HDRI disabled**, `MAGICKCORE_CHANNEL_MASK_DEPTH=32`,
no modules, no OpenMP, and no external delegates other than JPEG, PNG, TIFF and
zlib. `config/common/coders/coders-list.h` registers BMP, GIF, ICON (ICO),
JPEG, PNG and TIFF. `config/common/MagickCore/threshold-map.h` and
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

## Rebuilding

```sh
git submodule update --init --depth 1 ui/third_party/ImageMagick ui/third_party/zlib ui/third_party/libpng ui/third_party/libjpeg-turbo ui/third_party/libtiff
zig build ui-test
```

`zig build ui-check-magickwand -Dtarget=...` links the test binary without running
it, and is the cross-target build proof.
