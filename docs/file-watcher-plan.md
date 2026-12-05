# File watcher review and remediation plan

This plan addresses the bugs, platform hazards, behavioral divergences, and
architectural gaps found when reviewing the Zig file watcher port against the
pinned VS Code 1.147.0 checkout (`e31c2e52f563620846caab877103f630ea361b9c`)
and `@parcel/watcher` v2.5.6.

## Scope and current inventory

| Ported file | Upstream reference | Role |
| --- | --- | --- |
| [`src/vs/platform/files/common/watcher.zig`](../src/vs/platform/files/common/watcher.zig) | `vscode/src/vs/platform/files/common/watcher.ts` | Shared request types, coalescer, pattern parsing, filters |
| [`src/vs/platform/files/node/watcher/baseWatcher.zig`](../src/vs/platform/files/node/watcher/baseWatcher.zig) | `vscode/src/vs/platform/files/node/watcher/baseWatcher.ts` | Request tracking, suspension, resume |
| [`src/vs/platform/files/node/watcher/watcher.zig`](../src/vs/platform/files/node/watcher/watcher.zig) | `vscode/src/vs/platform/files/node/watcher/watcher.ts` | `UniversalWatcher` coordinating recursive and non-recursive watchers |
| [`src/vs/platform/files/node/watcher/watcherClient.zig`](../src/vs/platform/files/node/watcher/watcherClient.zig) | `vscode/src/vs/platform/files/node/watcher/watcherClient.ts` + `common/watcher.ts` | Worker-thread client, restart policy, event handoff |
| [`src/vs/platform/files/node/watcher/watcherStats.zig`](../src/vs/platform/files/node/watcher/watcherStats.zig) | `vscode/src/vs/platform/files/node/watcher/watcherStats.ts` | Diagnostic stats formatting |
| [`src/vs/platform/files/node/watcher/fileWatcherService.zig`](../src/vs/platform/files/node/watcher/fileWatcherService.zig) | Temporary subset of `common/fileService.ts` | Refcounted watch deduplication outside `FileService` |
| [`src/vs/platform/files/node/watcher/parcel/parcelWatcher.zig`](../src/vs/platform/files/node/watcher/parcel/parcelWatcher.zig) | `vscode/src/vs/platform/files/node/watcher/parcel/parcelWatcher.ts` | Recursive watcher |
| [`src/vs/platform/files/node/watcher/nodejs/nodejsWatcher.zig`](../src/vs/platform/files/node/watcher/nodejs/nodejsWatcher.zig), [`nodejsWatcherLib.zig`](../src/vs/platform/files/node/watcher/nodejs/nodejsWatcherLib.zig) | `vscode/src/vs/platform/files/node/watcher/nodejs/nodejsWatcher.ts`, `nodejsWatcherLib.ts` | Non-recursive watcher and `watchFileContents` |
| [`src/vs/platform/files/node/watcher/parcel/watcherLib/`](../src/vs/platform/files/node/watcher/parcel/watcherLib/) | `@parcel/watcher` v2.5.6 | Native OS backends (`fsevents`, `kqueue`, `inotify`, `windows`, `bruteForce`) |
| [`src/vs/workbench/contrib/files/browser/workspaceWatcher.zig`](../src/vs/workbench/contrib/files/browser/workspaceWatcher.zig) | `vscode/src/vs/workbench/contrib/files/browser/workspaceWatcher.ts` | Workspace folder watching and error reporting |

### Intentional terminal adaptations (keep)

These differences from upstream are inherent to the native terminal host and
should remain documented in `docs/design.md`:

- No Electron utility process or IPC channel: `UniversalWatcherClient` runs
  `UniversalWatcher` on a dedicated worker thread and delivers batches to the
  main thread via `windowDispatch.Queue`.
- No Node.js runtime or `@parcel/watcher` N-API addon: native OS backends live
  in `parcel/watcherLib/` and drive both recursive and non-recursive requests.
- Path strings replace `URI` objects at the watcher boundary.
- Deterministic clock injection (`now_ms`) replaces hidden JS `setTimeout`
  timers; `src/vs/base/common/async.zig` already provides `RunOnceScheduler`,
  `RunOnceWorker`, `ThrottledWorker`, and `ThrottledDelayer` for this purpose.

Everything else in the sections below is a bug, safety hazard, or unported
portable contract to fix.

---

## Phase 1: Native backend safety, leaks, and platform correctness

Fix memory-safety hazards, resource leaks, and OS-level bugs in
`parcel/watcherLib/` before building higher-level watcher features on top.

### 1.1 Shared `watcherLib` lifecycle and data structures

