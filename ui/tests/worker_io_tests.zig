//! Minimal test root for `WorkerIo` fiber and messaging regression tests.

comptime {
    _ = @import("worker_io.zig");
    _ = @import("message_channel.zig");
}
