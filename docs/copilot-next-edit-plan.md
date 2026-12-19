# Copilot, GitHub authentication and next edit suggestions plan

**Status:** partially implemented on the `copilot-nes-plan` worktree
(2026-12-02). Phase 1 persistence/access, the terminal inline-completion and
inline-edit subset, and the language-server NES path are implemented and
tested; the upstream `inlineCompletions` controller/model/view port, live GitHub
verification and the remaining RPC surface are still open. Section 1.1 records
the exact implemented scope and deviations.
**Date:** 2026-12-02
**Upstream:** VS Code 1.147.0, `vscode/` pinned at
`e31c2e52f563620846caab877103f630ea361b9c`.
**Copilot provider:** the optional
[GitHub Copilot Language Server](https://github.com/github/copilot-language-server-release)
adapter. `docs/usage.md` currently pins `@github/copilot-language-server@1.574.1`;
`1.576.0` is the current release.
**Related:** [Copilot setup](usage.md#copilot-inline-completions) ·
[built-in extension status](vscode-builtin-extension-status.md) ·
[extension host](extensions.md) · [terminal UI](terminal-ui.md).

## 1. Summary

This is the first plan covering Copilot, GitHub authentication and next edit
suggestions (NES). The repository has no earlier Copilot or NES plan:
`docs/` contains operational documentation for the Copilot language-server
adapter, but no milestone list for the inline-completion architecture or NES.

The starting point differs from the usual assumption in two important ways:

1. **GitHub authentication is already partially ported.** The workbench has an
   Accounts menu, consent prompts, provider registration, session queries,
   sign-out and a bridge to the pinned `github-authentication` and
   `microsoft-authentication` extensions. What is missing is persistence
   (secrets and consent grants currently die with the editor process), the
   upstream service split, the remaining proposal methods, and live GitHub
   verification.
2. **The Copilot Language Server already supports NES.** It exposes
   `textDocument/copilotInlineEdit` separately from
   `textDocument/inlineCompletion`, with `didShowInlineEdit` feedback. NES does
   not require VS Code authentication; the language server owns its own
   device-flow sign-in. The missing pieces are in the editor (the upstream
   inline-completion/NES contribution is not ported) and in the adapter
   (NES is never requested, and inline-edit items are filtered out).

The proposed order is still authentication first, as requested. It is the
smaller phase, it removes a real user-visible limitation for every GitHub-backed
extension, and it is a prerequisite for any future native Copilot extension
integration. The language-server NES path does not wait on it.

> **Scope decision:** do not port `vscode/extensions/copilot` (the
> `copilot-chat` extension) as part of this work. It is 369,723 non-test lines
> of TypeScript before its many internal dependencies, and it targets chat,
> agents, language-model and telemetry APIs that this project intentionally
> defers. Copilot support stays with the optional official language-server
> adapter. Section 9 records what a native port would require if that decision
> is revisited.

### 1.1 Implementation status

Implemented in the terminal tree:

- `src/vs/platform/secrets/common/secrets.zig` plus the `0600` file backend
  `src/tui/secretStorage.zig`. `context.secrets` now survives restarts and
  values are zeroed on removal. Covered by unit and file-permission tests.
- `authenticationAccessService.zig` stores account-level extension grants in
  application storage; consent no longer expires with the editor process.
  `mainThreadAuthentication.zig` and `authenticationRequest.zig` use it.
- The workbench `AuthenticationService` owns the registered-provider table,
  activation, account enumeration and sign-out. The RPC bridge supplies the
  extension-host transport; the interactive consent and account-menu sign-in
  callbacks remain at the boundary.
- The inline provider registry moved from the RPC bridge into the portable
  `LanguageFeaturesService` (`inline_completions_provider`), with the provider
  contract in `src/vs/editor/common/languages/inlineCompletions.zig`.
- The portable model helpers
  `browser/model/singleTextEditHelpers.zig` (common-prefix removal, CRLF
  normalization, augment detection) and
  `browser/model/inlineCompletionIsVisible.zig` (cursor/prefix/subsequence
  visibility), `textModelValueReference.zig` (version snapshots, targets and
  length), `typingSpeed.zig` (session thresholds and average interval),
  `graph.zig` (directed graph and cycle removal),
  `inlineSuggestAlternativeAction.zig` (command identity) and
  `computeGhostText.zig` are ported with tests; the latter covers prefix,
  subword and smart-mode bracket-aware diffing, including preview-suffix
  parts (the upstream diff cache is deferred). The session applies the
  visibility rule before showing a completion. The inline-edit view kinds and the
  jump/accept tab decision are ported in
  `browser/view/inlineEdits/inlineEditsViewInterface.zig`.
- The command-palette actions `editor.action.inlineSuggest.trigger`, `.hide`,
  `.commit` and `.jump` are registered with upstream IDs, labels and
  categories; they drive the terminal session directly. A visible next edit
  publishes a line-aware status hint (including the provider display name from
  registration metadata) describing the Tab/Escape actions, and the session
  honors a provider's registration debounce delay, and
  the portable `InlineCompletionViewData` metrics (including long-distance
  fields) are ported with the view enums.
- Inline completions and next edits: `ghostText.zig` now supports
  range-anchored inline edits and Tab jump/accept; `inlineCompletionSession.zig`
  requests next edits after cursor moves (separate from the 200 ms completion
  debounce), filters completion/edit items, forwards rejection/EOL feedback and
  supports `jumpToPosition`.
- `host/copilot-inline/extension.cjs` requests `textDocument/copilotInlineEdit`
  for explicit (next-edit) triggers, sends `didShowInlineEdit`, maps edits to
  `InlineCompletionItem.isInlineEdit`, and forwards the rejection command.
  `host/test-fixtures/copilot-server.cjs` and `scripts/e2e/smoke/copilot-inline.e2e`
  cover accept, jump, reject, telemetry commands and undo without a live
  subscription.
- `docs/usage.md`, `docs/design.md`, `docs/terminal-ui.md`,
  `docs/extensions.md`, `docs/vscode-builtin-extension-status.md` and
  `README.md` describe the new behavior and the remaining limits.

Not implemented (deliberate remaining scope from the sections below):

- The upstream `inlineCompletions` contribution (controller/model/view tree,
  multi-item cycling, partial word/line accept, collapsed/side-by-side views,
  long-distance hints, provider option/model UI, full end-of-life telemetry).
  The existing terminal session/widget path is retained and extended instead.
- Moving the remaining interactive consent/account-menu sign-in callbacks out
  of the RPC boundary into a typed workbench UI service.
- Live GitHub sign-in/restart verification and the `authIssuers`, dynamic
  provider, challenge and MCP authorization RPC surface.
- Native Copilot extension port (still out of scope) and live signed-in
  Copilot subscription verification.

## 2. Goals and success criteria

The plan is complete when all of the following hold in an installed terminal
editor:

1. A GitHub account signs in through the standard Accounts UI (browser loopback
   or device code), survives an editor restart, and is reused silently by
   `vscode.authentication.getSession('github', ...)`.
2. `editor.inlineSuggest.enabled` gates ordinary inline completions; existing
   insert/replace, accept, dismiss and undo behavior keeps working through the
   ported upstream contribution instead of the bespoke bridge.
3. With a provider that returns inline edits, a NES suggestion is requested
   after a cursor/typing trigger, rendered as an inline diff at its target
   range (including ranges away from the cursor), accepted or rejected with the
   upstream commands, and reported to the provider
   (`didShowInlineEdit`, acceptance, rejection/EOL).
4. The Copilot language-server adapter requests NES through
   `textDocument/copilotInlineEdit`, maps edits to inline-edit items, and shows
   `github.copilot.nextEditSuggestions.enabled`-gated suggestions. The current
   deterministic fixture covers the full loop without a signed-in subscription.
5. `zig build`, `zig build test --summary all`, `zig build check-workbench`,
   `zig fmt --check` and `git diff --check` pass; `docs/design.md`,
   `docs/terminal-ui.md`, `docs/usage.md`, `README.md` and
   `docs/vscode-builtin-extension-status.md` describe the ported scope and the
   remaining browser-only omissions.

## 3. Current state

### 3.1 GitHub authentication

The portable auth stack exists but is split differently from upstream. The
upstream workbench service
(`src/vs/workbench/services/authentication/browser/authenticationService.ts`,
496 lines) owns the provider registry, declared providers, session queries,
account preference and events. `mainThreadAuthentication.ts` (766 lines) is the
RPC bridge. In this tree most of the service behavior lives in the bridge:

| Zig file | Lines | What it does | Upstream owner |
|---|---:|---|---|
| `src/vs/workbench/api/browser/mainThreadAuthentication.zig` | 309 | RPC methods, provider records, account queries, sign-in/sign-out, in-memory grants, activation | `mainThreadAuthentication.ts` plus `AuthenticationService` |
| `src/vs/workbench/api/browser/authenticationRequest.zig` | 236 | Consent request, scopes, `silent`/`createIfNone`/`forceNewSession`/`clearSessionPreference`, account choice | `mainThreadAuthentication.ts` prompt logic |
| `src/vs/workbench/services/authentication/browser/authenticationService.zig` | 17 | `getAccounts` de-duplication only | `AuthenticationService` |
| `src/vs/workbench/services/authentication/common/authentication.zig` | 13 | Account shape and a three-method service interface | `common/authentication.ts` |
| `src/vs/workbench/api/browser/mainThreadSecretState.zig` | 78 | `context.secrets` in memory; values are zeroed on removal | `platform/secrets` plus `MainThreadSecretState` |
| `src/vs/workbench/services/authentication/test/browser/authenticationService.test.zig` | 17 | One account-ordering test | 3,057 lines across the five upstream auth test files |

What already works:

- `$registerAuthenticationProvider`, `$unregisterAuthenticationProvider`,
  `$ensureProvider`, `$getAccounts`, `$getSession`, `$sendDidChangeSessions`
  and `$removeSession` are implemented; the last two reach the extension side
  through `ExtHostAuthentication`.
- Consent is enforced per extension, provider, account and exact scope set;
  scope escalation requires a new grant.
- The pinned `github-authentication` and `microsoft-authentication` extensions
  are bundled from the upstream submodule by
  `host/build-builtin-extensions.js` and can list accounts through the Accounts
  menu.
- The installed-editor tests cover denial, approval, scope isolation, silent
  escalation rejection and sign-out with a local provider
  (`host/test-fixtures/authentication/extension.js`).

What is missing or wrong:

- **Secrets are session-only.** The GitHub provider stores its tokens with
  `context.secrets`; after restart every account is signed out. Consent grants
  are also an in-memory list. `docs/usage.md` documents this limitation.
- **The service layering is inverted.** Provider/session/account logic and
  in-memory grants sit in `api/browser`, not in
  `workbench/services/authentication`. That makes the bridge the owner of
  policy and blocks a faithful dynamic-provider or MCP-auth follow-up.
- **Proposal methods are incomplete.** The generated main-thread protocol
  exposes `$waitForUriHandler`, `$showContinueNotification`,
  `$showDeviceCodeModal`, `$promptForClientRegistration`,
  `$promptForResourceClientSecret`, `$registerDynamicAuthenticationProvider`,
  `$setSessionsForDynamicAuthProvider` and
  `$sendDidChangeDynamicProviderInfo`; the bridge handles none of them. The
  extension-side challenge calls (`$getSessionsFromChallenges`,
  `$createSessionFromChallenges`) are likewise never made. Provider attributes
  (`supportsMultipleAccounts`, `resourceServer`,
  `supportedAuthorizationServers`, `supportsChallenges`) are accepted but
  ignored. The pinned `github-authentication` extension enables the
  `authIssuers`, `authProviderSpecific`, `authSessionAccountIcon`,
  `authSessionExpiration` and `notificationTelemetry` proposals.
- **Live GitHub is unverified.** `docs/vscode-builtin-extension-status.md`
  records local-provider coverage and a signed-out official Copilot server
  only. Browser loopback and device-code sign-in against github.com, session
  refresh and restart persistence have not been tested.

For the Copilot extension path, the main entry points are
`authentication.getAccounts('github')` and
`authentication.getSession('github', scopes, options)`; both already reach
implemented RPC methods. The real blocker for "sign in once" is persistence,
not missing session RPC.

### 3.2 Copilot integration

Copilot support is a custom extension plus a workbench bridge, not a port of
the upstream extension:

- `host/copilot-inline/extension.cjs` (186 lines) spawns the official language
  server, mirrors documents, requests `textDocument/inlineCompletion`, and
  registers the `GitHub Copilot: Sign In`/`Sign Out` commands. Authentication
  is the language server's own device flow; the adapter never calls
  `vscode.authentication`.
- `src/vs/workbench/api/browser/inlineCompletionSession.zig` (297 lines) is a
  terminal-specific provider orchestrator. It watches the active editor,
  debounces for 200 ms, asks providers in registry order, keeps the first
  item, renders it through the ghost-text widget, accepts the provider command
  on Tab, and cancels/dismisses on edits, cursor moves, focus loss, Suggest or
  tab changes.
- `src/vs/editor/contrib/inlineCompletions/browser/ghostText.zig` (122 lines)
  is a cursor-only content widget: inserted text at the cursor plus
  strikethrough for replaced text. Multi-line suggestions show the first line
  and a return marker.
- The bridge explicitly disables NES: it sends `includeInlineEdits: false`
  and skips every item where `isInlineEdit` is true
  (`inlineCompletionSession.zig:230` and `:260-262`).
- `docs/extensions.md` still lists inline completions as deferred with no
  terminal renderer, which is stale relative to the adapter; it also records
  upstream `vscode/extensions/copilot` as a manifest-scanner fixture, "not an
  activation target".
- The upstream extension is not bundled. `host/build-builtin-extensions.js`
  replaces the `copilot` output directory with the adapter bundle.

The current end-to-end test (`scripts/e2e/smoke/copilot-inline.e2e`) covers insert,
mid-line replace, multi-line first-line rendering, acceptance notification and
undo. It does not cover NES.

### 3.3 Upstream inline completions and NES

The pinned contribution is large and structured:

| Area | Files | Lines (production) | Notes |
|---|---:|---:|---|
| `browser/model` | 16 | 5,757 | item model, source, provider orchestration, ghost-text computation, typing speed, edit kinds |
| `browser/controller` | 5 | 972 | controller, commands, command IDs, context keys |
| `browser/view/inlineEdits` | 26 | 7,533 | inline-edit views, gutter indicator, long-distance hint, side-by-side, theme |
| `browser/view` (root) | 1 | 233 | `inlineSuggestionsView` |
| `browser/view/ghostText` | 1 | 702 | ghost-text DOM view |
| `browser/hintsWidget` | 2 | 613 | inline-suggestion hint widget and hover participant |
| `browser` (contribution root) | 5 | 467 | registration, accessible view, telemetry, structured log, utilities |
| tests | 12 | 3,334 | `inlineCompletions.test.ts`, `inlineEdits.test.ts`, layout/scroll/long-distance cases (plus test helpers) |

The current port covers about 419 production lines of that surface
(`ghostText.zig` plus `inlineCompletionSession.zig`) and no inline-edit path.
The useful infrastructure that does exist:

- `src/vs/editor/browser/widget/codeEditor/codeEditorContributions.zig` and
  `codeEditorWidgetTerminal.zig` support contribution factories and lifecycle
  phases; `editorPane.zig` creates per-tab controllers such as Suggest, Hover,
  CodeAction, CodeLens and Sticky Scroll.
- `src/vs/editor/common/languageFeatureRegistry.zig` already provides ordered
  provider selection, and `mainThreadLanguageFeatures.zig` keeps an inline
  provider registry, but it is private to the RPC bridge and
  `languageFeatures.zig` still lists inline completions as deferred.
- The terminal view has line decorations, view lines, glyph margin, content
  widgets, hover and quick input. The diff editor already paints inline
  deleted code with strikethrough and model-anchored view zones.
- The protocol table already contains the full inline-completion RPC surface
  (`$registerInlineCompletionsSupport`, `$provideInlineCompletions`,
  `$handleInlineCompletionDidShow`, `$handleInlineCompletionPartialAccept`,
  `$handleInlineCompletionEndOfLifetime`,
  `$handleInlineCompletionRejection`, `$freeInlineCompletionsList`, provider
  model/option change notifications). Only registration, provision, did-show
  and free are handled today.

### 3.4 Distribution: bundled auth, external Copilot

The authentication extensions are built from the pinned upstream sources under
`vscode/extensions/` by esbuild (`host/build-builtin-extensions.js`); they are
not vendored marketplace VSIXs. The slim-release inventory
(`src/vs/platform/product/common/galleryExtensions.txt`) omits only the four
qualified language-feature extensions, and
[the gallery design notes](design.md#open-vsx-gallery-and-slim-releases) record auth as "keep current
bundled integration".

Downloading the auth providers from Open VSX is technically possible but not
a drop-in replacement:

- Open VSX publishes
  [`vscode.github-authentication`](https://open-vsx.org/extension/vscode/github-authentication)
  1.95.3 (December 2024) and
  [`vscode.microsoft-authentication`](https://open-vsx.org/extension/vscode/microsoft-authentication)
  1.64.0-next (December 2021). Both are older than the pinned 1.147.0 sources;
  the Microsoft package is four years behind the pinned provider.
- A gallery package is an optional user installation, not a built-in. Moving
  auth there would make sign-in unavailable on first run/offline until the
  user opens Extensions and installs the provider, and would make deterministic
  auth tests depend on a live registry or a cached VSIX.
- The pinned providers exercise proposals (`authIssuers`,
  `authProviderSpecific`, `authSessionAccountIcon`, `authSessionExpiration`,
  `notificationTelemetry`) whose host support is versioned with this tree.
  An older gallery build is not the qualified combination.

For Copilot, Open VSX is not an option: `GitHub.copilot` and
`GitHub.copilot-chat` are not published there (both identifiers return 404),
and the official extension is Marketplace-only. The plan therefore uses the
official language server, which the user installs separately, plus the small
in-repo adapter. The adapter is not published as an extension and should not
be: publishing it would add a Minecode VSIX publishing pipeline that the
gallery plan explicitly avoids.

Consequences for this plan:

- Keep `github-authentication` and `microsoft-authentication` bundled from the
  pinned sources in Phase 1.
- Keep the Copilot adapter built from `host/copilot-inline`; keep the language
  server external and user-installed.
- If a later slim distribution wants auth on demand, treat it as a separate
  release-policy change: qualify a newer Open VSX package against the host,
  define offline/preinstall behavior, and update the gallery inventory and
  tests. It is not a prerequisite for this plan.

## 4. Phase 1 — finish the GitHub authentication port

Phase 1 keeps the existing behavior and closes the gaps. It is split so each
step can land independently.

### 4.1 Persistent secret storage

Create the portable secret-storage contract and file-backed implementation:

- `src/vs/platform/secrets/common/secrets.zig`: `ISecretStorageService`
  (`get`, `set`, `delete`, `onDidChangeSecret`) and a base service that owns
  key validation and change events. Mirror
  `src/vs/platform/secrets/common/secrets.ts`.
- A host backend under `src/tui/` (for example `secretStorage.zig`) supplied by
  `workbenchServices.zig`: one `0600` file under the data directory, written
  atomically (temporary file, fsync, rename), with extension/key namespacing,
  zeroing on delete, and no secret values in logs. State the deliberate
  adaptation from the OS keychain in the file header and `docs/extensions.md`.
- Wire `src/vs/workbench/api/browser/mainThreadSecretState.zig` to the service
  and delete its in-memory list. Preserve the `$getKeys`, `$getPassword`,
  `$setPassword`, `$deletePassword` and `$onDidChangePassword` contract.
- Add failure handling: unreadable/corrupt file starts empty without deleting
  it silently, read-only filesystem reports failure to the caller, concurrent
  writes serialize on the window dispatcher.
- Tests: restart persistence, empty and Unicode values, delete notifications,
  file permissions on POSIX, corrupt file recovery, write failure, and
  extension isolation. Add a host test that writes with one editor process and
  reads with the next.

The upstream desktop path uses keytar and the web path uses IndexedDB. The
terminal has no keychain dependency yet; the `0600` file is the documented
first implementation, and an OS-keychain backend can be added behind the same
contract later without touching the RPC bridge.

### 4.2 Persistent consent grants and the access service

Port `src/vs/workbench/services/authentication/browser/authenticationAccessService.ts`
(144 lines) to `.../browser/authenticationAccessService.zig`:

- `onDidChangeExtensionSessionAccess`, `isAccessAllowed` (tri-state),
  `readAllowedExtensions`, `updateAllowedExtensions`,
  `removeAllowedExtensions`.
- Persist `${providerId}-${accountName}` in application-scope storage with the
  upstream storage target and JSON shape. Keep product-trusted extensions
  separate from user-managed grants, as upstream does.
- Replace the `grants` list in `mainThreadAuthentication.zig` with this
  service. Revocation on sign-out, provider unregistration and account removal
  keeps the upstream ordering and events.
- Port the upstream access-service tests (`authenticationAccessService.test.ts`,
  481 lines) and the grant-related cases from
  `authenticationService.test.ts` (525 lines), adapted to the Zig storage
  service.

### 4.3 Move service semantics out of the RPC bridge

Port the workbench service contract and implementation into
`src/vs/workbench/services/authentication/browser/authenticationService.zig`
and `common/authentication.zig`:

- provider registration/unregistration, declared providers from the
  `authentication` extension point, `onDidRegisterAuthenticationProvider`,
  `onDidUnregisterAuthenticationProvider`, `onDidChangeSessions`,
  `onDidChangeDeclaredProviders`, `getProviderIds`, `getProvider`,
  `getAccounts`, `getSessions`, `createSession`, `removeSession`, `signOut`;
- account preference (`updateSessionPreference`, `getSessionPreference`), the
  `loginAccount` secret and the activation rule
  (`onAuthenticationRequest:<id>`);
- access checks through the access service and change propagation.

`mainThreadAuthentication.zig` becomes an RPC adapter over that service, and
`AuthenticationRequest` keeps the consent UI. `ManageAccountsAction` and the
Accounts menu consume the service instead of bridge fields. This follows the
repository rule to port the upstream owner and dependency direction rather than
leaving policy in the API adapter.

### 4.4 Complete or explicitly reject the remaining RPC surface

Handle each generated method with upstream semantics or an explicit
`UnsupportedAuthenticationOperation` and a documented reason:

- `$showContinueNotification`: implement if the pinned providers call it;
  otherwise reject.
- `$waitForUriHandler`: implement when the URI-handler authorization flow is
  supported. The pinned `github-authentication` extension's normal flows use
  its own loopback server plus `env.openExternal`; this method belongs to the
  issuer flow in `extHostAuthentication.ts`.
- `$showDeviceCodeModal`, `$promptForClientRegistration`,
  `$promptForResourceClientSecret`, dynamic providers, and the extension-side
  challenge calls (`$getSessionsFromChallenges`,
  `$createSessionFromChallenges`) are the `authIssuers`/MCP surface. Keep them
  out of the first milestone, but return clear unsupported errors and record
  the decision in `docs/extensions.md`.
- Honor `supportsMultipleAccounts` in provider records and account selection,
  and pass `supportedAuthorizationServers` through for GitHub Enterprise
  discovery. Add a test for two accounts under one provider and for a
  GitHub Enterprise authorization server if the pinned extension exercises it.

### 4.5 Verify live GitHub authentication

Verification is a deliverable, not a manual afterthought:

1. Existing fixture e2e: denial, approval, scope isolation, silent escalation
   rejection, sign-out and account listing stay green.
2. Live github.com on the current platform: browser loopback sign-in and
   device-code sign-in (`"github-authentication.preferDeviceCodeFlow": true`),
   scope prompt text, account switch, sign-out, and error/cancel paths.
3. Restart with a signed-in account: `getSession(..., { silent: true })`
   returns the stored session without a prompt; `getAccounts` lists it; a
   changed scope still prompts. Record the exact server version and platform in
   `docs/vscode-builtin-extension-status.md`.
4. Use the Copilot adapter's `getAccounts`/`getSession` shape as the acceptance
   probe, even though the adapter presently signs in through the language
   server.

A live network run is opt-in and must not be part of deterministic CI. Record
its result in the status document and keep the fixture path in CI.

## 5. Phase 2 — port the inline completion contribution

The goal is to replace the bridge-owned session and cursor-only ghost widget
with the upstream architecture. The RPC bridge transports provider calls; the
editor contribution owns trigger policy, merging, visibility, acceptance and
rendering.

### 5.1 Provider contract and transport

- Add `src/vs/editor/common/languages/inlineCompletions.zig` with the portable
  item/list/provider contracts (`InlineCompletionItem`, `InlineCompletionList`,
  `InlineCompletionContext`, provider result and trigger kind) and the
  `IInlineCompletionsProvider` contract.
- Add `inlineCompletionsProvider` to
  `src/vs/editor/common/services/languageFeaturesService.zig` (the upstream
  `ILanguageFeaturesService` field) instead of keeping a private registry in
  `mainThreadLanguageFeatures.zig`. The bridge registers transport-backed
  providers with the handle, selector, supports-events flag and metadata
  (`yieldTo`, `groupId`, `displayName`, `debounceDelayMs`, `excludes`).
- Move request/debounce/cancel/merge/free orchestration into the editor model
  and source (Section 5.2). `inlineCompletionSession.zig` shrinks to the RPC
  mailbox: it starts/finishes requests, maps JSON items, reports shown/partial
  accept/rejection/EOL, and frees lists. It must not choose the active editor,
  scan providers or decide visibility.
- Preserve `handleDidShowCompletionItem`, partial acceptance, `commands` on the
  list, snippet-text handling, cancellation, list disposal and the
  `$freeInlineCompletionsList` lifetime rule.

### 5.2 Model and controller

Port, with upstream file names and structure:

- `browser/model/inlineSuggestionItem.zig`,
  `inlineCompletionsSource.zig`, `inlineCompletionsModel.zig`,
  `provideInlineCompletions.zig`, `computeGhostText.zig`,
  `inlineCompletionIsVisible.zig`, `typingSpeed.zig`, `editKind.zig`,
  `suggestWidgetAdapter.zig`, `textModelValueReference.zig`,
  `changeRecorder.zig`, `graph.zig`, `singleTextEditHelpers.zig` and
  `InlineSuggestAlternativeAction.zig`.
- `browser/controller/inlineCompletionsController.zig`,
  `commands.zig`, `commandIds.zig`, `common.zig` and
  `inlineCompletionContextKeys.zig`. Register the controller as an editor
  contribution through the existing
  `codeEditorContributions`/`editorPane.zig` per-tab controller path, with the
  upstream `Eventually` instantiation.
- `browser/inlineCompletions.contribution.zig` registers the actions, context
  keys, keybindings, hover participant and accessible view. Keep IDs, labels,
  `when` clauses and keybindings equal to upstream, including the Tab commit
  precedence when the Suggest widget is closed and the editor accepts a
  completion.
- Settings: register the ported `editor.inlineSuggest.*` defaults in the
  editor-options/configuration layer (`enabled`, `showToolbar`,
  `syntaxHighlightingEnabled`, `suppressSuggestions`, `suppressInSnippetMode`,
  `minShowDelay`, the experimental flags, `fontFamily` and the `edits.*`
  group). `editor.inlineSuggest.enabled` must stop being an unregistered
  string lookup.
- Telemetry and structured logging become no-ops or local log events; do not
  invent an analytics pipeline.

`renameSymbolProcessor.ts` (587 lines) depends on the rename provider. Port it
after acceptance works; if the rename path is not ready, document the deferred
behavior and keep the acceptance itself unchanged.

### 5.3 View

Replace `ghostText.zig` with the upstream-shaped view:

- `browser/view/ghostText/ghostTextView.zig` (port of `ghostTextView.ts`) and
  `browser/view/inlineSuggestionsView.zig` (port of
  `inlineSuggestionsView.ts`), rendered on the existing `ui` nodes.
- Keep upstream widget lifecycle, layout decisions, cursor/scroll reveal,
  visibility rules and decoration classes. The terminal adapter owns cell
  geometry, clipping and theme resolution.
- The hints widget (`inlineCompletionsHintsWidget.ts`, 613 lines) is a DOM
  toolbar. Implement the portable hint/action state and render it through the
  existing status/hint affordance, or omit the toolbar with a specific
  terminal limitation recorded in the file header and
  `docs/terminal-ui.md`. Do not replace it with an invented command table.
- Port the hover participant on the existing hover infrastructure. The
  accessible view can be deferred if the ported accessible-view registry does
  not exist yet; state the deferred scope.

### 5.4 Tests and exit criteria

- Port the 12 upstream test files, adapting browser editor fixtures to the
  existing `TestModel` harness (`src/vs/editor/test/common/port/testSupport.zig`)
  and the terminal editor-view test patterns, keeping the upstream test names
  beside Zig names in comments. At minimum:
  `inlineCompletions.test.ts`, `ghostTextView.test.ts`,
  `computeGhostText.test.ts`, `suggestWidgetModel.test.ts`,
  `editKind.test.ts`, `graph.test.ts`, `getSecondaryEdits.test.ts`,
  `renameSymbolProcessor.test.ts` (when that lands) and the layout/scroll
  reveal cases that still apply.
- Add editor contribution tests for auto-trigger debounce, manual trigger,
  provider merging/failure isolation, Tab/Escape/partial accept, undo,
  suggestion suppression while Suggest is open, and disposal of pending
  requests.
- Keep `scripts/e2e/smoke/copilot-inline.e2e` green as an integration test.
- Exit: the current Copilot behavior is preserved through the new pipeline;
  provider events drive requests without polling; no bridge-owned feature
  policy remains.

## 6. Phase 3 — inline edits (NES)

Phase 3 adds the `isInlineEdit` path. The model and view decisions are portable;
the terminal substitutes cells and retained overlays for the browser DOM.

### 6.1 Model

- Port `model/inlineSuggestionItem.ts` `InlineEditItem` and `editKind.ts`
  handling: `isInlineEdit`, `showRange`, `showInlineEditMenu`,
  `jumpToPosition`, `uri`, `action`, `displayLocation`, `supportRename`,
  `warning`, `correlationId`.
- Port the inline-edit state in `inlineCompletionsModel.ts`: the
  `kind: 'inlineEdit'` state, `nextEditUri`, `cursorAtInlineEdit`,
  `tabShouldJumpToInlineEdit`, jump, preserve/updated edits
  (`SingleUpdatedNextEdit`), rejection tracking and end-of-life reasons.
- Port `view/inlineEdits/inlineEditsModel.ts`,
  `inlineEditsViewProducer.ts`, `inlineEditWithChanges.ts` and
  `inlineEditsViewInterface.ts` so the view receives the same
  `InlineEditWithChanges` records as upstream.
- Request context: send `includeInlineCompletions` and `includeInlineEdits`
  independently (the proposal context), keep the upstream debounce and
  cancellation, and preserve the distinction between ghost text and inline
  edits when re-showing after undo.

### 6.2 View and terminal rendering

Port the decision logic of `view/inlineEdits/inlineEditsView.ts` and its
views (`inlineEditsInsertionView`, `inlineEditsDeletionView`,
`inlineEditsLineReplacementView`, `inlineEditsWordInsertView`,
`inlineEditsWordReplacementView`, `inlineEditsCollapsedView`, `jumpToView`) and
the gutter indicator/menu. Render on the terminal through a retained overlay
anchored by view line geometry:

- The suggestion must not modify the model. Inserted text and struck-through
  deleted text are painted from the view's cell geometry; the document changes
  only on acceptance through the normal undo stack.
- Support multi-line and off-cursor ranges, word-level replacement, line
  replacement, deletions, collapsed rendering for oversized edits, and the
  viewport clipping/scroll behavior of the editor view. Reuse the existing
  line-decoration/view-line renderer where the upstream view uses decorations.
- The gutter indicator uses the existing glyph-margin cell and a registered
  accept/reject menu (quick pick or inline actions), preserving upstream menu
  entries and context keys.
- Long-distance suggestions use a hint/status affordance when the target is
  outside the viewport; port the placement decision, not the DOM widget.
- Omit `inlineEditsSideBySideView.ts` (browser layout plus an embedded diff
  editor), `debugVisualization.ts` and the new-user onboarding, and document
  the omission in the file headers, `docs/design.md` and
  `docs/terminal-ui.md`. The inline layout is the supported terminal mode.
- Register the `inlineEdit.*` theme colors from
  `view/inlineEdits/theme.ts` and map them to cell backgrounds, strikethrough
  and gutter colors. Reuse the existing color registry and theme resolution.

### 6.3 Commands, settings and keybindings

- Port the actions and command IDs:
  `editor.action.inlineSuggest.trigger`, `.commit`,
  `.commitAlternativeAction`, `.hide`, `.showNext`, `.showPrevious`,
  `.acceptNextWord`, `.acceptNextLine`, `.toggleShowCollapsed` and `.jump`.
- Port the context keys (`inlineSuggestionVisible`,
  `inlineSuggestionAlternativeActionVisible`,
  `inlineSuggestionHasIndentation`,
  `inlineSuggestionHasIndentationLessThanTabSize`, `cursorAtInlineEdit`,
  `inlineEditIsVisible`, `tabShouldJumpToInlineEdit`,
  `tabShouldAcceptInlineEdit` and the rest used by the commands and `when`
  clauses).
- Register the `editor.inlineSuggest.edits.*` settings (`allowCodeShifting`,
  `showLongDistanceHint`, `longDistanceHintContextLineCount`,
  `renderSideBySide`, `showCollapsed`) with upstream defaults and validation.
  The pinned upstream internal option `edits.enabled` is not a registered
  setting in this version (it is an internal default of `true`); keep the
  internal option and do not invent a setting ID. In the terminal,
  `renderSideBySide` retains its values but always resolves to the inline
  layout; document that consequence.
- Keep Tab/Escape precedence with Suggest, snippets and the ported keybinding
  service. No TUI-only shortcut may bypass the registered action.

### 6.4 Tests

- Port `inlineEdits.test.ts` (241 lines), the applicable
  `longDistanceWidgetPlacement.test.ts` cases (297 lines), and the inline-edit
  cases from `inlineCompletions.test.ts`; adapt browser placement assertions
  to terminal cell geometry.
- Add terminal tests for multi-line insertion, deletion, word replacement,
  off-cursor target, collapsed mode, jump then accept, reject notification,
  partial accept, undo, viewport clipping and scroll.
- Add a keybinding test proving Tab jumps/accepts only when the context keys
  say so and does not steal Tab from Suggest or snippets.

## 7. Phase 4 — Copilot language-server NES

### 7.1 Capability spike

Before changing the adapter, verify the pinned server:

1. Confirm `textDocument/copilotInlineEdit`, `didShowInlineEdit` and the
   `github.copilot.didIgnoreNextEditSuggestionItem` command exist in
   `@github/copilot-language-server@1.574.1`.
2. Capture request/response samples for insertion, deletion, word replacement,
   line replacement, off-cursor and multi-edit responses, including
   `cacheTelemetryContext`.
3. If the method is absent or not usable, bump the documented pin to a
   verified release (`1.576.0` at the time of writing) and update
   `docs/usage.md` and the status document. Do not silently keep an unverified
   pin.

The result decides whether Phase 4 ships with the existing adapter or waits for
a version bump; Phases 1–3 do not depend on it.

### 7.2 Bridge changes

- Send `includeInlineEdits: true` when the editor requests inline edits (the
  context field already exists in the request) and stop discarding
  `isInlineEdit` items.
- Map the inline-edit item fields (`range`, `insertText`, `command`,
  `showRange`, `jumpToPosition`, `displayLocation`, `showInlineEditMenu`,
  `uri`, `action`, `correlationId`) and forward the upstream notifications:
  `$handleInlineCompletionDidShow`,
  `$handleInlineCompletionPartialAccept`,
  `$handleInlineCompletionRejection`,
  `$handleInlineCompletionEndOfLifetime` and `$freeInlineCompletionsList`.
- Support list-level `commands`; keep the existing acceptance command
  execution path.
- Remove the session's `includeInlineEdits: false` and `isInlineEdit` skip
  together with the Phase 2 refactor; do not leave a second path.

### 7.3 Adapter changes

Extend `host/copilot-inline/extension.cjs`:

- Request `textDocument/copilotInlineEdit` with
  `{ textDocument: { uri, version }, position }` when the editor requests NES,
  using the same document mirror and cancellation. Do not call it on every
  keystroke: port the editor-side trigger policy and let it request.
- Map `edits` to inline-edit items. Each edit carries `text`, `range`,
  optional `textDocument`, `requestedLanguageId`/`targetLanguageId` and
  `command`; preserve the `command` for acceptance telemetry and send
  `textDocument/didShowInlineEdit` with the shown item and `viewKind`.
- Map rejection/discard to the documented `github.copilot.didIgnoreNextEditSuggestionItem`
  command, and send `textDocument/reportCachedInlineEdit` only when the server
  supplies `cacheTelemetryContext` (defer the cached-edit lifecycle if the
  first milestone does not surface it).
- Gate requests with `github.copilot.nextEditSuggestions.enabled` (and pass the
  related settings through `workspace/didChangeConfiguration` where the server
  consumes them). Keep `github.copilot.enable` language gating for ordinary
  completions.
- Keep authentication in the language server. The adapter does not exchange
  GitHub tokens itself and does not depend on Phase 1; if a future server
  version accepts the editor's GitHub session, that is a separate change.

### 7.4 Tests

- Extend `host/test-fixtures/copilot-server.cjs` with deterministic NES
  responses, assertion of the request version/position, `didShowInlineEdit`,
  acceptance command, rejection command and cancellation.
- Extend `scripts/e2e/smoke/copilot-inline.e2e`: cursor move produces an inline edit,
  Tab jumps/accepts, Escape rejects, undo restores the original text, and the
  server receives the expected notifications. Keep the existing completion
  scenario.
- Add a signed-out official-server test for initialization/status only, as
  today. A signed-in subscription run is manual and recorded in the status
  document.
- If `copilotSuggest` (unified suggestions) is adopted later, add it as a
  separate change; do not replace the two verified methods in this plan.

## 8. Work breakdown

| Phase | Deliverable | Primary files | Tests |
|---|---|---|---|
| 1a | File-backed secret storage | `src/vs/platform/secrets/common/secrets.zig`, `src/tui/secretStorage.zig`, `mainThreadSecretState.zig` | restart/permissions/failure tests |
| 1b | Persistent grants and access service | `workbench/services/authentication/browser/authenticationAccessService.zig` | ported upstream access tests |
| 1c | AuthenticationService layering | `workbench/services/authentication/{browser,common}`, thin `mainThreadAuthentication.zig` | ported service tests |
| 1d | Remaining RPC decisions and live verification | `mainThreadAuthentication.zig`, `authenticationRequest.zig`, status docs | fixture e2e plus recorded live run |
| 2a | Provider contract and transport | `editor/common/languages/inlineCompletions.zig`, `services/languageFeaturesService.zig`, `languageFeatures.zig`, `mainThreadLanguageFeatures.zig`, `inlineCompletionSession.zig` | bridge/provider round-trip tests |
| 2b | Model and controller | `editor/contrib/inlineCompletions/browser/{model,controller}`, `inlineCompletions.contribution.zig` | ported model/controller tests |
| 2c | Ghost-text view | `browser/view/ghostText`, `inlineSuggestionsView.zig`, `hintsWidget` | ported view tests |
| 3a | Inline-edit model | `model/inlineSuggestionItem.zig`, `inlineCompletionsModel.zig`, `view/inlineEdits` model files | ported inline-edit model tests |
| 3b | Terminal inline-edit view | `view/inlineEdits/inlineEditsView.zig` and view variants, gutter indicator, theme | terminal view/decorations tests |
| 3c | NES commands/settings/keybindings | `controller/commands.zig`, context keys, editor options | action/keybinding tests |
| 4a | Adapter NES request and mapping | `host/copilot-inline/extension.cjs`, `copilot-server.cjs` | adapter fixture tests |
| 4b | Bridge inline-edit fields and notifications | `inlineCompletionSession.zig`, `mainThreadLanguageFeatures.zig` | e2e NES test |
| 4c | Documentation and status | `design.md`, `terminal-ui.md`, `usage.md`, `README.md`, status doc, `extensions.md` | doc review |

The source layout follows the upstream tree. Tests keep their upstream paths
(for example
`src/vs/editor/contrib/inlineCompletions/test/browser/inlineCompletions.test.zig`)
and are registered in `src/tests.zig`.

## 9. Native Copilot extension decision

Not planned. If the language-server route cannot deliver a required capability,
or if chat/agent integration becomes a product goal, a native extension port
needs at least:

- the authentication work in Phase 1 plus persistent OS-keychain storage;
- chat, language-model, telemetry, experiment and workspace-search APIs that
  are deliberately deferred today;
- Node host support for the extension's dependencies and proposed APIs;
- a port or bundled build of the 369,723 non-test lines in
  `vscode/extensions/copilot`, of which 13,003 lines are the inline-edit
  provider alone.

That is a separate programme, not a prerequisite for inline completions or NES.
The language server remains the supported Copilot provider.

## 10. Verification

Deterministic gates:

```sh
zig build
zig build test --summary all
zig build check-workbench
zig fmt --check <changed files>
git diff --check
```

Extension-host and installed-editor gates:

```sh
zig build host
zig build test-extension-host
scripts/install.sh --local --output-dir /tmp/minecode-e2e
zig build test-e2e -- --suite smoke --test copilot-inline --install-dir /tmp/minecode-e2e
```

Manual verification matrix:

| Scenario | Expected |
|---|---|
| GitHub browser loopback sign-in, restart | session listed and reused silently |
| GitHub device-code sign-in | code displayed, sign-in completes, restart reuses |
| Sign out, scope change, deny | consent and session states match upstream |
| Completion insert/replace, Tab, Escape, undo | unchanged from today |
| Completion multi-provider merge and failure isolation | first winning item, no hang on a failing provider |
| NES at cursor, off cursor, multi-line, deletion | inline diff painted, no model change before accept |
| NES jump, accept, reject, partial accept, undo | commands and provider feedback match upstream |
| NES target outside viewport, scroll, resize | hint/collapsed view, no stale overlay |
| Signed-in official server | completions and NES requested; recorded in status doc |

Update `docs/vscode-builtin-extension-status.md` only with observed results. A
live subscription run that cannot be performed stays marked unverified.

## 11. Risks and open questions

- **Language-server NES availability.** The method is documented in the current
  server README, but support in the pinned `1.574.1` is unverified. The
  capability spike is the first task of Phase 4; a version bump changes the
  documented setup.
- **Upstream scale.** The inline-completion contribution is 16,277 production
  lines plus 3,334 lines of upstream tests (and additional test helpers). It
  should be ported in the dependency order above; a partial import that keeps
  the bridge as the orchestrator would repeat the current architectural
  problem.
- **Inline-edit rendering in cells.** Multi-line, off-cursor overlays and
  scroll clipping are the hardest terminal adaptation. The view decision logic
  is portable; the cell geometry needs focused tests. Side-by-side remains
  browser-only.
- **Provider response shape.** The server returns an `edits` array, while the
  extension API exposes a single `range` + `insertText` item. Verify whether
  multiple edits must be merged into one string edit or shown as alternatives;
  do not invent atomic multi-range edits the API cannot express.
- **Tab and Enter precedence.** Suggest, snippets, modal engines and NES all
  compete for Tab. The ported context keys and keybinding weights must decide
  this, not the read loop.
- **Secret persistence security.** A `0600` file is weaker than an OS keychain.
  Keep the contract replaceable, document the limitation, and do not log
  values. Windows ACL behavior needs a platform test.
- **Authentication proposals.** `authIssuers`, dynamic providers, challenges
  and MCP scopes are out of scope. They must fail with clear errors and stay
  documented rather than half-work.
- **Telemetry and content policy.** The language server owns Copilot auth and
  telemetry. The editor should not send document content anywhere else, and
  `github.copilot.enable`/`editor.inlineSuggest.enabled` must continue to gate
  requests.
- **Test platform parity.** New tests must pass on Linux, macOS and Windows in
  the shared CI matrix; file-secret tests and PTY e2e need platform-specific
  setup without silent skips.
