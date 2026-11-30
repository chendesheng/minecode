# Cross-Worker `postMessage` & Zero-Copy Messaging on `std.Io.Queue`

**Status:** implemented.

## Goal

Add a reusable, Node.js `worker_threads`-inspired cross-worker messaging layer in `ui/src/runtime/` built on Zig 0.17's `std.Io.Queue`, then migrate all four in-process background worker subsystems (`JsonLanguageClient`, TextMate background tokenization, `EditorWorkerService`, and `FileSearchWorker`/`TextSearchWorker`) onto it.

Today each worker hand-rolls its own cross-thread transport and allocation strategy:
- `JsonLanguageClient` (already on `WorkerIo.Thread`) hand-rolls `inbox_mutex` + `ArrayList` + `Io.Event` and `results_mutex` + `ArrayList` + `Io.Condition` + `dispatch_task`, plus manual ownership hacks (`cmd.* = .shutdown` to avoid double-free).
- TextMate background tokenization uses raw `std.Io.Queue` channels + atomic counters, deep-clones `ThemeSnapshot` twice per theme update, duplicates initial document text after `model.getValue()`, and duplicates every edit text twice (`PendingChange` + worker `Change`).
- `EditorWorkerService` hand-rolls mutex/condition + two intrusive `DoublyLinkedList` queues.
- `FileSearchWorker` and `TextSearchWorker` each hand-roll mutex/condition/queue loops and polling waits.

This plan introduces:
1. **Zero-copy immutable sharing (`Shared(T)`, `SharedSlice(T)` / `SharedBytes`)**: atomic refcounted immutable handles (`retain()` = 1 atomic increment, 0 allocations, 0 copies) with single-allocation contiguous storage for slices and `tryMut()`/`tryIntoOwned()` when uniquely owned.
2. **Zero-copy mutable ownership transfer (`Transfer(T)`, `OwnedBuffer(T)` / `OwnedBytes`)**: inline move wrapper (0 wrapper allocation, 0 payload copy) that detaches the sender on `.move()` / `.take()` (mirroring JS `ArrayBuffer` transfer detachment) and makes `defer`/`errdefer` cleanup leak-free.
3. **Node.js-style `MessageChannel`, `MessagePort`, and `Worker`** built on `std.Io.Queue` + `WorkerIo.Thread`:
   - `postMessage(io, msg)` is **non-blocking** like Node.js: it uses the `std.Io.Queue` inline ring buffer as the zero-allocation fast path (`putUncancelable(..., min=0)`) and spills into a strict-FIFO dynamic overflow deque only when full, so two-way workers can never deadlock.
   - `postMessageBlocking(io, msg)` provides `std.Io.Queue` backpressure for streaming producers like `TextSearchWorker`.
   - `receive(io)` / `tryReceive(io)` / `receiveBatch(io, buf)` / `receiveTimeout(io, duration)` work seamlessly on both `WorkerIo` fibers (cooperative suspension + cancellation) and `std.Io.Threaded` OS threads.
   - `setWake(io, wake)` integrates directly with `windowDispatch.Queue` / `WorkerIo` event loops without polling.

```mermaid
flowchart LR
    subgraph Main["Main / Window Thread (WorkerIo or Host Loop)"]
        MP["port1 / worker.postMessage(io, msg)"]
        MR["port1.receive / tryReceive / setWake(Task)"]
    end

    subgraph Chan["MessageChannel(MainToWorker, WorkerToMain)"]
        direction TB
        subgraph Q1["OneWayChannel (Main -> Worker)"]
            R1["std.Io.Queue ring buffer (zero-alloc fast path)"]
            O1["FIFO overflow deque (only when ring full)"]
            O1 -. refill on pop .-> R1
        end
        subgraph Q2["OneWayChannel (Worker -> Main)"]
            R2["std.Io.Queue ring buffer (zero-alloc fast path)"]
            O2["FIFO overflow deque (only when ring full)"]
            O2 -. refill on pop .-> R2
        end
    end

    subgraph Worker["Worker Thread (WorkerIo.Thread)"]
        WR["parent_port.receive(worker_io)"]
        WP["parent_port.postMessage(worker_io, reply)"]
    end

    MP -- "Shared(T) / Transfer(T) / Value" --> Q1
    Q1 --> WR
    WP -- "Shared(T) / Transfer(T) / Value" --> Q2
    Q2 --> MR
```