- **`root.zig` (`Lib.subscribe`, `Lib.poll`)**:
  - Guarantee rollback on partial `backend.subscribe(watcher)` failure: every
    backend's `subscribe` must clean up any bindings/subscriptions it added
    before returning an error (or call `self.unsubscribe(watcher)` in
    `errdefer`) so `Lib.subscribe`'s `errdefer watcher.deinit()` never leaves
    dangling `*Watcher` pointers inside a backend.
  - Allocate `Subscription` before `self.watchers.append`, or add
    `errdefer _ = self.watchers.pop()` after `self.watchers.append` so an OOM
    in `allocator.create(Subscription)` cannot cause a double-free of `watcher`
    in `Lib.deinit`.
  - Propagate OOM or avoid silently skipping flushes on `snapshot.appendSlice`
    in `Lib.poll`.
  - When a watcher has cancelled-out entries (`states.items.len > 0` while
    `hasEvents() == false`, e.g. `create` + `remove` pairs), clear `events`
    and reset `dirty_since_ms`/`last_event_ms` once the debounce deadline
    passes so `EventList` does not grow unboundedly.
  - In `buildTree`, follow symlinks on the `root` stat check (`follow_symlinks = true`)
    while continuing to skip symlinked child entries during traversal.
- **`ignore.zig`**:
  - Accept `ignore_case: bool` (defaulting to `builtin.os.tag != .linux`) and
    pass it to both `files.isParent(path, ignored, self.ignore_case)` and
    `glob.Expression.initSources(..., .{ .ignore_case = self.ignore_case })`.
  - Match `normalizeWatcherPattern` for glob entries: keep patterns starting
    with `**` or `std.fs.path.isAbsolute(pattern)` as `.string` instead of
    wrapping them in `.relative = .{ .base = root, .pattern = pattern }`.
  - Add a directory-pruning helper (e.g. `isDirectoryIgnored`) so patterns like
    `**/node_modules/**` and `**/.git/objects/**` also prune matching
    directories during recursive `inotify`/`kqueue`/`DirTree` walks instead of
    descending into them.
- **`dirTree.zig`**:
  - Compact or reuse removed entries / rebuild the arena periodically (or store
    per-entry allocated paths rather than a never-reset arena) so long-running
    sessions with frequent file churn do not leak memory in `DirTree`.
  - Fix `isSubtree` when `root` ends with a path separator (such as `"/"` or
    `"C:\\"`).
  - Replace unchecked `value * 10 + digit` in `readUnsigned` with
    `std.math.mul`/`std.math.add` returning `error.InvalidSnapshot` on overflow.

### 1.2 Linux `inotify` backend (`inotify.zig`)

- **Remove kernel watches with `inotify_rm_watch`**:
  - Maintain a `wd -> refcount` map on `Backend` because multiple `Watcher`s
    sharing `self.fd` receive the same `wd` from `inotify_add_watch` for the
    same directory.
  - Decrement refcount in `unsubscribe`, `removeBindingsUnder`, and
    `removeAllBindings`; call `linux.inotify_rm_watch(self.fd, wd)` when a
    `wd`'s refcount reaches zero (or remove the `wd` entry on `IN_IGNORED`).
- **Enforce `watcher.isIgnored` during traversal and runtime**:
  - Check `watcher.isIgnored(child)` in `watchTree` before adding to
    `watcher.tree` and before recursing into subdirectories.
  - Check `!watcher.isIgnored(path)` in `handleEvent` before calling
    `self.watchTree(watcher, path, false)` on `IN_CREATE | IN_MOVED_TO`.
- **Fix false root-deletion on subdirectory delete/rename**:
  - Pass `binding.watcher.dir` (not `binding.path`) as `watched_root`, or check
    `std.mem.eql(u8, path, watcher.dir)` before recording `"Watcher shutdown because watched path got deleted"`.
  - When a non-root watched subdirectory receives `IN_DELETE_SELF` /
    `IN_MOVE_SELF`, remove only that subdirectory's bindings for that watcher
    without failing the watcher.
- **Fix binding iteration and cross-watcher isolation**:
  - Collect matching bindings (or snapshot `wd` matches) before mutating
    `self.bindings` in `poll`, so `removeBindingsUnder` and `watchTree` cannot
    invalidate loop indices.
  - Scope `removeBindingsUnder(watcher, path)` to the owning `*Watcher`.
- **Preserve `ENOSPC`/`EMFILE` and tolerate unreadable subdirectories**:
  - Inspect `linux.errno(rc)` on `inotify_add_watch`:
    - On `.NOSPC`: record an error containing `"No space left on device"`
      (or return `error.NoSpaceLeft` mapped to that text) even on
      subdirectories, rather than swallowing it silently.
    - On `.MFILE` / `.NFILE`: propagate `EMFILE` text.
  - In `watchTree`, ignore `error.AccessDenied` / `error.PermissionDenied` on
    non-root subdirectories (`openDir` and `iterator.next`) so one unreadable
    folder does not abort the entire workspace watch.
  - Add `errdefer self.unsubscribe(watcher)` in `subscribe` to prevent
    partial-subscribe UAF.
