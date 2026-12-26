// Native pty backend, with POSIX forkpty and a Windows ConPTY backend.
//
// This is the process implementation used *inside* the ported pty host
// (`ptyHost.zig`/`ptyHostService.zig`), corresponding to node-pty inside
// VS Code's pty host. It is deliberately small: one forkpty child per
// terminal, a non-blocking master fd, a bounded input/output queue, resize
// ioctls and process reaping. Windows delegates to ptyWindows.zig and its
// event-driven ConPTY workers.
//
// The child executes only async-signal-safe operations after fork (chdir,
// execve, _exit); argv/envp and their strings are fully built before fork.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

pub const is_supported = true;
pub const PtyProcess = if (is_windows) @import("ptyWindows.zig").WindowsPtyProcess else PosixPtyProcess;

pub const EnvVar = @import("../common/terminal.zig").EnvVar;

pub const SpawnOptions = struct {
    /// Absolute executable path.
    executable: []const u8,
    /// Arguments after argv[0]. argv[0] is the executable path.
    args: []const []const u8 = &.{},
    raw_args: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    env: []const EnvVar = &.{},
    inherit_env: bool = true,
    cols: u16 = 80,
    rows: u16 = 24,
    /// Total pixel extent of the grid (`TIOCGWINSZ` ws_xpixel/ws_ypixel).
    /// `forkpty` has no separate cell-size option, so callers multiply the
    /// terminal's measured cell size by cols/rows. Zero leaves pixels unset.
    xpixel: u16 = 0,
    ypixel: u16 = 0,
};

pub const Size = struct {
    cols: u16,
    rows: u16,
};

/// Result of reaping the child.
pub const Exit = struct {
    code: ?i32 = null,
    signal: ?i32 = null,
};

pub const ProcessError = error{
    UnsupportedPlatform,
    PtyOpenFailed,
    WriteFailed,
    ReadFailed,
};

/// The maximum amount of pending input we buffer for a terminal. A paste or a
/// program that stops reading cannot grow this without bound.
pub const max_pending_write: usize = 1024 * 1024;

