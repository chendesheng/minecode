# Native In-Process Markdown Language Service (Zig Port)

Use the `markdown_language_server` module with the sibling
[shared request types](../language-server/). Run `zig build markdown-language-server-test`
from the checkout root or `zig build test --cache-dir ../.zig-cache` here.
This package pins the Markdown parser used by the editor. Set
`ZIG_LOCAL_PKG_DIR="$PWD/../zig-pkg"` here to reuse the checkout’s downloads.

This directory contains the native, in-process port of VS Code's Markdown
language features. The delivered structural and document-local surface is:

- Markdown table-of-contents extraction (headings and HTML `id` entries,
  section ranges and exact GitHub/Unicode slugs).
- Document symbols, folding ranges, document links, link definitions,
  definitions, references, rename, document highlights, smart selection
  ranges, path completions, hover and link-definition code actions.
- File-move link updates, workspace symbols and opt-in Markdown validation
  diagnostics.
- A lazy `ui.Worker` client with immutable document versions, incremental
  synchronization, a per-version parse/TOC/link cache and typed request
  callbacks.
- Shared editor/workbench provider registration for document symbols, folding,
  definitions, document highlights, document links, completions and selection
  ranges, plus the native `editor.action.openLink` terminal action.
- Workspace-symbol quick access, the `markdown.findAllFileReferences` command
  and Markdown-owned validation markers through `MarkerService`, with
  resource-scoped settings.

The design record and phased roadmap are in
[`docs/markdown-language-service-port.md`](../docs/markdown-language-service-port.md).
All portable service and host phases are implemented. The remaining terminal
adaptations are explicit: there is no OS file-drag source, the system clipboard
cannot carry rich transfer formats, and external file renames surface as
create/delete watcher events rather than rename events (upstream behaves the
same way). The coverage ledger records these boundaries.

## Pinned Upstream References

The specification is the repository's pinned VS Code checkout at
`e31c2e52f563620846caab877103f630ea361b9c` (1.147.0) plus these immutable
package releases:

| Reference | Revision | Evidence |
| --- | --- | --- |
| `vscode-markdown-languageservice` | `0.5.0`, tag commit `d9830a4e26dab1570aed9005188ff45d35845147` | Tag `v0.5.0`; `package.json` version `0.5.0`; pnpm lockfile specifier `0.5.0`; npm integrity `sha512-+DDXukKWtIHvJtj6tXeLqj8iREnylDQw4yRjY3ldv2J66/oiKRJyLLUy4YhMhfBm9Edjci6VhOSpE84AU3ZFXA==` |
| `vscode-markdown-languageserver` | `0.5.0`, tag commit `2226f581e1aefc38fada39de42abef4f597cff8d` | Tag `v0.5.0`; `package.json` version `0.5.0`; lockfile specifier `0.5.0`; npm integrity `sha512-V4y0kJW766d+KyYSKdMJa/tMZ3qXVH6caFK2IGZr/M4jQQkDjk8hc4J7G5pnL3RTQrgCtsxo9RIf31gU5pj+jQ==` |
| `vscode/extensions/markdown-language-features` | `e31c2e52f563620846caab877103f630ea361b9c` | Pinned `vscode/` submodule; manifest client/server versions are `0.5.0` |
| `markdown-zig` | `85bcc67eecc51253c75b0e92eddaedc6b2b2676d` | `build.zig.zon` dependency; MIT |
| `vscode` editor/workbench | `e31c2e52f563620846caab877103f630ea361b9c` | Pinned `vscode/` submodule |

The npm integrity values are the ones recorded by the pinned
`vscode/pnpm-lock.yaml`. No newer `main` branch is used as a specification.

## Source Map