## Key Design Decisions

- **Ownership & Error Semantics of `postMessage`:** Following Zig stdlib conventions (`std.Io.Queue.putOne`, `ArrayList.append`), `port.postMessage(io, msg)` **consumes `msg` only on success**. If it returns `error.Closed` or `error.OutOfMemory`, the caller still owns `msg` so standard `errdefer msg.deinit(...)` cleans it up with zero leaks. A convenience `postMessageOrDrop(io, msg) bool` helper is provided for fire-and-forget callbacks (`void` return) that automatically destroys `msg` if sending fails.
- **TextMate `ThemeSnapshot` Sharing:** To eliminate the double deep-clone of the full TextMate theme on every theme update, `textMateTokenizer.ThemeSnapshot` will be wrapped in `pub const SharedThemeSnapshot = ui.Shared(ThemeSnapshot)`, updating `currentTheme()` and `ThemeListener.accept_theme` (whose sole external consumer is `ThreadedBackgroundTokenizerFactory`).

---

## Proposed Changes

### Component 1: Core Cross-Worker Messaging Primitives (`ui/src/runtime/`)

#### `[NEW]` `ui/src/runtime/message_channel.zig`

Implement the standalone messaging layer in `ui/src/runtime/` (no dependencies on `src/`, using Zig 0.17 unmanaged `std.ArrayList` and `std.Io.Queue`):

1. **`Shared(comptime T: type)`** — Atomic refcounted immutable pointer:
   - Single heap allocation `Inner { allocator: Allocator, refs: std.atomic.Value(usize), value: T, deinit_fn: ?*const fn (*T, Allocator) void }`.
   - `init(allocator, value) !Shared(T)` auto-detects `T.deinit(*T, Allocator)`, `T.deinit(*T)`, or `T.release(*T)`; `initWithDeinit(allocator, value, deinit_fn)` allows custom cleanup.
   - `get(self: Self) *const T` exposes immutable read-only access safe to share across any number of threads without locks.
   - `retain(self: Self) Self` (alias `clone`) does `refs.fetchAdd(1, .monotonic)` — **0 allocations, 0 copies**.
   - `release(self: *Self) void` (alias `deinit`) does `refs.fetchSub(1, .acq_rel) == 1` -> runs `deinit_fn` and destroys `Inner`.
   - `isUnique()`, `refCount()`, `tryMut() ?*T`, `tryIntoOwned() ?T` allow zero-copy mutation or unwrapping when `refs == 1`.

2. **`SharedSlice(comptime T: type)` and `SharedBytes = SharedSlice(u8)`** — Single-allocation contiguous immutable slice:
   - Layout: a single heap allocation containing `Header { allocator: Allocator, refs: std.atomic.Value(usize), len: usize, capacity_bytes: usize, alignment: std.mem.Alignment }` immediately followed by aligned `[len]T` payload (no second pointer indirection or second allocation).
   - `empty`: zero-allocation sentinel (`header = null`).
   - `alloc(allocator, len) !Builder` -> `builder.writable() []T` -> `builder.freeze() SharedSlice(T)` (1 allocation, 0 copies) or `builder.deinit()` on error.
   - `dupe(allocator, items: []const T) !SharedSlice(T)` (1 allocation total; returns `.empty` for `items.len == 0`).
   - `slice() []const T`, `len() usize`, `retain()` / `clone()`, `release()` / `deinit()`, `isUnique()`, `tryMut() ?[]T`.

3. **`Transfer(comptime T: type)`** — Zero-allocation mutable ownership transfer box (mirroring JS Transferables):
   ```zig
   pub fn Transfer(comptime T: type) type {
       return struct {
           const Self = @This();
           value: ?T,

           pub const empty: Self = .{ .value = null };
           pub fn init(value: T) Self { return .{ .value = value }; }
           pub fn isDetached(self: *const Self) bool { return self.value == null; }
           pub fn move(self: *Self) Self { ... } // detaches self, returns new Transfer(T)
           pub fn take(self: *Self) T { ... }    // detaches self, returns mutable T
           pub fn getMut(self: *Self) ?*T { ... }
           pub fn get(self: *const Self) ?*const T { ... }
           pub fn deinit(self: *Self, allocator: Allocator) void { ... } // no-op if detached
           pub fn deinitSelf(self: *Self) void { ... } // for T with deinit(*T)
       };
   }
   ```

