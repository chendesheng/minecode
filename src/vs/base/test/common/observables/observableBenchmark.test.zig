// Benchmark suite for `src/vs/base/common/observable.zig` and `observableInternal/*`.
//
// Measures wall time (ns/op) and heap allocation activity (allocs/op, bytes/op,
// live_delta) across core reactive workloads: unobserved writes, single-observer
// updates, wide fan-out, deep derived chains, diamond DAGs, wide dependency sets,
// batched transactions, `runOnChange`, `recordChanges`, and node lifecycle.
//
// Run with:
//   zig build bench-observable -Doptimize=ReleaseFast
//   zig build bench-observable -Doptimize=ReleaseFast -Dobservable-bench-filter="fan-out"
const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ob = @import("../../../common/observable.zig");
const event = @import("../../../common/event.zig");

fn enabled() bool {
    return build_options.bench;
}

fn nowNs(io: Io) i64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

const CountingAllocator = struct {
    child: Allocator,
    allocs: usize = 0,
    resizes: usize = 0,
    remaps: usize = 0,
    frees: usize = 0,
    requested_bytes: usize = 0,
    live_bytes: usize = 0,

    const Snapshot = struct {
        allocs: usize,
        resizes: usize,
        remaps: usize,
        frees: usize,
        requested_bytes: usize,
        live_bytes: usize,
    };

    fn snapshot(self: *const CountingAllocator) Snapshot {
        return .{
            .allocs = self.allocs,
            .resizes = self.resizes,
            .remaps = self.remaps,
            .frees = self.frees,
            .requested_bytes = self.requested_bytes,
            .live_bytes = self.live_bytes,
        };
    }

    fn allocator(self: *CountingAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr);
        if (ptr != null) {
            self.allocs += 1;
            self.requested_bytes += len;
            self.live_bytes += len;
        }
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.child.rawResize(memory, alignment, new_len, ret_addr);
        if (ok) {
            self.resizes += 1;
            if (new_len > memory.len) {
                const delta = new_len - memory.len;
                self.requested_bytes += delta;
                self.live_bytes += delta;
            } else {
                self.live_bytes -|= (memory.len - new_len);
            }
        }
        return ok;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr);
        if (ptr != null) {
            self.remaps += 1;
            if (new_len > memory.len) {
                const delta = new_len - memory.len;
                self.requested_bytes += delta;
                self.live_bytes += delta;
            } else {
                self.live_bytes -|= (memory.len - new_len);
            }
        }
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.frees += 1;
        self.live_bytes -|= memory.len;
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

const BenchEnv = struct {
    backing: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }),
    counter: CountingAllocator,

    fn initInPlace(self: *BenchEnv) void {
        self.backing = .{};
        self.counter = .{ .child = self.backing.allocator() };
    }

    fn deinit(self: *BenchEnv) void {
        const check = self.backing.deinit();
        std.debug.assert(check == .ok);
    }

    fn allocator(self: *BenchEnv) Allocator {
        return self.counter.allocator();
    }

    fn snapshot(self: *const BenchEnv) CountingAllocator.Snapshot {
        return self.counter.snapshot();
    }
};

fn printMetrics(
    name: []const u8,
    ops: usize,
    elapsed_ns: i64,
    before: CountingAllocator.Snapshot,
    after: CountingAllocator.Snapshot,
) void {
    const fops: f64 = @floatFromInt(ops);
    const ns_per_op: f64 = @as(f64, @floatFromInt(elapsed_ns)) / fops;
    const allocs_per_op: f64 = @as(f64, @floatFromInt(after.allocs - before.allocs)) / fops;
    const bytes_per_op: f64 = @as(f64, @floatFromInt(after.requested_bytes - before.requested_bytes)) / fops;
    const live_delta: isize = @as(isize, @intCast(after.live_bytes)) - @as(isize, @intCast(before.live_bytes));
    std.debug.print(
        "[obs-bench] {s:<44} ops={d:<8} ns/op={d:>9.1}  allocs/op={d:>6.2}  bytes/op={d:>8.1}  live_delta={d}\n",
        .{ name, ops, ns_per_op, allocs_per_op, bytes_per_op, live_delta },
    );
}

