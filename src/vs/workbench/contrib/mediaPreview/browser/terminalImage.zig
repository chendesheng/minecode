//! Terminal adaptation of the image element in imageViewer.ts.
//! The preview owns one private image store so that zooming updates only
//! its placement. The UI library owns the same upload, playback and
//! cancellation lifecycle as a DOM image, without a second file read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const mediaImage = @import("../common/mediaImage.zig");

pub const TerminalImage = struct {
    store: *ui.ImageStore,
    entry: *ui.ImageEntry,

    pub fn init(
        allocator: Allocator,
        runtime: *ui.image.Runtime,
        io: std.Io,
        path: []const u8,
        decoded: mediaImage.Decoded,
    ) !*TerminalImage {
        const self = try allocator.create(TerminalImage);
        errdefer allocator.destroy(self);
        const store = try ui.ImageStore.init(allocator, runtime, "");
        errdefer store.deinit();
        self.* = .{ .store = store, .entry = try store.adoptDecoded(path, decoded, io) };
        return self;
    }

    pub fn deinit(self: *TerminalImage) void {
        const allocator = self.store.allocator;
        self.store.deinit();
        allocator.destroy(self);
    }

    pub fn ensurePlacement(self: *TerminalImage, cols: usize, rows: usize) !void {
        _ = try self.store.ensureUploaded(self.entry);
        try self.store.ensurePlaced(self.entry, cols, rows);
    }

    pub fn invalidate(self: *TerminalImage) void {
        self.store.invalidateTerminal();
    }
};

test "terminalImage: uploads once and re-places on size changes" {
    const allocator = std.testing.allocator;
    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);

    const png = try allocator.dupe(u8, "png-bytes");
    var decoded = mediaImage.Decoded{
        .width = 20,
        .height = 10,
        .payload = .{ .png = png },
    };
    // Ownership moves into the terminal image.
    const image = try TerminalImage.init(allocator, &runtime, std.testing.io, "image.png", decoded);
    decoded = undefined;
    defer image.deinit();

    try image.ensurePlacement(4, 2);
    try image.ensurePlacement(4, 2);
    try image.ensurePlacement(8, 4);

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try runtime.flush(&output.writer);
    const text = output.written();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "a=t,f=100"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "a=p,U=1,i="));
    try std.testing.expect(std.mem.indexOf(u8, text, "c=4,r=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "c=8,r=4") != null);

    image.invalidate();
    try image.ensurePlacement(8, 4);
    output.clearRetainingCapacity();
    try runtime.flush(&output.writer);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output.written(), "a=t,f=100"));
}

test "terminalImage: sizes are capped at the diacritic table" {
    const allocator = std.testing.allocator;
    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);

    var decoded = mediaImage.Decoded{
        .width = 1,
        .height = 1,
        .payload = .{ .png = try allocator.dupe(u8, "x") },
    };
    const image = try TerminalImage.init(allocator, &runtime, std.testing.io, "image.png", decoded);
    decoded = undefined;
    defer image.deinit();
    try image.ensurePlacement(1000, 1000);
    try std.testing.expectEqual(ui.image.max_grid_index + 1, image.entry.placed_cols);
    try std.testing.expectEqual(ui.image.max_grid_index + 1, image.entry.placed_rows);
}
