//! Image decoding, kitty graphics transmission and Unicode placeholder
//! rendering on a Surface.

const std = @import("std");
const ui = @import("ui");
const harness = @import("../harness.zig");
const fixtures = @import("../fixtures.zig");

/// Builds a deterministic uncompressed 24-bit Windows BMP in memory.
fn makeSyntheticBmp(allocator: std.mem.Allocator, width: u32, height: u32) ![]u8 {
    const row_size = std.mem.alignForward(usize, @as(usize, width) * 3, 4);
    const pixel_bytes = row_size * height;
    const total = 54 + pixel_bytes;
    const buf = try allocator.alloc(u8, total);
    @memset(buf, 0);

    // BITMAPFILEHEADER
    buf[0] = 'B';
    buf[1] = 'M';
    std.mem.writeInt(u32, buf[2..6], @intCast(total), .little);
    std.mem.writeInt(u32, buf[10..14], 54, .little);
    // BITMAPINFOHEADER
    std.mem.writeInt(u32, buf[14..18], 40, .little);
    std.mem.writeInt(i32, buf[18..22], @intCast(width), .little);
    std.mem.writeInt(i32, buf[22..26], @intCast(height), .little);
    std.mem.writeInt(u16, buf[26..28], 1, .little);
    std.mem.writeInt(u16, buf[28..30], 24, .little);
    std.mem.writeInt(u32, buf[34..38], @intCast(pixel_bytes), .little);

    for (0..height) |y| {
        const row_start = 54 + y * row_size;
        for (0..width) |x| {
            const p = row_start + x * 3;
            buf[p] = @intCast((x * 5 + y * 3) % 256);
            buf[p + 1] = @intCast((x * 2 + y * 7) % 256);
            buf[p + 2] = @intCast((x + y * 4) % 256);
        }
    }
    return buf;
}

const DecodeState = struct {
    allocator: std.mem.Allocator,
    bmp_bytes: []u8,
    runtime: ui.image.Runtime,

    fn init(allocator: std.mem.Allocator) !DecodeState {
        const bmp = try makeSyntheticBmp(allocator, 48, 32);
        errdefer allocator.free(bmp);
        var runtime = ui.image.Runtime.init(allocator);
        runtime.setProtocol(.unicode_placeholders);
        return .{ .allocator = allocator, .bmp_bytes = bmp, .runtime = runtime };
    }

    fn deinit(self: *DecodeState) void {
        self.runtime.deinit();
        self.allocator.free(self.bmp_bytes);
    }
};

fn decodeAndTransmitStep(state: *DecodeState, _: usize) !void {
    var decoded = try ui.image_decode.decode(state.allocator, state.bmp_bytes);
    defer decoded.deinit(state.allocator);

    const id = state.runtime.allocId();
    switch (decoded.payload) {
        .png => |bytes| try state.runtime.transmitPng(id, bytes),
        .rgba => |bytes| try state.runtime.transmitRgba(id, decoded.width, decoded.height, bytes),
    }
    try state.runtime.placeVirtual(id, 1, 48, 16);
    if (!state.runtime.hasPending()) return error.EmptyTransmission;
    state.runtime.pending.clearRetainingCapacity();
}

const PaintState = struct {
    allocator: std.mem.Allocator,
    surface: *ui.Surface,
    img_node: *ui.Node,
    writer: std.Io.Writer.Allocating,

    fn init(allocator: std.mem.Allocator) !PaintState {
        const surface = try allocator.create(ui.Surface);
        errdefer allocator.destroy(surface);
        surface.* = try ui.Surface.init(allocator, .{ .cols = 100, .rows = 30 });
        errdefer surface.deinit();

        const doc = surface.document();
        const root = try fixtures.fullScreenRoot(doc);
        const img = try doc.createElement(.img);
        try img.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 4 },
            .top = .{ .cells = 2 },
            .background = .{ .r = 24, .g = 26, .b = 34 },
        });
        try img.setImage(.{ .image_id = 42, .width = 60, .height = 20 });
        _ = try root.appendChild(img);

        return .{
            .allocator = allocator,
            .surface = surface,
            .img_node = img,
            .writer = std.Io.Writer.Allocating.init(allocator),
        };
    }

    fn deinit(self: *PaintState) void {
        self.writer.deinit();
        self.surface.deinit();
        self.allocator.destroy(self.surface);
    }
};

fn paintPlaceholdersStep(state: *PaintState, index: usize) !void {
    // Alternate image id so every other step renders a full placeholder update
    // and the opposite step verifies unchanged diffing after painting.
    if (index % 2 == 0) {
        const id: u32 = @intCast(43 + (index / 2) % 8);
        try state.img_node.setImage(.{ .image_id = id, .width = 60, .height = 20 });
    }
    state.writer.clearRetainingCapacity();
    try state.surface.render(&state.writer.writer, .{});
    if (index % 2 == 0 and state.writer.written().len == 0) return error.EmptyRender;
}

pub const scenario = harness.Scenario{
    .name = "image",
    .description = "Image BMP decode + kitty transmission and 60x20 placeholder rendering",
    .run = run,
};

fn run(ctx: *harness.Context) !void {
    var decode_state = try DecodeState.init(ctx.allocator);
    defer decode_state.deinit();
    try ctx.measure("image: decode bmp and transmit kitty", &decode_state, decodeAndTransmitStep);

    var paint_state = try PaintState.init(ctx.allocator);
    defer paint_state.deinit();
    try paint_state.surface.render(&paint_state.writer.writer, .{});
    try ctx.measure("image: paint placeholders and render", &paint_state, paintPlaceholdersStep);
}