test "benchmark: Observable unobserved set" {
    if (!enabled()) return;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const a = env.allocator();

    const v = try ob.observableValue(i64, void, a, "v", 0, null);
    defer v.destroy();
    v.set(-1, null, null);

    const ops: usize = 500_000;
    const before = env.snapshot();
    const start = nowNs(std.testing.io);
    for (0..ops) |i| {
        v.set(@intCast(i + 1), null, null);
    }
    const elapsed = nowNs(std.testing.io) - start;
    const after = env.snapshot();
    std.mem.doNotOptimizeAway(v.get());
    printMetrics("unobserved ObservableValue.set", ops, elapsed, before, after);
}

test "benchmark: Observable single autorun" {
    if (!enabled()) return;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const a = env.allocator();

    const v = try ob.observableValue(i64, void, a, "v", 0, null);
    defer v.destroy();

    const Ctx = struct {
        v: *ob.ObservableValue(i64, void),
        sum: i64 = 0,
        fn run(self: *@This(), reader: *ob.AutorunReader) !void {
            self.sum += reader.read(i64, self.v.observable());
        }
    };
    var ctx = Ctx{ .v = v };
    const ar = try ob.autorun(a, &ctx, Ctx.run, null);
    defer ar.destroy();
    v.set(-1, null, null);

    const ops: usize = 200_000;
    const before = env.snapshot();
    const start = nowNs(std.testing.io);
    for (0..ops) |i| {
        v.set(@intCast(i + 1), null, null);
    }
    const elapsed = nowNs(std.testing.io) - start;
    const after = env.snapshot();
    std.mem.doNotOptimizeAway(ctx.sum);
    printMetrics("ObservableValue -> 1 Autorun", ops, elapsed, before, after);
}

fn benchFanOut(comptime count: usize, comptime label: []const u8, ops: usize) !void {
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const a = env.allocator();

    const v = try ob.observableValue(i64, void, a, "root", 0, null);
    defer v.destroy();

    const Ctx = struct {
        v: *ob.ObservableValue(i64, void),
        sum: i64 = 0,
        fn run(self: *@This(), reader: *ob.AutorunReader) !void {
            self.sum += reader.read(i64, self.v.observable());
        }
    };
    var ctxs: [count]Ctx = undefined;
    var autoruns: [count]*ob.AutorunObserver(void) = undefined;
    for (0..count) |i| {
        ctxs[i] = .{ .v = v };
        autoruns[i] = try ob.autorun(a, &ctxs[i], Ctx.run, null);
    }
    defer for (autoruns) |ar| ar.destroy();
    v.set(-1, null, null);

    const before = env.snapshot();
    const start = nowNs(std.testing.io);
    for (0..ops) |i| {
        v.set(@intCast(i + 1), null, null);
    }
    const elapsed = nowNs(std.testing.io) - start;
    const after = env.snapshot();
    var total: i64 = 0;
    for (ctxs) |c| total += c.sum;
    std.mem.doNotOptimizeAway(total);
    printMetrics(label, ops, elapsed, before, after);
}

test "benchmark: Observable fan-out 64" {
    if (!enabled()) return;
    try benchFanOut(64, "fan-out 1 ObservableValue -> 64 Autorun", 5_000);
}

test "benchmark: Observable fan-out 256" {
    if (!enabled()) return;
    try benchFanOut(256, "fan-out 1 ObservableValue -> 256 Autorun", 1_000);
}