4. **`OwnedBuffer(comptime T: type)` and `OwnedBytes = OwnedBuffer(u8)`**:
   - Self-describing mutable buffer `{ allocator: Allocator, list: std.ArrayListUnmanaged(T) }` with `fromOwnedSlice`, `fromArrayList`, `dupe`, `items()`, `writable()`, `toOwnedSlice()`, `deinit(*Self)`.
   - Composes directly with `Transfer(OwnedBytes)` so a mutable buffer allocated on one thread can be transferred, mutated/grown, and freed on another thread with zero copies.

5. **Internal `OneWayChannel(comptime T: type, comptime capacity: usize)`** (built directly on `std.Io.Queue(T)`):
   - State:
     - `allocator: Allocator` (used ONLY if overflow spills or to call `T.deinit(*T, Allocator)` on unread messages at teardown)
     - `buffer: [capacity]T`
     - `queue: Io.Queue(T)` (initialized via `Io.Queue(T).init(&self.buffer)`)
     - `state_mutex: Io.Mutex = .init` (never held across blocking `queue.getOne` / `queue.putOne`)
     - `overflow: std.ArrayListUnmanaged(T) = .empty` + `overflow_head: usize = 0` (O(1) FIFO deque, compacting when `overflow_head` reaches half length or empty)
     - `has_overflow: std.atomic.Value(bool) = .init(false)`
     - `overflow_drained: Io.Condition = .init`
     - `readable_cond: Io.Condition = .init` (for zero-spawn `receiveTimeout`)
     - `closing: bool = false` (protected by `state_mutex`; `queue.close` is called only once `overflow` is empty so buffered overflow items are never stranded)
     - `closed: std.atomic.Value(bool) = .init(false)`
     - `pending_count: std.atomic.Value(usize) = .init(0)`
     - `wake: ?WorkerIo.Wake = null` (protected by `state_mutex`)
   - **Key invariants**:
     - **Fast path (0 allocations):** When `overflow` is empty and `queue` has space, `postMessage` calls `queue.putUncancelable(sync_io, &.{msg}, 0)` -> returns `1`, increments `pending_count`, signals `readable_cond` & `wake`.
     - **Overflow path (never deadlocks):** When `queue` is full or `overflow` is already non-empty, `postMessage` appends to `overflow` and sets `has_overflow = true`, preserving strict FIFO.
     - **Consumer refill:** After `receive` / `tryReceive` / `receiveBatch` pops from `queue`, if `has_overflow.load(.acquire)` is true, it takes `state_mutex`, drains as many items as fit from `overflow` into `queue` via `putUncancelable(..., 0)`, broadcasts `overflow_drained` if empty, and calls `queue.close(sync_io)` if `closing` and `overflow` is now empty.
     - **Cooperative fiber compatibility:** `postMessage`, `close`, and `setWake` always use `WorkerIo.backingIo(io)` for `state_mutex` and non-blocking `queue` calls so they can be invoked safely from any thread or fiber. Blocking `receive(io)`, `receiveTimeout(io, duration)`, and `postMessageBlocking(io, msg)` pass the caller's `io` so `WorkerIo` fibers suspend cooperatively and honor cancellation (`error.Canceled`).
     - **Teardown cleanup:** `deinit(io, cleanup)` closes the queue, drains all unread items from both `queue` and `overflow`, destroys each via comptime-detected `deinit`/`release` (or custom hook), and frees `overflow`.

6. **`MessageChannel(comptime Port1ToPort2: type, comptime Port2ToPort1: type, comptime options: ChannelOptions)`** & **`SymmetricMessageChannel(comptime T: type, comptime options: ChannelOptions)`**:
   - `ChannelOptions { capacity: usize = 64 }` (asserts `capacity >= 1`).
   - `initInPlace(self: *Self, allocator: Allocator) void` / `create(allocator: Allocator) !*Self` / `destroy(self: *Self, io: Io) void` / `deinit(self: *Self, io: Io) void`.
   - `port1() Port1` and `port2() Port2` return lightweight `MessagePort` endpoint handles.
   - `close(io)` closes both directions.

