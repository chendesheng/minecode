// Image loader tests: the DOM `img` source path, decoding, terminal upload and alt fallback.

const std = @import("std");
const ui = @import("ui");
const c = @import("magickwand");
const dom = ui.dom;
const cell = ui.cell;
const Surface = ui.Window;
const WorkerIo = ui.WorkerIo;
const placeholder_codepoint = ui.image.placeholder_codepoint;

/// A 16x32 RGBA PNG: two cells by two cells with the default 8x16 cell size,
/// generated once and embedded so the tests need no image files on disk.
const test_png = [_]u8{
    137, 80,  78,  71,  13,  10,  26,  10,  0,   0,   0,   13,  73,  72,  68,  82,
    0,   0,   0,   16,  0,   0,   0,   32,  8,   6,   0,   0,   0,   27,  137, 248,
    204, 0,   0,   2,   61,  73,  68,  65,  84,  120, 156, 21,  204, 17,  160, 32,
    38,  0,   0,   208, 143, 135, 135, 195, 240, 48,  60,  12,  135, 225, 97,  120,
    24,  30,  134, 195, 112, 24,  14,  195, 195, 112, 24,  30,  134, 195, 112, 182,
    189, 224, 233, 251, 248, 248, 104, 255, 125, 38,  16,  73,  100, 10,  149, 70,
    103, 48,  89,  108, 14,  151, 143, 143, 79,  2,   2,   145, 68,  166, 80,  105,
    116, 6,   147, 197, 230, 112, 63,  189, 224, 179, 128, 64,  36,  145, 41,  84,
    26,  157, 193, 100, 177, 57,  220, 207, 47,  248, 77,  64,  32,  146, 200, 20,
    42,  141, 206, 96,  178, 216, 28,  238, 111, 47,  8,   2,   2,   145, 68,  166,
    80,  105, 116, 6,   147, 197, 230, 112, 195, 11,  190, 8,   8,   68,  18,  153,
    66,  165, 209, 25,  76,  22,  155, 195, 253, 242, 130, 40,  32,  16,  73,  100,
    10,  149, 70,  103, 48,  89,  108, 14,  55,  190, 224, 171, 128, 64,  36,  145,
    41,  84,  26,  157, 193, 100, 177, 57,  220, 175, 47,  72,  2,   2,   145, 68,
    166, 80,  105, 116, 6,   147, 197, 230, 112, 211, 11,  126, 23,  16,  136, 36,
    50,  133, 74,  163, 51,  152, 44,  54,  135, 251, 251, 11,  178, 128, 64,  36,
    145, 41,  84,  26,  157, 193, 100, 177, 57,  220, 252, 130, 111, 2,   2,   145,
    68,  166, 80,  105, 116, 6,   147, 197, 230, 112, 191, 189, 160, 8,   8,   68,
    18,  153, 66,  165, 209, 25,  76,  22,  155, 195, 45,  47,  248, 46,  32,  16,
    73,  100, 10,  149, 70,  103, 48,  89,  108, 14,  247, 251, 11,  170, 128, 64,
    36,  145, 41,  84,  26,  157, 193, 100, 177, 57,  220, 250, 130, 31,  2,   2,
    145, 68,  166, 80,  105, 116, 6,   147, 197, 230, 112, 127, 188, 160, 9,   8,
    68,  18,  153, 66,  165, 209, 25,  76,  22,  155, 195, 109, 47,  248, 67,  64,
    32,  146, 200, 20,  42,  141, 206, 96,  178, 216, 28,  238, 31,  47,  232, 2,
    2,   145, 68,  166, 80,  105, 116, 6,   147, 197, 230, 112, 251, 11,  254, 20,
    16,  136, 36,  50,  133, 74,  163, 51,  152, 44,  54,  135, 251, 231, 11,  134,
    128, 64,  36,  145, 41,  84,  26,  157, 193, 100, 177, 57,  220, 241, 130, 191,
    4,   4,   34,  137, 76,  161, 210, 232, 12,  38,  139, 205, 225, 254, 245, 130,
    41,  32,  16,  73,  100, 10,  149, 70,  103, 48,  89,  108, 14,  119, 190, 224,
    167, 128, 64,  36,  145, 41,  84,  26,  157, 193, 100, 177, 57,  220, 159, 47,
    88,  2,   2,   145, 68,  166, 80,  105, 116, 6,   147, 197, 230, 112, 215, 11,
    254, 22,  16,  136, 36,  50,  133, 74,  163, 51,  152, 44,  54,  135, 251, 247,
    11,  182, 128, 64,  36,  145, 41,  84,  26,  157, 193, 100, 177, 57,  220, 253,
    130, 95,  2,   2,   145, 68,  166, 80,  105, 116, 6,   147, 197, 230, 112, 127,
    189, 224, 8,   8,   68,  18,  153, 66,  165, 209, 25,  76,  22,  155, 195, 61,
    47,  248, 71,  64,  32,  146, 200, 20,  42,  141, 206, 96,  178, 216, 28,  238,
    63,  47,  184, 2,   2,   145, 68,  166, 80,  105, 116, 6,   147, 197, 230, 112,
    239, 11,  254, 21,  16,  136, 36,  50,  133, 74,  163, 51,  152, 44,  54,  135,
    203, 255, 240, 160, 230, 61,  46,  80,  117, 95,  0,   0,   0,   0,   73,  69,
    78,  68,  174, 66,  96,  130,
};

