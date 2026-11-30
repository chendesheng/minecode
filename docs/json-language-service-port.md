# Port the built-in JSON language server to a native in-process UTF-8 Zig service

## Decisions

- **No LSP protocol.** Once built in, the service does not need JSON-RPC framing, `initialize`/capabilities, request IDs, `$/cancelRequest`, `shutdown`/`exit`, LSP error codes, `vscode/content` requests, dynamic registration or push diagnostics. It exposes a native Zig API. Upstream LSP tests are behavioral specifications adapted to direct calls.
- **No LSP type fidelity.** Do not port `vscode-languageserver-types` or `vscode-languageserver-textdocument`. Define only the native types the ported features and TUI need (`Position`, `Range`, `Diagnostic`, `CompletionItem`, `Hover`, `DocumentSymbol`, `TextEdit`, etc.). Field values follow upstream semantics where tests depend on them; wire shapes are irrelevant.
- **UTF-8 everywhere.** JSON is Unicode text and RFC 8259 requires UTF-8 for interchange. UTF-16 is only the JavaScript/LSP offset convention. The editor is UTF-8. The service uses UTF-8 text and 0-based UTF-8 byte positions; editor columns convert with `+1` at the boundary. Any future LSP client would convert there.
- **No `std.json` for the core.** `std.json` is strict RFC 8259: no comments, trailing commas, fault-tolerant recovery, source spans, JSONC formatting or schema-node metadata. It stays limited to existing strict-JSON configuration inputs. The document/schema parser is a port of `jsonc-parser`.
- **No document file reads.** The service receives document text from the editor. It never opens the document URI. Only schema resources referenced by configuration/`$schema` are read from file/HTTP through an injected request service, and they are cached/invalidated.
- **Non-blocking command channel.** Open/change/close/configure are FIFO commands posted without waiting for the worker through a `ui.MessagePort` (inline ring plus strict-FIFO overflow). Queries return through the response channel and window dispatcher; production editor calls never block the terminal thread on the worker.
- **Lazy activation.** Start the in-process client on the first participating document (`json`, `jsonc`, `snippets`), or on the preview file, not at application startup. No server OS thread, HTTP cache or schema state is paid for when JSON is never opened.
- **Injected schema I/O.** `jsonLanguageService` is I/O-agnostic. A client/host-provided `SchemaRequestService` implements file and HTTP loading, including download/trust gating and proxy settings.

## Goal

Replace the Node `jsonServer.mjs` and the child-process/LSP transport with a native Zig JSON language service linked into the editor binary. The service runs on one server OS thread via `WorkerIo.Thread` with a server-local `WorkerIo`, exposes typed direct/asynchronous APIs, and preserves upstream feature behavior without the server process.

## Runtime and scheduling model

The server reuses the workbench's existing backing `Io.Threaded` (`worker_io`, already configured with `.async_limit = .unlimited`); it does not create another thread pool per JSON server. The one new OS thread is managed by `WorkerIo.Thread`, which owns a server-local `WorkerIo`.

- `WorkerIo.Thread.start` creates `WorkerIo` at a stable stack address on the server thread, runs setup, signals readiness, and keeps the runtime alive until the thread exits. All server fibers run on `server_io = worker_io.io()`.
- The main thread must never schedule on `server_io`: `WorkerIo` enforces owner-thread affinity and `server_io.async(...)`/`concurrent(...)` would assert. Main-thread communication is a `ui.Worker(ServerCommand, Response)` channel (128-message ring plus strict-FIFO overflow) with `ui.Transfer(OwnedTextBuffer)` document handoff.
- Main posts commands with the non-blocking `worker.postMessage(worker_io, cmd)`. Buffers are transferred, not copied; a failed post leaves ownership with the sender so `errdefer` cleanup is leak-free. Main never touches `server_io` or server state.
- On the server thread, the pump blocks in `parent_port.receiveBatch(server_io, ...)` and immediately drains the rest of the batch via the same channel so queued notifications/cancellations apply before newly spawned request fibers execute. It then spawns tracked fibers for asynchronous requests and debounced validation.
- Queries use request ids. Request fibers post typed results to the main-thread response port; the client invokes callbacks on the terminal thread through the window dispatcher. Out-of-order responses are held in `deferred_responses`, and late results after cancellation/disposal are dropped.
- Fibers are cooperatively scheduled on the one server thread. Shared service state is only touched on that thread, and suspension happens only at explicit Io/`workerCall` points, matching upstream's single-threaded JavaScript event loop. Document/configuration changes are applied by the pump before subsequent queued requests; version checks discard stale results.
- Document buffers are immutable once published. The pump installs a new immutable document version for each edit and a new schema/config generation for configuration changes; a request fiber retains the version it started with, and old versions are retired when their last request finishes. This prevents a suspended request from observing a freed/mutated document buffer.
- Wrap complete blocking operations in one `WorkerIo.workerCall(server_io, fn, .{ ..., WorkerIo.backingIo(server_io) })`: a full HTTP fetch (DNS, TLS, body read/decompression) or a directory/file walk. Do not hop threads for each read/write syscall; the calling server fiber suspends cleanly and cancellation propagates.
- Document changes schedule the upstream 500 ms validation debounce as a tracked server fiber/deadline, caching diagnostics for the document version. The existing pull diagnostics path may reuse that cache; no LSP push protocol is introduced.
- Production call sites do not block an OS thread. Providers use the existing deferred `request*` path. The formatting command and other fiber-callable queries await a `WorkerIo` event while the window dispatcher remains live, preserving the current `formattingWithToken` fiber behavior. A blocking await exists only in tests or a non-window harness.
- Shutdown is ordered: main posts `.shutdown` and calls `worker.terminate(worker_io)`. The pump cancels request/validation fibers and in-flight `workerCall` futures, then returns; `ui.Worker` runs teardown and `WorkerIo.deinit()` on the server thread root (never from inside a live fiber), closes the parent port, and main joins the OS thread afterwards. `WorkerIo.deinit()` is never called from main.
- Schema requests use a bounded deadline so shutdown cannot wait forever; cache cleanup uses a server-owned deadline, not a UI/host polling scan.

