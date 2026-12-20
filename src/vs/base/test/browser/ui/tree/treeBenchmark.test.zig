// Benchmark suite for `src/vs/base/browser/ui/tree/*`.
//
// Measures wall time (ns/op) and heap allocation activity (allocs/op, bytes/op,
// live_delta) across the tree models and views: IndexTreeModel, ObjectTreeModel,
// CompressedObjectTreeModel, AbstractTree, ObjectTree, CompressibleObjectTree,
// IndexTree, DataTree, and AsyncDataTree / CompressibleAsyncDataTree.
//
// Run with:
//   zig build bench-tree -Doptimize=ReleaseFast
//   zig build bench-tree -Doptimize=ReleaseFast -Dtree-bench-filter="CompressedObjectTreeModel"
const std = @import("std");
const build_options = @import("build_options");
const ui = @import("ui");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const list = @import("../../../../browser/ui/list/list.zig");
const tree = @import("../../../../browser/ui/tree/tree.zig");
const index_tree_model = @import("../../../../browser/ui/tree/indexTreeModel.zig");
const object_tree_model = @import("../../../../browser/ui/tree/objectTreeModel.zig");
const compressed_model = @import("../../../../browser/ui/tree/compressedObjectTreeModel.zig");
const abstract_tree = @import("../../../../browser/ui/tree/abstractTree.zig");
const object_tree = @import("../../../../browser/ui/tree/objectTree.zig");
const compressible_tree = @import("../../../../browser/ui/tree/objectTree.zig");
const index_tree = @import("../../../../browser/ui/tree/indexTree.zig");
const data_tree = @import("../../../../browser/ui/tree/dataTree.zig");
const async_tree = @import("../../../../browser/ui/tree/asyncDataTree.zig");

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

fn reportMetric(
    name: []const u8,
    ops: usize,
    elapsed_ns: i64,
    before: CountingAllocator.Snapshot,
    after: CountingAllocator.Snapshot,
    sink: usize,
) void {
    const ops_f: f64 = @floatFromInt(@max(ops, 1));
    const ns_per_op = @as(f64, @floatFromInt(elapsed_ns)) / ops_f;
    const allocs_delta = after.allocs - before.allocs;
    const allocs_per_op = @as(f64, @floatFromInt(allocs_delta)) / ops_f;
    const bytes_delta = after.requested_bytes - before.requested_bytes;
    const bytes_per_op = @as(f64, @floatFromInt(bytes_delta)) / ops_f;
    const live_delta: i64 = @as(i64, @intCast(after.live_bytes)) - @as(i64, @intCast(before.live_bytes));
    std.debug.print(
        "[tree-bench] {s:<48} ops={d:<5} {d:>9.1} ns/op  allocs/op={d:>8.2}  bytes/op={d:>10.1}  live_delta={d}  (sink={d})\n",
        .{ name, ops, ns_per_op, allocs_per_op, bytes_per_op, live_delta, sink },
    );
}

const BenchEnv = struct {
    backing: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }),
    counter: CountingAllocator,
    fixture_arena: std.heap.ArenaAllocator,

    fn initInPlace(self: *BenchEnv) void {
        self.backing = .{};
        self.counter = .{ .child = self.backing.allocator() };
        self.fixture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    }

    fn deinit(self: *BenchEnv) void {
        self.fixture_arena.deinit();
        const check = self.backing.deinit();
        std.debug.assert(check == .ok);
    }

    fn allocator(self: *BenchEnv) Allocator {
        return self.counter.allocator();
    }

    fn fixtureAllocator(self: *BenchEnv) Allocator {
        return self.fixture_arena.allocator();
    }
};

// Fixture helpers: deterministic ID strings backed by fixture_arena so ID lookup
// itself never allocates during benchmark loops.
const IdTable = struct {
    labels: [][]const u8,

    fn init(allocator: Allocator, max_id: usize) !IdTable {
        const labels = try allocator.alloc([]const u8, max_id);
        for (0..max_id) |i| {
            labels[i] = try std.fmt.allocPrint(allocator, "node-{d}", .{i});
        }
        return .{ .labels = labels };
    }

    fn getId(ctx: *anyopaque, element: i32) []const u8 {
        const self: *const IdTable = @ptrCast(@alignCast(ctx));
        if (element < 0) return "neg";
        const idx: usize = @intCast(element);
        if (idx < self.labels.len) return self.labels[idx];
        return "extra";
    }

    fn provider(self: *IdTable) tree.IdentityProvider(i32) {
        return .{ .context = @ptrCast(self), .get_id = getId };
    }
};

