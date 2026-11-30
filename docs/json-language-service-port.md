# Port the built-in JSON language server to a native in-process UTF-8 Zig service

## Decisions

- **No LSP protocol.** Once built in, the service does not need JSON-RPC framing, `initialize`/capabilities, request IDs, `$/cancelRequest`, `shutdown`/`exit`, LSP error codes, `vscode/content` requests, dynamic registration or push diagnostics. It exposes a native Zig API. Upstream LSP tests are behavioral specifications adapted to direct calls.
- **No LSP type fidelity.** Do not port `vscode-languageserver-types` or `vscode-languageserver-textdocument`. Define only the native types the ported features and TUI need (`Position`, `Range`, `Diagnostic`, `CompletionItem`, `Hover`, `DocumentSymbol`, `TextEdit`, etc.). Field values follow upstream semantics where tests depend on them; wire shapes are irrelevant.
- **UTF-8 everywhere.** JSON is Unicode text and RFC 8259 requires UTF-8 for interchange. UTF-16 is only the JavaScript/LSP offset convention. The editor is UTF-8. The service uses UTF-8 text and 0-based UTF-8 byte positions; editor columns convert with `+1` at the boundary. Any future LSP client would convert there.
- **No `std.json` for the core.** `std.json` is strict RFC 8259: no comments, trailing commas, fault-tolerant recovery, source spans, JSONC formatting or schema-node metadata. It stays limited to existing strict-JSON configuration inputs. The document/schema parser is a port of `jsonc-parser`.
- **No document file reads.** The service receives document text from the editor. It never opens the document URI. Only schema resources referenced by configuration/`$schema` are read from file/HTTP, and they are cached/invalidated.

## Goal

Replace the Node `jsonServer.mjs` and the child-process/LSP transport with a native Zig JSON language service linked into the editor binary. The service runs on an owned worker, exposes typed synchronous/asynchronous APIs, and preserves upstream feature behavior without the server process.

## Document handoff and editor snapshots

### What the service receives

- **On open / full resync:** the editor obtains the full UTF-8 text with `TextModel.getValue(.TextDefined, false)` and transfers ownership of the resulting growable buffer to the client. The worker adopts it as the service document text. No disk read; no second full-text copy.
- **On incremental change:** the editor sends pre-edit UTF-8 ranges plus inserted text, matching the existing `didChangeContent` path. The service applies them to its owned buffer and updates line starts. Only inserted text is copied.
- **On close:** the service frees the document buffer and caches.
- **On flush/EOL change or a failed incremental sync:** the editor sends a full replacement buffer, transferred the same way.
- Open/change/close commands are synchronous with the worker, preserving order before diagnostics/completion/hover/symbol requests. The editor model and the service document are never accessed by both threads at once.

### Why not share `TextModelSnapshot`

`TextModelSnapshot` is not a thread-shareable immutable buffer:

- it is a one-shot reader whose `_index`/`_eos` mutate during reads, not random-access text;
- `PieceTreeSnapshot` copies piece descriptors but lazily reads piece contents from the live `PieceTreeBase`, which must outlive it;
- there is no refcount or lock, so use from the worker races with editor edits or model teardown;
- `read()` joins new allocations rather than sharing the model's bytes.

Therefore the worker never receives a snapshot. The owned `getValue` buffer is transferred instead. This is one initial copy from the piece tree into an independent buffer, not a duplicate file read. True zero-copy would require a new refcounted immutable snapshot type in the editor core (piece buffers with atomic refcounts, valid independently of later edits); that is out of scope unless required later.

The transferred buffer uses the explicitly supplied allocator; the service may free/reallocate it on the worker. The allocator must be thread-safe, as the current JSON client and other workers already rely on for their queues. Tests use `std.testing.allocator` and assert no leaks/double frees.

### Schema files are separate

The service still reads schema documents referenced by `json.schemas` or `$schema` from `file:`/`http(s):` URIs. Those are not the edited JSON document, may not be loaded by the editor, and are cached with watched-file/config invalidation. Inline schemas from `json.schemas` are passed through configuration without any read.

## Success criteria

