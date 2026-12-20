// Port of `src/vs/base/test/common/observables/throttledObservable.test.ts`.
//
// Adaptation: upstream runs with faked `setTimeout` timers. The Zig port owns
// a `DeadlineTimer` instead, so the tests drive a controlled `Clock` and call
// `tick(now)` to deliver due deadlines. Upstream logs formatted strings; the
// port records the same values with their timestamps.
const std = @import("std");
const observable = @import("../../../common/observable.zig");

const Throttled = observable.ThrottledObservable(i32);

const TestClock = struct {
    now_ms: i64 = 0,

    fn now(context: ?*anyopaque) i64 {
        const self: *TestClock = @ptrCast(@alignCast(context.?));
        return self.now_ms;
    }

    fn clock(self: *TestClock) observable.Clock {
        return .{ .context = @ptrCast(self), .now_fn = now };
    }
};

const TestTiming = struct {
    time_ms: i64,
    value: i32,
};

const ValueLog = std.ArrayList(i32);

const Recorder = struct {
    throttled: *Throttled,
    log: *ValueLog,

    fn run(self: *@This(), reader: *observable.AutorunReader) anyerror!void {
        try self.log.append(std.testing.allocator, reader.read(i32, self.throttled.observable()));
    }
};

test "throttledObservable emits initial value immediately without delay" {
    const allocator = std.testing.allocator;
    var time = TestClock{};

    const source = try observable.observableValue(i32, void, allocator, "source", 0, null);
    defer source.destroy();
    const throttled = try observable.throttledObservable(
        i32,
        allocator,
        std.testing.io,
        source.observable(),
        100,
        time.clock(),
        null,
    );
    defer throttled.destroy();

    var log: ValueLog = .empty;
    defer log.deinit(allocator);
    var recorder = Recorder{ .throttled = throttled, .log = &log };
    const observer = try observable.autorun(allocator, &recorder, Recorder.run, null);
    defer observer.destroy();

    try std.testing.expectEqualSlices(i32, &.{0}, log.items);
}

test "throttledObservable delays first change by throttleMs" {
    const allocator = std.testing.allocator;
    var time = TestClock{};

    const source = try observable.observableValue(i32, void, allocator, "source", 0, null);
    defer source.destroy();
    const throttled = try observable.throttledObservable(
        i32,
        allocator,
        std.testing.io,
        source.observable(),
        100,
        time.clock(),
        null,
    );
    defer throttled.destroy();

    var log: ValueLog = .empty;
    defer log.deinit(allocator);
    var recorder = Recorder{ .throttled = throttled, .log = &log };
    const observer = try observable.autorun(allocator, &recorder, Recorder.run, null);
    defer observer.destroy();
    log.clearRetainingCapacity();

    source.set(1, null, null);

    // Not yet emitted.
    try std.testing.expectEqual(@as(usize, 0), log.items.len);

    // Wait for the throttle timer.
    time.now_ms = 100;
    _ = throttled.tick(time.now_ms);

    try std.testing.expectEqualSlices(i32, &.{1}, log.items);
}

test "throttledObservable does not reset timer on subsequent changes (no starvation)" {
    const allocator = std.testing.allocator;
    var time = TestClock{};

    const source = try observable.observableValue(i32, void, allocator, "source", 0, null);
    defer source.destroy();
    const throttled = try observable.throttledObservable(
        i32,
        allocator,
        std.testing.io,
        source.observable(),
        100,
        time.clock(),
        null,
    );
    defer throttled.destroy();

    var log: ValueLog = .empty;
    defer log.deinit(allocator);
    var recorder = Recorder{ .throttled = throttled, .log = &log };
    const observer = try observable.autorun(allocator, &recorder, Recorder.run, null);
    defer observer.destroy();
    log.clearRetainingCapacity();

    // First change starts the timer.
    source.set(1, null, null);
    // Subsequent changes within the throttle window should NOT reset the timer.
    time.now_ms = 50;
    source.set(2, null, null);
    time.now_ms = 80;
    source.set(3, null, null);

    // At this point ~80ms have passed. Timer was set at t=0 for 100ms, should
    // not have fired yet.
    try std.testing.expectEqual(@as(usize, 0), log.items.len);

    // Wait for the remaining time (100ms from the first change).
    time.now_ms = 100;
    _ = throttled.tick(time.now_ms);

    // Should have fired with the latest value.
    try std.testing.expectEqualSlices(i32, &.{3}, log.items);
}