/// Builds a 3-level nested tree of `TreeElement(i32)`:
/// `top_count` top folders x `mid_count` subfolders x `leaf_count` leaves.
/// Total nodes = top_count * (1 + mid_count * (1 + leaf_count)).
fn buildIndexElements(
    allocator: Allocator,
    top_count: usize,
    mid_count: usize,
    leaf_count: usize,
    id_offset: i32,
) ![]tree.TreeElement(i32) {
    const Elem = tree.TreeElement(i32);
    const tops = try allocator.alloc(Elem, top_count);
    var next_id: i32 = id_offset;
    for (0..top_count) |t| {
        const top_id = next_id;
        next_id += 1;
        const mids = try allocator.alloc(Elem, mid_count);
        for (0..mid_count) |m| {
            const mid_id = next_id;
            next_id += 1;
            const leaves = try allocator.alloc(Elem, leaf_count);
            for (0..leaf_count) |l| {
                leaves[l] = .{ .element = next_id };
                next_id += 1;
            }
            mids[m] = .{ .element = mid_id, .children = leaves, .collapsible = true };
        }
        tops[t] = .{ .element = top_id, .children = mids, .collapsible = true };
    }
    return tops;
}

/// Builds a 3-level nested tree of `ObjectTreeElement(i32)`.
fn buildObjectElements(
    allocator: Allocator,
    top_count: usize,
    mid_count: usize,
    leaf_count: usize,
    id_offset: i32,
) ![]object_tree_model.ObjectTreeElement(i32) {
    const Elem = object_tree_model.ObjectTreeElement(i32);
    const tops = try allocator.alloc(Elem, top_count);
    var next_id: i32 = id_offset;
    for (0..top_count) |t| {
        const top_id = next_id;
        next_id += 1;
        const mids = try allocator.alloc(Elem, mid_count);
        for (0..mid_count) |m| {
            const mid_id = next_id;
            next_id += 1;
            const leaves = try allocator.alloc(Elem, leaf_count);
            for (0..leaf_count) |l| {
                leaves[l] = .{ .element = next_id };
                next_id += 1;
            }
            mids[m] = .{ .element = mid_id, .children = leaves, .collapsible = true };
        }
        tops[t] = .{ .element = top_id, .children = mids, .collapsible = true };
    }
    return tops;
}

/// Builds a compressible tree with `branch_count` top folders, each starting
/// with a compressible single-child chain of length `chain_len`, followed by
/// `leaf_count` incompressible leaf children.
fn buildCompressedElements(
    allocator: Allocator,
    branch_count: usize,
    chain_len: usize,
    leaf_count: usize,
    id_offset: i32,
) ![]compressed_model.CompressedTreeElement(i32) {
    const Elem = compressed_model.CompressedTreeElement(i32);
    const roots = try allocator.alloc(Elem, branch_count);
    var next_id: i32 = id_offset;
    for (0..branch_count) |b| {
        const leaves = try allocator.alloc(Elem, leaf_count);
        for (0..leaf_count) |l| {
            leaves[l] = .{ .element = next_id, .incompressible = true };
            next_id += 1;
        }
        var current_children: []const Elem = leaves;
        var step: usize = 0;
        while (step < chain_len) : (step += 1) {
            const node_id = next_id;
            next_id += 1;
            const node = Elem{
                .element = node_id,
                .children = current_children,
                .collapsible = true,
                .incompressible = false,
            };
            if (step + 1 == chain_len) {
                roots[b] = node;
            } else {
                const wrapper = try allocator.alloc(Elem, 1);
                wrapper[0] = node;
                current_children = wrapper;
            }
        }
    }
    return roots;
}

const BenchFilter = struct {
    modulus: i32 = 3,
    fn filter(ctx: *anyopaque, element: i32, _: tree.TreeVisibility) tree.TreeVisibility {
        const self: *const BenchFilter = @ptrCast(@alignCast(ctx));
        return if (@mod(element, self.modulus) == 0) .hidden else .visible;
    }
};

var bench_renderer_context: u8 = 0;

fn benchTextTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    return @ptrCast(try container.appendChild(try container.ownerDocument().createText("")));
}

fn benchObjectElement(
    _: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const node: *const object_tree.ObjectTree(i32).Model.Node = @ptrCast(@alignCast(element));
    const value = node.element orelse return;
    const ch: u21 = @intCast('0' + @as(u8, @intCast(@mod(@max(value, 0), 10))));
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(ch, &buffer) catch return error.InvalidCodepoint;
    const text: *ui.Node = @ptrCast(@alignCast(template));
    try text.setTextContent(buffer[0..len]);
}

fn benchCompressedElement(
    _: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const node: *const compressible_tree.CompressibleObjectTree(i32).Node = @ptrCast(@alignCast(element));
    const compressed = node.element orelse return;
    if (compressed.elements.len == 0) return;
    const ch: u21 = @intCast('0' + @as(u8, @intCast(@mod(@max(compressed.elements[0], 0), 10))));
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(ch, &buffer) catch return error.InvalidCodepoint;
    const text: *ui.Node = @ptrCast(@alignCast(template));
    try text.setTextContent(buffer[0..len]);
}

