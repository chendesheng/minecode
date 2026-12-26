const std = @import("std");
const ui = @import("ui");

const FakeProbeHost = struct {
    chunks: []const []const u8,
    index: usize = 0,

    fn poll(context: *anyopaque, _: i32) anyerror!bool {
        const self: *FakeProbeHost = @ptrCast(@alignCast(context));
        return self.index < self.chunks.len;
    }

    fn read(context: *anyopaque, allocator: std.mem.Allocator, buffer: *std.ArrayList(u8)) anyerror!void {
        const self: *FakeProbeHost = @ptrCast(@alignCast(context));
        if (self.index >= self.chunks.len) return;
        try buffer.appendSlice(allocator, self.chunks[self.index]);
        self.index += 1;
    }

    fn host(self: *FakeProbeHost) ui.probe.ProbeHost {
        return .{ .context = self, .poll = poll, .read = read };
    }
};

test "probe: pipelines cell-border and image queries under one DA1 sentinel" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const session = try ui.probe.Session.start(io, &out.writer);
    const written = out.written();
    // Single DA1 sentinel at the end of both queries.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, "\x1b[c"));
    try std.testing.expect(std.mem.endsWith(u8, written, "\x1b[c"));

    var fake = FakeProbeHost{
        .chunks = &.{
            "\x1bP1+bcell-border;ok;1;pen,rect\x1b\\",
            "\x1b_Gi=31;OK\x1b\\\x1b_Gi=32,e=T,U=1;OK\x1b\\",
            "x\x1b[?62;22c",
        },
    };
    const result = try session.finish(allocator, io, fake.host(), false);
    defer result.deinit(allocator);

    try std.testing.expect(result.border.supported);
    try std.testing.expectEqual(@as(u8, 1), result.border.capabilities.version);
    try std.testing.expect(result.border.capabilities.has(.pen));
    try std.testing.expect(result.image.graphics_ok);
    try std.testing.expect(result.image.feature_ok);
    try std.testing.expectEqual(ui.image.Capability.unicode_placeholders, result.image.capability);
    try std.testing.expect(result.leftover != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, result.leftover.?, 'x') != null);
}

test "probe: expired overlapped session still collects already-buffered reply" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // Simulate a session whose deadline already elapsed during local CPU work.
    const expired = ui.probe.Session{ .deadline_ms = 0 };
    var fake = FakeProbeHost{
        .chunks = &.{"\x1b_Gi=31;OK\x1b\\\x1b[?62;22c"},
    };
    const result = try expired.finish(allocator, io, fake.host(), true);
    defer result.deinit(allocator);

    try std.testing.expect(!result.border.supported);
    try std.testing.expect(result.image.graphics_ok);
    try std.testing.expectEqual(ui.image.Capability.unicode_placeholders, result.image.capability);
}

test "probe: DA1-only reply disables both capabilities without waiting" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var fake = FakeProbeHost{ .chunks = &.{"\x1b[?62;22c"} };
    const result = try ui.probe.probe(allocator, io, &out.writer, fake.host(), false);
    defer result.deinit(allocator);

    try std.testing.expect(!result.border.supported);
    try std.testing.expect(!result.image.graphics_ok);
    try std.testing.expectEqual(ui.image.Capability.none, result.image.capability);
}

test "probe: Ghostty graphics-only reply is enough for unicode placeholders" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environ: std.process.Environ.Map = .init(allocator);
    defer environ.deinit();
    try environ.put("TERM", "xterm-ghostty");
    try environ.put("TERM_PROGRAM", "ghostty");
    try environ.put("GHOSTTY_RESOURCES_DIR", "/Applications/Ghostty.app/Contents/Resources/ghostty");

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // Ghostty answers the graphics query but not the newer feature query.
    var fake = FakeProbeHost{ .chunks = &.{"\x1b_Gi=31;OK\x1b\\\x1b[?62;22c"} };
    const result = try ui.probe.probe(allocator, io, &out.writer, fake.host(), ui.session.placeholderHint(&environ));
    defer result.deinit(allocator);

    try std.testing.expect(result.image.graphics_ok);
    try std.testing.expect(!result.image.feature_ok);
    try std.testing.expectEqual(ui.image.Capability.unicode_placeholders, result.image.capability);
}
