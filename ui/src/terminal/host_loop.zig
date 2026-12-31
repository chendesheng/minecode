//! Generic terminal input, wakeup and descriptor-polling loop.
//!
//! Owns the cross-thread `WakeSignal`, raw input byte buffer, continuation
//! tracking, and POSIX/Windows wait multiplexing. The caller registers any
//! application-specific extra POSIX fds (such as PTYs or IPC channels) per wait
//! turn via `ExtraFd` and handles decoded events from `input.decodeWithRemainder`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const tty = @import("tty.zig");
const wake_mod = @import("wake.zig");
const input_mod = @import("input.zig");
const fd_watcher = @import("../runtime/fd_watcher.zig");

pub const WakeSignal = wake_mod.Signal;
pub const FdWatcher = fd_watcher.FdWatcher;

pub const ExtraFd = struct {
    fd: if (builtin.os.tag == .windows) void else std.posix.fd_t,
    events: i16 = if (builtin.os.tag == .windows) 0 else std.posix.POLL.IN,
    tag: usize = 0,
};

pub const ReadyFd = struct {
    tag: usize,
    revents: i16,
};

/// Handle for a registered descriptor source. Registration is owned by the
/// loop; remove it with `unregisterFd` or by dropping the handle's owner.
pub const FdRegistration = fd_watcher.FdRegistration;

pub const Fd = fd_watcher.Fd;

const RegisteredFd = struct {
    fd: Fd,
    events: i16,
    context: *anyopaque,
    on_ready: *const fn (*anyopaque, i16) void,
    generation: u32,
    active: bool = true,
};

const ReadyRegistered = struct {
    index: usize,
    generation: u32,
    revents: i16,
};

pub const WaitResult = struct {
    input: bool = false,
    worker: bool = false,
    ready_extra: []const ReadyFd = &.{},
};

