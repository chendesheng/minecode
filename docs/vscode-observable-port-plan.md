# VS Code observable library port plan

Port the full portable observable library from the pinned VS Code 1.147.0
checkout (`e31c2e52f563620846caab877103f630ea361b9c`). Make the merge editor
its first production consumer. It currently uses explicit listeners and manual
recomputation to keep diffs, mappings, and conflict state in sync.

## 1. Port the shared observable library

- Add `src/vs/base/common/observable.zig` as the public import and mirror the
  upstream `observableInternal` layout. Use the pinned
  [facade](../vscode/src/vs/base/common/observableInternal/index.ts) as the export
  checklist and include portable internal helpers exercised by upstream tests,
  including the experimental reducer.
- Port the dependency-tracking protocol first. Preserve the distinction between
  an untracked `get()` and a tracked `read(reader)`, dynamic dependency changes,
  lazy derived values, equality checks, typed change reasons, and transaction
  ordering. A reaction observing two branches of the same dependency graph must
  see a consistent result after a batched update.
- Build the remaining API on that runtime, including signals, event adapters,
  change trackers, autorun variants, observable maps and sets, cached mappings,
  promise and cancellation helpers, and debounce and throttle. Reuse the existing
  event, lifecycle, and deadline facilities. Deliver async completions on the
  owning event loop and make subscription and cached-value ownership explicit
  in Zig.
- Port debug names, source locations, dependency-graph inspection, logging, and
  transport-independent debugger behavior. Document the JavaScript `globalThis`
  hook used by the VS Code Debug Value Editor extension as the host-specific
  boundary.

## 2. Migrate the merge editor

- Replace `TextModelDiffs`' single-listener callback with the upstream recompute
  signal and observable state and diffs. Publish related changes in one
  transaction and retain the distinction between `textChange` and `other`.
- Port the model's derived mappings, modified ranges, accepted and handled
  state, conflict count, and change-tracked autorun. An input edit must rebuild
  the affected range state. A result-only edit must preserve handled flags. A
  programmatic diff edit must update mappings without being treated as a user
  text edit.
- Wire the graph through the existing merge session. Preserve its synchronous
  diff backend and caller-facing operations, and dispose reactions before
  releasing the models and mapping storage they reference. Git and SCM migrations
  remain separate work.

Follow the pinned [merge editor model](../vscode/src/vs/workbench/contrib/mergeEditor/browser/model/mergeEditorModel.ts)
and [text model diffs](../vscode/src/vs/workbench/contrib/mergeEditor/browser/model/textModelDiffs.ts)
when restoring the reactive graph.

## 3. Verify parity and integration

- Mirror the upstream [observable, debounce, throttle, and debug tests](../vscode/src/vs/base/test/common/observables/)
  and [portable RPC tests](../vscode/src/vs/base/test/common/observableInternal/logging/debugger/rpc.test.ts).
  Register them in `src/tests.zig`. Check notification order, dependency
  switching, equal-value suppression, nested transactions, reentrant updates,
  and disposal. Use controlled time for timing tests and the Zig testing
  allocator for ownership checks.
- Run the merge model and session tests through their normal entry points. Add
  regressions for a batched conflict edit, result-only edits preserving handled
  flags, and closing a session while its text models remain alive.
- Run `zig build test`, `zig build test-e2e`, and
  `zig build check-workbench`. Check the Zig implementation against every
  pinned facade export and record any host-specific adaptation before calling
  the portable library complete.