- No child process, pipe, reader thread, server executable, LSP framing/type import or JSON-path UTF-16 conversion remains.
- The service never reads the edited JSON document from disk; deleted/renamed/unsaved documents still work from editor content.
- JSON/JSONC editing works without Node, `lib/minecode` or generated assets.
- Syntax diagnostics, schema diagnostics, completion, hover, formatting, document symbols and the other ported features work.
- Incremental UTF-8 synchronization (full buffer at open/resync, deltas after), schema associations/validation, limits, settings severities, cancellation and cache disposal behave as upstream.
- All ported upstream tests, including the vendored JSON Schema Test Suite, run under `zig build test` on Linux, macOS and Windows, with non-ASCII expectations adapted to UTF-8 and explicit Unicode coverage.
- The main binary contains the service; releases and CI have no JSON server asset or build step.
- `zig build check-workbench`, `zig fmt --check`, `git diff --check`, `zig build test --summary all` and the native CI matrix pass.
- Work is landed in reviewable stages; completion is not claimed until every stage and CI run is green.

## Scope

In scope:

- `vscode/extensions/json-language-features/server/src/**` behavior: document state, configuration, model cache, diagnostics, formatting limits, code actions, schema associations and provider logic.
- `vscode-json-languageservice` 6.0.0-next.4 behavior: parser/AST, schema service and validator, completion, hover, symbols, colors, folding, selection ranges, links, formatting, sorting, language status, validation and vocabularies.
- `jsonc-parser` 4.0.0-next.1 behavior: scanner, tree parser, visitor, edit/applyEdits, formatting and string interning.
- Native UTF-8 text document, service types and URI helpers.
- Native file/HTTP schema loading via a worker-owned provider.
- In-process client/worker integration, typed result delivery and cancellation.
- Build, release, CI, fixtures, docs and third-party notices.

Out of scope:

- LSP transport, LSP DTO/wire compatibility, capability negotiation, dynamic registration, push diagnostics, server process entrypoints and browser worker entrypoints.
- A refcounted zero-copy editor snapshot; the initial full-text handoff is one copy.
- `@vscode/l10n` bundles; the service emits upstream English strings.
- Porting `jsonClient.ts` or adding new TUI widgets for folding/colors/links/code actions. Existing TUI wiring stays; new service methods are direct-tested for future use.
- Editing upstream submodules or changing the `vscode` pin.

## Upstream pins and source acquisition

| Component | Pin |
|---|---|
| VS Code server wrapper | `vscode/extensions/json-language-features/server` at `e31c2e52f563620846caab877103f630ea361b9c` |
| `vscode-json-languageservice` | `6.0.0-next.4`, commit `ba54161661e8e73b0ca1ba26c5b6bbf14ecd4f2e` |
| `jsonc-parser` | `4.0.0-next.1`, commit `6b7f476064b1c5b7d2d2a309ce97a4185d15b50c` |
| `vscode-uri` | `3.2.0` behavior reference for schema URI helpers |
| JSON Schema Test Suite | commit from upstream devDependency pin `f6fd52a` (resolve and record full SHA) |

- Download external reference sources into a temporary/gitignored directory during implementation; do not commit upstream TypeScript or add submodules.
- Commit the Zig port, copied test fixtures and JSON Schema Test Suite data with source/license notes.
- Record pins, source map, the removed LSP boundary, UTF-8 adaptation and document-handoff contract in `docs/json-language-service-port.md` and the port README.

## Target layout

Because the service is linked into the editor and `src/vs` must not depend on `src/extensions`, the portable port lives under the workbench language-service owner. Source headers name the upstream file.