const PosixPtyProcess = struct {
    allocator: Allocator,
    master: posix.fd_t,
    pid: posix.pid_t,
    pending: std.ArrayList(u8),
    exit: ?Exit = null,
    master_open: bool = true,
    exit_fd: posix.fd_t,
    exit_waiter: ?std.Thread = null,

    pub fn spawn(allocator: Allocator, options: SpawnOptions) !PosixPtyProcess {
        if (comptime is_windows) return error.UnsupportedPlatform;
        return spawnPosix(allocator, options);
    }

    fn spawnPosix(allocator: Allocator, options: SpawnOptions) !PosixPtyProcess {
        if (!builtin.link_libc) @compileError("the PTY host requires libc");
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();

        const executable_z = try dupeZ(scratch, options.executable);
        const argv = try scratch.allocSentinel(?[*:0]const u8, options.args.len + 1, null);
        argv[0] = executable_z.ptr;
        for (options.args, 0..) |arg, index| {
            const arg_z = try dupeZ(scratch, arg);
            argv[index + 1] = arg_z.ptr;
        }

        const envp = try buildEnviron(scratch, options.env, options.inherit_env);
        const cwd_z = if (options.cwd) |cwd| try dupeZ(scratch, cwd) else null;

        var master: c_int = -1;
        var window = posix.winsize{
            .row = options.rows,
            .col = options.cols,
            .xpixel = options.xpixel,
            .ypixel = options.ypixel,
        };
        const pid = forkpty(&master, null, null, &window);
        if (pid < 0) return error.PtyOpenFailed;

        if (pid == 0) {
            // Child: only async-signal-safe calls from here.
            if (cwd_z) |cwd| {
                if (std.c.chdir(cwd.ptr) != 0) std.c._exit(1);
            }
            _ = std.c.execve(executable_z.ptr, argv.ptr, envp.ptr);
            std.c._exit(127);
        }

        const master_fd: posix.fd_t = @intCast(master);
        errdefer {
            _ = std.c.close(master_fd);
            _ = std.c.kill(pid, .KILL);
            _ = reapChild(pid);
        }
        // forkpty does not reliably preserve the optional pixel fields on the
        // initial winsize (glibc's openpty path on Linux leaves them zero).
        // Apply the complete window through the same master ioctl used by
        // resize.
        if (std.c.ioctl(master_fd, setWinsizeRequest(), @intFromPtr(&window)) != 0) return error.PtyOpenFailed;
        try setNonBlocking(master_fd);
        const monitor = try monitorExit(pid);
        return .{
            .allocator = allocator,
            .master = master_fd,
            .exit_fd = monitor.fd,
            .exit_waiter = monitor.waiter,
            .pid = @intCast(pid),
            .pending = .empty,
        };
    }

    pub fn deinit(self: *PosixPtyProcess) void {
        self.pending.deinit(self.allocator);
        if (comptime is_windows) return;
        self.closeMaster();
        if (self.exit == null) {
            self.signal(posix.SIG.HUP);
            if (!self.waitForExit(100)) {
                self.signal(posix.SIG.KILL);
                _ = std.c.kill(self.pid, .KILL);
            }
            _ = self.reap();
        }
        _ = std.c.close(self.exit_fd);
    }

    pub fn isRunning(self: *const PosixPtyProcess) bool {
        return self.exit == null and self.master_open;
    }

    pub fn fd(self: *const PosixPtyProcess) ?posix.fd_t {
        if (comptime is_windows) return null;
        if (!self.master_open) return null;
        return self.master;
    }

    /// Reads available bytes. Returns 0 both for EAGAIN and EOF; EOF is
    /// signalled separately through the process-exit descriptor.
    pub fn read(self: *PosixPtyProcess, buffer: []u8) !usize {
        if (comptime is_windows) return error.UnsupportedPlatform;
        if (!self.master_open or buffer.len == 0) return 0;
        const n = posix.read(self.master, buffer) catch |err| switch (err) {
            error.WouldBlock => return 0,
            error.InputOutput, error.ConnectionResetByPeer => {
                self.closeMaster();
                return 0;
            },
            else => return err,
        };
        if (n == 0) self.closeMaster();
        return n;
    }

    /// Queues bytes for the shell. They are flushed immediately when possible;
    /// call `flush` again when the master is writable.
    pub fn write(self: *PosixPtyProcess, bytes: []const u8) !void {
        if (comptime is_windows) return error.UnsupportedPlatform;
        if (bytes.len == 0) return;
        if (self.exit != null or !self.master_open) return;
        if (self.pending.items.len + bytes.len > max_pending_write) return error.WriteFailed;
        try self.pending.appendSlice(self.allocator, bytes);
        try self.flush();
    }

    pub fn hasPendingWrite(self: *const PosixPtyProcess) bool {
        if (comptime is_windows) return false;
        return self.pending.items.len != 0;
    }

    /// Writes as much of the pending queue as the master accepts.
    pub fn flush(self: *PosixPtyProcess) !void {
        if (comptime is_windows) return error.UnsupportedPlatform;
        if (!self.master_open) {
            self.pending.clearRetainingCapacity();
            return;
        }
        while (self.pending.items.len > 0) {
            const rc = std.c.write(self.master, self.pending.items.ptr, self.pending.items.len);
            if (rc < 0) {
                switch (std.c.errno(rc)) {
                    .INTR => continue,
                    .AGAIN => return,
                    .PIPE, .IO, .CONNRESET => {
                        self.pending.clearRetainingCapacity();
                        return;
                    },
                    else => return error.WriteFailed,
                }
            }
            const written: usize = @intCast(rc);
            if (written == 0) return;
            const remaining = self.pending.items.len - written;
            std.mem.copyForwards(u8, self.pending.items[0..remaining], self.pending.items[written..]);
            self.pending.items.len = remaining;
        }
    }

    pub fn resize(self: *PosixPtyProcess, cols: u16, rows: u16) !void {
        return self.resizeWithPixels(cols, rows, 0, 0);
    }

    pub fn resizeWithPixels(self: *PosixPtyProcess, cols: u16, rows: u16, xpixel: u16, ypixel: u16) !void {
        if (comptime is_windows) return error.UnsupportedPlatform;
        if (!self.master_open) return;
        var window = posix.winsize{
            .row = rows,
            .col = cols,
            .xpixel = xpixel,
            .ypixel = ypixel,
        };
        const rc = std.c.ioctl(self.master, setWinsizeRequest(), @intFromPtr(&window));
        if (rc != 0) return error.WriteFailed;
    }

    /// Sends a signal to the child's process group (forkpty made it the
    /// session leader, so the shell and its foreground children are covered).
    pub fn signal(self: *PosixPtyProcess, sig: posix.SIG) void {
        if (comptime is_windows) return;
        _ = std.c.kill(-self.pid, sig);
    }

    pub fn waitForExit(self: *const PosixPtyProcess, timeout_ms: i32) bool {
        if (comptime is_windows) return false;
        var fds = [_]posix.pollfd{.{ .fd = self.exit_fd, .events = posix.POLL.IN, .revents = 0 }};
        return (posix.poll(&fds, timeout_ms) catch return false) != 0;
    }

    /// Called after the exit descriptor becomes ready, or after termination.
    pub fn reap(self: *PosixPtyProcess) Exit {
        if (comptime is_windows) return .{};
        if (self.exit == null) {
            if (self.exit_waiter) |waiter| waiter.join();
            self.exit = reapChild(self.pid);
        }
        return self.exit.?;
    }

    pub fn closeMaster(self: *PosixPtyProcess) void {
        if (comptime is_windows) return;
        if (!self.master_open) return;
        _ = std.c.close(self.master);
        self.master_open = false;
    }
};