7. **`MessagePort(comptime Send: type, comptime Recv: type, comptime options: ChannelOptions)`**:
   - `postMessage(self, io: Io, msg: Send) PostError!void` (non-blocking, zero-alloc fast path + FIFO overflow)
   - `postMessageOrDrop(self, io: Io, msg: Send) bool` (non-blocking; destroys `msg` automatically on `error.Closed`/`error.OutOfMemory`)
   - `postMessageBlocking(self, io: Io, msg: Send) (Io.QueueClosedError || Io.Cancelable)!void` (bounded backpressure on `std.Io.Queue`, unblocked by `close` or fiber cancel)
   - `receive(self, io: Io) (Io.QueueClosedError || Io.Cancelable)!Recv`
   - `tryReceive(self, io: Io) Io.QueueClosedError!?Recv`
   - `receiveBatch(self, io: Io, buffer: []Recv) Io.QueueClosedError!usize`
   - `receiveTimeout(self, io: Io, timeout: Io.Duration) ReceiveTimeoutError!Recv`
   - `setWake(self, io: Io, wake: ?WorkerIo.Wake) void` (synchronizes under `state_mutex`; immediately notifies if messages are already pending or closed)
   - `pendingCount() usize`, `hasPending() bool`, `outgoingPendingCount() usize`, `isClosed() bool`, `isOutgoingClosed() bool`
   - `close(io)` (closes outgoing direction), `closeIncoming(io)`, `closeBoth(io)`

8. **`Worker(comptime MainToWorker: type, comptime WorkerToMain: type, comptime options: ChannelOptions)`**:
   - Combines `MessageChannel(MainToWorker, WorkerToMain, options)` + `WorkerIo.Thread`.
   - Worker `Hooks` contract:
     - `pub const State: type`
     - `pub fn setup(state: *State, context: Context, io: Io, parent_port: ParentPort) !void` (or `void`)
     - `pub fn run(state: *State) void`
     - Optional `pub fn teardown(state: *State) void` (runs before `parent_port.close` and `WorkerIo.deinit`)
   - Main API: `start(Hooks, allocator, backing_io, context) !*Self`, `port() MainPort`, `postMessage`, `postMessageOrDrop`, `receive`, `tryReceive`, `receiveBatch`, `receiveTimeout`, `setWake`, `pendingCount`, `hasPending`, `outgoingPendingCount`, `threadId`, `isRunning`, `close`, `terminate(io)` (detaches wake, closes main->worker port, joins thread, drains & destroys channel + worker).

#### `[MODIFY]` `ui/src/ui.zig`
Re-export `message_channel`, `Shared`, `SharedSlice`, `SharedBytes`, `Transfer`, `OwnedBuffer`, `OwnedBytes`, `ChannelOptions`, `MessageChannel`, `SymmetricMessageChannel`, `MessagePort`, and `Worker`.

#### `[NEW]` `ui/tests/message_channel.zig`
#### `[MODIFY]` `ui/tests/tests.zig`
Add comprehensive standalone tests in `ui/tests/message_channel.zig` and register in `ui/tests/tests.zig`:
- `Shared(T)`: zero-copy cross-thread sharing, refcount lifecycle, `tryMut`/`tryIntoOwned` uniqueness checks, custom `deinit`.
- `SharedSlice(T)` / `SharedBytes`: single-allocation `alloc`/`freeze`, `dupe`, empty sentinel (0 allocs), cross-thread concurrent reads, cleanup via `std.testing.allocator`.
- `Transfer(T)` & `OwnedBytes`: detachment after `.move()`/`.take()`, safe `defer deinit` after move, cleanup on failed `postMessage` (`error.Closed`).
- `MessageChannel` / `MessagePort`:
  - Fast path uses 0 heap allocations (verified with `std.testing.failing_allocator` after channel init).
  - Overflow beyond `capacity` preserves strict FIFO order across concurrent producer & consumer threads.
  - `close()` while overflow is non-empty delivers every buffered + overflowed item in order before returning `error.Closed`.
  - Unread `Shared` / `Transfer` messages in both ring buffer and overflow are cleanly freed on `deinit` (verified by `std.testing.allocator` leak detector).
  - `postMessageBlocking` applies bounded backpressure and unblocks with `error.Closed` on close / `error.Canceled` on fiber cancel.
  - `receiveTimeout` returns message on arrival, `error.Timeout` on expiry, `error.Closed` on peer close, without leaking messages racing the deadline.
  - `setWake` notifies immediately when messages are already pending or closed, and `setWake(null)` synchronizes cleanly.
  - Cooperative `WorkerIo` fiber integration: `receive(worker_io)` suspends a fiber without blocking sibling fibers, wakes on peer `postMessage`, and honors `future.cancel(worker_io)`.
  - `Worker` lifecycle: `start`, two-way `postMessage` / `parent_port.postMessage` (including simultaneous bursty two-way traffic exceeding ring capacity without deadlock), setup error propagation, and `terminate` cleanup.

