//! Terminal images as a replaced `img` element.
//!
//! The scene generates a 64x32 RGBA image in memory and publishes it with
//! `Node.setImage` (the explicit host-payload path): the ui painter writes
//! kitty Unicode-placeholder cells, whose foreground carries the image id, and
//! the terminal substitutes the picture. The Markdown preview uses the browser
//! path instead: `Node.setSrc(uri, io)` resolves, loads and decodes the source
//! in the ui image store. One `img` is placed as a block, one is inline in a text line (to
//! show the atomic inline baseline), and one has no image data so it paints
//! its `alt` text — the browser's broken-image fallback. Terminals without
//! kitty graphics support show the alt text for all three.
//!
//! Run with `cd ui && zig build example-image`.

const std = @import("std");
const ui = @import("ui");
const common = @import("common.zig");

const background = common.rgb(16, 16, 22);
const panel = common.rgb(24, 26, 34);
const frame_color = common.rgb(70, 70, 100);
const foreground = common.rgb(230, 230, 240);
const dim = common.rgb(140, 140, 160);
const accent = common.rgb(120, 200, 255);
const alt_color = common.rgb(230, 200, 120);

const demo_width: usize = 64;
const demo_height: usize = 32;
/// Two image ids so the block and inline placements of the same pixels do not
/// share a placeholder grid; each is transmitted once per build.
const block_image_id: u32 = 1;
const inline_image_id: u32 = 2;
const demo_placement_id: u32 = 1;
const max_block_cols: usize = 32;
const inline_cols: usize = 6;

const Scene = struct {
    allocator: std.mem.Allocator,
    runtime: ui.image.Runtime,
    pixels: []u8,
};

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var example = try imageExample(allocator);
    example.placeholder_hint = common.terminalPlaceholderHint(init.environ_map);
    defer if (example.deinit) |deinit| deinit(example.context);
    try common.runStatic(allocator, init.io, example);
}

pub fn imageExample(allocator: std.mem.Allocator) !common.Example {
    const scene = try allocator.create(Scene);
    errdefer allocator.destroy(scene);
    const pixels = try allocator.alloc(u8, demo_width * demo_height * 4);
    errdefer allocator.free(pixels);
    fillPixels(pixels, demo_width, demo_height);

    scene.* = .{
        .allocator = allocator,
        .runtime = ui.image.Runtime.init(allocator),
        .pixels = pixels,
    };
    return .{
        .title = "image",
        .context = scene,
        .build = build,
        .deinit = sceneDeinit,
        .shutdown = sceneShutdown,
        .images = &scene.runtime,
    };
}

fn sceneDeinit(context: ?*anyopaque) void {
    const scene: *Scene = @ptrCast(@alignCast(context orelse return));
    const allocator = scene.allocator;
    scene.runtime.deinit();
    allocator.free(scene.pixels);
    allocator.destroy(scene);
}

/// Queued while the host still owns the output stream; the runner flushes it
/// before leaving the alternate screen.
fn sceneShutdown(context: ?*anyopaque) void {
    const scene: *Scene = @ptrCast(@alignCast(context orelse return));
    scene.runtime.deleteImage(block_image_id) catch {};
    scene.runtime.deleteImage(inline_image_id) catch {};
}

/// The number of cell rows the intrinsic 64x32 image needs at `cols` columns,
/// using the terminal's cell pixel size and keeping the intrinsic ratio.
fn imageRows(scene: *const Scene, cols: usize) usize {
    const cell_width = @max(scene.runtime.cell_width_px, 1);
    const cell_height = @max(scene.runtime.cell_height_px, 1);
    const placed_width_px: f64 = @floatFromInt(cols * cell_width);
    const scale = placed_width_px / @as(f64, @floatFromInt(demo_width));
    const placed_height_px = scale * @as(f64, @floatFromInt(demo_height));
    const rows = placed_height_px / @as(f64, @floatFromInt(cell_height));
    return @max(1, @as(usize, @intFromFloat(@ceil(rows))));
}