pub const HostLoop = struct {
    allocator: Allocator,
    keyboard: Io.File,
    worker_wake: *WakeSignal,
    input_buffer: std.ArrayList(u8),
    awaiting_continuation: bool = false,
    poll_fds: if (builtin.os.tag == .windows) void else std.ArrayList(std.posix.pollfd) = if (builtin.os.tag == .windows) {} else .empty,
    ready_extra: std.ArrayList(ReadyFd) = .empty,
    registered_fds: std.ArrayList(RegisteredFd) = .empty,
    ready_fds: std.ArrayList(ReadyRegistered) = .empty,
    next_fd_generation: u32 = 1,

    pub fn init(allocator: Allocator, initial_bytes: ?[]const u8) !HostLoop {
        var buffer = try std.ArrayList(u8).initCapacity(allocator, 4096);
        errdefer buffer.deinit(allocator);
        if (initial_bytes) |bytes| try buffer.appendSlice(allocator, bytes);
        const wake = try allocator.create(WakeSignal);
        errdefer allocator.destroy(wake);
        wake.* = try WakeSignal.init();
        return .{
            .allocator = allocator,
            .keyboard = .stdin(),
            .worker_wake = wake,
            .input_buffer = buffer,
        };
    }

    pub fn deinit(self: *HostLoop) void {
        self.worker_wake.deinit();
        self.allocator.destroy(self.worker_wake);
        if (builtin.os.tag != .windows) self.poll_fds.deinit(self.allocator);
        self.ready_extra.deinit(self.allocator);
        self.registered_fds.deinit(self.allocator);
        self.ready_fds.deinit(self.allocator);
        self.input_buffer.deinit(self.allocator);
    }

    /// Registers a descriptor source once. The returned registration can be
    /// dropped at any time; readiness callbacks run only while it is active.
    /// Handles removed during dispatch are skipped.
    pub fn registerFd(
        self: *HostLoop,
        fd: Fd,
        events: i16,
        context: *anyopaque,
        on_ready: *const fn (*anyopaque, i16) void,
    ) !FdRegistration {
        if (comptime builtin.os.tag == .windows) return error.UnsupportedPlatform;
        const generation = self.next_fd_generation;
        self.next_fd_generation +%= 1;
        const reserved: RegisteredFd = .{
            .fd = fd,
            .events = events,
            .context = context,
            .on_ready = on_ready,
            .generation = generation,
        };
        for (self.registered_fds.items, 0..) |source, index| {
            if (source.active) continue;
            self.registered_fds.items[index] = reserved;
            return .{ .index = index, .generation = generation };
        }
        try self.registered_fds.append(self.allocator, reserved);
        return .{ .index = self.registered_fds.items.len - 1, .generation = generation };
    }

    pub fn unregisterFd(self: *HostLoop, registration: FdRegistration) void {
        if (registration.index >= self.registered_fds.items.len) return;
        const source = &self.registered_fds.items[registration.index];
        if (source.generation != registration.generation) return;
        source.active = false;
    }

    /// Changes the polled events for an active registration. The descriptor
    /// and callback stay in place; reused slots get a new generation.
    pub fn updateFd(self: *HostLoop, registration: FdRegistration, events: i16) void {
        if (registration.index >= self.registered_fds.items.len) return;
        const source = &self.registered_fds.items[registration.index];
        if (!source.active or source.generation != registration.generation) return;
        source.events = events;
    }

    pub fn fdWatcher(self: *HostLoop) FdWatcher {
        return .{
            .context = self,
            .register_fd = registerFdOpaque,
            .update_fd = updateFdOpaque,
            .unregister_fd = unregisterFdOpaque,
        };
    }

    fn registerFdOpaque(ctx: *anyopaque, fd: Fd, events: i16, cb_ctx: *anyopaque, on_ready: fd_watcher.FdCallback) anyerror!FdRegistration {
        const self: *HostLoop = @ptrCast(@alignCast(ctx));
        return self.registerFd(fd, events, cb_ctx, on_ready);
    }

    fn updateFdOpaque(ctx: *anyopaque, reg: FdRegistration, events: i16) void {
        const self: *HostLoop = @ptrCast(@alignCast(ctx));
        self.updateFd(reg, events);
    }

    fn unregisterFdOpaque(ctx: *anyopaque, reg: FdRegistration) void {
        const self: *HostLoop = @ptrCast(@alignCast(ctx));
        self.unregisterFd(reg);
    }

    pub fn appendInitialBytes(self: *HostLoop, bytes: []const u8) !void {
        try self.input_buffer.appendSlice(self.allocator, bytes);
    }

    pub fn hasBufferedInput(self: *const HostLoop) bool {
        return self.input_buffer.items.len != 0 and !self.awaiting_continuation;
    }

    /// Waits for keyboard input, a cross-thread wake signal, or any extra
    /// POSIX descriptor in `extra_fds` up to `timeout_ms`.
    pub fn wait(self: *HostLoop, timeout_ms: i32, extra_fds: []const ExtraFd) !WaitResult {
        self.ready_extra.clearRetainingCapacity();
        if (builtin.os.tag == .windows) {
            const polled = try tty.pollConsole(self.keyboard.handle, null, self.worker_wake.handles, timeout_ms);
            return .{ .input = polled.input, .worker = polled.worker };
        }
        const posix = std.posix;
        self.poll_fds.clearRetainingCapacity();
        self.ready_fds.clearRetainingCapacity();
        var source_count: usize = 0;
        for (self.registered_fds.items) |source| {
            if (source.active) source_count += 1;
        }
        try self.poll_fds.ensureUnusedCapacity(self.allocator, 2 + extra_fds.len + source_count);
        self.poll_fds.appendAssumeCapacity(.{ .fd = self.keyboard.handle, .events = posix.POLL.IN, .revents = 0 });
        self.poll_fds.appendAssumeCapacity(.{ .fd = self.worker_wake.handles[0], .events = posix.POLL.IN, .revents = 0 });
        for (extra_fds) |extra| {
            self.poll_fds.appendAssumeCapacity(.{ .fd = extra.fd, .events = extra.events, .revents = 0 });
        }
        for (self.registered_fds.items) |source| {
            if (!source.active) continue;
            self.poll_fds.appendAssumeCapacity(.{ .fd = source.fd, .events = source.events, .revents = 0 });
        }
        if (try posix.poll(self.poll_fds.items, timeout_ms) == 0) return .{};
        var result = WaitResult{};
        if (self.poll_fds.items[0].revents != 0) result.input = true;
        if (self.poll_fds.items[1].revents != 0) {
            self.worker_wake.drain();
            result.worker = true;
        }
        for (extra_fds, self.poll_fds.items[2..][0..extra_fds.len]) |extra, descriptor| {
            if (descriptor.revents == 0) continue;
            try self.ready_extra.append(self.allocator, .{ .tag = extra.tag, .revents = descriptor.revents });
        }
        var source_poll_index = 2 + extra_fds.len;
        for (self.registered_fds.items, 0..) |source, index| {
            if (!source.active) continue;
            const revents = self.poll_fds.items[source_poll_index].revents;
            source_poll_index += 1;
            if (revents == 0) continue;
            try self.ready_fds.append(self.allocator, .{ .index = index, .generation = source.generation, .revents = revents });
        }
        result.ready_extra = self.ready_extra.items;
        for (self.ready_fds.items) |ready| {
            if (ready.index >= self.registered_fds.items.len) continue;
            const source = &self.registered_fds.items[ready.index];
            if (!source.active or source.generation != ready.generation) continue;
            const context = source.context;
            const on_ready = source.on_ready;
            on_ready(context, ready.revents);
        }
        return result;
    }

    /// Reads available bytes from `keyboard` into `input_buffer` when `input_ready`
    /// is set or the buffer is currently empty.
    pub fn readInput(self: *HostLoop, io: Io, input_ready: bool) ![]const u8 {
        if (input_ready or self.input_buffer.items.len == 0) {
            _ = try tty.readFd(self.allocator, io, self.keyboard.handle, &self.input_buffer);
        }
        return self.input_buffer.items;
    }

    pub fn decode(self: *HostLoop) !input_mod.DecodeResult {
        return input_mod.decodeWithRemainder(self.allocator, self.input_buffer.items);
    }

    /// Shifts unconsumed trailing bytes to the front of `input_buffer`.
    /// Decoded events may borrow input bytes until dispatch finishes.
    pub fn consume(self: *HostLoop, count: usize) void {
        const remaining = self.input_buffer.items[count..];
        std.mem.copyForwards(u8, self.input_buffer.items[0..remaining.len], remaining);
        self.input_buffer.shrinkRetainingCapacity(remaining.len);
        self.awaiting_continuation = remaining.len != 0;
    }
};