fn buildEnviron(
    scratch: Allocator,
    overrides: []const EnvVar,
    inherit: bool,
) ![:null]const ?[*:0]const u8 {
    var values: std.ArrayList(?[*:0]const u8) = .empty;
    if (inherit) {
        const environ = std.mem.span(std.c.environ);
        var deleted = std.StringHashMapUnmanaged(void).empty;
        for (overrides) |entry| {
            if (entry.value == null) {
                try deleted.put(scratch, entry.key, {});
            }
        }
        for (environ) |maybe_entry| {
            const entry = maybe_entry orelse continue;
            const bytes = std.mem.span(entry);
            const equals = std.mem.indexOfScalar(u8, bytes, '=') orelse continue;
            const key = bytes[0..equals];
            if (isOverridden(overrides, key) or deleted.contains(key)) continue;
            try values.append(scratch, entry);
        }
    }
    for (overrides, 0..) |entry, index| {
        if (isOverridden(overrides[index + 1 ..], entry.key)) continue;
        const value = entry.value orelse continue;
        const joined = try std.fmt.allocPrint(scratch, "{s}={s}", .{ entry.key, value });
        const joined_z = try dupeZ(scratch, joined);
        try values.append(scratch, joined_z.ptr);
    }
    try values.append(scratch, null);
    const slice = try values.toOwnedSlice(scratch);
    const sentinel = try scratch.allocSentinel(?[*:0]const u8, slice.len - 1, null);
    @memcpy(sentinel, slice[0 .. slice.len - 1]);
    return sentinel;
}

fn isOverridden(overrides: []const EnvVar, key: []const u8) bool {
    for (overrides) |entry| {
        if (std.mem.eql(u8, entry.key, key)) return true;
    }
    return false;
}

fn parseStatus(status: c_int) Exit {
    const signal_number = status & 0x7f;
    if (signal_number == 0) {
        return .{ .code = (status >> 8) & 0xff };
    }
    return .{ .signal = signal_number };
}

extern "c" fn minecode_process_exit_fd(pid: posix.pid_t) c_int;