test "benchmark: Observable deep derived chain (20)" {
    if (!enabled()) return;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const a = env.allocator();

    const root = try ob.observableValue(i64, void, a, "root", 0, null);
    defer root.destroy();

    const depth = 20;
    const NodeCtx = struct {
        src: ob.Observable(i64),
        fn compute(self: *@This(), reader: *ob.DerivedReader(void)) !i64 {
            return reader.read(i64, self.src) + 1;
        }
    };
    var ctxs: [depth]NodeCtx = undefined;
    var deriveds: [depth]*ob.Derived(i64, void, void) = undefined;
    var prev = root.observable();
    for (0..depth) |i| {
        ctxs[i] = .{ .src = prev };
        deriveds[i] = try ob.derived(i64, a, &ctxs[i], NodeCtx.compute, null);
        prev = deriveds[i].observable();
    }
    defer {
        var i: usize = depth;
        while (i > 0) {
            i -= 1;
            deriveds[i].destroy();
        }
    }

    const ArCtx = struct {
        leaf: ob.Observable(i64),
        sum: i64 = 0,
        fn run(self: *@This(), reader: *ob.AutorunReader) !void {
            self.sum += reader.read(i64, self.leaf);
        }
    };
    var ar_ctx = ArCtx{ .leaf = prev };
    const ar = try ob.autorun(a, &ar_ctx, ArCtx.run, null);
    defer ar.destroy();
    root.set(-1, null, null);

    const ops: usize = 50_000;
    const before = env.snapshot();
    const start = nowNs(std.testing.io);
    for (0..ops) |i| {
        root.set(@intCast(i + 1), null, null);
    }
    const elapsed = nowNs(std.testing.io) - start;
    const after = env.snapshot();
    std.mem.doNotOptimizeAway(ar_ctx.sum);
    printMetrics("deep chain (20 Derived -> Autorun)", ops, elapsed, before, after);
}

test "benchmark: Observable diamond DAG" {
    if (!enabled()) return;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const a = env.allocator();

    const root = try ob.observableValue(i64, void, a, "root", 0, null);
    defer root.destroy();

    const LeftCtx = struct {
        root: ob.Observable(i64),
        fn compute(self: *@This(), reader: *ob.DerivedReader(void)) !i64 {
            return reader.read(i64, self.root) * 2;
        }
    };
    const RightCtx = struct {
        root: ob.Observable(i64),
        fn compute(self: *@This(), reader: *ob.DerivedReader(void)) !i64 {
            return reader.read(i64, self.root) + 3;
        }
    };
    var left_ctx = LeftCtx{ .root = root.observable() };
    var right_ctx = RightCtx{ .root = root.observable() };
    const left = try ob.derived(i64, a, &left_ctx, LeftCtx.compute, null);
    defer left.destroy();
    const right = try ob.derived(i64, a, &right_ctx, RightCtx.compute, null);
    defer right.destroy();

    const JoinCtx = struct {
        left: ob.Observable(i64),
        right: ob.Observable(i64),
        fn compute(self: *@This(), reader: *ob.DerivedReader(void)) !i64 {
            return reader.read(i64, self.left) + reader.read(i64, self.right);
        }
    };
    var join_ctx = JoinCtx{ .left = left.observable(), .right = right.observable() };
    const join = try ob.derived(i64, a, &join_ctx, JoinCtx.compute, null);
    defer join.destroy();

    const ArCtx = struct {
        join: ob.Observable(i64),
        sum: i64 = 0,
        fn run(self: *@This(), reader: *ob.AutorunReader) !void {
            self.sum += reader.read(i64, self.join);
        }
    };
    var ar_ctx = ArCtx{ .join = join.observable() };
    const ar = try ob.autorun(a, &ar_ctx, ArCtx.run, null);
    defer ar.destroy();
    root.set(-1, null, null);

    const ops: usize = 100_000;
    const before = env.snapshot();
    const start = nowNs(std.testing.io);
    for (0..ops) |i| {
        root.set(@intCast(i + 1), null, null);
    }
    const elapsed = nowNs(std.testing.io) - start;
    const after = env.snapshot();
    std.mem.doNotOptimizeAway(ar_ctx.sum);
    printMetrics("diamond DAG (root -> d1,d2 -> d3 -> ar)", ops, elapsed, before, after);
}

