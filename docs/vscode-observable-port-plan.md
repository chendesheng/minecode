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

### Promise and async integration

Use the existing Zig async runtime rather than recreating the JavaScript event
loop or introducing another executor or thread pool.

- Use `std.Io.concurrent` and `std.Io.Future(T).await` for task execution and
  [`WorkerIo`](../ui/src/runtime/worker_io.zig) for cooperative, thread-affine
  fibers. An await inside an owner fiber can suspend without blocking the
  window event loop. Delegate CPU-intensive or blocking work on independent,
  owned data through [`windowDispatch.workerCall`](../src/vs/base/common/windowDispatch.zig).
  Use the existing window dispatch queue to deliver completions to the owner.
- Refactor [`promise.zig`](../src/vs/base/common/promise.zig) before porting the
  observable promise helpers. Remove the pointer-only payload restriction and
  replace the global `tick()` registry with owner-scoped completion dispatch.
  Support arbitrary value types (including `void` and optional values),
  exactly-once settlement, multiple subscribers, disposable subscriptions and
  deferred continuation delivery, even for already-settled promises. Use a
  tagged state (`pending`, `fulfilled: T`, `rejected: anyerror`) and explicit
  ownership of payloads and errors. Do not build a general JavaScript Promise
  interpreter or use the Promise abstraction as a second task executor.
- Keep the responsibilities separate: `std.Io.Future(T)` executes and joins
  a task; `Promise(T)` represents a shared result with completion subscriptions;
  `ObservablePromise(T)` exposes that result to the reactive graph. An adapter
  owns and joins or cancels its future and settles the shared promise once;
  subscribers never independently consume the underlying future.

Port the pinned [promise helpers](../vscode/src/vs/base/common/observableInternal/utils/promise.ts),
[cancellation helpers](../vscode/src/vs/base/common/observableInternal/utils/utilsCancellation.ts)
and [observable utilities](../vscode/src/vs/base/common/observableInternal/utils/utils.ts)
with these native adaptations:

| Upstream API | Zig adaptation |
| --- | --- |
| `Promise<T>` | Shared `Promise(T)` completion; async execution uses `std.Io`. |
| `PromiseResult<T>` | Tagged success/error result, with pending represented separately. |
| `ObservablePromise<T>` | Observable promise result; publish settlement in a transaction and preserve rejection for callers. |
| `ObservableLazyPromise<T>` | Start and cache the promise only on demand; inspecting the cached result must not start work. |
| `ObservableResolvedPromise<T>` | Track the latest promise, retain the last successful value while pending, and ignore superseded results. |
| `observableFromPromise()` | Disposable completion subscription exposing a fulfilled value; preserve the upstream success-only observable contract. |
| `waitForState()` | One-shot autorun settling a promise on a matching predicate, error or cancellation; detach both reaction and cancellation subscription on settlement. |
| `derivedWithCancellationToken()` | Use [`CancellationTokenSource`](../src/vs/base/common/cancellation.zig) to cancel superseded computations and manage token lifetime on disposal. |
| `debouncedObservable()` / `throttledObservable()` | Reuse [`DeadlineTimer`](../src/vs/base/common/deadlineTimer.zig) or [`RunOnceScheduler`](../src/vs/base/common/async.zig) with owner-loop dispatch and controlled time in tests. |

Keep dependency tracking and transactions synchronous. A reaction captures its
dependencies and starts work, then returns without awaiting it. Worker code must
not access the observable graph or retain a reader or transaction. Deliver the
result on the owning event loop and publish related state changes in a new
transaction. Cancel obsolete work where supported and check the operation's
generation before applying results. On disposal, detach subscriptions, cancel
queued delivery and cancel or join in-flight work before releasing storage that
it can access. Handle immediate settlement and already-cancelled tokens without
leaking subscriptions or accessing partially initialized state.

Implement in dependency order: synchronous observable core and transactions,
shared Promise refactor, observable promise and cancellation helpers, then
debounce and throttle before migrating the merge editor. Document native
scheduling differences rather than attempting to reproduce the entire
JavaScript microtask runtime.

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
  releasing the models and mapping storage they reference. Git and SCM
  migrations are separate work; see the
  [SCM and Git observable adoption plan](scm-git-observable-plan.md).
- Adapt upstream asynchronous initialization, reset, and diff readiness checks
  to the synchronous backend without introducing unnecessary background work or
  changing existing caller-facing operations. Keep the shared observable
  promise and `waitForState` helpers available for asynchronous consumers. A
  future async diff backend can use the same graph by publishing the latest
  computation's state and diffs together on the owner event loop; it is not
  part of this migration.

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
- Verify Promise and async integration with deterministic tests for immediate
  and delayed settlement, rejection, deferred continuation order, multiple
  subscribers, owner-loop delivery, cancellation (including already-cancelled
  tokens), lazy initialization, superseded results, and disposal with work or
  completion delivery still pending. Cover `waitForState` matching immediately
  and after a transaction, and check that all subscriptions are released on
  success, error, or cancellation.
- Run the merge model and session tests through their normal entry points. Add
  regressions for a batched conflict edit, result-only edits preserving handled
  flags, and closing a session while its text models remain alive.
- Run `zig build test`, `zig build test-e2e`, and
  `zig build check-workbench`. Check the Zig implementation against every
  pinned facade export and record any host-specific adaptation before calling
  the portable library complete.

## Follow-up

The [SCM and Git observable adoption plan](scm-git-observable-plan.md) covers
the Git repository state, SCM provider/view-service/activity branches and the
Graph consumers. The merge editor model remains the reference Zig consumer;
its unported three-pane view is a view-port task, not an observable adoption.
