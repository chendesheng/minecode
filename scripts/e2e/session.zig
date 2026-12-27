//! Launch the installed editor directly, as a Git pager, or from an
//! interactive shell for job control. Only PTY output reaches the emulator.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const pty = @import("support").pty;
const dsl = @import("dsl.zig");
const screen = @import("screen.zig");
const fixture = @import("fixture.zig");
const Tree = @import("processes.zig").Tree;
const Str = dsl.Str;
const mem = std.mem;
const Io = std.Io;
const join = std.fs.path.join;
const fmt = std.fmt.allocPrint;
const now = fixture.now;
const shell_startup_timeout_ms: i64 = 10_000;
const teardown_grace_ms: i64 = 3_000;
const Session = @This();
f: *fixture.Fixture,
process: pty.PtyProcess,
terminal: screen.Terminal = .{},
tree: Tree,
shell: bool,
dir: Str,
transcript: std.ArrayList(u8) = .empty,
fed: usize = 0,
clipboard: ?[]u8 = null,
osc_scan: usize = 0,
inputs: std.ArrayList(u8) = .empty,
active: bool = true,
exited: bool = false,
track: bool,

fn shellCommand(a: mem.Allocator, args: []const Str) !Str {
    var cmd: std.ArrayList(u8) = .empty;
    for (args) |arg| {
        if (cmd.items.len != 0) try cmd.append(a, ' ');
        try cmd.append(a, '\'');
        try cmd.appendSlice(a, try mem.replaceOwned(u8, a, arg, "'", "'\\''"));
        try cmd.append(a, '\'');
    }
    return cmd.items;
}

pub const GitPager = enum { diff, show };
pub const LaunchOptions = struct {
    files: []const Str = &.{},
    cols: u16 = 140,
    rows: u16 = 40,
    session: bool = false,
    no_workspace: bool = false,
    shell: bool = false,
    git_pager: ?GitPager = null,
};

