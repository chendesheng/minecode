// Native adaptation of the process-tree boundary in `vs/base/node/processes.ts`.
// Like Node, spawn returns a ChildProcess and kill signals it without reaping.
// Windows assigns a job before the child can start any descendants.
const std = @import("std");
const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;
const windows = std.os.windows;

extern fn minecode_start_in_job(process: windows.HANDLE, thread: windows.HANDLE, should_resume: windows.BOOL) ?windows.HANDLE;
extern fn minecode_terminate_job(job: windows.HANDLE) windows.BOOL;

pub fn spawn(io: std.Io, options: std.process.SpawnOptions) !ChildProcess {
    var launch = options;
    if (is_windows) launch.start_suspended = true;
    var native = try std.process.spawn(io, launch);
    errdefer native.kill(io);
    const job = if (is_windows) minecode_start_in_job(
        native.id.?,
        native.thread_handle,
        if (options.start_suspended) .FALSE else .TRUE,
    ) orelse return error.ProcessJobSetupFailed else {};

    const stdin = native.stdin;
    const stdout = native.stdout;
    const stderr = native.stderr;
    native.stdin = null;
    native.stdout = null;
    native.stderr = null;
    return .{
        .native = native,
        .job = job,
        .own_group = !is_windows and options.pgid == 0,
        .stdin = stdin,
        .stdout = stdout,
        .stderr = stderr,
    };
}

pub const ChildProcess = struct {
    native: std.process.Child,
    job: if (is_windows) ?windows.HANDLE else void,
    own_group: bool,
    stdin: ?std.Io.File,
    stdout: ?std.Io.File,
    stderr: ?std.Io.File,

    /// On Windows this signals every member of the job, including descendants
    /// whose immediate parent has exited. Synchronize with wait/killAndWait
    /// when a different thread owns the child's lifetime.
    pub fn kill(self: *const ChildProcess) bool {
        if (is_windows) {
            const job = self.job orelse return false;
            return minecode_terminate_job(job).toBool();
        }
        const pid = self.native.id orelse return false;
        std.posix.kill(if (self.own_group) -pid else pid, .TERM) catch return false;
        return true;
    }

    /// Terminate, reap, and close the streams the caller still owns.
    pub fn killAndWait(self: *ChildProcess, io: std.Io) void {
        if (is_windows) {
            _ = self.kill();
        } else if (self.own_group) {
            // Match forceful killTree for a private search group. Signal it
            // before reaping its leader, while the group ID is still ours.
            if (self.native.id) |pid| std.posix.kill(-pid, .KILL) catch {};
        }
        self.native.kill(io);
        self.finish(io);
    }

    pub fn wait(self: *ChildProcess, io: std.Io) !std.process.Child.Term {
        const term = try self.native.wait(io);
        self.finish(io);
        return term;
    }

    fn finish(self: *ChildProcess, io: std.Io) void {
        if (self.stdin) |file| file.close(io);
        if (self.stdout) |file| file.close(io);
        if (self.stderr) |file| file.close(io);
        self.stdin = null;
        self.stdout = null;
        self.stderr = null;
        if (is_windows) {
            if (self.job) |job| windows.CloseHandle(job);
            self.job = null;
        }
    }
};