## Document handoff and editor snapshots

### What the service receives

- **On open / full resync:** the editor calls `TextModel.getValue(.TextDefined, false)`, which returns a `String` that may be borrowed (single-piece file or empty text; `allocator == null`, `capacity == 0`) or owned (`allocator != null`).
  - Use `String.toArrayList(client_allocator)`: an owned `String` transfers its existing buffer and allocator without copying; a borrowed `String` is copied once into the client/worker allocator.
  - Enqueue `openDocument(uri, languageId, version, ownedText)` and transfer ownership. The service publishes it as an immutable document version and later frees it when that version is retired and no request retains it.
  - If `getValue` fails with `error.OperationWouldExceedHeapMemoryLimits`, do not start JSON for that document; report the condition. Do not fall back to a non-shareable snapshot.
- **On incremental change:** the editor sends `ModelContentChangedEvent.changes` directly. They are already ordered end-to-beginning, carry 1-based line/UTF-8 byte columns, `rangeOffset`/`rangeLength` and inserted text, and are safe to apply in sequence. The service applies them to its owned buffer and updates line starts. Only inserted text is copied.
- **On close:** the service retires the current version and its caches; live request fibers retain their own versions until they finish.
- **On flush/EOL change, version mismatch or allocation failure:** enqueue a `replaceDocument` command with a newly materialized owned buffer. A failed incremental sync must not leave a stale document silently.
- The editor model and the service document are never accessed by both threads at once.

### Why not share `TextModelSnapshot`

`TextModelSnapshot` is not a thread-shareable immutable buffer:

- it is a one-shot reader whose `_index`/`_eos` mutate during reads, not random-access text;
- `PieceTreeSnapshot` copies piece descriptors but lazily reads piece contents from the live `PieceTreeBase`, which must outlive it;
- there is no refcount or lock, so use from the worker races with editor edits or model teardown;
- `read()` joins new allocations rather than sharing the model's bytes.

The worker therefore never receives a snapshot. `getValue`'s `String` is the handoff source; one copy is made only when the result is borrowed. True zero-copy would require a new refcounted immutable snapshot type in the editor core, which is out of scope unless required later.

The transferred buffer keeps its originating allocator. That allocator must be thread-safe because the worker frees/reallocates on close or edit; this is the same requirement the current JSON client already has for cross-thread queue allocations. Tests use `std.testing.allocator` and assert no leaks/double frees.

### TUI call-site details

- Remove `MirrorTextModel`/`json_mirror` from the JSON path; symbol request gating checks `doc.json.uri != null`, not a mirror.
- Completion conversion must map the service's `textEdit` range (and kind, label details and sort/filter fields as available) to the TUI completion item, instead of hardcoding `.kind = .Text` and dropping ranges.
- Snippets are part of the upstream JSON selector (`json`, `jsonc`, `snippets`; comments allowed for jsonc/snippets). The current editor attaches only json/jsonc; Stage 8 fixes that inconsistency.

### Schema files are separate

The schema request service still loads schema documents referenced by `json.schemas` or `$schema` from `file:`/`http(s):` URIs. Those are not the edited JSON document, may not be loaded by the editor, and are cached with watched-file/config invalidation. Inline schemas from `json.schemas` are passed through configuration without any read.

## Schema requests, security and layering

