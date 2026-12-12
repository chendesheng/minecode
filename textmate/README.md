# vscode-textmate port

This directory is a faithful Zig port of
[`microsoft/vscode-textmate`](https://github.com/microsoft/vscode-textmate),
the TextMate engine used by VS Code.

- Reference checkout: `vscode-textmate/` (shallow git submodule)
- Pinned version: **9.3.2** (commit `5fc1758`, package.json version `9.3.2`)
- Zig: 0.17
- Status: **complete port of the engine and its upstream test suites**, and
  the editor's active tokenizer. The old `textmate.zig` dependency has been
  removed.

The package is standalone: it does not import anything from `src/`. It is a
path dependency named `vscode_textmate` in the root `build.zig.zon`.

## Source map

| Upstream source | Port | Status |
| --- | --- | --- |
| `src/rawGrammar.ts` | `src/rawGrammar.zig` | Ported |
| `src/onigLib.ts` | `src/onigLib.zig` | Ported; libonig-backed `OnigLib` |
| `src/utils.ts` | `src/utils.zig` | Ported |
| `src/parseRawGrammar.ts` | `src/parseRawGrammar.zig` | Ported |
| `src/json.ts` | `src/json.zig` | Ported |
| `src/plist.ts` | `src/plist.zig` | Ported |
| `src/encodedTokenAttributes.ts` | `src/encodedTokenAttributes.zig` | Ported |
| `src/rule.ts` | `src/rule.zig` | Ported |
| `src/grammar/grammarDependencies.ts` | `src/grammar/grammarDependencies.zig` | Ported |
| `src/grammar/basicScopesAttributeProvider.ts` | `src/grammar/basicScopesAttributeProvider.zig` | Ported |
| `src/grammar/grammar.ts` | `src/grammar/grammar.zig` | Ported |
| `src/grammar/tokenizeString.ts` | `src/grammar/tokenizeString.zig` | Ported |
| `src/grammar/index.ts` | `src/grammar/index.zig` | Ported |
| `src/theme.ts` | `src/theme.zig` | Ported |
| `src/registry.ts` | `src/registry.zig` | Ported |
| `src/main.ts` | `src/main.zig` | Ported |
| `src/diffStateStacks.ts` | `src/diffStateStacks.zig` | Ported |
| `src/debug.ts` | `src/debug.zig` | Ported as explicit flags |
| `src/matcher.ts` | `src/matcher.zig` | Ported |
| `src/tests/matcher.test.ts` | `src/matcher.test.zig` | All cases |
| `src/tests/json.test.ts` | `src/tests/json.test.zig` | All cases |
| `src/tests/grammar.test.ts` | `src/tests/grammar.test.zig` | All cases; upstream skipped case remains skipped |
| `src/tests/tokenization.test.ts` | `src/tests/tokenization.test.zig` | All three fixture suites |
| `src/tests/themes.test.ts` | `src/tests/theme.test.zig`, `src/tests/themes.test.zig` | Unit cases and all theme fixtures |
| `src/tests/themeTest.ts` | `src/tests/themes.test.zig` | Folded into the fixture runner |
| `src/tests/themedTokenizer.ts` | `src/tests/themedTokenizer.zig` | Ported |
| `src/tests/resolver.ts` | `src/tests/resolver.zig` | Ported |
| `src/tests/onigLibs.ts` | `src/onigLib.zig` | Replaced by the libonig binding |
| `src/tests/inspect.ts` | `src/tests/inspect.zig` | Ported CLI utility |

The `inspect` utility is available as a build step:

```sh
zig build textmate-inspect -- <mainGrammarPath> [<additionalGrammarPath> ...] <filePath>
```

It prints the rule stack after each line with rule debug names, ids and live
stack-instance ids.

The upstream `benchmark/` corpora are also copied into `textmate/benchmark/`
and wired to a `bench` step (and `bench-textmate` from the repository root)
that measures wall-clock time, general heap allocations, persistent state
allocations, exact tokenization checksums, and incremental live-editing
scenarios:

```sh
zig build textmate-bench -Doptimize=ReleaseFast -- --runs 3 --no-fonts

# Compare with the committed CI baseline; exits non-zero on a regression or
# checksum mismatch and writes `zig-out/textmate-bench-regression/report.md`.
scripts/textmate-bench-regression.sh

# Record a candidate baseline (the committed file is refreshed on CI by the
# Benchmark baseline workflow).
scripts/textmate-bench-baseline.sh /tmp/textmate-baseline.jsonl
```

The upstream `test-cases/` fixtures are copied unchanged and include the
first-mate/suite1 tokenization suites and 14 themes × 72 theme fixtures.
`themes.test.ts`'s `test2.ts` timing probe is ported but skipped by default: it
has no assertions and runs over a 54k-line file with an unbounded upstream
timeout, which is too slow for the debug test suite on small CI machines.

## Building and testing

```sh
zig build textmate-test
```

or as part of the full repository test suite:

```sh
zig build test
```

The package needs Oniguruma headers and library, like the editor build:

```sh
# macOS
brew install oniguruma
# Debian/Ubuntu
sudo apt install libonig-dev
```

The package's `build.zig` translates `src/oniguruma.h` with Zig's build-time
translate-c support; it does not rely on the editor's build graph.

## Faithful-port notes

The port follows the upstream control flow, names and edge cases. The
deliberate adaptations are:

- **Oniguruma binding.** `onigLib.zig` keeps the `IOnigLib`/`OnigScanner`/
  `OnigString` contract and provides a libonig-backed implementation. The
  upstream tests use `vscode-oniguruma` WASM; this package uses the same
  Oniguruma engine through the system library. Like `vscode-oniguruma`,
  `OnigScanner` caches per-string regex search results for non-`\G` patterns
  and writes captures into a stack-backed `CaptureBuffer` for the winning
  expression rather than heap-allocating captures per match. Each `Grammar`
  interns compiled patterns in a grammar-scoped `OnigRegexPool` (eliminating
  ~13× duplicate scanner compilation and sharing per-string caches across all
  scanners in a grammar) and applies a conservative compile-time required-ASCII
  bitmask prefilter (`must_all` / `must_any`) before invoking `c.onig_search`.
- **State ownership & incremental reuse.** The editor passes a document-owned
  allocator for retained state stacks; closing the document releases those
  allocations without destroying its shared grammar. The standalone API retains
  its grammar-owned default. `tokenizeLineIncremental` /
  `tokenizeLine2Incremental` accept the line's previous end state and return it
  directly with zero state allocations when the end-of-line stack is unchanged.
- **Optional font tracking.** `RegistryOptions.emit_fonts` defaults to `true`
  for full upstream parity; terminal hosts on a fixed monospace grid pass
  `.emit_fonts = false` to skip `FontAttribute` / `LineFonts` tracking.
- **UTF-8 indices (default) and zero-copy input.** By default
  (`offset_encoding = .utf8`), the tokenizer uses Oniguruma's native UTF-8 byte
  offsets directly without building UTF-8↔UTF-16 offset maps or converting
  indices on either side of the boundary (an intentional adaptation for native
  UTF-8 hosts). `offset_encoding = .utf16` remains available for callers that
  need upstream JavaScript UTF-16 code-unit coordinates.
  `tokenizeLineWithEol` / `tokenizeLine2WithEol` borrow target slices that
  already end with `'\n'` directly by pointer without copying the line.
- **Synchronous registry.** Upstream `Registry`/`RegistryOptions` use Promises.
  This port walks the grammar dependency graph synchronously; `loadGrammar`
  returns the grammar (or null) directly.
- **Dynamic raw grammar.** `IRawGrammar`/`IRawRule` are a JSON-like `Value`
  tree instead of TypeScript `any`. Object `id` and `$vscodeTextmateLocation`
  are stored on the object; grammar files are deep-cloned before compilation
  just like `initGrammar`.
- **Allocators and ownership.** Constructors take explicit allocators. A
  `Grammar` owns a persistent arena for its cloned grammar, rules and the live
  state stacks, plus per-call scratch arenas. Tokenization allocates scope and
  state nodes in a line arena and copies only the reachable end-of-line stack
  into the persistent arena; the line arena is reset on the next call. Returned
  tokens are therefore valid until the next tokenization on that grammar, and
  memory does not grow with the number of lines. `RawGrammar`/`Theme` own their
  arenas and expose `deinit`; `StackDiff` has `deinit`.
- **No JavaScript GC.** Rule objects, matcher sets and scanner caches have
  explicit ownership. `Grammar.deinit` disposes compiled scanners and matcher
  sets.
- **Scope matchers.** Selector matching keeps upstream's selector syntax via
  `matcher.zig`; embedded-language and standard-token-type matching use
  direct prefix/word scans instead of JavaScript regular expressions.
- **RTL merging.** `containsRTL` uses a compact Unicode range table for the
  characters that affect the "merge consecutive equal-metadata tokens" rule.
- **Diagnostics.** `debug.zig` exposes the upstream flags directly instead of
  reading `process.env.VSCODE_TEXTMATE_DEBUG`; console diagnostics are not part
  of the ported API.
- **Dates/data in plists.** `Value.date` and `Value.data` preserve the raw
  plist text because Zig has no JavaScript `Date` object; grammars and themes
  treat them as opaque values.
- **Font attribute cache.** The behavior of `FontAttribute` is ported without
  the static cache; the observable token/font output is identical.
- **System Oniguruma compatibility.** vscode-oniguruma bundles a newer
  Oniguruma than some Linux distributions. If the system library rejects a
  grammar pattern, `OnigScanner` installs a never-matching placeholder instead
  of failing the whole grammar, matching `textmate.zig`'s resilience. This can
  omit a rare rule (for example some modern CSS value patterns) on older
  Oniguruma versions.

### Memory model

Each `tokenizeLine*` call resets a line arena. Scope stacks, state stacks and
dynamic end/while regex sources created during that call live there. At the
end of the call, only the nodes reachable from the returned `ruleStack` that
are not already persistent are copied into the grammar arena (`persistent`
flags on state/scope nodes stop the copy at the previous line's live stack).
The next call resets the line arena, so token text/scopes from the previous
result must be consumed before then. This keeps long-file memory bounded by
the live stack depth rather than by the number of lines.

## Definition of done

- [x] Every upstream source file has a Zig counterpart, including the
      `inspect.ts` debugging utility.
- [x] Every upstream test suite has a Zig counterpart.
- [x] The first-mate, suite1 and while tokenization fixtures pass.
- [x] All theme unit tests and all 14×72 theme fixtures pass.
- [x] The 54k-line timing benchmark is ported but skipped by default (no
      assertions; debug/CI runtime).
- [x] `cd textmate && zig build test` passes.
- [x] The package is covered by `zig build test` from the repository root.
- [x] Replace the editor's `textmate.zig` dependency with this package behind
      `ITokenizationSupport` and remove the old dependency.
- [x] Vendor the Zig/TOML/YAML fallback grammars and fallback Dark+ theme.

## Editor integration

The engine is the editor's TextMate tokenizer. It is wired through
`ITokenizationSupport` in
`src/vs/editor/common/model/tokens/textMateTokenizer.zig`; the old
`textmate.zig` dependency has been removed.

- When a host theme is installed (through `SyntaxTheme` /
  `textMateTokenizer.setTheme`), the adapter routes tokenization through
  `grammar.tokenizeLine2Incremental` with upstream's default
  `balancedBracketSelectors: ['*']`, decoding `vscode_textmate`'s encoded
  `u32` metadata directly into editor `TokenMetadata` on native UTF-8 byte
  offsets without UTF-16 conversion.
- One process-wide `Registry` loads grammars from `vscode-syntax` assets plus
  the vendored fallbacks. Markdown fences are prepended to the raw markdown
  grammar before compilation.
- `TokenizeLine*` results are scratch-owned until the next call; the adapter
  consumes them immediately.
- `SyntaxTheme` publishes the frozen `#RRGGBB` color map to
  `TokenizationRegistry` and installs the full raw TextMate theme (including
  parent-scope selectors `a b`) into both the renderer `Registry` and the
  background worker's `WorkerRegistry` via `accept_theme`. Headless tests
  without an active host theme keep the fallback `tokenizeLine` scope palette.

### Supported languages and grammar assets

Supported language IDs include `zig`, `json`, `javascript`, `typescript`,
`python`, `rust`, `go`, `c`, `cpp`, `java`, `html`, `css`, `scss`, `markdown`,
`yaml`, `toml` and `shellscript`/`bash`.

- Languages that ship a grammar in the upstream checkout use VS Code's
  originals, embedded from `vscode/extensions/*/syntaxes/*.tmLanguage.json` at
  build time by `vscode-syntax`.
- `zig`, `toml` and `yaml` use vendored fallback grammars in
  `src/support/grammars`. The current VS Code YAML grammar does not tokenize
  with this parser.
- `markdown` falls back to a vendored copy of its pinned VS Code grammar.
- The vendored Dark+ theme is the fallback when the `vscode/` submodule is not
  initialized.
- Language configurations for the same languages are read from each
  extension's upstream `language-configuration.json` and embedded by
  `vscode-syntax` too. JSON/JSONC have a vendored fallback in
  `src/support/languageConfigurations`.
- `src/vs/workbench/services/language/common/bundledLanguages.zig` holds only
  the terminal's built-in language-ID/extension table and the portable fallback
  used when no upstream configuration asset exists (for example Zig, or any
  language when the `vscode/` submodule is not initialized).

### Token colors and themes

Token colors come from VS Code's Dark+ theme
(`theme-defaults/themes/dark_plus.json` and its `dark_vs.json` include).
`vscode_textmate`'s `Theme` resolves the full `tokenColors` rules — including
parent-scope selectors (`a b`), foreground, background, and
bold/italic/underline/strikethrough — directly into `tokenizeLine2` metadata
using the frozen `#RRGGBB` color map shared with `TokenizationRegistry`, and
the TUI paints through that color map. Token backgrounds are kept in the token
metadata, but the terminal view uses the workspace background.

TextMate scopes also provide the standard token types (`comment`, `string`,
`regex`) encoded directly into the binary token metadata for bracket and
language features.

### Markdown fences and the null tokenizer

Markdown fenced blocks for every supported language are enabled by a small
fence grammar (`src/support/markdownCodeFences.tmLanguage.json`), including
aliases such as `js`, `ts`, `py`, `rs`, `yml`, `md`, `sh` and `c++`. VS Code's
built-in fence list does not cover Zig or TOML.

Languages without a TextMate mapping continue to use the null tokenizer.

### Background tokenization

The upstream workbench path is ported, not just the synchronous fallback:
`ThreadedBackgroundTokenizerFactory` owns one dedicated worker thread,
`TextMateWorkerTokenizerController` keeps the renderer state store and pending
edits, and the worker streams serialized token blocks and state-stack deltas back
with `std.Io.Queue` (the terminal stand-in for `postMessage`). The renderer
applies deltas on its main loop and forwards host theme snapshots to the worker
through `accept_theme` (matching upstream `acceptTheme` / `$acceptTheme`),
which compiles them into the worker's own `vscode_textmate` `Registry`.

TUI startup enables it with `Workbench.enableAsyncTokenization`; tests keep the
synchronous `DefaultBackgroundTokenizer` unless they opt in. The default
tokenizer remains the fallback when async tokenization is disabled, the model is
too large for syncing, or the tokenizer has no TextMate grammar.

## See also

- [Root README](../README.md) — project overview and quick start.
- [Design notes](../docs/design.md) — workbench/editor architecture and the
  tokenizer integration record.
- [Terminal UI notes](../docs/terminal-ui.md) — the cell renderer that paints
  the resulting tokens.

## License

`vscode-textmate` is MIT-licensed. Ported files retain the upstream copyright
notice and the port is distributed under the repository's license.
Release packaging uses [the pinned upstream license](LICENSE.md). Check this
copy when updating the upstream pin.
