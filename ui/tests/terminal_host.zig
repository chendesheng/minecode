const std = @import("std");
const builtin = @import("builtin");
const ui = @import("ui");
const tty = ui.tty;

test "tty: suspend restore sequence returns the terminal to the shell without a newline" {
    const sequence = tty.suspend_restore_sequence;
    try std.testing.expect(std.mem.indexOf(u8, sequence, "\x1b[?1049l") != null);
    try std.testing.expect(std.mem.indexOf(u8, sequence, "\x1b[?2004l") != null);
    try std.testing.expect(std.mem.indexOf(u8, sequence, "\x1b[?1006l") != null);
    try std.testing.expect(std.mem.indexOf(u8, sequence, "\x1b[?1003l") != null);
    try std.testing.expect(std.mem.indexOf(u8, sequence, "\x1b[?7h") != null);
    try std.testing.expect(std.mem.indexOf(u8, sequence, "\x1b[?25h") != null);
    try std.testing.expect(!std.mem.endsWith(u8, sequence, "\r\n"));
}

test "tty: crash restore sequence leaves the alternate screen and re-enables terminal modes" {
    const sequence = tty.crash_restore_sequence;
    try std.testing.expect(std.mem.indexOf(u8, sequence, "\x1b[?1049l") != null);
    try std.testing.expect(std.mem.indexOf(u8, sequence, "\x1b[?2004l") != null);
    try std.testing.expect(std.mem.indexOf(u8, sequence, "\x1b[?1006l") != null);
    try std.testing.expect(std.mem.indexOf(u8, sequence, "\x1b[?1003l") != null);
    try std.testing.expect(std.mem.indexOf(u8, sequence, "\x1b[?7h") != null);
    try std.testing.expect(std.mem.indexOf(u8, sequence, "\x1b[?25h") != null);
    try std.testing.expect(std.mem.endsWith(u8, sequence, "\r\n"));
}

test "tty: Windows terminal output preserves UTF-8 scalars and ANSI escape sequences" {
    const text = "\x1b[38;2;191;191;191m╭─你好😀\x1b[0m";
    const expected = std.unicode.utf8ToUtf16LeStringLiteral(text);
    for (0..text.len + 1) |split| {
        const complete = tty.utf8CompletePrefix(text[0..split]);
        var wide: [text.len]u16 = undefined;
        const first = try std.unicode.utf8ToUtf16Le(&wide, text[0..complete]);
        const second = try std.unicode.utf8ToUtf16Le(wide[first..], text[complete..]);
        try std.testing.expectEqualSlices(u16, expected, wide[0 .. first + second]);
        try std.testing.expect(split - complete <= 3);
    }
}

test "tty: Windows console writer preserves split scalars and buffered ANSI output" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const text = "\x1b[31m╭─你好😀\x1b[0m";
    var captured: std.ArrayList(u16) = .empty;
    defer captured.deinit(std.testing.allocator);
    var buffer: [3]u8 = undefined;
    var console = tty.WindowsConsoleWriter.init(std.testing.allocator, @ptrCast(&captured), &buffer);
    defer console.deinit();
    console.write_wide = struct {
        fn write(handle: std.os.windows.HANDLE, wide: []const u16) std.Io.Writer.Error!void {
            const list: *std.ArrayList(u16) = @ptrCast(@alignCast(handle));
            list.appendSlice(std.testing.allocator, wide) catch return error.WriteFailed;
        }
    }.write;
    for (text) |byte| try console.interface.writeByte(byte);
    try console.interface.flush();
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral(text), captured.items);
}

test "clipboard: writeOsc52 emits base64 OSC 52 sequence" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try ui.clipboard.writeOsc52(std.testing.allocator, &out.writer, "a\n");
    try std.testing.expectEqualStrings("\x1b]52;c;YQo=\x1b\\", out.written());
}

test "session: Ghostty and Rex environments enable Unicode placeholders" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();

    try environ.put("TERM", "xterm-256color");
    try std.testing.expect(!ui.session.placeholderHint(&environ));

    try environ.put("TERM_PROGRAM", "ghostty");
    try std.testing.expect(ui.session.placeholderHint(&environ));

    try environ.put("TERM_PROGRAM", "rex");
    try std.testing.expect(ui.session.placeholderHint(&environ));

    try environ.put("TERM_PROGRAM", "vscode");
    try std.testing.expect(!ui.session.placeholderHint(&environ));

    try environ.put("TERM", "xterm-rex");
    try std.testing.expect(ui.session.placeholderHint(&environ));

    try environ.put("TERM", "xterm-kitty");
    try std.testing.expect(ui.session.placeholderHint(&environ));

    try environ.put("TERM", "xterm-256color");
    try std.testing.expect(!ui.session.placeholderHint(&environ));
    try environ.put("GHOSTTY_RESOURCES_DIR", "/Applications/Ghostty.app/Contents/Resources/ghostty");
    try std.testing.expect(ui.session.placeholderHint(&environ));
    _ = environ.swapRemove("GHOSTTY_RESOURCES_DIR");
    try environ.put("GHOSTTY_SURFACE_ID", "0x1");
    try std.testing.expect(ui.session.placeholderHint(&environ));
    _ = environ.swapRemove("GHOSTTY_SURFACE_ID");
    try environ.put("TERM_PROGRAM", "kitty");
    try std.testing.expect(ui.session.placeholderHint(&environ));
}

test "host_loop: buffers initial bytes, tracks continuation, and wakes" {
    var loop = try ui.HostLoop.init(std.testing.allocator, "ab\x1b[");
    defer loop.deinit();
    try std.testing.expect(loop.hasBufferedInput());
    const decoded = try loop.decode();
    var items = decoded.items;
    defer items.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), items.items.len);
    try std.testing.expectEqual(@as(usize, 2), decoded.consumed);
    loop.consume(decoded.consumed);
    try std.testing.expect(!loop.hasBufferedInput());
    try std.testing.expectEqualStrings("\x1b[", loop.input_buffer.items);
    ui.WakeSignal.notify(loop.worker_wake);
    loop.worker_wake.drain();
}

test "host_loop: descriptor registrations dispatch readiness and dispose safely" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var loop = try ui.HostLoop.init(allocator, null);
    defer loop.deinit();
    const fds = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer {
        (std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = true } }).close(std.testing.io);
        (std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = true } }).close(std.testing.io);
    }

    const Sink = struct {
        calls: usize = 0,
        fd: std.posix.fd_t,
        loop: ?*ui.HostLoop = null,
        second: ?ui.host_loop.FdRegistration = null,
        fn ready(context: *anyopaque, revents: i16) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (revents & std.posix.POLL.IN != 0) {
                var buffer: [16]u8 = undefined;
                _ = std.posix.read(self.fd, &buffer) catch 0;
            }
            self.calls += 1;
            if (self.loop) |host| if (self.second) |registration| host.unregisterFd(registration);
        }
    };
    var sink = Sink{ .fd = fds[0] };
    const first = try loop.registerFd(fds[0], std.posix.POLL.IN, &sink, Sink.ready);
    const second = try loop.registerFd(fds[0], std.posix.POLL.IN, &sink, Sink.ready);
    sink.loop = &loop;
    sink.second = second;
    _ = std.posix.system.write(fds[1], "x", 1);
    _ = try loop.wait(1000, &.{});
    try std.testing.expectEqual(@as(usize, 1), sink.calls);
    loop.unregisterFd(first);

    _ = std.posix.system.write(fds[1], "y", 1);
    _ = try loop.wait(20, &.{});
    try std.testing.expectEqual(@as(usize, 1), sink.calls);
}
