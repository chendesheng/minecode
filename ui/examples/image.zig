//! Terminal images as a replaced `img` element.
//!
//! The block image is the Swift walkthrough `createNewProject.gif` loaded
//! directly as `<img src="<url>">`: `Node.setSrc(url, io)` stores the `src`
//! attribute and runs the fetch and animated GIF decode as a `ui.WorkerIo`
//! fiber while the element paints its `alt` text, then the terminal substitutes
//! the picture. The GIF's first frame renders as soon as it downloads while
//! the remaining frames decode and upload incrementally. Terminals that
//! support kitty animation play all GIF frames through `a=f`/`a=a`; terminals
//! without animation keep the first frame, and terminals without kitty
//! graphics show the alt text for every image. One
//! `img` is inline in a text line to show the atomic inline baseline, and one
//! has no image data so it paints its `alt` text — the browser's broken-image
//! fallback. The inline image uses the explicit `Node.setImage` path with
//! generated pixels.
//!
//! Run with `cd ui && zig build example-image [-Durl=<https://...>]`. The
//! default URL is
//! `https://github.com/swiftlang/vscode-swift/raw/HEAD/assets/walkthrough/images/createNewProject.gif`;
//! a failing download keeps the alt text so the rest of the demo still works
//! offline. The executable also accepts `--url <url>` when run directly.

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

const default_url = "https://github.com/swiftlang/vscode-swift/raw/HEAD/assets/walkthrough/images/createNewProject.gif";
const demo_width: usize = 64;
const demo_height: usize = 32;
const inline_cols: usize = 6;
/// The downloaded GIF fills an 18x6 grid: 144x96 terminal pixels with the
/// default 8x16 cell size, close to the Swift GIF's 960x635 aspect ratio.
const web_cols: usize = 18;
const web_rows: usize = 6;

const Scene = struct {
    allocator: std.mem.Allocator,
    runtime: ui.image.Runtime,
    pixels: []u8,
    url: []u8,
    inline_image_id: u32 = 0,
    demo_placement_id: u32 = 0,
    /// Host Io supplied through `Example.provide_io`; the runner passes its
    /// window-owned Io, the gallery its blocking Io.
    io: ?std.Io = null,
};

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const requested_url = try parseUrl(allocator, init.minimal.args);
    defer if (requested_url) |url| allocator.free(url);
    var example = try imageExampleWithUrl(allocator, requested_url orelse default_url);
    example.placeholder_hint = common.terminalPlaceholderHint(init.environ_map);
    defer if (example.deinit) |deinit| deinit(example.context);
    try common.runStatic(allocator, init.io, example);
}

pub fn imageExample(allocator: std.mem.Allocator) !common.Example {
    return imageExampleWithUrl(allocator, default_url);
}

pub fn imageExampleWithUrl(allocator: std.mem.Allocator, url: []const u8) !common.Example {
    const scene = try allocator.create(Scene);
    errdefer allocator.destroy(scene);
    const owned_url = try allocator.dupe(u8, url);
    errdefer allocator.free(owned_url);
    const pixels = try allocator.alloc(u8, demo_width * demo_height * 4);
    errdefer allocator.free(pixels);
    fillPixels(pixels, demo_width, demo_height);

    scene.* = .{
        .allocator = allocator,
        .runtime = ui.image.Runtime.init(allocator),
        .pixels = pixels,
        .url = owned_url,
    };
    // Reserve ids from the runtime allocator so the explicit inline image
    // cannot collide with the document store's downloaded image id.
    scene.inline_image_id = scene.runtime.allocId();
    scene.demo_placement_id = scene.runtime.allocId();
    return .{
        .title = "image",
        .context = scene,
        .build = build,
        .deinit = sceneDeinit,
        .shutdown = sceneShutdown,
        .images = &scene.runtime,
        .provide_io = provideIo,
    };
}

fn parseUrl(allocator: std.mem.Allocator, args: std.process.Args) !?[]u8 {
    var iterator = try std.process.Args.Iterator.initAllocator(args, allocator);
    defer iterator.deinit();
    while (iterator.next()) |arg| {
        if (std.mem.eql(u8, arg, "--url")) {
            const value = iterator.next() orelse return error.MissingUrlValue;
            return try allocator.dupe(u8, value);
        }
        if (std.mem.startsWith(u8, arg, "--url=")) {
            return try allocator.dupe(u8, arg["--url=".len..]);
        }
    }
    return null;
}

fn provideIo(context: ?*anyopaque, io: std.Io) void {
    const scene: *Scene = @ptrCast(@alignCast(context orelse return));
    scene.io = io;
}

fn sceneDeinit(context: ?*anyopaque) void {
    const scene: *Scene = @ptrCast(@alignCast(context orelse return));
    const allocator = scene.allocator;
    scene.runtime.deinit();
    allocator.free(scene.pixels);
    allocator.free(scene.url);
    allocator.destroy(scene);
}

/// Queued while the host still owns the output stream; the runner flushes it
/// before leaving the alternate screen. The downloaded image's terminal data is
/// owned by the document's image store.
fn sceneShutdown(context: ?*anyopaque) void {
    const scene: *Scene = @ptrCast(@alignCast(context orelse return));
    if (scene.inline_image_id != 0) scene.runtime.deleteImage(scene.inline_image_id) catch {};
}