---

### Component 2: `JsonLanguageClient` Migration

#### `[MODIFY]` `src/vs/workbench/services/language/common/jsonLanguageClient.zig`
- Replace `worker_thread: WorkerIo.Thread`, `inbox_mutex`, `inbox`, `inbox_event`, `results_mutex`, `results`, `results_cond`, and `closed` on `Client` with:
  - `worker: *JsonWorker` where `const JsonWorker = ui.Worker(ServerCommand, Response, .{ .capacity = 128 });`
  - Main-thread-only `deferred_responses: std.ArrayListUnmanaged(Response) = .empty` (no mutex needed; preserves out-of-order `nextResponse(id, wait)` lookup when sync and async calls interleave).
  - `worker_closed: bool = false` (main-thread-only).
- Wrap `OwnedTextBuffer` inside `ServerCommand.open_document` and `ServerCommand.replace_document` as `ui.Transfer(OwnedTextBuffer)`:
  - In `applyCommand`, take ownership via `v.buffer.take()` — removing the `cmd.* = .shutdown; // prevent double free` workaround.
  - `ServerCommand.deinit` simply calls `v.buffer.deinitSelf()` (safe no-op once taken).
- `enqueueCommand` becomes `self.worker.postMessage(self.worker_io, cmd)` (mapping `error.Closed` cleanly to `Error.ServerUnavailable`).
- `attachWindow(window)` attaches/detaches `self.worker.setWake(self.worker_io, ...)` calling `dispatch_task.post()`.
- Server `pumpLoop`:
  - Receives commands via `parent_port.receive(server_io)` and immediately drains any additionally queued commands via `parent_port.receiveBatch(server_io, &batch)` so batched notifications/cancellations still apply before newly spawned request fibers execute.
  - Exits cleanly on `.shutdown` OR `error.Closed` / `error.Canceled`, then runs the exact existing ordered fiber cancellation/join sequence (`cleanup_future`, `cancelAllActive`, `reaper_group.await`, `reapDone`).
  - `postResult` calls `parent_port.postMessageOrDrop(backing_io, .{ .id = id, .payload = payload })`.
  - `teardown` cleans up `service` and `schema_req` (and `Worker` automatically closes `parent_port` so main observes EOF).
- `deinit` detaches window wake, posts `.shutdown` (best effort), calls `self.worker.terminate(self.worker_io)`, and frees `deferred_responses` and `handlers`.

#### `[MODIFY]` `src/vs/workbench/services/language/common/jsonLanguageClient.test.zig`
- Keep all existing tests untouched in behavior, and add a focused test verifying bursty two-way commands exceeding ring capacity complete without deadlock and zero leaks.

---

### Component 3: TextMate Background Tokenization Worker Migration

#### `[MODIFY]` `src/vs/editor/common/model/tokens/textMateTokenizer.zig`
- Add `pub const SharedThemeSnapshot = ui.Shared(ThemeSnapshot);` with `ThemeSnapshot.deinit(self: *ThemeSnapshot)` so `Shared(ThemeSnapshot)` destroys the arena automatically on last release.
- Store `current_theme: ?SharedThemeSnapshot = null` in `textMateTokenizer.zig`, update `currentTheme() ?SharedThemeSnapshot`, `ThemeListener.accept_theme` to accept `?SharedThemeSnapshot`, and `setTheme` to create one `SharedThemeSnapshot` (eliminating deep theme copies).