test "benchmark: Observable wide dependency set (100 deps)" {
    if (!enabled()) return;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const a = env.allocator();

    const dep_count = 100;
    var sources: [dep_count]*ob.ObservableValue(i64, void) = undefined;
    var handles: [dep_count]ob.Observable(i64) = undefined;
    for (0..dep_count) |i| {
        sources[i] = try ob.observableValue(i64, void, a, "dep", @intCast(i), null);
        handles[i] = sources[i].observable();
    }
    defer for (sources) |s| s.destroy();

    const SumCtx = struct {
        deps: []const ob.Observable(i64),
        fn compute(self: *@This(), reader: *ob.DerivedReader(void)) !i64 {
            var total: i64 = 0;
            for (self.deps) |dep| total += reader.read(i64, dep);
            return total;
        }
    };
    var sum_ctx = SumCtx{ .deps = &handles };
    const derived_sum = try ob.derived(i64, a, &sum_ctx, SumCtx.compute, null);
    defer derived_sum.destroy();

    const ArCtx = struct {
        sum_obs: ob.Observable(i64),
        last: i64 = 0,
        fn run(self: *@This(), reader: *ob.AutorunReader) !void {
            self.last = reader.read(i64, self.sum_obs);
        }
    };
    var ar_ctx = ArCtx{ .sum_obs = derived_sum.observable() };
    const ar = try ob.autorun(a, &ar_ctx, ArCtx.run, null);
    defer ar.destroy();
    sources[0].set(-1, null, null);

    const ops: usize = 5_000;
    const before = env.snapshot();
    const start = nowNs(std.testing.io);
    for (0..ops) |i| {
        sources[i % dep_count].set(@intCast(i + 1000), null, null);
    }
    const elapsed = nowNs(std.testing.io) - start;
    const after = env.snapshot();
    std.mem.doNotOptimizeAway(ar_ctx.last);
    printMetrics("wide Derived recompute (100 dependencies)", ops, elapsed, before, after);
}

test "benchmark: Observable batched transaction (10 sources)" {
    if (!enabled()) return;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const a = env.allocator();

    const count = 10;
    var sources: [count]*ob.ObservableValue(i64, void) = undefined;
    var handles: [count]ob.Observable(i64) = undefined;
    for (0..count) |i| {
        sources[i] = try ob.observableValue(i64, void, a, "s", 0, null);
        handles[i] = sources[i].observable();
    }
    defer for (sources) |s| s.destroy();

    const ArCtx = struct {
        deps: []const ob.Observable(i64),
        sum: i64 = 0,
        fn run(self: *@This(), reader: *ob.AutorunReader) !void {
            var acc: i64 = 0;
            for (self.deps) |dep| acc += reader.read(i64, dep);
            self.sum += acc;
        }
    };
    var ar_ctx = ArCtx{ .deps = &handles };
    const ar = try ob.autorun(a, &ar_ctx, ArCtx.run, null);
    defer ar.destroy();

    const TxCtx = struct {
        sources: []*ob.ObservableValue(i64, void),
        step: i64,
        fn run(self: *@This(), tx: ob.ITransaction) !void {
            for (self.sources, 0..) |s, idx| {
                s.set(self.step + @as(i64, @intCast(idx)), tx, null);
            }
        }
    };
    var warm = TxCtx{ .sources = &sources, .step = -100 };
    try ob.transaction(a, &warm, null, TxCtx.run);

    const ops: usize = 50_000;
    const before = env.snapshot();
    const start = nowNs(std.testing.io);
    for (0..ops) |i| {
        var tx_ctx = TxCtx{ .sources = &sources, .step = @intCast(i + 1) };
        try ob.transaction(a, &tx_ctx, null, TxCtx.run);
    }
    const elapsed = nowNs(std.testing.io) - start;
    const after = env.snapshot();
    std.mem.doNotOptimizeAway(ar_ctx.sum);
    printMetrics("batched transaction (10 sources -> 1 ar)", ops, elapsed, before, after);
}