fn monitorExit(pid: posix.pid_t) !struct { fd: posix.fd_t, waiter: ?std.Thread = null } {
    switch (builtin.os.tag) {
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => {
            const fd = minecode_process_exit_fd(pid);
            if (fd < 0) return error.ProcessMonitorFailed;
            return .{ .fd = fd };
        },
        .linux => {
            const fd = std.os.linux.pidfd_open(pid, 0);
            switch (std.os.linux.errno(fd)) {
                .SUCCESS => return .{ .fd = @intCast(fd) },
                .NOSYS, .PERM, .ACCES => {},
                else => return error.ProcessMonitorFailed,
            }
        },
        else => {},
    }
    // Older Linux kernels and other POSIX hosts expose waitid through a
    // descriptor using one sleeping waiter. Only the owner reaps the child.
    var wake: [2]posix.fd_t = undefined;
    if (std.c.pipe(&wake) != 0) return error.PtyOpenFailed;
    errdefer for (wake) |descriptor| {
        _ = std.c.close(descriptor);
    };
    for (wake) |descriptor| {
        if (std.c.fcntl(descriptor, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)) < 0) return error.PtyOpenFailed;
    }
    const waiter = try std.Thread.spawn(.{}, waitForProcessExit, .{ pid, wake[1] });
    return .{ .fd = wake[0], .waiter = waiter };
}

extern "c" fn minecode_wait_for_process_exit(pid: posix.pid_t, wake_fd: c_int) void;

fn waitForProcessExit(pid: posix.pid_t, wake_fd: c_int) void {
    minecode_wait_for_process_exit(pid, wake_fd);
}

fn reapChild(pid: posix.pid_t) Exit {
    var status: c_int = 0;
    while (true) {
        const result = std.c.waitpid(pid, &status, 0);
        if (result >= 0) return parseStatus(status);
        if (std.c.errno(result) != .INTR) return .{};
    }
}

fn setNonBlocking(fd: posix.fd_t) !void {
    const current = std.c.fcntl(fd, posix.F.GETFL);
    if (current < 0) return error.PtyOpenFailed;
    const bits: u32 = @intCast(current);
    var flags: posix.O = @bitCast(bits);
    flags.NONBLOCK = true;
    const updated: u32 = @bitCast(flags);
    const rc = std.c.fcntl(fd, posix.F.SETFL, @as(c_int, @bitCast(updated)));
    if (rc < 0) return error.PtyOpenFailed;
}

fn setWinsizeRequest() c_int {
    return switch (builtin.os.tag) {
        .macos => @bitCast(@as(u32, 0x80087467)),
        else => @intCast(posix.T.IOCSWINSZ),
    };
}

fn dupeZ(allocator: Allocator, bytes: []const u8) ![:0]u8 {
    const result = try allocator.allocSentinel(u8, bytes.len, 0);
    @memcpy(result, bytes);
    return result;
}

extern "c" fn forkpty(
    amaster: *c_int,
    name: ?[*]u8,
    termp: ?*const anyopaque,
    winp: ?*const posix.winsize,
) c_int;