| Path | Ports |
|---|---|
| `src/vs/workbench/services/language/common/jsonLanguageService/jsonc-parser/src/{impl/scanner,impl/parser,impl/edit,impl/format,stringIntern,main}.zig` | `node-jsonc-parser/src` |
| `.../jsonLanguageService/vscode-json-languageservice/src/{jsonLanguageService,jsonLanguageTypes,jsonContributions,jsonSchema}.zig` | package top level; `jsonLanguageTypes` becomes native UTF-8 types |
| `.../vscode-json-languageservice/src/parser/jsonParser.zig` | JSON AST and schema validation |
| `.../vscode-json-languageservice/src/services/{configuration,jsonCompletion,jsonDocumentSymbols,jsonFolding,jsonHover,jsonLinks,jsonSchemaService,jsonSelectionRanges,jsonValidation,vocabularies}.zig` | feature services |
| `.../vscode-json-languageservice/src/services/schemas/*.zig` | embedded meta-schemas |
| `.../vscode-json-languageservice/src/utils/{colors,format,glob,json,objects,propertyTree,sort,strings}.zig` | utilities |
| `.../vscode-json-languageservice/src/{textDocument,uri}.zig` | native UTF-8 document and schema URI helpers |
| `.../jsonLanguageService/server/{jsonService,languageModelCache}.zig` | upstream server state/logic, adapted to direct native calls |
| `src/vs/workbench/services/language/common/jsonLanguageClient.zig` | existing TUI adapter, rewritten as in-process client/worker and document handoff |
| `.../jsonLanguageService/**/test/*.test.zig`, `.../server/test/` | upstream behavior tests and new service tests |
| `.../jsonLanguageService/**/test/fixtures/` | upstream fixtures + JSON Schema Test Suite |

Reuse existing repository code:

- URI parsing/marshalling: `src/vs/base/common/uri.zig`, plus a small local helper for `resolvePath`, normalized matching and file-scheme conversion.
- ECMAScript-compatible regex: `src/support/regexp.zig`/Oniguruma. Verify JS differences against the official suite and add a compatibility translation where needed.
- HTTP schemas: `src/vs/platform/request/node/requestService.zig` in the worker-owned schema provider; tests use its transport seam.
- `std.json` only for strict JSON configuration values that already exist; never for document/schema text.

## Implementation stages

### Stage 1 — Scaffolding and reference pinning

- Add the source-map/port document and reference licenses.
- Add package directories, test registrations and fixture paths; no behavior change yet.
- Add a `.gitignore` entry only if a local reference cache is used.

### Stage 2 — JSONC parser over UTF-8

- Port scanner over UTF-8 bytes: token kinds, scan errors, string escapes and surrogate handling. Offsets/lengths are UTF-8 byte counts.
- Decode `\uXXXX`/surrogate pairs to UTF-8. Unpaired surrogate escapes become U+FFFD, matching the existing Zig text parser precedent; document and test the divergence from JavaScript.
- Port fault-tolerant tree parser, `visit`, `parse`, `parseTree`, `getLocation`, `findNodeAt*`, `getNodePath`, `getNodeValue`, `stripComments`, `allowTrailingComma`/`disallowComments`/`allowEmptyContent`.
- Port edit/`applyEdits` and formatter (`tabSize`, `insertSpaces`, `eol`, `insertFinalNewline`, `keepLines`, ranges).
- Port string interning and all four upstream test suites, adapting only offset/range expectations for non-ASCII text.

### Stage 3 — Native UTF-8 types, text document and JSON AST

- Implement a native `TextDocument` that can adopt an owned growable UTF-8 buffer, with incremental `update`, `positionAt`/`offsetAt`, line starts, version and languageId. Positions are 0-based line and UTF-8 byte character.
- Define native service types only as needed (`Position`, `Range`, `Diagnostic`, severity enum, completion/hover/symbol/edit/color/folding/selection/link/code-action types). Do not port LSP types.
- Port the JSON AST, syntax errors, comments, locations, `getNodeFromOffset`, `getNodePath`, `getNodeValue`, `asSchema`, `newJSONDocument` using UTF-8 byte offsets.
- Add UTF-8/astral, BOM, CRLF, comment/trailing-comma and invalid-JSON tests, including a lone-surrogate escape case.

### Stage 4 — Schema engine and validator