pub fn launch(f: *fixture.Fixture, opts: LaunchOptions, number: usize, track: bool, case_deadline: i64) !*Session {
    const a = f.a;
    const self = try a.create(Session);
    const dir = try join(a, &.{ f.artifacts, try fmt(a, "session-{d}", .{number}) });
    var args = try f.cli();
    if (opts.session) try args.appendSlice(a, &.{ "--session", try join(a, &.{ f.root, "session.json" }) });
    if (opts.git_pager != null) try args.append(a, "--pager") else if (!opts.no_workspace) try args.append(a, f.workspace);
    for (opts.files) |file| {
        const abs = try f.file(a, file);
        try args.append(a, if (opts.no_workspace) file else abs);
    }
    var env: std.ArrayList(pty.EnvVar) = .empty;
    var it = f.env.iterator();
    while (it.next()) |entry| {
        const value = if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "PATH")) f.launcher_path orelse entry.value_ptr.* else entry.value_ptr.*;
        try env.append(a, .{ .key = entry.key_ptr.*, .value = value });
    }
    var executable = f.launcher;
    var argv: []const Str = args.items[1..];
    if (opts.git_pager) |command| {
        // Git must own the terminal and pipe its output to the installed
        // pager. Restrict GIT_PAGER to this launch, including on relaunch.
        try env.append(a, .{ .key = "GIT_PAGER", .value = try shellCommand(a, args.items) });
        executable = f.shell;
        argv = switch (command) {
            .diff => &.{ "-c", "exec git diff" },
            .show => &.{ "-c", "exec git show" },
        };
    } else if (opts.shell) {
        executable = f.shell;
        argv = &.{ "--noprofile", "--norc", "-i" };
        if (windows) return error.RequiresPosixShell;
        try env.appendSlice(a, &.{ .{ .key = "PS1", .value = "MCE2E> " }, .{ .key = "ENV", .value = "/dev/null" }, .{ .key = "BASH_ENV", .value = "/dev/null" } });
    }
    const proc = try pty.PtyProcess.spawn(std.heap.c_allocator, .{
        .executable = executable,
        .args = argv,
        .cwd = f.workspace,
        .env = env.items,
        .inherit_env = false,
        .cols = opts.cols,
        .rows = opts.rows,
    });
    self.* = .{ .f = f, .process = proc, .tree = .{ .root = @intCast(proc.pid), .arena = a }, .dir = dir, .shell = opts.shell, .track = track };
    errdefer self.process.deinit();
    try self.terminal.init(std.heap.c_allocator, f.io, opts.cols, opts.rows);
    errdefer self.terminal.deinit();
    if (opts.shell) {
        const deadline = @min(now(f.io) + shell_startup_timeout_ms, case_deadline);
        while (mem.find(u8, self.transcript.items, "MCE2E> ") == null) {
            if (now(f.io) > deadline or try self.pump()) return error.ShellStartupFailed;
        }
        try self.send(try mem.concat(a, u8, &.{ try shellCommand(a, args.items), "\n" }));
        while (self.tree.job == null) {
            if (now(f.io) > deadline or try self.pump()) return error.ShellJobMissing;
            try self.tree.observe(f.io, true);
        }
    }
    return self;
}
pub fn send(self: *Session, bytes: Str) !void {
    if (self.exited) return error.AlreadyExited;
    self.drainFrames();
    if (self.track and mem.find(u8, bytes, "\x1bq") != null) try self.tree.observe(self.f.io, true);
    try self.inputs.print(self.f.a, "{f}\n", .{std.zig.fmtString(bytes)});
    try self.process.write(bytes);
}
/// Before new input or a resize, consume any output from the previous action.
pub fn drainFrames(self: *Session) void {
    const data = self.transcript.items;
    if (self.fed < data.len) self.terminal.feed(data[self.fed..]);
    self.fed = data.len;
}
pub fn pumpFrame(self: *Session) !bool {
    if (self.fed == self.transcript.items.len) try self.readOutput();
    if (self.fed < self.transcript.items.len) self.fed = self.terminal.feedFrame(self.transcript.items, self.fed);
    return self.exited and self.fed == self.transcript.items.len;
}
pub fn pump(self: *Session) !bool {
    try self.readOutput();
    self.drainFrames();
    return self.exited;
}
fn readOutput(self: *Session) !void {
    if (self.exited) return;
    if (self.process.hasPendingWrite()) try self.process.flush();
    var buf: [65536]u8 = undefined;
    for (0..64) |i| {
        const n = try self.process.read(&buf);
        if (n == 0) {
            // A previous frame may still match the next assertion. Give
            // pending input a chance to produce a frame, then read it.
            if (i == 0 and !self.process.waitForExit(0)) {
                try Io.sleep(self.f.io, .fromMilliseconds(50), .awake);
                continue;
            }
            break;
        }
        try self.transcript.appendSlice(self.f.a, buf[0..n]);
    }
    self.scanOsc52();
    if (self.process.waitForExit(0)) {
        _ = self.process.reap();
        self.exited = true;
    }
}

/// Tracks OSC 52 clipboard writes emitted by the application. The PTY
/// transcript is the authoritative output stream; terminal emulators are not
/// required to implement OSC 52.
fn scanOsc52(self: *Session) void {
    const data = self.transcript.items;
    const marker = "\x1b]52;";
    while (mem.findPos(u8, data, self.osc_scan, marker)) |start| {
        const payload_start = start + marker.len;
        const st = mem.findPos(u8, data, payload_start, "\x1b\\");
        const bell = mem.findPos(u8, data, payload_start, "\x07");
        const end = if (st != null and bell != null)
            @min(st.?, bell.?)
        else
            st orelse bell orelse {
                self.osc_scan = start;
                return;
            };
        const term_len: usize = if (st != null and end == st.?) 2 else 1;
        const body = data[payload_start..end];
        self.osc_scan = end + term_len;
        const separator = mem.indexOfScalar(u8, body, ';') orelse continue;
        const selection = body[0..separator];
        if (selection.len != 0 and !mem.eql(u8, selection, "c")) continue;
        const encoded = body[separator + 1 ..];
        if (encoded.len != 0 and encoded[0] == '?') continue;
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch continue;
        const decoded = self.f.a.alloc(u8, decoded_len) catch continue;
        std.base64.standard.Decoder.decode(decoded, encoded) catch continue;
        self.clipboard = decoded;
    } else {
        // Keep a possible split OSC prefix for the next read.
        self.osc_scan = data.len -| (marker.len - 1);
    }
}

