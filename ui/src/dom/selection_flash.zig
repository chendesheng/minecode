//! A one-shot highlight for text copied from a selection. The owner keeps
//! its native range snapshot and refreshes its paint when the timer changes.
const std = @import("std");
const WorkerIo = @import("../runtime/worker_io.zig").WorkerIo;
const Color = @import("../style/style.zig").Color;

pub const SelectionFlash = struct {
    pub const duration_ms = 150;
    pub const Colors = struct {
        background: Color = .{ .r = 224, .g = 190, .b = 102 },
        foreground: Color = .{ .r = 30, .g = 30, .b = 30 },
    };
    pub const Feedback = struct {
        host: Host,
        colors: Colors = .{},
    };
    pub const Callback = struct {
        context: *anyopaque,
        notify: *const fn (*anyopaque) void,

        pub fn call(self: Callback) void {
            self.notify(self.context);
        }
    };
    pub const Host = struct {
        scheduler: *WorkerIo,
        repaint: Callback,
    };

    timer: WorkerIo.Timer = .{},
    repaint: ?Callback = null,
    changed: ?Callback = null,

    pub fn active(self: *const SelectionFlash) bool {
        return self.repaint != null;
    }

    /// Keep this owner at a stable address until cancel or expiry.
    pub fn start(self: *SelectionFlash, host: Host, changed: ?Callback) void {
        _ = self.timer.cancel();
        const now = std.Io.Clock.awake.now(host.scheduler.io()).toNanoseconds();
        self.timer.startWithNow(host.scheduler.io(), now + duration_ms * std.time.ns_per_ms, now, self, expire) catch {
            self.finish();
            return;
        };
        self.repaint = host.repaint;
        self.changed = changed;
        if (changed) |callback| callback.call();
        host.repaint.call();
    }

    pub fn cancel(self: *SelectionFlash) void {
        _ = self.timer.cancel();
        self.finish();
    }

    fn expire(context: *anyopaque) void {
        const self: *SelectionFlash = @ptrCast(@alignCast(context));
        self.finish();
    }

    fn finish(self: *SelectionFlash) void {
        const repaint = self.repaint orelse return;
        const changed = self.changed;
        self.repaint = null;
        self.changed = null;
        if (changed) |callback| callback.call();
        repaint.call();
    }
};