fn benchObjectRenderer() list.DomRenderer {
    return .{
        .context = @ptrCast(&bench_renderer_context),
        .render_template = benchTextTemplate,
        .render_element = benchObjectElement,
    };
}

fn benchCompressedRenderer() list.DomRenderer {
    return .{
        .context = @ptrCast(&bench_renderer_context),
        .render_template = benchTextTemplate,
        .render_element = benchCompressedElement,
    };
}

test "benchmark: Tree IndexTreeModel" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();

    const Model = index_tree_model.IndexTreeModel(i32);
    const fa = env.fixtureAllocator();
    const elements = try buildIndexElements(fa, 20, 5, 10, 1); // 20 * (1 + 5*11) = 1120 nodes
    const alt_elements = try buildIndexElements(fa, 20, 5, 10, 1);
    // Mutate ~10% of leaves in alt_elements for partial smart-splice diff.
    for (0..20) |t| {
        const mids = @constCast(alt_elements[t].children);
        const leaves = @constCast(mids[0].children);
        leaves[0].element += 5000;
    }
    var ids = try IdTable.init(fa, 10000);
    const id_provider = ids.provider();

    // 1. Initial build via splice
    {
        const ops: usize = 30;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var model = try Model.init(env.allocator(), "bench", 0, .{});
            try model.splice(&.{0}, 0, elements);
            sink +%= model.root.render_node_count;
            model.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("IndexTreeModel.splice(build 1120)", ops, elapsed, before, after, sink);
    }

    // 2. Replace slice in middle of wide sibling list (non-smart)
    {
        var model = try Model.init(env.allocator(), "bench", 0, .{});
        defer model.deinit();
        const flat_500 = try fa.alloc(tree.TreeElement(i32), 500);
        for (0..500) |i| flat_500[i] = .{ .element = @intCast(i + 1) };
        const patch_100 = try fa.alloc(tree.TreeElement(i32), 100);
        for (0..100) |i| patch_100[i] = .{ .element = @intCast(i + 1000) };
        try model.splice(&.{0}, 0, flat_500);

        const ops: usize = 200;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            try model.splice(&.{200}, 100, patch_100);
            sink +%= model.root.render_node_count;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("IndexTreeModel.splice(replace mid 100/500)", ops, elapsed, before, after, sink);
    }

    // 3. Smart splice (unchanged 1120 nodes, diff_depth=3)
    {
        var model = try Model.init(env.allocator(), "bench", 0, .{});
        defer model.deinit();
        try model.splice(&.{0}, 0, elements);

        const ops: usize = 50;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            try model.spliceWithOptions(&.{0}, std.math.maxInt(usize), elements, .{
                .identity_provider = id_provider,
                .diff_depth = 3,
            });
            sink +%= model.root.render_node_count;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("IndexTreeModel.spliceSmart(unchanged 1120)", ops, elapsed, before, after, sink);
    }

    // 4. Smart splice (partial diff, diff_depth=3)
    {
        var model = try Model.init(env.allocator(), "bench", 0, .{});
        defer model.deinit();
        try model.splice(&.{0}, 0, elements);

        const ops: usize = 50;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const target = if (i % 2 == 0) alt_elements else elements;
            try model.spliceWithOptions(&.{0}, std.math.maxInt(usize), target, .{
                .identity_provider = id_provider,
                .diff_depth = 3,
            });
            sink +%= model.root.render_node_count;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("IndexTreeModel.spliceSmart(partial diff 1120)", ops, elapsed, before, after, sink);
    }

    // 5. setCollapsed + expandTo + refilter + collectRendered
    {
        var model = try Model.init(env.allocator(), "bench", 0, .{});
        defer model.deinit();
        try model.splice(&.{0}, 0, elements);

        const ops: usize = 200;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const top = i % 20;
            const mid = (i / 20) % 5;
            _ = try model.setCollapsed(&.{ top, mid }, true, false);
            _ = try model.setCollapsed(&.{ top, mid }, false, false);
            sink +%= model.root.render_node_count;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("IndexTreeModel.setCollapsed(toggle pair)", ops, elapsed, before, after, sink);

        var filter_state = BenchFilter{ .modulus = 3 };
        try model.setFilter(.{ .context = &filter_state, .filter = BenchFilter.filter });
        const refilter_ops: usize = 100;
        sink = 0;
        const before_rf = env.counter.snapshot();
        const t_rf = nowNs(std.testing.io);
        for (0..refilter_ops) |i| {
            filter_state.modulus = if (i % 2 == 0) 3 else 5;
            try model.refilter();
            sink +%= model.root.render_node_count;
        }
        const elapsed_rf = nowNs(std.testing.io) - t_rf;
        const after_rf = env.counter.snapshot();
        reportMetric("IndexTreeModel.refilter(1120)", refilter_ops, elapsed_rf, before_rf, after_rf, sink);

        // Filtered collapse/expand pair (must NOT refilter the whole tree)
        const filt_col_ops: usize = 500;
        sink = 0;
        const before_fc = env.counter.snapshot();
        const t_fc = nowNs(std.testing.io);
        for (0..filt_col_ops) |i| {
            const loc = [_]usize{ i % 20, (i / 20) % 5 };
            _ = try model.setCollapsed(&loc, true, false);
            _ = try model.setCollapsed(&loc, false, false);
            sink +%= model.root.render_node_count;
        }
        const elapsed_fc = nowNs(std.testing.io) - t_fc;
        const after_fc = env.counter.snapshot();
        reportMetric("IndexTreeModel.setCollapsed(filtered pair)", filt_col_ops, elapsed_fc, before_fc, after_fc, sink);

        try model.setFilter(null);
        var rendered: std.ArrayList(*Model.Node) = .empty;
        defer rendered.deinit(env.allocator());
        try model.collectRendered(env.allocator(), &rendered); // warmup capacity
        const collect_ops: usize = 200;
        sink = 0;
        const before_c = env.counter.snapshot();
        const t_c = nowNs(std.testing.io);
        for (0..collect_ops) |_| {
            rendered.clearRetainingCapacity();
            try model.collectRendered(env.allocator(), &rendered);
            sink +%= rendered.items.len;
        }
        const elapsed_c = nowNs(std.testing.io) - t_c;
        const after_c = env.counter.snapshot();
        reportMetric("IndexTreeModel.collectRendered(1120)", collect_ops, elapsed_c, before_c, after_c, sink);
    }
}

