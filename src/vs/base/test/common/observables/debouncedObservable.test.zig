// Port of `src/vs/base/test/common/observables/debouncedObservable.test.ts`.
//
// Adaptation: upstream runs with faked `setTimeout` timers. The Zig port owns
// a `DeadlineTimer` instead, so the tests drive a controlled `Clock` and call
// `tick(now)` to deliver due deadlines.
const std = @import("std");
const observable = @import("../../../common/observable.zig");

const Debounced = observable.DebouncedObservable(i32);

test "debouncedObservable cancels pending delivery when the last observer is removed" {
    const allocator = std.testing.allocator;

    var now: i64 = 0;
    const ClockContext = struct {
        fn nowFn(context: ?*anyopaque) i64 {
            const clock: *const i64 = @ptrCast(@alignCast(context.?));
            return clock.*;
        }
    };
    const clock = observable.Clock{
        .context = @ptrCast(&now),
        .now_fn = ClockContext.nowFn,
    };

    const source = try observable.observableValue(i32, void, allocator, "source", 0, null);
    defer source.destroy();
    const debounced = try observable.debouncedObservable(
        i32,
        allocator,
        std.testing.io,
        source.observable(),
        100,
        clock,
        null,
    );
    defer debounced.destroy();

    // const observer = store.add(autorun(reader => debounced.read(reader)));
    const ReadOnlyObserver = struct {
        fn run(self: *Debounced, reader: *observable.AutorunReader) anyerror!void {
            _ = reader.read(i32, self.observable());
        }
    };
    const observer = try observable.autorun(allocator, debounced, ReadOnlyObserver.run, null);
    defer observer.destroy();

    source.set(1, null, null);
    observer.dispose();
    source.set(2, null, null);

    // const values: number[] = [];
    // store.add(autorun(reader => values.push(debounced.read(reader))));
    var values: std.ArrayList(i32) = .empty;
    defer values.deinit(allocator);
    const Recorder = struct {
        debounced: *Debounced,
        values: *std.ArrayList(i32),
        allocator: std.mem.Allocator,

        fn run(self: *@This(), reader: *observable.AutorunReader) anyerror!void {
            try self.values.append(self.allocator, reader.read(i32, self.debounced.observable()));
        }
    };
    var recorder = Recorder{ .debounced = debounced, .values = &values, .allocator = allocator };
    const recorder_observer = try observable.autorun(allocator, &recorder, Recorder.run, null);
    defer recorder_observer.destroy();

    // await new Promise<void>(resolve => setTimeout(resolve, 150));
    now = 150;
    _ = debounced.tick(now);

    try std.testing.expectEqualSlices(i32, &.{2}, values.items);
}