- Port schema values with stable node identity and metadata side tables for `$originalId`, `$dynamicRefInfo`, `$anchorMaps` and anchors.
- Port `JSONSchemaService`: external/contributed schemas, folder-scoped associations, include/exclude glob matching, schema loading, unresolved/resolved handles, caching, dependency invalidation, `resetSchema`, combined schemas and `$schema` selection.
- Port resolution: `$ref`, `$id` scopes, embedded resources, anchors, drafts, vocabularies, `$recursiveRef`, `$dynamicRef` bookending, meta-schema vocabulary loading, circular refs and schema diagnostics.
- Port validation for drafts 4/6/7/2019-09/2020-12, including applicators, conditionals, `unevaluated*`, dependencies, formats and unsupported-feature warnings.
- Replace promise chains with synchronous service calls; worker request boundaries preserve observable async behavior.
- Port `schema.test.ts`, `jsonSchemaTestSuite.test.ts` and the vendored official suite harness. Schema text is UTF-8; parse-error offsets in messages are byte offsets.

### Stage 5 — Feature services

Port and test validation, completion, hover, document symbols, colors/color presentations, folding, selection ranges, links, formatting, sorting, language status, matching schemas, configuration/meta-schemas and vocabularies. All positions/ranges are UTF-8 bytes.

### Stage 6 — Native in-process service and worker client

- Port `jsonServer.ts` state/logic as a native `JsonService` (no connection, handler registration or request names):
  - document open/change/close and versioned model cache;
  - configuration/schema associations/content and watched-file invalidation;
  - diagnostics with document settings severities and empty-document handling;
  - direct methods for completion, hover, symbols, code actions, formatting/range formatting, colors, folding, selection, links, status, sort and validate-content.
- Document handoff:
  - `openDocument(uri, languageId, version, ownedText)` adopts the editor-provided buffer; no file access;
  - `changeDocument(uri, version, changes)` applies pre-edit UTF-8 ranges and inserted text;
  - `replaceDocument` for full resync; `closeDocument` frees;
  - no `TextModelSnapshot` cross-thread use.
- `JsonService` receives explicit options: snippet support, hierarchical symbols, formatter enable, result/folding/color/edit limits, keepLines and defaults. No capability handshake.
- Rewrite `jsonLanguageClient.zig` as the in-process client:
  - `Client.start(allocator)` creates an owned `std.Io.Threaded` worker and the `JsonService`; no child process, reader thread or framing.
  - Synchronous commands for open/change/close/configure and synchronous queries; asynchronous requests with ids and typed handlers for diagnostics/completion/hover/symbols.
  - Result queue + window dispatcher (`attachWindow`, `dispatchResponses`) keeps callbacks on the terminal thread; cancellation flags; late results dropped.
  - File/HTTP schema provider on the worker; settings/proxy updates. The provider explicitly has no document-content API and is never given the edited document URI for loading.
  - `deinit` cancels pending work, shuts down the worker and joins it.
- Remove UTF-16 conversion from the JSON path:
  - incremental changes use the editor's 1-based line/UTF-8 byte columns directly as 0-based service positions;
  - delete `MirrorTextModel`/`json_mirror`, `SymbolPositions`, `jsonColumnToEditorColumn` and `position_converter` from the JSON editor, symbol, hover and formatting paths;
  - diagnostics, completion edits, hover ranges, symbols and formatting edits use columns directly.
- Convert editor/TUI call sites from raw `std.json.Value` results to typed callbacks; keep TUI-facing value structs and conversions in the adapter.
- Add service/client tests: document lifecycle, full/delta handoff, document file never opened, diagnostics, each provider, schema settings, refresh, limits, ordering, cancellation, dispatcher thread, Unicode ranges, disposal/leaks.

### Stage 7 — Workbench settings and refresh

- Extend `configureJsonLanguage` to read `json.validate.*`, `json.keepLines.enable`, `json.resultLimit`/`json.maxItemsComputed`, folding/color limits, `json.schemas` and `http.*`.
- After configuration/schema changes, explicitly re-request diagnostics for open JSON documents (no push diagnostics, no polling).
- Keep `json.schemas` and configured schema limits behavior; add tests for schema refresh and severity/keepLines settings.

### Stage 8 — Build, release, CI, docs