test "benchmark: Tree ObjectTreeModel" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();

    const Model = object_tree_model.ObjectTreeModel(i32);
    const fa = env.fixtureAllocator();
    const elements = try buildObjectElements(fa, 20, 5, 10, 1); // 1120 nodes
    var ids = try IdTable.init(fa, 10000);
    const id_provider = ids.provider();

    // 1. Initial build
    {
        const ops: usize = 30;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var model = try Model.init(env.allocator(), "bench", false);
            try model.setChildren(null, elements);
            sink +%= model.size();
            model.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("ObjectTreeModel.setChildren(build 1120)", ops, elapsed, before, after, sink);
    }

    // 2. Repeated full refresh (no identity provider)
    {
        var model = try Model.init(env.allocator(), "bench", false);
        defer model.deinit();
        try model.setChildren(null, elements);

        const ops: usize = 30;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            try model.setChildren(null, elements);
            sink +%= model.size();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("ObjectTreeModel.setChildren(full refresh 1120)", ops, elapsed, before, after, sink);
    }

    // 3. Smart refresh with identity provider
    {
        var model = try Model.init(env.allocator(), "bench", false);
        defer model.deinit();
        try model.setChildren(null, elements);

        const ops: usize = 50;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            try model.setChildrenWithOptions(null, elements, .{
                .diff_identity_provider = id_provider,
                .diff_depth = 3,
            });
            sink +%= model.size();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("ObjectTreeModel.setChildren(smart refresh 1120)", ops, elapsed, before, after, sink);
    }

    // 4. Branch update (10 children under 1 subfolder)
    {
        var model = try Model.init(env.allocator(), "bench", false);
        defer model.deinit();
        try model.setChildren(null, elements);
        const branch_parent = elements[10].children[2].element;
        const branch_children = elements[10].children[2].children;

        const ops: usize = 200;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            try model.setChildren(branch_parent, branch_children);
            sink +%= model.size();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("ObjectTreeModel.setChildren(branch 10)", ops, elapsed, before, after, sink);
    }

    // 5. setCollapsed + setCollapsible + expandTo
    {
        var model = try Model.init(env.allocator(), "bench", false);
        defer model.deinit();
        try model.setChildren(null, elements);

        const ops: usize = 200;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const mid = elements[i % 20].children[(i / 20) % 5];
            const leaf = mid.children[0].element;
            _ = try model.setCollapsed(mid.element, true, false);
            try model.expandTo(leaf);
            _ = try model.setCollapsible(leaf, true);
            _ = try model.setCollapsible(leaf, false);
            sink +%= if (model.isCollapsed(mid.element)) 1 else 0;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("ObjectTreeModel.collapse+expandTo+collapsible", ops, elapsed, before, after, sink);
    }
}