const test_jpeg = @embedFile("testdata/photo.jpg").*;
const test_webp = @embedFile("testdata/transparent-border.webp").*;
const test_two_frame_gif = @embedFile("testdata/two-frame.gif").*;
const test_loop_gif = @embedFile("testdata/loop.gif").*;
const test_repeat_gif = @embedFile("testdata/repeat.gif").*;
const test_partial_gif = @embedFile("testdata/partial.gif").*;
const test_dispose_gif = @embedFile("testdata/dispose.gif").*;

const test_png_base64 = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAgCAYAAAAbifjMAAACPUlEQVR4nBXMEaAgJgAA0I+Hh8PwMDwMh+FheBgehsNwGA7Dw3AYHobDcLa94On7+Pho/30mEElkCpVGZzBZbA6Xj49PAgKRRKZQaXQGk8XmcD+94LOAQCSRKVQancFksTnczy/4TUAgksgUKo3OYLLYHO5vLwgCApFEplBpdAaTxeZwwwu+CAhEEplCpdEZTBabw/3ygiggEElkCpVGZzBZbA43vuCrgEAkkSlUGp3BZLE53K8vSAICkUSmUGl0BpPF5nDTC34XEIgkMoVKozOYLDaH+/sLsoBAJJEpVBqdwWSxOdz8gm8CApFEplBpdAaTxeZwv72gCAhEEplCpdEZTBabwy0v+C4gEElkCpVGZzBZbA73+wuqgEAkkSlUGp3BZLE53PqCHwICkUSmUGl0BpPF5nB/vKAJCEQSmUKl0RlMFpvDbS/4Q0AgksgUKo3OYLLYHO4fL+gCApFEplBpdAaTxeZw+wv+FBCIJDKFSqMzmCw2h/vnC4aAQCSRKVQancFksTnc8YK/BAQiiUyh0ugMJovN4f71gikgEElkCpVGZzBZbA53vuCngEAkkSlUGp3BZLE53J8vWAICkUSmUGl0BpPF5nDXC/4WEIgkMoVKozOYLDaH+/cLtoBAJJEpVBqdwWSxOdz9gl8CApFEplBpdAaTxeZwf73gCAhEEplCpdEZTBabwz0v+EdAIJLIFCqNzmCy2BzuPy+4AgKRRKZQaXQGk8XmcO8L/hUQiCQyhUqjM5gsNofL//Cg5j0uUHVfAAAAAElFTkSuQmCC";

fn writeTestPng(dir: std.Io.Dir, io: std.Io, path: []const u8) !void {
    var file = try dir.createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, &test_png);
}

fn writeTestJpeg(dir: std.Io.Dir, io: std.Io, path: []const u8) !void {
    var file = try dir.createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, &test_jpeg);
}

fn writeTestWebp(dir: std.Io.Dir, io: std.Io, path: []const u8) !void {
    var file = try dir.createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, &test_webp);
}

fn writeTestGif(dir: std.Io.Dir, io: std.Io, path: []const u8) !void {
    var file = try dir.createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, &test_loop_gif);
}

fn pngPixel(allocator: std.mem.Allocator, bytes: []const u8, x: usize, y: usize) ![4]u8 {
    _ = allocator;
    const wand = c.NewMagickWand() orelse return error.OutOfMemory;
    defer _ = c.DestroyMagickWand(wand);
    if (c.MagickReadImageBlob(wand, bytes.ptr, bytes.len) == c.MagickFalse) return error.ReadFailed;
    if (x >= @as(usize, @intCast(c.MagickGetImageWidth(wand))) or y >= @as(usize, @intCast(c.MagickGetImageHeight(wand)))) {
        return error.OutOfBounds;
    }
    var pixel: [4]u8 = undefined;
    if (c.MagickExportImagePixels(wand, @intCast(x), @intCast(y), 1, 1, "RGBA", c.CharPixel, &pixel) == c.MagickFalse) {
        return error.ExportFailed;
    }
    return pixel;
}

const AnimationFrameProbe = struct {
    count: usize = 0,

    fn notify(context: *anyopaque) void {
        const self: *AnimationFrameProbe = @ptrCast(@alignCast(context));
        self.count += 1;
    }
};

fn dirPath(dir: std.Io.Dir, io: std.Io, buffer: []u8) ![]const u8 {
    const length = try dir.realPath(io, buffer);
    return buffer[0..length];
}