/// The number of cell rows the intrinsic 64x32 demo image needs at `cols`
/// columns, using the terminal's cell pixel size and keeping the ratio.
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
    const kitty_enabled = scene.runtime.enabled();
    const enabled = doc.supportsImages();
    const inline_rows = imageRows(scene, inline_cols);

    if (kitty_enabled) {
        // The inline image is host-provided content (`setImage`), so the scene
        // transmits and places it itself.
        try scene.runtime.transmitRgba(scene.inline_image_id, demo_width, demo_height, scene.pixels);
        try scene.runtime.removePlacement(scene.inline_image_id, scene.demo_placement_id);
        try scene.runtime.placeVirtual(scene.inline_image_id, scene.demo_placement_id, inline_cols, inline_rows);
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
    _ = try common.addLabel(doc, root, "replaced img element · downloaded by the ui image store", .{
        .position = .absolute,
        .left = .{ .cells = 8 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = @floatFromInt(@max(size.width -| 10, 1)) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    }, .{ .color = dim });

    // Block image inside a bordered frame: the `<img src="<url>">` is loaded
    // directly by `setSrc`, and the explicit grid keeps the layout stable while
    // the download runs and the alt text paints in the meantime. Animated GIF
    // frames play through the terminal's kitty animation commands.
    const frame_top: usize = 3;
    const frame = try common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = @floatFromInt(frame_top) },
        .width = .{ .cells = @floatFromInt(web_cols) },
        .height = .{ .cells = @floatFromInt(web_rows) },
        .border = ui.EdgeDecl.all(1),
        .border_color = frame_color,
        .background = panel,
        .overflow = .hidden,
    });
    const picture = try doc.createElement(.img);
    try picture.setAttribute("alt", "internet image (loading or unavailable)");
    try picture.setStyle(.{
        .position = .absolute,
        // CSS blockifies an absolutely positioned element. The explicit size
        // matches the frame's content box.
        .display = .block,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(web_cols) },
        .height = .{ .cells = @floatFromInt(web_rows) },
    });
    if (enabled) {
        if (scene.io) |io| picture.setSrc(scene.url, io) catch {};
    }
    _ = try frame.appendChild(picture);

    const store = doc.images;
    const state = store.statusForSrc(scene.url);
    const caption = if (!enabled)
        try std.fmt.allocPrint(scene.allocator, "{s} · no kitty graphics, alt text shown", .{scene.url})
    else if (store.entryForSrc(scene.url)) |loaded|
        if (loaded.animation) |animation|
            try std.fmt.allocPrint(scene.allocator, "animated GIF · {d}x{d} px · {d} frames · {s}", .{
                loaded.width_px,
                loaded.height_px,
                animation.frame_count,
                scene.url,
            })
        else
            try std.fmt.allocPrint(scene.allocator, "{s} · downloaded {d}x{d} px by <img src>", .{
                scene.url,
                loaded.width_px,
                loaded.height_px,
            })
    else if (state == .failed)
        try std.fmt.allocPrint(scene.allocator, "{s} · download failed, alt text shown", .{scene.url})
    else
        try std.fmt.allocPrint(scene.allocator, "downloading {s} ...", .{scene.url});
    defer scene.allocator.free(caption);
    _ = try common.addLabel(doc, root, caption, .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = @floatFromInt(frame_top + web_rows + 2) },
        .width = .{ .cells = @floatFromInt(@max(size.width -| 4, 1)) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    }, .{ .color = dim });

    // Inline image: an atomic item in the inline flow, so the line grows to the
    // image's rows and the surrounding text sits on its baseline row.
    const is_gui = doc.viewport.mode == .gui;
    const inline_top = frame_top + web_rows + 4;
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
        if (is_gui) {
            try inline_image.setStyle(.{
                .width = .{ .px = 64 },
                .height = .{ .px = 32 },
            });
            if (enabled) {
                try inline_image.setDataUrlSrc(inline_demo_svg);
            }
        } else {
            try inline_image.setStyle(.{
                .width = .{ .cells = @floatFromInt(inline_cols) },
                .height = .{ .cells = @floatFromInt(inline_rows) },
            });
            if (kitty_enabled) {
                try inline_image.setImage(.{
                    .image_id = scene.inline_image_id,
                    .width = inline_cols,
                    .height = inline_rows,
                });
            }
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
        try missing.setStyle(.{ .color = alt_color });
        _ = try fallback.appendChild(missing);
        _ = try common.addText(doc, fallback, " (no image data, so the alt text paints)", .{ .color = dim });
    }

    const status = if (is_gui and enabled)
        "GPU images: enabled · animated GIF via <img src>"
    else if (enabled)
        "kitty graphics: enabled · animated GIF via <img src> · q quits"
    else
        "kitty graphics: unavailable · every img shows its alt text · q quits";
    _ = try common.addLabel(doc, root, status, .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = @floatFromInt(size.height -| 2) },
        .width = .{ .cells = @floatFromInt(@max(size.width -| 4, 1)) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    }, .{ .color = accent });
}

/// 64x32 SVG counterpart of `fillPixels` for the GUI backend (diagonal
/// gradient with a light frame and diagonal stripe).
const inline_demo_svg =
    "data:image/svg+xml," ++
    "<svg xmlns='http://www.w3.org/2000/svg' width='64' height='32' viewBox='0 0 64 32'>" ++
    "<defs><linearGradient id='g' x1='0' y1='0' x2='1' y2='1'>" ++
    "<stop offset='0%' stop-color='rgb(30,210,200)'/>" ++
    "<stop offset='100%' stop-color='rgb(210,60,80)'/>" ++
    "</linearGradient></defs>" ++
    "<rect width='64' height='32' fill='url(%23g)'/>" ++
    "<line x1='0' y1='0' x2='32' y2='32' stroke='white' stroke-width='2'/>" ++
    "<rect x='1' y='1' width='62' height='30' fill='none' stroke='rgb(235,235,245)' stroke-width='2'/>" ++
    "</svg>";

/// A 64x32 RGBA demo image for the explicit inline `setImage` path: a diagonal
/// gradient with a light frame, so scaling and orientation are easy to see.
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
