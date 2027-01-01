# Third-party notices

minecode is a Zig port of Visual Studio Code's editor, platform and workbench.
minecode itself is MIT-licensed (see `LICENSE`). Release archives include data
and code from the projects below. The bundled
`licenses/` directory contains the upstream license texts where the source tree
provides them.

## Visual Studio Code

- Project: <https://github.com/microsoft/vscode>
- License: MIT (see `licenses/vscode-LICENSE.txt`)
- Use: pinned editor/workbench sources, built-in extension manifests,
  language grammars and theme assets. The `vscode/` submodule is not modified.

## chardet

The Zig detector and its model data are adapted from [jschardet
3.1.4](https://github.com/aadsm/jschardet) under LGPL-2.1-or-later.
Portions copyright (C) 2001 Netscape Communications Corporation.
See `licenses/chardet-LICENSE` and the included `licenses/chardet` sources.

## iconv-lite and @vscode/iconv-lite-umd

Legacy codec algorithms and mapping data came from [iconv-lite](https://github.com/ashtuchkin/iconv-lite)
0.7.0 via [@vscode/iconv-lite-umd](https://github.com/microsoft/vscode-iconv-lite-umd)
0.7.1. Both projects use the MIT license (see `licenses/iconv-lite-LICENSE`).

## vscode-textmate

- Project: <https://github.com/microsoft/vscode-textmate>
- License: MIT (see `licenses/vscode-textmate-LICENSE.md`)
- Use: upstream grammar/tokenization test fixtures and behavior reference.
  The Zig port itself lives in `textmate/`.

## node-jsonc-parser

- Project: <https://github.com/microsoft/node-jsonc-parser>
- License: MIT (see `licenses/node-jsonc-parser-LICENSE.md`)
- Use: behavior reference and test suite for the native Zig JSONC parser in
  `json-language-server/jsonc-parser/`.

## vscode-json-languageservice

- Project: <https://github.com/microsoft/vscode-json-languageservice>
- License: MIT (see `licenses/vscode-json-languageservice-LICENSE.md`)
- Use: behavior reference, embedded meta-schemas and test fixtures for the
  native Zig JSON language service in
  `json-language-server/vscode-json-languageservice/`.

## vscode-markdown-languageservice

- Project: <https://github.com/microsoft/vscode-markdown-languageservice>
- Version: 0.5.0, tag commit `d9830a4e26dab1570aed9005188ff45d35845147`
- License: MIT (see
  `markdown-language-server/licenses/vscode-markdown-languageservice-LICENSE.md`)
- Use: behavior reference and ported test cases for the native Zig Markdown
  table of contents, document symbols, link definitions and folding
  algorithms.

## vscode-markdown-languageserver

- Project: <https://github.com/microsoft/vscode-markdown-languageserver>
- Version: 0.5.0, tag commit `2226f581e1aefc38fada39de42abef4f597cff8d`
- License: MIT (see
  `markdown-language-server/licenses/vscode-markdown-languageserver-LICENSE.md`)
- Use: behavior reference for the native in-process Markdown document store,
  version handling and feature dispatch.

## JSON Schema Test Suite

- Project: <https://github.com/json-schema-org/JSON-Schema-Test-Suite>
- License: MIT (see `licenses/json-schema-test-suite-LICENSE`)
- Use: vendored official JSON Schema conformance test fixtures (draft-04 through
  draft 2020-12) run under `zig build test`.

## libwcwidth

- Project: <https://github.com/jquast/wcwidth> (`libwcwidth/`)
- License: MIT (see `ui/third_party/libwcwidth/libwcwidth/LICENSE`)
- Use: pinned git submodule (`ui/third_party/libwcwidth`, C11 `libwcwidth/`)
  providing the Unicode 18 display-width, grapheme-cluster and `wcswidth`
  tables behind `ui.text` and the ui document layout. Version 0.9.5, commit
  `9991855`. Initialize with
  `git submodule update --init --depth 1 ui/third_party/libwcwidth`.

## PCRE2

Workspace text search embeds PCRE2 10.49 and its SLJIT compiler. The
distribution terms and component notices are in `licenses/pcre2-LICENCE.md`.
[PCRE2 project](https://github.com/PCRE2Project/pcre2)

## zlob

File and text search use the zlob 1.8.1 Zig directory walker. Its license
is included in `licenses/zlob-LICENSE`. [zlob project](https://github.com/dmtrKovalenko/zlob)

## Oniguruma

- Project: <https://github.com/kkos/oniguruma>
- License: BSD-2-Clause (see `licenses/oniguruma-COPYING`)
- Use: regular-expression engine linked statically into release binaries when
  they are built with `-Donig-static=true`.

## ImageMagick (MagickWand)

- Project: <https://github.com/ImageMagick/ImageMagick>
- License: ImageMagick License (see `licenses/ImageMagick-LICENSE`)
- Use: pinned git submodule (`ui/third_party/ImageMagick`) providing the
  MagickWand/MagickCore image decoder. Version 7.1.2-36, commit `dcec873`,
  built as Q8 with HDRI disabled and only the BMP, GIF, ICON, JPEG, PNG, TIFF
  and WEBP coders registered. Initialize with
  `git submodule update --init --depth 1 ui/third_party/ImageMagick`.

## LunaSVG and PlutoVG

- Project: <https://github.com/sammycage/lunasvg>
- Licenses: MIT (see `licenses/LunaSVG-LICENSE` and `licenses/PlutoVG-LICENSE`)
- Use: static SVG rendering in the UI library with LunaSVG 3.5.0 and its
  included PlutoVG 1.3.1, pinned at `83c58df` in `ui/third_party/lunasvg`.
  Text uses installed system fonts. No fonts are distributed with the renderer.

## libjpeg-turbo

- Project: <https://github.com/libjpeg-turbo/libjpeg-turbo>
- License: BSD-3-Clause and IJG (see `licenses/libjpeg-turbo-LICENSE.md`)
- Use: pinned git submodule (`ui/third_party/libjpeg-turbo`) providing the JPEG
  codec for MagickWand. Version 3.2.1, commit `7b49937`, built without SIMD.

## libpng

- Project: <https://github.com/pnggroup/libpng>
- License: libpng-2.0 (see `licenses/libpng-LICENSE`)
- Use: pinned git submodule (`ui/third_party/libpng`) providing the PNG codec
  for MagickWand. Version 1.6.59, commit `cd952f4`.

## libtiff

- Project: <https://gitlab.com/libtiff/libtiff>
- License: libtiff (see `licenses/libtiff-LICENSE.md`)
- Use: pinned git submodule (`ui/third_party/libtiff`) providing the TIFF codec
  for MagickWand. Version 4.7.2, commit `d01a94b`, built against the pinned zlib
  and libjpeg-turbo without optional codecs.

## libwebp

- Project: <https://github.com/webmproject/libwebp>
- License: BSD-3-Clause (see `licenses/libwebp-COPYING` and `licenses/libwebp-PATENTS`)
- Use: pinned git submodule (`ui/third_party/libwebp`) providing lossless,
  lossy and alpha WebP decoding, plus animated-file demux/mux support, for
  MagickWand. Version 1.6.0, commit `4fa2191`.

## zlib

- Project: <https://github.com/madler/zlib>
- License: zlib (see `licenses/zlib-LICENSE`)
- Use: pinned git submodule (`ui/third_party/zlib`) providing the deflate
  implementation shared by MagickWand, libpng and libtiff. Version 1.3.1,
  commit `51b7f2a`.

## Ghostty / libghostty-vt

- Project: <https://github.com/ghostty-org/ghostty>
- License: MIT
- Use: terminal emulation engine in the integrated terminal and browser demo.
  The license text is in the fetched `ghostty` Zig dependency.

## Node extension host dependencies

Release archives that include `lib/minecode/node_modules` also include the npm
packages required by the pinned Node extension host. Their license files are
preserved in the installed packages under `node_modules`.

## minimist

- Project: <https://github.com/minimistjs/minimist>
- License: MIT (see `minimist/test/reference/LICENSE`; the vendored reference
  release is `minimist/test/reference/minimist.js`)
- Use: standalone Zig port in `minimist/` of the `minimist` 1.2.8 release
  pinned by VS Code's `vscode/pnpm-lock.yaml` and imported by
  `src/vs/platform/environment/node/argv.ts`. The port and its tests mirror the
  upstream library and reuse the upstream MIT-licensed test vectors.
