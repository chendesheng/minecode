const std = @import("std");
const ui = @import("ui");

const FakeScheduler = struct {
    schedules: usize = 0,
    cancels: usize = 0,
    delay: ?u64 = null,

    fn schedule(context: *anyopaque, delay_ms: ?u64) void {
        const self: *FakeScheduler = @ptrCast(@alignCast(context));
        if (delay_ms) |delay| {
            self.schedules += 1;
            self.delay = delay;
        } else {
            self.cancels += 1;
            self.delay = null;
        }
    }
};

const FakePresentations = struct {
    requests: usize = 0,

    fn request(context: *anyopaque) void {
        const self: *FakePresentations = @ptrCast(@alignCast(context));
        self.requests += 1;
    }
};

fn addSpinner(doc: *ui.Document, parent: *ui.Node, variant: ui.SpinnerVariant, animate: bool) !*ui.Node {
    const node = try doc.createElement(.spinner);
    _ = try parent.appendChild(node);
    try node.setSpinnerVariant(variant);
    try node.setAnimate(animate);
    return node;
}

test "spinner: variants, properties and document frame advancement" {
    const allocator = std.testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 8, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);

    const spinner = try doc.createElement(.spinner);
    try std.testing.expect(spinner.isSpinner());
    try std.testing.expectEqual(ui.SpinnerVariant.braille, spinner.spinnerVariant());
    try std.testing.expect(!spinner.isAnimated());
    try std.testing.expectEqualStrings("⠋", spinner.spinnerGlyph());

    const div = try doc.createElement(.div);
    try std.testing.expectError(error.NotSpinner, div.setAnimate(true));
    try std.testing.expectError(error.NotSpinner, div.setSpinnerVariant(.circle));
    try std.testing.expect(!div.isAnimated());
    try std.testing.expectEqual(ui.SpinnerVariant.braille, div.spinnerVariant());

    _ = try root.appendChild(spinner);
    try spinner.setAnimate(true);
    try std.testing.expect(spinner.isAnimated());
    try std.testing.expect(doc.hasActiveSpinnerAnimations());
    const braille_frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
    for (braille_frames) |glyph| {
        try std.testing.expectEqualStrings(glyph, spinner.spinnerGlyph());
        try std.testing.expect(doc.advanceSpinnerAnimations());
    }
    try std.testing.expectEqualStrings("⠋", spinner.spinnerGlyph());

    // Switching variants resets to frame 0 and keeps animating.
    try spinner.setSpinnerVariant(.circle);
    try std.testing.expectEqual(ui.SpinnerVariant.circle, spinner.spinnerVariant());
    try std.testing.expect(spinner.isAnimated());
    try std.testing.expectEqualStrings("◐", spinner.spinnerGlyph());
    const expected = [_][]const u8{ "◓", "◑", "◒", "◐" };
    for (expected) |glyph| {
        try std.testing.expect(doc.advanceSpinnerAnimations());
        try std.testing.expectEqualStrings(glyph, spinner.spinnerGlyph());
    }

    try spinner.setAnimate(false);
    try std.testing.expect(!spinner.isAnimated());
    try std.testing.expect(!doc.hasActiveSpinnerAnimations());
    try std.testing.expectEqualStrings("◐", spinner.spinnerGlyph());
    try std.testing.expect(!doc.advanceSpinnerAnimations());

    // Destroying an unowned active spinner unregisters it before recycling.
    const transient = try doc.createElement(.spinner);
    _ = try root.appendChild(transient);
    try transient.setAnimate(true);
    try std.testing.expect(doc.hasActiveSpinnerAnimations());
    transient.remove();
    try std.testing.expect(!doc.hasActiveSpinnerAnimations());
}

test "spinner: replaced inline box paints frames in inherited paint and clips" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 12, .rows = 2 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);

    const row = try doc.createElement(.div);
    try row.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 7 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .color = .{ .r = 10, .g = 20, .b = 30 },
        .background = .{ .r = 1, .g = 2, .b = 3 },
    });
    _ = try root.appendChild(row);
    _ = try row.appendChild(try doc.createText("go "));
    const spinner = try addSpinner(doc, row, .circle, true);
    _ = try row.appendChild(try doc.createText("!"));

    try window.ensureLayout();
    const bounds = spinner.boundingRect();
    try std.testing.expectEqual(@as(usize, 4), bounds.x.snap());
    try std.testing.expectEqual(@as(usize, 1), bounds.y.snap());
    try std.testing.expectEqual(@as(usize, 1), bounds.w.snap());
    try std.testing.expectEqual(@as(usize, 1), bounds.h.snap());

    try window.paintFrame();
    const text = try window.grid().rowText(allocator, 1);
    defer allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "go ◐!"));
    const index = window.grid().index(4, 1);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 10, .g = 20, .b = 30 }), window.grid().fg[index]);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 1, .g = 2, .b = 3 }), window.grid().bg[index]);

    // A narrower clipping line keeps the spinner cell and drops the trailing
    // text without changing the spinner's inline size.
    const clipped = try doc.createElement(.div);
    try clipped.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
    });
    _ = try root.appendChild(clipped);
    _ = try clipped.appendChild(try doc.createText("go "));
    _ = try addSpinner(doc, clipped, .circle, false);
    _ = try clipped.appendChild(try doc.createText("!"));
    try window.paintFrame();
    const clipped_text = try window.grid().rowText(allocator, 0);
    defer allocator.free(clipped_text);
    try std.testing.expect(std.mem.startsWith(u8, clipped_text, "go ◐"));
    try std.testing.expect(std.mem.indexOfScalar(u8, clipped_text, '!') == null);
}

