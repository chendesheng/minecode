# Observable coverage audit

**Date:** 2026-12-03
**Upstream:** VS Code 1.147.0, `vscode/` pinned at `e31c2e52f563620846caab877103f630ea361b9c`
**Scope:** every upstream `src/vs/**/*.ts` file that imports the observable
library, mapped to a same-path Zig counterpart. Files without a counterpart
are features that have not been ported; they are listed separately so this
audit is not mistaken for a feature wishlist.

## Method

For each upstream file importing `base/common/observable`,
`observableInternal` or `platform/observable`, the audit computes the mirrored
`src/vs/**/*.zig` path and checks whether that file imports the observable
library. Upstream test files are included. The check is import-based; a file
that only receives `IObservable` through an already-typed field can be missed,
and a file that imports an observable only for a test signal is still counted.
The exact upstream file list is reproducible with:

```sh
cd vscode
grep -rlE "from ['\"][^'\"]*(base/common/observable|observableInternal|platform/observable)" \
  src/vs --include='*.ts'
```

## Summary

| Category | Count |
| --- | ---: |
| Upstream files importing the observable library | 1,628 |
| Minecode counterparts that already use observables | 20 |
| Minecode counterparts that are ported but still event-based | 66 |
| Upstream files with no minecode counterpart | 1,542 |

The 1,542 files without a counterpart are concentrated in unported features:
`workbench/contrib/chat` (556), the `sessions` tree (497), MCP/agentHost
(149), test harnesses and editor inline completions. They are not observable
adoption gaps in existing features; they become relevant only when those
features are ported.

The actionable set is the 66 ported files below. They split into eight
clusters, ordered by dependency and user-visible impact.

## 1. Diff editor (17 files)

The largest existing observable consumer. Upstream builds the view model,
options and every feature part from observables; the terminal diff view is a
callback/event orchestration with explicit recomputation.

```text
src/vs/editor/browser/widget/diffEditor/diffEditorViewModel.ts
src/vs/editor/browser/widget/diffEditor/diffEditorOptions.ts
src/vs/editor/browser/widget/diffEditor/diffEditorWidget.ts
src/vs/editor/browser/widget/diffEditor/utils.ts
src/vs/editor/browser/widget/diffEditor/utils/editorGutter.ts
src/vs/editor/browser/widget/diffEditor/components/accessibleDiffViewer.ts
src/vs/editor/browser/widget/diffEditor/components/diffEditorDecorations.ts
src/vs/editor/browser/widget/diffEditor/components/diffEditorEditors.ts
src/vs/editor/browser/widget/diffEditor/components/diffEditorSash.ts
src/vs/editor/browser/widget/diffEditor/components/diffEditorViewZones/diffEditorViewZones.ts
src/vs/editor/browser/widget/diffEditor/features/gutterFeature.ts
src/vs/editor/browser/widget/diffEditor/features/hideUnchangedRegionsFeature.ts
src/vs/editor/browser/widget/diffEditor/features/movedBlocksLinesFeature.ts
src/vs/editor/browser/widget/diffEditor/features/overviewRulerFeature.ts
src/vs/editor/browser/widget/diffEditor/features/revertButtonsFeature.ts
src/vs/workbench/contrib/codeEditor/browser/diffEditorHelper.ts
src/vs/editor/contrib/diffEditorBreadcrumbs/browser/contribution.ts
```

Recommended order: `DiffEditorOptions` derived values, then
`DiffEditorViewModel` (`diff`, `isDiffUpToDate`, `unchangedRegions`,
moved-text and provider observables), then the widget and feature parts
through `derivedDisposable`. `docs/diff-view-audit.md` already tracks the
view-layer gaps; this migration should not change the cell rendering.

Progress: the diff view model now publishes `isDiffUpToDate`, `DiffState`,
options, unchanged-region state and moved-text compare/cursor/hover through
`ObservableValue`s. `DiffState` and the unchanged-region arrays use
retired-generation disposers; options derive the line-diff provider; the
active moved text is a derived observable consumed by `runOnChange`
reactions in the widget and moved-block feature. `DiffEditorWidget` also
publishes its normalized options through an observable with
`currentOptions()`, the diff/multi-diff change notifications are observable
signals, and the view model observes unchanged-region visibility. The derived
option graph and decoration/view-part pipelines are the next step.

## 2. Multi-diff editor (17 files)

The second largest. Upstream uses observables for the document set, item view
models, virtualized item manager, compressed scroll view and file list. The
terminal port uses events and explicit batching, and `scmMultiDiffSourceResolver`
is already migrated.