test "image loader: fits images into the available cell grid" {
    const cells = ui.image.fitCells;
    try std.testing.expectEqual(ui.image.FittedCells{ .width = 2, .height = 2 }, cells(16, 32, 8, 16, 80));
    // Rounding 16px up to two columns must not stretch it into a second row.
    try std.testing.expectEqual(ui.image.FittedCells{ .width = 2, .height = 1 }, cells(16, 16, 9, 16, 80));
    try std.testing.expectEqual(ui.image.FittedCells{ .width = 4, .height = 1 }, cells(64, 32, 8, 16, 4));
    try std.testing.expectEqual(ui.image.FittedCells{ .width = 1, .height = 1 }, cells(1, 1, 8, 16, 80));
    try std.testing.expectEqual(ui.image.FittedCells{ .width = 297, .height = 297 }, cells(100_000, 100_000, 1, 1, 1000));
}

test "image loader: local file URLs resolve to native drive paths on Windows" {
    const store = try ui.ImageStore.init(std.testing.allocator, null, "");
    defer store.deinit();
    const expected = if (@import("builtin").os.tag == .windows) "D:\\extensions\\test icon.png" else "/D:/extensions/test icon.png";
    for ([_][]const u8{
        "file:///D:/extensions/test%20icon.png",
        "file://localhost/D%3A/extensions/test%20icon.png?size=16#logo",
    }) |url| {
        try std.testing.expectEqualStrings(expected, (try store.keyFor(url)).?);
    }
}

test "image loader: reads a file, uploads it and paints placeholders" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestPng(tmp.dir, io, "pic.png");
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try dirPath(tmp.dir, io, &path_buffer);

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);

    var surface = try Surface.init(allocator, .{
        .cols = 8,
        .rows = 4,
        .image_runtime = &runtime,
        .image_base_path = base,
    });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const img = try doc.createElement(.img);
    try img.setAttribute("alt", "logo");
    try img.setSrc("pic.png", io);
    _ = try root.appendChild(img);

    try surface.paintFrame();

    const entry = doc.images.entryForSrc("pic.png") orelse return error.TestExpectedImageEntry;
    try std.testing.expect(entry.uploaded);
    try std.testing.expect(entry.image_id != 0);
    const rect = img.boundingRect();
    try std.testing.expectEqual(@as(f64, 2), rect.floatW());
    try std.testing.expectEqual(@as(f64, 2), rect.floatH());
    const grid = surface.grid();
    try std.testing.expectEqual(@as(u32, placeholder_codepoint), grid.cluster[grid.index(0, 0)]);
    try std.testing.expectEqual(@as(u32, entry.image_id), grid.fg[grid.index(0, 0)] & 0xFFFFFF);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try runtime.flush(&out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "a=p,U=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "c=2,r=2") != null);

    // A pixel-metric change can occur without a viewport resize. The same
    // element must reflow and use a fresh placement for its retained source.
    const first_id = entry.image_id;
    runtime.setCellSize(8, 16);
    try std.testing.expectEqual(first_id, entry.image_id);
    runtime.setCellSize(16, 32);
    try std.testing.expect(!entry.uploaded);
    try surface.paintFrame();
    try std.testing.expectEqual(@as(f64, 1), img.boundingRect().floatW());
    try std.testing.expectEqual(@as(f64, 1), img.boundingRect().floatH());
    try std.testing.expect(entry.uploaded and entry.image_id != first_id);
    runtime.setProtocol(.none);
    try std.testing.expect(!entry.has_placement);
    try surface.paintFrame();
    try std.testing.expect(surface.grid().cluster[0] != placeholder_codepoint);
    runtime.setProtocol(.unicode_placeholders);
    try surface.paintFrame();
    try std.testing.expectEqual(@as(u32, placeholder_codepoint), surface.grid().cluster[0]);
}

test "image loader: data URLs decode without a base path" {
    const allocator = std.testing.allocator;
    const url = try std.fmt.allocPrint(allocator, "data:image/png;base64,{s}", .{test_png_base64});
    defer allocator.free(url);
    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);

    var surface = try Surface.init(allocator, .{
        .cols = 6,
        .rows = 3,
        .image_runtime = &runtime,
    });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);

    const img = try doc.createElement(.img);
    try img.setSrc(url, std.testing.io);
    _ = try root.appendChild(img);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try surface.render(&out.writer, .{});

    try std.testing.expect(doc.images.entryForSrc(url) != null);
    const grid = surface.grid();
    try std.testing.expectEqual(@as(u32, placeholder_codepoint), grid.cluster[grid.index(0, 0)]);
    try std.testing.expect(!runtime.hasPending());

    // Resizing the box requires a new placement without a new upload.
    try img.setStyle(.{ .height = .{ .cells = 1 } });
    try surface.render(&out.writer, .{});
    try std.testing.expect(!runtime.hasPending());
    try std.testing.expectEqual(@as(usize, 1), doc.images.entryForSrc(url).?.placed_rows);
}

