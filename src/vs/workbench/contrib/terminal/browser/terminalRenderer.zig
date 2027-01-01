// Terminal adaptation of the xterm.js renderer. Publish styled text runs
// at emulator column offsets under the terminal container. The UI document
// owns clipping, ordering and painting. Panel and editor instances publish
// a hardware caret relative to the focused terminal container.
//
// Kitty graphics placements are painted through the window's ui.image
// runtime: placeholder runs printed by the program keep their cells but take
// the runtime's image id in the foreground colour, and fixed/relative
// placements get a generated placeholder grid over the cells they cover.
// See terminalImages.zig for the terminal adaptations.
//
// OSC 22 pointer shapes become the terminal container's pointer style and
// the window pointer, which the host re-emits to its own terminal.
const std = @import("std");
const abi = @import("terminal-vt");
const ui = @import("ui");
const emulator_mod = @import("./terminalEmulator.zig");
const terminal_images = @import("./terminalImages.zig");

const TerminalEmulator = emulator_mod.TerminalEmulator;

pub fn render(emulator: *TerminalEmulator, parent: *ui.Node, left: usize, top: usize, width: usize, height: usize) !void {
    const doc = parent.ownerDocument();
    if (doc.images.imageRuntime()) |runtime| {
        const cell = runtime.cellSize();
        emulator.setCellSize(@intCast(@min(cell.width_px, std.math.maxInt(u32))), @intCast(@min(cell.height_px, std.math.maxInt(u32)))) catch {};
    }
    try emulator.update();
    const pointer = pointerFor(emulator);
    try parent.setStyleField(.pointer, pointer);
    if (ui.Window.windowOf(doc)) |window| if (doc.hoverTarget()) |hovered| {
        var node: ?*ui.Node = hovered;
        while (node) |current| : (node = current.parent) {
            if (current == parent) {
                _ = window.setPointer(pointer);
                break;
            }
        }
    };
    const state = &emulator.frame;
    const runtime = doc.images.imageRuntime();
    emulator.images.begin(doc.allocator, runtime);
    defer emulator.images.finish();

    var placeholder_runs: []abi.Placeholder = &.{};
    var placeholder_ids: []u32 = &.{};
    defer if (placeholder_runs.len > 0) doc.allocator.free(placeholder_runs);
    defer if (placeholder_ids.len > 0) doc.allocator.free(placeholder_ids);
    if (runtime) |images| {
        if (images.enabled() and emulator.enable_images != false) {
            const placeholder_count = abi.minecode_vt_placeholders(emulator.handle, null, 0);
            if (placeholder_count > 0) {
                placeholder_runs = try doc.allocator.alloc(abi.Placeholder, placeholder_count);
                placeholder_ids = try doc.allocator.alloc(u32, placeholder_count);
                @memset(placeholder_ids, 0);
                _ = abi.minecode_vt_placeholders(emulator.handle, placeholder_runs.ptr, placeholder_count);
                for (placeholder_runs, placeholder_ids) |run, *id| {
                    if (run.grid_cols == 0 or run.grid_rows == 0) continue;
                    const key: terminal_images.Key = .{ .scope = .virtual, .image_id = run.image_id, .placement_id = run.placement_id };
                    id.* = (try emulator.images.acquire(key, run.image_generation, run.grid_cols, run.grid_rows, emulator)) orelse 0;
                }
            }
        }
    }

    var overlays: std.ArrayList(terminal_images.Overlay) = .empty;
    defer overlays.deinit(doc.allocator);
    if (runtime) |images| {
        if (images.enabled() and emulator.enable_images != false) {
            const placement_count = abi.minecode_vt_placements(emulator.handle, null, 0);
            if (placement_count > 0) {
                const placements = try doc.allocator.alloc(abi.Placement, placement_count);
                defer doc.allocator.free(placements);
                const filled = @min(placement_count, abi.minecode_vt_placements(emulator.handle, placements.ptr, placement_count));
                for (placements[0..filled], 0..) |placement, index| {
                    if (placement.kind == .virtual or placement.cols == 0 or placement.rows == 0) continue;
                    const key: terminal_images.Key = .{ .scope = .placed, .image_id = placement.image_id, .placement_id = placement.placement_id };
                    const runtime_id = (try emulator.images.acquire(key, placement.image_generation, placement.cols, placement.rows, emulator)) orelse continue;
                    const grid_cap: u32 = @intCast(ui.image.max_grid_index + 1);
                    try overlays.append(doc.allocator, .{
                        .x = placement.x,
                        .y = placement.y,
                        .cols = @min(placement.cols, grid_cap),
                        .rows = @min(placement.rows, grid_cap),
                        .layer = placement.layer,
                        .z = placement.z,
                        .order = @intCast(index),
                        .runtime_id = runtime_id,
                    });
                }
            }
        }
    }
    std.mem.sort(terminal_images.Overlay, overlays.items, {}, terminal_images.overlayOrder);

    const cols = @min(width, @as(usize, state.cols));
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(doc.allocator);
    var next_child: ?*ui.Node = parent.firstChild();
    const attr = ui.cell.Attr;
    for (0..@min(height, @as(usize, state.rows))) |row| {
        var start: usize = 0;
        while (start < cols) {
            var cells: [128]emulator_mod.Cell = undefined;
            const count = @min(cols - start, cells.len);
            emulator.readRow(row, start, cells[0..count]);
            var i: usize = 0;
            while (i < count) {
                if (cells[i].spacer) {
                    i += 1;
                    continue;
                }
                const first = cells[i];
                const first_override = placeholderIdAt(placeholder_runs, placeholder_ids, row, start + i);
                const first_fg: u32 = if (first_override) |id| terminal_images.placeholderFg(id) else first.fg;
                const from = i;
                text.clearRetainingCapacity();
                var end = from;
                while (i < count) : (i += 1) {
                    const c = cells[i];
                    if (c.spacer) continue;
                    const override = placeholderIdAt(placeholder_runs, placeholder_ids, row, start + i);
                    const fg: u32 = if (override) |id| terminal_images.placeholderFg(id) else c.fg;
                    const same_override = if (override) |id| first_override != null and first_override.? == id else first_override == null;
                    if (!same_override or fg != first_fg or c.bg != first.bg or c.attrs != first.attrs) break;
                    end = i + c.width;
                    var buf: [256]u8 = undefined;
                    if (c.grapheme) |cluster| {
                        var out = abi.Output.init(&buf);
                        abi.minecode_vt_grapheme(c.codepoint, cluster, c.grapheme_len, &out);
                        try text.appendSlice(doc.allocator, buf[0..out.len]);
                    } else if (c.codepoint != 0) {
                        const len = try std.unicode.utf8Encode(@intCast(c.codepoint), &buf);
                        try text.appendSlice(doc.allocator, buf[0..len]);
                    } else try text.append(doc.allocator, ' ');
                }
                const run = try acquireSpan(doc, parent, &next_child);
                try run.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = @floatFromInt(left + start + from) },
                    .top = .{ .cells = @floatFromInt(top + row) },
                    .width = .{ .cells = @floatFromInt(@min(end, cols - start) -| from) },
                    .height = .{ .cells = 1 },
                    .font_family = .monospace,
                    .white_space = .pre,
                    .overflow = .hidden,
                    .color = if (first_fg == 0) null else ui.cell.unpackColor(first_fg),
                    .background = if (first.bg == 0) null else ui.cell.unpackColor(first.bg),
                    .bold = first.attrs & attr.bold != 0,
                    .italic = first.attrs & attr.italic != 0,
                    .underline = first.attrs & attr.underline != 0,
                    .strikethrough = first.attrs & attr.strikethrough != 0,
                    .dim = first.attrs & attr.dim != 0,
                    .reverse = first.attrs & attr.inverse != 0,
                });
                if (first.attrs & (attr.blink | attr.overline) != 0) {
                    try run.setDecoration(.{ .text_effects = .{
                        .blink = first.attrs & attr.blink != 0,
                        .overline = first.attrs & attr.overline != 0,
                    } });
                } else {
                    try run.setDecoration(null);
                }
                try setSpanText(doc, run, text.items);
            }
            start += count;
        }
    }

    var overlay_text: std.ArrayList(u8) = .empty;
    defer overlay_text.deinit(doc.allocator);
    for (overlays.items) |overlay| {
        const origin_x: i64 = overlay.x;
        const origin_y: i64 = overlay.y;
        const first_col: i64 = @max(origin_x, 0);
        const last_col: i64 = @min(@as(i64, @intCast(width)), origin_x + @as(i64, @intCast(overlay.cols)));
        const first_row: i64 = @max(origin_y, 0);
        const last_row: i64 = @min(@as(i64, @intCast(height)), origin_y + @as(i64, @intCast(overlay.rows)));
        if (first_col >= last_col or first_row >= last_row) continue;
        const cell_count: usize = @intCast(last_col - first_col);
        var row = first_row;
        while (row < last_row) : (row += 1) {
            overlay_text.clearRetainingCapacity();
            const image_row: usize = @intCast(row - origin_y);
            const image_col: usize = @intCast(first_col - origin_x);
            try terminal_images.appendPlaceholderRun(&overlay_text, doc.allocator, image_row, image_col, cell_count);
            const run = try acquireSpan(doc, parent, &next_child);
            try run.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(left + @as(usize, @intCast(first_col))) },
                .top = .{ .cells = @floatFromInt(top + @as(usize, @intCast(row))) },
                .width = .{ .cells = @floatFromInt(cell_count) },
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .overflow = .hidden,
                .color = ui.cell.unpackColor(terminal_images.placeholderFg(overlay.runtime_id)),
            });
            try run.setDecoration(null);
            try setSpanText(doc, run, overlay_text.items);
        }
    }

    while (next_child) |node| {
        next_child = node.nextSibling();
        node.remove();
    }
    if (!state.held) emulator.cleanRenderState();
}

