// Port of `src/vs/base/test/common/observables/debug.test.ts`.
//
// Adaptation: upstream derives debug names from `@description` comments inside
// the compute functions. Zig has no function-source reflection, so the derived
// values and observable values are created with explicit debug names. The
// upstream autorun whose only purpose is to keep the chain observed is
// replaced by `keepObserved` plus an explicit `get()` before building the
// graph.
const std = @import("std");
const observable = @import("../../../common/observable.zig");
const debugGetDependencyGraph = @import("../../../common/observableInternal/logging/debugGetDependencyGraph.zig");

/// Upstream `debugNamePostProcessor: name => \`name${++idx}\``. The buffer is
/// reused because the graph builder copies each processed name immediately.
const Namer = struct {
    index: usize = 0,
    buffer: [32]u8 = undefined,

    fn process(context: ?*anyopaque, name: []const u8) []const u8 {
        _ = name;
        const self: *Namer = @ptrCast(@alignCast(context.?));
        self.index += 1;
        return std.fmt.bufPrint(&self.buffer, "name{d}", .{self.index}) catch "name";
    }
};

test "debug debugGetDependencyGraph" {
    const allocator = std.testing.allocator;

    const my_observable1 = try observable.observableValue(i32, void, allocator, "myObservable1", 0, null);
    defer my_observable1.destroy();
    const my_observable2 = try observable.observableValue(i32, void, allocator, "myObservable2", 0, null);
    defer my_observable2.destroy();

    const Computed1Context = struct {
        my_observable1: *observable.ObservableValue(i32, void),
        my_observable2: *observable.ObservableValue(i32, void),

        fn compute(self: *@This(), reader: *observable.DerivedReader(void)) anyerror!i32 {
            const value1 = reader.read(i32, self.my_observable1.observable());
            const value2 = reader.read(i32, self.my_observable2.observable());
            return value1 + value2;
        }
    };
    var context1 = Computed1Context{
        .my_observable1 = my_observable1,
        .my_observable2 = my_observable2,
    };
    const my_computed1 = try observable.derivedOpts(
        i32,
        allocator,
        .{ .debug_name = "myComputed1" },
        &context1,
        Computed1Context.compute,
        null,
    );
    defer my_computed1.destroy();

    const Computed2Context = struct {
        my_computed1: *observable.Derived(i32, void, void),
        my_observable1: *observable.ObservableValue(i32, void),
        my_observable2: *observable.ObservableValue(i32, void),

        fn compute(self: *@This(), reader: *observable.DerivedReader(void)) anyerror!i32 {
            const value1 = reader.read(i32, self.my_computed1.observable());
            const value2 = reader.read(i32, self.my_observable1.observable());
            const value3 = reader.read(i32, self.my_observable2.observable());
            return value1 + value2 + value3;
        }
    };
    var context2 = Computed2Context{
        .my_computed1 = my_computed1,
        .my_observable1 = my_observable1,
        .my_observable2 = my_observable2,
    };
    const my_computed2 = try observable.derivedOpts(
        i32,
        allocator,
        .{ .debug_name = "myComputed2" },
        &context2,
        Computed2Context.compute,
        null,
    );
    defer my_computed2.destroy();

    const Computed3Context = struct {
        my_computed2: *observable.Derived(i32, void, void),
        my_observable1: *observable.ObservableValue(i32, void),
        my_observable2: *observable.ObservableValue(i32, void),

        fn compute(self: *@This(), reader: *observable.DerivedReader(void)) anyerror!i32 {
            const value1 = reader.read(i32, self.my_computed2.observable());
            const value2 = reader.read(i32, self.my_observable1.observable());
            const value3 = reader.read(i32, self.my_observable2.observable());
            return value1 + value2 + value3;
        }
    };
    var context3 = Computed3Context{
        .my_computed2 = my_computed2,
        .my_observable1 = my_observable1,
        .my_observable2 = my_observable2,
    };
    const my_computed3 = try observable.derivedOpts(
        i32,
        allocator,
        .{ .debug_name = "myComputed3" },
        &context3,
        Computed3Context.compute,
        null,
    );
    defer my_computed3.destroy();

    // Upstream: `ds.add(autorun(reader => myComputed3.read(reader)))`.
    const keep = try observable.keepObserved(i32, allocator, my_computed3.observable());
    defer keep.destroy();
    _ = my_computed3.get();

    var namer = Namer{};

    const graph = try debugGetDependencyGraph.debugGetObservableGraph(
        allocator,
        my_computed3.erased(),
        .{
            .graph_type = .dependencies,
            .debug_name_post_processor = .{
                .context = @ptrCast(&namer),
                .process = Namer.process,
            },
        },
    );
    defer allocator.free(graph);

    const expected =
        "* derived name1:\n" ++
        "  value: 0\n" ++
        "  state: upToDate\n" ++
        "  dependencies:\n" ++
        "\t\t* derived name2:\n" ++
        "\t\t  value: 0\n" ++
        "\t\t  state: upToDate\n" ++
        "\t\t  dependencies:\n" ++
        "\t\t\t\t* derived name3:\n" ++
        "\t\t\t\t  value: 0\n" ++
        "\t\t\t\t  state: upToDate\n" ++
        "\t\t\t\t  dependencies:\n" ++
        "\t\t\t\t\t\t* observableValue name4:\n" ++
        "\t\t\t\t\t\t  value: 0\n" ++
        "\t\t\t\t\t\t  state: upToDate\n" ++
        "\t\t\t\t\t\t* observableValue name5:\n" ++
        "\t\t\t\t\t\t  value: 0\n" ++
        "\t\t\t\t\t\t  state: upToDate\n" ++
        "\t\t\t\t* observableValue name6 (already listed)\n" ++
        "\t\t\t\t* observableValue name7 (already listed)\n" ++
        "\t\t* observableValue name8 (already listed)\n" ++
        "\t\t* observableValue name9 (already listed)";

    try std.testing.expectEqualStrings(expected, graph);
}

