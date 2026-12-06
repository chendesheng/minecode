//! Standalone cooperative fiber runtime and cross-worker messaging
//! primitives, isolated from the terminal UI, DOM, layout, and native image
//! decoder dependencies so `test-worker-io` builds without ImageMagick or
//! libwcwidth.

/// Thread-affine cooperative fiber executor for event loops and worker threads.
pub const WorkerIo = @import("worker_io.zig").WorkerIo;
pub const TimerWheel = @import("timer_wheel.zig").TimerWheel;

/// Cross-worker messaging primitives (Node.js-style `MessageChannel`,
/// `MessagePort`, `Worker`) plus zero-copy `Shared`/`Transfer` handles.
pub const message_channel = @import("message_channel.zig");
pub const Shared = message_channel.Shared;
pub const SharedSlice = message_channel.SharedSlice;
pub const SharedBytes = message_channel.SharedBytes;
pub const Transfer = message_channel.Transfer;
pub const OwnedBuffer = message_channel.OwnedBuffer;
pub const OwnedBytes = message_channel.OwnedBytes;
pub const ChannelOptions = message_channel.ChannelOptions;
pub const MessageChannel = message_channel.MessageChannel;
pub const SymmetricMessageChannel = message_channel.SymmetricMessageChannel;
pub const MessagePort = message_channel.MessagePort;
pub const Worker = message_channel.Worker;