test "image loader: a failed source paints the alt text" {
    const allocator = std.testing.allocator;
    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    var surface = try Surface.init(allocator, .{ .cols = 8, .rows = 2, .image_runtime = &runtime });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);

    const img = try doc.createElement(.img);
    try img.setAttribute("alt", "logo");
    try img.setSrc("missing.png", std.testing.io);
    _ = try root.appendChild(img);
    try surface.paintFrame();

    try std.testing.expect(doc.images.entryForSrc("missing.png") == null);
    const text = try surface.grid().rowText(allocator, 0);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "logo") != null);
}

test "image loader: unsupported schemes keep the alt text" {
    const allocator = std.testing.allocator;
    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    var surface = try Surface.init(allocator, .{ .cols = 8, .rows = 2, .image_runtime = &runtime });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);
    const img = try doc.createElement(.img);
    try img.setAttribute("alt", "nope");
    try img.setSrc("ftp://example.com/a.png", std.testing.io);
    _ = try root.appendChild(img);
    try surface.paintFrame();
    const text = try surface.grid().rowText(allocator, 0);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "nope") != null);
}

test "image loader: a window Io loads asynchronously and invalidates layout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestPng(tmp.dir, io, "pic.png");
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try dirPath(tmp.dir, io, &path_buffer);

    var runtime_io = try WorkerIo.init(allocator, io, .{});
    defer runtime_io.deinit();
    const worker_io = runtime_io.io();

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);

    var surface = try Surface.init(allocator, .{
        .cols = 8,
        .rows = 4,
        .image_runtime = &runtime,
        .image_base_path = base,
    });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);
    const img = try doc.createElement(.img);
    try img.setAttribute("alt", "logo");
    try img.setSrc("pic.png", worker_io);
    _ = try root.appendChild(img);

    // Until the fiber finishes, the element keeps its alt text.
    try std.testing.expectEqual(ui.ImageStatus.loading, doc.images.statusForSrc("pic.png"));
    try surface.paintFrame();
    try std.testing.expect(doc.images.entryForSrc("pic.png") == null);
    const before = try surface.grid().rowText(allocator, 0);
    defer allocator.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "logo") != null);

    var attempts: usize = 0;
    while (doc.images.entryForSrc("pic.png") == null and attempts < 5000) : (attempts += 1) {
        _ = runtime_io.dispatch();
        if (doc.images.entryForSrc("pic.png") == null) io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(doc.images.entryForSrc("pic.png") != null);

    try surface.paintFrame();
    const grid = surface.grid();
    try std.testing.expectEqual(@as(u32, placeholder_codepoint), grid.cluster[grid.index(0, 0)]);
    const rect = img.boundingRect();
    try std.testing.expectEqual(@as(f64, 2), rect.floatW());
    try std.testing.expectEqual(@as(f64, 2), rect.floatH());
}

test "image loader: a JPEG file is decoded by MagickWand and uploaded" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestJpeg(tmp.dir, io, "photo.jpg");
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try dirPath(tmp.dir, io, &path_buffer);

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);

    var surface = try Surface.init(allocator, .{
        .cols = 8,
        .rows = 4,
        .image_runtime = &runtime,
        .image_base_path = base,
    });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const img = try doc.createElement(.img);
    try img.setAttribute("alt", "photo");
    try img.setSrc("photo.jpg", io);
    _ = try root.appendChild(img);
    try surface.paintFrame();

    const entry = doc.images.entryForSrc("photo.jpg") orelse return error.TestExpectedImageEntry;
    try std.testing.expectEqual(@as(usize, 2), entry.width_px);
    try std.testing.expectEqual(@as(usize, 2), entry.height_px);
    try std.testing.expect(entry.uploaded);
    const rect = img.boundingRect();
    try std.testing.expectEqual(@as(f64, 1), rect.floatW());
    try std.testing.expectEqual(@as(f64, 1), rect.floatH());
    const grid = surface.grid();
    try std.testing.expectEqual(@as(u32, placeholder_codepoint), grid.cluster[grid.index(0, 0)]);
}

test "image loader: a WebP file is decoded with alpha and uploaded" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var decoded = try ui.image_decode.decode(allocator, &test_webp);
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), decoded.width);
    try std.testing.expectEqual(@as(usize, 4), decoded.height);
    try std.testing.expect(decoded.payload == .png);
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, try pngPixel(allocator, decoded.payload.bytes(), 0, 0));
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, try pngPixel(allocator, decoded.payload.bytes(), 1, 1));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestWebp(tmp.dir, io, "border.webp");
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try dirPath(tmp.dir, io, &path_buffer);

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    var surface = try Surface.init(allocator, .{
        .cols = 8,
        .rows = 4,
        .image_runtime = &runtime,
        .image_base_path = base,
    });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);
    const img = try doc.createElement(.img);
    try img.setAttribute("alt", "border");
    try img.setSrc("border.webp", io);
    _ = try root.appendChild(img);
    try surface.paintFrame();

    const entry = doc.images.entryForSrc("border.webp") orelse return error.TestExpectedImageEntry;
    try std.testing.expectEqual(@as(usize, 4), entry.width_px);
    try std.testing.expectEqual(@as(usize, 4), entry.height_px);
    try std.testing.expect(entry.uploaded);
    const grid = surface.grid();
    try std.testing.expectEqual(@as(u32, placeholder_codepoint), grid.cluster[grid.index(0, 0)]);
}