| Zig path | Upstream source |
| --- | --- |
| `parserAdapter.zig` | Native adapter implementing the upstream injected `IMdParser` over `markdown-zig`; no upstream file |
| `vscode-markdown-languageservice/src/parser.zig` | `src/parser.ts` (native token subset) |
| `.../src/types/textDocument.zig` | `src/types/textDocument.ts` (UTF-8 native document) |
| `.../src/types/position.zig`, `range.zig` | `src/types/position.ts`, `src/types/range.ts` |
| `.../src/types/documentSymbol.zig`, `foldingRange.zig` | Native results replacing `vscode-languageserver-types` |
| `.../src/tableOfContents.zig` | `src/tableOfContents.ts` (header and HTML `id` entries, section ranges, exact GitHub slugs) |
| `.../src/linkDefinitions.zig` | `src/languageFeatures/documentLinks.ts` (definition extraction subset) |
| `.../src/util/noLinkRanges.zig` | `src/util/noLinkRanges.ts` |
| `.../src/languageFeatures/documentSymbols.zig` | `src/languageFeatures/documentSymbols.ts` |
| `.../src/languageFeatures/folding.zig` | `src/languageFeatures/folding.ts` |
| `.../src/types/documentLink.zig` | `src/types/documentLink.ts` |
| `.../src/util/uri.zig`, `path.zig`, `mdLinks.zig` | `src/util/vscodeUri.ts`, `path.ts`, `mdLinks.ts` |
| `.../src/workspace.zig` | `src/workspace.ts` (native synchronous adapter) |
| `.../src/languageFeatures/documentLinks.zig` | `src/languageFeatures/documentLinks.ts` |
| `.../src/languageFeatures/definitions.zig` | `src/languageFeatures/definitions.ts` |
| `.../src/languageFeatures/documentHighlights.zig` | `src/languageFeatures/documentHighlights.ts` |
| `.../src/languageFeatures/smartSelect.zig` | `src/languageFeatures/smartSelect.ts` |
| `.../src/languageFeatures/pathCompletions.zig` | `src/languageFeatures/pathCompletions.ts` |
| `.../src/languageFeatures/workspaceSymbols.zig` | `src/languageFeatures/workspaceSymbols.ts` (lazy request walk) |
| `.../src/languageFeatures/diagnostics.zig` | `src/languageFeatures/diagnostics.ts` (computer + manager/link state) |
| `.../src/workspaceCache.zig` | `src/workspaceCache.ts`, `src/documentInfoCache.ts` |
| `.../src/config.zig` | `src/config.ts` |
| `.../src/test/tableOfContents.test.zig` | `src/test/tableOfContents.test.ts` |
| `.../src/test/documentSymbols.test.zig` | `src/test/documentSymbols.test.ts` |
| `.../src/test/folding.test.zig` | `src/test/folding.test.ts` |
| `.../src/test/documentLinks.test.zig` | `src/test/documentLinks.test.ts` |
| `.../src/test/definition.test.zig` | `src/test/definition.test.ts` |
| `.../src/test/documentHighlight.test.zig` | `src/test/documentHighlights.test.ts` |
| `.../src/test/smartSelect.test.zig` | `src/test/smartSelect.test.ts` |
| `.../src/test/pathCompletions.test.zig`, `path.test.zig` | `src/test/pathCompletion.test.ts`, `path.test.ts` |
| `.../src/test/parserAdapter.test.zig` | Native parser-adapter matrix; no upstream test file |
| `server/markdownLanguageServer.zig` | `vscode-markdown-languageserver/src/server.ts` (document sync and feature dispatch subset) |
| `src/vs/workbench/services/language/common/markdownLanguageClient.zig` | Replaces the LSP client/server process with a native `ui.Worker` runtime |
| `src/vs/workbench/services/language/common/markdownLanguageFeatures.zig` | Extension client provider wiring plus language-server dispatch, adapted to the shared workbench registries |

Tests keep the upstream `test/` directory and `.test.zig` basename under the
mirrored `vscode-markdown-languageservice/src/` tree.

## Documented Adaptations

1. **Typed LSP requests in process.** The service is a native typed Zig API.
   There are no serialized DTOs, request IDs on the wire, capability
   negotiation or child process. `vscode-languageserver-types` is replaced by
   owned native values.
2. **UTF-8 byte positions.** Positions are zero-based with UTF-8 byte columns.
   The editor's model columns are also UTF-8 byte offsets, so the provider
   boundary only adds one to lines and columns. Upstream LSP would use UTF-16
   columns; that conversion does not exist here.
