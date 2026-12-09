# Port Markdown language features to a native Zig service

Status: **Phases 0–5 implemented; only terminal transfer boundaries remain documented.**
The initial deliverable (section-aware Sticky Scroll, Outline, breadcrumbs and
folding for Markdown) is implemented natively. The longer-term objective remains
the portable language-feature parity of VS Code's Markdown extension, without
requiring Node.js or an external language-server process.

### Implementation status (2026-12-03)

- [x] **Phase 0 — specification and harness.** Pinned the immutable revisions:
  `vscode-markdown-languageservice` 0.5.0 at
  `d9830a4e26dab1570aed9005188ff45d35845147`, `vscode-markdown-languageserver`
  0.5.0 at `2226f581e1aefc38fada39de42abef4f597cff8d`, plus the existing
  `markdown-zig` and VS Code pins. The source map, license notices, adaptation
  list and coverage ledger live in
  `src/vs/workbench/services/language/common/markdownLanguageService/README.md`.
  Fixtures are inline Zig ports of the upstream tests; no npm or Node runtime is
  needed for the service suite.
- [x] **Phase 1A — generic Sticky Scroll folding fallback.** The candidate order
  is restored to `outlineModel -> foldingProviderModel -> indentationModel`,
  with async `SyntaxRangeProvider` results, provider/registry invalidation,
  cancellation-by-serial, valid-empty-versus-absent semantics and tests for
  every default model, fallback and provider-registration change.
- [x] **Phase 1B — native Markdown structure.** Implemented the `markdown-zig`
  parser/token adapter, native table of contents, link-definition spans,
  document symbols, folding, a lazy typed worker client/server with per-version
  caching, workbench provider registration/lifecycle, and Outline + Sticky
  Scroll + folding integration tests. Inline markup, definitions and section
  ranges match the upstream fixtures that do not depend on the deferred slug
  parity.
- [x] **Phase 2 — document-local editing and navigation.** Implemented native
  document links, definitions, document highlights, smart selection ranges,
  path completions, exact GitHub/Unicode slugs and HTML `id` TOC entries, with
  shared provider registration and the `editor.action.openLink` terminal
  action. Resource-scoped settings gate path completions and occurrences
  highlighting. The two upstream workspace HTML-id link-provider cases were
  completed by the Phase 3 workspace index and the extended TOC.
- [x] **Phase 3 — workspace intelligence and diagnostics.** Implemented the
  worker workspace adapter, persistent per-resource workspace cache and lazy
  Markdown enumeration, workspace symbols wired into quick access, and the
  validation manager (stat/link state) published to `MarkerService` under the
  `markdown` owner. The existing filesystem watcher invalidates affected cache
  entries and revalidates dependent open documents; all upstream diagnostics
  tests pass.
- [x] **Phase 4 — references, rename and code actions.** Implemented and
  wired: references and rename providers, file-move link updates through the
  working-copy/bulk-edit lifecycle, and organize/extract/remove link-definition
  code actions. The `vscodeMarkdownLanguageservice.rename` follow-up and
  `markdown.links.openLocation=beside` are wired. The upstream-skipped
  cross-file path rename case remains unported by upstream.
- [x] **Phase 5 — remaining extension integration and release parity.**
  Implemented: hover, link opening/fragment parsing, paste-URL/copy-file
  utilities, extension-host document-link provider revival, copy/cut/paste and
  synthetic drop controllers, update-pasted-links with in-memory clipboard
  metadata, media/file paste/drop with destination generation and workspace
  file creation through bulk edit, the quick-pick chooser, and the extension
  test suites. Remaining boundaries are terminal capabilities: no OS file-drag
  source, text-only system clipboard formats, no restricted-mode trust service,
  and external renames surfacing as watcher create/delete events.
- [x] **Phase 5 gaps — file references, path-completion setting and paste
  snippets.** Implemented `markdown.findAllFileReferences` (server, async
  client request with owned results, workbench editor command),
  `markdown.suggest.paths.includeWorkspaceHeaderCompletions` through the
  resource-scoped path-completion request, and the resource-scoped
  `markdown.editor.filePaste.videoSnippet`/`.audioSnippet` settings in the
  native paste/drop provider path.

### Pinned upstream audit (VS Code 1.147.0)

This table classifies the upstream `markdown-language-features` extension
against the native port. "Ported" means the portable behavior and its upstream
tests are present in this checkout; it is not a parity claim for an excluded
area.