test "benchmark: Tree CompressedObjectTreeModel" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();

    const Model = compressed_model.CompressedObjectTreeModel(i32);
    const Elem = compressed_model.CompressedTreeElement(i32);
    const fa = env.fixtureAllocator();
    // 60 branches x (chain of 4 + 6 leaves) = 600 nodes
    const elements = try buildCompressedElements(fa, 60, 4, 6, 1);

    // 1. Standalone compress + decompress
    {
        const ops: usize = 40;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            for (elements) |root_el| {
                const c = try compressed_model.compress(i32, env.allocator(), root_el);
                defer compressed_model.freeCompressed(i32, env.allocator(), c);
                const d = try compressed_model.decompress(i32, env.allocator(), c);
                defer compressed_model.freeDecompressed(i32, env.allocator(), d);
                sink +%= c.element.elements.len +% d.children.len;
            }
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("compress + decompress(600 nodes)", ops, elapsed, before, after, sink);
    }

    // 2. Initial build
    {
        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            var model = try Model.init(env.allocator(), "bench", true);
            try model.setChildren(null, elements);
            sink +%= model.size();
            model.deinit();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("CompressedModel.setChildren(build 600)", ops, elapsed, before, after, sink);
    }

    // 3. Root refresh
    {
        var model = try Model.init(env.allocator(), "bench", true);
        defer model.deinit();
        try model.setChildren(null, elements);

        const ops: usize = 20;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            try model.setChildren(null, elements);
            sink +%= model.size();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("CompressedModel.setChildren(root refresh 600)", ops, elapsed, before, after, sink);
    }

    // 4. Targeted branch update (same compressed group membership)
    {
        var model = try Model.init(env.allocator(), "bench", true);
        defer model.deinit();
        try model.setChildren(null, elements);
        // Find the bottom element of branch 30's chain (has 6 leaves).
        var cur = elements[30];
        while (cur.children.len == 1) cur = cur.children[0];
        const group_tail = cur.element;
        const group_leaves = cur.children;

        const ops: usize = 100;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            try model.setChildren(group_tail, group_leaves);
            sink +%= model.size();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("CompressedModel.setChildren(branch same-group)", ops, elapsed, before, after, sink);
    }

    // 5. Targeted branch update (regrouping inside 60 root siblings!)
    {
        var model = try Model.init(env.allocator(), "bench", true);
        defer model.deinit();
        try model.setChildren(null, elements);
        const branch_head = elements[30].element;
        const branch_chain = elements[30].children;
        const split_children = [_]Elem{
            .{ .element = 9001, .incompressible = true },
            .{ .element = 9002, .incompressible = true },
        };

        const ops: usize = 60;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            if (i % 2 == 0) {
                try model.setChildren(branch_head, &split_children);
            } else {
                try model.setChildren(branch_head, branch_chain);
            }
            sink +%= model.size();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("CompressedModel.setChildren(branch regroup)", ops, elapsed, before, after, sink);
    }

    // 6. setCollapsed + setCompressionEnabled toggle
    {
        var model = try Model.init(env.allocator(), "bench", true);
        defer model.deinit();
        try model.setChildren(null, elements);

        const ops: usize = 200;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            const el = elements[i % elements.len].element;
            _ = try model.setCollapsed(el, true, false);
            _ = try model.setCollapsed(el, false, false);
            sink +%= if (model.isCollapsed(el)) 1 else 0;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("CompressedModel.setCollapsed(toggle pair)", ops, elapsed, before, after, sink);

        const toggle_ops: usize = 10;
        sink = 0;
        const before_t = env.counter.snapshot();
        const t_t = nowNs(std.testing.io);
        for (0..toggle_ops) |i| {
            try model.setCompressionEnabled(i % 2 == 1);
            sink +%= model.size();
        }
        const elapsed_t = nowNs(std.testing.io) - t_t;
        const after_t = env.counter.snapshot();
        reportMetric("CompressedModel.setCompressionEnabled(600)", toggle_ops, elapsed_t, before_t, after_t, sink);
    }
}

