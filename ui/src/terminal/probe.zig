//! Pipelined startup terminal capability probe.
//!
//! Combines the cell-border DCS query and the kitty graphics APC queries under
//! a single trailing Primary Device Attributes (DA1) sentinel. Because DCS
//! (`ESC P ...`), APC (`ESC _ G ...`), and DA1 (`CSI ? ... c`) use disjoint
//! wire encodings, terminals answer them in order before DA1 in one round-trip
//! instead of two sequential probes.
//!
//! Splitting `Session.start` and `Session.finish` also allows the host to run
//! local startup work while the terminal round-trip is in flight, reducing
//! blocking probe wait to ~0ms on fast terminals and cutting worst-case
//! non-DA1 timeout in half.

const std = @import("std");
const cell_border = @import("../render/cell_border.zig");
const image = @import("image.zig");

pub const ProbeHost = cell_border.ProbeHost;
pub const timeout_ms: i64 = cell_border.probe_timeout_ms;

pub const Result = struct {
    border: cell_border.ProbeResult = .{},
    image: image.ProbeResult = .{},
    /// Raw bytes read while probing, including the replies and any user input
    /// typed during startup. Feed through the normal input decoder.
    leftover: ?[]u8 = null,

    pub fn deinit(self: *const Result, allocator: std.mem.Allocator) void {
        if (self.leftover) |bytes| allocator.free(bytes);
    }
};

pub const Session = struct {
    deadline_ms: i64,

    /// Emits all startup capability queries followed by one DA1 sentinel and
    /// flushes the stream. Call `finish` after any overlapped local startup
    /// work to collect and parse the replies.
    pub fn start(io: std.Io, out: *std.Io.Writer) !Session {
        try cell_border.writeQuery(out);
        try image.writeQueries(out);
        try cell_border.writeDa1(out);
        try out.flush();
        return .{
            .deadline_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds() + timeout_ms,
        };
    }

    /// Reads terminal replies until DA1 arrives, EOF is hit, or the session
    /// deadline expires. Even if the deadline elapsed during overlapped local
    /// work, performs a non-blocking poll (`0ms`) first so already-buffered
    /// replies are still collected.
    pub fn finish(
        self: Session,
        allocator: std.mem.Allocator,
        io: std.Io,
        host: ProbeHost,
        placeholders_hint: bool,
    ) !Result {
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(allocator);

        var first_poll = true;
        while (true) {
            const now = std.Io.Timestamp.now(io, .awake).toMilliseconds();
            const remaining: i32 = if (now >= self.deadline_ms) blk: {
                if (!first_poll) break;
                break :blk 0;
            } else @intCast(@min(self.deadline_ms - now, timeout_ms));
            first_poll = false;
            if (!try host.poll(host.context, remaining)) break;
            const before = buffer.items.len;
            try host.read(host.context, allocator, &buffer);
            if (buffer.items.len == before) break;
            if (cell_border.containsDa1(buffer.items)) break;
        }

        return .{
            .border = cell_border.parseProbeReply(buffer.items),
            .image = image.parseProbeReply(buffer.items, placeholders_hint),
            .leftover = if (buffer.items.len == 0) null else try allocator.dupe(u8, buffer.items),
        };
    }
};

/// Convenience one-shot helper for callers that do not overlap local work.
pub fn probe(
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    host: ProbeHost,
    placeholders_hint: bool,
) !Result {
    const session = try Session.start(io, out);
    return session.finish(allocator, io, host, placeholders_hint);
}