test "spinner: hidden window timer advances only connected spinners" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 8, .rows = 1 });
    defer window.deinit();
    const doc = window.document();

    var presentations = FakePresentations{};
    window.setPresentationScheduler(.{ .context = &presentations, .request = FakePresentations.request });
    var scheduler = FakeScheduler{};
    window.setAnimationScheduler(.{ .context = &scheduler, .schedule = FakeScheduler.schedule });

    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .cells = 8 }, .height = .{ .cells = 1 } });
    doc.setRoot(root);
    const spinner = try addSpinner(doc, root, .circle, false);
    try std.testing.expectEqual(@as(usize, 0), scheduler.schedules);

    try spinner.setAnimate(true);
    try std.testing.expectEqual(@as(usize, 1), scheduler.schedules);
    try std.testing.expectEqual(ui.spinner.frame_interval_ms, scheduler.delay.?);
    try std.testing.expect(presentations.requests >= 1);
    try window.paintFrame();
    var text = try window.grid().rowText(allocator, 0);
    defer allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "◐"));
    try std.testing.expect(!window.box_tree.needs_rebuild);
    try std.testing.expect(!window.box_tree.needs_layout);
    const requests_before_tick = presentations.requests;

    window.tickAnimations();
    try std.testing.expectEqual(@as(usize, 2), scheduler.schedules);
    try std.testing.expectEqual(ui.spinner.frame_interval_ms, scheduler.delay.?);
    try std.testing.expect(presentations.requests > requests_before_tick);
    try window.paintFrame();
    allocator.free(text);
    text = try window.grid().rowText(allocator, 0);
    try std.testing.expect(std.mem.startsWith(u8, text, "◓"));
    // A tick repaints the existing layout; it must not dirty the box tree.
    try std.testing.expect(!window.box_tree.needs_rebuild);
    try std.testing.expect(!window.box_tree.needs_layout);

    for ([_][]const u8{ "◑", "◒", "◐" }) |glyph| {
        window.tickAnimations();
        try window.paintFrame();
        allocator.free(text);
        text = try window.grid().rowText(allocator, 0);
        try std.testing.expect(std.mem.startsWith(u8, text, glyph));
    }

    try spinner.setAnimate(false);
    try std.testing.expectEqual(@as(usize, 1), scheduler.cancels);
    try std.testing.expect(scheduler.delay == null);
    try window.paintFrame();
    allocator.free(text);
    text = try window.grid().rowText(allocator, 0);
    try std.testing.expect(std.mem.startsWith(u8, text, "◐"));
    const schedules_after_stop = scheduler.schedules;
    const cancels_after_stop = scheduler.cancels;
    window.tickAnimations();
    try std.testing.expectEqual(schedules_after_stop, scheduler.schedules);
    try std.testing.expectEqual(cancels_after_stop, scheduler.cancels);
}

test "spinner: multiple spinners share a wake; detach pauses and clear cancels" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 8, .rows = 1 });
    defer window.deinit();
    const doc = window.document();
    var scheduler = FakeScheduler{};
    window.setAnimationScheduler(.{ .context = &scheduler, .schedule = FakeScheduler.schedule });

    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .cells = 8 }, .height = .{ .cells = 1 } });
    doc.setRoot(root);
    const first = try addSpinner(doc, root, .braille, false);
    const second = try addSpinner(doc, root, .circle, false);
    try first.setAnimate(true);
    try std.testing.expectEqual(@as(usize, 1), scheduler.schedules);
    try second.setAnimate(true);
    try std.testing.expectEqual(@as(usize, 1), scheduler.schedules);

    window.tickAnimations();
    try std.testing.expectEqual(@as(usize, 2), scheduler.schedules);
    try std.testing.expectEqualStrings("⠙", first.spinnerGlyph());
    try std.testing.expectEqualStrings("◓", second.spinnerGlyph());

    // Removing one spinner pauses it; the other keeps the shared wake alive.
    _ = first.retain();
    first.remove();
    try std.testing.expectEqual(@as(usize, 0), scheduler.cancels);
    window.tickAnimations();
    try std.testing.expectEqualStrings("⠙", first.spinnerGlyph());
    try std.testing.expectEqualStrings("◑", second.spinnerGlyph());

    // Reattaching resumes the same phase without dropping the shared wake.
    _ = try root.appendChild(first);
    first.release();
    const schedules_before_reattach_tick = scheduler.schedules;
    window.tickAnimations();
    try std.testing.expectEqual(schedules_before_reattach_tick + 1, scheduler.schedules);
    try std.testing.expectEqualStrings("⠹", first.spinnerGlyph());
    try std.testing.expectEqualStrings("◒", second.spinnerGlyph());

    try second.setAnimate(false);
    try std.testing.expectEqual(@as(usize, 0), scheduler.cancels);
    try first.setAnimate(false);
    try std.testing.expectEqual(@as(usize, 1), scheduler.cancels);

    // Document.clear is a hard stop: it unregisters active nodes and cancels.
    const schedules_before_restart = scheduler.schedules;
    try first.setAnimate(true);
    try std.testing.expectEqual(schedules_before_restart + 1, scheduler.schedules);
    doc.clear();
    try std.testing.expectEqual(@as(usize, 2), scheduler.cancels);
    try std.testing.expect(!doc.hasActiveSpinnerAnimations());
}