test "image loader: animated GIFs retain the compressed source and decode frames on demand" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    // The static decode API keeps only the first frame.
    var still = try ui.image_decode.decode(allocator, &test_loop_gif);
    defer still.deinit(allocator);
    try std.testing.expect(still.animation == null);
    try std.testing.expectEqual(@as(usize, 2), still.width);
    try std.testing.expectEqual(@as(usize, 2), still.height);
    try std.testing.expect(ui.image_decode.pngSize(still.payload.bytes()) != null);

    // The DOM <img> path can replay from the compressed source.
    var animated = try ui.image_decode.decodeAnimated(allocator, &test_loop_gif);
    defer animated.deinit(allocator);
    const animation = animated.animation orelse return error.TestExpectedAnimation;
    try std.testing.expectEqual(@as(usize, 2), animation.frame_count);
    try std.testing.expectEqual(@as(u32, 100), animation.root_delay_ms);
    try std.testing.expectEqualSlices(u8, &test_loop_gif, animation.source);
    var stream = try ui.image_decode.initStream(allocator, animation.source);
    defer stream.deinit();
    stream.skipRoot();
    const second = (try stream.nextFrame(allocator)).?;
    defer allocator.free(second.payload.png);
    try std.testing.expectEqual(@as(u32, 250), second.delay_ms);
    try std.testing.expectEqual(@as(u32, 0), animation.iterations);
    try std.testing.expect(ui.image_decode.pngSize(second.payload.bytes()) != null);
    try std.testing.expect(!std.mem.eql(u8, animated.payload.bytes(), second.payload.bytes()));

    // No loop extension plays once; zero GIF delays use the browser default.
    var once = try ui.image_decode.decodeAnimated(allocator, &test_two_frame_gif);
    defer once.deinit(allocator);
    const once_animation = once.animation orelse return error.TestExpectedAnimation;
    try std.testing.expectEqual(@as(usize, 2), once_animation.frame_count);
    try std.testing.expectEqual(@as(u32, 100), once_animation.root_delay_ms);
    var once_stream = try ui.image_decode.initStream(allocator, once_animation.source);
    defer once_stream.deinit();
    once_stream.skipRoot();
    const once_second = (try once_stream.nextFrame(allocator)).?;
    defer allocator.free(once_second.payload.png);
    try std.testing.expectEqual(@as(u32, 100), once_second.delay_ms);
    try std.testing.expectEqual(@as(u32, 1), once_animation.iterations);

    // A GIF loop count of 2 means three total plays.
    var repeated = try ui.image_decode.decodeAnimated(allocator, &test_repeat_gif);
    defer repeated.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 3), repeated.animation.?.iterations);

    // Partial frames are coalesced into full-canvas frames.
    var partial = try ui.image_decode.decodeAnimated(allocator, &test_partial_gif);
    defer partial.deinit(allocator);
    const partial_animation = partial.animation orelse return error.TestExpectedAnimation;
    try std.testing.expectEqual(@as(usize, 3), partial_animation.frame_count);
    try std.testing.expectEqual(@as(usize, 3), partial.width);
    try std.testing.expectEqual(@as(usize, 2), partial.height);
    try std.testing.expectEqual(@as(u32, 100), partial_animation.root_delay_ms);
    try std.testing.expectEqual(ui.image_decode.Size{ .width = 3, .height = 2 }, ui.image_decode.pngSize(partial.payload.bytes()).?);
    var partial_stream = try ui.image_decode.initStream(allocator, partial_animation.source);
    defer partial_stream.deinit();
    partial_stream.skipRoot();
    for ([_]u32{ 200, 300 }) |gap| {
        const frame = (try partial_stream.nextFrame(allocator)).?;
        defer allocator.free(frame.payload.png);
        try std.testing.expectEqual(gap, frame.delay_ms);
        try std.testing.expectEqual(ui.image_decode.Size{ .width = 3, .height = 2 }, ui.image_decode.pngSize(frame.payload.bytes()).?);
    }
}

test "image loader: GIF stream bounds individual frames before native decoding" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    // A small logical screen must not allow an oversized image descriptor.
    var bytes = test_loop_gif;
    const descriptor = std.mem.lastIndexOfScalar(u8, &bytes, 0x2c).?;
    std.mem.writeInt(u16, bytes[descriptor + 5 ..][0..2], 16385, .little);
    if (ui.image_decode.initStream(std.testing.allocator, &bytes)) |value| {
        var stream = value;
        defer stream.deinit();
        return error.TestUnexpectedSuccess;
    } else |err| try std.testing.expectEqual(error.ImageTooLarge, err);
}

