  Review of the Current ui Library Timer Implementation
  The ui library's timer scheduler lives in ui/src/runtime/worker_io.zig:266-404 (WorkerIo.Timer and its min-heap) and backs io.sleep (ui/src/runtime/worker_io.zig:932-1007),
  MessagePort.receiveTimeout (ui/src/runtime/message_channel.zig:588-627), and event-loop deadline queries (nextTimeoutMs, hasReady).
  Findings & Bottlenecks at High Timer Counts

  1. Pointer-chasing binary min-heap (std.ArrayListUnmanaged(*Timer)) — ui/src/runtime/worker_io.zig:330-395
      • start, cancel, and popMinTimer are O(log₂ N) and dereference scattered *Timer pointers (across fiber stacks/heap structs) at every level: siftDown chases up to 2 pointers per level
      for comparisons plus a scattered write to child.heap_index (~28–34 cache misses per pop/cancel at 10K–100K timers).
      • pushTimer grows/reallocates a contiguous pointer array, making every Timer.start fallible (including while message_channel.receiveTimeout holds state_mutex at
      ui/src/runtime/message_channel.zig:984) and falling back to spawning a backing OS thread on OOM.
      • Swapping with the last heap element breaks FIFO ordering among equal-deadline timers.
  2. Unbatched per-timer mutex lock, condition signal, and OS wake syscalls — ui/src/runtime/worker_io.zig:397-438 & ui/src/runtime/worker_io.zig:961-974
      • When N io.sleep / receiveTimeout timers expire together in fireExpiredTimers(), each onFire calls scheduler.enqueue(task): N mutex lock/unlocks, N redundant ready.signal() calls
      (only the already-awake owner thread waits on ready), and N wake.notify() calls (up to N pipe/eventfd writes).
      • The same N-times lock/signal/wake storm happens in GroupState.requestCancel() (ui/src/runtime/worker_io.zig:721-725) when canceling N sleeping fibers.
  3. Redundant clock reads (Io.Clock.awake.now)
      • nextTimeoutMs() (ui/src/runtime/worker_io.zig:280-292) reads the clock twice.
      • next(wait) (ui/src/runtime/worker_io.zig:440-469) reads the clock 2–3 times per wait cycle.
      • receiveTimeout() (ui/src/runtime/message_channel.zig:949-977) reads the clock twice on the first loop iteration.
  4. Re-entrancy infinite-loop hazard — ui/src/runtime/worker_io.zig:400-403
      • If an on_fire callback reschedules itself (or another timer) with deadline_ns <= now, while (... and timers[0].deadline_ns <= now) loops indefinitely and starves the event loop.
  5. i96 overflow edge case in nextTimeoutMs() — ui/src/runtime/worker_io.zig:288-289
      • earliest - now + std.time.ns_per_ms - 1 can overflow i96 for extreme deadlines near maxInt(i96).
  6. Benchmark blind spot — ui/bench/scenarios/runtime.zig:71-89
      • timersScheduleCancelStep runs 64 rounds of only 16 concurrent sleeping fibers, so the heap never exceeds 16 entries and mostly measures fiber overhead.
  ──────
  Proposed Architecture: Intrusive 6×64 Hierarchical XOR Timing Wheel + Batched Wakeups
   Design                        │ start               │ cancel               │ fire            │ earliest              │ Memory (100K timers) │ Mid-run alloc/OOM     │ Equal-deadline order
  ───────────────────────────────┼─────────────────────┼──────────────────────┼─────────────────┼───────────────────────┼──────────────────────┼───────────────────────┼──────────────────────
   Current Binary Heap           │ O(log₂ N) ptr-chase │ O(log₂ N) ptr-chase  │ O(log₂ N)       │ O(1) exact            │ 800 KB               │ Yes                   │ Unordered
   ([]*Timer)                    │                     │                      │                 │                       │                      │                       │
   SoA 4-ary Min-Heap            │ O(log₄ N)           │ O(log₄ N)            │ O(log₄ N)       │ O(1) exact            │ 2.4 MB               │ Yes                   │ Unordered
   Intrusive Pairing Heap        │ O(1)                │ O(1)–O(N) root spike │ O(log N) amort. │ O(1) exact            │ 0 B                  │ Never                 │ Mostly FIFO
   6×64 Hierarchical XOR Wheel   │ O(1)                │ O(1)                 │ O(1) amort.     │ O(1) cached / bounded │ ~6.2 KB fixed        │ Never after lazy init │ FIFO per slot
   (Proposed)                    │                     │                      │                 │                       │                      │                       │

  Core Design
  • 6 levels × 64 intrusive doubly-linked buckets (u64 occupancy bitmask per level, 1 ms base tick = 1_000_000 ns):
      • Level 0: 64 ms (1 ms slots), Level 1: 4.096 s, Level 2: 4.37 min, Level 3: 4.66 hr, Level 4: 12.43 days, Level 5: 2.18 years, plus an overflow bucket for > 2.18 years.
      • Fixed ~6.2 KiB wheel, lazily allocated once on the first Timer.start (timers: ?*TimerWheel = null on WorkerIo), so runtimes with no timers pay 0 bytes and 0 allocations, and runtimes
      with 100K+ timers never reallocate.
  • XOR level selection (@clz(deadline_tick ^ current_tick)) (Tokio/Ratas-style):
      • Level ranges are strictly disjoint and monotonically ordered (L0 < L1 < ... < L5 < Overflow) with no wrap-around inside a level.
      • Earliest occupied slot is found in at most 6 @ctz(level.occupied) instructions; advancing across idle gaps or large synthetic clock jumps skips empty slots in O(occupied slots),
      never tick-by-tick.
      • Re-anchors epoch_ns / current_tick = 0 whenever the wheel transitions from empty (count == 0).
  • Exact non-early firing + O(1) min_node cache:
      • Timers never fire before deadline_ns <= now.
      • Cached min_node: ?*Node keeps hasReady(), fireExpiredTimers(), and nextTimeoutMs() exact and O(1) for all inserts and non-min cancels.
      • If min_node is invalidated, nextTimeoutMs(max_ms) first short-circuits in O(1) when slot_start_ns - now >= max_ms * 1ms, returns 1 in O(1) for un-expired timers remaining in Level
      0's current 1 ms slot (no busy-spin), scans up to 64 nodes in the earliest bucket to restore exact min_node, and only falls back to slot_start_ns when >64 timers share a coarse slot.
  • Cancel-safe & re-entrancy-safe firing:
      • prepareExpired(now) moves expired timers into a dedicated intrusive firing list (location = loc_firing).
      • Canceling another already-expired timer from inside on_fire unlinks it from firing in O(1) so it won't fire.
      • Re-scheduling a <= now timer inside on_fire places it into Level 0 (not firing), preventing infinite loops; a firing_timers guard prevents recursive re-entry.
  • Owner-thread batched enqueueing:
      • Wrap fireExpiredTimersAt and GroupState.requestCancel in beginEnqueueBatch() / endEnqueueBatch(notify_wake).
      • SleepWait.onFire, SleepWait.onCancel, and owner-thread FiberWaiter.wake append to batch_head..batch_tail lock-free and splice once under a single mutex lock with 0 ready.signal()
      calls and at most 1 wake.notify() (0 when inside next(true)).

  ──────
  Proposed File Changes

  1. **[NEW] ui/src/runtime/timer_wheel.zig** — Standalone std-only intrusive 6×64 XOR timing wheel (TimerWheel, TimerWheel.Node, insert, cancel, prepareExpired, popFiring, hasExpired,
  earliestDeadlineNs, nextTimeoutMs).
  2. **[MODIFY] ui/src/runtime/worker_io.zig** — Swap binary heap for lazy ?*TimerWheel, embed TimerWheel.Node in WorkerIo.Timer (keeping start/cancel compatible; adding isActive, reset, and
  internal startWithNow), add owner-thread batch enqueueing for fireExpiredTimersAt and GroupState.requestCancel, deduplicate Io.Clock.awake.now() reads, and guard re-entrancy + i96 overflow.
  3. **[MODIFY] ui/src/runtime/message_channel.zig** — Eliminate duplicate now() read on the first iteration of OneWayChannel.receiveTimeout and use startWithNow.
  4. **[MODIFY] ui/src/runtime/root.zig** — Export TimerWheel for unit tests and standalone runtime consumers.
  5. **[MODIFY] ui/tests/worker_io.zig** — Add tests covering all 6 wheel levels + overflow + cascading, sub-ms non-early precision, large mock-clock jumps & empty re-anchoring, equal-
  deadline FIFO ordering, cancel-during-fire, self-rescheduling <= now re-entrancy, min_node invalidation & >64-node bucket fallback, batched WakeProbe signal counts, maxInt(i96) overflow
  safety, and 20,000-timer stress tests.
  6. **[MODIFY] ui/bench/scenarios/runtime.zig** — Keep runtime: 1024 timers schedule+cancel and add 10,000-timer start+cancel, start+fire, steady-state churn, and 256 concurrent sleep
  fibers cancel benchmarks.
  7. **[MODIFY] docs/terminal-ui.md** — Update Section 8.1.1 (~line 2280) to document WorkerIo's hierarchical timing wheel.
  ──────
  Verification Plan

  • Unit & stress tests (Debug + ReleaseFast):
    cd ui && zig build test-worker-io
    cd ui && zig build test-worker-io -Doptimize=ReleaseFast

  • Benchmarks (before vs after):
    cd ui && zig build bench -Doptimize=ReleaseFast -Dmagickwand=false -Dbench-args="--only runtime --allocated --runs 5 --iterations 10"
  (Note: ui/third_party/libwcwidth is currently uninitialized in this worktree, so running full ui-bench / ui-test will either initialize that submodule or use a standalone runtime bench
  against ui/src/runtime/root.zig.)
  ──────
  Decisions to Confirm Before Implementation

  1. Large clock-jump ordering within an already-past coarse slot: Under normal time progression, higher-level slots cascade to 1 ms slots before expiring, so timers fire in deadline order.
  When a synthetic clock jumps far past a higher-level slot (e.g., +5 s past a [64ms, 128ms) slot containing both 80 ms and 100 ms timers), is firing already-expired timers in that slot
  directly in O(1) insertion order acceptable, or should we always cascade them down to Level 0 to preserve 1 ms deadline ordering even across large jumps?
  2. Coarse slot-boundary fallback for >64 timers in a Level ≥1 slot after min_node cancel: Acceptable to cap exact bucket scanning at 64 nodes (falling back to slot_start_ns to avoid an
  O(N²) cliff on FIFO receiveTimeout cancels), or would you prefer always-exact nextTimeoutMs (which would favor a 4-ary SoA min-heap instead)?
  3. API compatibility: Keep WorkerIo.Timer.start(...) Allocator.Error!void (lazy 6.2 KiB wheel allocation) and add isActive() / reset()?