#### `[MODIFY]` `src/vs/workbench/services/textMate/browser/backgroundTokenization/worker/workerProtocol.zig`
- Update payload types for minimal allocations:
  - `Change.text: ui.SharedBytes` (immutable refcounted slice shared between controller `PendingChange` and worker `ModelChanged` — 1 allocation instead of 2).
  - `RawModelData.text: ui.Transfer(ui.OwnedBytes)` (transferred directly from `TextModel.getValue` without a second full-document copy).
  - `Command.accept_theme: ?textMateTokenizer.SharedThemeSnapshot` (zero-copy `retain()` instead of deep `ThemeSnapshot.clone()`).
  - `TokensAndStates.token_bytes: ui.Transfer(ui.OwnedBytes)` (moved cleanly across the channel).
- Replace `CommandQueue`, `ResultQueue`, `command_count`, and `results_pending` with `pub const Worker = ui.Worker(Command, TokensAndStates, .{ .capacity = 1024 });` and `pub const Port = Worker.MainPort;` / `pub const ParentPort = Worker.ParentPort;`, keeping only the shared `working: std.atomic.Value(bool)` flag for `hasPendingWork()`.

#### `[MODIFY]` `src/vs/workbench/services/textMate/browser/backgroundTokenization/threadedBackgroundTokenizerFactory.zig`
- Replace `command_buffer`, `result_buffer`, `command_queue`, `result_queue`, `context`, and `thread` with lazy `worker: ?*protocol.Worker = null` + `working: std.atomic.Value(bool)` + `delivery: windowDispatch.Task`.
- `acceptTheme` retains `SharedThemeSnapshot` (0 allocations) and forwards `snapshot.retain()` via `worker.postMessageOrDrop(self.io, .{ .accept_theme = ... })`.
- `attachWindow` registers `worker.setWake(self.io, ...)` (and re-registers when `startWorker` lazily spawns the worker).
- `hasPendingWork()` checks `worker.outgoingPendingCount() > 0 or worker.hasPending() or self.working.load(.acquire)`.
- `shutdown()` calls `worker.terminate(self.io)` (which detaches wake, closes command port, joins thread, and drains/deinits all unread commands & results automatically).

#### `[MODIFY]` `src/vs/workbench/services/textMate/browser/backgroundTokenization/worker/textMateTokenizationWorker.workerMain.zig`
#### `[MODIFY]` `src/vs/workbench/services/textMate/browser/backgroundTokenization/worker/textMateTokenizationWorker.worker.zig`
#### `[MODIFY]` `src/vs/workbench/services/textMate/browser/backgroundTokenization/worker/textMateWorkerTokenizer.zig`
#### `[MODIFY]` `src/vs/workbench/services/textMate/browser/backgroundTokenization/textMateWorkerTokenizerController.zig`
- Adapt `workerMain.zig` to `protocol.Worker` `Hooks` (`setup`, `run`, `teardown`).
- In `textMateTokenizationWorker.worker.zig`:
  - Drain available commands with `parent_port.tryReceive(io)`.
  - When idle (`next_deadline == null`), wait with `parent_port.receive(io)`.
  - When waiting for a tokenization debounce deadline, wait with `parent_port.receiveTimeout(io, .fromMilliseconds(wait_ms))` so newly arriving edits wake the worker immediately instead of sleeping through the 20ms interval.
  - Send results via `parent_port.postMessageOrDrop(io, owned)`.
- In `textMateWorkerTokenizerController.zig`:
  - In `init`: move `model.getValue(.TextDefined, false)`'s buffer directly into `ui.Transfer(ui.OwnedBytes)` (eliminating the extra full-document `allocator.dupe`).
  - In `onDidChangeContent`: allocate each change text once as `ui.SharedBytes.dupe(allocator, change.text.items)`, store one handle in `PendingChange` and `.retain()` into `protocol.Change` (eliminating duplicate edit copies).
  - In `applyResult`: read `result.token_bytes.get().?.items()`.
- In `textMateWorkerTokenizer.zig`:
  - Read `data.text.get().?.items()` in `init`, `change.text.slice()` in `acceptChange`, and return `ui.Transfer(ui.OwnedBytes)` for serialized `token_bytes`.

#### `[MODIFY]` `src/vs/workbench/services/textMate/test/browser/backgroundTokenization.test.zig`
- Keep existing tests passing and add a test confirming theme replacement while worker is running shares snapshots safely with zero leaks.