test "image loader: GIF stream composites transparency and disposal" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var stream = try ui.image_decode.initStream(allocator, &test_dispose_gif);
    defer stream.deinit();
    try std.testing.expectEqual(@as(usize, 4), stream.frame_count);
    try std.testing.expectEqual(@as(u32, 100), stream.root_delay_ms);

    const rgba = struct {
        fn red() [4]u8 {
            return .{ 255, 0, 0, 255 };
        }
        fn green() [4]u8 {
            return .{ 0, 255, 0, 255 };
        }
        fn blue() [4]u8 {
            return .{ 0, 0, 255, 255 };
        }
        fn clear() [4]u8 {
            return .{ 0, 0, 0, 0 };
        }
    };
    const expected = [_][8][4]u8{
        .{ rgba.red(), rgba.green(), rgba.red(), rgba.green(), rgba.blue(), rgba.red(), rgba.blue(), rgba.red() },
        .{ rgba.red(), rgba.blue(), rgba.red(), rgba.green(), rgba.blue(), rgba.red(), rgba.green(), rgba.red() },
        .{ rgba.red(), rgba.clear(), rgba.clear(), rgba.green(), rgba.blue(), rgba.clear(), rgba.clear(), rgba.green() },
        .{ rgba.blue(), rgba.clear(), rgba.clear(), rgba.green(), rgba.blue(), rgba.clear(), rgba.clear(), rgba.red() },
    };
    const delays = [_]u32{ 100, 200, 300, 400 };
    var index: usize = 0;
    while (try stream.nextFrame(allocator)) |frame| {
        var owned = frame;
        defer switch (owned.payload) {
            .png => |value| allocator.free(value),
            .rgba => |value| allocator.free(value),
        };
        try std.testing.expect(index < expected.len);
        try std.testing.expectEqual(delays[index], owned.delay_ms);
        const size = ui.image_decode.pngSize(owned.payload.bytes()) orelse return error.TestExpectedPng;
        try std.testing.expectEqual(@as(usize, 4), size.width);
        try std.testing.expectEqual(@as(usize, 2), size.height);
        for (expected[index], 0..) |wanted, pixel_index| {
            const x = pixel_index % 4;
            const y = pixel_index / 4;
            const actual = try pngPixel(allocator, owned.payload.bytes(), x, y);
            try std.testing.expectEqual(wanted[3], actual[3]);
            if (wanted[3] != 0) {
                try std.testing.expectEqual(wanted[0], actual[0]);
                try std.testing.expectEqual(wanted[1], actual[1]);
                try std.testing.expectEqual(wanted[2], actual[2]);
            }
        }
        index += 1;
    }
    try std.testing.expectEqual(expected.len, index);
}

test "image loader: GIF uploads include disposal clears and preserve identical frame gaps" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var stream = try ui.image_decode.initStream(allocator, &test_dispose_gif);
    defer stream.deinit();
    stream.skipRoot();
    const Rect = ui.image_decode.Frame.Rect;
    const second = (try stream.nextUpload(allocator)).?;
    defer allocator.free(second.payload.png);
    try std.testing.expectEqual(Rect{ .x = 1, .y = 0, .width = 2, .height = 2 }, second.patch.?);
    const third = (try stream.nextUpload(allocator)).?;
    defer allocator.free(third.payload.png);
    try std.testing.expectEqual(Rect{ .x = 1, .y = 0, .width = 3, .height = 2 }, third.patch.?);
    try std.testing.expectEqual(@as(u8, 0), (try pngPixel(allocator, third.payload.png, 0, 0))[3]);
    try std.testing.expectEqual([4]u8{ 0, 255, 0, 255 }, try pngPixel(allocator, third.payload.png, 2, 1));
    const fourth = (try stream.nextUpload(allocator)).?;
    defer allocator.free(fourth.payload.png);
    try std.testing.expect(fourth.patch == null);
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, try pngPixel(allocator, fourth.payload.png, 3, 1));

    // Repeat the first compressed scene with the second scene's delay.
    var same = test_loop_gif;
    const first = std.mem.indexOfScalar(u8, &same, 0x2c).?;
    const last = std.mem.lastIndexOfScalar(u8, &same, 0x2c).?;
    @memcpy(same[last .. same.len - 1], same[first..][0 .. same.len - last - 1]);
    var repeated = try ui.image_decode.initStream(allocator, &same);
    defer repeated.deinit();
    repeated.skipRoot();
    const frame = (try repeated.nextUpload(allocator)).?;
    defer allocator.free(frame.payload.png);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 1, .height = 1 }, frame.patch.?);
    try std.testing.expectEqual(@as(u32, 250), frame.delay_ms);
}

