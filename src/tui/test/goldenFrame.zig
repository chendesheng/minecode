//! Golden-frame harness for terminal workbench chrome.
//!
//! The workbench chrome is painted by a mix of `ui` DOM surfaces and cell
//! painters. A migration step that moves a widget into the DOM must not change
//! the composited frame. These tests render the whole workbench into a
//! `ui.Frame` and compare the space-preserving row text with a fixture under
//! `src/tui/test/golden/`. They complement the focused row/style assertions:
//! a widget can keep its own text while shifting a neighbour, which only a
//! full-frame snapshot catches.
//!
//! Colors, borders and images are not part of the fixture (the frame text has
//! no attributes); the focused chrome tests cover those, and the overlay
//! paint-order test covers cell content. Fixtures are normal text files so a
//! review can see exactly which cells moved.

const std = @import("std");
const ui = @import("ui");
const terminal_workbench = @import("../workbench.zig");

/// Renders one frame and returns the viewport rows with trailing spaces
/// trimmed, joined by '\n'.
pub fn capture(allocator: std.mem.Allocator, workbench: *terminal_workbench.TerminalWorkbench) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(workbench, &out.writer);
    return frameText(allocator, &workbench.frame);
}

/// Space-preserving row text of the last presented frame.
pub fn frameText(allocator: std.mem.Allocator, frame: *const ui.Frame) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    const grid = &frame.prev;
    for (0..grid.rows) |row| {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        const start = row * grid.cols;
        for (0..grid.cols) |col| {
            const cluster = grid.cluster[start + col];
            if (cluster == 0) {
                // A wide glyph's continuation cell is empty; the glyph already
                // occupies two terminal cells.
                if (col > 0 and grid.widthAt(col, row) == 0 and grid.cluster[start + col - 1] != 0) continue;
                try line.append(allocator, ' ');
                continue;
            }
            if (grid.grapheme[start + col] != 0) {
                try line.appendSlice(allocator, grid.graphemes.get(grid.grapheme[start + col]));
                continue;
            }
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(@intCast(cluster), &buf) catch {
                try line.append(allocator, '?');
                continue;
            };
            try line.appendSlice(allocator, buf[0..len]);
        }
        const trimmed = std.mem.trimEnd(u8, line.items, " ");
        try text.appendSlice(allocator, trimmed);
        try text.append(allocator, '\n');
    }
    return text.toOwnedSlice(allocator);
}

/// Compares the rendered frame with `src/tui/test/golden/<name>.txt`. A
/// missing fixture is written once and fails so the caller reruns; this keeps
/// CI from silently accepting an unrecorded frame.
pub fn expectFrame(
    allocator: std.mem.Allocator,
    workbench: *terminal_workbench.TerminalWorkbench,
    name: []const u8,
) !void {
    return expectFrameNormalized(allocator, workbench, name, &.{});
}

/// A stable token for an environment-dependent string (temporary workspace
/// paths, home directory) so a fixture is identical on every machine.
pub const Replacement = struct { from: []const u8, to: []const u8 };

/// `expectFrame` with path normalization. Replacements run in order.
pub fn expectFrameNormalized(
    allocator: std.mem.Allocator,
    workbench: *terminal_workbench.TerminalWorkbench,
    name: []const u8,
    replacements: []const Replacement,
) !void {
    var actual = try capture(allocator, workbench);
    defer allocator.free(actual);
    for (replacements) |replacement| {
        const replaced = try replaceAll(allocator, actual, replacement.from, replacement.to);
        allocator.free(actual);
        actual = replaced;
    }
    const path = try std.fmt.allocPrint(allocator, "src/tui/test/golden/{s}.txt", .{name});
    defer allocator.free(path);
    const expected = std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => {
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = actual });
            std.debug.print("golden frame '{s}' did not exist; wrote {s}\n", .{ name, path });
            return error.GoldenFrameCreated;
        },
        else => return err,
    };
    defer allocator.free(expected);
    // A Windows checkout may normalize the fixture to CRLF even though the
    // harness compares frame rows with LF. Normalize the fixture side so the
    // snapshot is platform-independent.
    const normalized = if (std.mem.indexOf(u8, expected, "\r\n") != null)
        try replaceAll(allocator, expected, "\r\n", "\n")
    else
        try allocator.dupe(u8, expected);
    defer allocator.free(normalized);

    if (!std.mem.eql(u8, normalized, actual)) {
        std.debug.print("golden frame '{s}' differs (expected {d} bytes, actual {d} bytes)\n", .{
            name, expected.len, actual.len,
        });
        printFirstDifference(normalized, actual);
        return error.GoldenFrameMismatch;
    }
}

fn replaceAll(allocator: std.mem.Allocator, input: []const u8, from: []const u8, to: []const u8) ![]u8 {
    if (from.len == 0) return allocator.dupe(u8, input);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var offset: usize = 0;
    while (std.mem.indexOfPos(u8, input, offset, from)) |position| {
        try out.appendSlice(allocator, input[offset..position]);
        try out.appendSlice(allocator, to);
        offset = position + from.len;
    }
    try out.appendSlice(allocator, input[offset..]);
    return out.toOwnedSlice(allocator);
}

fn printFirstDifference(expected: []const u8, actual: []const u8) void {
    var expected_lines = std.mem.splitScalar(u8, expected, '\n');
    var actual_lines = std.mem.splitScalar(u8, actual, '\n');
    var row: usize = 0;
    while (true) : (row += 1) {
        const e = expected_lines.next();
        const a = actual_lines.next();
        if (e == null and a == null) return;
        if (e == null or a == null or !std.mem.eql(u8, e.?, a.?)) {
            std.debug.print("first differing row {d}:\n  expected: |{s}|\n  actual:   |{s}|\n", .{
                row,
                if (e) |value| value else "<missing>",
                if (a) |value| value else "<missing>",
            });
            return;
        }
    }
}