---

### Component 4: `EditorWorkerService` Migration

#### `[MODIFY]` `src/vs/editor/browser/services/editorWorkerService.zig`
- Preserve exact public API and fields read by callers (`init`, `attachWindow`, `deinit`, `computeDiff`, `dispatchReplies`, `waitForReply`, `checkStopIdleWorker`, `stopWorker`, `replies_ready: dispatch.Task` — read by `quickDiffModel.zig:241`).
- Replace `mutex`, `condition`, `thread`, `requests`, `replies`, and `stopping` with:
  - `const DiffWorker = ui.Worker(ui.Transfer(*Request), ui.Transfer(*Request), .{ .capacity = 64 });`
  - `worker: ?*DiffWorker = null` (lazily started on `computeDiff`, torn down on `stopWorker` / idle timeout)
  - `computing: std.atomic.Value(bool) = .init(false)`
  - `peeked_reply: ?*Request = null` (so `waitForReply()` blocks via `worker.receive(io)` without consuming the reply before `dispatchReplies()` runs)
  - `fallback_replies: std.ArrayListUnmanaged(*Request) = .empty` (only populated if worker thread spawn fails, preserving the upstream local-worker fallback)
- Worker `Hooks.run`:
  ```zig
  while (state.port.receive(state.io)) |req_msg| {
      var transfer = req_msg;
      const req = transfer.take();
      state.computing.store(true, .release);
      req.compute(req);
      state.computing.store(false, .release);
      _ = state.port.postMessageOrDrop(state.io, ui.Transfer(*Request).init(req));
  } else |_| {}
  ```
- `attachWindow` registers `worker.setWake(io, ...)` -> `replies_ready.post()` (and re-registers when `computeDiff` lazily starts the worker).
- `checkStopIdleWorker(now_ms)` checks `!self.computing.load(.acquire) and self.worker.?.outgoingPendingCount() == 0` before calling `stopWorker()` — preserving the existing regression test that idle checks never join an in-flight computation.
- `stopWorker()` terminates the worker (closing the request port and joining the thread), drains all remaining replies via `dispatchReplies()`, and cancels timers.

---

### Component 5: Search Workers Migration

#### `[MODIFY]` `src/vs/workbench/services/search/node/fileSearchWorker.zig`
- Preserve the complete public API (`init`, `deinit`, `beginSession`, `request`, `hasResult`, `hasAnyResult`, `waitForResult`, `takeResult`, `takeResultFor`, `isBusy`, `endSession`).
- Replace the monolithic `mutex` + `condition` + `pending_session` + `pending_filter` + `result` + `stop` loop with `ui.Worker(Command, Event, .{ .capacity = 64 })`:
  - `Command`:
    - `begin_session: struct { epoch: u64, session: ui.Transfer(*Session) }`
    - `filter: struct { session_epoch: u64, request_epoch: u64, filter: ui.SharedBytes }`
    - `end_session: struct { epoch: u64, done: *Io.Event }`
  - `Event`:
    - `listing_ready: u64` (session epoch)
    - `result: struct { session_epoch: u64, request_epoch: u64, result: ui.Transfer(*Result) }`
- Keep `session_epoch` and `request_epoch` atomics for lock-free mid-walk and mid-scoring cancellation, plus a tiny `walker_mutex` guarding ONLY `active_walker` so `beginSession`/`endSession` can immediately kill a running `rg` child process.
- Worker loop:
  - Receives commands via `parent_port.receive(io)` and coalesces any additional queued commands via `parent_port.tryReceive(io)` (discarding superseded `begin_session`/`filter` commands so "latest request wins" is preserved).
  - For `.end_session`: clears session state/cache and calls `done.set(backing_io)` — replacing the old 20ms polling loop in `endSession()`.
  - Publishes `.listing_ready` and `.result` via `parent_port.postMessageOrDrop(backing_io, ...)`.
- Main side:
  - `on_change` listener is wired via `worker.setWake(self.io, ...)`.
  - A main-side `latest_result: ?*Result` holds the newest non-stale result drained from `worker.tryReceive(self.io)` (or `worker.receiveTimeout(self.io, ...)` inside `waitForResult`), keeping all existing `hasResult`/`takeResult`/`takeResultFor` semantics identical.
  - `isBusy()` checks `self.listing.load(.acquire) or self.computing.load(.acquire) or self.worker.outgoingPendingCount() > 0`.