| Upstream area | Status | Evidence / remaining gap |
| --- | --- | --- |
| Portable source-editor language features (`src/languageFeatures/*.ts`, `src/client/*.ts`, language-server dispatch) | Ported | Document symbols, folding, links, definitions, highlights, completions, selection ranges, hover, diagnostics, references/rename, workspace symbols, link-definition code actions, file-move link updates, paste-URL/copy-file utilities, update-pasted-links, and `markdown.findAllFileReferences` all run through the native worker service and the shared workbench registries. The resource-scoped `markdown.suggest.paths.*` settings, including `includeWorkspaceHeaderCompletions`, and the paste/drop snippet settings are ported. |
| Preview (`src/preview/*.ts`, `media/*`) | Native preview subset only | Ported: dynamic/static side preview, toggle, refresh, show source, editor/preview scroll sync and the native Markdown renderer. Not ported: locked preview (`markdown.showLockedPreviewToSide`, `markdown.preview.toggleLock`), preview security selector (`markdown.showPreviewSecuritySelector`), `markdown.reopenAsPreview`/`markdown.reopenAsSource`, and webview-specific modules (`markdownEditorProvider`, protocol/RPC, rich links, media transfer, webview initial state, preview node equality, plugin webview runtime). The native preview is a terminal text projection, not a webview, so these are not claimed. |
| Rich Markdown editor (`markdown.editor.*`, `src/preview/markdownEditor*`) | Not ported | The `markdown.editor.*` cursor/navigation, selection, delete/line, smart-enter, suggest, rename, insert-link/image and table commands operate on the webview-based rich Markdown custom editor. The terminal has no rich-editor webview or its RPC/media bridge, so no native equivalent is claimed. |
| Packaging / extension API | Partially ported | `markdown.findAllFileReferences` is ported. `markdown.api.render` (an extension-command API that returns rendered HTML) is not ported: the native service exposes parsing/rendering internally but has no extension-host `executeCommand` result bridge. The built-in manifest/localization packaging remains the upstream extension manifest; no Node `out/extension.js` is built for Markdown language features. Packaged check (macOS arm64): with `PATH=/usr/bin:/bin` (no Node), `zig-out/bin/minecode --preview <file.md>` renders the Markdown document and the binary reports its version. |

Documented initial-milestone adaptations and deliberate gaps (full detail in
the service README):

- No LSP/JSON-RPC, serialized DTOs or Node runtime. The worker computes
  requests inline because the structural milestone has no workspace I/O;
  cancellation removes the window handler and drops the stale reply.
- Positions are zero-based UTF-8 byte columns; the workbench adds one at the
  editor boundary. Upstream uses UTF-16 LSP columns.
- The token adapter reconstructs only the markdown-it token subset consumed by
  the table of contents, document symbols and folding algorithms.
- Table-of-contents HTML `id` entries are ported; containing-notebook
  documents remain out of scope because the native workbench has no notebook
  document model.
- Link extraction covers inline/reference/definition/auto links and narrow
  HTML attributes. Definition selection ranges use the actual label start
  rather than upstream's line-start-plus-one span, which lands on indentation
  for indented definitions.
- GitHub/Unicode slug parity and the `markdown.*` settings used by the ported
  features are implemented; `markdown.api.render` and the rich-editor
  `markdown.editor.*` settings remain outside the port.
- The native service registers document symbols, folding, links, definitions,
  references, rename, highlights, completions, selection ranges, hover and
  code actions through the shared registries.

## 1. Motivation and gap at planning time

Minecode recognizes Markdown, highlights it using the upstream TextMate grammar,
and provides a native preview. Nevertheless, ordinary `#` / `##` / `###`
sections do not become sticky headers while their contents scroll. This is a
language-model gap, not a terminal rendering limitation.

VS Code's default `editor.stickyScroll.defaultModel` is `outlineModel`. Its
`StickyModelProvider` tries the outline model, then syntax folding ranges, then
indentation folding ranges. The built-in `markdown-language-features` extension
starts a language server that supplies Markdown heading symbols and section
ranges. A heading and its prose can have the same indentation, so an indentation
model cannot substitute for that information.

Recorded when the plan was written (Phase 1A/1B above supersede the sticky/root-provider rows):

| Area | Present behavior / evidence |
| --- | --- |
| Markdown language basics | Bundled grammar, language configuration and snippets; the explicit folding markers are `<!-- #region -->` / `<!-- #endregion -->`, not heading sections. |
| Markdown extension | `src/extensions/markdown-language-features/src/preview/previewManager.zig` implements the native preview manager. `zig-out/share/minecode/extensions/markdown-language-features/` contains the manifest and localization but no executable `out/extension.js`. |
| JS extension bundling | `host/build-builtin-extensions.js` bundles CSS, HTML, TypeScript and other upstream extensions, but not Markdown language features. |
| Document symbols | The shared registry and asynchronous `OutlineRequest` are implemented; Phase 1B adds the native Markdown symbol provider. |
| Syntax folding | `languageFeaturesService.zig` has a folding-range registry and `folding.zig` already uses `SyntaxRangeProvider`; Phase 1B adds the Markdown provider. |
| Sticky Scroll | At planning time `stickyScrollModelProvider.zig` skipped the syntax folding candidate and fell directly to indentation (fixed by Phase 1A). |
| Markdown parser | `build.zig.zon` already pins `markdown-zig`. `markdownTerminalRenderer.zig` uses its AST, heading depths and source positions and produces heading anchors. |
| JSON precedent | `src/vs/workbench/services/language/common/jsonLanguageService/` is an in-process native port (54 Zig files, 17,036 lines including tests in this checkout; another ~2,850 lines in its client/features/request-service glue). |

