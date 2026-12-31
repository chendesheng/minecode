//! Backend-neutral POSIX descriptor readiness watcher interface.
//!
//! TUI hosts back this with `ui.HostLoop` (`poll`), while GUI hosts back it
//! with the OS main run loop (for example macOS GCD `dispatch_source` on the
//! main queue) so integrated terminals and IPC channels deliver readiness
//! without polling threads.

const std = @import("std");
const builtin = @import("builtin");

pub const Fd = if (builtin.os.tag == .windows) void else std.posix.fd_t;

/// Opaque handle returned by `FdWatcher.registerFd`.
pub const FdRegistration = struct {
    index: usize,
    generation: u32,
};

pub const FdCallback = *const fn (*anyopaque, i16) void;

pub const FdWatcher = struct {
    context: *anyopaque,
    register_fd: *const fn (*anyopaque, Fd, i16, *anyopaque, FdCallback) anyerror!FdRegistration,
    update_fd: *const fn (*anyopaque, FdRegistration, i16) void,
    unregister_fd: *const fn (*anyopaque, FdRegistration) void,

    pub fn registerFd(
        self: FdWatcher,
        fd: Fd,
        events: i16,
        context: *anyopaque,
        on_ready: FdCallback,
    ) anyerror!FdRegistration {
        return self.register_fd(self.context, fd, events, context, on_ready);
    }

    pub fn updateFd(self: FdWatcher, registration: FdRegistration, events: i16) void {
        self.update_fd(self.context, registration, events);
    }

    pub fn unregisterFd(self: FdWatcher, registration: FdRegistration) void {
        self.unregister_fd(self.context, registration);
    }
};
