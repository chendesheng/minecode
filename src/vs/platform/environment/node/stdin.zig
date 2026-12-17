// Adaptation of `src/vs/platform/environment/node/stdin.ts` for Minecode's
// terminal pager. Upstream redirects piped stdin into a temporary file for the
// Electron main process; here the bytes stream directly from the pipe. The
// controlling-terminal keyboard stays a ui/tty capability.
const std = @import("std");
const ui = @import("ui");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Reads the next block of piped data. Zero signals EOF.
pub fn read(io: Io, stream: Io.File, buffer: []u8) !usize {
    return stream.readStreaming(io, &.{buffer}) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => return err,
    };
}

/// A piped input that is connected to an interactive stdout. The owner reads
/// subsequent blocks from stdin into the same buffer after consuming
/// `buffer[0..first]`. Only UI input comes from `keyboard`.
pub const Input = struct {
    keyboard: Io.File,
    buffer: []u8,
    first: usize,

    pub const Files = struct {
        stdin: Io.File,
        stdout: Io.File,
        open_keyboard: *const fn (Io) anyerror!Io.File = ui.tty.openControllingKeyboard,

        // Windows reads the process parameters at runtime. Struct field
        // defaults would require these handles to be known at compile time.
        pub fn stdio() Files {
            return .{ .stdin = .stdin(), .stdout = .stdout() };
        }
    };

    /// Returns null when stdin is a terminal, empty, or a pipe whose bytes
    /// were copied through to a non-interactive stdout.
    pub fn open(allocator: Allocator, io: Io) !?Input {
        return openFor(allocator, io, .stdio());
    }

    /// The explicit-file form exists for tests and hosts that supply their
    /// own stdin/stdout handles. It preserves the same passthrough behavior.
    pub fn openFor(allocator: Allocator, io: Io, files: Files) !?Input {
        if (try files.stdin.isTty(io)) return null;
        const buffer = try allocator.alloc(u8, 64 * 1024);
        var owned = true;
        defer if (owned) allocator.free(buffer);
        var count = try read(io, files.stdin, buffer);
        if (count == 0) return null;
        if (try files.stdout.isTty(io)) {
            if (files.open_keyboard(io)) |keyboard| {
                owned = false;
                return .{ .keyboard = keyboard, .buffer = buffer, .first = count };
            } else |_| {}
        }
        while (count > 0) : (count = try read(io, files.stdin, buffer))
            try files.stdout.writeStreamingAll(io, buffer[0..count]);
        return null;
    }

    pub fn deinit(self: *Input, allocator: Allocator, io: Io) void {
        self.keyboard.close(io);
        allocator.free(self.buffer);
    }
};