test "benchmark: Tree Views (ObjectTree, CompressibleObjectTree, AbstractTree, IndexTree)" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();

    const fa = env.fixtureAllocator();
    const obj_elements = try buildObjectElements(fa, 20, 5, 10, 1); // 1120 nodes
    var ids = try IdTable.init(fa, 10000);
    const id_provider = ids.provider();

    var bench_window = try ui.Window.init(fa, .{ .cols = 40, .rows = 30 });
    defer bench_window.deinit();
    const bench_doc = bench_window.document();
    const bench_root = try bench_doc.createElement(.div);
    try bench_root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 40 },
        .height = .{ .cells = 30 },
    });
    bench_doc.setRoot(bench_root);
    const rect = ui.Rect.fromFloats(0, 0, 40, 30);

    // 1. ObjectTree: setChildren + refresh, setCollapsed + refresh, steady-state render, sticky scroll render
    {
        const tree_view = try object_tree.ObjectTree(i32).init(
            env.allocator(),
            "bench",
            false,
            .{ .enable_sticky_scroll = true, .sticky_scroll_max_item_count = 3 },
        );
        defer tree_view.deinit();
        tree_view.setDomRenderer(benchObjectRenderer());
        try tree_view.setChildren(null, obj_elements);

        // setChildren + refresh
        {
            const ops: usize = 30;
            var sink: usize = 0;
            const before = env.counter.snapshot();
            const t0 = nowNs(std.testing.io);
            for (0..ops) |_| {
                try tree_view.setChildren(null, obj_elements);
                sink +%= tree_view.count();
            }
            const elapsed = nowNs(std.testing.io) - t0;
            const after = env.counter.snapshot();
            reportMetric("ObjectTree.setChildren+refresh(1120)", ops, elapsed, before, after, sink);
        }

        // setCollapsed + refresh
        {
            const ops: usize = 100;
            var sink: usize = 0;
            const before = env.counter.snapshot();
            const t0 = nowNs(std.testing.io);
            for (0..ops) |i| {
                const mid = obj_elements[i % 20].children[(i / 20) % 5].element;
                _ = try tree_view.setCollapsed(mid, true, false);
                _ = try tree_view.setCollapsed(mid, false, false);
                sink +%= tree_view.count();
            }
            const elapsed = nowNs(std.testing.io) - t0;
            const after = env.counter.snapshot();
            reportMetric("ObjectTree.setCollapsed+refresh(pair)", ops, elapsed, before, after, sink);
        }

        // render with sticky scroll active
        {
            try tree_view.renderDom(bench_doc, bench_root, rect, null); // warmup
            try bench_window.paintFrame();
            const ops: usize = 500;
            var sink: usize = 0;
            const before = env.counter.snapshot();
            const t0 = nowNs(std.testing.io);
            for (0..ops) |i| {
                tree_view.view.widget.view.setScrollTop(@floatFromInt((i * 7) % 1000 + 2));
                try tree_view.renderDom(bench_doc, bench_root, rect, null);
                try bench_window.paintFrame();
                sink +%= tree_view.view.stickyScrollNodes().len;
            }
            const elapsed = nowNs(std.testing.io) - t0;
            const after = env.counter.snapshot();
            reportMetric("ObjectTree.renderDom+paintFrame(sticky scroll, 30 rows)", ops, elapsed, before, after, sink);
        }

        // getViewState + restoreViewState
        {
            const ops: usize = 30;
            var sink: usize = 0;
            const before = env.counter.snapshot();
            const t0 = nowNs(std.testing.io);
            for (0..ops) |_| {
                var state = try tree_view.view.getViewState(id_provider);
                defer state.deinit();
                try tree_view.view.restoreViewState(id_provider, &state);
                sink +%= state.expanded.count();
            }
            const elapsed = nowNs(std.testing.io) - t0;
            const after = env.counter.snapshot();
            reportMetric("AbstractTree.getViewState+restoreViewState", ops, elapsed, before, after, sink);
        }

        // selectAll across 1120 rows
        {
            const ops: usize = 200;
            var sink: usize = 0;
            const before = env.counter.snapshot();
            const t0 = nowNs(std.testing.io);
            for (0..ops) |_| {
                tree_view.view.selectAll();
                sink +%= tree_view.getSelection().len;
            }
            const elapsed = nowNs(std.testing.io) - t0;
            const after = env.counter.snapshot();
            reportMetric("AbstractTree.selectAll(1120)", ops, elapsed, before, after, sink);
        }

        // find filter mode toggle
        {
            const FindLabel = struct {
                buf: [16]u8 = undefined,
                fn get(ctx: *anyopaque, raw: *const anyopaque) []const u8 {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    const val: *const i32 = @ptrCast(@alignCast(raw));
                    return std.fmt.bufPrint(&self.buf, "n{d}", .{val.*}) catch "";
                }
            };
            var fl = FindLabel{};
            tree_view.view.setFindLabelProvider(&fl, FindLabel.get);
            tree_view.view.setFindMode(.filter);
            const ops: usize = 40;
            var sink: usize = 0;
            const before = env.counter.snapshot();
            const t0 = nowNs(std.testing.io);
            for (0..ops) |i| {
                try tree_view.view.setFindPattern(if (i % 2 == 0) "10" else "25");
                sink +%= tree_view.count();
            }
            const elapsed = nowNs(std.testing.io) - t0;
            const after = env.counter.snapshot();
            reportMetric("AbstractTree.setFindPattern(filter 1120)", ops, elapsed, before, after, sink);
            try tree_view.view.setFindPattern("");
        }
    }

    // 2. CompressibleObjectTree: sticky scroll render with overflowing compressed ancestors
    {
        const comp_tree = try compressible_tree.CompressibleObjectTree(i32).init(
            env.allocator(),
            "bench",
            true,
            .{ .enable_sticky_scroll = true, .sticky_scroll_max_item_count = 1 },
        );
        defer comp_tree.deinit();
        comp_tree.setDomRenderer(benchCompressedRenderer());

        // Deeply nested branching tree so sticky scroll has >= 3 ancestor levels and overflows max=1
        const leaf_count = 30;
        const leaves = try fa.alloc(compressed_model.CompressedTreeElement(i32), leaf_count);
        for (0..leaf_count) |i| leaves[i] = .{ .element = @intCast(100 + i), .incompressible = true };
        const lvl3 = [_]compressed_model.CompressedTreeElement(i32){
            .{ .element = 4, .children = leaves, .collapsible = true },
            .{ .element = 40, .incompressible = true },
        };
        const lvl2 = [_]compressed_model.CompressedTreeElement(i32){
            .{ .element = 3, .children = &lvl3, .collapsible = true },
            .{ .element = 30, .incompressible = true },
        };
        const lvl1 = [_]compressed_model.CompressedTreeElement(i32){
            .{ .element = 2, .children = &lvl2, .collapsible = true },
            .{ .element = 20, .incompressible = true },
        };
        try comp_tree.setChildren(null, &.{
            .{ .element = 1, .children = &lvl1, .collapsible = true },
        });
        const comp_rect = ui.Rect.fromFloats(0, 0, 40, 10);
        try comp_tree.renderDom(bench_doc, bench_root, comp_rect, null); // warmup
        try bench_window.paintFrame();

        const ops: usize = 500;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |i| {
            comp_tree.view.widget.view.setScrollTop(@floatFromInt(5 + (i % 15)));
            try comp_tree.renderDom(bench_doc, bench_root, comp_rect, null);
            try bench_window.paintFrame();
            sink +%= comp_tree.stickyScrollNodes().len;
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("CompressibleObjectTree.renderDom+paintFrame(sticky overflow)", ops, elapsed, before, after, sink);
    }

    // 3. IndexTree: splice + handleKey collapse/expand
    {
        const idx_elements = try buildIndexElements(fa, 20, 5, 10, 1);
        const itree = try index_tree.IndexTree(i32).init(
            env.allocator(),
            "bench",
            0,
        );
        defer itree.deinit();
        try itree.splice(&.{0}, 0, idx_elements);
        itree.setFocus(true);

        const ops: usize = 200;
        var sink: usize = 0;
        var left = ui.KeyEvent{ .key = .left };
        var right = ui.KeyEvent{ .key = .right };
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            _ = itree.handleKey(&left);
            _ = itree.handleKey(&right);
            sink +%= itree.count();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("IndexTree.handleKey(collapse+expand 1120)", ops, elapsed, before, after, sink);
    }
}