- Remove the `json-server` build step, install path, release checks and Node bundle scripts.
- `src/tui/app.zig`: start the in-process client unconditionally; remove runtime path/Node availability lookup.
- Remove `host/build-json-server.js`, `host/test-json-server.cjs`, host `build:json`/`test:json` scripts and the `vscode-json-languageservice` dependency; regenerate the lockfile.
- Update CI/release workflows to stop building/checking `.mjs`; update `scripts/package-release.sh` to stop requiring it.
- Update `README.md`, `docs/usage.md`, `docs/design.md`, `docs/extensions.md`, `docs/extension-gallery-plan.md`, `docs/vscode-builtin-extension-status.md`, `THIRD_PARTY_NOTICES.md` and add `docs/json-language-service-port.md`.

## Native API and data flow

- `Client.start` changes from `(allocator, node_path, script)` to `(allocator)`; process helpers/fields are deleted.
- Document APIs take an owned UTF-8 buffer on open/replace and pre-edit UTF-8 ranges on change; the service never reads the document URI.
- Async request APIs become typed (`requestDiagnostics`, `requestDocumentSymbols`, completion/hover handlers); raw JSON `ResponseHandler` and `parse*` methods are removed or replaced by conversions.
- `configure` takes native settings/schema values; the workbench maps settings.
- No LSP wire, DTO compatibility, capability handshake, install artifact or JSON-path UTF-16 conversion.
- Flow: editor (UTF-8 byte positions, owned text buffer/deltas) -> typed command/request queue -> worker `JsonService` -> language service -> typed result queue (UTF-8 byte ranges) -> window dispatcher -> editor callback.
- Ownership: worker thread/Io, `RequestService`, document buffers and schema caches are worker-owned. Sync calls borrow caller memory only while the caller is blocked; full text is transferred on open/replace. Async results are client-owned until the callback; pending work is canceled before teardown. Client handler maps and window task state remain main-thread-owned. No global mutable state; the schema id counter is a service field.
- No polling: results are event/queue-driven; cache cleanup uses an owned deadline in the worker loop.

## Edge cases and failure modes

- UTF-8 byte offsets for non-ASCII and astral text; emoji count 4 bytes; editor columns are `byte + 1`.
- Lone surrogate escapes become U+FFFD; valid pairs decode to UTF-8. Invalid UTF-8 in schema content is a schema parse diagnostic; editor text is valid UTF-8.
- BOM, CRLF, empty documents, comments/trailing commas in JSON vs JSONC, duplicate keys, deep nesting.
- Deleted/renamed backing file after open, unsaved/dirty content, untitled documents: service behavior depends only on handed text.
- Full resync after flush/EOL change; failed incremental sync falls back to replacement.
- JS number semantics for integer checks, `multipleOf`, enum/deep equality, `-0` and large values; insertion-order properties.
- `$schema`, folder associations, glob include/exclude, multiple/inline schemas, relative/circular/missing/unreadable/remote refs, draft-03 unsupported.
- Regex differences between ECMAScript and Oniguruma, documented and tested.
- Cancellation before/after work, canceled sync requests, late async results, configuration during pending work, deinit with pending requests, no callback after disposal.
- Formatting range/limits/keepLines/final newline, sort stability and JSONC comment preservation.
- Windows drive-letter file URIs, case normalization and CRLF.
- Schema fetch failure must yield diagnostics, not crash or hang the worker.
- Allocation failures and cleanup under `std.testing.allocator`; transferred buffers freed exactly once; no use-after-free of caller arenas or window queues.

## Test plan

- Port all upstream `jsonc-parser` tests: `json.test.ts`, `edit.test.ts`, `format.test.ts`, `string-intern.test.ts`; adapt expected offsets for non-ASCII.
- Port all upstream language-service tests: `completion`, `documentSymbols`, `folding`, `formatter`, `glob`, `hover`, `links`, `parser`, `schema`, `selectionRanges`, `sort`, `stringify`, `vocabularies`, and the JSON Schema Test Suite harness with vendored `tests/`/`remotes/` and fixtures; use native UTF-8 types and direct calls.
- Add explicit Unicode tests: emoji/astral ranges, accents, combining marks, completion/hover/symbol/diagnostic ranges after non-ASCII text, lone-surrogate escapes and invalid UTF-8 schema content.
- Add document-handoff tests:
  - delete/rename the backing file after open; diagnostics and completion still work;
  - edit an unsaved/untitled document;
  - verify no file-open attempt for the document URI;
  - full open, incremental deltas, full resync and close ownership/leaks;
  - verify a `TextModelSnapshot` is never used across threads.