test "debug debugGetObserverGraph traverses transitive observers" {
    const allocator = std.testing.allocator;
    const source = try observable.observableValue(i32, void, allocator, "source", 1, null);
    defer source.destroy();

    const Ctx = struct {
        source: *observable.ObservableValue(i32, void),
        fn compute(self: *@This(), reader: *observable.DerivedReader(void)) !i32 {
            return self.source.observable().read(reader) * 2;
        }
    };
    var ctx = Ctx{ .source = source };
    const doubled = try observable.derivedOpts(i32, allocator, .{ .debug_name = "doubled" }, &ctx, Ctx.compute, null);
    defer doubled.destroy();

    const ArCtx = struct {
        doubled: observable.Observable(i32),
        last: i32 = 0,
        fn run(self: *@This(), reader: *observable.AutorunReader) !void {
            self.last = self.doubled.read(reader);
        }
    };
    var ar_ctx = ArCtx{ .doubled = doubled.observable() };
    const ar = try observable.autorunOpts(allocator, .{ .debug_name = "watcher" }, &ar_ctx, ArCtx.run);
    defer ar.destroy();

    const graph = try debugGetDependencyGraph.debugGetObservableGraph(
        allocator,
        source.erased(),
        .{ .graph_type = .observers },
    );
    defer allocator.free(graph);

    const expected =
        "* observableValue source:\n" ++
        "  value: 1\n" ++
        "  state: upToDate\n" ++
        "  observers:\n" ++
        "\t\t* derived doubled:\n" ++
        "\t\t  value: 2\n" ++
        "\t\t  state: upToDate\n" ++
        "\t\t  observers:\n" ++
        "\t\t\t\t* autorun watcher:\n" ++
        "\t\t\t\t  value: <value>\n" ++
        "\t\t\t\t  state: upToDate";

    try std.testing.expectEqualStrings(expected, graph);
}