3. **Parser adapter, not markdown-it.** `markdown-zig` produces an mdast-style
   AST. `parserAdapter.zig` recreates the markdown-it token subset the ported
   algorithms consume. Markdown-it line maps are half-open `[start, end)`;
   AST positions are one-based with an inclusive last line, so block maps use
   `[start.line - 1, end.line]`. Indented code additionally trims trailing
   blank lines to match markdown-it's `code_block`. Fenced/lazy container
   content, setext headings and heading-in-blockquote positions are covered by
   the parser-adapter tests.
4. **Table of contents has headers and HTML `id` entries.** `TocHtmlIdEntry`
   keeps header and HTML-id declarations as separate kinds with upstream
   lookup precedence. Containing-notebook documents remain out of scope.
5. **Slugs match GitHub.** `language-server/support/slugify.zig` uses the
   committed removal table and Unicode lowercase ranges generated from the
   pinned regex/UCD; emoji, accents and Cyrillic fixture cases pass.
6. **Full link computer.** `documentLinks.zig` handles inline/reference
   links, definitions, autolinks, images and narrow HTML attributes with
   no-link/code exclusions. `linkDefinitions.zig` remains the line-anchored
   definition extractor used by document symbols; a definition's selection
   range starts at the first label character after indentation, while the
   upstream regex-derived range starts at the line start plus one.
7. **Worker model.** The client posts FIFO
   open/change/replace/close/request/cancel commands. Requests are computed
   inline on the worker thread; workspace reads use the worker's `Io` and
   open-document precedence, so a request may block the worker until disk I/O
   completes. Cancellation removes the window handler and drops the late
   response; there are no cooperative request fibers yet.
8. **Provider contracts.** The workbench registers document symbols, folding,
   definitions, references, rename, document highlights, document links,
   completions, selection ranges, hover and code actions. Deferred requests use
   window-dispatched callbacks and per-request arenas; blocking definition and
   reference providers declare `requires_window_fiber`.
9. **Lazy activation.** The worker starts on the first attached document whose
   language ID matches the upstream Markdown selector (`markdown`, `prompt`,
   `instructions`, `chatagent`, `skill`). Only `markdown` is registered as a
   language by the current bundled catalog; the other selectors remain ready
   for the corresponding language contributions.
10. **Settings and workspace support are resource-scoped.** Markdown settings
    are registered in `src/extensions/markdown-language-features/src/markdownConfiguration.zig` and
    read through the shared configuration service. Cross-file features use the
    persistent workspace cache with watcher-driven per-resource invalidation;
    diagnostics reuse the manager stat/link state. The extension-host revives
    third-party document-link providers, the editor hosts the paste/drop
    controllers with in-memory clipboard metadata, and `links.openLocation`
    selects the side group. The only transfer boundaries left are the terminal
    clipboard's text-only format and the absence of an OS file-drag source.

## Coverage Ledger