- **Moved-in directories**:
  - When `IN_CREATE` or `IN_MOVED_TO` adds a directory (`is_dir`), emit
    `recordCreate` for existing files discovered while walking the new subtree
    (matching `@parcel/watcher`'s `InotifyBackend::watchDir` on runtime dir
    creation/move).

### 1.3 Windows `ReadDirectoryChangesW` backend (`windows.zig`)

- **Wait for overlapped cancellation before freeing memory**:
  - In `destroySubscription`, call `CancelIoEx(subscription.handle, &subscription.overlapped)`
    and then block on `GetOverlappedResult(subscription.handle, &subscription.overlapped, &transferred, .TRUE)`
    (ignoring `ERROR_OPERATION_ABORTED`) before closing `event_handle`/`handle`
    and freeing `subscription.buffer` and `subscription`.
- **Implement error/overflow recovery (`restart`) and `transferred == 0`**:
  - Treat `ok == .TRUE and transferred == 0` as a buffer overflow
    (`recordError("Buffer overflow. Some events may have been lost.")`) and
    re-issue `ReadDirectoryChangesW`.
  - Implement `restart(subscription)`: reset `overlapped` fields (preserving
    `h_event`), re-issue `ReadDirectoryChangesW`, and only mark
    `subscription.running = false` + `recordError` if re-issuing fails.
  - Zero `overlapped.internal`, `internal_high`, `offset`, `offset_high` before
    every `issue()` call.
- **Buffer sizing & SMB fallback**:
  - Start with a reasonable local buffer (e.g. 64 KiB for non-recursive or
    fallback to 64 KiB on `ERROR_INVALID_PARAMETER` for SMB/network paths, up
    to 1 MiB for local recursive watches) instead of failing unconditionally on
    network shares.
- **Remove dead startup walk & fix debounce timestamps**:
  - Remove the unused `buildTree` call from `subscribe` (Windows
    `ReadDirectoryChangesW` never queries `watcher.tree` and the walk had no
    cancellation check and risked UAF if it errored after `subscriptions.append`).
  - Call `subscription.watcher.markDirty(now_ms)` in `poll` whenever events or
    errors are recorded so multi-event bursts extend `last_event_ms` properly.
- **Fix error-path handle leaks and transient file locks**:
  - Add `errdefer _ = windows.CloseHandle(handle)` and
    `errdefer _ = windows.CloseHandle(event_handle)` in `subscribe`.
  - In `processAction`, if `statFile` fails with `AccessDenied`/`SharingViolation`
    on `FILE_ACTION_ADDED`/`FILE_ACTION_MODIFIED` (common on Windows during
    saves/AV scans), still emit `create`/`update` with `mtime = 0` rather than
    silently dropping the event.
  - Check `watcher.isIgnored(full)` before calling `statFile` to avoid
    unnecessary stats on excluded paths.
  - Break cleanly when `info.next_entry_offset == 0` on UTF-16 decode failure
    instead of adding `data.len` to `offset`.

### 1.4 macOS `FSEvents` backend (`fsevents.zig`)

- **Eliminate teardown race between worker thread and `CFRunLoop` thread**:
  - Protect `CallbackContext` and stream teardown safely:
    - Either schedule stream start/stop/unschedule/invalidate/release onto the
      `CFRunLoop` thread (using a `CFRunLoopSource` + command queue + completion
      condition variable) so all `FSEventStream*` mutations and
      `fseventsCallback` invocations execute on the same `CFRunLoop` thread, OR
      guard `CallbackContext` with a mutex + `alive` flag checked inside
      `fseventsCallback` and release the context only after a synchronous
      barrier on the run loop.
    - Prefer running `FSEventStreamScheduleWithRunLoop`/`Start`/`Stop`/`Unschedule`/`Invalidate`/`Release`
      on the `CFRunLoop` thread via a `CFRunLoopSource` (matching Apple's
      threading guidance and removing the 10ms `sleep` spin in `runLoopMain`
      when idle).
  - Fix `subscribe` `errdefer`: call `self.stopStream(state)` before
    `self.destroyState(state)` if `self.streams.put` fails.
  - Fix `startStream` `errdefer`: release `state.exclusions` on error, and
    unschedule + invalidate `stream` before `FSEventStreamRelease` if
    `FSEventStreamStart` returns `0`.
  - Ensure cross-thread allocations in `pushEvent` use a thread-safe allocator
    (`std.heap.smp_allocator`) or occur under lock so direct callers using a
    non-thread-safe allocator cannot race.