```text
src/vs/editor/browser/widget/multiDiffEditor/multiDiffEditorViewModel.ts
src/vs/editor/browser/widget/multiDiffEditor/multiDiffEditorWidget.ts
src/vs/editor/browser/widget/multiDiffEditor/multiDiffEditorWidgetImpl.ts
src/vs/editor/browser/widget/multiDiffEditor/diffEditorItemTemplate.ts
src/vs/editor/browser/widget/multiDiffEditor/virtualizedItemManager.ts
src/vs/editor/browser/widget/multiDiffEditor/compressedVirtualizedScrollView.ts
src/vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditor.ts
src/vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditorFileList.ts
src/vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditorInput.ts
src/vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditorLayoutDebug.ts
src/vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditorWithFileListWidget.ts
src/vs/workbench/contrib/multiDiffEditor/common/multiDiffEditor.ts
src/vs/editor/test/browser/widget/multiDiffEditorWidget.test.ts
src/vs/workbench/contrib/multiDiffEditor/test/browser/actions.test.ts
src/vs/workbench/contrib/multiDiffEditor/test/browser/multiDiffEditorConfiguration.test.ts
src/vs/workbench/contrib/multiDiffEditor/test/browser/multiDiffEditorInput.test.ts
src/vs/workbench/contrib/multiDiffEditor/test/browser/multiDiffEditorWithFileList.test.ts
```

The SCM multi-diff resolver is the first production consumer of this cluster;
the widget migration follows the diff editor.

## 3. Tokenization and language service (8 files)

Mostly observable signals and derived state, not a full reactive rewrite.

```text
src/vs/editor/common/model/tokens/abstractSyntaxTokenBackend.ts
src/vs/editor/common/model/tokens/tokenizationTextModelPart.ts
src/vs/editor/common/services/languageService.ts
src/vs/editor/common/diff/defaultLinesDiffComputer/heuristicSequenceOptimizations.ts
src/vs/workbench/services/textMate/browser/backgroundTokenization/textMateWorkerTokenizerController.ts
src/vs/workbench/services/textMate/browser/backgroundTokenization/threadedBackgroundTokenizerFactory.ts
src/vs/workbench/services/textMate/browser/backgroundTokenization/worker/textMateWorkerTokenizer.ts
src/vs/workbench/services/textMate/browser/tokenizationSupport/tokenizationSupportWithLineLimit.ts
```

`languageService.ts` is only an `observableSignalFromEvent`; the tokenization
files use observable state for background tokenization progress and
cancellation. This cluster is smaller and independent of the diff editor.

## 4. Testing (8 files)

The test service/result model uses observables for run state and result
updates, and `MainThreadTesting` bridges them. The terminal has a full testing
feature, so this is a real adoption gap rather than an unported feature.

```text
src/vs/workbench/contrib/testing/common/testService.ts
src/vs/workbench/contrib/testing/common/testServiceImpl.ts
src/vs/workbench/contrib/testing/common/testResult.ts
src/vs/workbench/contrib/testing/browser/testingExplorerView.ts
src/vs/workbench/contrib/testing/browser/testingOutputPeek.ts
src/vs/workbench/contrib/testing/browser/testResultsView/testResultsTree.ts
src/vs/workbench/contrib/testing/browser/testResultsView/testResultsViewContent.ts
src/vs/workbench/api/browser/mainThreadTesting.ts
```

## 5. Quick input (4 files)

`quickInput.ts`, `quickInputService.ts`, `quickInputList.ts` and
`common/quickInput.ts` use observables for active items and picker state.
The terminal quick pick is ported and event-driven.

## 6. Editor contributions (6 files)

Small signals, option observables and cancellation:

```text
src/vs/editor/contrib/codeAction/browser/codeActionController.ts
src/vs/editor/contrib/codeAction/browser/lightBulbWidget.ts
src/vs/editor/contrib/inlineCompletions/browser/view/inlineEdits/inlineEditsViewInterface.ts
src/vs/editor/contrib/snippet/browser/snippetController2.ts
src/vs/editor/contrib/suggest/browser/suggestModel.ts
src/vs/workbench/contrib/mergeEditor/browser/model/diffComputer.ts
```

These are good candidates for a single "editor signals" change after the
large clusters.

## 7. SCM leftovers (3 files)

`scmViewPane.ts` uses `observableConfigValue('scm.compactFolders')` and an
`autorun` for tree compression, plus an action-button autorun.
`quickDiffDecorator.ts`/`quickDiffModel.ts` use the active editor and provider
observables for the quick-diff decoration context key and provider actions.
The terminal currently has no `quickDiffDecorationCount` global context key
and no provider-visibility menu consumer, so that part is documented as a
deviation in `docs/scm-git-observable-plan.md`. The Changes view's
`scm.compactFolders` key is now observed through
`observableConfigValue` plus an `autorun` (with a test); the action-button
autorun and Quick Diff controller observables remain.

Progress: `scm.compactFolders` is migrated (see above). The remaining
`actionButton` autorun depends on the unported action-button producer; Quick
Diff remains event-shaped because it has no terminal consumer.

## 8. Test support (3 files)

`compressedVirtualizedScrollLayout.test.ts`, `virtualizedItemManager.test.ts`
and `workbenchTestServices.ts` use observables only in test fixtures. They
follow the multi-diff/editor migrations and do not change product behavior.

## Recommended porting order

1. Diff editor: options -> view model -> widget/features.
2. Multi-diff editor: view model -> item template -> widget/scroll/file list.
3. Tokenization/language service (independent, small).
4. Quick input (independent).
5. Testing model/service and result views.
6. Editor contribution signals.
7. SCM leftovers and test support.