| Upstream area / test | Status | Notes |
| --- | --- | --- |
| `tableOfContents.test.ts`: empty/no-header lookup, basic headings, case-insensitive lookup, duplicates, underscores, italics, inline code, section ranges | Ported | Native zero-based range assertions; exercised through `tableOfContents.test.zig` |
| `tableOfContents.test.ts`: non-ASCII slug lookup (`Indentação`, Cyrillic), emoji removal, HTML `id` entries | Ported | Exact GitHub slug tables generated from the pinned regex/UCD; HTML ids use a narrow tag/id scanner |
| `documentSymbols.test.ts`: all heading nesting, definition nesting, markup/HTML stripping cases | Ported | Link definitions supplied by the native definition scanner |
| `folding.test.ts`: headers, blank-line trimming, regions, lists, fences, HTML/comments, tables, quotes | Ported | YAML front-matter case is skipped upstream and skipped here |
| `documentLinks.test.ts`: link computer and link-provider cases | Ported | 69 link-computer cases and 8 document-local provider cases; the HTML-id provider cases resolve through the HTML-id TOC entries and the workspace-aware provider, not a deferred phase |
| `definition.test.ts` | Ported | All 8 cases, including cross-file fake-workspace resolution |
| `documentHighlights.test.ts` | Ported | All 9 cases with read/write kinds |
| `smartSelect.test.ts` | Ported | All 71 cases, including list/table/inline nesting and multi-position requests |
| `pathCompletion.test.ts`, `path.test.ts` | Ported | 61 + 11 cases plus native config/boundary coverage; `markdown.suggest.paths.includeWorkspaceHeaderCompletions` is registered resource-scoped and passed through the client/server path-completion request (default `onDoubleHash`) |
| `parserAdapter.test.zig` | Native | Covers ATX/setext maps, fences/indented code, lists/tables/quotes, HTML/regions, no-link ranges |
| `documentInfoCache.test.ts`, `workspaceCache.test.ts` | Ported | Persistent per-resource cache, lazy enumeration, open-document precedence, watcher invalidation |
| `diagnostic.test.ts` | Ported | All 44 cases, including the manager stat/watch/cache cases |
| `references.test.ts` | Ported | All 31 active cases; wired provider |
| `rename.test.ts` | Ported | All 37 active cases (one upstream-skipped cross-file path case); wired provider |
| `fileRename.test.ts` | Ported | All 24 cases; file-move updates wired through working-copy/bulk edit |
| organize/extract/remove link-definition code actions | Ported | 35 upstream cases plus helpers; wired provider |
| `hover.test.ts` | Ported | 4 upstream cases plus media coverage; wired provider |
| `updatePastedLinks.test.ts` | Ported | 23 upstream cases plus copy metadata; wired through the terminal copy/paste host |
| `openDocumentLink.test.ts`, `pasteUrl.test.ts`, `copyFile.test.ts` | Ported | 3 + 46 + 15 upstream cases under `src/extensions/markdown-language-features`; host effects remain outside the pure ports |
| Workspace symbols and Markdown validation markers | Ported | Quick-access registry provider; debounced `MarkerService` publication under the `markdown` owner |
| Workbench provider wiring for links, definitions, highlights, completions, selection ranges, hover, references, rename and code actions | Ported | `editor.action.openLink`, resource-scoped settings and the shared edit/bulk-edit contracts |
| `fileReferences.ts` / `markdown.findAllFileReferences` | Ported | Server `getReferencesToFileInWorkspace` result, async owned client request with cancellation, and a workbench editor command that shows the generic-locations references picker at 1,1 |
| Third-party document-link provider revival | Ported | Extension-host register/provide/resolve/release with cache ownership |
| Paste/drop editor host and Markdown providers | Ported | In-memory clipboard metadata, copy/cut/paste commands, paste-URL/update-links providers, real quick-pick chooser, media/file paste-drop with workspace file creation through bulk edit, synthetic drop path, and resource-scoped `markdown.editor.filePaste.videoSnippet`/`.audioSnippet` with the upstream defaults |
| `links.openLocation=beside` and extract rename command | Ported | Side-group opener and `vscodeMarkdownLanguageservice.rename` handler |
| OS file drag, rich HTML clipboard formats | Terminal boundary | No terminal drag source and the system clipboard is text-only; media/file creation works for host-supplied transfer items. No restricted-mode trust service; `is_trusted` is always true. |
| Sticky Scroll syntax folding fallback (generic editor contribution) | Implemented in Phase 1A | `stickyScrollProvider.zig` restores `outlineModel -> foldingProviderModel -> indentationModel` |

## Tests

```sh
zig build test-markdown-language-service   # focused native service suite
zig build test                             # unconditional full suite, includes the above
zig build test-markdown                    # Markdown/TextMate renderer suite (unrelated)
zig build test-json                        # shared worker/runtime regression
zig build check-workbench                  # composition and import boundaries
```

The TUI integration tests in `src/tui/workbench.test.zig` open real Markdown
files and verify the Outline tree, painted sticky section headers, heading
folding, hierarchy refresh after changing a heading level, and navigation from
a document link through `editor.action.openLink`.

All fixtures are inline Zig strings ported from the pinned upstream test files;
no external npm fixtures or Node runtime are required. License notices for the
two upstream packages are preserved in [`licenses/`](licenses/).