const BenchNode = struct {
    id: usize,
    children: []const *const BenchNode = &.{},
};

fn buildDataGraph(allocator: Allocator, top_count: usize, mid_count: usize, leaf_count: usize) !*const BenchNode {
    var next_id: usize = 1;
    const tops = try allocator.alloc(*const BenchNode, top_count);
    for (0..top_count) |t| {
        const mids = try allocator.alloc(*const BenchNode, mid_count);
        for (0..mid_count) |m| {
            const leaves = try allocator.alloc(*const BenchNode, leaf_count);
            for (0..leaf_count) |l| {
                const leaf = try allocator.create(BenchNode);
                leaf.* = .{ .id = next_id };
                next_id += 1;
                leaves[l] = leaf;
            }
            const mid = try allocator.create(BenchNode);
            mid.* = .{ .id = next_id, .children = leaves };
            next_id += 1;
            mids[m] = mid;
        }
        const top = try allocator.create(BenchNode);
        top.* = .{ .id = next_id, .children = mids };
        next_id += 1;
        tops[t] = top;
    }
    const root = try allocator.create(BenchNode);
    root.* = .{ .id = 0, .children = tops };
    return root;
}

fn buildChainGraph(allocator: Allocator, branch_count: usize, chain_len: usize, leaf_count: usize) !*const BenchNode {
    var next_id: usize = 1;
    const roots = try allocator.alloc(*const BenchNode, branch_count);
    for (0..branch_count) |b| {
        const leaves = try allocator.alloc(*const BenchNode, leaf_count);
        for (0..leaf_count) |l| {
            const leaf = try allocator.create(BenchNode);
            leaf.* = .{ .id = next_id };
            next_id += 1;
            leaves[l] = leaf;
        }
        var current_children: []const *const BenchNode = leaves;
        var step: usize = 0;
        while (step < chain_len) : (step += 1) {
            const node = try allocator.create(BenchNode);
            node.* = .{ .id = next_id, .children = current_children };
            next_id += 1;
            if (step + 1 == chain_len) {
                roots[b] = node;
            } else {
                const wrap = try allocator.alloc(*const BenchNode, 1);
                wrap[0] = node;
                current_children = wrap;
            }
        }
    }
    const root = try allocator.create(BenchNode);
    root.* = .{ .id = 0, .children = roots };
    return root;
}

fn dataGetChildren(_: *anyopaque, element: *const BenchNode) []const *const BenchNode {
    return element.children;
}

fn dataHasChildren(_: *anyopaque, element: *const BenchNode) bool {
    return element.children.len > 0;
}

fn asyncGetChildren(_: *anyopaque, element: async_tree.DataElement(*const BenchNode, *const BenchNode)) async_tree.Children(*const BenchNode) {
    return switch (element) {
        .input => |r| .{ .items = r.children },
        .item => |n| .{ .items = n.children },
    };
}