test "image loader: synchronous GIF loads only upload the root and restore it on reset" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestGif(tmp.dir, io, "loop.gif");
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try dirPath(tmp.dir, io, &path_buffer);

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);

    var surface = try Surface.init(allocator, .{
        .cols = 8,
        .rows = 4,
        .image_runtime = &runtime,
        .image_base_path = base,
    });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);

    const img = try doc.createElement(.img);
    try img.setAttribute("alt", "spinner");
    try img.setSrc("loop.gif", io);
    _ = try root.appendChild(img);
    try surface.paintFrame();

    const entry = doc.images.entryForSrc("loop.gif") orelse return error.TestExpectedImageEntry;
    const animation = entry.animation orelse return error.TestExpectedAnimation;
    try std.testing.expectEqual(@as(usize, 2), animation.frame_count);
    try std.testing.expectEqual(@as(u32, 100), animation.root_delay_ms);
    try std.testing.expectEqual(@as(u32, 0), animation.iterations);
    try std.testing.expect(entry.uploaded);
    try std.testing.expect(entry.image_id != 0);
    const rect = img.boundingRect();
    try std.testing.expectEqual(@as(f64, 1), rect.floatW());
    try std.testing.expectEqual(@as(f64, 1), rect.floatH());
    const grid = surface.grid();
    try std.testing.expectEqual(@as(u32, placeholder_codepoint), grid.cluster[grid.index(0, 0)]);
    try std.testing.expectEqual(@as(u32, entry.image_id), grid.fg[grid.index(0, 0)] & 0xFFFFFF);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try runtime.flush(&out.writer);
    const uploaded = out.written();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, uploaded, "a=t,f=100"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, uploaded, "a=f"));
    try std.testing.expect(std.mem.indexOf(u8, uploaded, "a=p,U=1") != null);

    // A terminal reset reuses the cached root with a new id.
    const first_id = entry.image_id;
    runtime.setCellSize(16, 32);
    try std.testing.expect(!entry.uploaded);
    try surface.paintFrame();
    try std.testing.expect(entry.uploaded and entry.image_id != first_id);
    out.clearRetainingCapacity();
    try runtime.flush(&out.writer);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "a=t,f=100"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.written(), "a=f"));
}

