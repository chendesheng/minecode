//! RAII interactive terminal session ("Electron BrowserWindow" host boundary).
//!
//! Manages raw mode, alternate screen, bracketed paste, mouse capture, line
//! wrap, OSC 22 pointer reset, SIGWINCH, capability probing, and POSIX
//! `SIGTSTP`/`SIGCONT` suspend/resume.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const tty = @import("tty.zig");
const probe = @import("probe.zig");
const pointer = @import("pointer.zig");

/// Terminals that implement Unicode placeholders but predate the kitty 0.50
/// feature query, so `ui.image.probe` cannot confirm them from its reply.
/// Ghostty and Rex share the libghostty terminal engine; kitty before 0.50 is
/// recognized through `KITTY_WINDOW_ID`.
pub fn placeholderHint(environ: *const std.process.Environ.Map) bool {
    if (environ.get("KITTY_WINDOW_ID") != null) return true;
    // Ghostty is also identifiable when it is launched without TERM_PROGRAM
    // (for example through a desktop entry or a wrapper) and through its
    // versioned terminfo name.
    if (environ.get("GHOSTTY_RESOURCES_DIR") != null) return true;
    if (environ.get("GHOSTTY_SURFACE_ID") != null) return true;
    if (environ.get("TERM_PROGRAM")) |program| {
        if (std.ascii.eqlIgnoreCase(program, "ghostty")) return true;
        if (std.ascii.eqlIgnoreCase(program, "rex")) return true;
        if (std.ascii.eqlIgnoreCase(program, "kitty")) return true;
    }
    if (environ.get("TERM")) |term| {
        if (std.ascii.eqlIgnoreCase(term, "xterm-ghostty")) return true;
        if (std.ascii.eqlIgnoreCase(term, "xterm-rex")) return true;
        if (std.ascii.eqlIgnoreCase(term, "xterm-kitty")) return true;
    }
    return false;
}

const ProbeHost = struct {
    io: Io,
    keyboard: Io.File,

    fn poll(context: *anyopaque, timeout_ms: i32) anyerror!bool {
        const self: *ProbeHost = @ptrCast(@alignCast(context));
        return tty.pollKeyboard(self.keyboard, timeout_ms);
    }

    fn read(context: *anyopaque, allocator: Allocator, buffer: *std.ArrayList(u8)) anyerror!void {
        const self: *ProbeHost = @ptrCast(@alignCast(context));
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        const read_bytes = try tty.readFd(allocator, self.io, self.keyboard.handle, &bytes);
        try buffer.appendSlice(allocator, read_bytes);
    }
};

pub const Session = struct {
    io: Io,
    keyboard: Io.File,
    orig_termios: tty.RawModeState,
    terminal_writer: tty.TerminalWriter,
    size: tty.Size,
    active: bool = false,

    /// Enters raw mode, alternate screen, bracketed paste, line-wrap disable,
    /// mouse capture and installs `SIGWINCH`. `out_buffer` must outlive the
    /// session. Call `deinit()` to reverse every mode in the proper order.
    pub fn enter(self: *Session, allocator: Allocator, io: Io, keyboard: Io.File, out_buffer: []u8) !void {
        const orig_termios = try tty.enableRawModeFor(keyboard);
        tty.rememberOrigTermios(orig_termios);
        errdefer tty.disableRawMode(orig_termios) catch {};

        self.* = .{
            .io = io,
            .keyboard = keyboard,
            .orig_termios = orig_termios,
            .terminal_writer = tty.TerminalWriter.init(allocator, io, out_buffer, orig_termios),
            .size = .{ .width = 80, .height = 24 },
            .active = false,
        };
        errdefer self.terminal_writer.deinit();

        const out = self.writer();
        errdefer out.flush() catch {};

        try tty.enableBracketedPaste(out);
        errdefer tty.disableBracketedPaste(out) catch {};

        try tty.enterAltScreen(out);
        errdefer tty.exitAltScreen(out) catch {};

        try tty.disableLineWrap(out);
        errdefer tty.enableLineWrap(out) catch {};

        try tty.enableMouseCapture(out);
        errdefer tty.disableMouseCapture(out) catch {};

        try tty.installSigWinch();
        self.size = try tty.getTerminalSize();
        self.active = true;
    }

    pub fn writer(self: *Session) *Io.Writer {
        return self.terminal_writer.writer();
    }

    pub fn deinit(self: *Session) void {
        if (!self.active) return;
        self.active = false;
        const out = self.writer();
        pointer.writeShape(out, .default) catch {};
        tty.disableMouseCapture(out) catch {};
        tty.enableLineWrap(out) catch {};
        tty.exitAltScreen(out) catch {};
        tty.disableBracketedPaste(out) catch {};
        out.flush() catch {};
        self.terminal_writer.deinit();
        tty.disableRawMode(self.orig_termios) catch {};
    }

    pub fn startProbe(self: *Session) !probe.Session {
        return probe.Session.start(self.io, self.writer());
    }

    pub fn finishProbe(
        self: *Session,
        allocator: Allocator,
        probe_session: probe.Session,
        placeholder_hint: bool,
    ) !probe.Result {
        var host = ProbeHost{ .io = self.io, .keyboard = self.keyboard };
        return probe_session.finish(
            allocator,
            self.io,
            .{ .context = &host, .poll = ProbeHost.poll, .read = ProbeHost.read },
            placeholder_hint,
        );
    }

    /// Stops the process with `SIGTSTP` and re-establishes all terminal modes
    /// upon `SIGCONT`. Returns the new terminal size if `SIGWINCH` arrived
    /// while stopped.
    pub fn suspendAndResume(self: *Session) !?tty.Size {
        if (builtin.os.tag == .windows) return null;
        const out = self.writer();
        try tty.suspendProcess(out, self.orig_termios);
        // SIGCONT resumes execution here.
        self.orig_termios = try tty.enableRawModeFor(self.keyboard);
        tty.rememberOrigTermios(self.orig_termios);
        try tty.enableBracketedPaste(out);
        try tty.enterAltScreen(out);
        try tty.disableLineWrap(out);
        try tty.enableMouseCapture(out);
        const maybe_resized = try tty.resizedSize();
        if (maybe_resized) |new_size| self.size = new_size;
        try tty.clearScreen(out);
        try out.flush();
        return maybe_resized;
    }
};