- `JsonService` receives a `SchemaRequestService` interface (context, `getContent(uri)`, explicit errors, exposed by the concrete adapter's `.interface()`). It does no file or network I/O itself. `jsonLanguageService` remains portable and testable with a mock request service.
- The client/host implements the interface:
  - `file:`: decode with `std.Uri`/`src/vs/base/common/stdUri.zig` (percent decoding, Windows drive/UNC mapping, dot segments) and read the file. Do not use `base/common/uri.zig`'s `fsPath`, which preserves percent encoding. Preferring unsaved open schema text (upstream `workspace.openTextDocument`) is a documented gap unless an explicit main-thread content provider is added.
  - `http:`/`https:`: gate on `json.schemaDownload.enable` (default true), workspace trust (`WorkspaceTrustManagementService`; currently always trusted in this tree), and `json.schemaDownload.trustedDomains` with the upstream defaults. Known schema associations may be trusted as upstream does. A disabled or untrusted request returns a schema-resolve diagnostic and makes no network call. Do not introduce an ungated fetcher.
  - HTTP uses `RequestService` with `json.schemaDownload.*`/`http.proxy` settings and the existing transport seam for tests. `http.proxyAuthorization` is supported by `RequestService`; `http.proxyStrictSSL` is deliberately unsupported there and is documented as a gap.
  - Only `file`/`http`/`https` are supported; other schemes produce a schema-resolve diagnostic.
- The schema provider is constructed on the server thread with `server_io`. File reads and complete HTTP fetches run through `WorkerIo.workerCall(server_io, ...)` with `WorkerIo.backingIo(server_io)`; do not perform individual read/write syscalls on the server fiber. Each request has a 30-second deadline, and shutdown cancels/joins in-flight worker calls before `WorkerIo.deinit()`.
- Cache invalidation is driven by configuration changes and watched schema files, not a polling scan.

## Settings and diagnostic behavior

Read the actual contributed user settings, not internal server wire names:

- `json.validate.enable` (default true) controls diagnostics.
- `json.format.enable` and `json.format.keepLines` control formatting availability/`keepLines`; the service option maps to the internal `format.enable`/`keepLines.enable` fields.
- `json.maxItemsComputed` (default 5000) maps to the internal `resultLimit`; pass the value plus one so overflow is detectable.
- `editor.foldingMaximumRegions` and `editor.colorDecoratorsLimit`, scoped for `json` and `jsonc`, map to the internal folding/color limits plus one.
- `json.schemas` is forwarded as before.
- `json.schemaDownload.enable` and `json.schemaDownload.trustedDomains` gate HTTP fetches.
- `http.proxy` and `http.proxyAuthorization` are forwarded; `http.proxyStrictSSL` is not supported by `RequestService` and is documented.
- The internal `comments`, `trailingCommas`, `schemaValidation` and `schemaRequest` severities are server/service fields, not contributed user settings. Keep upstream defaults: jsonc comments ignored, jsonc trailing commas warning, json trailing commas error, schema validation/request warning. Expose test-only options; do not invent user-facing settings.
- Internal wire names such as `json.resultLimit`, `json.jsonFoldingLimit`, `json.jsonColorDecoratorLimit` and `keepLines.enable` are not settings to read from the configuration service.
- `json.trace.server` and the deprecated `json.colorDecorators.enable` are not used by the in-process service.

## Success criteria

- No child process, pipe, reader thread, server executable, LSP framing/type import or JSON-path UTF-16 conversion remains.
- The service never reads the edited JSON document from disk; deleted/renamed/unsaved documents still work from editor content.
- Open/change/close/configure never block the terminal thread; queries complete through the window dispatcher or a window-fiber await.
- JSON/JSONC/snippets editing works without Node, `lib/minecode` or generated assets, and starts lazily on first use.
- Syntax diagnostics, schema diagnostics, completion (including text-edit ranges), hover, formatting, document symbols and the other ported features work.
- Incremental UTF-8 synchronization (owned full buffer at open/resync, deltas after), schema associations/validation, limits, settings severities, cancellation and cache disposal behave as upstream.
- HTTP schema fetching is opt-in/trust-gated and never fires from an untrusted `$schema` URL.
- All ported upstream tests, including the vendored JSON Schema Test Suite, run under `zig build test` on Linux, macOS and Windows, with non-ASCII expectations adapted to UTF-8 and explicit Unicode coverage.
- The main binary contains the service; releases and CI have no JSON server asset or build step.
- `zig build check-workbench`, `zig fmt --check`, `git diff --check`, `zig build test --summary all` and the native CI matrix pass.
- Work is landed in reviewable stages; completion is not claimed until every stage and CI run is green.

## Scope

In scope:

- `vscode/extensions/json-language-features/server/src/**` behavior: document state, configuration, model cache, diagnostics, formatting limits, code actions and schema associations.
- The `json-language-features` client behavior needed in-process: language participants (`json`, `jsonc`, `snippets`), schema request gating/trust, setting mapping and file/HTTP schema loading.
- `vscode-json-languageservice` 6.0.0-next.4 behavior: parser/AST, schema service and validator, completion, hover, symbols, colors, folding, selection ranges, links, formatting, sorting, language status, validation and vocabularies.
- `jsonc-parser` 4.0.0-next.1 behavior: scanner, tree parser, visitor, edit/applyEdits, formatting and string interning.
- Native UTF-8 text document, service types and URI helpers.
- In-process client/worker integration, typed result delivery, cancellation and lazy activation.
- Build, release, CI, fixtures, docs and third-party notices.

Out of scope:

- LSP transport, LSP DTO/wire compatibility, capability negotiation, dynamic registration, push diagnostics, server process entrypoints and browser worker entrypoints.
- A refcounted zero-copy editor snapshot; the initial full-text handoff copies only when `getValue` is borrowed.
- `@vscode/l10n` bundles; the service emits upstream English strings.
- New TUI widgets for folding/colors/links/code actions. Existing TUI wiring stays; new service methods are direct-tested for future use.
- Extension-contributed `jsonLanguageParticipants`; the built-in `json`, `jsonc` and `snippets` participants are wired. Record this as a gap.
- Editing upstream submodules or changing the `vscode` pin.

## Upstream pins and source acquisition

| Component | Pin |
|---|---|
| VS Code server wrapper | `vscode/extensions/json-language-features/server` at `e31c2e52f563620846caab877103f630ea361b9c` |
| VS Code client behavior | `vscode/extensions/json-language-features/client` at the same commit (`jsonClient.ts`, `languageParticipants.ts`) |
| `vscode-json-languageservice` | `6.0.0-next.4`, commit `ba54161661e8e73b0ca1ba26c5b6bbf14ecd4f2e` |
| `jsonc-parser` | `4.0.0-next.1`, commit `6b7f476064b1c5b7d2d2a309ce97a4185d15b50c` |
| `vscode-uri` | `3.2.0`, the version resolved for `vscode-json-languageservice` (the server package declares `^3.1.0`; the lock resolves 3.2.0) |
| JSON Schema Test Suite | commit `f6fd52a0a95472e079cbfc6ef7f089702b80e045` (resolved from upstream devDependency pin `f6fd52a`) |

- Download external reference sources into a temporary/gitignored directory during implementation; do not commit upstream TypeScript or add submodules.
- Commit the Zig port, copied test fixtures and JSON Schema Test Suite data with source/license notes.
- Record pins, source map, the removed LSP boundary, UTF-8 adaptation, document-handoff contract and schema-trust gating in `docs/json-language-service-port.md` and the port README.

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
| `.../jsonLanguageService/server/{jsonService,languageModelCache}.zig` | upstream server state/logic, adapted to direct native calls; no I/O |
| `src/vs/workbench/services/language/common/jsonSchemaRequestService.zig` | file/HTTP schema provider, trust/download gating, proxy, cancellation |
| `src/vs/workbench/services/language/common/jsonLanguageClient.zig` | in-process client/worker, command queue, document handoff, typed results |
| `.../jsonLanguageService/**/test/*.test.zig`, `.../server/test/` | upstream behavior tests and new service tests |
| `.../jsonLanguageService/**/test/fixtures/` | upstream fixtures + JSON Schema Test Suite |

Reuse existing repository code:

- URI parsing/marshalling: `std.Uri` and `src/vs/base/common/stdUri.zig` for normalized keys, percent decoding and Windows/UNC paths. Add a local `schemaUri.zig`-style helper for `resolvePath` and vscode-uri-compatible relative resolution; do not rely on `base/common/uri.zig`'s `fsPath`.
- ECMAScript-compatible regex: `src/support/regexp.zig`/Oniguruma through a JS-compatibility adapter. Do not use the default `RegExp.init` syntax.
- HTTP schemas: `src/vs/platform/request/node/requestService.zig` in the client-owned schema provider; tests use its transport seam.
- `std.json` only for strict JSON configuration values that already exist; never for document/schema text.
- `src/vs/base/common/jsonEdit.zig` is not replaced or extended by this work.

## Regex compatibility

- Upstream patterns are ECMAScript regexes. Oniguruma's default syntax differs (for example `^`/`$` line anchors vs. string anchors, and `\d`/`\w`/`\s` ASCII behavior). Use an explicit JS-compatible syntax/option adapter and test it against the official JSON Schema Test Suite `pattern`/`patternProperties` cases.
- `regexp.initialize`/`uninitialize` mutate global Oniguruma state. Initialize once at process/test harness startup, never call `uninitialize` while workers or other tests may use regex, and keep regex access read-only after initialization.

## Implementation stages

### Stage 1 — Scaffolding and reference pinning

- Add the source-map/port document and reference licenses.
- Add package directories, test registrations and fixture paths; no behavior change yet.
- Add a `.gitignore` entry only if a local reference cache is used.

### Stage 2 — JSONC parser over UTF-8

- Port scanner over UTF-8 bytes: token kinds, scan errors, string escapes and surrogate handling. Offsets/lengths are UTF-8 byte counts.
- Decode `\uXXXX`/surrogate pairs to UTF-8. Unpaired surrogate escapes become U+FFFD, matching the existing Zig text parser precedent; document and test the divergence from JavaScript.
- Invalid raw UTF-8 in editor/schema content must produce a syntax/schema diagnostic (with replacement where needed), never a panic.
- Port fault-tolerant tree parser, `visit`, `parse`, `parseTree`, `getLocation`, `findNodeAt*`, `getNodePath`, `getNodeValue`, `stripComments`, `allowTrailingComma`/`disallowComments`/`allowEmptyContent`.
- Port edit/`applyEdits` and formatter (`tabSize`, `insertSpaces`, `eol`, `insertFinalNewline`, `keepLines`, ranges).
- Port string interning and all four upstream test suites, adapting only offset/range expectations for non-ASCII text.

### Stage 3 — Native UTF-8 types, text document and JSON AST

- Implement a native `TextDocument` that can adopt an owned growable UTF-8 buffer, with incremental `update`, `positionAt`/`offsetAt`, line starts, version and languageId. Positions are 0-based line and UTF-8 byte character.
- Define native service types only as needed (`Position`, `Range`, `Diagnostic`, severity enum, completion/hover/symbol/edit/color/folding/selection/link/code-action types). Do not port LSP types.
- Port the JSON AST, syntax errors, comments, locations, `getNodeFromOffset`, `getNodePath`, `getNodeValue`, `asSchema`, `newJSONDocument` using UTF-8 byte offsets.
- Add UTF-8/astral, BOM, CRLF, comment/trailing-comma, invalid-UTF-8 and lone-surrogate tests.

### Stage 4 — Schema engine and validator

- Port schema values with stable node identity and metadata side tables for `$originalId`, `$dynamicRefInfo`, `$anchorMaps` and anchors.
- Port `JSONSchemaService`: external/contributed schemas, folder-scoped associations, include/exclude glob matching, schema loading through the injected request service, unresolved/resolved handles, caching, dependency invalidation, `resetSchema`, combined schemas and `$schema` selection.
- Port resolution: `$ref`, `$id` scopes, embedded resources, anchors, drafts, vocabularies, `$recursiveRef`, `$dynamicRef` bookending, meta-schema vocabulary loading, circular refs and schema diagnostics.
- Port validation for drafts 4/6/7/2019-09/2020-12, including applicators, conditionals, `unevaluated*`, dependencies, formats and unsupported-feature warnings.
- Preserve JS number semantics: `1.0` satisfies `type: integer`, `multipleOf` uses the same floating-point behavior, `-0`, large values and enum/deep equality match upstream. Cover the official suite cases.
- Replace promise chains with synchronous service calls; worker request boundaries preserve observable async behavior.
- Port `schema.test.ts`, `jsonSchemaTestSuite.test.ts` and the vendored official suite harness. Schema text is UTF-8; parse-error offsets in messages are byte offsets.
- `validateContent` uses a service-owned monotonic counter for its temporary URI and a temporary schema registration that does not permanently mutate the active configuration.

### Stage 5 — Feature services

Port and test validation, completion, hover, document symbols, colors/color presentations, folding, selection ranges, links, formatting, sorting, language status, matching schemas, configuration/meta-schemas and vocabularies. All positions/ranges are UTF-8 bytes. Completion preserves `textEdit` ranges, kinds, label details and sorting/filter fields.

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
  - all commands enqueue without blocking; no `TextModelSnapshot` cross-thread use.
- `JsonService` receives explicit options: snippet support, hierarchical symbols, formatter enable, result/folding/color/edit limits, keepLines and defaults. No capability handshake.
- Rewrite `jsonLanguageClient.zig` as the in-process client:
  - `Client.start(allocator, worker_io)` starts a `ui.Worker(ServerCommand, Response)` whose thread owns the server-local `WorkerIo`; main never schedules on `server_io`.
  - Main posts commands over the worker channel; the server pump blocks in `receiveBatch`, applies notifications/cancellations, and spawns tracked request/validation fibers. Results are posted back with `postMessageOrDrop`, and the wake callback drives the window dispatcher.
  - Typed response port; window dispatcher (`attachWindow`, `dispatchResponses`); cancellable request fibers.
  - File/HTTP schema provider on the server thread via the injected `SchemaRequestService`; full fetches/directory walks use `WorkerIo.workerCall`, settings/trust/proxy updates.
  - `deinit` posts shutdown and calls `worker.terminate(worker_io)`; the server-thread root cancels/joins fibers and worker calls, runs teardown and `WorkerIo.deinit()` after the pump/fibers are gone, then the main thread joins the OS thread.
- Remove UTF-16 conversion from the JSON path:
  - incremental changes use `ModelContentChangedEvent.changes` (already end-to-beginning, 1-based line/UTF-8 byte columns, `rangeOffset`/`rangeLength`);
  - delete `MirrorTextModel`/`json_mirror`, `SymbolPositions`, `jsonColumnToEditorColumn` and `position_converter` from JSON editor, symbol, hover and formatting paths;
  - diagnostics, completion edits, hover ranges, symbols and formatting edits use columns directly.
- Convert editor/TUI call sites from raw `std.json.Value` results to typed callbacks; keep TUI-facing value structs and conversions in the adapter.
- Add service/client tests: document lifecycle, owned/borrowed handoff, non-blocking commands during a stalled schema fetch, document change while a request fiber is suspended in schema I/O (old version stays valid, result stale-checked), document file never opened, diagnostics, each provider, schema trust/settings, refresh, limits, ordering, cancellation, dispatcher thread, fiber formatting await, Unicode ranges, disposal/leaks.

### Stage 7 — Workbench settings and refresh

- Map the user settings listed above into `JsonServiceOptions` and the schema request policy.
- Apply settings when the lazily started client is created and on configuration changes; re-request diagnostics for open JSON documents after configuration/schema changes (no push diagnostics, no polling).
- Add tests for exact setting names, limit +1 semantics, format enable/keepLines, schema download/trusted domains, proxy forwarding and severity defaults.

### Stage 8 — Activation, build, release, CI, docs

- Replace the current path-based lazy Node activation with lazy in-process activation:
  - the workbench starts `Client.start(allocator, worker_io)` on the first `json`/`jsonc`/`snippets` document, keeping the existing `maybeStartJsonLanguageServer` activation point but running initialization on the window-fiber/window-dispatcher path and awaiting a server-ready event (no terminal-thread block);
  - preview starts the in-process client on demand for its file;
  - remove `json_server_available`, `json_server_path`, `JsonServerStart`, `owned_json_client`, the `.mjs` availability check and the `Client.start(..., "node", ...)` preview path;
  - fix the editor's current json/jsonc-only attach to include `snippets` (comments allowed for jsonc/snippets);
  - apply stored JSON configuration when the client starts.
- Remove the `json-server` build step, install path, release checks and Node bundle scripts.
- Remove `host/build-json-server.js`, `host/test-json-server.cjs` and host `build:json`/`test:json` scripts. Remove only `vscode-json-languageservice` from `host/package.json` if it is no longer used; do not remove `jsonc-parser`, `vscode-languageserver`, `request-light` or `vscode-uri`, which other bundled extensions still use. Regenerate the lockfile.
- Update CI/release workflows to stop building/checking `.mjs`; update `scripts/package-release.sh` to stop requiring it.
- Update `README.md`, `docs/usage.md`, `docs/design.md`, `docs/extensions.md`, `docs/extension-gallery-plan.md`, `docs/vscode-builtin-extension-status.md`, `THIRD_PARTY_NOTICES.md`, `AGENTS.md` (remove the JSON server CI asset requirement) and update the existing `docs/json-language-service-port.md`.
- Update `src/tui/workbench.test.zig` and any other tests that skip on `host/dist/jsonServer.mjs` or call `Client.start(..., "node", ...)`.

## Native API and data flow

- `Client.start` changes from `(allocator, node_path, script)` to `(allocator, worker_io)`; process helpers/fields are deleted. `worker_io` is the existing workbench `Io.Threaded` (or `std.testing.io` in tests).
- Document commands take an owned UTF-8 buffer on open/replace, deltas on change, and never wait; the service never reads the document URI.
- Async request APIs become typed (`requestDiagnostics`, `requestDocumentSymbols`, completion/hover handlers); raw JSON `ResponseHandler` and `parse*` methods are removed or replaced by conversions.
- `configure` takes native settings/schema values and enqueues without waiting.
- No LSP wire, DTO compatibility, capability handshake, install artifact or JSON-path UTF-16 conversion.
- Flow: editor (UTF-8 byte positions, owned text buffer/deltas) -> FIFO command/request channel -> worker `JsonService` -> language service -> typed response channel -> window dispatcher -> editor callback.
- Ownership: the server thread (inside `ui.Worker`) owns its `WorkerIo`, the pump, request fibers, injected schema request service, document buffers and schema caches. Main owns the deferred-response list, handler map, wake registration and window task state. Full text transfers on open/replace; delta text is copied. Async results are client-owned until the callback; pending work is canceled/joined before `WorkerIo.deinit()` and the OS-thread join. No global mutable state; the schema id counter and validateContent counter are service fields.
- No polling: results are event/queue-driven; debounce/cache cleanup use server-owned deadlines.

## Edge cases and failure modes

- UTF-8 byte offsets for non-ASCII and astral text; emoji count 4 bytes; editor columns are `byte + 1`.
- Lone surrogate escapes become U+FFFD; valid pairs decode to UTF-8. Invalid UTF-8 in schema content is a schema parse diagnostic; editor text is valid UTF-8.
- BOM, CRLF, empty documents, comments/trailing commas in JSON vs JSONC vs snippets, duplicate keys, deep nesting.
- Deleted/renamed backing file after open, unsaved/dirty content, untitled documents: service behavior depends only on handed text.
- `getValue` borrowed vs owned `String`, empty `String`, model-allocator ownership, `OperationWouldExceedHeapMemoryLimits`; full resync after flush/EOL change or version mismatch.
- Non-blocking commands behind a slow schema fetch; document updates while request fibers are suspended; cancellation and bounded shutdown; no terminal-thread wait.
- JS number semantics for integer checks, `multipleOf`, enum/deep equality, `-0` and large values; insertion-order properties.
- `$schema`, folder associations, glob include/exclude, multiple/inline schemas, relative/circular/missing/unreadable/remote refs, draft-03 unsupported.
- HTTP schema download disabled/untrusted/untrusted-domain, workspace trust, trusted-domain defaults, proxy forwarding, unsupported `proxyStrictSSL`; no ungated network request.
- Regex differences between ECMAScript and Oniguruma, documented and tested; global Oniguruma init/teardown ordering.
- Cancellation before/after work, canceled sync requests, late async results, configuration during pending work, deinit with pending requests, no callback after disposal.
- Formatting range/limits/keepLines/final newline, sort stability and JSONC comment preservation.
- Windows drive-letter file URIs, UNC paths, percent-encoded paths, case normalization and CRLF.
- `validateContent` isolation and monotonic temporary URIs.
- Allocation failures and cleanup under `std.testing.allocator`; transferred buffers freed exactly once; no use-after-free of caller arenas or window queues.

## Test plan

- Port all upstream `jsonc-parser` tests: `json.test.ts`, `edit.test.ts`, `format.test.ts`, `string-intern.test.ts`; adapt expected offsets for non-ASCII.
- Port all upstream language-service tests: `completion`, `documentSymbols`, `folding`, `formatter`, `glob`, `hover`, `links`, `parser`, `schema`, `selectionRanges`, `sort`, `stringify`, `vocabularies`, and the JSON Schema Test Suite harness with vendored `tests/`/`remotes/` and fixtures; use native UTF-8 types and direct calls.
- Add explicit Unicode tests: emoji/astral ranges, accents, combining marks, completion/hover/symbol/diagnostic ranges after non-ASCII text, lone-surrogate escapes, invalid UTF-8 and byte-length formatting/sort edits.
- Add document-handoff tests:
  - borrowed single-piece `getValue` String and owned multi-piece String;
  - empty document and `OperationWouldExceedHeapMemoryLimits`;
  - delete/rename the backing file after open; diagnostics and completion still work;
  - edit an unsaved/untitled document;
  - verify no file-open attempt for the document URI;
  - full open, incremental deltas, full resync and close ownership/leaks;
  - non-blocking open/change/close while the worker is stalled in a schema fetch;
  - formatting and other provider queries complete through the window-fiber/dispatcher path.
- Add schema-request tests: file URI mapping (Windows/UNC/percent), HTTP disabled/untrusted/untrusted-domain/allowed-domain, default trusted domains, proxy forwarding, cancellation/deadline and shutdown with an in-flight fetch.
- Add `JsonService` tests for documents, configuration, diagnostics, model cache, each feature, completion textEdit/kind, `validateContent` isolation and schema refresh.
- Add client/worker tests for FIFO ordering, async dispatch, cancellation, window-thread delivery, lazy activation, snippets selector, shutdown/leaks and no process dependency.
- Add WorkerIo server tests: main cannot schedule on `server_io`; channel wake and batch ordering lose no command; pump applies notifications/cancellations before spawned requests; request fibers are tracked; full HTTP/file work runs through `WorkerIo.workerCall` on the backing Io; lazy `Client.start` does not block the terminal; shutdown cancels/joins before `WorkerIo.deinit()`; the server-thread root owns deinit and main joins afterwards.
- Add regex compatibility tests for JS anchors and ASCII character classes against the official suite.
- Update editor/hover/workbench/client integration tests to `Client.start(allocator, worker_io)`, typed callbacks, owned text handoff and UTF-8 positions; remove every `.mjs` skip and JSON-path UTF-16 conversion.
- Register all new test files in `src/tests.zig`.
- Verification includes a static check that `TextModelSnapshot` is not used in the JSON path; it is not a unit test.
- Run the shared Linux/macOS/Windows matrix with no JSON-specific skips.

## Acceptance criteria

- [x] No child process, `.mjs`, JSON-RPC framing, separate server executable, LSP type import or JSON-path UTF-16 conversion exists.
- [x] The service never reads the edited JSON document from disk; deleted/renamed/unsaved documents still work.
- [x] Full text is handed once at open/resync using the correct borrowed/owned `String` rule; changes are applied as UTF-8 deltas; `TextModelSnapshot` is not shared across threads.
- [x] Open/change/close/configure and production queries never block the terminal thread; formatting uses the window-fiber await.
- [x] The JSON server reuses `worker_io`, runs a server-local `WorkerIo` on its own `WorkerIo.Thread`, and main never schedules on `server_io`; shutdown cancels/joins fibers, then calls `WorkerIo.deinit()` from the server-thread root before the OS-thread join.
- [x] JSON starts lazily on `json`/`jsonc`/`snippets` and works in a build with no `lib/minecode` and no Node.
- [x] Diagnostics (syntax + schema), completion (including textEdit ranges), hover, formatting, symbols, folding, selection, links, colors, code actions, sort and status behave as ported, with UTF-8 byte ranges matching editor columns.
- [x] Incremental UTF-8 sync, settings mapping, schema associations, download/trust gating, limits, refresh, cancellation and disposal behave as upstream.
- [x] Every ported upstream test, including the official JSON Schema Test Suite, passes; non-ASCII offset expectations are explicitly adapted and covered.
- [x] `std.json` is not used to parse document/schema text; its only new use, if any, is existing strict-JSON configuration values.
- [ ] `zig build`, `zig build test --summary all`, `zig build check-workbench`, `zig fmt --check` and `git diff --check` pass locally; CI is green on Linux, macOS and Windows (pending push/CI run).
- [x] Release/package/CI/docs contain no JSON server runtime asset; AGENTS.md and third-party notices updated.
- [x] Working tree contains only intentional changes.

## Assumptions and risks

- Network access is available during implementation to fetch pinned external sources/fixtures; committed fixtures make normal builds/tests offline.
- Oniguruma is the accepted regex backend through a JS-compatibility adapter; any semantic gap gets a compatibility translation and test, not a weakened test.
- The port is roughly 25–35k lines plus substantial ported tests; it must be staged and committed incrementally, with CI for the full matrix.
- UTF-8 offsets are a deliberate adaptation from upstream's JavaScript/LSP UTF-16 convention. Feature logic is offset-agnostic; the risk is a missed conversion or upstream test expectation, mitigated by explicit Unicode tests.
- Lone surrogate escapes become U+FFFD because Zig strings are UTF-8; JSON spec leaves such sequences' behavior undefined.
- One full-text copy is made only for borrowed `getValue` results; owned results transfer without copying. Zero-copy would require a refcounted immutable editor snapshot and is separate work.
- Transferred buffers keep their originating thread-safe allocator; tests use `std.testing.allocator`.
- Schema HTTP requests are gated and cancellable with a bounded deadline. If a transport ignores cancellation, shutdown waits only to that deadline and reports the failure; no terminal-thread block occurs.
- `http.proxyStrictSSL` and unsaved open-schema text are known gaps, documented rather than silently ignored.
- The server's `WorkerIo` is owner-thread confined: `WorkerIo.Thread` initializes, uses, and deinitializes it on the server thread, at a stable address, with all fibers joined first. Main-thread use of `server_io` would assert.
- The server reuses the workbench's `worker_io`, so its lifetime must outlive the joined JSON server; lazy activation creates the server only on first use.
- Slow schema fetches suspend their request fiber but not the server thread or terminal; CPU work runs on the server fiber.
- Extension-contributed JSON language participants are not ported; only json/jsonc/snippets are wired.
- Native typed calls replace LSP; protocol-only behavior is intentionally absent.
- Local verification must respect the machine limits: check free disk and memory with platform-appropriate tools, avoid parallel heavy builds, and use CI for the full matrix.

## Verification

```sh
zig build
zig build test --summary all
zig build check-workbench
zig fmt --check <changed files>
git diff --check
rg -n 'jsonServer\.mjs|build-json-server|zig build json-server|Client\.start\([^)]*node|host/dist/jsonServer\.mjs' src build.zig host scripts .github docs AGENTS.md
rg -n 'position_converter|utf16OffsetForColumn|TextModelSnapshot|json_server_path|JsonServerStart' src/vs/workbench/services/language src/vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig src/vs/editor/contrib/hover/browser/terminalHoverProvider.zig src/tui
rg -n 'vscode-languageserver' src/vs/workbench/services/language src/vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig src/vs/editor/contrib/hover/browser/terminalHoverProvider.zig
```

The shared Linux/macOS/Windows CI matrix must run the complete native test suite. Release verification:

```sh
zig build -Dgallery-extensions=true -Doptimize=ReleaseSmall -Donig-static=true
bash scripts/package-release.sh 0.0.0-dev linux-x86_64 dist
```