test "spinner: scheduler installation, replacement and window cleanup" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 8, .rows = 1 });
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const spinner = try addSpinner(doc, root, .circle, false);
    try spinner.setAnimate(true);

    var first = FakeScheduler{};
    window.setAnimationScheduler(.{ .context = &first, .schedule = FakeScheduler.schedule });
    try std.testing.expectEqual(@as(usize, 1), first.schedules);
    try std.testing.expectEqual(@as(usize, 0), first.cancels);

    var second = FakeScheduler{};
    window.setAnimationScheduler(.{ .context = &second, .schedule = FakeScheduler.schedule });
    try std.testing.expectEqual(@as(usize, 1), first.cancels);
    try std.testing.expectEqual(@as(usize, 1), second.schedules);

    window.setAnimationScheduler(null);
    try std.testing.expectEqual(@as(usize, 1), second.cancels);
    try spinner.setAnimate(false);
    try std.testing.expectEqual(@as(usize, 1), second.cancels);

    // Window teardown cancels an armed wake through the installed scheduler.
    var third = FakeScheduler{};
    window.setAnimationScheduler(.{ .context = &third, .schedule = FakeScheduler.schedule });
    try spinner.setAnimate(true);
    try std.testing.expectEqual(@as(usize, 1), third.schedules);
    window.deinit();
    try std.testing.expectEqual(@as(usize, 1), third.cancels);
}
test "spinner: queue-backed host scheduler advances frames and cancels on stop" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 8, .rows = 1 });
    defer window.deinit();
    const doc = window.document();

    var presentations = FakePresentations{};
    window.setPresentationScheduler(.{ .context = &presentations, .request = FakePresentations.request });

    var queue: ui.WindowQueue = .{ .io = std.testing.io };
    defer queue.deinitWindowEvents();

    const Host = struct {
        window: *ui.Window,
        task: ui.WindowEventTask = .{},
        deadline: ?i64 = null,
        now_ms: i64 = 1000,

        fn schedule(context: *anyopaque, delay_ms: ?u64) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (delay_ms) |delay| {
                const deadline = self.now_ms + @as(i64, @intCast(delay));
                self.deadline = deadline;
                self.task.schedule(deadline);
            } else {
                self.deadline = null;
                self.task.schedule(null);
            }
        }

        fn onDeadline(context: *anyopaque, now: i64, _: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.now_ms = now;
            self.deadline = null;
            self.window.tickAnimations();
            return true;
        }
    };
    var host = Host{ .window = &window };
    host.task = .{ .queue = &queue, .context = &host, .run = Host.onDeadline };
    window.setAnimationScheduler(.{ .context = &host, .schedule = Host.schedule });

    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .cells = 8 }, .height = .{ .cells = 1 } });
    doc.setRoot(root);
    const spinner = try addSpinner(doc, root, .circle, false);
    try spinner.setAnimate(true);
    try std.testing.expectEqual(@as(?i64, 1100), host.deadline);
    try std.testing.expectEqual(@as(i32, 100), queue.nextTimeout(1000, 250));

    try std.testing.expect(!queue.dispatch(1099));
    try std.testing.expectEqualStrings("◐", spinner.spinnerGlyph());
    try std.testing.expect(queue.dispatch(1100));
    try std.testing.expectEqualStrings("◓", spinner.spinnerGlyph());
    try std.testing.expectEqual(@as(?i64, 1200), host.deadline);
    try std.testing.expect(presentations.requests >= 1);

    try std.testing.expect(queue.dispatch(1200));
    try std.testing.expectEqualStrings("◑", spinner.spinnerGlyph());

    try spinner.setAnimate(false);
    try std.testing.expect(host.deadline == null);
    try std.testing.expect(!queue.dispatch(1300));
    try std.testing.expectEqualStrings("◐", spinner.spinnerGlyph());
}