fn acquireSpan(doc: *ui.Document, parent: *ui.Node, next_child: *?*ui.Node) !*ui.Node {
    const run = next_child.* orelse blk: {
        const created = try doc.createElement(.span);
        _ = try parent.appendChild(created);
        break :blk created;
    };
    next_child.* = run.nextSibling();
    return run;
}

fn setSpanText(doc: *ui.Document, run: *ui.Node, content: []const u8) !void {
    const text_node = run.firstChild() orelse blk: {
        const created = try doc.createText("");
        _ = try run.appendChild(created);
        break :blk created;
    };
    try text_node.setTextContent(content);
}

fn placeholderIdAt(runs: []const abi.Placeholder, ids: []const u32, row: usize, x: usize) ?u32 {
    for (runs, ids) |run, id| {
        if (run.y < 0 or @as(usize, @intCast(run.y)) != row) continue;
        if (x < run.x or x >= @as(u64, run.x) + run.width) continue;
        if (id == 0) return null;
        return id;
    }
    return null;
}

/// Maps the application's OSC 22 pointer shape onto the shapes the UI
/// pointer protocol can request. Shapes without a CSS cursor equivalent use
/// the nearest supported shape.
pub fn pointerFor(emulator: *const TerminalEmulator) ui.Pointer {
    return switch (emulator.mouseShape()) {
        .context_menu => .default,
        .all_scroll => .move,
        .col_resize => .ew_resize,
        .row_resize => .ns_resize,
        inline else => |shape| @field(ui.Pointer, @tagName(shape)),
    };
}

