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

## vscode-textmate

- Project: <https://github.com/microsoft/vscode-textmate>
- License: MIT (see `licenses/vscode-textmate-LICENSE.md`)
- Use: upstream grammar/tokenization test fixtures and behavior reference.
  The Zig port itself lives in `textmate/`.

## node-jsonc-parser

- Project: <https://github.com/microsoft/node-jsonc-parser>
- License: MIT (see `licenses/node-jsonc-parser-LICENSE.md`)
- Use: behavior reference and test suite for the native Zig JSONC parser in
  `src/vs/workbench/services/language/common/jsonLanguageService/jsonc-parser/`.

## vscode-json-languageservice

- Project: <https://github.com/microsoft/vscode-json-languageservice>
- License: MIT (see `licenses/vscode-json-languageservice-LICENSE.md`)
- Use: behavior reference, embedded meta-schemas and test fixtures for the
  native Zig JSON language service in
  `src/vs/workbench/services/language/common/jsonLanguageService/vscode-json-languageservice/`.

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

## Oniguruma

- Project: <https://github.com/kkos/oniguruma>
- License: BSD-2-Clause (see `licenses/oniguruma-COPYING`)
- Use: regular-expression engine linked statically into release binaries when
  they are built with `-Donig-static=true`.

## Ghostty / libghostty-vt

- Project: <https://github.com/ghostty-org/ghostty>
- License: MIT
- Use: terminal emulation engine in the integrated terminal and browser demo.
  The license text is in the fetched `ghostty` Zig dependency.

## Node extension host dependencies

Release archives that include `lib/minecode/node_modules` also include the npm
packages required by the pinned Node extension host. Their license files are
preserved in the installed packages under `node_modules`.