test "image loader: window Io renders the root frame before streaming GIF frames" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestGif(tmp.dir, io, "loop.gif");
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try dirPath(tmp.dir, io, &path_buffer);

    var runtime_io = try WorkerIo.init(allocator, io, .{});
    defer runtime_io.deinit();
    const worker_io = runtime_io.io();

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);

    var surface = try Surface.init(allocator, .{
        .cols = 8,
        .rows = 4,
        .image_runtime = &runtime,
        .image_base_path = base,
    });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);
    const img = try doc.createElement(.img);
    try img.setAttribute("alt", "spinner");
    try img.setSrc("loop.gif", worker_io);
    _ = try root.appendChild(img);

    // Loading a source outside the viewport must not start playback.
    var attempts: usize = 0;
    var root_entry: ?*ui.ImageEntry = null;
    while (root_entry == null and attempts < 5000) : (attempts += 1) {
        _ = runtime_io.dispatch();
        root_entry = doc.images.entryForSrc("loop.gif");
        if (root_entry == null) io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    const entry = root_entry orelse return error.TestExpectedImageEntry;
    try std.testing.expectEqual(0, entry.animation.?.loaded);
    try std.testing.expect(!entry.uploaded);
    try std.testing.expect(!entry.animation_started);

    try surface.paintFrame();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try runtime.flush(&out.writer);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "a=t,f=100"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.written(), "a=f,f=100"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.written(), "a=a,i="));
    const root_id = entry.image_id;
    try std.testing.expect(root_id != 0);

    var probe = AnimationFrameProbe{};
    doc.images.setOnAnimationFrame(.{ .context = &probe, .notify = AnimationFrameProbe.notify });
    attempts = 0;
    while (attempts < 5000 and !entry.animation_complete) : (attempts += 1) {
        _ = runtime_io.dispatch();
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    const animation = entry.animation orelse return error.TestExpectedAnimation;
    try std.testing.expect(entry.animation_complete);
    try std.testing.expectEqual(@as(usize, 1), animation.loaded);
    try std.testing.expectEqual(@as(usize, 2), animation.frame_count);
    try std.testing.expectEqual(@as(u32, 100), animation.root_delay_ms);
    try std.testing.expectEqual(@as(u32, 0), animation.iterations);
    try std.testing.expectEqual(1, probe.count);
    try std.testing.expectEqual(root_id, entry.image_id);

    // A slow terminal can miss the next deadline. Even after a repaint,
    // the image must have at most one update in the output buffer.
    const pending = runtime.pending.items.len;
    try surface.paintFrame();
    try io.sleep(.fromMilliseconds(260), .awake);
    _ = runtime_io.dispatch();
    try std.testing.expect(entry.client.queued and !entry.animation_started);
    try std.testing.expectEqual(pending, runtime.pending.items.len);
    try std.testing.expectEqual(1, probe.count);
    out.clearRetainingCapacity();
    try runtime.flush(&out.writer);
    const streamed = out.written();
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, streamed, "a=t,f=100"));
    try std.testing.expectEqual(1, std.mem.count(u8, streamed, "a=f,f=100,r=1,"));
    try std.testing.expectEqual(0, std.mem.count(u8, streamed, "a=a,"));

    // Hide the only placement before the next turn. No loop reset should
    // be sent until the image re-enters the viewport.
    try img.setStyle(.{ .display = .none });
    try surface.paintFrame();
    while (entry.animation_started and attempts < 5000) : (attempts += 1) {
        _ = runtime_io.dispatch();
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expect(!entry.animation_started and entry.stream == null);
    try std.testing.expectEqual(1, probe.count);
    try img.setStyle(.{});
    try surface.paintFrame();
    while (probe.count < 2 and attempts < 5000) : (attempts += 1) {
        _ = runtime_io.dispatch();
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(2, probe.count);
    try std.testing.expectEqual(0, entry.animation.?.loaded);
    try std.testing.expectEqual(root_id, entry.image_id);
    runtime.setCellSize(16, 32);
    try std.testing.expect(!entry.client.queued and !entry.client.visible);
    try surface.paintFrame();
    try std.testing.expect(entry.image_id != root_id);
}

test "image loader: multiple GIF sources stream and animate independently" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestGif(tmp.dir, io, "loop.gif");
    {
        var file = try tmp.dir.createFile(io, "repeat.gif", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, &test_repeat_gif);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "dispose.gif", .data = &test_dispose_gif });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try dirPath(tmp.dir, io, &path_buffer);

    var runtime_io = try WorkerIo.init(allocator, io, .{});
    defer runtime_io.deinit();
    const worker_io = runtime_io.io();

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);

    var surface = try Surface.init(allocator, .{
        .cols = 8,
        .rows = 4,
        .image_runtime = &runtime,
        .image_base_path = base,
    });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);
    const first = try doc.createElement(.img);
    try first.setSrc("loop.gif", worker_io);
    _ = try root.appendChild(first);
    const second = try doc.createElement(.img);
    try second.setSrc("repeat.gif", worker_io);
    _ = try root.appendChild(second);
    const third = try doc.createElement(.img);
    try third.setSrc("dispose.gif", worker_io);
    _ = try root.appendChild(third);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var attempts: usize = 0;
    while (attempts < 5000) : (attempts += 1) {
        _ = runtime_io.dispatch();
        try surface.paintFrame();
        try runtime.flush(&out.writer);
        const repeat = doc.images.entryForSrc("repeat.gif");
        const dispose = doc.images.entryForSrc("dispose.gif");
        if (repeat != null and repeat.?.animation_finished and dispose != null and dispose.?.animation_complete) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    const loop_entry = doc.images.entryForSrc("loop.gif") orelse return error.TestExpectedImageEntry;
    const repeat_entry = doc.images.entryForSrc("repeat.gif") orelse return error.TestExpectedImageEntry;
    try std.testing.expect(loop_entry.animation != null and loop_entry.animation_complete);
    try std.testing.expect(repeat_entry.animation != null and repeat_entry.animation_complete);
    try std.testing.expect(loop_entry.image_id != 0 and repeat_entry.image_id != 0);
    try std.testing.expect(loop_entry.image_id != repeat_entry.image_id);
    try std.testing.expect(loop_entry.placement_id != repeat_entry.placement_id);
    try std.testing.expectEqual(@as(u32, 0), loop_entry.animation.?.iterations);
    try std.testing.expectEqual(@as(u32, 3), repeat_entry.animation.?.iterations);

    try std.testing.expect(repeat_entry.animation_finished);
    try std.testing.expectEqual(3, repeat_entry.passes);
    try std.testing.expect(repeat_entry.stream == null);
    const wire = out.written();
    try std.testing.expectEqual(3, std.mem.count(u8, wire, "a=t,f=100"));
    const updates = std.mem.count(u8, wire, "a=f,f=100");
    try std.testing.expect(updates >= 9);
    try std.testing.expectEqual(updates, std.mem.count(u8, wire, "a=f,f=100,r=1,"));
    try std.testing.expect(std.mem.count(u8, wire, "a=f,f=100,r=1,x=1,y=0,X=1,") >= 2);
    try std.testing.expectEqual(0, std.mem.count(u8, wire, "a=a,"));
    const grid = surface.grid();
    try std.testing.expectEqual(@as(u32, loop_entry.image_id), grid.fg[grid.index(0, 0)] & 0xFFFFFF);
    try std.testing.expectEqual(@as(u32, repeat_entry.image_id), grid.fg[grid.index(1, 0)] & 0xFFFFFF);
}