- **Fix event classification and root-change detection**:
  - Initialize `state.since` to the stream creation timestamp in nanoseconds
    (matching `@parcel/watcher`'s `FSEventsBackend`: compare file `birthtime`
    against the watch start time when `entry == null`) so modifications to
    pre-existing files with `ITEM_CREATED | ITEM_MODIFIED` or
    `ITEM_RENAMED | ITEM_MODIFIED` emit `.update` instead of `.create`.
  - Switch `statPath` from `std.c.stat` to `std.c.lstat` so dangling symlinks
    are not falsely classified as deleted.
  - Pass `kFSEventStreamCreateFlagWatchRoot` (`0x00000004`) to
    `FSEventStreamCreate` and handle `ROOT_CHANGED` and `UNMOUNT` in
    `applyEvent` by checking whether `watcher.dir` still exists at the same
    path and marking `state.deleted_root = true` when it is gone/moved.
  - Declare `FSEventStreamSetExclusionPaths` returning `u8` (Boolean) and cap
    exclusion paths passed to CoreServices at 8 entries (macOS's hard kernel
    limit; remaining exclusions still run in `watcher.isIgnored(path)`).

### 1.5 macOS/BSD `kqueue` backend (`kqueue.zig`)

- **Retry `kevent` on `EINTR`**:
  - When `std.c.kevent` returns `< 0`, inspect `std.posix.errno(count)`: loop
    and retry on `.INTR` instead of returning `error.KqueuePollFailed` (which
    currently crashes/restarts the watcher on `SIGWINCH` terminal resizes).
- **Fix atomic-save / rename race**:
  - On `NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE` for a non-root file binding,
    check whether `binding.path` still exists on disk (atomic replace via
    `rename(tmp, target)`):
    - If it still exists (new inode), re-attach a kqueue binding to the new
      inode, update `watcher.tree`, and call `recordUpdate` instead of
      `recordDelete`.
    - Only call `recordDelete` when the path is actually gone.
- **Scope bindings per watcher & reduce FD usage**:
  - Scope `removeBindingsUnder(watcher, path)` to `binding.watcher == watcher`.
  - When a `Watcher` is non-recursive and watching a single target file (or
    filtering by basename via a target-file option on `Watcher`), only open a
    kqueue FD for the parent directory and the target file rather than every
    sibling file in the directory.
  - Fix `watchTree` when `self.bindings.items.len >= self.fd_budget` on the
    root path (return `error.WatchLimitReached` instead of silently succeeding
    unwatched), add `errdefer self.unsubscribe(watcher)` in `subscribe`, and
    add `errdefer self.allocator.free(owned_path)` in `addWatch`.
  - Handle file-vs-directory kind changes in `diffDirectory` and avoid ignoring
    symlinked entries for delete/create notifications.

---

## Phase 2: Upstream VS Code watcher semantics

Bring `common/watcher.zig`, `BaseWatcher`, `ParcelWatcher`, `NodeJSWatcher`,
and `UniversalWatcher` in line with upstream behavior and wire the already-ported
async primitives from `src/vs/base/common/async.zig`.

### 2.1 `common/watcher.zig` & `base/common/glob.zig`