test "pty: build an explicit environment" {
    if (comptime is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const envp = try buildEnviron(arena.allocator(), &.{
        .{ .key = "TERM", .value = "xterm-256color" },
        .{ .key = "REMOVED", .value = null },
    }, false);
    try std.testing.expectEqualStrings("TERM=xterm-256color", std.mem.span(envp[0].?));
    try std.testing.expect(envp[1] == null);
}

test "pty: parse wait status" {
    try std.testing.expectEqual(@as(?i32, 7), parseStatus(7 << 8).code);
    try std.testing.expectEqual(@as(?i32, 15), parseStatus(15).signal);
}

test "pty: spawn a shell, read output, resize and reap" {
    if (comptime is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var process = PtyProcess.spawn(allocator, .{
        .executable = "/bin/sh",
        .args = &.{ "-c", "printf 'pty-hello\\r\\n'; stty size" },
        .cols = 40,
        .rows = 12,
        .env = &.{
            .{ .key = "TERM", .value = "xterm-256color" },
        },
    }) catch |err| switch (err) {
        // Some CI sandboxes do not expose /dev/ptmx to unprivileged tests.
        error.PtyOpenFailed => return error.SkipZigTest,
        else => return err,
    };
    defer process.deinit();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var buffer: [4096]u8 = undefined;
    var fds = [_]posix.pollfd{
        .{ .fd = process.master, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = process.exit_fd, .events = posix.POLL.IN, .revents = 0 },
    };
    while (process.exit == null) {
        try std.testing.expect(try posix.poll(&fds, 5000) != 0);
        if (fds[0].revents != 0 or fds[1].revents != 0) {
            while (true) {
                const n = try process.read(&buffer);
                if (n == 0) break;
                try output.appendSlice(allocator, buffer[0..n]);
            }
            fds[0].fd = process.fd() orelse -1;
        }
        if (fds[1].revents != 0) _ = process.reap();
    }
    try std.testing.expect(process.exit != null);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "pty-hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "12 40") != null);
}

test "pty: last explicit environment override wins including removal" {
    if (comptime is_windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const envp = try buildEnviron(arena.allocator(), &.{
        .{ .key = "TERM", .value = "old" },
        .{ .key = "REMOVE", .value = "present" },
        .{ .key = "TERM", .value = "new" },
        .{ .key = "REMOVE", .value = null },
    }, false);
    try std.testing.expectEqualStrings("TERM=new", std.mem.span(envp[0].?));
    try std.testing.expect(envp[1] == null);
}

test {
    _ = @import("ptyWindows.zig");
}

test "pty: spawn and resize report pixel extents through TIOCGWINSZ" {
    if (comptime is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var process = PtyProcess.spawn(allocator, .{
        .executable = "/bin/sh",
        .args = &.{ "-c", "read -r ready && stty size" },
        .cols = 40,
        .rows = 12,
        .xpixel = 720,
        .ypixel = 432,
    }) catch |err| switch (err) {
        error.PtyOpenFailed => return error.SkipZigTest,
        else => return err,
    };
    defer process.deinit();

    var window: posix.winsize = std.mem.zeroes(posix.winsize);
    try std.testing.expectEqual(@as(c_int, 0), std.c.ioctl(process.master, posix.T.IOCGWINSZ, @intFromPtr(&window)));
    try std.testing.expectEqual(@as(u16, 40), window.col);
    try std.testing.expectEqual(@as(u16, 12), window.row);
    try std.testing.expectEqual(@as(u16, 720), window.xpixel);
    try std.testing.expectEqual(@as(u16, 432), window.ypixel);

    try process.resizeWithPixels(80, 20, 1440, 720);
    try std.testing.expectEqual(@as(c_int, 0), std.c.ioctl(process.master, posix.T.IOCGWINSZ, @intFromPtr(&window)));
    try std.testing.expectEqual(@as(u16, 80), window.col);
    try std.testing.expectEqual(@as(u16, 20), window.row);
    try std.testing.expectEqual(@as(u16, 1440), window.xpixel);
    try std.testing.expectEqual(@as(u16, 720), window.ypixel);
    try process.write("ready\n");

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var buffer: [4096]u8 = undefined;
    var fds = [_]posix.pollfd{
        .{ .fd = process.master, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = process.exit_fd, .events = posix.POLL.IN, .revents = 0 },
    };
    while (process.exit == null) {
        try std.testing.expect(try posix.poll(&fds, 5000) != 0);
        if (fds[0].revents != 0 or fds[1].revents != 0) {
            while (true) {
                const n = try process.read(&buffer);
                if (n == 0) break;
                try output.appendSlice(allocator, buffer[0..n]);
            }
            fds[0].fd = process.fd() orelse -1;
        }
        if (fds[1].revents != 0) _ = process.reap();
    }
    try std.testing.expect(std.mem.indexOf(u8, output.items, "20 80") != null);
}