pub const Cursor = struct {
    col: usize,
    row: usize,
};

/// A split terminal paints into its own subtree but shares a focus target
/// with the other panes. Only the active pane may publish a caret.
pub fn publishCursor(emulator: *const TerminalEmulator, owner: *ui.Node, left: usize, top: usize, width: usize, height: usize) void {
    const doc = owner.ownerDocument();
    if (doc.focusedElement() != owner) return;
    const rect = ui.Rect.fromFloats(@floatFromInt(left), @floatFromInt(top), @floatFromInt(width), @floatFromInt(height));
    const cursor = cursorCell(emulator, rect) orelse return doc.clearTextCursor(owner);
    doc.setTextCaret(owner, .{ .column = cursor.col, .row = cursor.row, .shape = .block });
}

/// Reports the shell cursor in the supplied rectangle when visible in the viewport.
/// The caller decides whether the terminal owns focus.
pub fn cursorCell(emulator: *const TerminalEmulator, rect: ui.Rect) ?Cursor {
    const state = &emulator.frame;
    if (!state.cursor_visible) return null;
    const origin_x = rect.x.snap();
    const origin_y = rect.y.snap();
    const width = rect.w.snap();
    const height = rect.h.snap();
    if (state.cursor_x >= width or state.cursor_y >= height) return null;
    return .{ .col = origin_x + state.cursor_x, .row = origin_y + state.cursor_y };
}