- **Fix `coalesceEventsWithCase` output ordering**
  ([watcher.zig:280-316](../src/vs/platform/files/common/watcher.zig#L280-L316)):
  return deduplicated `DELETED` events first, followed by `ADDED`/`UPDATED`
  events, matching `vscode/src/vs/platform/files/common/watcher.ts:449-468`.
- **Add `patternsEquals` helper** (mirroring `patternsEquals` in
  `vscode/src/vs/base/common/glob.ts`) for comparing `excludes` and `includes`
  slices during watcher diffing.

### 2.2 `BaseWatcher` incremental diffing & suspension (`baseWatcher.zig`)

Align [`baseWatcher.zig`](../src/vs/platform/files/node/watcher/baseWatcher.zig)
with [`baseWatcher.ts`](../vscode/src/vs/platform/files/node/watcher/baseWatcher.ts):

- **Request identity maps**: track `correlated_requests` keyed by
  `correlationId` and `non_correlated_requests` keyed by `common.hashRequest`
  (currently unused).
- **Preserve unchanged and suspended requests across `watch()`**:
  - Remove from `suspended` only those request IDs no longer present in the new
    request maps.
  - Call `doWatch(non_suspended_requests)` instead of `stopAll()` + restart
    everything. Each concrete watcher (`ParcelWatcher`, `NodeJSWatcher`) diffs
    `non_suspended_requests` against its active instances using
    `(requestToWatcherKey, patternsEquals(excludes), patternsEquals(includes), pollingInterval)`
    and only stops removed/changed watchers and starts new ones.
- **Delayed re-reconciliation on failure**:
  - Wire `async.ThrottledDelayer` (`800ms`, matching `getUpdateWatchersDelay()`)
    so bursts of failing requests coalesce into one `doWatch` update.
- **Suspended request monitoring (reuse + polling)**:
  - Support an optional `IRecursiveWatcherWithSubscribe` reference on
    `BaseWatcher`:
    - First attempt `recursive_watcher.subscribe(request.path, ...)` -> state
      `.suspended` (no polling). If that recursive watcher stops/fails,
      re-run `monitorSuspendedWatchRequest` (falling back to polling).
    - Otherwise fall back to periodic `stat` polling at
      `suspended_polling_interval_ms` (`5007ms`) -> state `.suspended_polling`.
  - Deduplicate `requestFailed` calls when the request ID is already suspended.
  - Track `path_not_found` state across polls (matching upstream's
    `watchFileCallback` `previousPathNotFound || oldPathNotFound`) so synthetic
    `ADDED` is emitted only when a previously missing path appears again.
  - Expose `nextTimeout(now_ms)` covering `update_watchers_delayer` and the
    earliest `suspended` retry deadline.

### 2.3 `ParcelWatcher` (`parcelWatcher.zig`)

Align [`parcelWatcher.zig`](../src/vs/platform/files/node/watcher/parcel/parcelWatcher.zig)
with [`parcelWatcher.ts`](../vscode/src/vs/platform/files/node/watcher/parcel/parcelWatcher.ts):

- **Path & event normalization**:
  - Port `normalizePath`: resolve `realpath` (and `realcase` on macOS/Windows)
    before subscribing to `lib.subscribe(real_path, ...)`. Store
    `real_path`, `real_path_differs`, and `real_path.len` on `Instance`.
  - Port `normalizeEvents`: on macOS convert NFD -> NFC (port `normalizeNFC` or
    use macOS CoreFoundation / ICU / portable Unicode NFC table for macOS), on
    Windows normalize root drive paths (`C:\`), and when `real_path_differs`
    rewrite the `real_path` prefix back to `request.path` **before** running
    `excludes`/`includes` and root-deletion checks.
- **Predefined excludes**:
  - On macOS, append `~/Library/Containers` to excludes passed to `lib`
    (preventing macOS 14+ TCC access prompts when watching `$HOME`).
- **Root-deletion handling**:
  - In `filterEvents`, detect
    `event.type == .DELETED and pathEqual(event.resource, instance.request.path, ignore_case)`.
  - Emit the `DELETED` event, then call `onWatchedPathDeleted(instance)` ->
    `instance.failed = true`, notify path subscribers of failure, and call
    `base.requestFailed(instance.request, now_ms)`.
- **Deduplication fixes (`deduplicateRequestList`)**:
  - Key paths case-insensitively (`pathToWatcherKey`) when `ignore_case == true`.
  - Deduplicate duplicate requests with the same `(correlationId, path)`
    (keeping the latest, matching upstream).
  - Validate paths (`isPathValid`: `stat` following symlinks and verifying
    `.directory`) and notify watch failure (`requestFailed`) when invalid or
    when `lstat` fails on a child path.
- **Aggregation, throttling & polling mode**:
  - Wire `async.RunOnceWorker` (`FILE_CHANGES_HANDLER_DELAY = 75ms`) per
    `Instance` and `async.ThrottledWorker` (`max_work_chunk_size = 500`,
    `throttle_delay_ms = 200`, `max_buffered_work = 30000`) on `ParcelWatcher`,
    logging upstream warning/trace messages on throttle/drop.
  - Wire `request.pollingInterval` using `async.RunOnceScheduler` +
    `lib.writeSnapshot` / `lib.getEventsSince` (with cleanup of the temp
    snapshot file on `stop`).
- **`IRecursiveWatcherWithSubscribe`**:
  - Implement `subscribe(path, callback)` on `ParcelWatcher` and per-path
    subscription dispatch in `Instance` (notifying subscribers before
    request-level `filter`, and firing error on `instance` stop/fail).
- **Error classification & `poll()` return value**:
  - Port `onUnexpectedError`: map `ENOSPC` / `"No space left on device"` once
    per watcher to `"Inotify limit reached (ENOSPC)"`, log `"File system must be re-scanned"`
    without triggering full restart, and tag unexpected errors with
    `"(EUNKNOWN)"` while firing `on_error`.
  - Fix `startRequest` `errdefer instance.subscription.unsubscribe()`.
  - Fix `poll(now_ms)` to combine `lib.poll`, `instance` workers,
    `throttled_emitter.poll`, polling schedulers, and `base.poll`, returning
    `true` if any produced work; expose `nextTimeout(now_ms)`.

### 2.4 `NodeJSWatcher` & `NodeJSFileWatcherLibrary` (`nodejsWatcher.zig`, `nodejsWatcherLib.zig`)

Align [`nodejsWatcher.zig`](../src/vs/platform/files/node/watcher/nodejs/nodejsWatcher.zig)
and [`nodejsWatcherLib.zig`](../src/vs/platform/files/node/watcher/nodejs/nodejsWatcherLib.zig)
with [`nodejsWatcher.ts`](../vscode/src/vs/platform/files/node/watcher/nodejs/nodejsWatcher.ts)
and [`nodejsWatcherLib.ts`](../vscode/src/vs/platform/files/node/watcher/nodejs/nodejsWatcherLib.ts):

- **Accept `recursive_watcher: ?IRecursiveWatcherWithSubscribe`**:
  - For non-recursive **file** requests, attempt `doWatchWithExistingWatcher`
    first (`is_reusing_recursive_watcher = true`); re-emit correlated events
    with `request.correlationId`, and fall back to OS watching if the recursive
    watcher stops or fails.
- **Symlink & path handling**:
  - Use `follow_symlinks = true` on the initial `statFile(request.path)` so
    symlinks to directories are watched as directories and symlinks to files
    as files; resolve `realpath` lazily for the OS watch path and rewrite event
    paths back to `request.path`.
  - Use case-insensitive basename matching (`std.ascii.eqlIgnoreCase` when
    `ignore_case == true`) for watched files ([nodejsWatcherLib.zig:73](../src/vs/platform/files/node/watcher/nodejs/nodejsWatcherLib.zig#L73)).
  - Apply macOS NFC normalization and log/refuse `/Volumes/` network shares on
    macOS (or document any intentional omission).
- **Request diffing, deduplication, aggregation & throttling**:
  - Port `removeDuplicateRequests` and incremental `doWatch` diffing (with
    `ThrottledWorker` chunking 100 watchers / 100ms for large request sets).
  - Wire `RunOnceWorker` (`FILE_CHANGES_HANDLER_DELAY = 75ms`), atomic-save
    delete delay (`FILE_DELETE_HANDLER_DELAY = 100ms`), and `ThrottledWorker`
    (`max_work_chunk_size = 100`, `throttle_delay_ms = 200`,
    `max_buffered_work = 10000`).
  - Fix `startRequest` `errdefer instance.subscription.unsubscribe()`.
  - Fix `poll(now_ms)` return value (OR `lib.poll`, workers, and `base.poll`)
    and expose `nextTimeout(now_ms)`.
  - Fix `FileContentsHandle.poll` so reading happens in one place (driven by
    `fileContentsOnChange` during `watcher.poll`, not duplicated afterward).
  - Add verbose trace logging matching upstream `[File Watcher (node.js)]`.

### 2.5 `UniversalWatcher` & `watcherStats.zig`

- Pass `recursive.asSubscribable()` into `NodeJSWatcher.initWithLib(...)`.
- Forward `non_recursive` errors (if any) and execute `non_recursive.watch`
  even when `recursive.watch` returns an error (rethrowing the first error
  afterward, matching `watcher.ts:46-63`).
- Track `requests` and `failed_recursive_requests` on `UniversalWatcher`; when
  `setVerboseLogging(true)` is called with active requests, emit
  `computeStats(...)` through `on_log`.
- Update [`watcherStats.zig`](../src/vs/platform/files/node/watcher/watcherStats.zig)
  to include `polling` counts, `reusing` non-recursive watcher count,
  `I/O Handles Impact`, sorted path output, and `[Recursive Watchers]` /
  `[Non-Recursive Watchers]` detail sections matching `watcherStats.ts`.
- Update `UniversalWatcher.nextTimeout(now_ms)` to take the minimum across
  `recursive_lib`, `non_recursive_lib`, `recursive` (workers/base), and
  `non_recursive` (workers/base).

---

## Phase 3: Worker transport, monotonic clocks, error propagation, and idle waiting

### 3.1 Monotonic clock everywhere

- Replace `std.Io.Timestamp.now(io, .real).toMilliseconds()` with
  `std.Io.Timestamp.now(io, .awake).toMilliseconds()` in:
  - [`watcherClient.zig`](../src/vs/platform/files/node/watcher/watcherClient.zig#L450)
  - [`parcelWatcher.zig`](../src/vs/platform/files/node/watcher/parcel/parcelWatcher.zig#L372)
  - [`nodejsWatcherLib.zig`](../src/vs/platform/files/node/watcher/nodejs/nodejsWatcherLib.zig#L295)
  - [`async.zig`](../src/vs/base/common/async.zig#L14) (audit any callers
    expecting epoch ms before changing `async.nowMs`; if callers expect epoch,
    add a dedicated `monotonicNowMs` helper).

### 3.2 `UniversalWatcherClient` fixes (`watcherClient.zig`)

- **Preserve `verbose_logging` on restart**: always apply `verbose` to newly
  created `UniversalWatcher` instances right after `UniversalWatcher.init`
  (not only when `verbose_dirty` was set by a fresh call).
- **Fix `pushError` truncation**: replace the 1024-byte stack `bufPrint` with
  `std.fmt.allocPrint` so long paths/errors are never dropped.
- **Align error logging & restart guards with `AbstractWatcherClient`**:
  - Route `handleError` messages through `on_log` (`type = .@"error"`,
    `[File Watcher (universal)] ...`) in addition to or instead of raw
    `std.log`, and require `has_requests` before restarting.
  - Ensure unrecoverable worker failures include `EUNKNOWN` / `ETERM` /
    `ENOSPC` markers so `WorkspaceWatcher.onWatchError` classifies them.
- **Cross-thread allocator isolation**:
  - Allocate queued cross-thread payloads (`ChangeBatch`, `LogItem`,
    `ErrorItem`, `OwnedRequests`) with a guaranteed thread-safe allocator
    (`std.heap.smp_allocator`) instead of assuming the caller's `self.allocator`
    is thread-safe, or guard all `self.allocator` accesses consistently.
- **Lifecycle safety**:
  - Reject or ignore `watch()` after `stop_requested` is set.
  - In `attachWindow`, cancel/detach any previous `self.delivery` before
    re-assigning `self.delivery`.

### 3.3 Event-driven worker waiting (eliminate 10ms spin)

Replace the unconditional 10ms `condition.waitTimeout` loop in
[`watcherClient.zig:434-445`](../src/vs/platform/files/node/watcher/watcherClient.zig#L434-L445):

- **POSIX (Linux `inotify`, macOS `kqueue`)**: create a non-blocking self-pipe
  (or `eventfd` on Linux) for control wakeups (`watch`, `stop`, `restart`,
  `setVerboseLogging`, and on macOS `fsevents.pushEvent`). Wait in `poll(2)` on
  `{ wakeup_fd, non_recursive_fd, recursive_fd? }` with timeout
  `watcher.nextTimeout(now_ms)` (or `-1` / infinite when no timers are pending).
- **Windows**: use `WaitForMultipleObjects` on a manual/auto-reset control
  wakeup event plus the active `ReadDirectoryChangesW` `event_handle`s (or a
  single IOCP handle shared across all directory watches — cleaner and scales
  beyond the 64-handle `WaitForMultipleObjects` limit via
  `GetQueuedCompletionStatus` with `nextTimeout`).
- This removes the 100 Hz idle wakeup while preserving sub-millisecond reaction
  to both filesystem events and client control commands.

### 3.4 `WorkspaceWatcher` (`workspaceWatcher.zig`)

- Resolve `folder.resource` with `std.fs.path.resolve` before comparing against
  resolved `candidate` in `collectPaths`, and pass `builtin.os.tag != .linux`
  as `ignore_case` to `files.isParent`.
- Deduplicate `paths` in `collectPaths` before calling `file_service.watch`.
- Listen to workspace folder changes when `WorkspaceContextService` emits
  `onDidChangeWorkspaceFolders` (incremental `unwatchWorkspace`/`watchWorkspace`
  instead of full `refresh()` where possible).

---

## Phase 4: Architecture alignment with `FileService` and `DiskFileSystemProvider`

Currently watch state is split across three modules:
- [`fileWatcherService.zig`](../src/vs/platform/files/node/watcher/fileWatcherService.zig) (owns `UniversalWatcherClient` and refcounted watches),
- [`diskFileSystemProvider.zig`](../src/vs/platform/files/node/diskFileSystemProvider.zig) (keeps a separate `self.watches` list and `deliverChanges` filter), and
- [`fileService.zig`](../src/vs/platform/files/common/fileService.zig) (`DiskFileService` with its own synchronous `onDidChange`).

Target upstream-aligned wiring:

1. Wire `UniversalWatcherClient` ownership into `DiskFileSystemProvider` (matching
   `vscode/src/vs/platform/files/node/diskFileSystemProvider.ts` which extends
   `AbstractDiskFileSystemProvider` and owns the universal/non-recursive watcher
   clients).
2. Route `FileService.watch` / `onDidFilesChange` / `onDidWatchError` through
   the registered `IFileSystemProvider` (`DiskFileSystemProvider`), keeping
   request deduplication and refcounting in `FileService.doWatch` as in
   `vscode/src/vs/platform/files/common/fileService.ts`.
3. Migrate consumers (`WorkspaceWatcher`, `ConfigurationService`,
   `UserKeybindingsLoader`, `MainThreadFileSystemEventService`, `git`
   `Repository`, `workbenchWindow.zig`) from `FileWatcherService` to
   `IFileService.watch` / `onDidFilesChange` / `onDidWatchError`.
4. Remove the temporary `fileWatcherService.zig` shim and the redundant
   `DiskFileSystemProvider.deliverChanges` bridge.

Keep Phase 4 as a separate, self-contained migration after Phases 1–3 land and
pass CI, so backend fixes are not blocked on workbench service plumbing.

---

## Phase 5: Test coverage and verification

### 5.1 Test suite registration

- Import all watcher test suites in [`src/watcher_tests.zig`](../src/watcher_tests.zig):
  - `src/vs/platform/files/test/common/watcher.test.zig`
  - `src/vs/platform/files/test/node/parcelWatcher.test.zig`
  - `src/vs/platform/files/test/node/nodejsWatcher.test.zig`
  - `src/vs/platform/files/test/node/watcherStats.test.zig`
  - `src/vs/platform/files/test/node/watcherClient.test.zig`
  so `zig build test-watcher -Dwatcher-only=true` executes the full watcher
  test matrix.

### 5.2 Regression and parity tests to add

- **`common/watcher.test.zig`**:
  - Verify `coalesceEvents` ordering: `DELETED` events precede `ADDED`/`UPDATED`.
- **`parcel/watcherLib/` unit & integration tests**:
  - `ignore.zig`: case-insensitive path & glob matching on non-Linux; absolute
    glob excludes; directory pruning for `**/node_modules/**`.
  - `dirTree.zig`: `/` root `isSubtree`; malformed/overflowing snapshot
    rejection; repeated add/remove memory bound.
  - `event.zig` + `root.zig`: cancelled `create`+`remove` pairs clear after
    debounce; partial `subscribe` failure rollback without leaks/UAF.
  - `inotify.zig` (Linux): excluded dirs are not watched; deleting/renaming a
    subdirectory does **not** fail the root watcher; repeated
    subscribe/unsubscribe releases kernel watches (`inotify_rm_watch`);
    moved-in directory emits child create events; unreadable subdirectory does
    not abort root watch.
  - `fsevents.zig` (macOS): rapid subscribe/unsubscribe stress test under active
    filesystem writes (no crash/UAF); modifying a pre-existing file with
    combined flags emits `UPDATED` (not `ADDED`); broken symlink creation is
    not reported as `DELETED`; root deletion/rename triggers `deleted_root`.
  - `kqueue.zig` (macOS): atomic replace (`rename(tmp, target)`) emits
    `UPDATED` and keeps watching subsequent writes; two watchers in the same
    directory do not disturb each other's bindings; `EINTR` handling.
  - `windows.zig` (Windows): unsubscribe under active writes does not corrupt
    memory; buffer overflow (`transferred == 0` / `ERROR_NOTIFY_ENUM_DIR`)
    recovers and continues delivering events.
- **`baseWatcher` / `parcelWatcher.test.zig` / `nodejsWatcher.test.zig`**:
  - Updating watch requests keeps unchanged watchers alive (no full restart).
  - Non-realpath root (e.g. symlinked root dir or `/tmp` vs `/private/tmp` on
    macOS) emits events with the requested path prefix and honors `excludes`.
  - Root directory deletion suspends the `ParcelWatcher` request and resumes it
    when recreated.
  - Symlink to directory and symlink to file watched by `NodeJSWatcher`.
  - Recursive watcher reuse for non-recursive file watches and suspended
    requests (`isReusingRecursiveWatcher`, `.suspended` vs `.suspended_polling`).
  - `UniversalWatcher.setVerboseLogging(true)` emits `computeStats` output.
  - `UniversalWatcherClient` preserves `verbose_logging` across restart,
    handles >1024-byte errors, and surfaces `ENOSPC`/`EUNKNOWN`/`ETERM` to
    `WorkspaceWatcher`.

### 5.3 Verification commands

Run locally after each phase:

```bash
# Run the full watcher suite on the host platform
zig build test-watcher -Dwatcher-only=true

# Cross-check compilation of all platform backends
zig build check-watcher -Dwatcher-only=true -Dtarget=x86_64-linux
zig build check-watcher -Dwatcher-only=true -Dtarget=aarch64-macos
zig build check-watcher -Dwatcher-only=true -Dtarget=x86_64-windows

# Full test suite and architecture boundary checks
zig build test
zig build check-workbench
```

Because backend bugs are OS-specific (`inotify` on Linux, `FSEvents`/`kqueue`
on macOS, `ReadDirectoryChangesW` on Windows), every phase touching
`parcel/watcherLib/` or `watcherClient.zig` must also pass CI on Linux, macOS,
and Windows. Update `docs/design.md` as each phase lands to reflect the actual
ported scope and remaining adaptations.