The order keeps dependencies together: the diff editor is the prerequisite
for the multi-diff item template, while tokenization, quick input and testing
can land independently and in parallel. Each cluster should keep the existing
terminal behavior and add its upstream tests; the merge editor, Git/SCM and
observable library are the reference consumers.

## Non-goals for this audit

- Porting any of the 1,542 counterpart-less upstream files. Chat, sessions,
  MCP/agentHost, notebooks, canvases and the remaining merge-editor view are
  feature ports, not observable adoption in existing features.
- Replacing the observable library itself or adding a JavaScript microtask
  runtime.
- Adding observables without a consumer.

## Triage of the remaining files

The import-based count above overstates the remaining work. A consumer-level
comparison at the pinned upstream commit classifies the files as follows:

- **Real architecture gaps (22)**: the upstream observable drives ported
  behavior and should be migrated. Infrastructure order:
  1. `platformObservableUtils.bindContextKey` (landed) — shared prerequisite.
     `DiffEditorWidget` options, width, height, inline mode, derived
     side-by-side state, decoration configuration, gutter inline/current-diff/
     selected-mapping states and overview-ruler markers are observable
     (landed); the width-based layout width/mode/smart-inline state is
     observable; `showMoves` and `useTrueInlineView` are derived from the
     options/inline observables and consumed by decorations and moved blocks.
     The remaining option getters read fields of the normalized snapshot.
  2. `diffEditor/utils.ts` decoration/style helpers.
  3. `diffEditorOptions.ts` derived option graph.
  4. `diffEditorWidget.ts`, gutter, overview ruler and accessible viewer;
     `diffEditorDecorations` now publishes an owned decoration set, and the
     config/revert/gutter selection and action observables are landed via
     `observableCodeEditor`.
  5. Widget/impl publishes active-control and visible-item observables; the view model
     publishes items, active/focused/loading, collapsed/focus/template data,
     the virtualized manager publishes its template binding,
     hidden/size/max-scroll state, and compressed-scroll item changes are
     observable signals (landed).
  6. Workbench `multiDiffEditor.ts`: its context keys are already owned by
     `workbench/browser/contextkeys.zig` and updated from the active pane, so
     no per-pane bindContextKey is needed. Preferences, input resolving state,
     file-list visibility, the variant setting and the input name now publish
     observables (landed).
  7. Testing `testServiceImpl.ts` / `mainThreadTesting.ts` (provider count
     and capability keys landed through `bindContextKey`; the controller
     label/capability map itself is still plain), code-action light bulb
     (lightbulb info landed), and merge-editor `diffComputer.ts` (landed:
     `mergeEditor.diffAlgorithm` is observed).
- **Event-shaped contracts (22)**: the port's public/internal contract is an
  `Event` or the observable is an opt-in optimization with no terminal
  consumer. These should stay event-based and be documented, not rewritten:
  editor gutter/sash/view-zone presentation, diff breadcrumbs, compressed
  virtualized scroll batching, tokenization attached-view/config bridges,
  quick-input alignment/counts, testing explorer/result-view events, Quick
  Diff and code-editor helper.
- **Unported features (7)**: coverage UI, testing peek, inline-edit view,
  inline-completion wait, chat quick-diff sessions, layout-debug consumer.
  These are feature ports, not observable adoption.
- **Test support (8)**: fixtures only.

The target is therefore the 22 real gaps in the order above, not mechanical
rewrites of the 22 event-shaped contracts. Each landing step keeps the full
suite green and updates this section.

## Target completion status

The 22 real-gap clusters in the triage above are resolved:

- Diff options/layout: normalized options, width/height, inline mode, derived
  side-by-side, width-based layout state and the `showMoves`/
  `useTrueInlineView` derived combinations are observable.
- Diff decorations: the owned decoration set, configuration, editor selections
  and injected options are observable; terminal style resolution happens at
  paint time, so there is no remaining observable decoration/style consumer.
- Diff widget/features: gutter selection/action/inline/current-diff/selected
  mapping state, revert-button selections, overview-ruler markers and the view
  model's items/state/moved-text/unchanged-region observables are landed.
  `accessibleDiffViewer.ts` itself has no upstream observables.
- Multi-diff: view-model items/active/focused/loading/collapsed/template data,
  input resolving/name, preferences/variant, item template bindings,
  hidden/size/max-scroll state, scroll item signals, active control and visible
  items are observable.
- Workbench/testing/code-action/merge: multi-diff context keys remain globally
  owned; provider count/capabilities, controller count/capabilities, lightbulb
  info and the merge diff algorithm are observable. The testing controller
  label/capability map has no separate terminal consumer beyond those aggregate
  observables, so it remains plain storage.
- SCM: state, history, view graph, activity badges and compact-folders are
  observable. The remaining action-button autorun depends on the unported
  action-button producer, and Quick Diff stays event-shaped per the event
  contract category.

The event-shaped contracts, unported features and test-support fixtures are not
part of the 22-gap target; the remaining derived option getters are field reads
of the normalized options observable rather than separate state.