#### `[MODIFY]` `src/vs/workbench/services/search/node/textSearchWorker.zig`
- Preserve the complete public API (`init`, `deinit`, `cancel`, `takeBatch`, `setProgressListener`, `isFinished`, `hasQueued`, `waitForWork`, `takeMessages`).
- Replace `mutex`, `condition`, `queue: ArrayList(Item)` (with `std.mem.copyForwards` shifting), and `messages` lock with `ui.Worker(void, WorkerEvent, .{ .capacity = queue_limit })` (where `queue_limit = 256`):
  - `WorkerEvent = union(enum) { file: ui.Transfer(Item), message: search.SearchMessage }`.
  - Worker streams matched files with `parent_port.postMessageBlocking(io, .{ .file = ui.Transfer(Item).init(file_item) })` — leveraging `std.Io.Queue`'s native bounded backpressure at 256 files.
  - Worker sends warning/error messages with `parent_port.postMessageOrDrop(io, .{ .message = msg })` (non-blocking).
  - On `cancel()`: sets `cancelled = true`, kills active `rg` child, and calls `worker.port().closeIncoming(self.io)` which immediately wakes any blocked `postMessageBlocking` with `error.Closed`.
  - On worker completion: sets `finished = true` and `Worker` teardown closes `parent_port`, waking `waitForWork` and firing the progress wake listener.
  - Main side:
    - `setProgressListener` installs `worker.setWake(self.io, ...)`.
    - `takeBatch(allocator, max_files)` drains via `worker.tryReceive(self.io)` (routing `.message` events into main-owned `messages` list and `.file` items into the batch up to `max_files`, plus any item stashed by `waitForWork`).
    - `waitForWork(timeout_ms)` checks stashed items / `hasQueued()` / `isFinished()`, otherwise calls `worker.receiveTimeout(self.io, .fromMilliseconds(timeout_ms))` and stashes the received event so `takeBatch` / `takeMessages` consumes it without losing anything.

---

### Component 6: Documentation

#### `[MODIFY]` `docs/terminal-ui.md`
Document `MessageChannel`, `MessagePort`, `Worker`, `Shared(T)`, `SharedSlice(T)`, and `Transfer(T)` under Section 8.1.1 alongside `WorkerIo` and `WorkerIo.Thread`.

#### `[MODIFY]` `ui/README.md`
Briefly document the new cross-worker messaging primitives exported by `ui`.

#### `[MODIFY]` `docs/json-language-service-port.md`
Update the transport notes from custom inbox/event/result mutexes to `ui.Worker` / `MessagePort` + `Transfer(OwnedTextBuffer)`.

#### `[MODIFY]` `docs/design.md`
Update the worker runtime summary to note the shared `ui.MessageChannel` / `ui.Worker` messaging layer.

---

## Verification Plan

### Automated Tests

1. Standalone UI package unit & concurrency tests (including the new `ui/tests/message_channel.zig` and existing `WorkerIo` fiber tests):
   ```sh
   cd ui && zig build test
   ```
2. Full workspace build, full test suite (covering `jsonLanguageClient.test.zig`, `backgroundTokenization.test.zig`, `editorWorkerService.zig` tests, `diffEditorWidget.test.zig`, `quickDiffModel.test.zig`, `quickDiffDecorator.test.zig`, `textModelResolverService.test.zig`, `fileSearchWorker.test.zig`, and search service tests), and workbench boundary checks:
   ```sh
   zig build
   zig build test --summary all
   zig build check-workbench
   ```
3. Formatting and diff hygiene checks:
   ```sh
   zig fmt --check ui/src/runtime/message_channel.zig ui/src/ui.zig ui/tests/message_channel.zig ui/tests/tests.zig <all modified src/ files>
   git diff --check
   ```

### Manual Verification
- Confirm via `std.testing.allocator` across all new and migrated test suites that there are zero memory leaks when workers are terminated mid-flight, when unread `Shared`/`Transfer` messages remain in ring or overflow buffers, or when `postMessage` fails on a closed port.
- Confirm zero heap allocations on the `postMessage` -> `receive` fast path using `std.testing.failing_allocator` in `ui/tests/message_channel.zig`.
