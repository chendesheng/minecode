// Image loader tests: the DOM `img` source path, decoding, terminal upload and alt fallback.

const std = @import("std");
const ui = @import("ui");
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