test "benchmark: Observable runOnChange steady-state" {
    if (!enabled()) return;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const a = env.allocator();

    const v = try ob.observableValue(i64, i64, a, "v", 0, null);
    defer v.destroy();

    const Ctx = struct {
        sum: i64 = 0,
        fn onChange(self: *@This(), value: i64, prev: i64, deltas: []const i64) !void {
            self.sum += value - prev;
            for (deltas) |d| self.sum += d;
        }
    };
    var ctx = Ctx{};
    const watcher = try ob.runOnChange(i64, i64, a, v.observable(), &ctx, Ctx.onChange);
    defer watcher.destroy();
    v.set(-1, null, 1);

    const ops: usize = 100_000;
    const before = env.snapshot();
    const start = nowNs(std.testing.io);
    for (0..ops) |i| {
        v.set(@intCast(i + 1), null, 1);
    }
    const elapsed = nowNs(std.testing.io) - start;
    const after = env.snapshot();
    std.mem.doNotOptimizeAway(ctx.sum);
    printMetrics("runOnChange steady-state (with delta)", ops, elapsed, before, after);
}

test "benchmark: Observable recordChanges steady-state" {
    if (!enabled()) return;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const a = env.allocator();

    const v1 = try ob.observableValue(i64, i64, a, "v1", 0, null);
    defer v1.destroy();
    const v2 = try ob.observableValue(i64, i64, a, "v2", 0, null);
    defer v2.destroy();

    const Entries = struct {
        v1: ob.Observable(i64),
        v2: ob.Observable(i64),
    };
    const tracker = try ob.recordChanges(Entries, i64, a, .{
        .v1 = v1.observable(),
        .v2 = v2.observable(),
    });
    defer tracker.destroy();

    const Ctx = struct {
        sum: i64 = 0,
        fn run(self: *@This(), _: *ob.AutorunReader, summary_ptr: **ob.RecordChangesSummary(Entries, i64)) !void {
            const s = summary_ptr.*;
            self.sum += (s.value(i64, "v1") orelse 0) + (s.value(i64, "v2") orelse 0);
            self.sum += @intCast(s.changes.items.len);
        }
    };
    var ctx = Ctx{};
    const ar = try ob.autorunHandleChanges(
        *ob.RecordChangesSummary(Entries, i64),
        a,
        .{},
        tracker.handle(),
        &ctx,
        Ctx.run,
    );
    defer ar.destroy();
    v1.set(-1, null, 1);
    v1.set(-2, null, 1);

    const ops: usize = 50_000;
    const before = env.snapshot();
    const start = nowNs(std.testing.io);
    for (0..ops) |i| {
        v1.set(@intCast(i + 1), null, 1);
    }
    const elapsed = nowNs(std.testing.io) - start;
    const after = env.snapshot();
    std.mem.doNotOptimizeAway(ctx.sum);
    printMetrics("recordChanges steady-state (2 fields)", ops, elapsed, before, after);
}

test "benchmark: Observable lifecycle (create/subscribe/destroy)" {
    if (!enabled()) return;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();
    const a = env.allocator();

    var emitter = event.Emitter(i64).init(a);
    defer emitter.deinit();
    const owner = ob.DebugOwner{ .name = "Owner" };

    const Getter = struct {
        val: i64 = 0,
        fn get(self: *@This(), args: ?i64) !i64 {
            return args orelse self.val;
        }
    };
    var getter = Getter{};

    const ops: usize = 50_000;
    const before = env.snapshot();
    const start = nowNs(std.testing.io);
    for (0..ops) |_| {
        const from_ev = try ob.observableFromEventOpts(
            i64,
            i64,
            a,
            .{ .owner = &owner, .debug_name = "field" },
            &emitter,
            &getter,
            Getter.get,
            null,
        );
        from_ev.destroy();
    }
    const elapsed = nowNs(std.testing.io) - start;
    const after = env.snapshot();
    printMetrics("FromEventObservable create+destroy", ops, elapsed, before, after);
}
