//! Raw terminal and OS clipboard transport.
//!
//! Writes text to the outer terminal via OSC 52 (`ESC ] 52 ; c ; <b64> ESC \`)
//! and reads the OS clipboard through the platform clipboard utility when
//! available. Higher-level in-memory fallback and structured metadata stay in
//! the application's clipboard service.

const std = @import("std");
const builtin = @import("builtin");

/// Emits an OSC 52 clipboard-set sequence carrying `text` as base64 and flushes `writer`.
pub fn writeOsc52(allocator: std.mem.Allocator, writer: *std.Io.Writer, text: []const u8) !void {
    const encoder = std.base64.standard.Encoder;
    const encoded = try allocator.alloc(u8, encoder.calcSize(text.len));
    defer allocator.free(encoded);
    _ = encoder.encode(encoded, text);
    try writer.print("\x1b]52;c;{s}\x1b\\", .{encoded});
    try writer.flush();
}

/// Reads plain text from the native OS clipboard, returning `null` when no
/// clipboard helper succeeded. Caller owns the returned slice.
pub fn readSystemText(allocator: std.mem.Allocator, io: std.Io) ?[]u8 {
    const commands: []const []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{&.{"pbpaste"}},
        .windows => &.{&.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); [Console]::Write((Get-Clipboard -Raw))" }},
        .linux, .freebsd => &.{ &.{ "wl-paste", "--no-newline" }, &.{ "xclip", "-selection", "clipboard", "-out" } },
        else => &.{},
    };
    for (commands) |argv| {
        const result = std.process.run(allocator, io, .{ .argv = argv }) catch continue;
        defer allocator.free(result.stderr);
        if (result.term == .exited and result.term.exited == 0) return result.stdout;
        allocator.free(result.stdout);
    }
    return null;
}