- Add `JsonService` tests for documents, configuration, diagnostics, model cache, each feature and schema refresh.
- Add client/worker tests for sync ordering, async dispatch, cancellation, window-thread delivery, schema settings, shutdown/leaks and no process dependency.
- Update editor/hover/workbench/client integration tests to `Client.start(allocator)`, typed callbacks, owned text handoff and UTF-8 positions; remove every `.mjs` skip and JSON-path UTF-16 conversion.
- Register all new test files in `src/tests.zig`.
- Run the shared Linux/macOS/Windows matrix with no JSON-specific skips.

## Acceptance criteria

- [ ] No child process, `.mjs`, JSON-RPC framing, separate server executable, LSP type import or JSON-path UTF-16 conversion exists.
- [ ] The service never reads the edited JSON document from disk; deleted/renamed/unsaved documents still work.
- [ ] Full text is handed once at open/resync; changes are applied as UTF-8 deltas; `TextModelSnapshot` is not shared across threads.
- [ ] JSON works in a build with no `lib/minecode` and no Node.
- [ ] Diagnostics (syntax + schema), completion, hover, formatting, symbols, folding, selection, links, colors, code actions, sort and status behave as ported, with UTF-8 byte ranges matching editor columns.
- [ ] Incremental UTF-8 sync, settings severities, schema associations, limits, refresh, cancellation and disposal behave as upstream.
- [ ] Every ported upstream test, including the official JSON Schema Test Suite, passes; non-ASCII offset expectations are explicitly adapted and covered.
- [ ] `std.json` is not used to parse document/schema text; its only new use, if any, is existing strict-JSON configuration values.
- [ ] `zig build`, `zig build test --summary all`, `zig build check-workbench`, `zig fmt --check` and `git diff --check` pass; CI is green on Linux, macOS and Windows.
- [ ] Release/package/CI/docs contain no JSON server runtime asset; third-party notices updated.
- [ ] Working tree contains only intentional changes.

## Assumptions and risks

- Network access is available during implementation to fetch pinned external sources/fixtures; committed fixtures make normal builds/tests offline.
- Oniguruma is the accepted regex backend; any JS semantic gap gets a compatibility layer and test, not a weakened test.
- The port is roughly 25–35k lines plus substantial ported tests; it must be staged and committed incrementally, with CI for the full matrix.
- UTF-8 offsets are a deliberate adaptation from upstream's JavaScript/LSP UTF-16 convention. Feature logic is offset-agnostic; the risk is a missed conversion or upstream test expectation, mitigated by explicit Unicode tests.
- Lone surrogate escapes become U+FFFD because Zig strings are UTF-8; JSON spec leaves such sequences' behavior undefined.
- One initial full-text copy at open/resync is accepted. Zero-copy would require a refcounted immutable editor snapshot and is separate work.
- The transferred document buffer uses the explicitly supplied allocator and may be freed/reallocated on the worker; the allocator must be thread-safe, consistent with existing worker-owned queue allocations. Tests use `std.testing.allocator`.
- A single owned worker serializes JSON operations. Schema HTTP fetches can delay other JSON requests but never the terminal.
- Native typed calls replace LSP; protocol-only behavior is intentionally absent.
- Local verification must respect VPS limits: avoid parallel heavy builds, check `df -h`/`free -h`, and use CI for the full matrix.

## Verification

```sh
zig build
zig build test --summary all
zig build check-workbench
zig fmt --check <changed files>
git diff --check
rg 'jsonServer\.mjs|build-json-server|zig build json-server|Client\.start\([^)]*node|vscode-languageserver|position_converter|utf16OffsetForColumn|TextModelSnapshot' src/vs/workbench/services/language src/vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig src/vs/editor/contrib/hover/browser/terminalHoverProvider.zig
```

The shared Linux/macOS/Windows CI matrix must run the complete native test suite. Release verification:

```sh
zig build -Dgallery-extensions=true -Doptimize=ReleaseSmall -Donig-static=true
bash scripts/package-release.sh 0.0.0-dev linux-x86_64 dist
```