test "throttledObservable emits again after previous throttle window completes" {
    const allocator = std.testing.allocator;
    var time = TestClock{};

    const source = try observable.observableValue(i32, void, allocator, "source", 0, null);
    defer source.destroy();
    const throttled = try observable.throttledObservable(
        i32,
        allocator,
        std.testing.io,
        source.observable(),
        100,
        time.clock(),
        null,
    );
    defer throttled.destroy();

    var log: ValueLog = .empty;
    defer log.deinit(allocator);
    var recorder = Recorder{ .throttled = throttled, .log = &log };
    const observer = try observable.autorun(allocator, &recorder, Recorder.run, null);
    defer observer.destroy();
    log.clearRetainingCapacity();

    // First window.
    source.set(1, null, null);
    time.now_ms = 100;
    _ = throttled.tick(time.now_ms);
    try std.testing.expectEqualSlices(i32, &.{1}, log.items);
    log.clearRetainingCapacity();

    // Second window - a new change should start a new timer.
    source.set(2, null, null);
    try std.testing.expectEqual(@as(usize, 0), log.items.len);

    time.now_ms = 200;
    _ = throttled.tick(time.now_ms);
    try std.testing.expectEqualSlices(i32, &.{2}, log.items);
}

test "throttledObservable records correct timing sequence" {
    const allocator = std.testing.allocator;
    var time = TestClock{};

    const source = try observable.observableValue(i32, void, allocator, "source", 0, null);
    defer source.destroy();
    const throttled = try observable.throttledObservable(
        i32,
        allocator,
        std.testing.io,
        source.observable(),
        200,
        time.clock(),
        null,
    );
    defer throttled.destroy();

    const start_time = time.now_ms;
    var timings: std.ArrayList(TestTiming) = .empty;
    defer timings.deinit(allocator);
    const TimingRecorder = struct {
        throttled: *Throttled,
        timings: *std.ArrayList(TestTiming),
        time: *TestClock,
        start_time: i64,

        fn run(self: *@This(), reader: *observable.AutorunReader) anyerror!void {
            const value = reader.read(i32, self.throttled.observable());
            try self.timings.append(std.testing.allocator, .{
                .time_ms = self.time.now_ms - self.start_time,
                .value = value,
            });
        }
    };
    var recorder = TimingRecorder{
        .throttled = throttled,
        .timings = &timings,
        .time = &time,
        .start_time = start_time,
    };
    const observer = try observable.autorun(allocator, &recorder, TimingRecorder.run, null);
    defer observer.destroy();

    // t=0: initial value emitted synchronously.
    // t=50: change -> starts 200ms timer.
    time.now_ms = 50;
    source.set(1, null, null);

    // t=100: change during active timer (timer NOT reset).
    time.now_ms = 100;
    source.set(2, null, null);

    // t=250: timer fires (200ms after t=50).
    time.now_ms = 250;
    _ = throttled.tick(time.now_ms);

    // t=300: another change -> starts new 200ms timer.
    time.now_ms = 300;
    source.set(3, null, null);

    // t=500: timer fires (200ms after t=300).
    time.now_ms = 500;
    _ = throttled.tick(time.now_ms);

    try std.testing.expectEqualSlices(TestTiming, &.{
        .{ .time_ms = 0, .value = 0 },
        .{ .time_ms = 250, .value = 2 },
        .{ .time_ms = 500, .value = 3 },
    }, timings.items);
}

test "throttledObservable cleanup on dispose stops pending timer" {
    const allocator = std.testing.allocator;
    var time = TestClock{};

    const source = try observable.observableValue(i32, void, allocator, "source", 0, null);
    defer source.destroy();
    const throttled = try observable.throttledObservable(
        i32,
        allocator,
        std.testing.io,
        source.observable(),
        100,
        time.clock(),
        null,
    );
    defer throttled.destroy();

    var log: ValueLog = .empty;
    defer log.deinit(allocator);
    var recorder = Recorder{ .throttled = throttled, .log = &log };
    const observer = try observable.autorun(allocator, &recorder, Recorder.run, null);
    defer observer.destroy();
    log.clearRetainingCapacity();

    source.set(1, null, null);
    observer.dispose();

    // The pending deadline is canceled with the last observer.
    try std.testing.expect(!throttled.hasPending());

    time.now_ms = 150;
    _ = throttled.tick(time.now_ms);

    // Nothing should have been emitted after dispose.
    try std.testing.expectEqual(@as(usize, 0), log.items.len);
}