pub fn clipboardText(self: *const Session) ?[]const u8 {
    return self.clipboard;
}
pub fn state(self: *Session, desired: Str, deadline: i64) !void {
    if (!self.shell) return error.RequiresShellLaunch;
    while (now(self.f.io) < deadline) {
        if (try self.pump()) return error.UnexpectedExit;
        try self.tree.observe(self.f.io, true);
        const stopped = self.tree.jobState() orelse return error.JobExited;
        if (stopped == dsl.eq(desired, "suspended")) return;
    }
    return error.JobStateTimeout;
}
pub fn stop(self: *Session, crash: bool, deadline: i64) !void {
    if (crash) {
        if (try self.pump()) return error.AlreadyExited;
        try self.tree.observe(self.f.io, true);
        if (windows) self.process.terminate() else if (self.shell) {
            _ = std.c.kill(@intCast(self.tree.job.?), .KILL);
        } else self.process.signal(.KILL);
    }
    if (self.shell) {
        while (now(self.f.io) < deadline) {
            if (try self.pump()) return error.UnexpectedShellExit;
            try self.tree.observe(self.f.io, true);
            if (self.tree.jobState() == null) break;
        } else return error.ExitTimeout;
        try self.send("exit $?\n");
    }
    while (!try self.pump()) if (now(self.f.io) > deadline) return error.ExitTimeout;
    const exit = self.process.reap();
    if (crash) {
        if (!windows and !self.shell and exit.signal != 9) return error.ExpectedKill;
        self.tree.cleanup(self.f.io);
    } else if (exit.code != 0) return error.NonzeroExit;
    self.active = false;
}
pub fn deinit(self: *Session) void {
    if (!self.exited) {
        if (!self.shell) {
            self.send("\x1bq") catch {};
            self.stop(false, now(self.f.io) + teardown_grace_ms) catch {};
        }
        if (!self.exited) self.tree.observe(self.f.io, true) catch {};
    }
    self.process.deinit();
    self.tree.cleanup(self.f.io);
    self.terminal.deinit();
}
pub fn dump(self: *Session) !void {
    const a = self.f.a;
    const io = self.f.io;
    try fixture.write(io, try join(a, &.{ self.dir, "terminal.ansi" }), self.transcript.items);
    try fixture.write(io, try join(a, &.{ self.dir, "input.txt" }), self.inputs.items);
    const frame = try self.terminal.frame(a);
    try fixture.write(io, try join(a, &.{ self.dir, "screen.txt" }), try frame.dump(a));
    try fixture.write(io, try join(a, &.{ self.dir, "cursor.txt" }), try fmt(a, "row {d}, column {d}, {s}, visible={}\n", .{ frame.cy + 1, frame.cx + 1, frame.style, frame.visible }));
    var logs = try Io.Dir.cwd().openDir(io, try fixture.checked(a, io, self.f.profile, "logs"), .{ .iterate = true });
    defer logs.close(io);
    var walker = try logs.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const target = try join(a, &.{ self.dir, "logs", entry.path });
        try entry.dir.copyFile(entry.basename, .cwd(), target, io, .{ .make_path = true });
    }
}
