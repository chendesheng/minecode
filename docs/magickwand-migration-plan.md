# Replace zigimg with MagickWand

**Proposed outcome.** Build ImageMagick 7's MagickWand C API and its required codecs from pinned sources with `zig build`. Link them into the editor and standalone UI consumers. A user who extracts a release archive can preview the supported images without installing ImageMagick. Prove that packaging works before switching the production decoder.

## 1. Establish the compatibility baseline

The [shared decoder](../ui/src/image/decode.zig) owns byte decoding. The [workbench media adapter](../src/vs/workbench/contrib/mediaPreview/common/mediaImage.zig) re-exports it. The [UI image loader](../ui/src/image/loader.zig) reads local files, data URLs and HTTP responses before dispatching decoding through `WorkerIo.workerCall`. These callers can continue using `decode(allocator, bytes)` and freeing the returned `Decoded` with the same allocator.

| Input or condition | Behavior to capture before switching |
| --- | --- |
| PNG with a recognized IHDR | Check dimensions and return the original bytes, including ancillary chunks. The current fast path reads the header without validating the entire PNG. |
| JPEG, GIF, BMP, TIFF | Produce a terminal-ready PNG. Use raw 8-bit RGBA if PNG encoding fails for a recoverable reason. Animated GIF shows its first frame. Exercise TIFF directly through the decoder, since editor file associations and decoder support are separate. |
| Windows BMP variants | Record pixel order and alpha for ordinary Windows 3.x, top-down, and V4/V5 bitmaps. The existing normalization handles specific uncompressed 24/32-bit cases and rejects some other bit depths. |
| SVG, WebP, AVIF, ICO | Preserve the existing unsupported-format handling and SVG's existing editor routing. Arbitrary unrecognized bytes currently yield `CorruptImage`. |
| Limits and allocation failures | Keep the 32 MiB input ceiling, 16,384-pixel maximum width or height, and 16,777,216-pixel maximum area. Keep `ImageTooLarge`, `CorruptImage`, `UnsupportedFormat`, and `OutOfMemory` distinguishable. |

Extend the [existing media image tests](../src/vs/workbench/contrib/mediaPreview/test/common/mediaImage.test.zig) and run them against the pinned zigimg first. Use small fixtures with known pixel values, including transparency, two differently colored GIF frames, and TIFF pages with distinct content. Record actual TIFF first-page behavior, GIF canvas offsets, JPEG orientation and 32-bit BMP alpha before assuming defaults. Compare displayed pixels and dimensions. Exact compressed bytes are meaningful only for PNG passthrough.

Also inventory inputs accepted by zigimg's format autodetection through the generic UI loader. Its explicit rejection list is narrower than the set of inputs it tries to decode. Record any working format outside the documented set and decide its disposition before restricting the replacement's coders. Retain the current file-association patterns in this migration.

## 2. Prove the native build and distribution

Give the [standalone UI package](../ui/build.zig) ownership of the native dependency. The [root build](../build.zig) already consumes that package, and its Oniguruma build demonstrates how to compile target-specific C sources into a static library. Use one UI-owned build definition for editor, standalone UI, tests and examples. Pin upstream source archives and Zig content hashes in the relevant package manifest. Keep the build descriptions and target configuration headers inside the UI package's published paths.

