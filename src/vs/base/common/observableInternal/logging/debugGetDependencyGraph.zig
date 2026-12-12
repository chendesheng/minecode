// Port of `src/vs/base/common/observableInternal/logging/debugGetDependencyGraph.ts`.
//
// The graph is built from the type-erased debug introspection vtable, so it
// works without knowing the concrete observable generic parameters. The
// observable's debugValue callback supplies the same compact value summary
// used by the console logger.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");

const ErasedObservable = base.ErasedObservable;
const IObserver = base.IObserver;

pub const GraphType = enum { dependencies, observers };

pub const DebugNamePostProcessor = struct {
    context: ?*anyopaque = null,
    process: ?*const fn (context: ?*anyopaque, name: []const u8) []const u8 = null,

    pub fn apply(self: DebugNamePostProcessor, allocator: Allocator, name: []const u8) ![]const u8 {
        if (self.process) |process| return allocator.dupe(u8, process(self.context, name));
        return allocator.dupe(u8, name);
    }
};

pub const Options = struct {
    graph_type: GraphType = .dependencies,
    debug_name_post_processor: DebugNamePostProcessor = .{},
};

fn kindName(kind: base.ObservableKind) []const u8 {
    return switch (kind) {
        .observable_value => "observableValue",
        .lazy_observable_value => "lazyObservableValue",
        .derived => "derived",
        .autorun => "autorun",
        .from_event => "fromEvent",
        .signal => "signal",
        .signal_from_event => "signalFromEvent",
        .const_observable => "const",
        .unknown => "unknown",
    };
}

pub fn debugGetObservableGraph(
    allocator: Allocator,
    observable: ErasedObservable,
    options: Options,
) ![]u8 {
    var already_listed: std.ArrayList(usize) = .empty;
    defer already_listed.deinit(allocator);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try formatNode(allocator, &output, observable, 0, &already_listed, options);
    while (output.items.len > 0 and output.items[output.items.len - 1] == '\n') {
        _ = output.pop();
    }
    return output.toOwnedSlice(allocator);
}

pub fn debugGetObserverGraph(
    allocator: Allocator,
    observer: *const IObserver,
    options: Options,
) ![]u8 {
    var already_listed: std.ArrayList(usize) = .empty;
    defer already_listed.deinit(allocator);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try formatNode(allocator, &output, observer.erased(), 0, &already_listed, options);
    while (output.items.len > 0 and output.items[output.items.len - 1] == '\n') {
        _ = output.pop();
    }
    return output.toOwnedSlice(allocator);
}

fn appendPrint(allocator: Allocator, output: *std.ArrayList(u8), comptime format: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(allocator, format, args);
    defer allocator.free(text);
    try output.appendSlice(allocator, text);
}

fn writeIndent(list_allocator: std.mem.Allocator, output: *std.ArrayList(u8), indent_level: usize) !void {
    var index: usize = 0;
    while (index < indent_level) : (index += 1) try output.appendSlice(list_allocator, "\t\t");
}

fn formatNode(
    allocator: Allocator,
    output: *std.ArrayList(u8),
    observable: ErasedObservable,
    indent_level: usize,
    already_listed: *std.ArrayList(usize),
    options: Options,
) !void {
    try writeIndent(allocator, output, indent_level);

    for (already_listed.items) |listed| {
        if (listed == @intFromPtr(observable.context)) {
            const name = try options.debug_name_post_processor.apply(allocator, observable.debugName());
            defer allocator.free(name);
            try appendPrint(allocator, output, "* {s} {s} (already listed)\n", .{ kindName(observable.debugKind()), name });
            return;
        }
    }
    try already_listed.append(allocator, @intFromPtr(observable.context));

    const name = try options.debug_name_post_processor.apply(allocator, observable.debugName());
    defer allocator.free(name);

    try appendPrint(allocator, output, "* {s} {s}:\n", .{ kindName(observable.debugKind()), name });
    try writeIndent(allocator, output, indent_level);
    try output.appendSlice(allocator, "  value: ");
    if (observable.debugValue(allocator)) |value| {
        defer allocator.free(value);
        try output.appendSlice(allocator, value);
    } else {
        try output.appendSlice(allocator, "<value>");
    }
    try output.append(allocator, '\n');
    try writeIndent(allocator, output, indent_level);
    try appendPrint(allocator, output, "  state: {s}\n", .{observable.debugState()});

    switch (options.graph_type) {
        .dependencies => {
            const dependencies = observable.debugDependencies(allocator) orelse return;
            defer allocator.free(dependencies);
            if (dependencies.len == 0) return;
            try writeIndent(allocator, output, indent_level);
            try output.appendSlice(allocator, "  dependencies:\n");
            for (dependencies) |dependency| {
                try formatNode(allocator, output, dependency, indent_level + 1, already_listed, options);
            }
        },
        .observers => {
            const observers = observable.debugObservers(allocator) orelse return;
            defer allocator.free(observers);
            if (observers.len == 0) return;
            try writeIndent(allocator, output, indent_level);
            try output.appendSlice(allocator, "  observers:\n");
            for (observers) |observer| {
                try formatNode(allocator, output, observer.erased(), indent_level + 1, already_listed, options);
            }
        },
    }
}

test "debug graph formats a derived chain" {
    const observableValue = @import("../observables/observableValue.zig");
    const derived = @import("../observables/derived.zig");
    const a = std.testing.allocator;
    const source = try observableValue.observableValue(i32, void, a, "source", 0, null);
    defer source.destroy();
    const Context = struct {
        source: *observableValue.ObservableValue(i32, void),
        fn compute(self: *@This(), reader: *derived.DerivedReader(void)) !i32 {
            return reader.read(i32, self.source.observable()) + 1;
        }
    };
    var context = Context{ .source = source };

    const options = derived.DerivedOptions(i32){
        .debug_name = "computed",
    };
    const d = try derived.Derived(i32, void, void).init(
        a,
        options,
        &context,
        struct {
            fn run(ctx: *Context, reader: *derived.DerivedReader(void), summary: *void) !i32 {
                _ = summary;
                return ctx.compute(reader);
            }
        }.run,
        null,
        null,
    );
    defer d.destroy();
    const utils = @import("../utils/utils.zig");
    const keep = try utils.keepObserved(i32, a, d.observable());
    defer keep.destroy();
    _ = d.get();

    const graph = try debugGetObservableGraph(a, d.observable().erased, .{});
    defer a.free(graph);
    try std.testing.expect(std.mem.indexOf(u8, graph, "derived computed") != null);
    try std.testing.expect(std.mem.indexOf(u8, graph, "observableValue source") != null);
}