fn build(
    context: ?*anyopaque,
    doc: *ui.Document,
    parent: *ui.Node,
    size: common.Size,
) !void {
    const scene: *Scene = @ptrCast(@alignCast(context orelse return));
    const enabled = scene.runtime.enabled();
    const block_cols = @max(@min(size.width -| 5, max_block_cols), 1);
    const block_rows = imageRows(scene, block_cols);
    const inline_rows = imageRows(scene, inline_cols);

    if (enabled) {
        // A real host transmits once and reuses the id; the scene is rebuilt
        // on resize and after the capability probe, so retransmitting keeps
        // the demo correct without caching state between builds.
        try scene.runtime.transmitRgba(block_image_id, demo_width, demo_height, scene.pixels);
        // A rebuild after a resize can change the grid; replace the previous
        // placement instead of stacking a second one.
        try scene.runtime.removePlacement(block_image_id, demo_placement_id);
        try scene.runtime.placeVirtual(block_image_id, demo_placement_id, block_cols, block_rows);
        try scene.runtime.transmitRgba(inline_image_id, demo_width, demo_height, scene.pixels);
        try scene.runtime.removePlacement(inline_image_id, demo_placement_id);
        try scene.runtime.placeVirtual(inline_image_id, demo_placement_id, inline_cols, inline_rows);
    }

    const root = try common.addBox(doc, parent, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = background,
    });

    _ = try common.addLabel(doc, root, "image", .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 5 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    }, .{ .color = foreground, .bold = true });
    _ = try common.addLabel(doc, root, "replaced img element · kitty Unicode placeholders", .{
        .position = .absolute,
        .left = .{ .cells = 8 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = @floatFromInt(@max(size.width -| 10, 1)) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    }, .{ .color = dim });

    // Block image inside a bordered frame. The frame keeps the layout visible
    // on terminals without image support, where the element paints its alt
    // text instead.
    const frame_top: usize = 3;
    const frame = try common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = @floatFromInt(frame_top) },
        // `width`/`height` size the content box; the border adds one cell on
        // each side around the image.
        .width = .{ .cells = @floatFromInt(block_cols) },
        .height = .{ .cells = @floatFromInt(block_rows) },
        .border = ui.EdgeDecl.all(1),
        .border_color = frame_color,
        .background = panel,
        .overflow = .hidden,
    });
    const picture = try doc.createElement(.img);
    try picture.setAttribute("src", "demo-gradient.png");
    try picture.setAttribute("alt", "demo image (no kitty graphics)");
    picture.setStyle(.{
        .position = .absolute,
        // CSS blockifies an absolutely positioned element. Offsets 0 anchor
        // the replaced box to the frame's padding box, filling its content
        // area inside the border.
        .display = .block,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(block_cols) },
        .height = .{ .cells = @floatFromInt(block_rows) },
    });
    if (enabled) {
        picture.setImage(.{
            .image_id = block_image_id,
            .width = block_cols,
            .height = block_rows,
        });
    }
    _ = try frame.appendChild(picture);

    const cell = common.CellPixels{
        .width_px = scene.runtime.cell_width_px,
        .height_px = scene.runtime.cell_height_px,
    };
    const caption = try std.fmt.allocPrint(
        scene.allocator,
        "intrinsic {d}x{d} px -> {d}x{d} cells (cell {d}x{d} px)",
        .{ demo_width, demo_height, block_cols, block_rows, cell.width_px, cell.height_px },
    );
    defer scene.allocator.free(caption);
    _ = try common.addLabel(doc, root, caption, .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = @floatFromInt(frame_top + block_rows + 2) },
        .width = .{ .cells = @floatFromInt(@max(size.width -| 4, 1)) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    }, .{ .color = dim });

    // Inline image: an atomic item in the inline flow, so the line grows to the
    // image's rows and the surrounding text sits on its baseline row.
    const inline_top = frame_top + block_rows + 4;
    if (inline_top + inline_rows + 1 < size.height) {
        const inline_line = try common.addBox(doc, root, .{
            .position = .absolute,
            .left = .{ .cells = 2 },
            .top = .{ .cells = @floatFromInt(inline_top) },
            .width = .{ .cells = @floatFromInt(@max(size.width -| 4, 1)) },
            .white_space = .pre,
            .overflow = .hidden,
        });
        _ = try common.addText(doc, inline_line, "inline: text before ", .{ .color = foreground });
        const inline_image = try doc.createElement(.img);
        try inline_image.setAttribute("alt", "inline image");
        inline_image.setStyle(.{
            .width = .{ .cells = @floatFromInt(inline_cols) },
            .height = .{ .cells = @floatFromInt(inline_rows) },
        });
        if (enabled) {
            inline_image.setImage(.{
                .image_id = inline_image_id,
                .width = inline_cols,
                .height = inline_rows,
            });
        }
        _ = try inline_line.appendChild(inline_image);
        _ = try common.addText(doc, inline_line, " after the image", .{ .color = foreground });
    }

    // Alt fallback: an img element with no usable image paints its alt text in
    // place, like a browser's broken image.
    const fallback_top = inline_top + inline_rows + 2;
    if (fallback_top < size.height) {
        const fallback = try common.addBox(doc, root, .{
            .position = .absolute,
            .left = .{ .cells = 2 },
            .top = .{ .cells = @floatFromInt(fallback_top) },
            .width = .{ .cells = @floatFromInt(@max(size.width -| 4, 1)) },
            .white_space = .pre,
            .overflow = .hidden,
        });
        _ = try common.addText(doc, fallback, "alt fallback: ", .{ .color = dim });
        const missing = try doc.createElement(.img);
        try missing.setAttribute("alt", "logo.png");
        missing.setStyle(.{ .color = alt_color });
        _ = try fallback.appendChild(missing);
        _ = try common.addText(doc, fallback, " (no image data, so the alt text paints)", .{ .color = dim });
    }

    const status = if (enabled)
        "kitty graphics: enabled · placeholders carry the image id in the foreground · q quits"
    else
        "kitty graphics: unavailable · every img shows its alt text · q quits";
    const status_top = size.height -| 2;
    _ = try common.addLabel(doc, root, status, .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = @floatFromInt(status_top) },
        .width = .{ .cells = @floatFromInt(@max(size.width -| 4, 1)) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    }, .{ .color = accent });
}

/// A 64x32 RGBA demo image: a diagonal gradient with a light frame and a
/// highlight along the diagonal, so scaling, orientation and the placement grid
/// are easy to see in the terminal.
fn fillPixels(pixels: []u8, width: usize, height: usize) void {
    std.debug.assert(pixels.len == width * height * 4);
    var y: usize = 0;
    while (y < height) : (y += 1) {
        var x: usize = 0;
        while (x < width) : (x += 1) {
            const u = @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(width - 1));
            const v = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(height - 1));
            var r: u8 = @intFromFloat(30.0 + 180.0 * u);
            var g: u8 = @intFromFloat(60.0 + 150.0 * (1.0 - v));
            var b: u8 = @intFromFloat(200.0 - 120.0 * u * v);
            if (x < 2 or y < 2 or x + 2 >= width or y + 2 >= height) {
                r = 235;
                g = 235;
                b = 245;
            } else if (x == y or x == y + 1) {
                r = 255;
                g = 255;
                b = 255;
            }
            const index = (y * width + x) * 4;
            pixels[index] = r;
            pixels[index + 1] = g;
            pixels[index + 2] = b;
            pixels[index + 3] = 255;
        }
    }
}