The Markdown extension could instead be bundled as Javascript. That would be
an alternative delivery mechanism, not the target of this plan. The native
approach is chosen to keep core document editing independent of the optional
extension host and reuse the existing native parser and service infrastructure.

## 2. Upstream sources and version discipline

The specification is the repository's pinned VS Code 1.147.0 checkout at
`e31c2e52f563620846caab877103f630ea361b9c`. Do not modify or bump that submodule.

| Reference | Version / role |
| --- | --- |
| `vscode/extensions/markdown-language-features/` | Extension activation, client workspace bridge, settings, commands and extension-specific integrations. Read its `CONTRIBUTING.md`. |
| [vscode-markdown-languageservice](https://github.com/microsoft/vscode-markdown-languageservice) | **0.5.0**; language algorithms, parser/workspace abstractions and tests. |
| [vscode-markdown-languageserver](https://github.com/microsoft/vscode-markdown-languageserver) | **0.5.0**; server state, configuration, document synchronization and feature dispatch. It delegates the language algorithms to the service. |
| `vscode/src/vs/editor/contrib/stickyScroll/browser/stickyScrollModelProvider.ts` and `stickyScrollProvider.ts` | Generic sticky model ordering, provider invalidation, scheduling and cancellation. |
| `vscode/src/vs/editor/contrib/folding/browser/syntaxRangeProvider.ts` | Existing syntax folding range computation and result sanitation. |
| `markdown-zig` | Existing package at `85bcc67eecc51253c75b0e92eddaedc6b2b2676d`; CommonMark + GFM AST and positions. |
| [Native JSON implementation](design.md#language-features-and-built-in-extensions) and [implementation README](../src/vs/workbench/services/language/common/jsonLanguageService/README.md) | Transport, ownership, scheduling and native type precedent. Use the actual current implementation when old plan text differs. |

The two Markdown npm versions and their release integrity hashes are in the
pinned `vscode/pnpm-lock.yaml`. Before porting, resolve the corresponding
immutable upstream source revisions from the published package/release history,
record the exact commits and test fixture provenance in a service README, and
verify the package versions against the lockfile. Do not use an unpinned main
branch as the specification. The exact source commits are now recorded in the
service README: `d9830a4e26dab1570aed9005188ff45d35845147` for the service and
`2226f581e1aefc38fada39de42abef4f597cff8d` for the language server. Preserve
relevant MIT license notices in the service and `THIRD_PARTY_NOTICES.md` when
importing source-derived tests or porting code.

Inventory upstream services, parser token requirements, dependencies, and tests
before implementing them. Keep a coverage ledger mapping each upstream file/test
to its port, intentional adaptation or pending integration. A green test suite
for a subset is not evidence of full parity.

## 3. Scope and architectural decisions

### In scope

- Heading/section structure, document and workspace symbols, syntax folding,
  selection ranges, link navigation, completions and document highlights.
- Markdown link definitions, definitions/references, diagnostics, rename and
  code actions, including link edits triggered by file/directory renames.
- Portable settings, activation, cancellation, workspace discovery, document
  changes and relevant commands from the pinned extension.
- Separate generic Sticky Scroll syntax-folding fix; benefit every language.
- Preservation of the native preview, including source/preview scroll sync.

### Not in the initial language service scope

- VS Code rich Markdown custom editor/webview DOM, browser rendering and plugin
  webviews, notebook rendering, chat-specific editor UIs. These are independent
  surfaces; existing native preview remains in place.
- A general HTML engine, arbitrary markdown-it plugins, or replacement of
  Mermaid/KaTeX integrations. If a portable language algorithm needs HTML link
  extraction, port its narrow behavior without a browser engine.
- Replacing the extension host, introducing an external LSP server, rewriting
  JSON service or changing unrelated extensions. Optional terminal preview
  helpers may still need Node; do not claim that all Markdown features are
  Node-free merely because the language service is native.

### Design rules

1. Native typed API, no LSP/JSON-RPC framing, capabilities negotiation, serialized
   DTOs or Node dependencies in the runtime. Port the behavior, not the wire.
2. Native UTF-8 byte offsets in the service, with a documented conversion at the
   one-based editor boundary; preserve half-open text ranges and upstream
   inclusive folding end-line semantics at the relevant provider boundary.
3. Use `markdown-zig` through a parser adapter that preserves the upstream
   `IMdParser` semantics. Do not parse headings with an expression in Sticky
   Scroll or reconstruct symbols from painted preview cells.
4. Inject workspace, cancellation and file/resource access contracts into the
   language core. Never import `src/tui/` from service code. No direct native
   file operations in the pure language algorithms.
5. Register features through the existing `LanguageFeaturesService` and other
   upstream-owned registries/services. If a required consumer or provider API is
   incomplete, implement that shared contract first; do not introduce a Markdown
   command or rendering bypass.
6. Reuse the JSON model of lazy activation, typed worker messages and immutable
   document snapshots. Do not copy its schema-specific types or I/O policy. Only
   extract genuinely shared infrastructure if required; keep any extraction a
   cohesive, behavior-preserving prerequisite commit.
7. No polling. Workspace/model/configuration/file events drive updates;
   window-dispatched completion drives the consumers. Preserve upstream
   debounce, ordering, cancellation and lifetime semantics.
8. No double provider registration on startup, restored tabs, or editor splits.
   The native implementation is the built-in Markdown language provider; do not
   also run the upstream built-in JS entry point. Continue to support explicitly
   installed third-party providers through normal registry precedence.

## 4. Proposed ownership and source layout

Mirror the external language service's actual source tree once the immutable
revision is obtained, just as the JSON port does. Names below designate proposed
owners, not a claim that all future files already exist or that every upstream
algorithm belongs in one file.

| Path | Responsibility |
| --- | --- |
| `src/vs/workbench/services/language/common/markdownLanguageService/README.md` | Source/revision map, licenses, documented adaptations and coverage ledger. |
| `.../markdownLanguageService/vscode-markdown-languageservice/src/` | Portable upstream service modules, native types, parser/workspace interfaces, table of contents, link analysis, caches, feature algorithms and upstream-shaped tests. |
| `.../markdownLanguageService/server/` | Port the upstream language-server state and request behavior to native calls; document ownership, immutable versions and feature orchestration. |
| `.../markdownLanguageClient.zig` | Lazy in-process worker client, typed request/result/notification transport, cancellation. |
| `.../markdownLanguageFeatures.zig` | Workbench-owned model attachment, provider registration, native type conversions, diagnostics and provider lifecycle, analogous to `jsonLanguageFeatures.zig`. |
| `.../markdownLanguageWorkspace.zig` / `markdownLanguageSettings.zig` | Injected workspace and configuration adapters; reuse existing resource, search, files and watcher services. |
| `src/extensions/markdown-language-features/src/` | Extension-owned activation/commands and portable client-side integration, mirroring upstream paths where appropriate; keep existing preview ownership. |
| `src/vs/editor/common/markdown/slugify.zig` | Shared GitHub slug semantics; correct remaining Unicode/duplicate-heading behavior using upstream tests before relying on it for editable link targets. |
| `src/vs/editor/contrib/stickyScroll/browser/` | Generic syntax folding model candidate and invalidation; no Markdown dependency. |
| Workbench composition / `src/tui/workbenchWindow.zig` | Bind services and window dispatcher at the existing ownership boundary only. No language algorithms, index state or periodic scans in the shell. |

Use the portable service APIs from the model/consumer paths; do not introduce a
new general-purpose host API. Tests mirror upstream basenames and directories;
register service suites through `src/workbench_tests.zig` (`src/markdown_language_tests.zig`)
and extension/TUI suites through `src/tui_tests.zig` (`src/markdown_extension_tests.zig`,
`src/tui/pasteDropHost.test.zig`). The layer roots are what `zig build test` runs.

## 5. Native document, parser and workspace model

### 5.1 Document and worker contract

Suggested worker commands: `openDocument`, `changeDocument`, `replaceDocument`,
`closeDocument`, `configure`, later `workspaceChanged`/`fileEvents`, typed
feature requests, `cancel`, and `shutdown`. Every request captures document
identity, version, relevant configuration/index generation and cancellation.
Response payloads own their data until the window dispatcher converts or
releases them.

- Activate from the first participating text model (including preview-restored
  documents when needed). The pinned extension's language IDs are `markdown`,
  `prompt`, `instructions`, `chatagent`, and `skill`. Match language selectors
  rather than checking only `.md`; apply to those IDs available in Minecode
  without enabling the unrelated chat UI. Match the upstream file discovery
  extension list from `src/util/file.ts` (`md`, `mkd`, `mdwn`, `mdown`,
  `markdown`, `markdn`, `mdtxt`, `mdtext`, `workbook`).
- Subscribe once per shared document/model, not per pane. Handle open, edits,
  flush/EOL changes, language switches, URI/save-as changes and final disposal.
  Untitled Markdown gets local features without requiring a file path.
- Obtain initial/full-resync owned text with the existing `getValue` /
  `String.toArrayList` boundary. Transfer through `ui.Transfer`; copy borrowed
  buffers once; never retain live `TextModel` or `TextModelSnapshot` pointers
  across threads. Send the existing ordered incremental deltas on edits.
- Own immutable document versions and cached parse results on the worker.
  Requests retain their versions; discard canceled/stale completions on the
  window. Resync on version gaps or failed deltas rather than returning stale
  structure. Respect model size limits and allocation errors.
- Start one worker lazily using `ui.Worker` / `WorkerIo.Thread`, with the shared
  backing I/O and a worker-local `WorkerIo`. Post FIFO commands without
  blocking; perform file discovery/read operations via `workerCall` in a
  cancellable request fiber. No scheduling on foreign-thread `server_io`.
- Dispatch asynchronous provider results using the window dispatcher; release
  all request-owned buffers on error or late response. Cancel pending work on
  feature/model/client disposal, unregister listeners, terminate worker and
  join in the existing owner order. No shutdown from within a live worker
  fiber. Verify with allocator and lifecycle tests.

### 5.2 Parser adapter and table of contents

Upstream accepts an injected parser; it is not necessary to reimplement
markdown-it. The current `markdown-zig` dependency exposes node kinds, heading
levels and positions (line, column, byte offset). Its renderer is not itself a
language service. Introduce a parser-facing adapter over the AST, independent
of the renderer and theme/layout code.

- Derive heading text, range, selection range, hierarchical depth, source
  order, section end and anchors, following the pinned service's behavior and
  fixtures. Handle ATX and Setext headings, skipped levels, duplicates, empty
  headings, embedded inline formatting, Unicode, LF/CRLF, EOF and malformed
  Markdown. Ignore heading-like text in fenced/indented code and other contexts
  according to actual upstream parser behavior. Compare nested blockquote/list
  headings explicitly; do not assume all AST heading nodes are equivalent.
- Derive link/reference definition tokens and exact editable spans from AST
  positions plus bounded source inspection where the AST has insufficient
  offsets. Preserve raw spelling and normalized identity; never use rendered
  text as a text-edit range. Test parser position behavior for multibyte text,
  entities, escapes, tabs and CRLF before converting it to editor ranges.
- Cache the parse and table of contents per immutable version. Keep heading
  range (selection) distinct from its full section range, which Sticky Scroll
  requires. Preserve lifecycle and invalidation across edits.
- Compare the existing `SlugBuilder`/`normalizeFragment` with upstream GitHub
  slugifier behavior. The current implementation is ASCII-lowercase oriented
  and preserves non-ASCII punctuation; fix tested differences once in the
  shared helper so preview anchors and language navigation agree. Do not
  conflate same-named sections in separate documents.
- Maintain a parser parity matrix against upstream tests. Any semantic adapter
  or parser deficiency must be explicit; prefer improving the adapter/dependency
  rather than introducing competing feature-specific Markdown scanners.

### 5.3 Workspace adapter (when workspace features are introduced)

The service must know about Markdown documents that are not open in the editor.
Unlike the JSON service's edited-document contract, cross-file Markdown features
need an injected workspace abstraction with document lookup, file discovery,
stat, directory enumeration and watch events.

- Open unsaved versions take precedence over disk. Closed files are loaded on
  demand through the existing file service/provider, not by opening editor tabs.
  Reuse URI identity, resource resolution, search exclusions and workspace root
  semantics; follow upstream Markdown file-discovery exclusions (including
  `node_modules`) instead of walking arbitrary directories.
- Build a lazy, bounded workspace index of headings, link definitions and link
  occurrences. Use upstream reverse-index/cache semantics where applicable;
  avoid a full workspace rescan for every keystroke. Initial discovery and
  parsing are cancellable, batched and off the window thread.
- Handle create/change/delete, rename, unsaved edit, language change, root
  addition/removal, configuration and file-provider changes via owner events.
  Track dependencies for revalidation and invalidate stale index generations;
  bound memory by upstream limits or documented measured adaptations.
- Resolve relative/absolute/fragment/reference links with URI identity, percent
  encoding, UTF-8, path case rules, Windows drive/UNC, workspace boundaries and
  configured preferred extension style. Support multiple roots and existing
  virtual providers where their contracts allow. Record remote/virtual scheme
  limitations rather than assuming every URI maps to a local file.
- Validation examines link syntax and relevant filesystem/workspace metadata;
  do not add HTTP URL fetching, execution of linked content, or side effects to
  read-only language requests. Follow existing trust and resource policies.

## 6. Delivery phases and acceptance

Each phase is an independently reviewable increment with upstream tests,
consumer integration and a documented scope. Use dependency-ordered atomic
commits; do not postpone all integration until the end.

### Phase 0 — establish the specification and test harness

- Resolve and record the upstream source revisions for the two 0.5.0 packages.
  Inventory exact source and test files and supported commands/settings.
- Set up a native service test root and a source map as described in section 4.
  Vendor only necessary fixtures with license/provenance. Provide a development
  oracle against the pinned TS implementation if useful; the shipped binary
  and normal Zig tests must not require npm or Node.
- Confirm parser position/feature coverage and existing registry contracts.
  Identify missing provider/consumer APIs (e.g. link spans, hover previews,
  workspace edit/file rename tasks) in the coverage ledger rather than
  declaring them complete merely because a type is defined.
- Record a reproducible Markdown Sticky Scroll baseline (see section 8) and a
  working non-Markdown sticky header control. Compare against the pinned VS
  Code editor using the same text and options.

**Exit:** immutable references and initial regression fixtures recorded;
parser/contract gaps identified; existing tests still pass. No unrelated
runtime changes.

### Phase 1A — complete generic Sticky Scroll folding fallback

This prerequisite can be delivered separately from the Markdown implementation.

- Port the missing candidate syntax folding provider from
  `stickyScrollModelProvider.ts` using `SyntaxRangeProvider`, including its
  validity/result handling and folding region limits. Restore the order
  `outlineModel -> foldingProviderModel -> indentationModel`; starting at a
  configured lower-priority model must not invoke higher-priority providers.
- Update both the direct model update path and asynchronous outline completion
  path; do not use indentation directly after an empty/invalid outline when
  a syntax provider can answer. Preserve a valid empty result versus an absent
  result in the same way as upstream.
- Bind registry and provider-change events, model/language/option changes and
  candidate cancellation to the existing sticky controller/provider lifecycle.
  An out-of-order or canceled folding response cannot replace a newer model;
  dispose requests/listeners on editor detach. Reuse the generic folding range
  sanitation and sticky region-to-tree conversion; no coupling to the rendered
  folding gutter or collapsed-state snapshot.
- Add test cases for every default-model selection, absent and empty outline,
  provider registration/removal, valid/empty/error folding result, late replies,
  cancellation, and indentation fallback. Existing outline, rendering and
  folding tests must remain green.

**Exit:** a fixture supplying only syntax folding ranges yields sticky scopes;
no Markdown special case anywhere in the sticky contribution.

### Phase 1B — native Markdown structure (first user-visible milestone)

- Implement the parser adapter, native model/cache and lazy typed client from
  section 5. Register Markdown document symbols through
  `document_symbol_provider`; preserve heading-to-section ranges and symbol
  nesting exactly as upstream. Implement document folding ranges for headings,
  regions, blocks and lists through `folding_range_provider`.
- Register the two providers and attach documents through the owning workbench
  service. Keep the native preview unchanged. Ensure provider availability or
  result changes cause existing Outline/Sticky Scroll/folding events to
  recompute; never require closing/reopening the editor.
- Port upstream table-of-contents, document symbol and folding tests; run them
  directly against UTF-8 native APIs. Exercise asynchronous request delivery
  through actual shared registries and editor contributions.
- Verify Outline tree, breadcrumbs, Go to Symbol in Editor and heading
  folding, including editing a heading level and revealing its section. Test
  both sticky model preferences and default viewport/max-line-count behavior.
  Folding range limits and user-configured folding strategy remain respected.

**Exit:** a Markdown document with nested headings has the same active sticky
section headers and transitions as upstream, symbols and folding work without
Node, and the same document remains correct after an incremental edit, split,
restore or close. Do not mark the full Markdown extension as ported yet.

### Phase 2 — document-local editing and navigation

- Port selection range algorithms (inline/block/section nesting), document
  links and link definitions, local link completion, definitions and document
  highlights. Use shared registry consumers and generic quick navigation.
- Resolve same-document fragment and reference links to exact locations,
  including duplicate heading slugs and duplicate reference definitions.
  Preserve insertion/replacement ranges and completion metadata; do not return
  only display text. Implement path completion and link destinations whose
  resolution needs directory/stat access via a minimal injected workspace
  adapter, then add workspace-wide completion in Phase 3.
- Apply relevant pinned settings such as `markdown.suggest.paths.enabled`,
  `markdown.occurrencesHighlight.enabled`, `markdown.links.openLocation` and
  `markdown.preferredMdPathExtensionStyle` with per-resource configuration
  semantics. Port only supported hover/media presentation paths through the
  existing hover/preview capabilities; document any remaining UI gap.
- Port corresponding upstream tests, marker-free local navigation tests and
  edit/cancel/version races. Verify that Markdown link syntax in code blocks
  or text that is not a real link does not trigger navigation.

**Exit:** local links, selection expansion, local definitions and completions
work from the regular editor while it remains responsive. Link edits and
navigation are validated on Unicode paths and text, not only ASCII fixtures.

### Phase 3 — workspace intelligence and diagnostics

- Complete the workspace adapter and lazy index from section 5.3. Prefer
  existing service contracts (`FileService`, workspace/search and model service,
  file watching and URI identity). Register the workspace symbol provider in
  the existing `WorkspaceSymbolProviderRegistry` in the workbench search
  contribution; reuse the shared Go to Symbol in Workspace path.
- Port cross-file definition/link resolution, workspace header completions and
  configurable validation for missing references, fragments, target files,
  duplicate/unused definitions. Preserve upstream ignored-link patterns,
  diagnostic codes/severity, ranges and messages. Drive diagnostics through
  `MarkerService` using a dedicated Markdown owner; never clear markers from
  JSON or a third-party provider. Respect `markdown.validate.enabled` and all
  pinned subsettings, including file-link fragment severity.
- Wire upstream invalidation/watch behavior and debounced diagnostics; changing
  a target heading or deleting/renaming a referenced file revalidates its
  dependents. Publish only current-version results and remove owned markers
  on disable/detach as appropriate to the upstream lifecycle.
- Test in-memory workspace fixtures plus real local filesystem integration:
  multiple roots, ignored directories, open unsaved text, path encoding,
  unavailable providers, external disk updates and workspace removal.

**Exit:** workspace symbols and cross-file links are correct for indexed open
and closed files, Problems updates after changes without a full rescanning loop,
and discovery/validation is cancellable and measured on a large repository.

### Phase 4 — references, rename and code actions

- Port upstream link/reference query algorithms, file references and rename
  preparation, heading/reference edits and rename link-target behavior. Use
  canonical link identity and the dependency index rather than searching for
  matching strings. Match upstream handling of duplicate headings, link styles,
  relative paths, extension style, escaped/encoded fragments and overlapping
  edits.
- Return native workspace edits through the existing shared edit/apply path;
  preserve version guards and undo/redo semantics. Add missing portable bulk
  edit or file event contracts in their upstream owners before wiring a feature
  that needs them. The language service computes proposed edits, not arbitrary
  file writes or editor mutations.
- Port link definition organization, extraction, unused/duplicate link fixes,
  references commands and `markdown.updateLinksOnFileMove.*` handling. Preserve
  upstream `never`/`prompt`/`always` behavior, file/directory include filters and
  confirmation/preview semantics rather than updating files unconditionally.
- Process file rename batches through the normal workbench file-operation
  lifecycle. Verify forward references, moved directory relationships and
  dirty-buffer precedence. Reject stale edits; do not silently retry a rename
  against changed content or overwrite unsaved edits.

**Exit:** upstream reference/rename/code-action fixtures pass, multi-file edits
apply through the shared editor/workspace mechanism, undo and cancellation
behave correctly, and file-move settings are honored.

### Phase 5 — remaining extension integration and release parity

- Audit portable extension-specific behavior in `src/languageFeatures/` and
  `src/commands/`: paste/drop URL/resource support, update links on paste,
  editor/workspace commands, context keys, configuration and supported media
  hover. Port the extension-side glue and relevant settings through the shared
  paste/drop/command/model contracts; preserve confirmation for operations
  creating files. Distinguish source-editor features from excluded rich-editor
  and browser/preview plugin functionality.
- Compare the coverage ledger with every pinned upstream feature/test. Review
  language IDs, file types, settings defaults, provider ordering, activation,
  errors, commands, lifetimes and release assets. Mark supported, adapted and
  deferred separately; no broad declaration of parity without evidence.
- Update `docs/design.md`, `docs/extensions.md`, `docs/usage.md`, `README.md`,
  and `docs/vscode-builtin-extension-status.md` as behavior is delivered. Record
  portable gaps and platform adaptations in the appropriate audit/terminal docs.
  Preserve all existing Markdown preview commands, images, themes and scroll
  synchronization.
- Verify packaged Minecode without a JS runtime on supported platforms. The
  release must not depend on a compiled upstream Markdown extension or installed
  language server for the native language features. Keep unrelated third-party
  extensions and optional preview helpers working.

**Exit:** the intended portable language-feature scope has end-to-end evidence
and no remaining implicit Node dependency; any excluded or unsupported surface
is explicitly documented rather than presented as ported.

## 7. Settings, lifecycle and feature wiring checklist

Use the pinned extension manifest and client/server defaults as the authoritative
settings inventory. Do not copy defaults from a newer npm release. Group the
settings according to ownership:

| Group | Owner / behavior |
| --- | --- |
| `editor.stickyScroll.*`, `editor.foldingStrategy`, folding limits | Shared editor options and contributions, unchanged by Markdown-specific code. |
| `markdown.suggest.paths.*`, `markdown.preferredMdPathExtensionStyle` | Native completion/link resolver. |
| `markdown.links.openLocation`, `markdown.occurrencesHighlight.enabled` | Existing navigation/highlight integration. |
| `markdown.validate.*` | Diagnostic configuration, severity, dependency invalidation, and Markdown-owned markers. |
| `markdown.updateLinksOnFileMove.*` | Workbench/extension file-operation glue and workspace edit policy. |
| `markdown.editor.*` | Audit each portable editor-specific setting; preserve existing preview and defer rich-editor-only settings explicitly. |

Configuration changes affect the right resource scope and only invalidate the
necessary state; refresh providers/diagnostics via owning events. Startup and
restored editors use the same activation path. For preview/diff/split/untitled
models test attachment, shared ownership and close ordering explicitly. Keep
regular document identities separate from virtual diff or unsaved resources.

## 8. Validation strategy

### 8.1 Sticky Scroll regression fixture

Use sufficient prose under each section so the top line scrolls past the heading
well before the next section. Example heading tree (each `...` denotes several
real lines, not a literal single line in the actual test):

```markdown
# Installation

...

## Requirements

...

### Dependencies

...

## Configuration

...

# Troubleshooting

...
```

Set Sticky Scroll enabled, default outline model, and a viewport tall enough for
three sticky rows within the 25% cap. Capture upstream at equivalent scroll
positions. Assert exact sticky line numbers/order from the genuine editor
contribution, not just that the provider returns a nonempty array:

- After scrolling into Dependencies, Installation / Requirements / Dependencies
  are the active section headers (when all have scrolled off the viewport).
- At the transition into Configuration, Requirements and Dependencies no
  longer belong to the visible section; Installation remains.
- At Troubleshooting, the previous top-level section is replaced. At EOF and
  short sections, match upstream range/candidate/push-out behavior.
- Edit `### Dependencies` to `## Dependencies` while scrolled within it and
  verify the changed hierarchy after the latest response. Add/remove a heading,
  collapse a region, switch the default model, disable/enable Sticky Scroll,
  close/reopen and use a split editor.
- Repeat for Setext, repeated titles, skipped heading depth, a fake heading in
  a fenced code block, Unicode and CRLF. Keep an existing JSON or other working
  outline case as a control and a folding-provider-only fixture as a generic
  fallback regression.

### 8.2 Test layers

| Layer | Examples / proof |
| --- | --- |
| Portable parser/service unit tests | Upstream fixtures and exact ranges, outline trees, folding, link operations, diagnostic codes and edits; UTF-8 conversion and parser edge cases. |
| Workspace/service tests | Fake workspace with explicit versions and injected file events; real temporary files for encoding, multi-root, rename and unsaved-buffer precedence. |
| Worker/client tests | FIFO open/change/query/close, transfer ownership and no leaks, resync, stale completion, cancellation, blocked file read while new edits arrive, teardown and repeat activation. |
| Provider integration tests | Actual shared registries; symbol/outline/folding consumers, marker service, navigation, completion edits, workspace symbols, multi-file edit and command integration. |
| Terminal/runtime tests | Installed binary, real scrolling and header cells, Outline/breadcrumb/fold updates, link navigation, edit/undo and preview synchronization. Run without Node on PATH as well as with the optional host active. |
| Cross-platform CI | Linux/macOS/Windows using native path/URI semantics, independent of OS line endings and incidental settings; record environment limits when a platform cannot be run. |

The focused `zig build test-markdown-language-service` step runs
`src/markdown_language_tests.zig`; the same suite is part of the unconditional
`zig build test` through `src/workbench_tests.zig`. The existing `zig build test-markdown` step covers
Markdown/TextMate tests and must continue to pass; do not confuse it with the
language service suite. Also run `zig build test-json` for shared runtime
changes and `zig build check-workbench` for ownership/import boundaries.

Measure before/after on the same large Markdown file and multi-file documentation
workspace: first symbol result, edit-to-sticky-refresh latency, parse reuse,
workspace index startup/update work, peak memory, and cancellation of obsolete
requests. Set regression thresholds from baseline evidence; no unbounded cache,
full document parse per rendered frame or repeated workspace enumeration per
local edit. A service unit test alone is not proof that an installed provider
is active or that Sticky Scroll works.

## 9. Estimated effort and risk

Relative estimates at the planning level (not committed dates or measured
implementation effort). Re-estimate after Phase 0, based on the pinned module
and fixture inventory and parser parity findings.

| Phase | Relative effort | Main risk |
| --- | --- | --- |
| 0: pin and inventory | Small | Exact source revision and fixture reproducibility. |
| 1A: sticky fallback | Small–medium | Async provider invalidation/cancellation; preserve all existing languages. |
| 1B: local structure | Medium | Worker/lifecycle bootstrap and exact heading/section ranges. |
| 2: local navigation | Medium | Raw link ranges, escaped text, slug parity, consumer gaps. |
| 3: workspace intelligence | Medium–large | File identity, unsaved state, index consistency and diagnostics. |
| 4: references and edits | Large | Correct cross-file identity, versioned edits, rename/file-move ordering and undo. |
| 5: final integration | Medium–large | Manifest/command parity, deferred UI boundaries and installed verification. |

The existing parser and JSON service transport make the initial milestone
smaller than writing either stack from scratch. Full Markdown language parity
is not merely a heading parser: workspace indexing and safe cross-file edits
are the major work. JSON Schema complexity is absent, but these workspace
semantics are a different source of risk. Total effort is likely below the
native JSON port, subject to the source/test inventory; no full-port line-count
estimate is claimed before that inventory.

**Recommendation:** begin with Phase 0, then independently land Phase 1A and
Phase 1B. At that point Markdown sticky headings, Outline and section folding
should work natively and provide value even if later workspace features are
staged across subsequent releases. Continue under the same architecture rather
than replacing the first milestone with a special-case sticky header parser.