test "benchmark: Tree DataTree and AsyncDataTree" {
    if (!enabled()) return error.SkipZigTest;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();

    const fa = env.fixtureAllocator();
    const graph = try buildDataGraph(fa, 20, 5, 10); // 1120 nodes
    const chain_graph = try buildChainGraph(fa, 30, 4, 5); // 30 * (4 + 5) = 270 nodes
    var ctx: u8 = 0;

    // 1. DataTree: setInput & updateChildren
    {
        const dt = try data_tree.DataTree(*const BenchNode).init(
            env.allocator(),
            "bench",
            .{ .context = @ptrCast(&ctx), .get_children = dataGetChildren, .has_children = dataHasChildren },
            false,
            .{},
        );
        defer dt.deinit();

        const ops: usize = 30;
        var sink: usize = 0;
        const before = env.counter.snapshot();
        const t0 = nowNs(std.testing.io);
        for (0..ops) |_| {
            try dt.setInput(graph);
            sink +%= dt.count();
        }
        const elapsed = nowNs(std.testing.io) - t0;
        const after = env.counter.snapshot();
        reportMetric("DataTree.setInput(1120 nodes)", ops, elapsed, before, after, sink);
    }

    // 2. AsyncDataTree: setInput + expand + updateChildren + expandTo
    {
        const ATree = async_tree.AsyncDataTree(*const BenchNode, *const BenchNode);
        const at = try ATree.init(
            env.allocator(),
            "bench",
            .{ .context = @ptrCast(&ctx), .has_children = dataHasChildren, .get_children = asyncGetChildren },
            .{},
        );
        defer at.deinit();

        // setInput + expand 20 top folders
        {
            const ops: usize = 15;
            var sink: usize = 0;
            const before = env.counter.snapshot();
            const t0 = nowNs(std.testing.io);
            for (0..ops) |_| {
                _ = try at.setInput(graph);
                for (graph.children) |top| _ = at.expand(top, false);
                sink +%= at.count();
            }
            const elapsed = nowNs(std.testing.io) - t0;
            const after = env.counter.snapshot();
            reportMetric("AsyncDataTree.setInput+expand(20 folders)", ops, elapsed, before, after, sink);
        }

        // updateChildren (recursive refresh of already-expanded tree)
        {
            const ops: usize = 15;
            var sink: usize = 0;
            const before = env.counter.snapshot();
            const t0 = nowNs(std.testing.io);
            for (0..ops) |_| {
                _ = try at.updateChildren(null, true, false);
                sink +%= at.count();
            }
            const elapsed = nowNs(std.testing.io) - t0;
            const after = env.counter.snapshot();
            reportMetric("AsyncDataTree.updateChildren(recursive)", ops, elapsed, before, after, sink);
        }

        // expandTo on deep leaf
        {
            const target_mid = graph.children[10].children[2];
            _ = at.expand(target_mid, false);
            const target_leaf = target_mid.children[0];
            const ops: usize = 200;
            var sink: usize = 0;
            const before = env.counter.snapshot();
            const t0 = nowNs(std.testing.io);
            for (0..ops) |_| {
                at.expandTo(target_leaf);
                sink +%= at.count();
            }
            const elapsed = nowNs(std.testing.io) - t0;
            const after = env.counter.snapshot();
            reportMetric("AsyncDataTree.expandTo(deep leaf)", ops, elapsed, before, after, sink);
        }
    }

    // 3. CompressibleAsyncDataTree: setInput + auto-expand compressed chains + updateChildren
    {
        const CATree = async_tree.CompressibleAsyncDataTree(*const BenchNode, *const BenchNode);
        const cat = try CATree.init(
            env.allocator(),
            "bench",
            .{ .context = @ptrCast(&ctx), .has_children = dataHasChildren, .get_children = asyncGetChildren },
            .{
                .compression_enabled = true,
                .auto_expand_compressed_children = true,
            },
        );
        defer cat.deinit();

        {
            const ops: usize = 10;
            var sink: usize = 0;
            const before = env.counter.snapshot();
            const t0 = nowNs(std.testing.io);
            for (0..ops) |_| {
                _ = try cat.setInput(chain_graph);
                for (chain_graph.children) |branch| _ = cat.expand(branch, false);
                sink +%= cat.count();
            }
            const elapsed = nowNs(std.testing.io) - t0;
            const after = env.counter.snapshot();
            reportMetric("CompressibleAsyncDataTree.setInput+expand(270)", ops, elapsed, before, after, sink);
        }

        {
            const ops: usize = 10;
            var sink: usize = 0;
            const before = env.counter.snapshot();
            const t0 = nowNs(std.testing.io);
            for (0..ops) |_| {
                _ = try cat.updateChildren(null, true, false);
                sink +%= cat.count();
            }
            const elapsed = nowNs(std.testing.io) - t0;
            const after = env.counter.snapshot();
            reportMetric("CompressibleAsyncDataTree.updateChildren(rec)", ops, elapsed, before, after, sink);
        }
    }
}