1. Select a released ImageMagick 7 version and record the exact version, archive hash and relevant build options. Start with **Q8, HDRI disabled**, matching the terminal's eight-bit channels. Compile MagickWand, MagickCore and built-in coders with the same configuration headers, quantum depth, linkage and target ABI.
2. Build the codec dependency graph explicitly. The starting set is ImageMagick's BMP and GIF coders, libjpeg-turbo for JPEG, libpng and zlib for PNG output, and libtiff for TIFF. Configure libtiff against the selected libraries and verify representative compression variants against the baseline. Add codecs required by demonstrated compatibility. Use one copy of each shared dependency such as zlib. [ImageMagick formats](https://imagemagick.org/formats/)
3. Register the needed coders statically and disable runtime module loading and external programs. Package the required configuration or compile it in. Validate the configuration from an empty working directory with no host ImageMagick configuration, codec modules or executable available. Keep URL fetching in the existing loader. [ImageMagick policy and zero-configuration builds](https://imagemagick.org/security-policy/)
4. Before wiring in the editor, link a small build-time verification executable against the proposed libraries. Read fixtures from memory, select the first frame, generate PNG bytes, and export RGBA pixels. Exercise TIFF and JPEG explicitly so a build with silently omitted codecs fails. The probe can be temporary.
5. Build with the [release workflow's Zig version and flags](../.github/workflows/release.yml). Cover Linux x86_64, Linux arm64 musl cross-compiled on Ubuntu x86_64, macOS arm64 and Windows x86_64. Run the probe natively where possible and under an arm64 runner or emulator for musl. Cross-compilation alone proves linkage. Running the probe proves the coders actually registered and work.

Record clean build time, executable size and compressed archive size against the same revision and release profile with zigimg. Review the measured deltas alongside the four target results before accepting the native build. No size or timing budget has been assumed.

## 3. Replace the decoder behind the existing API

1. Import the pinned MagickWand headers through a private Zig binding, using a small C shim only where configuration macros or missing C-level controls require it. Keep ImageMagick types private. Initialize the library and its process-wide resource policy once, before concurrent Wand operations. Use a separate wand per decode and destroy every wand on all exit paths. If performing explicit global teardown, run it only after all decoding workers have joined, including in standalone consumers. [MagickWand C API](https://imagemagick.org/magick-wand/)
2. Keep the input length check, PNG fast path and explicit unsupported-format detection in Zig. For other supported images, configure the permitted coder and first-frame/page read, probe dimensions from bytes, validate the per-axis and area limits with overflow-safe arithmetic, then decode from the same bytes. Recheck the decoded dimensions. Test that the selected GIF/TIFF readers actually bound frame loading. Selecting frame zero after loading a full sequence still incurs the full decode cost. [MagickWand image API declarations](https://github.com/ImageMagick/ImageMagick/blob/main/MagickWand/magick-image.h)
3. Bound native memory and pixel-cache use during both probing and decoding. ImageMagick's area policy can move the pixel cache to disk, so retain the explicit Zig pixel rejection and configure memory, map and disk limits for this in-memory preview path. Evaluate the native budget with concurrent valid inputs, including a near-limit image. Classify a confirmed size/limit violation separately from malformed data and actual allocation failure. [ImageMagick resource policies](https://imagemagick.org/security-policy/)
4. Encode the selected image via the PNG writer and `MagickGetImageBlob`. Copy the result into caller-allocator storage and release the native blob with `MagickRelinquishMemory`, including if the Zig allocation fails. Match baseline orientation, color, alpha and metadata behavior. For a recoverable PNG encoder failure, export RGBA using `MagickExportImagePixels` with `CharPixel` into a checked `width × height × 4` Zig allocation. Propagate allocation and resource-limit errors without retrying a more expensive export.
5. Remove `normalizeBmp` when pixel-level tests demonstrate native support for the variants it handled. Keep the `Decoded`, `Payload`, `deinit` and error contracts. All loading, caching, worker dispatch, Kitty upload, preview status, and fallback text can continue through their current code paths.

## 4. Verify through both application entry points

| Check | Evidence required |
| --- | --- |
| Decoder parity | Re-run the baseline fixtures. Decode re-encoded PNGs with an independent test reader or compare against known pixels. Assert row orientation and alpha, first-frame selection, and the exact original bytes for PNG passthrough. Use a documented tolerance for lossy JPEG values. |
| Errors and ownership | Exercise empty input, corrupt/truncated data, explicitly unsupported signatures, oversized input and dimensions, and allocation failure while copying a native blob. Exercise the raw fallback deterministically at the encoder boundary. Check repeated successes and failures for native and Zig leaks. |
| Concurrent callers | Start overlapping first decodes through the UI worker and preview paths. Verify separate output, safe initialization and cleanup after a canceled or closed preview. |
| UI loader | Extend the [loader tests](../ui/tests/image_loader.zig) with a non-PNG source so a pass exercises MagickWand. Check file, data URL and existing [cached HTTP transport](../ui/tests/http_cache.zig), successful upload, and fallback text for failed sources. |
| Workbench preview | Open a JPEG, animated GIF and top-down BMP via the normal editor flow. Verify dimensions, displayed first frame, expected orientation and existing unsupported-format messaging. Exercise TIFF via a loader-supported path. |
| Builds | Run `zig build test --summary all` at the root and `zig build test` from `ui/`. Build each release using the real workflow options. Inspect final executable imports with `readelf -d` for Linux including the cross-built ELF, `otool -L` for macOS, and `llvm-readobj --coff-imports` or equivalent for Windows. Check for dynamic ImageMagick or codec dependencies introduced by the change. |
| Extracted release | Package and extract each target's normal archive. From outside the source tree, open a non-PNG fixture in the packaged editor with no ImageMagick installation. Verify the image payload reaches the terminal. Also verify that license texts for the pinned libraries appear in the archive. |

## 5. Cut over and remove zigimg

Land the work in dependency order. Each commit should build and its relevant tests should pass.

1. **Capture existing behavior.** Land the fixture and parity tests against zigimg, including any previously undocumented behavior found during the baseline.
2. **Build the native dependencies.** Add pinned sources, target configurations, static-link verification and dependency notices. Prove the four-target build before changing the decoder.
3. **Switch the shared decoder.** Land the private MagickWand implementation, ownership and failure-path tests, and removal of the BMP workaround where verified. Remove the zigimg imports from the executable and shared module factory in [the root build](../build.zig), from [the UI build](../ui/build.zig), and from both [root](../build.zig.zon) and [UI](../ui/build.zig.zon) manifests. A single production decoder is sufficient.
4. **Verify and document the released configuration.** Update [the design notes](design.md), [terminal UI guide](terminal-ui.md), [UI README](../ui/README.md), [third-party notices](../THIRD_PARTY_NOTICES.md) and [release packaging](../scripts/package-release.sh) as needed. Run the extracted-archive checks, record per-target results and size deltas, and check for stale active dependency references.

If a required codec or target fails the native build proof, keep the current decoder in production while resolving that specific failure. The cutover is ready when the same build inputs produce working previews on all four targets and the existing callers and failure behavior pass the parity checks.
